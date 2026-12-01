use crate::{
    media::{
        cache::MediaMetadataCache,
        platforms::{host_matches_domain, MediaPlatform},
        MediaError,
    },
    platform::SecretStore,
};
use sha2::{Digest, Sha256};
use std::{
    fs::{self, OpenOptions},
    io::Write,
    path::{Path, PathBuf},
    sync::Arc,
};
use uuid::Uuid;

/// Maximum accepted cookie text size (32 KiB).
pub const MAX_COOKIE_BYTES: usize = 32 * 1024;

/// Filtered Netscape `cookies.txt` result.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CookieFilterResult {
    pub text: String,
    pub accepted: usize,
    pub rejected: usize,
}

/// Ephemeral `0600` cookie file passed to `yt-dlp --cookies` and deleted automatically on drop.
#[derive(Debug)]
pub struct TempCookieFile {
    path: PathBuf,
}

impl TempCookieFile {
    pub fn path(&self) -> &Path {
        &self.path
    }
}

impl Drop for TempCookieFile {
    fn drop(&mut self) {
        let _ = fs::remove_file(&self.path);
    }
}

/// Computes a deterministic UUID key for a platform family in `SecretStore`.
pub fn cookie_account_id(family: &str) -> Uuid {
    let canonical = MediaPlatform::from_family(family)
        .map(MediaPlatform::family)
        .unwrap_or(family);
    let mut hasher = Sha256::new();
    hasher.update(b"down-done-media-cookies:");
    hasher.update(canonical.as_bytes());
    let digest = hasher.finalize();
    let mut bytes = [0u8; 16];
    bytes.copy_from_slice(&digest[..16]);
    // Set RFC 4122 version 5 and variant bits so the UUID is canonical.
    bytes[6] = (bytes[6] & 0x0f) | 0x50;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    Uuid::from_bytes(bytes)
}

/// Validates and filters Netscape `cookies.txt` content to only the allowed domains of `platform`.
pub fn filter_netscape_cookies(
    raw: &str,
    platform: MediaPlatform,
) -> Result<CookieFilterResult, MediaError> {
    let normalized = raw.replace("\r\n", "\n").replace('\r', "\n");
    if normalized.contains('\0') {
        return Err(MediaError::CookiesInvalid(
            "the file contains binary data.".into(),
        ));
    }
    if normalized.len() > MAX_COOKIE_BYTES {
        return Err(MediaError::CookiesInvalid(format!(
            "file exceeds {} KB. Export cookies only for the required domain.",
            MAX_COOKIE_BYTES / 1024
        )));
    }

    let looks_like_netscape = normalized.contains("Netscape HTTP Cookie File")
        || normalized.contains("HTTP Cookie File")
        || normalized
            .lines()
            .any(|line| line.split('\t').count() >= 7);
    if !looks_like_netscape {
        return Err(MediaError::CookiesInvalid(
            "expected Netscape cookies.txt format (7 tab-separated fields).".into(),
        ));
    }

    let allowed_domains = platform.allowed_cookie_domains();
    let mut kept = Vec::new();
    let mut accepted = 0usize;
    let mut rejected = 0usize;

    for line in normalized.split('\n') {
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        // Drop exporter comments (they may contain local paths), keeping only `#HttpOnly_` entries.
        if trimmed.starts_with('#') && !trimmed.starts_with("#HttpOnly_") {
            continue;
        }

        let (is_http_only, body) = match line.strip_prefix("#HttpOnly_") {
            Some(rest) => (true, rest),
            None => (false, line),
        };

        let fields: Vec<&str> = body.split('\t').collect();
        if fields.len() < 7 {
            rejected += 1;
            continue;
        }

        let domain_field = fields[0].trim().to_ascii_lowercase();
        let Some(host) = normalized_cookie_host(&domain_field) else {
            rejected += 1;
            continue;
        };

        let matched = allowed_domains
            .iter()
            .any(|allowed| host_matches_domain(&host, allowed));
        if !matched {
            rejected += 1;
            continue;
        }

        if is_http_only {
            kept.push(format!("#HttpOnly_{body}"));
        } else {
            kept.push(body.to_string());
        }
        accepted += 1;
    }

    if accepted == 0 {
        let domains = allowed_domains.join(", ");
        return Err(MediaError::CookiesInvalid(format!(
            "no cookies found for {} domains ({domains}).",
            platform.display_name()
        )));
    }

    let mut text = String::from("# Netscape HTTP Cookie File\n");
    for line in &kept {
        text.push_str(line);
        text.push('\n');
    }
    if text.len() > MAX_COOKIE_BYTES {
        return Err(MediaError::CookiesInvalid(format!(
            "filtered file exceeds {} KB.",
            MAX_COOKIE_BYTES / 1024
        )));
    }

    Ok(CookieFilterResult {
        text,
        accepted,
        rejected,
    })
}

