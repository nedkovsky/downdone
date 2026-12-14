use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use base64::Engine as _;
use rand_core::{OsRng, RngCore};
use sha2::{Digest, Sha256};
use std::fmt;
use url::Url;

pub const DEFAULT_ORIGIN_URL: &str = "https://dd.denbych.com";

#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum SharedSpaceLinkError {
    #[error("invalid shared space URL")]
    InvalidUrl,
    #[error("unsupported URL scheme")]
    UnsupportedScheme,
    #[error("insecure origin (https required)")]
    InsecureOrigin,
    #[error("invalid space identifier")]
    InvalidSpaceIdentifier,
    #[error("invalid invite identifier")]
    InvalidInviteIdentifier,
    #[error("invite secret is forbidden in query parameters")]
    QuerySecretForbidden,
    #[error("missing or invalid invite secret fragment")]
    MissingOrInvalidSecret,
}

#[derive(Clone, PartialEq, Eq)]
pub struct SharedSpaceInviteLink {
    pub space_id: String,
    pub invite_id: String,
    pub secret_string: String,
    pub secret_bytes: Vec<u8>,
    pub origin_url: Url,
}

impl SharedSpaceInviteLink {
    pub fn redacted_url(&self) -> Url {
        let mut url = self.origin_url.clone();
        url.set_path(&format!("/space/{}", self.space_id));
        url.set_query(Some(&format!("i={}", self.invite_id)));
        url.set_fragment(None);
        url
    }

    pub fn shareable_url(&self) -> Url {
        let mut url = self.redacted_url();
        url.set_fragment(Some(&self.secret_string));
        url
    }

    pub fn deep_link_url(&self) -> Url {
        let mut url = Url::parse("downdone://space").expect("static downdone URL");
        url.set_query(Some(&format!("id={}&i={}", self.space_id, self.invite_id)));
        url.set_fragment(Some(&self.secret_string));
        url
    }

    pub fn invite_secret_hash_hex(&self) -> String {
        let digest = Sha256::digest(&self.secret_bytes);
        let mut hex = String::with_capacity(64);
        for b in digest {
            hex.push_str(&format!("{b:02x}"));
        }
        hex
    }

    pub fn generate(
        space_id: &str,
        invite_id: &str,
        origin_raw: Option<&str>,
        allow_loopback: bool,
    ) -> Result<Self, SharedSpaceLinkError> {
        validate_id(space_id, 8, 128, SharedSpaceLinkError::InvalidSpaceIdentifier)?;
        validate_id(
            invite_id,
            4,
            128,
            SharedSpaceLinkError::InvalidInviteIdentifier,
        )?;
        let origin_candidate = Url::parse(origin_raw.unwrap_or(DEFAULT_ORIGIN_URL))
            .map_err(|_| SharedSpaceLinkError::InvalidUrl)?;
        let origin_url = normalize_origin(&origin_candidate, allow_loopback)?;
        let mut secret_bytes = vec![0u8; 32];
        OsRng.fill_bytes(&mut secret_bytes);
        let secret_string = URL_SAFE_NO_PAD.encode(&secret_bytes);
        Ok(Self {
            space_id: space_id.to_string(),
            invite_id: invite_id.to_string(),
            secret_string,
            secret_bytes,
            origin_url,
        })
    }

    pub fn parse(raw: &str, allow_loopback: bool) -> Result<Self, SharedSpaceLinkError> {
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            return Err(SharedSpaceLinkError::InvalidUrl);
        }
        let url = Url::parse(trimmed).map_err(|_| SharedSpaceLinkError::InvalidUrl)?;

        for (k, _) in url.query_pairs() {
            let lower = k.to_ascii_lowercase();
            if lower == "secret" || lower == "token" || lower == "key" {
                return Err(SharedSpaceLinkError::QuerySecretForbidden);
            }
        }

        let scheme = url.scheme().to_ascii_lowercase();
        let space_id: String;
        let invite_id: String;
        let origin_url: Url;

