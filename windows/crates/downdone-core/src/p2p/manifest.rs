//! Safe disk manifest builder, bounded chunk reader, and atomic staged receiver
//! with incremental SHA-256 verification for DownDone-P2P-v1.

use super::P2pError;
use crate::torrent::path_policy;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    collections::{HashMap, HashSet},
    fs::{self, File, OpenOptions},
    io::{self, ErrorKind, Read, Seek, SeekFrom, Write},
    path::{Path, PathBuf},
};
use unicode_normalization::UnicodeNormalization;
use uuid::Uuid;

pub const MAX_CHUNK_SIZE: usize = 262_144; // 256 KiB
pub const MAX_MANIFEST_FILES: usize = 50_000;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct P2pManifestFile {
    pub id: u32,
    pub relative_path: String,
    pub size_bytes: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct P2pManifest {
    pub root_name: String,
    pub is_directory: bool,
    pub total_bytes: u64,
    pub files: Vec<P2pManifestFile>,
}

/// Walks selected source files/folders, rejects symbolic links, validates all
/// relative paths through `torrent::path_policy::validate_relative_path`, and returns
/// `(manifest, canonical_source_paths)` where `canonical_source_paths[file.id]`
/// maps directly to each manifest entry.
pub fn prepare_send_manifest(paths: &[PathBuf]) -> Result<(P2pManifest, Vec<PathBuf>), P2pError> {
    if paths.is_empty() {
        return Err(P2pError::EmptySelection);
    }

    let mut files = Vec::new();
    let mut sources = Vec::new();
    let mut seen_keys = HashSet::new();
    let mut total_bytes: u64 = 0;

    let (root_name, is_directory) = if paths.len() == 1 {
        let root = &paths[0];
        let meta = fs::symlink_metadata(root)?;
        if meta.file_type().is_symlink() {
            return Err(P2pError::SymlinkRejected(root.display().to_string()));
        }
        let name = extract_valid_name(root)?;
        if meta.is_file() {
            let canonical = fs::canonicalize(root)?;
            let size = meta.len();
            total_bytes = size;
            files.push(P2pManifestFile {
                id: 0,
                relative_path: name.clone(),
                size_bytes: size,
            });
            sources.push(canonical);
            (name, false)
        } else if meta.is_dir() {
            let mut prefix = Vec::new();
            collect_directory(
                root,
                &mut prefix,
                &mut files,
                &mut sources,
                &mut seen_keys,
                &mut total_bytes,
            )?;
            (name, true)
        } else {
            return Err(P2pError::UnsafePath(format!(
                "path is neither a regular file nor directory: {}",
                root.display()
            )));
        }
    } else {
        for item in paths {
            let meta = fs::symlink_metadata(item)?;
            if meta.file_type().is_symlink() {
                return Err(P2pError::SymlinkRejected(item.display().to_string()));
            }
            let name = extract_valid_name(item)?;
            if meta.is_file() {
                register_file(
                    item,
                    &[name],
                    meta.len(),
                    &mut files,
                    &mut sources,
                    &mut seen_keys,
                    &mut total_bytes,
                )?;
            } else if meta.is_dir() {
                let mut prefix = vec![name];
                collect_directory(
                    item,
                    &mut prefix,
                    &mut files,
                    &mut sources,
                    &mut seen_keys,
                    &mut total_bytes,
                )?;
            } else {
                return Err(P2pError::UnsafePath(format!(
                    "path is neither a regular file nor directory: {}",
                    item.display()
                )));
            }
        }
        ("DownDone-Share".to_string(), true)
    };

    if files.is_empty() {
        return Err(P2pError::EmptySelection);
    }

    Ok((
        P2pManifest {
            root_name,
            is_directory,
            total_bytes,
            files,
        },
        sources,
    ))
}

/// Safely reads a bounded chunk (`<= 262_144` bytes) from a regular non-symlink file.
pub fn read_verified_chunk(
    source_path: &Path,
    offset: u64,
    length: usize,
) -> Result<Vec<u8>, P2pError> {
    if length > MAX_CHUNK_SIZE {
        return Err(P2pError::ChunkTooLarge {
            requested: length,
            max: MAX_CHUNK_SIZE,
        });
    }

    let mut file = open_regular_nofollow(source_path)?;
    let file_len = file.metadata()?.len();

    let end = offset
        .checked_add(length as u64)
        .ok_or_else(|| P2pError::OutOfBounds("chunk offset overflow".into()))?;
    if end > file_len {
        return Err(P2pError::OutOfBounds(format!(
            "requested range {offset}..{end} exceeds file length {file_len}"
        )));
    }

    if length == 0 {
        return Ok(Vec::new());
    }

    file.seek(SeekFrom::Start(offset))?;
    let mut buf = vec![0u8; length];
    file.read_exact(&mut buf)?;
    Ok(buf)
}

pub const MAX_THUMBNAIL_SOURCE_BYTES: usize = 25 * 1024 * 1024;

/// Safely reads an image file up to `max_source_bytes` using `O_NOFOLLOW` for thumbnail generation.
pub fn read_image_for_thumbnail(
    source_path: &Path,
    max_source_bytes: usize,
) -> Result<Vec<u8>, P2pError> {
    let cap = max_source_bytes.min(MAX_THUMBNAIL_SOURCE_BYTES);
    let mut file = open_regular_nofollow(source_path)?;
    let file_len = file.metadata()?.len();
    if file_len == 0 || file_len > cap as u64 {
        return Err(P2pError::OutOfBounds(format!(
            "image size {file_len} outside thumbnail source range 1..={cap}"
        )));
    }
    let mut buf = vec![0u8; file_len as usize];
    file.read_exact(&mut buf)?;
    Ok(buf)
}

/// Computes lowercase hex SHA-256 of a regular non-symlink file streaming in 256 KiB chunks.
pub fn compute_file_sha256(path: &Path) -> Result<String, P2pError> {
    let mut file = open_regular_nofollow(path)?;
    let mut hasher = Sha256::new();
    let mut buf = vec![0u8; MAX_CHUNK_SIZE];
    loop {
        let n = file.read(&mut buf)?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
    }
    Ok(hex_lower(&hasher.finalize()))
}

struct ReceiveFileState {
    entry: P2pManifestFile,
    staged_path: PathBuf,
    handle: Option<File>,
    bytes_written: u64,
    hasher: Sha256,
    verified: bool,
}

/// Manages an isolated staging directory `<dest>/.downdone-p2p-<uuid>/`,
/// validates all manifest paths, writes chunks sequentially with incremental SHA-256
/// verification, and atomically publishes completed files into `<dest>`.
///
/// Automatically cleans up the staging directory on `Drop`, abort, or completion.
pub struct P2pReceiveSession {
    dest_dir: PathBuf,
    staging_root: PathBuf,
    staging_files_dir: PathBuf,
    manifest: P2pManifest,
    files: Vec<ReceiveFileState>,
    id_to_index: HashMap<u32, usize>,
    keep_staging_on_drop: bool,
}

impl P2pReceiveSession {
    pub fn new(dest_dir: &Path, manifest: P2pManifest) -> Result<Self, P2pError> {
        validate_destination_dir(dest_dir)?;

        let staging_root = dest_dir.join(format!(".downdone-p2p-{}", Uuid::new_v4()));
        let staging_files_dir = staging_root.join("files");

        let (file_states, id_to_index) =
            validate_manifest_and_build_states(&manifest, &staging_files_dir)?;

        fs::create_dir(&staging_root)?;
        if let Err(e) = fs::create_dir(&staging_files_dir) {
            let _ = fs::remove_dir_all(&staging_root);
            return Err(P2pError::Io(e));
        }

        Ok(Self {
            dest_dir: dest_dir.to_path_buf(),
            staging_root,
            staging_files_dir,
            manifest,
            files: file_states,
            id_to_index,
            keep_staging_on_drop: false,
        })
    }

    /// Reopens an existing staged P2P receive session from disk for 6-hour resume.
    ///
    /// Every file in `completed_file_ids` must already exist on disk inside `staging_dir/files`
    /// with its full declared byte length and is marked verified. In-progress files should
    /// have their offset validated via `compute_file_tail_hash` and re-aligned via
    /// `truncate_file_to` before resuming `write_chunk`.
    pub fn resume_existing(
        manifest: P2pManifest,
        destination_dir: &Path,
        staging_dir: &Path,
        completed_file_ids: &[u32],
    ) -> Result<Self, P2pError> {
        validate_destination_dir(destination_dir)?;

        let staging_meta = fs::symlink_metadata(staging_dir)?;
        if staging_meta.file_type().is_symlink() || !staging_meta.is_dir() {
            return Err(P2pError::UnsafePath(
                "staging directory must be an existing non-symlink directory".into(),
            ));
        }

        let staging_files_dir = staging_dir.join("files");
        let files_meta = fs::symlink_metadata(&staging_files_dir)?;
        if files_meta.file_type().is_symlink() || !files_meta.is_dir() {
            return Err(P2pError::UnsafePath(
                "staging files directory must be an existing non-symlink directory".into(),
            ));
        }

        let (mut file_states, id_to_index) =
            validate_manifest_and_build_states(&manifest, &staging_files_dir)?;

        for &file_id in completed_file_ids {
            let idx = *id_to_index
                .get(&file_id)
                .ok_or(P2pError::UnknownFileId(file_id))?;
            let state = &mut file_states[idx];
            let meta = fs::symlink_metadata(&state.staged_path)?;
            if meta.file_type().is_symlink() {
                return Err(P2pError::SymlinkRejected(
                    state.staged_path.display().to_string(),
                ));
            }
            if !meta.is_file() {
                return Err(P2pError::UnsafePath(format!(
                    "completed staged entry is not a regular file: {}",
                    state.staged_path.display()
                )));
            }
            let on_disk_len = meta.len();
            if on_disk_len != state.entry.size_bytes {
                return Err(P2pError::IncompleteTransfer {
                    file_id,
                    written: on_disk_len,
                    expected: state.entry.size_bytes,
                });
            }
            state.bytes_written = on_disk_len;
            state.verified = true;
        }

        Ok(Self {
            dest_dir: destination_dir.to_path_buf(),
            staging_root: staging_dir.to_path_buf(),
            staging_files_dir,
            manifest,
            files: file_states,
            id_to_index,
            keep_staging_on_drop: false,
        })
    }

    pub fn staging_dir(&self) -> &Path {
        &self.staging_root
    }

    /// Returns the staged path on disk for `file_id`.
    pub fn file_stage_path(&self, file_id: u32) -> Result<&Path, P2pError> {
        let idx = *self
            .id_to_index
            .get(&file_id)
            .ok_or(P2pError::UnknownFileId(file_id))?;
        Ok(&self.files[idx].staged_path)
    }

    /// Controls whether the staging directory is preserved when this session is dropped
    /// (for example, when persisting a 6-hour resume checkpoint after a disconnect).
    pub fn keep_staging_on_drop(&mut self, keep: bool) {
        self.keep_staging_on_drop = keep;
    }

    pub fn manifest(&self) -> &P2pManifest {
        &self.manifest
    }

    /// Computes the SHA-256 tail hash of the last `min(offset, P2P_TAIL_HASH_LEN)` bytes
    /// of the staged file for `file_id`.
    pub fn compute_file_tail_hash(
        &self,
        file_id: u32,
        offset: u64,
    ) -> Result<Option<String>, P2pError> {
        let idx = *self
            .id_to_index
            .get(&file_id)
            .ok_or(P2pError::UnknownFileId(file_id))?;
        let state = &self.files[idx];
        if offset > state.entry.size_bytes {
            return Err(P2pError::OutOfBounds(format!(
                "tail-hash offset {offset} exceeds declared file size {}",
                state.entry.size_bytes
            )));
        }
        super::resume::compute_tail_hash(&state.staged_path, offset)
    }

    /// Truncates the staged partial file for `file_id` to `offset`, re-hashes `[0..offset)`
    /// into its incremental SHA-256 hasher so `verify_file`/`finish_file` checks the full-file
    /// SHA-256, and positions the file handle at `offset` ready for subsequent `write_chunk` calls.
    pub fn truncate_file_to(&mut self, file_id: u32, offset: u64) -> Result<(), P2pError> {
        let idx = *self
            .id_to_index
            .get(&file_id)
            .ok_or(P2pError::UnknownFileId(file_id))?;
        let state = &mut self.files[idx];

        if state.verified {
            return Err(P2pError::InvalidState(format!(
                "file {file_id} is already finalized and verified"
            )));
        }
        if offset > state.entry.size_bytes {
            return Err(P2pError::OutOfBounds(format!(
                "truncate offset {offset} exceeds declared file size {}",
                state.entry.size_bytes
            )));
        }

        if let Some(mut existing) = state.handle.take() {
            existing.flush()?;
        }

        if offset == 0 {
            match fs::symlink_metadata(&state.staged_path) {
                Ok(meta) => {
                    if meta.file_type().is_symlink() {
                        return Err(P2pError::SymlinkRejected(
                            state.staged_path.display().to_string(),
                        ));
                    }
                    if !meta.is_file() {
                        return Err(P2pError::UnsafePath(format!(
                            "staged path is not a regular file: {}",
                            state.staged_path.display()
                        )));
                    }
                    fs::remove_file(&state.staged_path)?;
                }
                Err(err) if err.kind() == ErrorKind::NotFound => {}
                Err(err) => return Err(P2pError::Io(err)),
            }
            state.bytes_written = 0;
            state.hasher = Sha256::new();
            state.handle = None;
            return Ok(());
        }

        let mut file = open_regular_nofollow_rw(&state.staged_path)?;
        let file_len = file.metadata()?.len();
        if file_len < offset {
            return Err(P2pError::OutOfBounds(format!(
                "staged file length {file_len} is smaller than resume offset {offset}"
            )));
        }

        if file_len > offset {
            file.set_len(offset)?;
        }

        file.seek(SeekFrom::Start(0))?;
        let mut hasher = Sha256::new();
        let mut buf = vec![0u8; MAX_CHUNK_SIZE];
        let mut remaining = offset;
        while remaining > 0 {
            let to_read = (remaining as usize).min(buf.len());
            let n = file.read(&mut buf[..to_read])?;
            if n == 0 {
                return Err(P2pError::Io(io::Error::new(
                    ErrorKind::UnexpectedEof,
                    "unexpected EOF while re-hashing resumed P2P file",
                )));
            }
            hasher.update(&buf[..n]);
            remaining -= n as u64;
        }

        file.seek(SeekFrom::Start(offset))?;
        state.hasher = hasher;
        state.bytes_written = offset;
        state.handle = Some(file);
        Ok(())
    }

    /// Writes a chunk sequentially to the staged file and updates its incremental SHA-256 hasher.
    pub fn write_chunk(&mut self, file_id: u32, offset: u64, data: &[u8]) -> Result<u64, P2pError> {
        if data.len() > MAX_CHUNK_SIZE {
            return Err(P2pError::ChunkTooLarge {
                requested: data.len(),
                max: MAX_CHUNK_SIZE,
            });
        }

        let idx = *self
            .id_to_index
            .get(&file_id)
            .ok_or(P2pError::UnknownFileId(file_id))?;
        let state = &mut self.files[idx];

        if state.verified {
            return Err(P2pError::InvalidState(format!(
                "file {file_id} is already finalized and verified"
            )));
        }

        if offset != state.bytes_written {
            return Err(P2pError::OutOfOrderChunk {
                file_id,
                expected_offset: state.bytes_written,
                actual_offset: offset,
            });
        }

        let next_written = state
            .bytes_written
            .checked_add(data.len() as u64)
            .ok_or_else(|| P2pError::OutOfBounds("write offset overflow".into()))?;
        if next_written > state.entry.size_bytes {
            return Err(P2pError::OutOfBounds(format!(
                "chunk exceeds declared file size ({next_written} > {})",
                state.entry.size_bytes
            )));
        }

        if state.handle.is_none() {
            if let Some(parent) = state.staged_path.parent() {
                fs::create_dir_all(parent)?;
            }
            let file = OpenOptions::new()
                .write(true)
                .create_new(true)
                .open(&state.staged_path)?;
            state.handle = Some(file);
        }

        if !data.is_empty() {
            if let Some(ref mut f) = state.handle {
                f.write_all(data)?;
            }
            state.hasher.update(data);
            state.bytes_written = next_written;
        }

        Ok(state.bytes_written)
    }

    /// Verifies that a staged file received all expected bytes and matches `expected_sha256_hex`.
    pub fn verify_file(
        &mut self,
        file_id: u32,
        expected_sha256_hex: &str,
    ) -> Result<String, P2pError> {
        let idx = *self
            .id_to_index
            .get(&file_id)
            .ok_or(P2pError::UnknownFileId(file_id))?;
        let state = &mut self.files[idx];

        if state.bytes_written != state.entry.size_bytes {
            return Err(P2pError::IncompleteTransfer {
                file_id,
                written: state.bytes_written,
                expected: state.entry.size_bytes,
            });
        }

        // Ensure 0-byte files still exist on disk before publishing.
        if state.handle.is_none() {
            if let Some(parent) = state.staged_path.parent() {
                fs::create_dir_all(parent)?;
            }
            let file = OpenOptions::new()
                .write(true)
                .create_new(true)
                .open(&state.staged_path)?;
            state.handle = Some(file);
        }

        if let Some(mut f) = state.handle.take() {
            f.flush()?;
            f.sync_all()?;
        }

        let hasher = std::mem::take(&mut state.hasher);
        let actual = hex_lower(&hasher.finalize());
        let expected_norm = expected_sha256_hex.trim().to_ascii_lowercase();

        if expected_norm.len() != 64 || !constant_time_eq(actual.as_bytes(), expected_norm.as_bytes())
        {
            return Err(P2pError::ChecksumMismatch {
                file_id,
                expected: expected_norm,
                actual,
            });
        }

        state.verified = true;
        Ok(actual)
    }

    /// Alias for `verify_file` that finalizes and verifies full-file SHA-256 for `file_id`.
    pub fn finish_file(
        &mut self,
        file_id: u32,
        expected_sha256_hex: &str,
    ) -> Result<String, P2pError> {
        self.verify_file(file_id, expected_sha256_hex)
    }

    /// Atomically publishes the completed & verified file or folder into `dest_dir`,
    /// applying conflict suffixing (`" (2)"`, `" (3)"`, ...) if a destination already exists,
    /// and removes the staging directory.
    pub fn finalize(mut self) -> Result<PathBuf, P2pError> {
        for state in &mut self.files {
            if state.bytes_written != state.entry.size_bytes {
                return Err(P2pError::IncompleteTransfer {
                    file_id: state.entry.id,
                    written: state.bytes_written,
                    expected: state.entry.size_bytes,
                });
            }
            if !state.verified {
                return Err(P2pError::UnverifiedFile(state.entry.id));
            }
            if let Some(mut f) = state.handle.take() {
                f.flush()?;
                f.sync_all()?;
            }
        }

        let source = if self.manifest.is_directory {
            self.staging_files_dir.clone()
        } else {
            self.files[0].staged_path.clone()
        };

        let published = publish_exclusive(
            &source,
            &self.dest_dir,
            &self.manifest.root_name,
            self.manifest.is_directory,
        )?;

        self.keep_staging_on_drop = false;
        let _ = fs::remove_dir_all(&self.staging_root);
        Ok(published)
    }

    /// Aborts the session and removes all staged data.
    pub fn abort(mut self) {
        self.keep_staging_on_drop = false;
        drop(self);
    }
}

impl Drop for P2pReceiveSession {
    fn drop(&mut self) {
        // Close any open file handles before removing the staging directory (required on Windows).
        for state in &mut self.files {
            let _ = state.handle.take();
        }
        if !self.keep_staging_on_drop {
            let _ = fs::remove_dir_all(&self.staging_root);
        }
    }
}

fn validate_destination_dir(dest_dir: &Path) -> Result<(), P2pError> {
    let dest_meta = fs::symlink_metadata(dest_dir)?;
    if dest_meta.file_type().is_symlink() || !dest_meta.is_dir() {
        return Err(P2pError::UnsafePath(
            "destination must be an existing non-symlink directory".into(),
        ));
    }
    Ok(())
}

fn validate_manifest_and_build_states(
    manifest: &P2pManifest,
    staging_files_dir: &Path,
) -> Result<(Vec<ReceiveFileState>, HashMap<u32, usize>), P2pError> {
    // Validate root_name as a single safe component.
    path_policy::validate_relative_path(std::slice::from_ref(&manifest.root_name))
        .map_err(|e| P2pError::UnsafePath(e.to_string()))?;

    if manifest.files.is_empty() {
        return Err(P2pError::InvalidManifest("manifest contains no files".into()));
    }
    if manifest.files.len() > MAX_MANIFEST_FILES {
        return Err(P2pError::InvalidManifest(format!(
            "manifest exceeds maximum file count ({MAX_MANIFEST_FILES})"
        )));
    }
    if !manifest.is_directory && manifest.files.len() != 1 {
        return Err(P2pError::InvalidManifest(
            "single-file manifest must contain exactly one file entry".into(),
        ));
    }

    let mut id_to_index = HashMap::with_capacity(manifest.files.len());
    let mut seen_file_keys = HashSet::new();
    let mut seen_dir_keys = HashSet::new();
    let mut computed_total: u64 = 0;
    let mut file_states = Vec::with_capacity(manifest.files.len());

    for (idx, entry) in manifest.files.iter().enumerate() {
        if id_to_index.insert(entry.id, idx).is_some() {
            return Err(P2pError::InvalidManifest(format!(
                "duplicate file id {}",
                entry.id
            )));
        }

        let components: Vec<String> = entry
            .relative_path
            .split('/')
            .map(str::to_string)
            .collect();
        let validated_rel = path_policy::validate_relative_path(&components)
            .map_err(|e| P2pError::UnsafePath(e.to_string()))?;

        // Detect case/NFC collisions and file-vs-directory prefix conflicts.
        for depth in 1..components.len() {
            let dir_prefix = components[..depth].join("/");
            let dir_key = collision_key(&dir_prefix);
            if seen_file_keys.contains(&dir_key) {
                return Err(P2pError::UnsafePath(format!(
                    "path conflict between file and directory at '{dir_prefix}'"
                )));
            }
            seen_dir_keys.insert(dir_key);
        }
        let file_key = collision_key(&entry.relative_path);
        if seen_dir_keys.contains(&file_key) || !seen_file_keys.insert(file_key) {
            return Err(P2pError::UnsafePath(format!(
                "duplicate or colliding manifest path '{}'",
                entry.relative_path
            )));
        }

        computed_total = computed_total
            .checked_add(entry.size_bytes)
            .ok_or_else(|| P2pError::InvalidManifest("manifest total_bytes overflow".into()))?;

        let staged_path = staging_files_dir.join(&validated_rel);
        file_states.push(ReceiveFileState {
            entry: entry.clone(),
            staged_path,
            handle: None,
            bytes_written: 0,
            hasher: Sha256::new(),
            verified: false,
        });
    }

    if computed_total != manifest.total_bytes {
        return Err(P2pError::InvalidManifest(format!(
            "manifest total_bytes ({}) does not match sum of files ({computed_total})",
            manifest.total_bytes
        )));
    }

    Ok((file_states, id_to_index))
}

fn collect_directory(
    dir_path: &Path,
    prefix: &mut Vec<String>,
    files: &mut Vec<P2pManifestFile>,
    sources: &mut Vec<PathBuf>,
    seen_keys: &mut HashSet<String>,
    total_bytes: &mut u64,
) -> Result<(), P2pError> {
    if prefix.len() >= path_policy::MAX_PATH_DEPTH {
        return Err(P2pError::UnsafePath(format!(
            "directory nesting exceeds maximum depth {}",
            path_policy::MAX_PATH_DEPTH
        )));
    }

    let mut entries = Vec::new();
    for entry in fs::read_dir(dir_path)? {
        let entry = entry?;
        let name = entry
            .file_name()
            .to_str()
            .ok_or_else(|| P2pError::UnsafePath("non-UTF-8 filename encountered".into()))?
            .to_string();
        entries.push((name, entry.path()));
    }

    entries.sort_by(|a, b| a.0.as_bytes().cmp(b.0.as_bytes()));

    for (name, child_path) in entries {
        let meta = fs::symlink_metadata(&child_path)?;
        if meta.file_type().is_symlink() {
            return Err(P2pError::SymlinkRejected(child_path.display().to_string()));
        }
        if meta.is_dir() {
            path_policy::validate_component(&name)
                .map_err(|e| P2pError::UnsafePath(e.to_string()))?;
            prefix.push(name);
            collect_directory(
                &child_path,
                prefix,
                files,
                sources,
                seen_keys,
                total_bytes,
            )?;
            prefix.pop();
        } else if meta.is_file() {
            let mut components = prefix.clone();
            components.push(name);
            register_file(
                &child_path,
                &components,
                meta.len(),
                files,
                sources,
                seen_keys,
                total_bytes,
            )?;
        }
    }

    Ok(())
}

fn register_file(
    disk_path: &Path,
    components: &[String],
    size_bytes: u64,
    files: &mut Vec<P2pManifestFile>,
    sources: &mut Vec<PathBuf>,
    seen_keys: &mut HashSet<String>,
    total_bytes: &mut u64,
) -> Result<(), P2pError> {
    if files.len() >= MAX_MANIFEST_FILES {
        return Err(P2pError::InvalidManifest(format!(
            "selection exceeds maximum file count ({MAX_MANIFEST_FILES})"
        )));
    }

    path_policy::validate_relative_path(components)
        .map_err(|e| P2pError::UnsafePath(e.to_string()))?;

    let rel_path = components.join("/");
    let key = collision_key(&rel_path);
    if !seen_keys.insert(key) {
        return Err(P2pError::UnsafePath(format!(
            "duplicate or case-colliding path '{rel_path}'"
        )));
    }

    *total_bytes = total_bytes
        .checked_add(size_bytes)
        .ok_or_else(|| P2pError::InvalidManifest("total transfer size overflow".into()))?;

    let id = files.len() as u32;
    let canonical = fs::canonicalize(disk_path)?;
    files.push(P2pManifestFile {
        id,
        relative_path: rel_path,
        size_bytes,
    });
    sources.push(canonical);
    Ok(())
}

fn extract_valid_name(path: &Path) -> Result<String, P2pError> {
    let name = path
        .file_name()
        .and_then(|n| n.to_str())
        .ok_or_else(|| P2pError::UnsafePath("missing or non-UTF-8 path name".into()))?
        .to_string();
    path_policy::validate_relative_path(std::slice::from_ref(&name))
        .map_err(|e| P2pError::UnsafePath(e.to_string()))?;
    Ok(name)
}

pub(crate) fn open_regular_nofollow(path: &Path) -> Result<File, P2pError> {
    open_regular_nofollow_with_mode(path, false)
}

fn open_regular_nofollow_rw(path: &Path) -> Result<File, P2pError> {
    open_regular_nofollow_with_mode(path, true)
}

fn open_regular_nofollow_with_mode(path: &Path, writable: bool) -> Result<File, P2pError> {
    let meta = fs::symlink_metadata(path)?;
    if meta.file_type().is_symlink() {
        return Err(P2pError::SymlinkRejected(path.display().to_string()));
    }
    if !meta.is_file() {
        return Err(P2pError::UnsafePath(format!(
            "path is not a regular file: {}",
            path.display()
        )));
    }

    let mut opts = OpenOptions::new();
    opts.read(true).write(writable);

    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        #[cfg(target_os = "macos")]
        const O_NOFOLLOW: i32 = 0x0100;
        #[cfg(target_os = "linux")]
        const O_NOFOLLOW: i32 = 0o400_000;
        #[cfg(any(target_os = "macos", target_os = "linux"))]
        opts.custom_flags(O_NOFOLLOW);
    }

    let file = opts.open(path)?;
    if !file.metadata()?.is_file() {
        return Err(P2pError::UnsafePath(format!(
            "opened handle is not a regular file: {}",
            path.display()
        )));
    }
    Ok(file)
}