fn normalized_cookie_host(field: &str) -> Option<String> {
    let host = field.trim_matches('.');
    if host.is_empty() || host.contains('/') || host.contains(' ') || host.contains('\t') {
        return None;
    }
    Some(host.to_string())
}

/// Manages per-platform-family Netscape cookies in `SecretStore` and materializes
/// ephemeral `0600` cookie files for `yt-dlp`.
pub struct MediaCookieStore {
    secret_store: Arc<dyn SecretStore>,
    cache: Option<Arc<MediaMetadataCache>>,
}

impl MediaCookieStore {
    pub fn new(secret_store: Arc<dyn SecretStore>) -> Self {
        Self {
            secret_store,
            cache: None,
        }
    }

    pub fn with_cache(
        secret_store: Arc<dyn SecretStore>,
        cache: Arc<MediaMetadataCache>,
    ) -> Self {
        Self {
            secret_store,
            cache: Some(cache),
        }
    }

    /// Parses and filters Netscape `cookies.txt` to `family`'s allowed domains, stores it
    /// in `SecretStore`, invalidates the metadata cache family, and returns the accepted count.
    pub fn import_cookies(&self, family: &str, netscape_text: &str) -> Result<usize, MediaError> {
        let platform =
            MediaPlatform::from_family(family).ok_or(MediaError::UnsupportedPlatform)?;
        let filtered = filter_netscape_cookies(netscape_text, platform)?;
        let key = cookie_account_id(platform.family());
        self.secret_store
            .save_token(&filtered.text, key)
            .map_err(|e| MediaError::Store(e.to_string()))?;
        if let Some(cache) = &self.cache {
            cache.invalidate_family(platform.family());
        }
        Ok(filtered.accepted)
    }

    pub fn read_filtered_cookies(&self, family: &str) -> Result<Option<String>, MediaError> {
        let platform =
            MediaPlatform::from_family(family).ok_or(MediaError::UnsupportedPlatform)?;
        let key = cookie_account_id(platform.family());
        let raw = self
            .secret_store
            .read_token(key)
            .map_err(|e| MediaError::Store(e.to_string()))?;
        let Some(raw) = raw.filter(|s| !s.is_empty()) else {
            return Ok(None);
        };
        // Defense in depth: always re-filter upon read.
        match filter_netscape_cookies(&raw, platform) {
            Ok(filtered) if filtered.accepted > 0 => Ok(Some(filtered.text)),
            _ => Ok(None),
        }
    }

    pub fn has_cookies(&self, family: &str) -> Result<bool, MediaError> {
        Ok(self.read_filtered_cookies(family)?.is_some())
    }

    pub fn list_cookie_families(&self) -> Result<Vec<String>, MediaError> {
        let mut present = Vec::new();
        for family in MediaPlatform::FAMILIES {
            if self.has_cookies(family)? {
                present.push(family.to_string());
            }
        }
        Ok(present)
    }

    pub fn delete_cookies(&self, family: &str) -> Result<(), MediaError> {
        let platform =
            MediaPlatform::from_family(family).ok_or(MediaError::UnsupportedPlatform)?;
        let key = cookie_account_id(platform.family());
        self.secret_store
            .delete_token(key)
            .map_err(|e| MediaError::Store(e.to_string()))?;
        if let Some(cache) = &self.cache {
            cache.invalidate_family(platform.family());
        }
        Ok(())
    }

    /// Writes an ephemeral `0600` cookie file inside `temp_dir` if cookies exist for `family`.
    /// The file is automatically removed when `TempCookieFile` is dropped.
    pub fn materialize_temp_cookie_file(
        &self,
        family: &str,
        temp_dir: &Path,
    ) -> Result<Option<TempCookieFile>, MediaError> {
        let Some(cookies) = self.read_filtered_cookies(family)? else {
            return Ok(None);
        };

        ensure_private_dir(temp_dir)?;
        let path = temp_dir.join(format!(
            "cookies-{}-{}.txt",
            std::process::id(),
            Uuid::new_v4()
        ));

        let mut options = OpenOptions::new();
        options.write(true).create_new(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            options.mode(0o600);
        }

        let mut file = options
            .open(&path)
            .map_err(|e| MediaError::Io(e.to_string()))?;
        file.write_all(cookies.as_bytes())
            .and_then(|()| file.flush())
            .and_then(|()| file.sync_all())
            .map_err(|e| {
                let _ = fs::remove_file(&path);
                MediaError::Io(e.to_string())
            })?;

        Ok(Some(TempCookieFile { path }))
    }
}

pub(crate) fn ensure_private_dir(dir: &Path) -> Result<(), MediaError> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::DirBuilderExt;
        let mut builder = fs::DirBuilder::new();
        builder
            .recursive(true)
            .mode(0o700)
            .create(dir)
            .map_err(|e| MediaError::Io(e.to_string()))?;
    }
    #[cfg(not(unix))]
    {
        fs::create_dir_all(dir).map_err(|e| MediaError::Io(e.to_string()))?;
    }
    Ok(())
}
