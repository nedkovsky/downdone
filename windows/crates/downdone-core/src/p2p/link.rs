//! Internet P2P share link parser and strict STUN-only ICE server policy.

use super::P2pError;
use serde::{Deserialize, Serialize};
use std::fmt;
use url::Url;

pub const DEFAULT_SIGNALING_ORIGIN: &str = "https://dd.denbych.com";
pub const DEFAULT_STUN_URL: &str = "stun:dd.denbych.com:3478";

const ALLOWED_WEB_HOSTS: &[&str] = &["dd.denbych.com", "downdone.denbych.com"];
const MAX_LINK_LEN: usize = 2048;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct P2pShareLink {
    pub session_id: String,
    pub secret: String,
    pub signaling_origin: String,
    pub canonical_web_url: String,
    pub deep_link_url: String,
}

impl P2pShareLink {
    /// Returns the link without `#secret` for safe logging and history persistence.
    pub fn redacted_url(&self) -> String {
        format!("{}/s/{}", self.signaling_origin, self.session_id)
    }
}

impl fmt::Display for P2pShareLink {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}", self.redacted_url())
    }
}

/// Parses and validates a DownDone Internet P2P share link.
///
/// Accepted formats:
/// - `https://dd.denbych.com/s/<id>#<secret>`
/// - `https://downdone.denbych.com/s/<id>#<secret>`
/// - `downdone://share?id=<id>#<secret>`
///
/// Strictly rejects non-HTTPS web URLs, unknown hosts, embedded credentials,
/// missing/invalid session IDs, and missing/invalid secrets.
pub fn parse_p2p_share_link(raw: &str) -> Result<P2pShareLink, P2pError> {
    let trimmed = raw.trim();
    if trimmed.is_empty() || trimmed.len() > MAX_LINK_LEN {
        return Err(P2pError::InvalidLink(
            "link is empty or exceeds maximum length".into(),
        ));
    }

    let url = Url::parse(trimmed)
        .map_err(|e| P2pError::InvalidLink(format!("malformed URL: {e}")))?;

    if !url.username().is_empty() || url.password().is_some() {
        return Err(P2pError::InvalidLink(
            "credentials in P2P share link are forbidden".into(),
        ));
    }

    let (session_id, signaling_origin) = match url.scheme() {
        "https" => {
            if url.port().is_some() {
                return Err(P2pError::InvalidLink(
                    "custom port is not permitted for signaling host".into(),
                ));
            }
            let host = url
                .host_str()
                .map(str::to_ascii_lowercase)
                .ok_or_else(|| P2pError::InvalidLink("missing host".into()))?;
            if !ALLOWED_WEB_HOSTS.contains(&host.as_str()) {
                return Err(P2pError::InvalidLink(format!(
                    "untrusted signaling host '{host}'"
                )));
            }

            let path = url.path();
            let id = path
                .strip_prefix("/s/")
                .ok_or_else(|| P2pError::InvalidLink("web share path must start with /s/".into()))?;
            if id.is_empty() || id.contains('/') {
                return Err(P2pError::InvalidLink(
                    "invalid session path segment".into(),
                ));
            }
            (id.to_string(), format!("https://{host}"))
        }
        "downdone" => {
            let host = url
                .host_str()
                .map(str::to_ascii_lowercase)
                .unwrap_or_default();
            if host != "share" {
                return Err(P2pError::InvalidLink(format!(
                    "unsupported downdone:// host '{host}'"
                )));
            }
            let id = url
                .query_pairs()
                .find(|(k, _)| k == "id")
                .map(|(_, v)| v.into_owned())
                .ok_or_else(|| {
                    P2pError::InvalidLink("missing 'id' query parameter in downdone://share link".into())
                })?;
            (id, DEFAULT_SIGNALING_ORIGIN.to_string())
        }
        scheme => {
            return Err(P2pError::InvalidLink(format!(
                "unsupported scheme '{scheme}' (only https and downdone are allowed)"
            )));
        }
    };

    validate_session_id(&session_id)?;

    let secret = url
        .fragment()
        .filter(|s| !s.is_empty())
        .ok_or(P2pError::MissingSecret)?
        .to_string();
    validate_secret(&secret)?;

    let canonical_web_url = format!("{DEFAULT_SIGNALING_ORIGIN}/s/{session_id}#{secret}");
    let deep_link_url = format!("downdone://share?id={session_id}#{secret}");

    Ok(P2pShareLink {
        session_id,
        secret,
        signaling_origin,
        canonical_web_url,
        deep_link_url,
    })
}