fn publish_exclusive(
    source: &Path,
    dest_dir: &Path,
    root_name: &str,
    is_directory: bool,
) -> Result<PathBuf, P2pError> {
    for attempt in 0..=10_000usize {
        let candidate_name = if attempt == 0 {
            root_name.to_string()
        } else {
            conflict_suffix(root_name, is_directory, attempt + 1)
        };
        let target = dest_dir.join(&candidate_name);
        match rename_exclusive(source, &target) {
            Ok(()) => return Ok(target),
            Err(e) if e.kind() == ErrorKind::AlreadyExists => continue,
            Err(e) => return Err(P2pError::Io(e)),
        }
    }

    Err(P2pError::Io(io::Error::new(
        ErrorKind::AlreadyExists,
        "exceeded conflict rename attempts when publishing P2P transfer",
    )))
}

fn conflict_suffix(name: &str, is_directory: bool, number: usize) -> String {
    let addition = format!(" ({number})");
    let (mut stem, mut ext) = if is_directory {
        (name, "")
    } else {
        match name.rfind('.') {
            Some(i) if i > 0 => (&name[..i], &name[i..]),
            _ => (name, ""),
        }
    };
    if ext.len() + addition.len() > 240 {
        stem = name;
        ext = "";
    }
    let max = 240usize.saturating_sub(addition.len() + ext.len());
    let mut end = stem.len().min(max);
    while end > 0 && !stem.is_char_boundary(end) {
        end -= 1;
    }
    format!("{}{}{}", &stem[..end], addition, ext)
}

