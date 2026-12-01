use base64::Engine;
use std::collections::HashSet;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};
use url::{Host, Url};

pub const MAX_URL_LENGTH: usize = 16_384;
pub const MAX_CLIPBOARD_LENGTH: usize = 32_768;
pub const MAX_CLIPBOARD_LINES: usize = 5;
pub const MAX_LOCAL_NAME_CHARS: usize = 180;

#[derive(Debug, thiserror::Error)]
pub enum HttpError {
    #[error("invalid URL: {0}")]
    InvalidUrl(String),
    #[error("unsupported URL scheme: only http and https are allowed")]
    UnsupportedScheme,
    #[error("URLs containing a username or password are not allowed")]
    CredentialsNotAllowed,
    #[error("URL is too long")]
    UrlTooLong,
    #[error("host \"{0}\" is forbidden by security policy")]
    ForbiddenHost(String),
    #[error("address \"{0}\" resolves to a private or reserved network and is blocked")]
    BlockedAddress(String),
    #[error("port {0} is not allowed")]
    InvalidPort(u16),
    #[error("could not resolve host \"{0}\"")]
    UnresolvedHost(String),
    #[error("too many redirects")]
    TooManyRedirects,
    #[error("access denied (HTTP {0})")]
    AccessDenied(u16),
    #[error("resource not found (HTTP {0})")]
    NotFound(u16),
    #[error("rate limited by server")]
    RateLimited,
    #[error("server error (HTTP {0}): {1}")]
    ServerError(u16, String),
    #[error("invalid response: {0}")]
    InvalidResponse(String),
    #[error("unsupported resource: {0}")]
    UnsupportedResource(String),
    #[error("authorization required: {0}")]
    AuthorizationRequired(String),
    #[error("download quota exceeded: {0}")]
    QuotaExceeded(String),
    #[error("unsupported public folder: {0}")]
    UnsupportedFolder(String),
    #[error("network error: {0}")]
    Network(String),
    #[error("proxy error: {0}")]
    Proxy(String),
    #[error("RPC error: {0}")]
    Rpc(String),
    #[error("I/O error: {0}")]
    Io(#[from] std::io::Error),
}

const FORBIDDEN_HOSTNAMES: &[&str] = &[
    "localhost",
    "metadata",
    "instance-data",
    "metadata.google.internal",
    "metadata.goog",
    "host.docker.internal",
    "gateway.docker.internal",
    "docker.for.mac.host.internal",
    "kubernetes.default",
    "kubernetes.default.svc",
];

const WINDOWS_RESERVED_NAMES: &[&str] = &[
    "CON", "PRN", "AUX", "NUL", "COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7", "COM8",
    "COM9", "LPT1", "LPT2", "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9",
];

/// Validates that `raw` is a public HTTP/HTTPS URL safe against SSRF.
///
/// Rejects non-http(s) schemes, embedded credentials (`user:pass@`), port 0,
/// localhost / `.localhost` / `.local` / `.internal`, and literal private,
/// loopback, link-local, CGNAT, ULA, multicast, broadcast, metadata, or
/// IPv4-mapped IPv6 addresses.
pub fn validate_public_url(raw: &str) -> Result<Url, HttpError> {
    validate_url_with_policy(raw, false)
}

/// Validates a URL with optional loopback/private allowance strictly for local tests.
pub(crate) fn validate_url_with_policy(raw: &str, allow_private: bool) -> Result<Url, HttpError> {
    if raw.len() > MAX_URL_LENGTH {
        return Err(HttpError::UrlTooLong);
    }

    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err(HttpError::InvalidUrl("empty URL".to_string()));
    }

    // Reject raw empty-userinfo forms like `http://@example.com/` that `url::Url` normalizes away.
    if let Some(after_scheme) = trimmed.split_once("://").map(|(_, rest)| rest) {
        let authority = after_scheme
            .split(['/', '?', '#'])
            .next()
            .unwrap_or(after_scheme);
        if authority.contains('@') {
            return Err(HttpError::CredentialsNotAllowed);
        }
    }

