//! BitTorrent v1 `.torrent` metadata parser, `magnet:` URI parser (hex & RFC 4648 base32),
//! and SSRF-safe tracker URL sanitization.

use super::{
    bencode::{self, BencodeValue},
    path_policy, sha1, TorrentError,
};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, HashSet};
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};
use unicode_normalization::UnicodeNormalization;
use url::Url;

pub const MAX_TORRENT_FILES: usize = 10_000;
pub const MAX_MAGNET_LENGTH: usize = 16 * 1024;
pub const MAX_TRACKERS: usize = 64;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TorrentFileEntry {
    /// 1-based file index matching aria2 `--select-file`.
    pub index: u32,
    /// `/`-separated relative path inside the torrent.
    pub path: String,
    pub size_bytes: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TorrentMetadata {
    /// Lowercase 40-character hex SHA-1 info hash (BEP 3).
    pub info_hash: String,
    pub name: String,
    pub total_size_bytes: u64,
    pub piece_length: u64,
    pub is_private: bool,
    pub files: Vec<TorrentFileEntry>,
    pub trackers: Vec<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub comment: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ParsedMagnet {
    pub info_hash: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub display_name: Option<String>,
    pub trackers: Vec<String>,
    pub raw_uri: String,
}

impl ParsedMagnet {
    /// Builds a sanitized magnet URI containing only the normalized info hash,
    /// display name, and trackers that passed SSRF/network validation.
    pub fn sanitized_uri(&self) -> String {
        let mut parts = vec![format!("xt=urn:btih:{}", self.info_hash)];
        if let Some(ref dn) = self.display_name {
            parts.push(format!("dn={}", percent_encode_query_value(dn)));
        }
        for tr in &self.trackers {
            parts.push(format!("tr={}", percent_encode_query_value(tr)));
        }
        format!("magnet:?{}", parts.join("&"))
    }
}

pub fn parse_torrent_bytes(bytes: &[u8]) -> Result<TorrentMetadata, TorrentError> {
    Ok(parse_torrent_document(bytes)?.metadata)
}

pub(crate) struct TorrentDocument<'a> {
    pub root: BTreeMap<Vec<u8>, BencodeValue>,
    pub info: &'a [u8],
    pub metadata: TorrentMetadata,
}

pub(crate) fn parse_torrent_document(bytes: &[u8]) -> Result<TorrentDocument<'_>, TorrentError> {
    let (root, info_span) = bencode::decode_with_info_span(bytes)?;

    let BencodeValue::Dict(root_dict) = root else {
        return Err(TorrentError::InvalidMetadata(
            "root value is not a dictionary".into(),
        ));
    };

    let (info_start, info_end) = info_span.ok_or_else(|| TorrentError::MissingField("info".into()))?;
    let info = &bytes[info_start..info_end];
    let metadata = parse_torrent_metadata(&root_dict, info)?;
    Ok(TorrentDocument {
        root: root_dict,
        info,
        metadata,
    })
}

