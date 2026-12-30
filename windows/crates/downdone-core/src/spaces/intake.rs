//! Input helpers for future space UI commands. Clipboard access remains the
//! caller's responsibility and should happen only after a user action.
use super::canvas::CanvasPoint;
use super::limits::SPACE_LIMITS;
use super::models::{
    validate_link_url, validate_note_text, validate_title, SpaceBoardPosition,
    SpaceFileAvailability, SpaceFileMetadata, SpaceItem, SpaceItemKind, SpaceLocalFileBinding,
};
use image::GenericImageView;
use sha2::{Digest, Sha256};
use std::collections::HashSet;
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use uuid::Uuid;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SpaceTextDraft {
    pub title: String,
    pub text: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SpaceLinkDraft {
    pub title: String,
    pub url: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SpaceImageSnapshotRef {
    /// Relative to the store root and safe to publish as managed media metadata.
    pub relative_path: String,
    pub sha256_hex: String,
    pub size_bytes: u64,
    pub mime_type: String,
    pub width: u32,
    pub height: u32,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SpaceImportContent {
    File(SpaceFileMetadata),
    Text { title: String, text: String },
    Url { title: String, url: String },
    ImageSnapshot(SpaceImageSnapshotRef),
}

#[derive(Debug, thiserror::Error)]
pub enum SpaceIntakeError {
    #[error("invalid input: {0}")]
    Validation(String),
    #[error("image decode failed: {0}")]
    Image(String),
    #[error("managed snapshot I/O failed: {0}")]
    Io(#[from] std::io::Error),
}

pub fn text_draft(title: &str, text: &str) -> Result<SpaceTextDraft, SpaceIntakeError> {
    let title = validate_title(title, &SPACE_LIMITS)
        .map_err(|e| SpaceIntakeError::Validation(e.to_string()))?;
    validate_note_text(text, &SPACE_LIMITS)
        .map_err(|e| SpaceIntakeError::Validation(e.to_string()))?;
    Ok(SpaceTextDraft {
        title,
        text: text.to_string(),
    })
}

pub fn link_draft(title: &str, raw_url: &str) -> Result<SpaceLinkDraft, SpaceIntakeError> {
    let url = validate_link_url(raw_url, &SPACE_LIMITS)
        .map_err(|e| SpaceIntakeError::Validation(e.to_string()))?;
    let title = if title.trim().is_empty() {
        url.host_str().unwrap_or(url.as_str()).to_string()
    } else {
        title.to_string()
    };
    let title = validate_title(&title, &SPACE_LIMITS)
        .map_err(|e| SpaceIntakeError::Validation(e.to_string()))?;
    Ok(SpaceLinkDraft {
        title,
        url: url.to_string(),
    })
}

/// Repeat-drop offsets are deterministic canvas units and do not use camera zoom.
pub fn batch_drop_points(
    origin: CanvasPoint,
    count: usize,
) -> Result<Vec<CanvasPoint>, SpaceIntakeError> {
    if !origin.x.is_finite() || !origin.y.is_finite() {
        return Err(SpaceIntakeError::Validation("invalid drop point".into()));
    }
    Ok((0..count)
        .map(|i| CanvasPoint {
            x: origin.x + 24.0 * i as f64,
            y: origin.y + 24.0 * i as f64,
        })
        .collect())
}

/// Constructs the shared catalog object for each S5 import path. File paths are
/// represented only by metadata supplied for the shared item. Image snapshots
/// use an opaque content key here while their actual managed path stays local.
pub fn create_import_item(
    space_id: &str,
    item_id: &str,
    author_device_id: &str,
    content: SpaceImportContent,
    position: SpaceBoardPosition,
    now_ms: i64,
) -> Result<SpaceItem, SpaceIntakeError> {
    if space_id.trim().is_empty() || item_id.trim().is_empty() || author_device_id.trim().is_empty()
    {
        return Err(SpaceIntakeError::Validation(
            "space, item, and author IDs are required".into(),
        ));
    }
    let (kind, title, note_text, link_url, file) = match content {
        SpaceImportContent::File(file) => {
            let title = validate_title(&file.display_name, &SPACE_LIMITS)
                .map_err(|e| SpaceIntakeError::Validation(e.to_string()))?;
            (SpaceItemKind::File, title, None, None, Some(file))
        }
        SpaceImportContent::Text { title, text } => {
            let draft = text_draft(&title, &text)?;
            (
                SpaceItemKind::Note,
                draft.title,
                Some(draft.text),
                None,
                None,
            )
        }
        SpaceImportContent::Url { title, url } => {
            let draft = link_draft(&title, &url)?;
            (
                SpaceItemKind::Link,
                draft.title,
                None,
                Some(draft.url),
                None,
            )
        }
        SpaceImportContent::ImageSnapshot(snapshot) => {
            if snapshot.sha256_hex.len() != 64
                || !snapshot
                    .sha256_hex
                    .bytes()
                    .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
            {
                return Err(SpaceIntakeError::Validation(
                    "invalid image snapshot digest".into(),
                ));
            }
            let title = format!(
                "Pasted image {}",
                &snapshot.sha256_hex[..8.min(snapshot.sha256_hex.len())]
            );
            let title = validate_title(&title, &SPACE_LIMITS)
                .map_err(|e| SpaceIntakeError::Validation(e.to_string()))?;
            let file = SpaceFileMetadata {
                source_device_id: author_device_id.to_string(),
                display_name: title.clone(),
                relative_path: format!("snapshot-{}", snapshot.sha256_hex),
                size_bytes: snapshot.size_bytes,
                mime_type: snapshot.mime_type,
                content_version: snapshot.sha256_hex.clone(),
                sha256_hex: Some(snapshot.sha256_hex),
                availability: SpaceFileAvailability::Available,
                thumbnail_ref: None,
                thumbnail_width: Some(snapshot.width),
                thumbnail_height: Some(snapshot.height),
                thumbnail_bytes: None,
            };
            (SpaceItemKind::File, title, None, None, Some(file))
        }
    };
    Ok(SpaceItem {
        item_id: item_id.to_string(),
        space_id: space_id.to_string(),
        kind,
        author_device_id: author_device_id.to_string(),
        parent_folder_id: None,
        zone_id: None,
        title,
        note_text,
        link_url,
        file,
        board_position: Some(position),
        revision: 1,
        created_at_ms: now_ms,
        updated_at_ms: now_ms,
        deleted: false,
    })
}

/// Owner-only binding for an image snapshot. This local absolute path must never
/// be copied into a `SpaceItem` or a network message.
pub fn image_snapshot_binding(
    root: impl AsRef<Path>,
    space_id: &str,
    item_id: &str,
    snapshot: &SpaceImageSnapshotRef,
    volume_identifier: &str,
    volume_name: &str,
) -> Result<SpaceLocalFileBinding, SpaceIntakeError> {
    if volume_identifier.trim().is_empty() {
        return Err(SpaceIntakeError::Validation(
            "volume identifier is required".into(),
        ));
    }
    let digest = &snapshot.sha256_hex;
    if digest.len() != 64
        || !digest
            .bytes()
            .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
        || snapshot.relative_path != format!("managed-media/{digest}.snapshot")
        || !fs::symlink_metadata(root.as_ref().join("managed-media"))?.is_dir()
    {
        return Err(SpaceIntakeError::Validation(
            "invalid managed snapshot path".into(),
        ));
    }
    let path = root.as_ref().join(&snapshot.relative_path);
    let metadata = fs::symlink_metadata(&path)?;
    if !metadata.is_file() || metadata.len() != snapshot.size_bytes {
        return Err(SpaceIntakeError::Validation(
            "managed image snapshot changed".into(),
        ));
    }
    #[cfg(unix)]
    let modified_at_ms = {
        use std::os::unix::fs::MetadataExt;
        metadata
            .mtime()
            .saturating_mul(1000)
            .saturating_add((metadata.mtime_nsec() / 1_000_000) as i64)
    };
    #[cfg(not(unix))]
    let modified_at_ms = metadata
        .modified()
        .ok()
        .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
        .map(|d| d.as_millis().min(i64::MAX as u128) as i64)
        .unwrap_or(0);
    Ok(SpaceLocalFileBinding {
        item_id: item_id.to_string(),
        space_id: space_id.to_string(),
        local_path: path.to_string_lossy().into_owned(),
        volume_identifier: volume_identifier.to_string(),
        volume_name: volume_name.to_string(),
        expected_size_bytes: snapshot.size_bytes,
        expected_modified_at_ms: modified_at_ms,
        verified_content_version: snapshot.sha256_hex.clone(),
        verified_sha256_hex: Some(snapshot.sha256_hex.clone()),
        bookmark_b64: None,
        readable: true,
        last_checked_at_ms: modified_at_ms,
    })
}

/// Stores pasted/dropped image bytes under a content-addressed managed folder.
/// No source path is accepted or retained. Existing originals remain untouched.
pub fn store_image_snapshot(
    root: impl AsRef<Path>,
    bytes: &[u8],
) -> Result<SpaceImageSnapshotRef, SpaceIntakeError> {
    if bytes.is_empty() {
        return Err(SpaceIntakeError::Validation("empty image".into()));
    }
    let decoded =
        image::load_from_memory(bytes).map_err(|e| SpaceIntakeError::Image(e.to_string()))?;
    let (width, height) = decoded.dimensions();
    let format = image::guess_format(bytes).map_err(|e| SpaceIntakeError::Image(e.to_string()))?;
    let mime_type = match format {
        image::ImageFormat::Png => "image/png",
        image::ImageFormat::Jpeg => "image/jpeg",
        image::ImageFormat::WebP => "image/webp",
        image::ImageFormat::Gif => "image/gif",
        image::ImageFormat::Tiff => "image/tiff",
        _ => {
            return Err(SpaceIntakeError::Validation(
                "unsupported image format".into(),
            ))
        }
    };
    let digest = Sha256::digest(bytes)
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect::<String>();
    let folder = root.as_ref().join("managed-media");
    fs::create_dir_all(&folder)?;
    if fs::symlink_metadata(&folder)?.file_type().is_symlink() {
        return Err(SpaceIntakeError::Validation(
            "managed media folder cannot be a symlink".into(),
        ));
    }
    let file_name = format!("{digest}.snapshot");
    let dest = folder.join(&file_name);
    if dest.exists() && !fs::symlink_metadata(&dest)?.file_type().is_file() {
        return Err(SpaceIntakeError::Validation(
            "managed snapshot path is not a regular file".into(),
        ));
    }
    if !dest.exists() {
        let temp: PathBuf = folder.join(format!(".{}.{}.tmp", digest, Uuid::new_v4()));
        let mut file = fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&temp)?;
        file.write_all(bytes)?;
        file.sync_all()?;
        match fs::rename(&temp, &dest) {
            Ok(()) => {}
            Err(_e) if dest.exists() => {
                let _ = fs::remove_file(&temp);
            }
            Err(e) => {
                let _ = fs::remove_file(&temp);
                return Err(e.into());
            }
        }
    }
    Ok(SpaceImageSnapshotRef {
        relative_path: format!("managed-media/{file_name}"),
        sha256_hex: digest,
        size_bytes: bytes.len() as u64,
        mime_type: mime_type.into(),
        width,
        height,
    })
}

/// Removes managed image snapshots absent from the caller's current reference set.
/// Only files directly inside `managed-media` with our `.snapshot` suffix are considered.
pub fn prune_image_snapshots(
    root: impl AsRef<Path>,
    live_relative_paths: &HashSet<String>,
) -> Result<usize, SpaceIntakeError> {
    let folder = root.as_ref().join("managed-media");
    if !folder.exists() {
        return Ok(0);
    }
    if fs::symlink_metadata(&folder)?.file_type().is_symlink() {
        return Err(SpaceIntakeError::Validation(
            "managed media folder cannot be a symlink".into(),
        ));
    }
    let mut removed = 0;
    for entry in fs::read_dir(&folder)? {
        let entry = entry?;
        if !entry.file_type()?.is_file() {
            continue;
        }
        let name = entry.file_name();
        let Some(name) = name.to_str() else {
            continue;
        };
        let Some(hash) = name.strip_suffix(".snapshot") else {
            continue;
        };
        if hash.len() != 64
            || !hash
                .bytes()
                .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
        {
            continue;
        }
        let relative = format!("managed-media/{name}");
        if !live_relative_paths.contains(&relative) {
            fs::remove_file(entry.path())?;
            removed += 1;
        }
    }
    Ok(removed)
}