    let mut url = Url::parse(trimmed).map_err(|e| HttpError::InvalidUrl(e.to_string()))?;

    match url.scheme() {
        "http" | "https" => {}
        _ => return Err(HttpError::UnsupportedScheme),
    }

    if !url.username().is_empty() || url.password().is_some() {
        return Err(HttpError::CredentialsNotAllowed);
    }

    if let Some(port) = url.port() {
        if port == 0 {
            return Err(HttpError::InvalidPort(0));
        }
    }

    match url.host() {
        None => return Err(HttpError::InvalidUrl("missing host".to_string())),
        Some(Host::Ipv4(v4)) => {
            if !allow_private && is_blocked_ip(IpAddr::V4(v4)) {
                return Err(HttpError::BlockedAddress(v4.to_string()));
            }
        }
        Some(Host::Ipv6(v6)) => {
            if !allow_private && is_blocked_ip(IpAddr::V6(v6)) {
                return Err(HttpError::BlockedAddress(v6.to_string()));
            }
        }
        Some(Host::Domain(domain)) => {
            validate_host_syntax(domain, allow_private)?;
        }
    }

    url.set_fragment(None);
    Ok(url)
}

/// Validates host syntax against forbidden hostnames and literal blocked IPs.
pub(crate) fn validate_host_syntax(raw_host: &str, allow_private: bool) -> Result<(), HttpError> {
    let trimmed = raw_host.trim();
    let unbracketed = trimmed
        .strip_prefix('[')
        .and_then(|s| s.strip_suffix(']'))
        .unwrap_or(trimmed);

    if unbracketed.is_empty() {
        return Err(HttpError::InvalidUrl("empty host".to_string()));
    }
    if unbracketed.contains('%') {
        return Err(HttpError::ForbiddenHost(unbracketed.to_string()));
    }

    if let Ok(ip) = unbracketed.parse::<IpAddr>() {
        if !allow_private && is_blocked_ip(ip) {
            return Err(HttpError::BlockedAddress(ip.to_string()));
        }
        return Ok(());
    }

    let normalized = unbracketed.to_ascii_lowercase();
    let host = normalized.trim_end_matches('.');
    if host.is_empty() {
        return Err(HttpError::InvalidUrl("empty host".to_string()));
    }

    if !allow_private {
        if FORBIDDEN_HOSTNAMES.contains(&host)
            || host.ends_with(".localhost")
            || host.ends_with(".local")
            || host.ends_with(".internal")
            || host.ends_with(".home.arpa")
        {
            return Err(HttpError::ForbiddenHost(host.to_string()));
        }
    }

    Ok(())
}

/// Returns `true` if `ip` belongs to a loopback, private, link-local, CGNAT,
/// ULA, multicast, broadcast, unspecified, documentation, metadata, or reserved range.
pub fn is_blocked_ip(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => is_blocked_ipv4(v4),
        IpAddr::V6(v6) => is_blocked_ipv6(v6),
    }
}