#[cfg(windows)]
fn rename_exclusive(from: &Path, to: &Path) -> io::Result<()> {
    use std::os::windows::ffi::OsStrExt;
    use windows_sys::Win32::Storage::FileSystem::MoveFileW;
    let a: Vec<u16> = from.as_os_str().encode_wide().chain(Some(0)).collect();
    let b: Vec<u16> = to.as_os_str().encode_wide().chain(Some(0)).collect();
    if unsafe { MoveFileW(a.as_ptr(), b.as_ptr()) } == 0 {
        Err(io::Error::last_os_error())
    } else {
        Ok(())
    }
}

#[cfg(any(target_os = "linux", target_os = "macos"))]
fn rename_exclusive(from: &Path, to: &Path) -> io::Result<()> {
    use std::{ffi::CString, os::unix::ffi::OsStrExt};
    let a = CString::new(from.as_os_str().as_bytes())
        .map_err(|_| io::Error::new(ErrorKind::InvalidInput, "NUL in path"))?;
    let b = CString::new(to.as_os_str().as_bytes())
        .map_err(|_| io::Error::new(ErrorKind::InvalidInput, "NUL in path"))?;

    #[cfg(target_os = "linux")]
    let result = {
        unsafe extern "C" {
            fn renameat2(
                olddirfd: i32,
                oldpath: *const i8,
                newdirfd: i32,
                newpath: *const i8,
                flags: u32,
            ) -> i32;
        }
        // AT_FDCWD = -100, RENAME_NOREPLACE = 1
        unsafe { renameat2(-100, a.as_ptr(), -100, b.as_ptr(), 1) }
    };

    #[cfg(target_os = "macos")]
    let result = {
        unsafe extern "C" {
            fn renamex_np(old: *const i8, new: *const i8, flags: u32) -> i32;
        }
        // RENAME_EXCL = 4
        unsafe { renamex_np(a.as_ptr(), b.as_ptr(), 4) }
    };

    if result == 0 {
        Ok(())
    } else {
        Err(io::Error::last_os_error())
    }
}