fn parse_torrent_metadata(
    root_dict: &BTreeMap<Vec<u8>, BencodeValue>,
    info: &[u8],
) -> Result<TorrentMetadata, TorrentError> {
    let info_val = root_dict
        .get(b"info".as_slice())
        .ok_or_else(|| TorrentError::MissingField("info".into()))?;
    let info_dict = info_val
        .as_dict()
        .ok_or_else(|| TorrentError::InvalidField("info".into()))?;

    let info_hash = sha1::hex(&sha1::sha1_digest(info));

    let name = decode_torrent_string(
        info_dict.get(b"name.utf-8".as_slice()),
        info_dict.get(b"name".as_slice()),
    )
    .ok_or_else(|| TorrentError::MissingField("info.name".into()))?;
    path_policy::validate_relative_path(std::slice::from_ref(&name))?;

    let piece_length_i64 = info_dict
        .get(b"piece length".as_slice())
        .and_then(|v| v.as_int())
        .ok_or_else(|| TorrentError::MissingField("info.piece length".into()))?;
    if piece_length_i64 <= 0 {
        return Err(TorrentError::InvalidField("info.piece length".into()));
    }
    let piece_length = piece_length_i64 as u64;

    let is_private = info_dict
        .get(b"private".as_slice())
        .and_then(|v| v.as_int())
        .unwrap_or(0)
        != 0;

    let pieces = match info_dict.get(b"pieces".as_slice()).and_then(|v| v.as_bytes()) {
        Some(p) => p,
        None => {
            let is_v2 = info_dict
                .get(b"meta version".as_slice())
                .and_then(|v| v.as_int())
                == Some(2)
                || info_dict.contains_key(b"file tree".as_slice());
            if is_v2 {
                return Err(TorrentError::Unsupported(
                    "BitTorrent v2-only torrents without v1 compatibility are not supported".into(),
                ));
            }
            return Err(TorrentError::MissingField("info.pieces".into()));
        }
    };
    if pieces.len() % 20 != 0 {
        return Err(TorrentError::InvalidField("info.pieces".into()));
    }

    let mut files = Vec::new();
    let mut total_size_bytes: u64 = 0;

    if let Some(files_val) = info_dict.get(b"files".as_slice()) {
        let files_list = files_val
            .as_list()
            .ok_or_else(|| TorrentError::InvalidField("info.files".into()))?;
        if files_list.is_empty() {
            return Err(TorrentError::NoFiles);
        }
        if files_list.len() > MAX_TORRENT_FILES {
            return Err(TorrentError::TooManyFiles {
                limit: MAX_TORRENT_FILES,
            });
        }

        let mut seen_paths = HashSet::new();

        for (idx, item) in files_list.iter().enumerate() {
            let file_dict = item
                .as_dict()
                .ok_or_else(|| TorrentError::InvalidField("info.files entry".into()))?;

            let len_i64 = file_dict
                .get(b"length".as_slice())
                .and_then(|v| v.as_int())
                .ok_or_else(|| TorrentError::InvalidField("file.length".into()))?;
            if len_i64 < 0 {
                return Err(TorrentError::InvalidField("file.length".into()));
            }
            let size_bytes = len_i64 as u64;

            let path_list = file_dict
                .get(b"path.utf-8".as_slice())
                .and_then(|v| v.as_list())
                .or_else(|| file_dict.get(b"path".as_slice()).and_then(|v| v.as_list()))
                .ok_or_else(|| TorrentError::InvalidField("file.path".into()))?;

            if path_list.is_empty() {
                return Err(TorrentError::InvalidField("file.path".into()));
            }

            let mut components = Vec::with_capacity(path_list.len());
            for seg in path_list {
                let s = decode_torrent_string(None, Some(seg))
                    .ok_or_else(|| TorrentError::InvalidField("file.path component".into()))?;
                components.push(s);
            }

            path_policy::validate_relative_path(&components)?;

            let joined = components.join("/");
            let collision_key = joined.nfc().collect::<String>().to_lowercase();
            if !seen_paths.insert(collision_key) {
                return Err(TorrentError::UnsafePath(format!(
                    "duplicate or case-colliding path: {joined}"
                )));
            }

            total_size_bytes = total_size_bytes
                .checked_add(size_bytes)
                .ok_or(TorrentError::SizeOverflow)?;

            files.push(TorrentFileEntry {
                index: (idx + 1) as u32,
                path: joined,
                size_bytes,
            });
        }
    } else if let Some(len_val) = info_dict.get(b"length".as_slice()) {
        let len_i64 = len_val
            .as_int()
            .ok_or_else(|| TorrentError::InvalidField("info.length".into()))?;
        if len_i64 < 0 {
            return Err(TorrentError::InvalidField("info.length".into()));
        }
        total_size_bytes = len_i64 as u64;
        files.push(TorrentFileEntry {
            index: 1,
            path: name.clone(),
            size_bytes: total_size_bytes,
        });
    } else {
        return Err(TorrentError::MissingField(
            "info.length or info.files".into(),
        ));
    }

    let piece_count = (pieces.len() / 20) as u64;
    let expected_pieces = if total_size_bytes == 0 {
        0
    } else {
        total_size_bytes.div_ceil(piece_length)
    };
    if piece_count != expected_pieces {
        return Err(TorrentError::InvalidField(format!(
            "info.pieces count mismatch: expected {expected_pieces}, got {piece_count}"
        )));
    }

    // Extract and sanitize trackers (silently dropping local/private/unsupported trackers).
    let mut trackers = Vec::new();
    let mut seen_trackers = HashSet::new();

    if let Some(announce) = root_dict.get(b"announce".as_slice()).and_then(|v| v.as_str()) {
        push_safe_tracker(announce, &mut trackers, &mut seen_trackers);
    }
    if let Some(announce_list) = root_dict
        .get(b"announce-list".as_slice())
        .and_then(|v| v.as_list())
    {
        for tier in announce_list {
            if let Some(tier_items) = tier.as_list() {
                for item in tier_items {
                    if let Some(url_str) = item.as_str() {
                        push_safe_tracker(url_str, &mut trackers, &mut seen_trackers);
                    }
                }
            }
        }
    }

    let comment = decode_torrent_string(
        root_dict.get(b"comment.utf-8".as_slice()),
        root_dict.get(b"comment".as_slice()),
    )
    .and_then(|c| {
        let trimmed = c.trim();
        if trimmed.is_empty() {
            None
        } else {
            Some(trimmed.to_string())
        }
    });

    Ok(TorrentMetadata {
        info_hash,
        name,
        total_size_bytes,
        piece_length,
        is_private,
        files,
        trackers,
        comment,
    })
}