fn is_blocked_ipv4(v4: Ipv4Addr) -> bool {
    let [a, b, c, _d] = v4.octets();
    // 0.0.0.0/8 (unspecified / "this network")
    if a == 0 {
        return true;
    }
    // 10.0.0.0/8 (RFC 1918 private)
    if a == 10 {
        return true;
    }
    // 100.64.0.0/10 (RFC 6598 CGNAT)
    if a == 100 && (64..=127).contains(&b) {
        return true;
    }
    // 127.0.0.0/8 (loopback)
    if a == 127 {
        return true;
    }
    // 169.254.0.0/16 (link-local, including cloud metadata 169.254.169.254)
    if a == 169 && b == 254 {
        return true;
    }
    // 172.16.0.0/12 (RFC 1918 private)
    if a == 172 && (16..=31).contains(&b) {
        return true;
    }
    // 192.0.0.0/24 (IETF protocol assignments) and 192.0.2.0/24 (TEST-NET-1)
    if a == 192 && b == 0 && (c == 0 || c == 2) {
        return true;
    }
    // 192.88.99.0/24 (6to4 relay anycast)
    if a == 192 && b == 88 && c == 99 {
        return true;
    }
    // 192.168.0.0/16 (RFC 1918 private)
    if a == 192 && b == 168 {
        return true;
    }
    // 198.18.0.0/15 (benchmarking)
    if a == 198 && (b == 18 || b == 19) {
        return true;
    }
    // 198.51.100.0/24 (TEST-NET-2)
    if a == 198 && b == 51 && c == 100 {
        return true;
    }
    // 203.0.113.0/24 (TEST-NET-3)
    if a == 203 && b == 0 && c == 113 {
        return true;
    }
    // 224.0.0.0/4 (multicast), 240.0.0.0/4 (reserved), 255.255.255.255 (broadcast)
    if a >= 224 {
        return true;
    }
    false
}

fn is_blocked_ipv6(v6: Ipv6Addr) -> bool {
    let o = v6.octets();

    // :: (unspecified) and ::1 (loopback)
    if v6.is_unspecified() || v6.is_loopback() {
        return true;
    }
    // ff00::/8 (multicast)
    if o[0] == 0xff {
        return true;
    }
    // fc00::/7 (Unique Local Address / ULA)
    if (o[0] & 0xfe) == 0xfc {
        return true;
    }
    // fe80::/10 (link-local) and fec0::/10 (deprecated site-local)
    if o[0] == 0xfe && (o[1] & 0x80) == 0x80 {
        return true;
    }
    // 100::/64 (RFC 6666 discard-only)
    if o[0] == 0x01 && o[1] == 0x00 && o[2..8].iter().all(|&x| x == 0) {
        return true;
    }
    // 2001:db8::/32 (RFC 3849 documentation)
    if o[0] == 0x20 && o[1] == 0x01 && o[2] == 0x0d && o[3] == 0xb8 {
        return true;
    }

    // IPv4-mapped (::ffff:a.b.c.d)
    let is_ipv4_mapped = o[..10].iter().all(|&x| x == 0) && o[10] == 0xff && o[11] == 0xff;
    // IPv4-translated (::ffff:0:a.b.c.d)
    let is_ipv4_translated =
        o[..8].iter().all(|&x| x == 0) && o[8] == 0xff && o[9] == 0xff && o[10] == 0 && o[11] == 0;
    // IPv4-compatible (::a.b.c.d)
    let is_ipv4_compatible = o[..12].iter().all(|&x| x == 0);
    // NAT64 well-known prefix (64:ff9b::/96)
    let is_nat64_well_known =
        o[0] == 0x00 && o[1] == 0x64 && o[2] == 0xff && o[3] == 0x9b && o[4..12].iter().all(|&x| x == 0);

    if is_ipv4_mapped || is_ipv4_translated || is_ipv4_compatible || is_nat64_well_known {
        let embedded = Ipv4Addr::new(o[12], o[13], o[14], o[15]);
        return is_blocked_ipv4(embedded);
    }

    // NAT64 local-use prefix (64:ff9b:1::/48)
    if o[0] == 0x00 && o[1] == 0x64 && o[2] == 0xff && o[3] == 0x9b && o[4] == 0x00 && o[5] == 0x01
    {
        return true;
    }

    // 6to4 (2002::/16) embeds IPv4 in bytes 2..6
    if o[0] == 0x20 && o[1] == 0x02 {
        let embedded = Ipv4Addr::new(o[2], o[3], o[4], o[5]);
        return is_blocked_ipv4(embedded);
    }

    false
}

/// Resolves `host:port` using system DNS and rejects if ANY resolved IP is blocked.
pub async fn resolve_and_validate_host(host: &str, port: u16) -> Result<Vec<SocketAddr>, HttpError> {
    resolve_and_validate_host_with_policy(host, port, false).await
}