/// Validates ICE server URLs under DownDone's strict STUN-only policy.
///
/// Rejects:
/// - empty server lists
/// - any `turn:` or `turns:` relay server
/// - any non-`stun:` scheme
/// - embedded credentials (`@`), query strings (`?`), or invalid host/port syntax
pub fn validate_ice_servers(urls: &[String]) -> Result<(), P2pError> {
    if urls.is_empty() {
        return Err(P2pError::InvalidIceServer(
            "at least one STUN server URL is required".into(),
        ));
    }

    for raw in urls {
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            return Err(P2pError::InvalidIceServer(
                "ICE server URL cannot be empty".into(),
            ));
        }
        if trimmed
            .bytes()
            .any(|b| b <= 0x20 || b == 0x7F || b == b'@' || b == b'?' || b == b'#')
        {
            return Err(P2pError::InvalidIceServer(format!(
                "ICE server URL contains forbidden credentials or characters: '{trimmed}'"
            )));
        }

        let lower = trimmed.to_ascii_lowercase();
        if lower.starts_with("turn:") || lower.starts_with("turns:") {
            return Err(P2pError::RelayNotAllowed(trimmed.to_string()));
        }

        let rest = if lower.starts_with("stun:") {
            &trimmed[5..]
        } else {
            return Err(P2pError::InvalidIceServer(format!(
                "only stun: ICE servers are allowed, got '{trimmed}'"
            )));
        };

        if rest.is_empty() || rest.starts_with("//") {
            return Err(P2pError::InvalidIceServer(format!(
                "invalid STUN URI format: '{trimmed}'"
            )));
        }

        // Parse `<host>` or `<host>:<port>` or `[<ipv6>]:<port>`.
        let (host, port_opt) = if let Some(after_bracket) = rest.strip_prefix('[') {
            let close = after_bracket.find(']').ok_or_else(|| {
                P2pError::InvalidIceServer(format!("unclosed IPv6 bracket in '{trimmed}'"))
            })?;
            let host = &after_bracket[..close];
            let tail = &after_bracket[close + 1..];
            let port = if tail.is_empty() {
                None
            } else if let Some(p) = tail.strip_prefix(':') {
                Some(p)
            } else {
                return Err(P2pError::InvalidIceServer(format!(
                    "invalid port suffix in '{trimmed}'"
                )));
            };
            (host, port)
        } else if let Some((h, p)) = rest.rsplit_once(':') {
            (h, Some(p))
        } else {
            (rest, None)
        };

        if host.is_empty() || host.contains('/') {
            return Err(P2pError::InvalidIceServer(format!(
                "invalid STUN host in '{trimmed}'"
            )));
        }

        if let Some(port_str) = port_opt {
            let port = port_str.parse::<u16>().map_err(|_| {
                P2pError::InvalidIceServer(format!("invalid STUN port in '{trimmed}'"))
            })?;
            if port == 0 {
                return Err(P2pError::InvalidIceServer(format!(
                    "STUN port cannot be 0 in '{trimmed}'"
                )));
            }
        }
    }

    Ok(())
}

fn validate_session_id(id: &str) -> Result<(), P2pError> {
    if !(16..=64).contains(&id.len()) {
        return Err(P2pError::InvalidLink(format!(
            "session_id length {} must be within 16..=64",
            id.len()
        )));
    }
    if !id
        .bytes()
        .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
    {
        return Err(P2pError::InvalidLink(
            "session_id contains invalid characters".into(),
        ));
    }
    Ok(())
}

fn validate_secret(secret: &str) -> Result<(), P2pError> {
    if !(16..=128).contains(&secret.len()) {
        return Err(P2pError::InvalidLink(format!(
            "secret length {} must be within 16..=128",
            secret.len()
        )));
    }
    let trimmed = secret.trim_end_matches('=');
    if trimmed.is_empty()
        || !trimmed
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
    {
        return Err(P2pError::InvalidLink(
            "secret must be valid base64url".into(),
        ));
    }
    Ok(())
}