pub fn parse_magnet_uri(uri: &str) -> Result<ParsedMagnet, TorrentError> {
    let trimmed = uri.trim();
    if trimmed.len() > MAX_MAGNET_LENGTH {
        return Err(TorrentError::TooLarge {
            limit_bytes: MAX_MAGNET_LENGTH,
        });
    }
    if !trimmed
        .get(..8)
        .is_some_and(|prefix| prefix.eq_ignore_ascii_case("magnet:?"))
    {
        return Err(TorrentError::InvalidMagnet(
            "URI does not start with 'magnet:?'".into(),
        ));
    }

    let parsed = Url::parse(trimmed)
        .map_err(|e| TorrentError::InvalidMagnet(format!("malformed magnet URI: {e}")))?;

    let mut info_hash: Option<String> = None;
    let mut v2_only = false;
    let mut display_name: Option<String> = None;
    let mut trackers = Vec::new();
    let mut seen_trackers = HashSet::new();

    for (raw_key, raw_val) in parsed.query_pairs() {
        match raw_key.to_ascii_lowercase().as_str() {
            "xt" => {
                let prefix = raw_val.get(..9).unwrap_or_default();
                if prefix.eq_ignore_ascii_case("urn:btih:") {
                    let hash_part = &raw_val[9..];
                    let normalized = normalize_info_hash(hash_part).ok_or_else(|| {
                        TorrentError::InvalidMagnet(format!("invalid BTIH hash: {hash_part}"))
                    })?;
                    if info_hash.is_none() {
                        info_hash = Some(normalized);
                    }
                } else if prefix.eq_ignore_ascii_case("urn:btmh:") {
                    v2_only = true;
                }
            }
            "dn" => {
                if display_name.is_none() {
                    let cleaned = raw_val
                        .nfc()
                        .collect::<String>()
                        .replace(['\r', '\n'], " ");
                    let trimmed_name = cleaned.trim();
                    if !trimmed_name.is_empty() && trimmed_name.len() <= 512 {
                        display_name = Some(trimmed_name.to_string());
                    }
                }
            }
            "tr" => {
                push_safe_tracker(&raw_val, &mut trackers, &mut seen_trackers);
            }
            _ => {}
        }
    }

    let info_hash = match info_hash {
        Some(h) => h,
        None if v2_only => {
            return Err(TorrentError::Unsupported(
                "BitTorrent v2-only magnet (urn:btmh) is not supported".into(),
            ));
        }
        None => {
            return Err(TorrentError::MissingField("xt=urn:btih".into()));
        }
    };

    Ok(ParsedMagnet {
        info_hash,
        display_name,
        trackers,
        raw_uri: trimmed.to_string(),
    })
}

/// Normalizes a 40-char hex or 32-char RFC 4648 base32 BitTorrent v1 info hash into lowercase hex.
pub fn normalize_info_hash(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.len() == 40 && trimmed.bytes().all(|b| b.is_ascii_hexdigit()) {
        return Some(trimmed.to_ascii_lowercase());
    }
    if trimmed.len() == 32 {
        let decoded = decode_base32(trimmed)?;
        if decoded.len() == 20 {
            let mut arr = [0u8; 20];
            arr.copy_from_slice(&decoded);
            return Some(sha1::hex(&arr));
        }
    }
    None
}

/// RFC 4648 Base32 decoder (case-insensitive, supports standard `A-Z`, `2-7` alphabet).
pub fn decode_base32(input: &str) -> Option<Vec<u8>> {
    let trimmed = input.trim_end_matches('=');
    let mut out = Vec::with_capacity((trimmed.len() * 5) / 8);
    let mut buffer: u32 = 0;
    let mut bits: u32 = 0;

    for byte in trimmed.bytes() {
        let val: u32 = match byte {
            b'A'..=b'Z' => (byte - b'A') as u32,
            b'a'..=b'z' => (byte - b'a') as u32,
            b'2'..=b'7' => (byte - b'2' + 26) as u32,
            _ => return None,
        };
        buffer = (buffer << 5) | val;
        bits += 5;
        if bits >= 8 {
            bits -= 8;
            out.push(((buffer >> bits) & 0xFF) as u8);
        }
    }

    // Reject non-zero trailing padding bits
    if bits > 0 && (buffer & ((1u32 << bits) - 1)) != 0 {
        return None;
    }

    Some(out)
}