pub(crate) async fn resolve_and_validate_host_with_policy(
    host: &str,
    port: u16,
    allow_private: bool,
) -> Result<Vec<SocketAddr>, HttpError> {
    if port == 0 {
        return Err(HttpError::InvalidPort(0));
    }

    validate_host_syntax(host, allow_private)?;

    let clean = host
        .trim()
        .strip_prefix('[')
        .and_then(|s| s.strip_suffix(']'))
        .unwrap_or(host.trim());

    if let Ok(ip) = clean.parse::<IpAddr>() {
        if !allow_private && is_blocked_ip(ip) {
            return Err(HttpError::BlockedAddress(ip.to_string()));
        }
        return Ok(vec![SocketAddr::new(ip, port)]);
    }

    let lookup = tokio::net::lookup_host((clean, port))
        .await
        .map_err(|_| HttpError::UnresolvedHost(clean.to_string()))?;

    let mut seen = HashSet::new();
    let mut addrs = Vec::new();
    for addr in lookup {
        if !allow_private && is_blocked_ip(addr.ip()) {
            return Err(HttpError::BlockedAddress(addr.ip().to_string()));
        }
        if seen.insert(addr) {
            addrs.push(addr);
        }
    }

    if addrs.is_empty() {
        return Err(HttpError::UnresolvedHost(clean.to_string()));
    }

    Ok(addrs)
}

/// Sanitizes an untrusted remote filename into a safe single local filename
/// compatible with both Windows and POSIX filesystems.
pub fn safe_local_name(raw: &str, fallback: &str) -> String {
    let sanitized_fallback = sanitize_core(fallback);
    let effective_fallback = if sanitized_fallback.is_empty() {
        "download".to_string()
    } else {
        sanitized_fallback
    };

    let candidate = sanitize_core(raw);
    if candidate.is_empty() || candidate.chars().all(|c| c == '_' || c == '.') {
        return finalize_name(effective_fallback);
    }

    finalize_name(candidate)
}

fn sanitize_core(raw: &str) -> String {
    let mut cleaned = String::with_capacity(raw.len());
    for ch in raw.chars() {
        if ch.is_control() || ch == '\0' {
            continue;
        }
        match ch {
            '/' | '\\' | '<' | '>' | ':' | '"' | '|' | '?' | '*' => cleaned.push('_'),
            _ => cleaned.push(ch),
        }
    }

    while cleaned.contains("..") {
        cleaned = cleaned.replace("..", "_");
    }

    let trimmed = cleaned
        .trim()
        .trim_end_matches(|c: char| c == '.' || c.is_whitespace());

    trimmed.to_string()
}

fn finalize_name(mut name: String) -> String {
    // Prefix Windows reserved device names (CON, PRN, AUX, NUL, COM1..COM9, LPT1..LPT9)
    // checked against the stem before the first dot, case-insensitively.
    let first_stem = name
        .split('.')
        .next()
        .unwrap_or("")
        .trim_end_matches(' ')
        .to_ascii_uppercase();
    if WINDOWS_RESERVED_NAMES.contains(&first_stem.as_str()) {
        name.insert(0, '_');
    }

    if name.chars().count() > MAX_LOCAL_NAME_CHARS {
        name = truncate_preserving_extension(&name, MAX_LOCAL_NAME_CHARS);
    }

    let final_trimmed = name
        .trim()
        .trim_end_matches(|c: char| c == '.' || c.is_whitespace())
        .to_string();
    if final_trimmed.is_empty() {
        "download".to_string()
    } else {
        final_trimmed
    }
}

