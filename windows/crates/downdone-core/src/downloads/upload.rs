//! Upload path policy and permission classification shared by the enqueue
//! command, rclone execution, and the local-folder (iCloud Drive) engine.
//!
//! Uploads only ever copy local items into a remote directory. They never
//! sync, move, or delete local data, and remote deletion is never used.

use std::{
    collections::BTreeMap,
    fs,
    io::ErrorKind,
    path::{Path, PathBuf},
};

/// Stable, non-localized marker returned by an engine when a provider rejects
/// an upload for missing write permission. The manager keys reconnect UI off
/// this marker instead of matching human-readable provider text.
pub const UPLOAD_PERMISSION_DENIED_MARKER: &str = "downdone.upload.permission_denied";
pub const UPLOAD_PERMISSION_DENIED_MESSAGE: &str =
    "Uploading is not allowed for this account. Reconnect it and grant write access.";

#[derive(Debug, thiserror::Error, PartialEq, Eq)]
pub enum UploadPathError {
    #[error("invalid remote name for upload")]
    InvalidRemoteName,
    #[error("invalid upload destination path")]
    InvalidRemotePath,
    #[error("invalid file or folder name for upload")]
    InvalidItemName,
    #[error("the selected local file or folder is unavailable")]
    MissingLocalSource,
    #[error("the selected local file or folder changed and can no longer be uploaded")]
    LocalSourceChanged,
    #[error("symbolic links cannot be uploaded")]
    SymbolicLink,
    #[error("the destination folder is outside the connected storage")]
    DestinationOutsideStorage,
}

/// Whether the saved authorization for an account can write to the cloud.
/// Derived from the options stored when the account was connected, never from
/// current code defaults: an old read-only token is not silently treated as
/// upgraded just because new connections request write scopes.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CloudUploadAuthorizationState {
    Available,
    RequiresReconnect,
    Unknown,
    Unsupported,
}

impl CloudUploadAuthorizationState {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Available => "available",
            Self::RequiresReconnect => "requiresReconnect",
            Self::Unknown => "unknown",
            Self::Unsupported => "unsupported",
        }
    }

    pub fn permits_upload_attempt(self) -> bool {
        matches!(self, Self::Available | Self::Unknown)
    }
}

pub fn upload_authorization_state(
    provider_id: &str,
    options: &BTreeMap<String, String>,
) -> CloudUploadAuthorizationState {
    match provider_id {
        "google-drive" => {
            let raw = options
                .get("scope")
                .map(|v| v.to_ascii_lowercase())
                .unwrap_or_default();
            if raw.is_empty() {
                return CloudUploadAuthorizationState::Unknown;
            }
            let scopes: Vec<&str> = raw
                .split(|c: char| c == ',' || c.is_whitespace())
                .filter(|s| !s.is_empty())
                .collect();
            if scopes.iter().any(|s| *s == "drive" || *s == "drive.file") {
                return CloudUploadAuthorizationState::Available;
            }
            if scopes.iter().any(|s| s.starts_with("drive.")) {
                return CloudUploadAuthorizationState::RequiresReconnect;
            }
            CloudUploadAuthorizationState::Unknown
        }
        "onedrive" => {
            let raw = options
                .get("access_scopes")
                .map(|v| v.to_ascii_lowercase())
                .unwrap_or_default();
            if raw.is_empty() {
                return CloudUploadAuthorizationState::Unknown;
            }
            if raw.contains("files.readwrite") {
                return CloudUploadAuthorizationState::Available;
            }
            if raw.contains("files.read") {
                return CloudUploadAuthorizationState::RequiresReconnect;
            }
            CloudUploadAuthorizationState::Unknown
        }
        "dropbox" | "yandex-disk" | "icloud-drive" | "rclone" => {
            CloudUploadAuthorizationState::Available
        }
        _ => CloudUploadAuthorizationState::Unsupported,
    }
}

pub fn validate_remote_name(raw: &str) -> Result<String, UploadPathError> {
    let value = raw.trim();
    if value.is_empty() {
        return Ok(String::new());
    }
    if value.contains([':', '/', '\\', '[', ']', '\n', '\r', '\0']) {
        return Err(UploadPathError::InvalidRemoteName);
    }
    Ok(value.to_string())
}

pub fn validate_remote_path(raw: &str) -> Result<String, UploadPathError> {
    let trimmed = raw.trim_matches('/');
    if trimmed.contains(['\\', '\n', '\r', '\0']) {
        return Err(UploadPathError::InvalidRemotePath);
    }
    if trimmed.is_empty() {
        return Ok(String::new());
    }
    for component in trimmed.split('/') {
        validate_item_name(component)?;
    }
    Ok(trimmed.to_string())
}

pub fn validate_item_name(raw: &str) -> Result<String, UploadPathError> {
    if raw.is_empty()
        || raw == "."
        || raw == ".."
        || raw.contains(['/', '\\', ':', '\n', '\r', '\0'])
    {
        return Err(UploadPathError::InvalidItemName);
    }
    Ok(raw.to_string())
}