/// Returns true iff `raw` is a safe public `http://`, `https://`, or `udp://` tracker URL
/// with no userinfo and no local/private/loopback/reserved host.
pub fn is_safe_tracker_url(raw: &str) -> bool {
    let trimmed = raw.trim();
    if trimmed.is_empty() || trimmed.len() > 2048 {
        return false;
    }
    if trimmed.contains(['\r', '\n', '\0']) {
        return false;
    }

    let Ok(url) = Url::parse(trimmed) else {
        return false;
    };

    let scheme = url.scheme();
    if !matches!(scheme, "http" | "https" | "udp") {
        return false;
    }

    // Drop any URL with embedded credentials/userinfo.
    if !url.username().is_empty() || url.password().is_some() {
        return false;
    }

    if url.port() == Some(0) || (scheme == "udp" && url.port().is_none()) {
        return false;
    }

    let Some(raw_host) = url.host_str() else {
        return false;
    };

    is_public_tracker_host(raw_host)
}

fn push_safe_tracker(raw: &str, trackers: &mut Vec<String>, seen: &mut HashSet<String>) {
    if trackers.len() >= MAX_TRACKERS {
        return;
    }
    let trimmed = raw.trim();
    if is_safe_tracker_url(trimmed) && seen.insert(trimmed.to_string()) {
        trackers.push(trimmed.to_string());
    }
}

fn is_public_tracker_host(raw_host: &str) -> bool {
    let stripped = raw_host
        .trim()
        .trim_start_matches('[')
        .trim_end_matches(']')
        .trim_end_matches('.')
        .to_ascii_lowercase();

    if stripped.is_empty() || stripped.contains('%') {
        return false;
    }

    // Direct standard IPv4 or IPv6 literal
    if let Ok(ip) = stripped.parse::<IpAddr>() {
        return !is_forbidden_ip(ip);
    }

    // Catch legacy/obscured IPv4 formats (decimal integer, hex 0x..., octal 0177.0.0.1, shorthand 127.1)
    if let Some(ip) = parse_legacy_ipv4(&stripped) {
        return !is_forbidden_ipv4(ip);
    }

    // Must be a valid hostname with at least one dot (reject single-label hosts like "localhost", "intranet")
    if !stripped.contains('.') {
        return false;
    }

    // Reject reserved local / internal suffixes
    const FORBIDDEN_SUFFIXES: &[&str] = &[
        "localhost",
        "local",
        "localdomain",
        "lan",
        "home",
        "internal",
        "arpa",
        "invalid",
    ];
    for suffix in FORBIDDEN_SUFFIXES {
        if stripped == *suffix || stripped.ends_with(&format!(".{suffix}")) {
            return false;
        }
    }

    true
}

fn is_forbidden_ip(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => is_forbidden_ipv4(v4),
        IpAddr::V6(v6) => is_forbidden_ipv6(v6),
    }
}

fn is_forbidden_ipv4(v4: Ipv4Addr) -> bool {
    let [a, b, c, _d] = v4.octets();
    // 0.0.0.0/8, 10.0.0.0/8, 127.0.0.0/8
    if a == 0 || a == 10 || a == 127 {
        return true;
    }
    // 169.254.0.0/16 (link-local / cloud metadata)
    if a == 169 && b == 254 {
        return true;
    }
    // 172.16.0.0/12
    if a == 172 && (16..=31).contains(&b) {
        return true;
    }
    // 192.168.0.0/16
    if a == 192 && b == 168 {
        return true;
    }
    // 100.64.0.0/10 (CGNAT)
    if a == 100 && (64..=127).contains(&b) {
        return true;
    }
    // 198.18.0.0/15 (benchmarking)
    if a == 198 && (b == 18 || b == 19) {
        return true;
    }
    // 192.0.0.0/24, 192.0.2.0/24, 198.51.100.0/24, 203.0.113.0/24, 192.88.99.0/24
    if (a == 192 && b == 0 && (c == 0 || c == 2))
        || (a == 198 && b == 51 && c == 100)
        || (a == 203 && b == 0 && c == 113)
        || (a == 192 && b == 88 && c == 99)
    {
        return true;
    }
    // 224.0.0.0/4 multicast & 240.0.0.0/4 reserved / broadcast
    if a >= 224 {
        return true;
    }
    false
}

