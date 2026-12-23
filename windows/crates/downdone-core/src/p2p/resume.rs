//! 6-hour P2P resume checkpoint store and tail-hash verification for DownDone-P2P-v1.

use super::{
    manifest::{constant_time_eq, hex_lower, open_regular_nofollow, P2pManifest, P2pReceiveSession},
    P2pError,
};
use crate::stores::replace_file;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    fs::{self, OpenOptions},
    io::{ErrorKind, Read, Seek, SeekFrom, Write},
    path::{Path, PathBuf},
    time::{SystemTime, UNIX_EPOCH},
};
use uuid::Uuid;

/// Maximum validity window for a P2P resume checkpoint (6 hours).
pub const P2P_RESUME_WINDOW_SECS: u64 = 6 * 3600;
/// Local retention window for persisted P2P resume checkpoints (30 days).
pub const P2P_LOCAL_RESUME_RETENTION_SECS: u64 = 30 * 24 * 3600;
/// Maximum number of trailing bytes hashed when validating a resume offset (64 KiB).
pub const P2P_TAIL_HASH_LEN: usize = 65_536;
/// Tightened receiver checkpoint byte interval (512 KiB).
pub const P2P_CHECKPOINT_INTERVAL_BYTES: u64 = 512 * 1024;
/// Tightened receiver checkpoint time interval (2 seconds).
pub const P2P_CHECKPOINT_INTERVAL_SECS: u64 = 2;

/// Persisted state allowing an interrupted P2P receive session to resume within 6 hours.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct P2pResumeCheckpoint {
    pub session_id: String,
    pub resume_token_hex: String,
    pub resume_auth_key_hex: String,
    pub manifest: P2pManifest,
    pub destination_dir: PathBuf,
    pub staging_dir: PathBuf,
    pub completed_file_ids: Vec<u32>,
    pub current_file_id: Option<u32>,
    pub current_file_offset: u64,
    pub created_at_unix: u64,
    pub expires_at_unix: u64,
}

impl P2pResumeCheckpoint {
    /// Returns `true` if this checkpoint has expired at `now_unix`.
    pub fn is_expired_at(&self, now_unix: u64) -> bool {
        now_unix >= self.expires_at_unix
    }

    /// Returns `true` if this checkpoint has expired relative to the current wall clock.
    pub fn is_expired(&self) -> bool {
        self.is_expired_at(now_unix_secs())
    }
}

/// Atomic disk store for P2P resume checkpoints under `<app_support>/p2p-resume/<session_id>.json`.
#[derive(Debug, Clone)]
pub struct P2pResumeStore {
    dir: PathBuf,
}

impl P2pResumeStore {
    pub fn new(app_support_dir: impl AsRef<Path>) -> Self {
        Self {
            dir: app_support_dir.as_ref().join("p2p-resume"),
        }
    }

    pub fn dir(&self) -> &Path {
        &self.dir
    }

    pub fn checkpoint_path(&self, session_id: &str) -> Result<PathBuf, P2pError> {
        let sanitized = sanitize_session_id(session_id)?;
        Ok(self.dir.join(format!("{sanitized}.json")))
    }

    /// Persists a checkpoint atomically via `stores::replace_file` with `0600` permissions on Unix.
    pub fn save(&self, checkpoint: &P2pResumeCheckpoint) -> Result<(), P2pError> {
        let path = self.checkpoint_path(&checkpoint.session_id)?;
        ensure_private_dir(&self.dir)?;

        let bytes = serde_json::to_vec_pretty(checkpoint).map_err(|e| {
            P2pError::InvalidState(format!("failed to serialize P2P resume checkpoint: {e}"))
        })?;
        let temp = self.dir.join(format!(".downdone-resume-{}.tmp", Uuid::new_v4()));

        let write_result = (|| -> Result<(), P2pError> {
            let mut opts = OpenOptions::new();
            opts.write(true).create_new(true);
            #[cfg(unix)]
            {
                use std::os::unix::fs::OpenOptionsExt;
                opts.mode(0o600);
            }
            let mut file = opts.open(&temp)?;
            file.write_all(&bytes)?;
            file.flush()?;
            file.sync_all()?;
            drop(file);

            replace_file(&temp, &path)?;
            #[cfg(unix)]
            {
                if let Ok(dir_handle) = fs::File::open(&self.dir) {
                    let _ = dir_handle.sync_all();
                }
            }
            Ok(())
        })();

        if write_result.is_err() {
            let _ = fs::remove_file(&temp);
        }
        write_result
    }

    /// Loads a checkpoint for `session_id`. Returns `Ok(None)` if missing or expired;
    /// expired checkpoints are deleted from disk automatically.
    pub fn load(&self, session_id: &str) -> Result<Option<P2pResumeCheckpoint>, P2pError> {
        self.load_at(session_id, now_unix_secs())
    }