fn truncate_preserving_extension(name: &str, max_chars: usize) -> String {
    if let Some(dot_idx) = name.rfind('.') {
        let ext = &name[dot_idx..]; // includes '.'
        let ext_chars = ext.chars().count();
        if dot_idx > 0
            && ext_chars > 1
            && ext_chars <= 20
            && !ext.chars().any(|c| c.is_whitespace())
            && max_chars > ext_chars
        {
            let stem_budget = max_chars - ext_chars;
            let stem: String = name[..dot_idx].chars().take(stem_budget).collect();
            let stem = stem.trim_end_matches(|c: char| c == '.' || c.is_whitespace());
            if !stem.is_empty() {
                return format!("{stem}{ext}");
            }
        }
    }
    name.chars().take(max_chars).collect()
}

/// Parses a filename from an HTTP `Content-Disposition` header.
/// Supports RFC 5987 `filename*=UTF-8''...`, quoted `filename="..."`, unquoted `filename=...`,
/// and RFC 2047 encoded words (`=?UTF-8?B?...?=` / `=?UTF-8?Q?...?=`).
pub fn parse_content_disposition_filename(header: &str) -> Option<String> {
    let trimmed = header.trim();
    if trimmed.is_empty() {
        return None;
    }

    let mut filename_star: Option<String> = None;
    let mut filename_plain: Option<String> = None;

    for param in split_disposition_params(trimmed) {
        let Some((key, val)) = param.split_once('=') else {
            continue;
        };
        let key = key.trim().to_ascii_lowercase();
        let val = val.trim();
        if key == "filename*" {
            if let Some(decoded) = decode_rfc5987_value(val) {
                filename_star = Some(decoded);
            }
        } else if key == "filename" {
            if let Some(decoded) = decode_plain_filename(val) {
                filename_plain = Some(decoded);
            }
        }
    }

    filename_star
        .or(filename_plain)
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
}

pub(crate) fn is_attachment_disposition(header: &str) -> bool {
    header
        .split(';')
        .next()
        .map(|t| t.trim().eq_ignore_ascii_case("attachment"))
        .unwrap_or(false)
}

fn split_disposition_params(header: &str) -> Vec<String> {
    let Some(first_semi) = header.find(';') else {
        return Vec::new();
    };
    let rest = &header[first_semi + 1..];
    let mut params = Vec::new();
    let mut current = String::new();
    let mut in_quotes = false;
    let mut escaped = false;

    for ch in rest.chars() {
        if escaped {
            current.push(ch);
            escaped = false;
            continue;
        }
        if ch == '\\' && in_quotes {
            escaped = true;
            current.push(ch);
            continue;
        }
        if ch == '"' {
            in_quotes = !in_quotes;
            current.push(ch);
            continue;
        }
        if ch == ';' && !in_quotes {
            if !current.trim().is_empty() {
                params.push(std::mem::take(&mut current));
            } else {
                current.clear();
            }
        } else {
            current.push(ch);
        }
    }
    if !current.trim().is_empty() {
        params.push(current);
    }
    params
}

fn unquote_param(raw: &str) -> Option<String> {
    let value = raw.trim();
    if value.is_empty() {
        return None;
    }
    if value.len() >= 2 && value.starts_with('"') && value.ends_with('"') {
        let inner = &value[1..value.len() - 1];
        let mut out = String::with_capacity(inner.len());
        let mut chars = inner.chars();
        while let Some(ch) = chars.next() {
            if ch == '\\' {
                if let Some(next) = chars.next() {
                    out.push(next);
                }
            } else {
                out.push(ch);
            }
        }
        return if out.is_empty() { None } else { Some(out) };
    }
    Some(value.to_string())
}

fn decode_rfc5987_value(raw: &str) -> Option<String> {
    let unquoted = unquote_param(raw)?;
    let encoded = if let Some((_, rest)) = unquoted.split_once('\'') {
        if let Some((_, value)) = rest.split_once('\'') {
            value
        } else {
            rest
        }
    } else {
        unquoted.as_str()
    };
    let decoded = percent_decode_utf8(encoded).unwrap_or_else(|| encoded.to_string());
    if decoded.is_empty() {
        None
    } else {
        Some(decoded)
    }
}