fn is_forbidden_ipv6(v6: Ipv6Addr) -> bool {
    let segs = v6.segments();
    let octets = v6.octets();

    // :: and ::1
    if v6.is_unspecified() || v6.is_loopback() {
        return true;
    }
    // Multicast ff00::/8
    if octets[0] == 0xFF {
        return true;
    }
    // Link-local fe80::/10
    if octets[0] == 0xFE && (octets[1] & 0xC0) == 0x80 {
        return true;
    }
    // Unique local fc00::/7
    if (octets[0] & 0xFE) == 0xFC {
        return true;
    }
    // Discard 100::/64, Doc 2001:db8::/32, local NAT64 64:ff9b:1::/48
    if (segs[0] == 0x0100 && segs[1] == 0 && segs[2] == 0 && segs[3] == 0)
        || (segs[0] == 0x2001 && segs[1] == 0x0DB8)
        || (segs[0] == 0x0064 && segs[1] == 0xFF9B && segs[2] == 0x0001)
    {
        return true;
    }
    // IPv4-mapped (::ffff:a.b.c.d), IPv4-compatible (::a.b.c.d),
    // IPv4-translated (::ffff:0:a.b.c.d), NAT64 (64:ff9b::a.b.c.d)
    let mapped = segs[0..5] == [0, 0, 0, 0, 0] && segs[5] == 0xFFFF;
    let compatible = segs[0..6] == [0, 0, 0, 0, 0, 0];
    let translated = segs[0..4] == [0, 0, 0, 0] && segs[4] == 0xFFFF && segs[5] == 0;
    let nat64 = segs[0] == 0x0064 && segs[1] == 0xFF9B && segs[2..6] == [0, 0, 0, 0];

    if mapped || compatible || translated || nat64 {
        let embedded = Ipv4Addr::new(octets[12], octets[13], octets[14], octets[15]);
        return is_forbidden_ipv4(embedded);
    }

    false
}

fn parse_legacy_ipv4(host: &str) -> Option<Ipv4Addr> {
    let parts: Vec<&str> = host.split('.').collect();
    if parts.is_empty() || parts.len() > 4 {
        return None;
    }
    let mut vals = Vec::with_capacity(parts.len());
    for part in &parts {
        if part.is_empty() {
            return None;
        }
        let val = if let Some(hex) = part.strip_prefix("0x").or_else(|| part.strip_prefix("0X")) {
            u32::from_str_radix(hex, 16).ok()?
        } else if part.len() > 1 && part.starts_with('0') {
            u32::from_str_radix(part, 8).ok()?
        } else {
            part.parse::<u32>().ok()?
        };
        vals.push(val);
    }

    let addr = match vals.as_slice() {
        [a] => *a,
        [a, b] if *a <= 0xFF && *b <= 0x00FF_FFFF => (*a << 24) | *b,
        [a, b, c] if *a <= 0xFF && *b <= 0xFF && *c <= 0xFFFF => (*a << 24) | (*b << 16) | *c,
        [a, b, c, d] if *a <= 0xFF && *b <= 0xFF && *c <= 0xFF && *d <= 0xFF => {
            (*a << 24) | (*b << 16) | (*c << 8) | *d
        }
        _ => return None,
    };

    Some(Ipv4Addr::from(addr))
}

fn decode_torrent_string(
    preferred: Option<&bencode::BencodeValue>,
    fallback: Option<&bencode::BencodeValue>,
) -> Option<String> {
    if let Some(s) = preferred.and_then(|v| v.as_str()) {
        if !s.is_empty() {
            return Some(s.to_string());
        }
    }
    let raw = fallback?.as_bytes()?;
    if let Ok(s) = std::str::from_utf8(raw) {
        return Some(s.to_string());
    }
    // Fallback for legacy non-UTF-8 torrent strings (Windows-1251/Latin1 lossy decode)
    Some(String::from_utf8_lossy(raw).into_owned())
}

pub(crate) fn percent_encode_query_value(value: &str) -> String {
    const HEX: &[u8; 16] = b"0123456789ABCDEF";
    let mut out = String::with_capacity(value.len());
    for byte in value.bytes() {
        let is_unreserved = byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_' | b'.' | b'~');
        if is_unreserved {
            out.push(byte as char);
        } else {
            out.push('%');
            out.push(HEX[(byte >> 4) as usize] as char);
            out.push(HEX[(byte & 0x0F) as usize] as char);
        }
    }
    out
}