    /// Loads a checkpoint evaluated against an explicit Unix timestamp (seconds).
    pub fn load_at(
        &self,
        session_id: &str,
        now_unix: u64,
    ) -> Result<Option<P2pResumeCheckpoint>, P2pError> {
        let path = self.checkpoint_path(session_id)?;
        let bytes = match fs::read(&path) {
            Ok(bytes) => bytes,
            Err(err) if err.kind() == ErrorKind::NotFound => return Ok(None),
            Err(err) => return Err(P2pError::Io(err)),
        };

        let checkpoint: P2pResumeCheckpoint = serde_json::from_slice(&bytes).map_err(|e| {
            P2pError::InvalidState(format!("invalid P2P resume checkpoint JSON: {e}"))
        })?;

        if checkpoint.is_expired_at(now_unix) {
            remove_staging_dir_if_safe(&checkpoint.staging_dir);
            match fs::remove_file(&path) {
                Ok(()) => {}
                Err(err) if err.kind() == ErrorKind::NotFound => {}
                Err(err) => return Err(P2pError::Io(err)),
            }
            return Ok(None);
        }

        Ok(Some(checkpoint))
    }

    /// Removes a checkpoint file for `session_id`, ignoring missing files.
    pub fn remove(&self, session_id: &str) -> Result<(), P2pError> {
        let path = self.checkpoint_path(session_id)?;
        match fs::remove_file(&path) {
            Ok(()) => Ok(()),
            Err(err) if err.kind() == ErrorKind::NotFound => Ok(()),
            Err(err) => Err(P2pError::Io(err)),
        }
    }

    /// Removes both a checkpoint JSON and its associated `.downdone-p2p-*` staging directory
    /// (for user cancellation / explicit discard, unlike termination).
    pub fn remove_with_staging(&self, session_id: &str) -> Result<(), P2pError> {
        let path = self.checkpoint_path(session_id)?;
        if let Ok(bytes) = fs::read(&path) {
            if let Ok(checkpoint) = serde_json::from_slice::<P2pResumeCheckpoint>(&bytes) {
                remove_staging_dir_if_safe(&checkpoint.staging_dir);
            }
        }
        self.remove(session_id)
    }

    /// Persists a checkpoint atomically and marks the active receive session so `.staging` is
    /// preserved on drop during graceful termination rather than deleted.
    pub fn preserve_for_termination(
        &self,
        session: &mut P2pReceiveSession,
        checkpoint: &P2pResumeCheckpoint,
    ) -> Result<(), P2pError> {
        self.save(checkpoint)?;
        session.keep_staging_on_drop(true);
        Ok(())
    }

    /// Deletes all expired checkpoint files in the store and returns the number removed.
    pub fn prune_expired(&self) -> Result<usize, P2pError> {
        self.prune_expired_at(now_unix_secs())
    }

    /// Deletes all checkpoint files expired at `now_unix` and returns the number removed.
    pub fn prune_expired_at(&self, now_unix: u64) -> Result<usize, P2pError> {
        let entries = match fs::read_dir(&self.dir) {
            Ok(entries) => entries,
            Err(err) if err.kind() == ErrorKind::NotFound => return Ok(0),
            Err(err) => return Err(P2pError::Io(err)),
        };

        let mut removed = 0usize;
        for entry in entries {
            let entry = entry?;
            let path = entry.path();
            if path.extension().and_then(|e| e.to_str()) != Some("json") {
                continue;
            }
            let meta = match fs::symlink_metadata(&path) {
                Ok(m) => m,
                Err(_) => continue,
            };
            if meta.file_type().is_symlink() || !meta.is_file() {
                continue;
            }
            let Ok(bytes) = fs::read(&path) else {
                continue;
            };
            let Ok(checkpoint) = serde_json::from_slice::<P2pResumeCheckpoint>(&bytes) else {
                continue;
            };
            if checkpoint.is_expired_at(now_unix) && fs::remove_file(&path).is_ok() {
                remove_staging_dir_if_safe(&checkpoint.staging_dir);
                removed += 1;
            }
        }

        Ok(removed)
    }
}

/// Computes the lowercase hex SHA-256 of the last `min(offset, P2P_TAIL_HASH_LEN)` bytes
/// ending at `offset` in a regular non-symlink file.
///
/// Returns `Ok(None)` when `offset == 0`.
pub fn compute_tail_hash(path: &Path, offset: u64) -> Result<Option<String>, P2pError> {
    if offset == 0 {
        return Ok(None);
    }

    let mut file = open_regular_nofollow(path)?;
    let file_len = file.metadata()?.len();
    if offset > file_len {
        return Err(P2pError::OutOfBounds(format!(
            "tail-hash offset {offset} exceeds file length {file_len}"
        )));
    }

    let tail_len = offset.min(P2P_TAIL_HASH_LEN as u64) as usize;
    let start = offset - tail_len as u64;
    file.seek(SeekFrom::Start(start))?;

    let mut buf = vec![0u8; tail_len];
    file.read_exact(&mut buf)?;

    let mut hasher = Sha256::new();
    hasher.update(&buf);
    Ok(Some(hex_lower(&hasher.finalize())))
}