        if scheme == "downdone" {
            if url.host_str().map(|h| h.to_ascii_lowercase()).as_deref() != Some("space") {
                return Err(SharedSpaceLinkError::UnsupportedScheme);
            }
            let id_val = url
                .query_pairs()
                .find(|(k, _)| k == "id")
                .map(|(_, v)| v.to_string())
                .ok_or(SharedSpaceLinkError::InvalidSpaceIdentifier)?;
            let inv_val = url
                .query_pairs()
                .find(|(k, _)| k == "i")
                .map(|(_, v)| v.to_string())
                .ok_or(SharedSpaceLinkError::InvalidInviteIdentifier)?;
            validate_id(&id_val, 8, 128, SharedSpaceLinkError::InvalidSpaceIdentifier)?;
            validate_id(
                &inv_val,
                4,
                128,
                SharedSpaceLinkError::InvalidInviteIdentifier,
            )?;
            space_id = id_val;
            invite_id = inv_val;

            if let Some((_, origin_raw)) = url.query_pairs().find(|(k, _)| k == "origin") {
                let parsed_origin =
                    Url::parse(&origin_raw).map_err(|_| SharedSpaceLinkError::InvalidUrl)?;
                origin_url = normalize_origin(&parsed_origin, allow_loopback)?;
            } else {
                origin_url = Url::parse(DEFAULT_ORIGIN_URL).expect("default origin URL");
            }
        } else if scheme == "https" || scheme == "http" {
            origin_url = normalize_origin(&url, allow_loopback)?;
            let path = url.path();
            let rest = path
                .strip_prefix("/space/")
                .ok_or(SharedSpaceLinkError::InvalidSpaceIdentifier)?;
            if rest.contains('/') {
                return Err(SharedSpaceLinkError::InvalidSpaceIdentifier);
            }
            validate_id(rest, 8, 128, SharedSpaceLinkError::InvalidSpaceIdentifier)?;
            let inv_val = url
                .query_pairs()
                .find(|(k, _)| k == "i")
                .map(|(_, v)| v.to_string())
                .ok_or(SharedSpaceLinkError::InvalidInviteIdentifier)?;
            validate_id(
                &inv_val,
                4,
                128,
                SharedSpaceLinkError::InvalidInviteIdentifier,
            )?;
            space_id = rest.to_string();
            invite_id = inv_val;
        } else {
            return Err(SharedSpaceLinkError::UnsupportedScheme);
        }

        let fragment = url
            .fragment()
            .filter(|f| !f.is_empty())
            .ok_or(SharedSpaceLinkError::MissingOrInvalidSecret)?;
        let secret_bytes = URL_SAFE_NO_PAD
            .decode(fragment)
            .map_err(|_| SharedSpaceLinkError::MissingOrInvalidSecret)?;
        if secret_bytes.len() < 32 {
            return Err(SharedSpaceLinkError::MissingOrInvalidSecret);
        }

        Ok(Self {
            space_id,
            invite_id,
            secret_string: fragment.to_string(),
            secret_bytes,
            origin_url,
        })
    }
}

impl fmt::Display for SharedSpaceInviteLink {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}", self.redacted_url())
    }
}

impl fmt::Debug for SharedSpaceInviteLink {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "SharedSpaceInviteLink({})", self.redacted_url())
    }
}

fn normalize_origin(url: &Url, allow_loopback: bool) -> Result<Url, SharedSpaceLinkError> {
    let scheme = url.scheme().to_ascii_lowercase();
    let host = url
        .host_str()
        .map(|h| h.to_ascii_lowercase())
        .filter(|h| !h.is_empty())
        .ok_or(SharedSpaceLinkError::InvalidUrl)?;
    if !url.username().is_empty() || url.password().is_some() {
        return Err(SharedSpaceLinkError::InsecureOrigin);
    }
    if scheme == "http" {
        if !allow_loopback || !is_loopback_host(&host) {
            return Err(SharedSpaceLinkError::InsecureOrigin);
        }
    } else if scheme != "https" {
        return Err(SharedSpaceLinkError::UnsupportedScheme);
    }

    let origin_str = match url.port() {
        Some(port) => format!("{scheme}://{host}:{port}"),
        None => format!("{scheme}://{host}"),
    };
    Url::parse(&origin_str).map_err(|_| SharedSpaceLinkError::InvalidUrl)
}

fn is_loopback_host(host: &str) -> bool {
    matches!(host, "127.0.0.1" | "localhost" | "::1" | "[::1]")
}

fn validate_id(
    value: &str,
    min_len: usize,
    max_len: usize,
    err: SharedSpaceLinkError,
) -> Result<(), SharedSpaceLinkError> {
    if value.len() < min_len || value.len() > max_len {
        return Err(err);
    }
    if !value
        .chars()
        .all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_')
    {
        return Err(err);
    }
    Ok(())
}