pub fn destination_remote_path(parent: &str, item_name: &str) -> Result<String, UploadPathError> {
    let parent = validate_remote_path(parent)?;
    let name = validate_item_name(item_name)?;
    Ok(if parent.is_empty() {
        name
    } else {
        format!("{parent}/{name}")
    })
}

/// Final `REMOTE:path` spec for execution. The remote name is mandatory here:
/// persisted or retried jobs must not turn a malformed destination into a
/// local backend spec that escapes the configured remote root.
pub fn upload_destination_spec(remote_name: &str, path: &str) -> Result<String, UploadPathError> {
    let remote = validate_remote_name(remote_name)?;
    if remote.is_empty() {
        return Err(UploadPathError::InvalidRemoteName);
    }
    let path = validate_remote_path(path)?;
    Ok(if path.is_empty() {
        format!("{remote}:")
    } else {
        format!("{remote}:{path}")
    })
}

/// Display helper for local-folder connections that have no rclone remote.
pub fn upload_destination_spec_optional(
    remote_name: &str,
    path: &str,
) -> Result<String, UploadPathError> {
    let remote = validate_remote_name(remote_name)?;
    let path = validate_remote_path(path)?;
    if remote.is_empty() {
        Ok(path)
    } else if path.is_empty() {
        Ok(format!("{remote}:"))
    } else {
        Ok(format!("{remote}:{path}"))
    }
}

pub fn validate_local_source(path: &Path, is_directory: bool) -> Result<(), UploadPathError> {
    let metadata = fs::symlink_metadata(path).map_err(|_| UploadPathError::MissingLocalSource)?;
    if metadata.file_type().is_symlink() {
        return Err(UploadPathError::SymbolicLink);
    }
    if is_directory {
        if !metadata.is_dir() {
            return Err(UploadPathError::LocalSourceChanged);
        }
        fs::read_dir(path).map_err(|_| UploadPathError::MissingLocalSource)?;
    } else {
        if !metadata.is_file() {
            return Err(UploadPathError::LocalSourceChanged);
        }
        fs::File::open(path).map_err(|_| UploadPathError::MissingLocalSource)?;
    }
    Ok(())
}

pub fn local_source_is_directory(path: &Path) -> Result<bool, UploadPathError> {
    let metadata = fs::symlink_metadata(path).map_err(|_| UploadPathError::MissingLocalSource)?;
    if metadata.file_type().is_symlink() {
        return Err(UploadPathError::SymbolicLink);
    }
    Ok(metadata.is_dir())
}

/// Total bytes that will be copied. Nested symlinks are skipped, matching
/// rclone's safe upload behavior; empty directories still count as zero.
pub fn local_item_size(path: &Path, is_directory: bool) -> Option<i64> {
    if !is_directory {
        return fs::symlink_metadata(path)
            .ok()
            .filter(|m| !m.file_type().is_symlink() && m.is_file())
            .and_then(|m| i64::try_from(m.len()).ok());
    }
    let mut total: i64 = 0;
    let mut stack = vec![path.to_path_buf()];
    while let Some(dir) = stack.pop() {
        let entries = fs::read_dir(&dir).ok()?;
        for entry in entries.flatten() {
            let path = entry.path();
            let metadata = match fs::symlink_metadata(&path) {
                Ok(value) => value,
                Err(error) if error.kind() == ErrorKind::NotFound => continue,
                Err(_) => return None,
            };
            if metadata.file_type().is_symlink() {
                continue;
            }
            if metadata.is_dir() {
                stack.push(path);
            } else if metadata.is_file() {
                total = total.saturating_add(i64::try_from(metadata.len()).unwrap_or(0));
            }
        }
    }
    Some(total)
}

/// Quota and disk-full errors are not authorization failures and must not tell
/// the user to reconnect. Check them first because providers often phrase them
/// with the word "insufficient".
pub fn is_upload_permission_message(raw: &str) -> bool {
    let text = raw.to_ascii_lowercase();
    const NON_PERMISSION_MARKERS: &[&str] = &[
        "insufficient storage",
        "insufficient space",
        "insufficient disk",
        "insufficient quota",
        "quota exceeded",
        "storage quota",
        "no space left",
        "disk full",
        "not enough space",
        "out of space",
    ];
    if NON_PERMISSION_MARKERS.iter().any(|m| text.contains(m)) {
        return false;
    }
    const MARKERS: &[&str] = &[
        "insufficient_permissions",
        "insufficient permissions",
        "insufficient authentication scopes",
        "insufficient_scope",
        "access_denied",
        "access denied",
        "permission denied",
        "does not have permission",
        "write access",
        "forbidden",
    ];
    if MARKERS.iter().any(|m| text.contains(m)) {
        return true;
    }
    text.split(|c: char| !c.is_ascii_digit())
        .any(|part| part == "403")
}