fn decode_plain_filename(raw: &str) -> Option<String> {
    let unquoted = unquote_param(raw)?;
    if let Some(decoded) = decode_rfc2047(&unquoted) {
        return Some(decoded);
    }
    if unquoted.contains('%') {
        if let Some(decoded) = percent_decode_utf8(&unquoted) {
            return Some(decoded);
        }
    }
    Some(unquoted)
}

pub(crate) fn percent_decode_utf8(input: &str) -> Option<String> {
    let bytes = input.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            let hi = hex_nibble(bytes[i + 1])?;
            let lo = hex_nibble(bytes[i + 2])?;
            out.push((hi << 4) | lo);
            i += 3;
        } else {
            out.push(bytes[i]);
            i += 1;
        }
    }
    String::from_utf8(out).ok()
}

fn hex_nibble(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

fn decode_rfc2047(value: &str) -> Option<String> {
    let inner = value.strip_prefix("=?")?.strip_suffix("?=")?;
    let mut parts = inner.splitn(3, '?');
    let charset = parts.next()?.to_ascii_lowercase();
    let encoding = parts.next()?.to_ascii_uppercase();
    let payload = parts.next()?;

    match encoding.as_str() {
        "B" => {
            let decoded = base64::engine::general_purpose::STANDARD
                .decode(payload)
                .ok()?;
            if charset.contains("utf") {
                String::from_utf8(decoded).ok()
            } else {
                Some(decoded.into_iter().map(char::from).collect())
            }
        }
        "Q" => {
            let mut bytes = Vec::with_capacity(payload.len());
            let raw = payload.as_bytes();
            let mut i = 0;
            while i < raw.len() {
                if raw[i] == b'_' {
                    bytes.push(b' ');
                    i += 1;
                } else if raw[i] == b'=' && i + 2 < raw.len() {
                    if let (Some(hi), Some(lo)) = (hex_nibble(raw[i + 1]), hex_nibble(raw[i + 2])) {
                        bytes.push((hi << 4) | lo);
                        i += 3;
                        continue;
                    }
                    bytes.push(raw[i]);
                    i += 1;
                } else {
                    bytes.push(raw[i]);
                    i += 1;
                }
            }
            if charset.contains("utf") {
                String::from_utf8(bytes).ok()
            } else {
                Some(bytes.into_iter().map(char::from).collect())
            }
        }
        _ => None,
    }
}

/// Extracts the first valid `http://`, `https://`, `magnet:`, or `downdone://` URL
/// from clipboard text. Inspects at most the first 5 non-empty lines and rejects
/// large multi-line documents so documents are never scraped.
pub fn extract_clipboard_url(text: &str) -> Option<String> {
    if text.len() > MAX_CLIPBOARD_LENGTH {
        return None;
    }

    let trimmed = text.trim();
    if trimmed.is_empty() {
        return None;
    }

    let non_empty_lines: Vec<&str> = trimmed
        .lines()
        .map(str::trim)
        .filter(|l| !l.is_empty())
        .collect();

    if non_empty_lines.is_empty() || non_empty_lines.len() > MAX_CLIPBOARD_LINES {
        return None;
    }

    for line in non_empty_lines {
        if line.len() > MAX_URL_LENGTH || line.chars().any(char::is_whitespace) {
            continue;
        }
        let lower = line.to_ascii_lowercase();
        if lower.starts_with("magnet:?") {
            return Some(line.to_string());
        }
        if lower.starts_with("downdone://") {
            if let Ok(url) = Url::parse(line) {
                if url.host_str().is_some_and(|h| !h.is_empty()) || url.path().len() > 1 {
                    return Some(line.to_string());
                }
            }
            continue;
        }
        if lower.starts_with("http://") || lower.starts_with("https://") {
            if let Ok(url) = Url::parse(line) {
                if matches!(url.scheme(), "http" | "https")
                    && url.host_str().is_some_and(|h| !h.is_empty())
                {
                    return Some(line.to_string());
                }
            }
        }
    }

    None
}