/// Verifies a sender's source file against a receiver's claimed tail-hash at `offset`
/// using constant-time byte comparison.
pub fn verify_sender_tail_hash(
    source_path: &Path,
    offset: u64,
    expected_hex: &str,
) -> Result<bool, P2pError> {
    if offset == 0 {
        return Ok(expected_hex.trim().is_empty());
    }

    let expected_norm = expected_hex.trim().to_ascii_lowercase();
    if expected_norm.len() != 64 || !expected_norm.bytes().all(|b| b.is_ascii_hexdigit()) {
        return Ok(false);
    }

    let Some(actual) = compute_tail_hash(source_path, offset)? else {
        return Ok(false);
    };
    Ok(constant_time_eq(actual.as_bytes(), expected_norm.as_bytes()))
}

fn sanitize_session_id(raw: &str) -> Result<String, P2pError> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err(P2pError::InvalidState(
            "P2P resume session_id cannot be empty".into(),
        ));
    }

    let sanitized: String = trimmed
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || c == '-' || c == '_' {
                c
            } else {
                '_'
            }
        })
        .take(128)
        .collect();

    if sanitized.is_empty() || sanitized.chars().all(|c| c == '_') {
        return Err(P2pError::InvalidState(
            "P2P resume session_id contains no valid identifier characters".into(),
        ));
    }

    Ok(sanitized)
}

fn ensure_private_dir(dir: &Path) -> Result<(), P2pError> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::DirBuilderExt;
        let mut builder = fs::DirBuilder::new();
        builder.recursive(true).mode(0o700).create(dir)?;
    }
    #[cfg(not(unix))]
    {
        fs::create_dir_all(dir)?;
    }
    Ok(())
}

fn remove_staging_dir_if_safe(staging_dir: &Path) {
    let Some(name) = staging_dir.file_name().and_then(|n| n.to_str()) else {
        return;
    };
    if !name.starts_with(".downdone-p2p-") {
        return;
    }
    if let Ok(meta) = fs::symlink_metadata(staging_dir) {
        if !meta.file_type().is_symlink() && meta.is_dir() {
            let _ = fs::remove_dir_all(staging_dir);
        }
    }
}

fn now_unix_secs() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::p2p::P2pManifestFile;
    use tempfile::TempDir;

    #[test]
    fn termination_preserves_checkpoint_and_staging_while_remove_cleans_both() {
        assert_eq!(P2P_CHECKPOINT_INTERVAL_BYTES, 512 * 1024);
        assert_eq!(P2P_CHECKPOINT_INTERVAL_SECS, 2);

        let app_dir = TempDir::new().unwrap();
        let dest_dir = TempDir::new().unwrap();
        let store = P2pResumeStore::new(app_dir.path());

        let manifest = P2pManifest {
            root_name: "sample.bin".into(),
            is_directory: false,
            total_bytes: 1024,
            files: vec![P2pManifestFile {
                id: 0,
                relative_path: "sample.bin".into(),
                size_bytes: 1024,
            }],
        };

        let mut session = P2pReceiveSession::new(dest_dir.path(), manifest.clone()).unwrap();
        session.write_chunk(0, 0, &[0x42u8; 256]).unwrap();
        let staging_dir = session.staging_dir().to_path_buf();

        let now = now_unix_secs();
        let checkpoint = P2pResumeCheckpoint {
            session_id: "sess_preserve_01".into(),
            resume_token_hex: "aa".repeat(32),
            resume_auth_key_hex: "bb".repeat(32),
            manifest,
            destination_dir: dest_dir.path().to_path_buf(),
            staging_dir: staging_dir.clone(),
            completed_file_ids: vec![],
            current_file_id: Some(0),
            current_file_offset: 256,
            created_at_unix: now,
            expires_at_unix: now + P2P_RESUME_WINDOW_SECS,
        };

        store
            .preserve_for_termination(&mut session, &checkpoint)
            .unwrap();
        drop(session);

        assert!(staging_dir.is_dir(), "staging dir must be preserved");
        assert!(store.load("sess_preserve_01").unwrap().is_some());

        store.remove_with_staging("sess_preserve_01").unwrap();
        assert!(!staging_dir.exists(), "cancel discard must remove staging");
        assert!(store.load("sess_preserve_01").unwrap().is_none());
    }
}