/// Resolves a destination path inside a connected local folder, rejecting
/// traversal and canonical escapes.
pub fn resolve_local_destination(root: &Path, destination_path: &str) -> std::io::Result<PathBuf> {
    let safe = validate_remote_path(destination_path)
        .map_err(|e| std::io::Error::new(ErrorKind::InvalidInput, e))?;
    let mut parent = root.to_path_buf();
    let mut components = safe.split('/').peekable();
    while let Some(component) = components.next() {
        if components.peek().is_none() {
            break;
        }
        parent.push(component);
    }
    let parent = dunce::canonicalize(&parent)?;
    if !parent.starts_with(root) {
        return Err(std::io::Error::new(
            ErrorKind::PermissionDenied,
            UploadPathError::DestinationOutsideStorage,
        ));
    }
    let name = safe.rsplit('/').next().unwrap_or_default();
    Ok(parent.join(name))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicU64, Ordering};

    static COUNTER: AtomicU64 = AtomicU64::new(0);

    fn temp_dir() -> PathBuf {
        let path = std::env::temp_dir().join(format!(
            "downdone-upload-policy-{}-{}",
            std::process::id(),
            COUNTER.fetch_add(1, Ordering::SeqCst)
        ));
        let _ = fs::remove_dir_all(&path);
        fs::create_dir_all(&path).unwrap();
        path
    }

    #[test]
    fn rejects_traversal_absolute_and_inline_backends() {
        assert!(validate_remote_name("YD").is_ok());
        for bad in ["YD:", "YD/x", "a\\b", "a\nb", "[x]", "a:b"] {
            assert!(validate_remote_name(bad).is_err(), "{bad:?}");
        }
        assert_eq!(validate_remote_path("/a/b/").unwrap(), "a/b");
        for bad in ["../escape", "a/../b", "a//b", "/a\\b", "a/\0b"] {
            assert!(validate_remote_path(bad).is_err(), "{bad:?}");
        }
        assert!(upload_destination_spec("", "a/b").is_err());
        assert!(upload_destination_spec(":local:", "a").is_err());
        assert_eq!(upload_destination_spec("YD", "a/b").unwrap(), "YD:a/b");
        assert_eq!(upload_destination_spec("YD", "").unwrap(), "YD:");
        assert_eq!(
            upload_destination_spec_optional("", "a/b").unwrap(),
            "a/b"
        );
    }

    #[test]
    fn detects_permissions_but_not_quota() {
        for message in [
            "403 Forbidden",
            "insufficient_permissions",
            "Insufficient authentication scopes",
            "provider said access denied",
        ] {
            assert!(is_upload_permission_message(message), "{message}");
        }
        for message in [
            "insufficient storage available",
            "quota exceeded",
            "no space left on device",
            "disk full",
        ] {
            assert!(!is_upload_permission_message(message), "{message}");
        }
    }

    #[test]
    fn sizes_local_sources_and_skips_nested_links() {
        let root = temp_dir();
        let source = root.join("folder");
        fs::create_dir_all(source.join("empty")).unwrap();
        fs::write(source.join("visible.txt"), b"hello").unwrap();
        fs::write(source.join(".hidden"), b"secret").unwrap();
        fs::write(source.join("юникод с пробелами.txt"), b"unicode").unwrap();
        #[cfg(unix)]
        std::os::unix::fs::symlink(source.join("visible.txt"), source.join("link")).unwrap();
        assert_eq!(local_item_size(&source, true), Some(5 + 6 + 7));
        assert!(validate_local_source(&source, true).is_ok());
        #[cfg(unix)]
        assert_eq!(
            validate_local_source(&source.join("link"), false),
            Err(UploadPathError::SymbolicLink)
        );
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn authorization_state_uses_saved_options() {
        let readonly = BTreeMap::from([("scope".to_string(), "drive.readonly".to_string())]);
        assert_eq!(
            upload_authorization_state("google-drive", &readonly),
            CloudUploadAuthorizationState::RequiresReconnect
        );
        let drive = BTreeMap::from([("scope".to_string(), "drive".to_string())]);
        assert_eq!(
            upload_authorization_state("google-drive", &drive),
            CloudUploadAuthorizationState::Available
        );
        let old_one = BTreeMap::from([(
            "access_scopes".to_string(),
            "Files.Read Files.Read.All Sites.Read.All offline_access".to_string(),
        )]);
        assert_eq!(
            upload_authorization_state("onedrive", &old_one),
            CloudUploadAuthorizationState::RequiresReconnect
        );
        let new_one = BTreeMap::from([(
            "access_scopes".to_string(),
            "Files.ReadWrite Files.ReadWrite.All Sites.Read.All offline_access".to_string(),
        )]);
        assert_eq!(
            upload_authorization_state("onedrive", &new_one),
            CloudUploadAuthorizationState::Available
        );
        assert_eq!(
            upload_authorization_state("yandex-disk", &BTreeMap::new()),
            CloudUploadAuthorizationState::Available
        );
    }
}