#[cfg(not(any(windows, target_os = "linux", target_os = "macos")))]
fn rename_exclusive(from: &Path, to: &Path) -> io::Result<()> {
    if to.exists() {
        return Err(io::Error::new(
            ErrorKind::AlreadyExists,
            "destination already exists",
        ));
    }
    fs::rename(from, to)
}

fn collision_key(path: &str) -> String {
    path.nfc().collect::<String>().to_lowercase()
}

pub(crate) fn hex_lower(bytes: &[u8]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(bytes.len() * 2);
    for &b in bytes {
        out.push(HEX[(b >> 4) as usize] as char);
        out.push(HEX[(b & 0x0F) as usize] as char);
    }
    out
}

pub(crate) fn constant_time_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut diff = 0u8;
    for (&x, &y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn read_image_for_thumbnail_enforces_bounds_and_rejects_symlinks() {
        let dir = tempfile::tempdir().unwrap();
        let small = dir.path().join("photo.jpg");
        std::fs::write(&small, b"jpeg-bytes").unwrap();
        assert_eq!(
            read_image_for_thumbnail(&small, 1024).unwrap(),
            b"jpeg-bytes"
        );

        let too_big = dir.path().join("big.png");
        std::fs::write(&too_big, vec![0x89; 2048]).unwrap();
        assert!(matches!(
            read_image_for_thumbnail(&too_big, 1024),
            Err(P2pError::OutOfBounds(_))
        ));

        let empty = dir.path().join("empty.jpg");
        std::fs::write(&empty, b"").unwrap();
        assert!(matches!(
            read_image_for_thumbnail(&empty, 1024),
            Err(P2pError::OutOfBounds(_))
        ));

        #[cfg(unix)]
        {
            let link = dir.path().join("link.jpg");
            std::os::unix::fs::symlink(&small, &link).unwrap();
            assert!(matches!(
                read_image_for_thumbnail(&link, 1024),
                Err(P2pError::SymlinkRejected(_))
            ));
        }
    }
}
