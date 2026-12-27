use super::access::{
    check_zone_permission, verify_member_for_write, SharedSpaceAccessController,
    SharedSpaceAccessError, ZonePermission,
};
use super::canvas::{CanvasPoint, SpaceCanvasError, SpaceCanvasLayout, SpaceCanvasZone};
use super::crypto::{canonical_operation_bytes, verify_operation, SpaceCryptoError, SpaceDeviceIdentity};
use super::limits::{SharedSpaceLimits, SPACE_LIMITS};
use super::models::{
    validate_identifier, validate_link_url, validate_note_text, validate_relative_path,
    validate_title, SharedSpace, SpaceBoardPosition, SpaceDeviceMember, SpaceFileAvailability,
    SpaceFileMetadata, SpaceItem, SpaceItemKind, SpaceLocalFileBinding, SpaceOperation,
    SpaceOperationAction, SpaceRole, SpaceSnapshotPage,
};
use super::store::{SharedSpaceDocument, SharedSpaceStore};
use serde::{Deserialize, Serialize};
use std::cmp::Ordering;
use std::collections::{HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::UNIX_EPOCH;
use uuid::Uuid;

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct SharedSpaceCreateItemPayload {
    pub item: SpaceItem,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SharedSpaceUpdateNotePayload {
    pub note_text: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SharedSpaceUpdateLinkPayload {
    pub link_url: String,
    #[serde(default)]
    pub title: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct SharedSpaceMoveItemPayload {
    #[serde(default)]
    pub parent_folder_id: Option<String>,
    #[serde(default)]
    pub board_position: Option<SpaceBoardPosition>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SharedSpaceRenameItemPayload {
    pub title: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SharedSpaceUpdateFileStatePayload {
    pub availability: SpaceFileAvailability,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SharedSpaceUpdateFileVersionPayload {
    pub size_bytes: u64,
    pub content_version: String,
    #[serde(default)]
    pub sha256_hex: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Deserialize)]
#[serde(deny_unknown_fields)]
struct StrictBoardPosition {
    x: f64,
    y: f64,
    width: f64,
    height: f64,
    z_index: i64,
}

#[derive(Debug, Clone, Copy, PartialEq, Deserialize)]
#[serde(deny_unknown_fields)]
struct StrictCanvasPoint {
    x: f64,
    y: f64,
}

fn deserialize_strict_board_position<'de, D>(deserializer: D) -> Result<SpaceBoardPosition, D::Error>
where
    D: serde::Deserializer<'de>,
{
    let s = StrictBoardPosition::deserialize(deserializer)?;
    Ok(SpaceBoardPosition {
        x: s.x,
        y: s.y,
        width: s.width,
        height: s.height,
        z_index: s.z_index,
    })
}

fn deserialize_strict_canvas_point<'de, D>(deserializer: D) -> Result<CanvasPoint, D::Error>
where
    D: serde::Deserializer<'de>,
{
    let s = StrictCanvasPoint::deserialize(deserializer)?;
    Ok(CanvasPoint { x: s.x, y: s.y })
}

fn deserialize_opt_strict_canvas_point<'de, D>(
    deserializer: D,
) -> Result<Option<CanvasPoint>, D::Error>
where
    D: serde::Deserializer<'de>,
{
    let opt = Option::<StrictCanvasPoint>::deserialize(deserializer)?;
    Ok(opt.map(|s| CanvasPoint { x: s.x, y: s.y }))
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct SharedSpaceCreateZonePayload {
    pub zone_id: String,
    pub title: String,
    #[serde(deserialize_with = "deserialize_strict_board_position")]
    pub board_position: SpaceBoardPosition,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct SharedSpaceRenameZonePayload {
    pub zone_id: String,
    pub base_zone_revision: u64,
    pub title: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct SharedSpaceMoveZonePayload {
    pub zone_id: String,
    pub base_zone_revision: u64,
    #[serde(deserialize_with = "deserialize_strict_canvas_point")]
    pub world_origin: CanvasPoint,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct SharedSpaceDissolveZonePayload {
    pub zone_id: String,
    pub base_zone_revision: u64,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct SharedSpacePutItemInZonePayload {
    pub target_zone_id: String,
    pub base_target_zone_revision: u64,
    #[serde(default, deserialize_with = "deserialize_opt_strict_canvas_point")]
    pub target_world_origin: Option<CanvasPoint>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct SharedSpaceTransferItemZonePayload {
    pub source_zone_id: String,
    pub base_source_zone_revision: u64,
    pub target_zone_id: String,
    pub base_target_zone_revision: u64,
    #[serde(default, deserialize_with = "deserialize_opt_strict_canvas_point")]
    pub target_world_origin: Option<CanvasPoint>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct SharedSpaceExtractItemFromZonePayload {
    pub source_zone_id: String,
    pub base_source_zone_revision: u64,
    #[serde(default, deserialize_with = "deserialize_opt_strict_canvas_point")]
    pub target_world_origin: Option<CanvasPoint>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct SharedSpaceMoveCanvasItemPayload {
    #[serde(default)]
    pub expected_zone_id: Option<String>,
    #[serde(default)]
    pub base_zone_revision: Option<u64>,
    #[serde(deserialize_with = "deserialize_strict_canvas_point")]
    pub target_world_origin: CanvasPoint,
}

#[derive(Debug, Clone, PartialEq)]
pub enum SpaceZoneCommandKind {
    CreateZone {
        zone_id: String,
        title: String,
        board_position: SpaceBoardPosition,
    },
    RenameZone {
        zone_id: String,
        base_zone_revision: u64,
        title: String,
    },
    MoveZone {
        zone_id: String,
        base_zone_revision: u64,
        world_origin: CanvasPoint,
    },
    DissolveZone {
        zone_id: String,
        base_zone_revision: u64,
    },
    PutItemInZone {
        item_id: String,
        base_item_revision: u64,
        target_zone_id: String,
        base_target_zone_revision: u64,
        target_world_origin: Option<CanvasPoint>,
    },
    TransferItemZone {
        item_id: String,
        base_item_revision: u64,
        source_zone_id: String,
        base_source_zone_revision: u64,
        target_zone_id: String,
        base_target_zone_revision: u64,
        target_world_origin: Option<CanvasPoint>,
    },
    ExtractItemFromZone {
        item_id: String,
        base_item_revision: u64,
        source_zone_id: String,
        base_source_zone_revision: u64,
        target_world_origin: Option<CanvasPoint>,
    },
    MoveCanvasItem {
        item_id: String,
        base_item_revision: u64,
        expected_zone_id: Option<String>,
        base_zone_revision: Option<u64>,
        target_world_origin: CanvasPoint,
    },
}

#[derive(Debug, Clone, PartialEq)]
pub struct SpaceZoneCommand {
    pub op_id: String,
    pub space_id: String,
    pub access_generation: u64,
    pub created_at_ms: i64,
    pub kind: SpaceZoneCommandKind,
}

#[derive(Debug, Clone, PartialEq)]
pub struct SharedSpacePublishReport {
    pub published_items: Vec<SpaceItem>,
    pub created_bindings: Vec<SpaceLocalFileBinding>,
    pub skipped_paths: Vec<String>,
    pub total_size_bytes: u64,
}

#[derive(Debug, Clone, PartialEq)]
pub enum SharedSpaceOpOutcome {
    Applied {
        sequence: u64,
        catalog_revision: u64,
    },
    Duplicate {
        existing_sequence: u64,
    },
    NoteConflict {
        item_id: String,
        server_revision: u64,
        server_text: String,
        rejected_draft_text: String,
    },
    PositionConflict {
        item_id: String,
        server_revision: u64,
        accepted_position: Option<SpaceBoardPosition>,
    },
    VersionConflict {
        item_id: String,
        server_revision: u64,
    },
    ZoneConflict {
        zone_id: String,
        server_zone_revision: Option<u64>,
        item_id: Option<String>,
        server_item_revision: Option<u64>,
        server_item_zone_id: Option<String>,
    },
    RejectedDeleted {
        item_id: String,
    },
}

#[derive(Debug, Clone, PartialEq)]
pub enum SharedSpaceDeltaResponse {
    UpToDate {
        catalog_revision: u64,
    },
    Delta {
        ops: Vec<SpaceOperation>,
        catalog_revision: u64,
    },
    SnapshotRequired {
        catalog_revision: u64,
    },
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SharedSpaceReplicaDeltaOutcome {
    Applied,
    Duplicate,
    SnapshotRequired(String),
}

#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum SharedSpaceReplicaError {
    #[error("empty snapshot")]
    EmptySnapshot,
    #[error("unsupported protocol version: {0}")]
    UnsupportedProtocolVersion(u32),
    #[error("incomplete snapshot pages")]
    IncompletePages,
    #[error("duplicate page index: {0}")]
    DuplicatePageIndex(usize),
    #[error("page index out of range: {0}")]
    PageOutOfRange(usize),
    #[error("inconsistent snapshot metadata: {0}")]
    InconsistentMetadata(&'static str),
    #[error("duplicate member id: {0}")]
    DuplicateMemberId(String),
    #[error("duplicate zone id: {0}")]
    DuplicateZoneId(String),
    #[error("duplicate item id: {0}")]
    DuplicateItemId(String),
    #[error("cross-space item: {0}")]
    CrossSpaceItem(String),
    #[error("item limit exceeded")]
    ItemLimitExceeded,
    #[error("zone limit exceeded")]
    ZoneLimitExceeded,
    #[error("snapshot page exceeds limit")]
    PageLimitExceeded,
    #[error("snapshot rollback rejected: {0}")]
    Rollback(&'static str),
    #[error("sequence mismatch: expected {expected}, got {actual}")]
    SequenceMismatch { expected: u64, actual: u64 },
    #[error("invalid canvas: {0}")]
    InvalidCanvas(String),
}

#[derive(Debug, thiserror::Error)]
pub enum SharedSpaceSyncError {
    #[error("item limit exceeded")]
    ItemLimitExceeded,
    #[error("invalid operation payload: {0}")]
    InvalidOperationPayload(String),
    #[error("item not found: {0}")]
    ItemNotFound(String),
    #[error("snapshot page exceeds byte limit")]
    PageTooLarge,
    #[error("access error: {0}")]
    Access(#[from] SharedSpaceAccessError),
    #[error("crypto error: {0}")]
    Crypto(#[from] SpaceCryptoError),
    #[error("store error: {0}")]
    Store(String),
    #[error("validation error: {0}")]
    Validation(#[from] super::models::SharedSpaceValidationError),
    #[error("canvas error: {0}")]
    Canvas(#[from] SpaceCanvasError),
}

pub struct SharedSpaceSyncEngine<'a> {
    store: &'a SharedSpaceStore,
    access: &'a SharedSpaceAccessController<'a>,
    limits: SharedSpaceLimits,
    lock: &'a Mutex<()>,
}

impl<'a> SharedSpaceSyncEngine<'a> {
    pub fn new(store: &'a SharedSpaceStore, access: &'a SharedSpaceAccessController<'a>) -> Self {
        Self::with_limits(store, access, SPACE_LIMITS)
    }

    pub fn with_limits(
        store: &'a SharedSpaceStore,
        access: &'a SharedSpaceAccessController<'a>,
        limits: SharedSpaceLimits,
    ) -> Self {
        Self {
            store,
            access,
            limits,
            lock: &store.catalog_lock,
        }
    }

    pub fn prepare_local_publish(
        &self,
        space_id: &str,
        identity: &SpaceDeviceIdentity,
        paths: &[&Path],
        parent_folder_id: Option<&str>,
        now_ms: i64,
    ) -> Result<(SharedSpacePublishReport, Vec<SpaceOperation>), SharedSpaceSyncError> {
        let mut published_items = Vec::new();
        let mut bindings = Vec::new();
        let mut skipped_paths = Vec::new();
        let mut total_size_bytes: u64 = 0;
        let mut signed_ops = Vec::new();

        let access_gen = self.access.authorized_document(space_id, &identity.device_id, now_ms)?
            .space.access_generation;

        let mut push_item = |item: SpaceItem| -> Result<(), SharedSpaceSyncError> {
            published_items.push(item.clone());
            let payload_json = serde_json::to_string(&SharedSpaceCreateItemPayload {
                item: item.clone(),
            })
            .map_err(|e| SharedSpaceSyncError::InvalidOperationPayload(e.to_string()))?;
            let op = SpaceOperation {
                op_id: format!("op-{}", Uuid::new_v4()),
                space_id: space_id.to_string(),
                sequence: None,
                author_device_id: identity.device_id.clone(),
                base_item_revision: 0,
                action: SpaceOperationAction::CreateItem,
                target_item_id: Some(item.item_id),
                access_generation: access_gen,
                created_at_ms: now_ms,
                payload_json,
                signature_b64: String::new(),
            };
            signed_ops.push(identity.sign_operation(op)?);
            Ok(())
        };

        for root in paths {
            let Ok(canonical_root) = fs::canonicalize(root) else {
                skipped_paths.push(root.to_string_lossy().to_string());
                continue;
            };
            let Ok(root_sym) = fs::symlink_metadata(root) else {
                skipped_paths.push(root.to_string_lossy().to_string());
                continue;
            };
            if root_sym.file_type().is_symlink() {
                skipped_paths.push(root.to_string_lossy().to_string());
                continue;
            }
            let root_name = root
                .file_name()
                .and_then(|n| n.to_str())
                .unwrap_or("Folder")
                .to_string();

            if root_sym.is_dir() {
                let root_item_id = format!("itm-{}", Uuid::new_v4());
                let clean_title =
                    validate_title(&root_name, &self.limits).unwrap_or_else(|_| "Folder".into());
                let root_folder = SpaceItem {
                    zone_id: None,
                    item_id: root_item_id.clone(),
                    space_id: space_id.to_string(),
                    kind: SpaceItemKind::Folder,
                    author_device_id: identity.device_id.clone(),
                    parent_folder_id: parent_folder_id.map(|s| s.to_string()),
                    title: clean_title,
                    note_text: None,
                    link_url: None,
                    file: None,
                    board_position: None,
                    revision: 1,
                    created_at_ms: now_ms,
                    updated_at_ms: now_ms,
                    deleted: false,
                };
                push_item(root_folder)?;

                let mut visited = HashSet::new();
                visited.insert(canonical_root.clone());
                self.walk_dir(
                    root,
                    &canonical_root,
                    &root_name,
                    "",
                    &root_item_id,
                    space_id,
                    &identity.device_id,
                    now_ms,
                    &mut visited,
                    &mut bindings,
                    &mut skipped_paths,
                    &mut total_size_bytes,
                    &mut push_item,
                )?;
            } else {
                if validate_relative_path(&root_name).is_err() {
                    skipped_paths.push(root.to_string_lossy().to_string());
                    continue;
                }
                let (item, binding) = make_file_entry(
                    root,
                    &canonical_root,
                    &root_name,
                    space_id,
                    parent_folder_id,
                    &identity.device_id,
                    &root_sym,
                    now_ms,
                    &self.limits,
                );
                total_size_bytes = total_size_bytes
                    .saturating_add(item.file.as_ref().map(|f| f.size_bytes).unwrap_or(0));
                bindings.push(binding);
                push_item(item)?;
            }
        }

        if !bindings.is_empty() {
            // A large tree walk can outlive its session. Never attach stale bindings.
            let _guard = self.lock.lock().expect("sync lock");
            let current = self.access.load_active_document_locked(space_id, now_ms)?;
            if current.space.access_generation != access_gen {
                return Err(SharedSpaceAccessError::StaleAccessGeneration.into());
            }
            let mut existing = self
                .store
                .load_local_bindings(space_id)
                .map_err(|e| SharedSpaceSyncError::Store(e.to_string()))?;
            existing.extend(bindings.iter().cloned());
            self.store
                .save_local_bindings(space_id, &existing)
                .map_err(|e| SharedSpaceSyncError::Store(e.to_string()))?;
        }

        Ok((
            SharedSpacePublishReport {
                published_items,
                created_bindings: bindings,
                skipped_paths,
                total_size_bytes,
            },
            signed_ops,
        ))
    }

    #[allow(clippy::too_many_arguments)]
    fn walk_dir<F>(
        &self,
        dir: &Path,
        canonical_root: &Path,
        root_name: &str,
        rel_prefix: &str,
        parent_id: &str,
        space_id: &str,
        author_device_id: &str,
        now_ms: i64,
        visited: &mut HashSet<PathBuf>,
        bindings: &mut Vec<SpaceLocalFileBinding>,
        skipped_paths: &mut Vec<String>,
        total_size_bytes: &mut u64,
        push_item: &mut F,
    ) -> Result<(), SharedSpaceSyncError>
    where
        F: FnMut(SpaceItem) -> Result<(), SharedSpaceSyncError>,
    {
        let Ok(entries) = fs::read_dir(dir) else {
            skipped_paths.push(dir.to_string_lossy().to_string());
            return Ok(());
        };
        let mut children: Vec<PathBuf> = entries.flatten().map(|e| e.path()).collect();
        children.sort();

        for child in children {
            let Some(name) = child.file_name().and_then(|n| n.to_str()) else {
                skipped_paths.push(child.to_string_lossy().to_string());
                continue;
            };
            if name.starts_with('.') {
                continue;
            }
            let Ok(lstat) = fs::symlink_metadata(&child) else {
                skipped_paths.push(child.to_string_lossy().to_string());
                continue;
            };
            if lstat.file_type().is_symlink() {
                skipped_paths.push(child.to_string_lossy().to_string());
                continue;
            }
            let Ok(canonical_child) = fs::canonicalize(&child) else {
                skipped_paths.push(child.to_string_lossy().to_string());
                continue;
            };
            if canonical_child != canonical_root && !canonical_child.starts_with(canonical_root) {
                skipped_paths.push(child.to_string_lossy().to_string());
                continue;
            }

            let rel_path = if rel_prefix.is_empty() {
                name.to_string()
            } else {
                format!("{rel_prefix}/{name}")
            };

            if lstat.is_dir() {
                if !visited.insert(canonical_child.clone()) {
                    skipped_paths.push(child.to_string_lossy().to_string());
                    continue;
                }
                let folder_id = format!("itm-{}", Uuid::new_v4());
                let clean_title =
                    validate_title(name, &self.limits).unwrap_or_else(|_| name.to_string());
                let folder_item = SpaceItem {
                    zone_id: None,
                    item_id: folder_id.clone(),
                    space_id: space_id.to_string(),
                    kind: SpaceItemKind::Folder,
                    author_device_id: author_device_id.to_string(),
                    parent_folder_id: Some(parent_id.to_string()),
                    title: clean_title,
                    note_text: None,
                    link_url: None,
                    file: None,
                    board_position: None,
                    revision: 1,
                    created_at_ms: now_ms,
                    updated_at_ms: now_ms,
                    deleted: false,
                };
                push_item(folder_item)?;
                self.walk_dir(
                    &child,
                    canonical_root,
                    root_name,
                    &rel_path,
                    &folder_id,
                    space_id,
                    author_device_id,
                    now_ms,
                    visited,
                    bindings,
                    skipped_paths,
                    total_size_bytes,
                    push_item,
                )?;
            } else {
                let full_rel = format!("{root_name}/{rel_path}");
                if validate_relative_path(&full_rel).is_err() {
                    skipped_paths.push(child.to_string_lossy().to_string());
                    continue;
                }
                let (item, binding) = make_file_entry(
                    &child,
                    &canonical_child,
                    &full_rel,
                    space_id,
                    Some(parent_id),
                    author_device_id,
                    &lstat,
                    now_ms,
                    &self.limits,
                );
                *total_size_bytes = total_size_bytes
                    .saturating_add(item.file.as_ref().map(|f| f.size_bytes).unwrap_or(0));
                bindings.push(binding);
                push_item(item)?;
            }
        }
        Ok(())
    }

    pub fn apply_signed_operation(
        &self,
        space_id: &str,
        op: &SpaceOperation,
        now_ms: i64,
    ) -> Result<SharedSpaceOpOutcome, SharedSpaceSyncError> {
        self.apply_operation(space_id, op, None, None, None, now_ms)
    }

    pub fn sign_zone_command(
        identity: &SpaceDeviceIdentity,
        cmd: &SpaceZoneCommand,
    ) -> Result<SpaceOperation, SharedSpaceSyncError> {
        validate_identifier(&cmd.op_id, "op_id", 128)?;
        let (action, target_item_id, base_item_revision, payload_json) = match &cmd.kind {
            SpaceZoneCommandKind::CreateZone {
                zone_id,
                title,
                board_position,
            } => (
                SpaceOperationAction::CreateZone,
                None,
                0,
                serde_json::to_string(&SharedSpaceCreateZonePayload {
                    zone_id: zone_id.clone(),
                    title: title.clone(),
                    board_position: board_position.clone(),
                }),
            ),
            SpaceZoneCommandKind::RenameZone {
                zone_id,
                base_zone_revision,
                title,
            } => (
                SpaceOperationAction::RenameZone,
                None,
                *base_zone_revision,
                serde_json::to_string(&SharedSpaceRenameZonePayload {
                    zone_id: zone_id.clone(),
                    base_zone_revision: *base_zone_revision,
                    title: title.clone(),
                }),
            ),
            SpaceZoneCommandKind::MoveZone {
                zone_id,
                base_zone_revision,
                world_origin,
            } => (
                SpaceOperationAction::MoveZone,
                None,
                *base_zone_revision,
                serde_json::to_string(&SharedSpaceMoveZonePayload {
                    zone_id: zone_id.clone(),
                    base_zone_revision: *base_zone_revision,
                    world_origin: *world_origin,
                }),
            ),
            SpaceZoneCommandKind::DissolveZone {
                zone_id,
                base_zone_revision,
            } => (
                SpaceOperationAction::DissolveZone,
                None,
                *base_zone_revision,
                serde_json::to_string(&SharedSpaceDissolveZonePayload {
                    zone_id: zone_id.clone(),
                    base_zone_revision: *base_zone_revision,
                }),
            ),
            SpaceZoneCommandKind::PutItemInZone {
                item_id,
                base_item_revision,
                target_zone_id,
                base_target_zone_revision,
                target_world_origin,
            } => (
                SpaceOperationAction::PutItemInZone,
                Some(item_id.clone()),
                *base_item_revision,
                serde_json::to_string(&SharedSpacePutItemInZonePayload {
                    target_zone_id: target_zone_id.clone(),
                    base_target_zone_revision: *base_target_zone_revision,
                    target_world_origin: *target_world_origin,
                }),
            ),
            SpaceZoneCommandKind::TransferItemZone {
                item_id,
                base_item_revision,
                source_zone_id,
                base_source_zone_revision,
                target_zone_id,
                base_target_zone_revision,
                target_world_origin,
            } => (
                SpaceOperationAction::TransferItemZone,
                Some(item_id.clone()),
                *base_item_revision,
                serde_json::to_string(&SharedSpaceTransferItemZonePayload {
                    source_zone_id: source_zone_id.clone(),
                    base_source_zone_revision: *base_source_zone_revision,
                    target_zone_id: target_zone_id.clone(),
                    base_target_zone_revision: *base_target_zone_revision,
                    target_world_origin: *target_world_origin,
                }),
            ),
            SpaceZoneCommandKind::ExtractItemFromZone {
                item_id,
                base_item_revision,
                source_zone_id,
                base_source_zone_revision,
                target_world_origin,
            } => (
                SpaceOperationAction::ExtractItemFromZone,
                Some(item_id.clone()),
                *base_item_revision,
                serde_json::to_string(&SharedSpaceExtractItemFromZonePayload {
                    source_zone_id: source_zone_id.clone(),
                    base_source_zone_revision: *base_source_zone_revision,
                    target_world_origin: *target_world_origin,
                }),
            ),
            SpaceZoneCommandKind::MoveCanvasItem {
                item_id,
                base_item_revision,
                expected_zone_id,
                base_zone_revision,
                target_world_origin,
            } => (
                SpaceOperationAction::MoveCanvasItem,
                Some(item_id.clone()),
                *base_item_revision,
                serde_json::to_string(&SharedSpaceMoveCanvasItemPayload {
                    expected_zone_id: expected_zone_id.clone(),
                    base_zone_revision: *base_zone_revision,
                    target_world_origin: *target_world_origin,
                }),
            ),
        };
        let payload_json =
            payload_json.map_err(|e| SharedSpaceSyncError::InvalidOperationPayload(e.to_string()))?;
        let op = SpaceOperation {
            op_id: cmd.op_id.clone(),
            space_id: cmd.space_id.clone(),
            sequence: None,
            author_device_id: identity.device_id.clone(),
            base_item_revision,
            action,
            target_item_id,
            access_generation: cmd.access_generation,
            created_at_ms: cmd.created_at_ms,
            payload_json,
            signature_b64: String::new(),
        };
        Ok(identity.sign_operation(op)?)
    }

    pub fn apply_zone_command(
        &self,
        space_id: &str,
        actor: &SpaceDeviceIdentity,
        cmd: &SpaceZoneCommand,
        now_ms: i64,
    ) -> Result<SharedSpaceOpOutcome, SharedSpaceSyncError> {
        if cmd.space_id != space_id {
            return Err(SharedSpaceSyncError::Crypto(SpaceCryptoError::WrongSpace));
        }
        let op = Self::sign_zone_command(actor, cmd)?;
        let actor_key = actor.public_key_b64();
        self.apply_operation(
            space_id,
            &op,
            None,
            None,
            Some((actor.device_id.as_str(), actor_key.as_str())),
            now_ms,
        )
    }

    pub fn apply_authenticated_zone_operation(
        &self,
        space_id: &str,
        actor_device_id: &str,
        actor_public_key_b64: &str,
        op: &SpaceOperation,
        now_ms: i64,
    ) -> Result<SharedSpaceOpOutcome, SharedSpaceSyncError> {
        if !is_zone_action(op.action)
            || op.author_device_id != actor_device_id
            || op.sequence.is_some()
            || op.payload_json.len() > self.limits.max_message_bytes
        {
            return Err(SharedSpaceAccessError::UnauthorizedRole.into());
        }
        self.apply_operation(
            space_id,
            op,
            None,
            None,
            Some((actor_device_id, actor_public_key_b64)),
            now_ms,
        )
    }

    /// Bind guest operations to the already authenticated DataChannel identity.
    pub fn apply_guest_move(
        &self,
        space_id: &str,
        guest_device_id: &str,
        op: &SpaceOperation,
        now_ms: i64,
    ) -> Result<SharedSpaceOpOutcome, SharedSpaceSyncError> {
        self.apply_operation(space_id, op, Some(guest_device_id), None, None, now_ms)
    }

    pub(super) fn apply_channel_move(
        &self,
        space_id: &str,
        identity: &SpaceDeviceIdentity,
        guest_device_id: &str,
        peer_key: &str,
        op: &SpaceOperation,
        now_ms: i64,
    ) -> Result<SharedSpaceOpOutcome, SharedSpaceSyncError> {
        self.apply_operation(
            space_id,
            op,
            Some(guest_device_id),
            Some((identity, peer_key)),
            None,
            now_ms,
        )
    }

    fn apply_operation(
        &self,
        space_id: &str,
        op: &SpaceOperation,
        guest_device_id: Option<&str>,
        channel: Option<(&SpaceDeviceIdentity, &str)>,
        authenticated_actor: Option<(&str, &str)>,
        now_ms: i64,
    ) -> Result<SharedSpaceOpOutcome, SharedSpaceSyncError> {
        if guest_device_id.is_some_and(|id| {
            op.author_device_id != id
                || op.action != SpaceOperationAction::MoveItem
                || op.sequence.is_some()
                || op.payload_json.len() > 4096
        }) {
            return Err(SharedSpaceAccessError::UnauthorizedRole.into());
        }
        if let Some((actor_id, _)) = authenticated_actor {
            if op.author_device_id != actor_id {
                return Err(SharedSpaceAccessError::UnauthorizedRole.into());
            }
        }
        let _guard = self.lock.lock().expect("sync lock");
        if op.space_id != space_id {
            return Err(SharedSpaceSyncError::Crypto(SpaceCryptoError::WrongSpace));
        }
        let mut doc = self.access.load_active_document_locked(space_id, now_ms)?;
        if doc.space.space_id != space_id {
            return Err(SharedSpaceSyncError::Crypto(SpaceCryptoError::WrongSpace));
        }

        let author = verify_member_for_write(
            &doc,
            space_id,
            &op.author_device_id,
            authenticated_actor.map(|(_, key)| key),
            op.access_generation,
        )?;

        // Bind both ends under the same catalog lock as the operation commit.
        if let Some((identity, key)) = channel {
            super::host::check_channel(&doc, identity, space_id, &op.author_device_id, key)?;
        }
        if guest_device_id.is_some() && author.role != SpaceRole::Member {
            return Err(SharedSpaceAccessError::UnauthorizedRole.into());
        }
        verify_operation(op, &author.public_key_b64)?;

        // A retry is meaningful only for an authenticated, current-generation signer.
        // Sequence is assigned locally, and a new ECDSA signature can cover identical bytes.
        if let Some(existing) = doc.op_log.iter().find(|o| o.op_id == op.op_id) {
            if canonical_operation_bytes(existing)? != canonical_operation_bytes(op)? {
                return Err(SharedSpaceSyncError::InvalidOperationPayload(
                    "operation ID reused for a different operation".into(),
                ));
            }
            return Ok(SharedSpaceOpOutcome::Duplicate {
                existing_sequence: existing.sequence.unwrap_or(0),
            });
        }

        let next_seq = doc
            .op_log
            .last()
            .and_then(|o| o.sequence)
            .or(doc.compacted_through_sequence)
            .unwrap_or(0)
            .checked_add(1)
            .ok_or_else(|| SharedSpaceSyncError::InvalidOperationPayload("sequence exhausted".into()))?;
        let next_catalog_rev = doc
            .space
            .catalog_revision
            .checked_add(1)
            .ok_or_else(|| SharedSpaceSyncError::InvalidOperationPayload("revision exhausted".into()))?;
        let mut committed = op.clone();
        committed.sequence = Some(next_seq);

        match op.action {
            SpaceOperationAction::CreateItem => {
                if author.role == SpaceRole::Viewer {
                    return Err(SharedSpaceAccessError::UnauthorizedRole.into());
                }
                if doc.items.len() >= self.limits.max_items_per_space {
                    return Err(SharedSpaceSyncError::ItemLimitExceeded);
                }
                let payload: SharedSpaceCreateItemPayload = decode_payload(&op.payload_json)?;
                let mut item = payload.item;
                if item.space_id != space_id || item.author_device_id != op.author_device_id ||
                    item.file.as_ref().is_some_and(|file| file.source_device_id != op.author_device_id) {
                    return Err(SharedSpaceSyncError::InvalidOperationPayload(
                        "author or space mismatch".into(),
                    ));
                }
                validate_title(&item.title, &self.limits)?;
                if let Some(note) = item.note_text.as_deref() {
                    validate_note_text(note, &self.limits)?;
                }
                if let Some(link) = item.link_url.as_deref() {
                    validate_link_url(link, &self.limits)?;
                }
                if let Some(file) = item.file.as_ref() {
                    validate_relative_path(&file.relative_path)?;
                    if let Some(tb) = file.thumbnail_bytes {
                        if tb > self.limits.max_thumbnail_bytes {
                            return Err(SharedSpaceSyncError::InvalidOperationPayload(
                                "thumbnail exceeds limit".into(),
                            ));
                        }
                    }
                }
                if let Some(existing) = doc.items.iter().find(|i| i.item_id == item.item_id) {
                    if existing.deleted {
                        return Ok(SharedSpaceOpOutcome::RejectedDeleted {
                            item_id: item.item_id,
                        });
                    }
                    return Ok(SharedSpaceOpOutcome::Duplicate {
                        existing_sequence: next_seq,
                    });
                }
                item.revision = item.revision.max(1);
                item.deleted = false;
                doc.items.push(item);
            }
            SpaceOperationAction::UpdateNote => {
                if author.role == SpaceRole::Viewer {
                    return Err(SharedSpaceAccessError::UnauthorizedRole.into());
                }
                let target_id = op
                    .target_item_id
                    .as_deref()
                    .ok_or_else(|| SharedSpaceSyncError::ItemNotFound(String::new()))?;
                let idx = doc
                    .items
                    .iter()
                    .position(|i| i.item_id == target_id)
                    .ok_or_else(|| SharedSpaceSyncError::ItemNotFound(target_id.to_string()))?;
                if doc.items[idx].author_device_id != op.author_device_id {
                    return Err(SharedSpaceAccessError::UnauthorizedRole.into());
                }
                if doc.items[idx].deleted {
                    return Ok(SharedSpaceOpOutcome::RejectedDeleted {
                        item_id: target_id.to_string(),
                    });
                }
                let payload: SharedSpaceUpdateNotePayload = decode_payload(&op.payload_json)?;
                validate_note_text(&payload.note_text, &self.limits)?;
                if op.base_item_revision != doc.items[idx].revision {
                    return Ok(SharedSpaceOpOutcome::NoteConflict {
                        item_id: target_id.to_string(),
                        server_revision: doc.items[idx].revision,
                        server_text: doc.items[idx].note_text.clone().unwrap_or_default(),
                        rejected_draft_text: payload.note_text,
                    });
                }
                doc.items[idx].note_text = Some(payload.note_text);
                doc.items[idx].revision += 1;
                doc.items[idx].updated_at_ms = op.created_at_ms;
            }
            SpaceOperationAction::UpdateLink => {
                if author.role == SpaceRole::Viewer {
                    return Err(SharedSpaceAccessError::UnauthorizedRole.into());
                }
                let target_id = op
                    .target_item_id
                    .as_deref()
                    .ok_or_else(|| SharedSpaceSyncError::ItemNotFound(String::new()))?;
                let idx = doc
                    .items
                    .iter()
                    .position(|i| i.item_id == target_id)
                    .ok_or_else(|| SharedSpaceSyncError::ItemNotFound(target_id.to_string()))?;
                if doc.items[idx].author_device_id != op.author_device_id {
                    return Err(SharedSpaceAccessError::UnauthorizedRole.into());
                }
                if doc.items[idx].deleted {
                    return Ok(SharedSpaceOpOutcome::RejectedDeleted {
                        item_id: target_id.to_string(),
                    });
                }
                let payload: SharedSpaceUpdateLinkPayload = decode_payload(&op.payload_json)?;
                let valid = validate_link_url(&payload.link_url, &self.limits)?;
                if op.base_item_revision != doc.items[idx].revision {
                    return Ok(SharedSpaceOpOutcome::VersionConflict {
                        item_id: target_id.to_string(),
                        server_revision: doc.items[idx].revision,
                    });
                }
                doc.items[idx].link_url = Some(valid.to_string());
                if let Some(t) = payload.title.as_deref() {
                    doc.items[idx].title = validate_title(t, &self.limits)?;
                }
                doc.items[idx].revision += 1;
                doc.items[idx].updated_at_ms = op.created_at_ms;
            }
            SpaceOperationAction::MoveItem => {
                if author.role == SpaceRole::Viewer {
                    return Err(SharedSpaceAccessError::UnauthorizedRole.into());
                }
                let target_id = op
                    .target_item_id
                    .as_deref()
                    .ok_or_else(|| SharedSpaceSyncError::ItemNotFound(String::new()))?;
                let idx = doc
                    .items
                    .iter()
                    .position(|i| i.item_id == target_id)
                    .ok_or_else(|| SharedSpaceSyncError::ItemNotFound(target_id.to_string()))?;
                if guest_device_id.is_none() && doc.items[idx].author_device_id != op.author_device_id {
                    return Err(SharedSpaceAccessError::UnauthorizedRole.into());
                }
                if doc.items[idx].deleted {
                    return Ok(SharedSpaceOpOutcome::RejectedDeleted {
                        item_id: target_id.to_string(),
                    });
                }
                let payload: SharedSpaceMoveItemPayload = decode_payload(&op.payload_json)?;
                if op.base_item_revision != doc.items[idx].revision {
                    return Ok(SharedSpaceOpOutcome::PositionConflict {
                        item_id: target_id.to_string(),
                        server_revision: doc.items[idx].revision,
                        accepted_position: doc.items[idx].board_position.clone(),
                    });
                }
                let item = &doc.items[idx];
                if guest_device_id.is_none() && item.zone_id.is_some() && payload.board_position.is_some() {
                    return Err(SharedSpaceSyncError::InvalidOperationPayload(
                        "cannot move zoned item without zone revision".into(),
                    ));
                }
                if guest_device_id.is_some() {
                    // A guest may only translate an existing card in world coordinates.
                    let (Some(old), Some(new)) = (&item.board_position, &payload.board_position) else {
                        return Err(SharedSpaceAccessError::UnauthorizedRole.into());
                    };
                    let fields: serde_json::Map<String, serde_json::Value> = decode_payload(&op.payload_json)?;
                    if item.space_id != space_id || item.zone_id.is_some() || payload.parent_folder_id.is_some()
                        || old.width != new.width || old.height != new.height || old.z_index != new.z_index
                        || fields.keys().any(|k| !matches!(k.as_str(), "board_position" | "parent_folder_id"))
                        || fields["board_position"].as_object().is_none_or(|frame| frame.len() != 5)
                    {
                        return Err(SharedSpaceAccessError::UnauthorizedRole.into());
                    }
                }
                if item.revision == u64::MAX || payload.board_position.as_ref().is_some_and(|pos|
                    !pos.x.is_finite() || !pos.y.is_finite() || !pos.width.is_finite()
                        || !pos.height.is_finite() || pos.width <= 0.0 || pos.height <= 0.0)
                {
                    return Err(SharedSpaceSyncError::InvalidOperationPayload("invalid card move".into()));
                }
                if let Some(p) = payload.parent_folder_id {
                    doc.items[idx].parent_folder_id = Some(p);
                }
                if let Some(pos) = payload.board_position {
                    doc.items[idx].board_position = Some(pos);
                }
                doc.items[idx].revision += 1;
                doc.items[idx].updated_at_ms = op.created_at_ms;
            }
            SpaceOperationAction::RenameItem => {
                if author.role == SpaceRole::Viewer {
                    return Err(SharedSpaceAccessError::UnauthorizedRole.into());
                }
                let target_id = op
                    .target_item_id
                    .as_deref()
                    .ok_or_else(|| SharedSpaceSyncError::ItemNotFound(String::new()))?;
                let idx = doc
                    .items
                    .iter()
                    .position(|i| i.item_id == target_id)
                    .ok_or_else(|| SharedSpaceSyncError::ItemNotFound(target_id.to_string()))?;
                if doc.items[idx].deleted {
                    return Ok(SharedSpaceOpOutcome::RejectedDeleted {
                        item_id: target_id.to_string(),
                    });
                }
                if doc.items[idx].author_device_id != op.author_device_id
                    && author.role != SpaceRole::Organizer
                {
                    return Err(SharedSpaceAccessError::UnauthorizedRole.into());
                }
                let payload: SharedSpaceRenameItemPayload = decode_payload(&op.payload_json)?;
                doc.items[idx].title = validate_title(&payload.title, &self.limits)?;
                doc.items[idx].revision += 1;
                doc.items[idx].updated_at_ms = op.created_at_ms;
            }
            SpaceOperationAction::UnpublishItem | SpaceOperationAction::DeleteItem => {
                let target_id = op
                    .target_item_id
                    .as_deref()
                    .ok_or_else(|| SharedSpaceSyncError::ItemNotFound(String::new()))?;
                let idx = doc
                    .items
                    .iter()
                    .position(|i| i.item_id == target_id)
                    .ok_or_else(|| SharedSpaceSyncError::ItemNotFound(target_id.to_string()))?;
                if doc.items[idx].deleted {
                    return Ok(SharedSpaceOpOutcome::Duplicate {
                        existing_sequence: next_seq,
                    });
                }
                if author.role == SpaceRole::Viewer
                    || (author.role == SpaceRole::Member
                        && doc.items[idx].author_device_id != op.author_device_id)
                {
                    return Err(SharedSpaceAccessError::UnauthorizedRole.into());
                }
                doc.items[idx].deleted = true;
                if let Some(file) = doc.items[idx].file.as_mut() {
                    file.availability = SpaceFileAvailability::Unpublished;
                }
                doc.items[idx].revision += 1;
                doc.items[idx].updated_at_ms = op.created_at_ms;
            }
            SpaceOperationAction::UpdateFileState => {
                let target_id = op
                    .target_item_id
                    .as_deref()
                    .ok_or_else(|| SharedSpaceSyncError::ItemNotFound(String::new()))?;
                let idx = doc
                    .items
                    .iter()
                    .position(|i| i.item_id == target_id)
                    .ok_or_else(|| SharedSpaceSyncError::ItemNotFound(target_id.to_string()))?;
                if doc.items[idx].deleted {
                    return Ok(SharedSpaceOpOutcome::RejectedDeleted {
                        item_id: target_id.to_string(),
                    });
                }
                let source_match = doc.items[idx]
                    .file
                    .as_ref()
                    .is_some_and(|f| f.source_device_id == op.author_device_id);
                if !source_match && author.role != SpaceRole::Organizer {
                    return Err(SharedSpaceAccessError::UnauthorizedRole.into());
                }
                let payload: SharedSpaceUpdateFileStatePayload = decode_payload(&op.payload_json)?;
                if let Some(file) = doc.items[idx].file.as_mut() {
                    file.availability = payload.availability;
                }
                doc.items[idx].revision += 1;
                doc.items[idx].updated_at_ms = op.created_at_ms;
            }
            SpaceOperationAction::UpdateFileVersion => {
                let target_id = op
                    .target_item_id
                    .as_deref()
                    .ok_or_else(|| SharedSpaceSyncError::ItemNotFound(String::new()))?;
                let idx = doc
                    .items
                    .iter()
                    .position(|i| i.item_id == target_id)
                    .ok_or_else(|| SharedSpaceSyncError::ItemNotFound(target_id.to_string()))?;
                if doc.items[idx].deleted {
                    return Ok(SharedSpaceOpOutcome::RejectedDeleted {
                        item_id: target_id.to_string(),
                    });
                }
                let source_match = doc.items[idx]
                    .file
                    .as_ref()
                    .is_some_and(|f| f.source_device_id == op.author_device_id);
                if !source_match {
                    return Err(SharedSpaceAccessError::UnauthorizedRole.into());
                }
                if op.base_item_revision != doc.items[idx].revision {
                    return Ok(SharedSpaceOpOutcome::VersionConflict {
                        item_id: target_id.to_string(),
                        server_revision: doc.items[idx].revision,
                    });
                }
                let payload: SharedSpaceUpdateFileVersionPayload =
                    decode_payload(&op.payload_json)?;
                if let Some(file) = doc.items[idx].file.as_mut() {
                    file.size_bytes = payload.size_bytes;
                    file.content_version = payload.content_version;
                    file.sha256_hex = payload.sha256_hex;
                    file.availability = SpaceFileAvailability::Available;
                }
                doc.items[idx].revision += 1;
                doc.items[idx].updated_at_ms = op.created_at_ms;
            }
            SpaceOperationAction::CreateZone => {
                check_zone_permission(&author, ZonePermission::CreateZone, None)?;
                if op.target_item_id.is_some() {
                    return Err(SharedSpaceSyncError::InvalidOperationPayload(
                        "create_zone must not set target_item_id".into(),
                    ));
                }
                let payload: SharedSpaceCreateZonePayload = decode_payload(&op.payload_json)?;
                doc.create_zone(
                    &payload.zone_id,
                    &payload.title,
                    &author.device_id,
                    payload.board_position,
                )?;
            }
            SpaceOperationAction::RenameZone => {
                if author.role == SpaceRole::Viewer {
                    return Err(SharedSpaceAccessError::UnauthorizedRole.into());
                }
                if op.target_item_id.is_some() {
                    return Err(SharedSpaceSyncError::InvalidOperationPayload(
                        "rename_zone must not set target_item_id".into(),
                    ));
                }
                let payload: SharedSpaceRenameZonePayload = decode_payload(&op.payload_json)?;
                let zone = doc
                    .canvas_zone(&payload.zone_id)
                    .ok_or_else(|| SpaceCanvasError::ZoneNotFound(payload.zone_id.clone()))?;
                check_zone_permission(
                    &author,
                    ZonePermission::ManageZone,
                    Some(&zone.author_device_id),
                )?;
                if payload.base_zone_revision != zone.revision {
                    return Ok(SharedSpaceOpOutcome::ZoneConflict {
                        zone_id: payload.zone_id,
                        server_zone_revision: Some(zone.revision),
                        item_id: None,
                        server_item_revision: None,
                        server_item_zone_id: None,
                    });
                }
                doc.rename_zone(&payload.zone_id, &payload.title)?;
            }
            SpaceOperationAction::MoveZone => {
                check_zone_permission(&author, ZonePermission::MoveSharedObject, None)?;
                if op.target_item_id.is_some() {
                    return Err(SharedSpaceSyncError::InvalidOperationPayload(
                        "move_zone must not set target_item_id".into(),
                    ));
                }
                let payload: SharedSpaceMoveZonePayload = decode_payload(&op.payload_json)?;
                let zone = doc
                    .canvas_zone(&payload.zone_id)
                    .ok_or_else(|| SpaceCanvasError::ZoneNotFound(payload.zone_id.clone()))?;
                if payload.base_zone_revision != zone.revision {
                    return Ok(SharedSpaceOpOutcome::ZoneConflict {
                        zone_id: payload.zone_id,
                        server_zone_revision: Some(zone.revision),
                        item_id: None,
                        server_item_revision: None,
                        server_item_zone_id: None,
                    });
                }
                doc.move_zone(&payload.zone_id, payload.world_origin)?;
            }
            SpaceOperationAction::DissolveZone => {
                if author.role == SpaceRole::Viewer {
                    return Err(SharedSpaceAccessError::UnauthorizedRole.into());
                }
                if op.target_item_id.is_some() {
                    return Err(SharedSpaceSyncError::InvalidOperationPayload(
                        "dissolve_zone must not set target_item_id".into(),
                    ));
                }
                let payload: SharedSpaceDissolveZonePayload = decode_payload(&op.payload_json)?;
                let zone = doc
                    .canvas_zone(&payload.zone_id)
                    .ok_or_else(|| SpaceCanvasError::ZoneNotFound(payload.zone_id.clone()))?;
                check_zone_permission(
                    &author,
                    ZonePermission::ManageZone,
                    Some(&zone.author_device_id),
                )?;
                if payload.base_zone_revision != zone.revision {
                    return Ok(SharedSpaceOpOutcome::ZoneConflict {
                        zone_id: payload.zone_id,
                        server_zone_revision: Some(zone.revision),
                        item_id: None,
                        server_item_revision: None,
                        server_item_zone_id: None,
                    });
                }
                doc.dissolve_zone(&payload.zone_id, Some(op.created_at_ms))?;
            }
            SpaceOperationAction::PutItemInZone => {
                check_zone_permission(&author, ZonePermission::MoveSharedObject, None)?;
                let target_id = op
                    .target_item_id
                    .as_deref()
                    .ok_or_else(|| SharedSpaceSyncError::ItemNotFound(String::new()))?;
                let payload: SharedSpacePutItemInZonePayload = decode_payload(&op.payload_json)?;
                let item = doc
                    .items
                    .iter()
                    .find(|i| i.item_id == target_id)
                    .ok_or_else(|| SharedSpaceSyncError::ItemNotFound(target_id.to_string()))?;
                if item.space_id != space_id {
                    return Err(SharedSpaceSyncError::Crypto(SpaceCryptoError::WrongSpace));
                }
                if item.deleted {
                    return Ok(SharedSpaceOpOutcome::RejectedDeleted {
                        item_id: target_id.to_string(),
                    });
                }
                let zone = doc
                    .canvas_zone(&payload.target_zone_id)
                    .ok_or_else(|| SpaceCanvasError::ZoneNotFound(payload.target_zone_id.clone()))?;
                if op.base_item_revision != item.revision
                    || payload.base_target_zone_revision != zone.revision
                {
                    return Ok(SharedSpaceOpOutcome::ZoneConflict {
                        zone_id: payload.target_zone_id,
                        server_zone_revision: Some(zone.revision),
                        item_id: Some(target_id.to_string()),
                        server_item_revision: Some(item.revision),
                        server_item_zone_id: item.zone_id.clone(),
                    });
                }
                doc.put_item_in_zone(
                    target_id,
                    &payload.target_zone_id,
                    payload.target_world_origin,
                    Some(op.created_at_ms),
                )?;
            }
            SpaceOperationAction::TransferItemZone => {
                check_zone_permission(&author, ZonePermission::MoveSharedObject, None)?;
                let target_id = op
                    .target_item_id
                    .as_deref()
                    .ok_or_else(|| SharedSpaceSyncError::ItemNotFound(String::new()))?;
                let payload: SharedSpaceTransferItemZonePayload = decode_payload(&op.payload_json)?;
                if payload.source_zone_id == payload.target_zone_id {
                    return Err(SpaceCanvasError::SameZoneTransfer(payload.source_zone_id).into());
                }
                let item = doc
                    .items
                    .iter()
                    .find(|i| i.item_id == target_id)
                    .ok_or_else(|| SharedSpaceSyncError::ItemNotFound(target_id.to_string()))?;
                if item.space_id != space_id {
                    return Err(SharedSpaceSyncError::Crypto(SpaceCryptoError::WrongSpace));
                }
                if item.deleted {
                    return Ok(SharedSpaceOpOutcome::RejectedDeleted {
                        item_id: target_id.to_string(),
                    });
                }
                if op.base_item_revision != item.revision
                    || item.zone_id.as_deref() != Some(payload.source_zone_id.as_str())
                {
                    let server_zone_revision = doc
                        .canvas_zone(&payload.source_zone_id)
                        .map(|z| z.revision);
                    return Ok(SharedSpaceOpOutcome::ZoneConflict {
                        zone_id: payload.source_zone_id,
                        server_zone_revision,
                        item_id: Some(target_id.to_string()),
                        server_item_revision: Some(item.revision),
                        server_item_zone_id: item.zone_id.clone(),
                    });
                }
                let src_zone = doc
                    .canvas_zone(&payload.source_zone_id)
                    .ok_or_else(|| SpaceCanvasError::ZoneNotFound(payload.source_zone_id.clone()))?;
                let dst_zone = doc
                    .canvas_zone(&payload.target_zone_id)
                    .ok_or_else(|| SpaceCanvasError::ZoneNotFound(payload.target_zone_id.clone()))?;
                if payload.base_source_zone_revision != src_zone.revision {
                    return Ok(SharedSpaceOpOutcome::ZoneConflict {
                        zone_id: payload.source_zone_id,
                        server_zone_revision: Some(src_zone.revision),
                        item_id: Some(target_id.to_string()),
                        server_item_revision: Some(item.revision),
                        server_item_zone_id: item.zone_id.clone(),
                    });
                }
                if payload.base_target_zone_revision != dst_zone.revision {
                    return Ok(SharedSpaceOpOutcome::ZoneConflict {
                        zone_id: payload.target_zone_id,
                        server_zone_revision: Some(dst_zone.revision),
                        item_id: Some(target_id.to_string()),
                        server_item_revision: Some(item.revision),
                        server_item_zone_id: item.zone_id.clone(),
                    });
                }
                doc.transfer_item_zone(
                    target_id,
                    &payload.source_zone_id,
                    &payload.target_zone_id,
                    payload.target_world_origin,
                    Some(op.created_at_ms),
                )?;
            }
            SpaceOperationAction::ExtractItemFromZone => {
                check_zone_permission(&author, ZonePermission::MoveSharedObject, None)?;
                let target_id = op
                    .target_item_id
                    .as_deref()
                    .ok_or_else(|| SharedSpaceSyncError::ItemNotFound(String::new()))?;
                let payload: SharedSpaceExtractItemFromZonePayload =
                    decode_payload(&op.payload_json)?;
                let item = doc
                    .items
                    .iter()
                    .find(|i| i.item_id == target_id)
                    .ok_or_else(|| SharedSpaceSyncError::ItemNotFound(target_id.to_string()))?;
                if item.space_id != space_id {
                    return Err(SharedSpaceSyncError::Crypto(SpaceCryptoError::WrongSpace));
                }
                if item.deleted {
                    return Ok(SharedSpaceOpOutcome::RejectedDeleted {
                        item_id: target_id.to_string(),
                    });
                }
                if op.base_item_revision != item.revision
                    || item.zone_id.as_deref() != Some(payload.source_zone_id.as_str())
                {
                    let server_zone_revision = doc
                        .canvas_zone(&payload.source_zone_id)
                        .map(|z| z.revision);
                    return Ok(SharedSpaceOpOutcome::ZoneConflict {
                        zone_id: payload.source_zone_id,
                        server_zone_revision,
                        item_id: Some(target_id.to_string()),
                        server_item_revision: Some(item.revision),
                        server_item_zone_id: item.zone_id.clone(),
                    });
                }
                let src_zone = doc
                    .canvas_zone(&payload.source_zone_id)
                    .ok_or_else(|| SpaceCanvasError::ZoneNotFound(payload.source_zone_id.clone()))?;
                if payload.base_source_zone_revision != src_zone.revision {
                    return Ok(SharedSpaceOpOutcome::ZoneConflict {
                        zone_id: payload.source_zone_id,
                        server_zone_revision: Some(src_zone.revision),
                        item_id: Some(target_id.to_string()),
                        server_item_revision: Some(item.revision),
                        server_item_zone_id: item.zone_id.clone(),
                    });
                }
                doc.extract_item_from_zone(
                    target_id,
                    &payload.source_zone_id,
                    payload.target_world_origin,
                    Some(op.created_at_ms),
                )?;
            }
            SpaceOperationAction::MoveCanvasItem => {
                check_zone_permission(&author, ZonePermission::MoveSharedObject, None)?;
                let target_id = op
                    .target_item_id
                    .as_deref()
                    .ok_or_else(|| SharedSpaceSyncError::ItemNotFound(String::new()))?;
                let payload: SharedSpaceMoveCanvasItemPayload = decode_payload(&op.payload_json)?;
                if payload.expected_zone_id.is_some() != payload.base_zone_revision.is_some() {
                    return Err(SharedSpaceSyncError::InvalidOperationPayload(
                        "expected_zone_id and base_zone_revision must both be set or omitted"
                            .into(),
                    ));
                }
                let item = doc
                    .items
                    .iter()
                    .find(|i| i.item_id == target_id)
                    .ok_or_else(|| SharedSpaceSyncError::ItemNotFound(target_id.to_string()))?;
                if item.space_id != space_id {
                    return Err(SharedSpaceSyncError::Crypto(SpaceCryptoError::WrongSpace));
                }
                if item.deleted {
                    return Ok(SharedSpaceOpOutcome::RejectedDeleted {
                        item_id: target_id.to_string(),
                    });
                }
                if op.base_item_revision != item.revision || item.zone_id != payload.expected_zone_id
                {
                    if let Some(zid) = item
                        .zone_id
                        .clone()
                        .or_else(|| payload.expected_zone_id.clone())
                    {
                        let server_zone_revision = doc.canvas_zone(&zid).map(|z| z.revision);
                        return Ok(SharedSpaceOpOutcome::ZoneConflict {
                            zone_id: zid,
                            server_zone_revision,
                            item_id: Some(target_id.to_string()),
                            server_item_revision: Some(item.revision),
                            server_item_zone_id: item.zone_id.clone(),
                        });
                    }
                    return Ok(SharedSpaceOpOutcome::PositionConflict {
                        item_id: target_id.to_string(),
                        server_revision: item.revision,
                        accepted_position: item.board_position.clone(),
                    });
                }
                if let Some(zid) = payload.expected_zone_id.as_deref() {
                    let zone = doc
                        .canvas_zone(zid)
                        .ok_or_else(|| SpaceCanvasError::ZoneNotFound(zid.to_string()))?;
                    if payload.base_zone_revision != Some(zone.revision) {
                        return Ok(SharedSpaceOpOutcome::ZoneConflict {
                            zone_id: zid.to_string(),
                            server_zone_revision: Some(zone.revision),
                            item_id: Some(target_id.to_string()),
                            server_item_revision: Some(item.revision),
                            server_item_zone_id: item.zone_id.clone(),
                        });
                    }
                }
                doc.move_canvas_item(
                    target_id,
                    payload.target_world_origin,
                    Some(op.created_at_ms),
                )?;
            }
            SpaceOperationAction::SetMemberRole
            | SpaceOperationAction::RevokeMember
            | SpaceOperationAction::SaveSpace
            | SpaceOperationAction::ExtendExpiry
            | SpaceOperationAction::CloseSpace => {
                if author.role != SpaceRole::Organizer {
                    return Err(SharedSpaceAccessError::UnauthorizedRole.into());
                }
            }
        }

        doc.space.catalog_revision = next_catalog_rev;
        doc.space.last_synced_at_ms = Some(now_ms);
        doc.op_log.push(committed);
        if doc.op_log.len() > self.limits.max_op_log_entries {
            let overflow = doc.op_log.len() - self.limits.max_op_log_entries;
            let last_dropped = doc.op_log[overflow - 1]
                .sequence
                .or(doc.compacted_through_sequence)
                .unwrap_or(0);
            doc.compacted_through_sequence = Some(last_dropped);
            doc.op_log.drain(0..overflow);
        }

        self.store
            .save_space_document(&doc)
            .map_err(|e| SharedSpaceSyncError::Store(e.to_string()))?;
        Ok(SharedSpaceOpOutcome::Applied {
            sequence: next_seq,
            catalog_revision: doc.space.catalog_revision,
        })
    }

    pub fn build_all_snapshot_pages(
        &self,
        space_id: &str,
        requester_device_id: &str,
        now_ms: i64,
    ) -> Result<Vec<SpaceSnapshotPage>, SharedSpaceSyncError> {
        let doc = self
            .access
            .authorized_document(space_id, requester_device_id, now_ms)?;
        doc.validate_canvas()
            .map_err(|e| SharedSpaceSyncError::Store(e.to_string()))?;

        let snapshot_sequence = doc
            .op_log
            .last()
            .and_then(|o| o.sequence)
            .or(doc.compacted_through_sequence)
            .unwrap_or(0);
        let page_size = self.limits.snapshot_page_size.max(1);
        let canvas_schema_version = doc.canvas.as_ref().map(|c| c.schema_version);
        let all_zones = doc
            .canvas
            .as_ref()
            .map(|c| c.zones.as_slice())
            .unwrap_or(&[]);
        let all_items = doc.items.as_slice();

        enum SnapshotEntry<'e> {
            Zone(&'e SpaceCanvasZone),
            Item(&'e SpaceItem),
        }

        if all_zones.is_empty() && all_items.is_empty() {
            let page = SpaceSnapshotPage {
                protocol_version: self.limits.protocol_version,
                space: doc.space,
                members: doc.members,
                page_index: 0,
                total_pages: 1,
                snapshot_sequence: Some(snapshot_sequence),
                canvas: canvas_schema_version.map(|schema_version| SpaceCanvasLayout {
                    schema_version,
                    zones: Vec::new(),
                }),
                items: Vec::new(),
            };
            let encoded_len = serde_json::to_vec(&page)
                .map(|v| v.len())
                .map_err(|e| SharedSpaceSyncError::Store(e.to_string()))?;
            if encoded_len > self.limits.max_snapshot_page_bytes {
                return Err(SharedSpaceSyncError::PageTooLarge);
            }
            return Ok(vec![page]);
        }

        let build_page = |entries: &[SnapshotEntry<'_>], page_index: usize, total_pages: usize| {
            let mut zones = Vec::new();
            let mut items = Vec::new();
            for entry in entries {
                match entry {
                    SnapshotEntry::Zone(z) => zones.push((*z).clone()),
                    SnapshotEntry::Item(i) => items.push((*i).clone()),
                }
            }
            let canvas = canvas_schema_version.and_then(|schema_version| {
                if !zones.is_empty() || (page_index == 0 && all_zones.is_empty()) {
                    Some(SpaceCanvasLayout {
                        schema_version,
                        zones,
                    })
                } else {
                    None
                }
            });
            SpaceSnapshotPage {
                protocol_version: self.limits.protocol_version,
                space: doc.space.clone(),
                members: doc.members.clone(),
                page_index,
                total_pages,
                snapshot_sequence: Some(snapshot_sequence),
                canvas,
                items,
            }
        };

        let envelope = SpaceSnapshotPage {
            protocol_version: self.limits.protocol_version,
            space: doc.space.clone(),
            members: doc.members.clone(),
            page_index: 0,
            total_pages: 1,
            snapshot_sequence: Some(snapshot_sequence),
            canvas: canvas_schema_version.map(|schema_version| SpaceCanvasLayout {
                schema_version,
                zones: Vec::new(),
            }),
            items: Vec::new(),
        };
        let base_overhead = serde_json::to_vec(&envelope)
            .map(|v| v.len())
            .map_err(|e| SharedSpaceSyncError::Store(e.to_string()))?;

        let mut entries = Vec::with_capacity(all_zones.len() + all_items.len());
        for z in all_zones {
            entries.push(SnapshotEntry::Zone(z));
        }
        for i in all_items {
            entries.push(SnapshotEntry::Item(i));
        }

        let mut buckets: Vec<Vec<SnapshotEntry<'_>>> = Vec::new();
        let mut current: Vec<SnapshotEntry<'_>> = Vec::new();
        let mut current_bytes = base_overhead;

        for entry in entries {
            let entry_bytes = match &entry {
                SnapshotEntry::Zone(z) => serde_json::to_vec(z),
                SnapshotEntry::Item(i) => serde_json::to_vec(i),
            }
            .map(|v| v.len())
            .map_err(|e| SharedSpaceSyncError::Store(e.to_string()))?;
            let exceeds_count = current.len() >= page_size;
            let exceeds_bytes =
                !current.is_empty() && (current_bytes + entry_bytes + 4 > self.limits.max_snapshot_page_bytes);
            if exceeds_count || exceeds_bytes {
                buckets.push(current);
                current = Vec::new();
                current_bytes = base_overhead;
            }
            current.push(entry);
            current_bytes += entry_bytes + 2;
        }
        if !current.is_empty() {
            buckets.push(current);
        }

        loop {
            let total = buckets.len();
            let mut pages = Vec::with_capacity(total);
            let mut split_idx = None;
            for (idx, bucket) in buckets.iter().enumerate() {
                let page = build_page(bucket, idx, total);
                let encoded_len = serde_json::to_vec(&page)
                    .map(|v| v.len())
                    .map_err(|e| SharedSpaceSyncError::Store(e.to_string()))?;
                if encoded_len > self.limits.max_snapshot_page_bytes {
                    if bucket.len() <= 1 {
                        return Err(SharedSpaceSyncError::PageTooLarge);
                    }
                    split_idx = Some(idx);
                    break;
                }
                pages.push(page);
            }
            if let Some(idx) = split_idx {
                let overflow = buckets[idx].pop().expect("bucket has > 1 entry");
                buckets.insert(idx + 1, vec![overflow]);
                continue;
            }
            return Ok(pages);
        }
    }

    pub fn fetch_delta(
        &self,
        space_id: &str,
        requester_device_id: &str,
        since_sequence: u64,
        now_ms: i64,
    ) -> Result<SharedSpaceDeltaResponse, SharedSpaceSyncError> {
        let doc = self.access.authorized_document(space_id, requester_device_id, now_ms)?;

        let gap_floor = doc.compacted_through_sequence.unwrap_or(0);
        if since_sequence < gap_floor {
            return Ok(SharedSpaceDeltaResponse::SnapshotRequired {
                catalog_revision: doc.space.catalog_revision,
            });
        }
        let latest = doc
            .op_log
            .last()
            .and_then(|o| o.sequence)
            .unwrap_or(gap_floor);
        if since_sequence >= latest {
            return Ok(SharedSpaceDeltaResponse::UpToDate {
                catalog_revision: doc.space.catalog_revision,
            });
        }
        let missing = doc
            .op_log
            .into_iter()
            .filter(|o| o.sequence.unwrap_or(0) > since_sequence)
            .collect();
        Ok(SharedSpaceDeltaResponse::Delta {
            ops: missing,
            catalog_revision: doc.space.catalog_revision,
        })
    }
}

#[allow(clippy::too_many_arguments)]
fn make_file_entry(
    file_path: &Path,
    canonical_path: &Path,
    relative_path: &str,
    space_id: &str,
    parent_folder_id: Option<&str>,
    author_device_id: &str,
    meta_fs: &fs::Metadata,
    now_ms: i64,
    limits: &SharedSpaceLimits,
) -> (SpaceItem, SpaceLocalFileBinding) {
    let size = meta_fs.len();
    let mod_ms = meta_fs
        .modified()
        .ok()
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0);
    let content_version = format!("v1-{size}-{mod_ms}");
    let item_id = format!("itm-{}", Uuid::new_v4());
    let display_name = file_path
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("File")
        .to_string();
    let clean_title = validate_title(&display_name, limits).unwrap_or_else(|_| "File".into());

    let meta = SpaceFileMetadata {
        source_device_id: author_device_id.to_string(),
        display_name: display_name.clone(),
        relative_path: relative_path.to_string(),
        size_bytes: size,
        mime_type: mime_for_ext(file_path.extension().and_then(|e| e.to_str()).unwrap_or("")),
        content_version: content_version.clone(),
        sha256_hex: None,
        availability: SpaceFileAvailability::Available,
        thumbnail_ref: None,
        thumbnail_width: None,
        thumbnail_height: None,
        thumbnail_bytes: None,
    };
    let item = SpaceItem {
        zone_id: None,
        item_id: item_id.clone(),
        space_id: space_id.to_string(),
        kind: SpaceItemKind::File,
        author_device_id: author_device_id.to_string(),
        parent_folder_id: parent_folder_id.map(|s| s.to_string()),
        title: clean_title,
        note_text: None,
        link_url: None,
        file: Some(meta),
        board_position: None,
        revision: 1,
        created_at_ms: now_ms,
        updated_at_ms: now_ms,
        deleted: false,
    };
    let binding = SpaceLocalFileBinding {
        item_id,
        space_id: space_id.to_string(),
        local_path: canonical_path.to_string_lossy().to_string(),
        volume_identifier: "local-volume".to_string(),
        volume_name: "Local".to_string(),
        expected_size_bytes: size,
        expected_modified_at_ms: mod_ms,
        verified_content_version: content_version,
        verified_sha256_hex: None,
        bookmark_b64: None,
        readable: true,
        last_checked_at_ms: now_ms,
    };
    (item, binding)
}

fn is_zone_action(action: SpaceOperationAction) -> bool {
    matches!(
        action,
        SpaceOperationAction::CreateZone
            | SpaceOperationAction::RenameZone
            | SpaceOperationAction::MoveZone
            | SpaceOperationAction::DissolveZone
            | SpaceOperationAction::PutItemInZone
            | SpaceOperationAction::TransferItemZone
            | SpaceOperationAction::ExtractItemFromZone
            | SpaceOperationAction::MoveCanvasItem
    )
}

fn decode_payload<T: for<'de> Deserialize<'de>>(json: &str) -> Result<T, SharedSpaceSyncError> {
    serde_json::from_str(json)
        .map_err(|e| SharedSpaceSyncError::InvalidOperationPayload(e.to_string()))
}

fn mime_for_ext(ext: &str) -> String {
    match ext.to_ascii_lowercase().as_str() {
        "jpg" | "jpeg" => "image/jpeg".to_string(),
        "png" => "image/png".to_string(),
        "webp" => "image/webp".to_string(),
        "gif" => "image/gif".to_string(),
        "heic" | "heif" => "image/heic".to_string(),
        "pdf" => "application/pdf".to_string(),
        "mov" => "video/quicktime".to_string(),
        "mp4" => "video/mp4".to_string(),
        _ => "application/octet-stream".to_string(),
    }
}

pub struct SharedSpaceClientReplica {
    limits: SharedSpaceLimits,
    pub space: Option<SharedSpace>,
    pub members: Vec<SpaceDeviceMember>,
    pub canvas: Option<SpaceCanvasLayout>,
    pub items_by_id: HashMap<String, SpaceItem>,
    pub deleted_item_ids: HashSet<String>,
    pub applied_op_ids: HashSet<String>,
    applied_op_digests: HashMap<String, Vec<u8>>,
    pub last_sequence: u64,
    pub requires_snapshot: bool,
    has_authoritative_sequence: bool,
}

impl Default for SharedSpaceClientReplica {
    fn default() -> Self {
        Self::with_limits(SPACE_LIMITS)
    }
}

impl SharedSpaceClientReplica {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn with_limits(limits: SharedSpaceLimits) -> Self {
        Self {
            limits,
            space: None,
            members: Vec::new(),
            canvas: None,
            items_by_id: HashMap::new(),
            deleted_item_ids: HashSet::new(),
            applied_op_ids: HashSet::new(),
            applied_op_digests: HashMap::new(),
            last_sequence: 0,
            requires_snapshot: false,
            has_authoritative_sequence: false,
        }
    }

    pub fn is_synchronized(&self) -> bool {
        self.space.is_some() && !self.requires_snapshot
    }

    pub fn canvas_zone(&self, zone_id: &str) -> Option<&SpaceCanvasZone> {
        self.canvas
            .as_ref()?
            .zones
            .iter()
            .find(|z| z.zone_id == zone_id)
    }

    pub fn world_position(&self, item: &SpaceItem) -> Option<SpaceBoardPosition> {
        let space = self.space.as_ref()?;
        let doc = SharedSpaceDocument {
            space: space.clone(),
            members: self.members.clone(),
            items: self.items_by_id.values().cloned().collect(),
            canvas: self.canvas.clone(),
            op_log: Vec::new(),
            invites: Vec::new(),
            compacted_through_sequence: None,
            remote_registration: None,
        };
        doc.world_position(item)
    }

    pub fn apply_snapshot_pages(
        &mut self,
        pages: &[SpaceSnapshotPage],
    ) -> Result<(), SharedSpaceReplicaError> {
        let Some(first) = pages.first() else {
            return Err(SharedSpaceReplicaError::EmptySnapshot);
        };
        let expected_total = first.total_pages;
        if expected_total == 0 {
            return Err(SharedSpaceReplicaError::IncompletePages);
        }
        if pages.len() != expected_total {
            return Err(SharedSpaceReplicaError::IncompletePages);
        }

        let max_count = self.limits.snapshot_page_size.max(1);
        let mut by_index: HashMap<usize, &SpaceSnapshotPage> = HashMap::with_capacity(expected_total);
        for page in pages {
            if page.protocol_version != self.limits.protocol_version {
                return Err(SharedSpaceReplicaError::UnsupportedProtocolVersion(
                    page.protocol_version,
                ));
            }
            if page.total_pages != expected_total {
                return Err(SharedSpaceReplicaError::InconsistentMetadata(
                    "total_pages mismatch",
                ));
            }
            if page.page_index >= expected_total {
                return Err(SharedSpaceReplicaError::PageOutOfRange(page.page_index));
            }
            if by_index.insert(page.page_index, page).is_some() {
                return Err(SharedSpaceReplicaError::DuplicatePageIndex(page.page_index));
            }
            if page.space != first.space {
                return Err(SharedSpaceReplicaError::InconsistentMetadata(
                    "space mismatch across pages",
                ));
            }
            if page.members != first.members {
                return Err(SharedSpaceReplicaError::InconsistentMetadata(
                    "members mismatch across pages",
                ));
            }
            if page.snapshot_sequence != first.snapshot_sequence {
                return Err(SharedSpaceReplicaError::InconsistentMetadata(
                    "snapshot_sequence mismatch across pages",
                ));
            }
            let entry_count = page
                .canvas
                .as_ref()
                .map(|c| c.zones.len())
                .unwrap_or(0)
                + page.items.len();
            if entry_count > max_count {
                return Err(SharedSpaceReplicaError::PageLimitExceeded);
            }
            let encoded_len = serde_json::to_vec(page)
                .map(|v| v.len())
                .unwrap_or(self.limits.max_snapshot_page_bytes + 1);
            if encoded_len > self.limits.max_snapshot_page_bytes {
                return Err(SharedSpaceReplicaError::PageLimitExceeded);
            }
        }

        let mut member_ids = HashSet::with_capacity(first.members.len());
        for member in &first.members {
            if !member_ids.insert(member.device_id.as_str()) {
                return Err(SharedSpaceReplicaError::DuplicateMemberId(
                    member.device_id.clone(),
                ));
            }
        }

        let candidate_seq = first.snapshot_sequence;
        if let Some(current_space) = &self.space {
            if first.space.space_id != current_space.space_id {
                return Err(SharedSpaceReplicaError::Rollback("space_id changed"));
            }
            if first.space.access_generation < current_space.access_generation {
                return Err(SharedSpaceReplicaError::Rollback(
                    "access_generation rollback",
                ));
            }
            if first.space.catalog_revision < current_space.catalog_revision {
                return Err(SharedSpaceReplicaError::Rollback(
                    "catalog_revision rollback",
                ));
            }
            if let Some(seq) = candidate_seq {
                if seq < self.last_sequence {
                    return Err(SharedSpaceReplicaError::Rollback(
                        "snapshot_sequence rollback",
                    ));
                }
            } else if self.last_sequence > 0 {
                return Err(SharedSpaceReplicaError::Rollback(
                    "missing snapshot_sequence would roll back sequence",
                ));
            }
        }

        let mut saw_canvas = false;
        let mut canvas_schema_version = 1u32;
        let mut all_zones: Vec<SpaceCanvasZone> = Vec::new();
        let mut seen_zones: HashSet<String> = HashSet::new();
        let mut all_items: Vec<SpaceItem> = Vec::new();
        let mut new_items: HashMap<String, SpaceItem> = HashMap::new();
        let mut new_deleted: HashSet<String> = HashSet::new();

        for idx in 0..expected_total {
            let page = by_index
                .get(&idx)
                .ok_or(SharedSpaceReplicaError::IncompletePages)?;
            if let Some(page_canvas) = &page.canvas {
                if !saw_canvas {
                    saw_canvas = true;
                    canvas_schema_version = page_canvas.schema_version;
                } else if page_canvas.schema_version != canvas_schema_version {
                    return Err(SharedSpaceReplicaError::InvalidCanvas(
                        "canvas schema_version mismatch across pages".to_string(),
                    ));
                }
                if page_canvas.schema_version != 1 {
                    return Err(SharedSpaceReplicaError::InvalidCanvas(format!(
                        "unsupported canvas schema_version {}",
                        page_canvas.schema_version
                    )));
                }
                for zone in &page_canvas.zones {
                    if !seen_zones.insert(zone.zone_id.clone()) {
                        return Err(SharedSpaceReplicaError::DuplicateZoneId(
                            zone.zone_id.clone(),
                        ));
                    }
                    all_zones.push(zone.clone());
                    if all_zones.len() > self.limits.max_items_per_space {
                        return Err(SharedSpaceReplicaError::ZoneLimitExceeded);
                    }
                }
            }
            for item in &page.items {
                if item.space_id != first.space.space_id {
                    return Err(SharedSpaceReplicaError::CrossSpaceItem(
                        item.item_id.clone(),
                    ));
                }
                if new_items.contains_key(&item.item_id) {
                    return Err(SharedSpaceReplicaError::DuplicateItemId(
                        item.item_id.clone(),
                    ));
                }
                all_items.push(item.clone());
                if all_items.len() > self.limits.max_items_per_space {
                    return Err(SharedSpaceReplicaError::ItemLimitExceeded);
                }
                if item.deleted {
                    new_deleted.insert(item.item_id.clone());
                }
                new_items.insert(item.item_id.clone(), item.clone());
            }
        }

        let assembled_canvas = saw_canvas.then_some(SpaceCanvasLayout {
            schema_version: canvas_schema_version,
            zones: all_zones,
        });
        let candidate_doc = SharedSpaceDocument {
            space: first.space.clone(),
            members: first.members.clone(),
            items: all_items,
            canvas: assembled_canvas.clone(),
            op_log: Vec::new(),
            invites: Vec::new(),
            compacted_through_sequence: None,
            remote_registration: None,
        };
        candidate_doc
            .validate_canvas()
            .map_err(|e| SharedSpaceReplicaError::InvalidCanvas(e.to_string()))?;

        self.space = Some(first.space.clone());
        self.members = first.members.clone();
        self.canvas = assembled_canvas;
        self.items_by_id = new_items;
        self.deleted_item_ids = new_deleted;
        self.applied_op_ids.clear();
        self.applied_op_digests.clear();
        self.last_sequence = candidate_seq.unwrap_or(0);
        self.has_authoritative_sequence = candidate_seq.is_some();
        self.requires_snapshot = false;
        Ok(())
    }

    pub fn replace_with_snapshot_pages(&mut self, pages: &[SpaceSnapshotPage], at_sequence: u64) {
        let Some(first) = pages.first() else {
            return;
        };
        if at_sequence != first.snapshot_sequence.unwrap_or(0) {
            return;
        }
        let _ = self.apply_snapshot_pages(pages);
    }

    pub fn apply_delta_operation(&mut self, op: &SpaceOperation) -> SharedSpaceReplicaDeltaOutcome {
        if self.requires_snapshot {
            return SharedSpaceReplicaDeltaOutcome::SnapshotRequired(
                "replica requires snapshot".into(),
            );
        }
        let Some(current_space) = self.space.clone() else {
            self.requires_snapshot = true;
            return SharedSpaceReplicaDeltaOutcome::SnapshotRequired(
                "replica has no snapshot".into(),
            );
        };
        let Ok(canonical_bytes) = canonical_operation_bytes(op) else {
            self.requires_snapshot = true;
            return SharedSpaceReplicaDeltaOutcome::SnapshotRequired(
                "invalid operation fields".into(),
            );
        };
        if self.applied_op_ids.contains(&op.op_id) {
            if op.space_id == current_space.space_id
                && self.applied_op_digests.get(&op.op_id) == Some(&canonical_bytes)
            {
                return SharedSpaceReplicaDeltaOutcome::Duplicate;
            }
            self.requires_snapshot = true;
            return SharedSpaceReplicaDeltaOutcome::SnapshotRequired(
                "op_id reused with different content".into(),
            );
        }
        if op.space_id != current_space.space_id {
            self.requires_snapshot = true;
            return SharedSpaceReplicaDeltaOutcome::SnapshotRequired("wrong space".into());
        }
        let Some(seq) = op.sequence else {
            self.requires_snapshot = true;
            return SharedSpaceReplicaDeltaOutcome::SnapshotRequired(
                "missing operation sequence".into(),
            );
        };
        if self.has_authoritative_sequence
            && seq <= self.last_sequence
            && op.access_generation <= current_space.access_generation
        {
            return SharedSpaceReplicaDeltaOutcome::Duplicate;
        }
        if !self.has_authoritative_sequence {
            self.requires_snapshot = true;
            return SharedSpaceReplicaDeltaOutcome::SnapshotRequired(
                "legacy snapshot lacks authoritative sequence".into(),
            );
        }
        let Some(expected_seq) = self.last_sequence.checked_add(1) else {
            self.requires_snapshot = true;
            return SharedSpaceReplicaDeltaOutcome::SnapshotRequired("sequence exhausted".into());
        };
        if seq != expected_seq {
            self.requires_snapshot = true;
            return SharedSpaceReplicaDeltaOutcome::SnapshotRequired("sequence gap".into());
        }
        if op.access_generation != current_space.access_generation {
            self.requires_snapshot = true;
            return SharedSpaceReplicaDeltaOutcome::SnapshotRequired(
                "access_generation mismatch".into(),
            );
        }
        let Some(next_catalog_rev) = current_space.catalog_revision.checked_add(1) else {
            self.requires_snapshot = true;
            return SharedSpaceReplicaDeltaOutcome::SnapshotRequired(
                "catalog revision exhausted".into(),
            );
        };

        let mut ordered_items: Vec<SpaceItem> = self.items_by_id.values().cloned().collect();
        ordered_items.sort_by(|a, b| a.item_id.cmp(&b.item_id));
        let mut draft = SharedSpaceDocument {
            space: current_space.clone(),
            members: self.members.clone(),
            items: ordered_items,
            canvas: self.canvas.clone(),
            op_log: Vec::new(),
            invites: Vec::new(),
            compacted_through_sequence: None,
            remote_registration: None,
        };

        let apply_result: Result<(), String> = (|| match op.action {
            SpaceOperationAction::CreateItem => {
                let payload: SharedSpaceCreateItemPayload =
                    serde_json::from_str(&op.payload_json).map_err(|e| e.to_string())?;
                let mut item = payload.item;
                if let Some(target_id) = op.target_item_id.as_deref() {
                    if target_id != item.item_id {
                        return Err("create_item target_item_id mismatch".into());
                    }
                }
                if item.space_id != current_space.space_id
                    || item.author_device_id != op.author_device_id
                    || item
                        .file
                        .as_ref()
                        .is_some_and(|f| f.source_device_id != op.author_device_id)
                {
                    return Err("create_item author or space mismatch".into());
                }
                validate_title(&item.title, &self.limits).map_err(|e| e.to_string())?;
                if let Some(note) = item.note_text.as_deref() {
                    validate_note_text(note, &self.limits).map_err(|e| e.to_string())?;
                }
                if let Some(link) = item.link_url.as_deref() {
                    validate_link_url(link, &self.limits).map_err(|e| e.to_string())?;
                }
                if let Some(file) = item.file.as_ref() {
                    validate_relative_path(&file.relative_path).map_err(|e| e.to_string())?;
                    if let Some(tb) = file.thumbnail_bytes {
                        if tb > self.limits.max_thumbnail_bytes {
                            return Err("thumbnail exceeds limit".into());
                        }
                    }
                }
                if self.deleted_item_ids.contains(&item.item_id)
                    || self.items_by_id.contains_key(&item.item_id)
                {
                    return Err("create_item conflicts with existing or deleted item".into());
                }
                if draft.items.len() >= self.limits.max_items_per_space {
                    return Err("item limit exceeded".into());
                }
                item.revision = item.revision.max(1);
                item.deleted = false;
                draft.items.push(item);
                Ok(())
            }
            SpaceOperationAction::UpdateNote => {
                let target_id = op
                    .target_item_id
                    .as_deref()
                    .ok_or_else(|| "missing target_item_id".to_string())?;
                let idx = draft
                    .items
                    .iter()
                    .position(|i| i.item_id == target_id && !i.deleted)
                    .ok_or_else(|| "update_note target missing or deleted".to_string())?;
                let payload: SharedSpaceUpdateNotePayload =
                    serde_json::from_str(&op.payload_json).map_err(|e| e.to_string())?;
                validate_note_text(&payload.note_text, &self.limits).map_err(|e| e.to_string())?;
                if op.base_item_revision != draft.items[idx].revision {
                    return Err("update_note revision mismatch".into());
                }
                let next_rev = draft.items[idx]
                    .revision
                    .checked_add(1)
                    .ok_or_else(|| "item revision overflow".to_string())?;
                draft.items[idx].note_text = Some(payload.note_text);
                draft.items[idx].revision = next_rev;
                draft.items[idx].updated_at_ms = op.created_at_ms;
                Ok(())
            }
            SpaceOperationAction::UpdateLink => {
                let target_id = op
                    .target_item_id
                    .as_deref()
                    .ok_or_else(|| "missing target_item_id".to_string())?;
                let idx = draft
                    .items
                    .iter()
                    .position(|i| i.item_id == target_id && !i.deleted)
                    .ok_or_else(|| "update_link target missing or deleted".to_string())?;
                let payload: SharedSpaceUpdateLinkPayload =
                    serde_json::from_str(&op.payload_json).map_err(|e| e.to_string())?;
                let valid =
                    validate_link_url(&payload.link_url, &self.limits).map_err(|e| e.to_string())?;
                if op.base_item_revision != draft.items[idx].revision {
                    return Err("update_link revision mismatch".into());
                }
                let next_rev = draft.items[idx]
                    .revision
                    .checked_add(1)
                    .ok_or_else(|| "item revision overflow".to_string())?;
                draft.items[idx].link_url = Some(valid.to_string());
                if let Some(title) = payload.title.as_deref() {
                    draft.items[idx].title =
                        validate_title(title, &self.limits).map_err(|e| e.to_string())?;
                }
                draft.items[idx].revision = next_rev;
                draft.items[idx].updated_at_ms = op.created_at_ms;
                Ok(())
            }
            SpaceOperationAction::MoveItem => {
                let target_id = op
                    .target_item_id
                    .as_deref()
                    .ok_or_else(|| "missing target_item_id".to_string())?;
                let idx = draft
                    .items
                    .iter()
                    .position(|i| i.item_id == target_id && !i.deleted)
                    .ok_or_else(|| "move_item target missing or deleted".to_string())?;
                let payload: SharedSpaceMoveItemPayload =
                    serde_json::from_str(&op.payload_json).map_err(|e| e.to_string())?;
                if op.base_item_revision != draft.items[idx].revision {
                    return Err("move_item revision mismatch".into());
                }
                if draft.items[idx].zone_id.is_some() && payload.board_position.is_some() {
                    return Err("cannot move zoned item via move_item".into());
                }
                if let Some(pos) = &payload.board_position {
                    if !pos.x.is_finite()
                        || !pos.y.is_finite()
                        || !pos.width.is_finite()
                        || !pos.height.is_finite()
                        || pos.width <= 0.0
                        || pos.height <= 0.0
                    {
                        return Err("invalid board_position".into());
                    }
                }
                let next_rev = draft.items[idx]
                    .revision
                    .checked_add(1)
                    .ok_or_else(|| "item revision overflow".to_string())?;
                if let Some(p) = payload.parent_folder_id {
                    draft.items[idx].parent_folder_id = Some(p);
                }
                if let Some(pos) = payload.board_position {
                    draft.items[idx].board_position = Some(pos);
                }
                draft.items[idx].revision = next_rev;
                draft.items[idx].updated_at_ms = op.created_at_ms;
                Ok(())
            }
            SpaceOperationAction::RenameItem => {
                let target_id = op
                    .target_item_id
                    .as_deref()
                    .ok_or_else(|| "missing target_item_id".to_string())?;
                let idx = draft
                    .items
                    .iter()
                    .position(|i| i.item_id == target_id && !i.deleted)
                    .ok_or_else(|| "rename_item target missing or deleted".to_string())?;
                let payload: SharedSpaceRenameItemPayload =
                    serde_json::from_str(&op.payload_json).map_err(|e| e.to_string())?;
                let clean_title =
                    validate_title(&payload.title, &self.limits).map_err(|e| e.to_string())?;
                let next_rev = draft.items[idx]
                    .revision
                    .checked_add(1)
                    .ok_or_else(|| "item revision overflow".to_string())?;
                draft.items[idx].title = clean_title;
                draft.items[idx].revision = next_rev;
                draft.items[idx].updated_at_ms = op.created_at_ms;
                Ok(())
            }
            SpaceOperationAction::UnpublishItem | SpaceOperationAction::DeleteItem => {
                let target_id = op
                    .target_item_id
                    .as_deref()
                    .ok_or_else(|| "missing target_item_id".to_string())?;
                let idx = draft
                    .items
                    .iter()
                    .position(|i| i.item_id == target_id && !i.deleted)
                    .ok_or_else(|| "delete target missing or already deleted".to_string())?;
                let next_rev = draft.items[idx]
                    .revision
                    .checked_add(1)
                    .ok_or_else(|| "item revision overflow".to_string())?;
                draft.items[idx].deleted = true;
                if let Some(file) = draft.items[idx].file.as_mut() {
                    file.availability = SpaceFileAvailability::Unpublished;
                }
                draft.items[idx].revision = next_rev;
                draft.items[idx].updated_at_ms = op.created_at_ms;
                Ok(())
            }
            SpaceOperationAction::UpdateFileState => {
                let target_id = op
                    .target_item_id
                    .as_deref()
                    .ok_or_else(|| "missing target_item_id".to_string())?;
                let idx = draft
                    .items
                    .iter()
                    .position(|i| i.item_id == target_id && !i.deleted)
                    .ok_or_else(|| "update_file_state target missing or deleted".to_string())?;
                let payload: SharedSpaceUpdateFileStatePayload =
                    serde_json::from_str(&op.payload_json).map_err(|e| e.to_string())?;
                let next_rev = draft.items[idx]
                    .revision
                    .checked_add(1)
                    .ok_or_else(|| "item revision overflow".to_string())?;
                if let Some(file) = draft.items[idx].file.as_mut() {
                    file.availability = payload.availability;
                }
                draft.items[idx].revision = next_rev;
                draft.items[idx].updated_at_ms = op.created_at_ms;
                Ok(())
            }
            SpaceOperationAction::UpdateFileVersion => {
                let target_id = op
                    .target_item_id
                    .as_deref()
                    .ok_or_else(|| "missing target_item_id".to_string())?;
                let idx = draft
                    .items
                    .iter()
                    .position(|i| i.item_id == target_id && !i.deleted)
                    .ok_or_else(|| "update_file_version target missing or deleted".to_string())?;
                if op.base_item_revision != draft.items[idx].revision {
                    return Err("update_file_version revision mismatch".into());
                }
                let payload: SharedSpaceUpdateFileVersionPayload =
                    serde_json::from_str(&op.payload_json).map_err(|e| e.to_string())?;
                let next_rev = draft.items[idx]
                    .revision
                    .checked_add(1)
                    .ok_or_else(|| "item revision overflow".to_string())?;
                if let Some(file) = draft.items[idx].file.as_mut() {
                    file.size_bytes = payload.size_bytes;
                    file.content_version = payload.content_version;
                    file.sha256_hex = payload.sha256_hex;
                    file.availability = SpaceFileAvailability::Available;
                }
                draft.items[idx].revision = next_rev;
                draft.items[idx].updated_at_ms = op.created_at_ms;
                Ok(())
            }
            SpaceOperationAction::CreateZone => {
                if op.target_item_id.is_some() {
                    return Err("create_zone must not set target_item_id".into());
                }
                let payload: SharedSpaceCreateZonePayload =
                    serde_json::from_str(&op.payload_json).map_err(|e| e.to_string())?;
                draft
                    .create_zone(
                        &payload.zone_id,
                        &payload.title,
                        &op.author_device_id,
                        payload.board_position,
                    )
                    .map(|_| ())
                    .map_err(|e| e.to_string())
            }
            SpaceOperationAction::RenameZone => {
                if op.target_item_id.is_some() {
                    return Err("rename_zone must not set target_item_id".into());
                }
                let payload: SharedSpaceRenameZonePayload =
                    serde_json::from_str(&op.payload_json).map_err(|e| e.to_string())?;
                let zone_rev = draft
                    .canvas_zone(&payload.zone_id)
                    .map(|z| z.revision)
                    .ok_or_else(|| "rename_zone zone not found".to_string())?;
                if payload.base_zone_revision != zone_rev {
                    return Err("rename_zone revision mismatch".into());
                }
                draft
                    .rename_zone(&payload.zone_id, &payload.title)
                    .map(|_| ())
                    .map_err(|e| e.to_string())
            }
            SpaceOperationAction::MoveZone => {
                if op.target_item_id.is_some() {
                    return Err("move_zone must not set target_item_id".into());
                }
                let payload: SharedSpaceMoveZonePayload =
                    serde_json::from_str(&op.payload_json).map_err(|e| e.to_string())?;
                let zone_rev = draft
                    .canvas_zone(&payload.zone_id)
                    .map(|z| z.revision)
                    .ok_or_else(|| "move_zone zone not found".to_string())?;
                if payload.base_zone_revision != zone_rev {
                    return Err("move_zone revision mismatch".into());
                }
                draft
                    .move_zone(&payload.zone_id, payload.world_origin)
                    .map(|_| ())
                    .map_err(|e| e.to_string())
            }
            SpaceOperationAction::DissolveZone => {
                if op.target_item_id.is_some() {
                    return Err("dissolve_zone must not set target_item_id".into());
                }
                let payload: SharedSpaceDissolveZonePayload =
                    serde_json::from_str(&op.payload_json).map_err(|e| e.to_string())?;
                let zone_rev = draft
                    .canvas_zone(&payload.zone_id)
                    .map(|z| z.revision)
                    .ok_or_else(|| "dissolve_zone zone not found".to_string())?;
                if payload.base_zone_revision != zone_rev {
                    return Err("dissolve_zone revision mismatch".into());
                }
                draft
                    .dissolve_zone(&payload.zone_id, Some(op.created_at_ms))
                    .map(|_| ())
                    .map_err(|e| e.to_string())
            }
            SpaceOperationAction::PutItemInZone => {
                let target_id = op
                    .target_item_id
                    .as_deref()
                    .ok_or_else(|| "missing target_item_id".to_string())?;
                let payload: SharedSpacePutItemInZonePayload =
                    serde_json::from_str(&op.payload_json).map_err(|e| e.to_string())?;
                let item = draft
                    .items
                    .iter()
                    .find(|i| i.item_id == target_id && !i.deleted)
                    .ok_or_else(|| "put_item_in_zone target missing or deleted".to_string())?;
                let zone_rev = draft
                    .canvas_zone(&payload.target_zone_id)
                    .map(|z| z.revision)
                    .ok_or_else(|| "put_item_in_zone zone not found".to_string())?;
                if item.space_id != current_space.space_id
                    || op.base_item_revision != item.revision
                    || payload.base_target_zone_revision != zone_rev
                {
                    return Err("put_item_in_zone revision or space mismatch".into());
                }
                draft
                    .put_item_in_zone(
                        target_id,
                        &payload.target_zone_id,
                        payload.target_world_origin,
                        Some(op.created_at_ms),
                    )
                    .map(|_| ())
                    .map_err(|e| e.to_string())
            }
            SpaceOperationAction::TransferItemZone => {
                let target_id = op
                    .target_item_id
                    .as_deref()
                    .ok_or_else(|| "missing target_item_id".to_string())?;
                let payload: SharedSpaceTransferItemZonePayload =
                    serde_json::from_str(&op.payload_json).map_err(|e| e.to_string())?;
                if payload.source_zone_id == payload.target_zone_id {
                    return Err("same zone transfer".into());
                }
                let item = draft
                    .items
                    .iter()
                    .find(|i| i.item_id == target_id && !i.deleted)
                    .ok_or_else(|| "transfer_item_zone target missing or deleted".to_string())?;
                if item.space_id != current_space.space_id
                    || op.base_item_revision != item.revision
                    || item.zone_id.as_deref() != Some(payload.source_zone_id.as_str())
                {
                    return Err("transfer_item_zone item mismatch".into());
                }
                let src_rev = draft
                    .canvas_zone(&payload.source_zone_id)
                    .map(|z| z.revision)
                    .ok_or_else(|| "transfer_item_zone source zone not found".to_string())?;
                let dst_rev = draft
                    .canvas_zone(&payload.target_zone_id)
                    .map(|z| z.revision)
                    .ok_or_else(|| "transfer_item_zone target zone not found".to_string())?;
                if payload.base_source_zone_revision != src_rev
                    || payload.base_target_zone_revision != dst_rev
                {
                    return Err("transfer_item_zone zone revision mismatch".into());
                }
                draft
                    .transfer_item_zone(
                        target_id,
                        &payload.source_zone_id,
                        &payload.target_zone_id,
                        payload.target_world_origin,
                        Some(op.created_at_ms),
                    )
                    .map(|_| ())
                    .map_err(|e| e.to_string())
            }
            SpaceOperationAction::ExtractItemFromZone => {
                let target_id = op
                    .target_item_id
                    .as_deref()
                    .ok_or_else(|| "missing target_item_id".to_string())?;
                let payload: SharedSpaceExtractItemFromZonePayload =
                    serde_json::from_str(&op.payload_json).map_err(|e| e.to_string())?;
                let item = draft
                    .items
                    .iter()
                    .find(|i| i.item_id == target_id && !i.deleted)
                    .ok_or_else(|| {
                        "extract_item_from_zone target missing or deleted".to_string()
                    })?;
                if item.space_id != current_space.space_id
                    || op.base_item_revision != item.revision
                    || item.zone_id.as_deref() != Some(payload.source_zone_id.as_str())
                {
                    return Err("extract_item_from_zone item mismatch".into());
                }
                let src_rev = draft
                    .canvas_zone(&payload.source_zone_id)
                    .map(|z| z.revision)
                    .ok_or_else(|| "extract_item_from_zone source zone not found".to_string())?;
                if payload.base_source_zone_revision != src_rev {
                    return Err("extract_item_from_zone zone revision mismatch".into());
                }
                draft
                    .extract_item_from_zone(
                        target_id,
                        &payload.source_zone_id,
                        payload.target_world_origin,
                        Some(op.created_at_ms),
                    )
                    .map(|_| ())
                    .map_err(|e| e.to_string())
            }
            SpaceOperationAction::MoveCanvasItem => {
                let target_id = op
                    .target_item_id
                    .as_deref()
                    .ok_or_else(|| "missing target_item_id".to_string())?;
                let payload: SharedSpaceMoveCanvasItemPayload =
                    serde_json::from_str(&op.payload_json).map_err(|e| e.to_string())?;
                if payload.expected_zone_id.is_some() != payload.base_zone_revision.is_some() {
                    return Err(
                        "expected_zone_id and base_zone_revision must both be set or omitted"
                            .into(),
                    );
                }
                let item = draft
                    .items
                    .iter()
                    .find(|i| i.item_id == target_id && !i.deleted)
                    .ok_or_else(|| "move_canvas_item target missing or deleted".to_string())?;
                if item.space_id != current_space.space_id
                    || op.base_item_revision != item.revision
                    || item.zone_id != payload.expected_zone_id
                {
                    return Err("move_canvas_item item mismatch".into());
                }
                if let Some(zid) = payload.expected_zone_id.as_deref() {
                    let zone_rev = draft
                        .canvas_zone(zid)
                        .map(|z| z.revision)
                        .ok_or_else(|| "move_canvas_item zone not found".to_string())?;
                    if payload.base_zone_revision != Some(zone_rev) {
                        return Err("move_canvas_item zone revision mismatch".into());
                    }
                }
                draft
                    .move_canvas_item(
                        target_id,
                        payload.target_world_origin,
                        Some(op.created_at_ms),
                    )
                    .map(|_| ())
                    .map_err(|e| e.to_string())
            }
            SpaceOperationAction::SetMemberRole
            | SpaceOperationAction::RevokeMember
            | SpaceOperationAction::SaveSpace
            | SpaceOperationAction::ExtendExpiry
            | SpaceOperationAction::CloseSpace => {
                Err("space or membership change requires snapshot".into())
            }
        })();

        if let Err(reason) = apply_result {
            self.requires_snapshot = true;
            return SharedSpaceReplicaDeltaOutcome::SnapshotRequired(reason);
        }
        if let Err(err) = draft.validate_canvas() {
            self.requires_snapshot = true;
            return SharedSpaceReplicaDeltaOutcome::SnapshotRequired(err.to_string());
        }

        let mut updated_space = draft.space;
        updated_space.catalog_revision = next_catalog_rev;
        let mut new_items = HashMap::with_capacity(draft.items.len());
        let mut new_deleted = HashSet::new();
        for item in draft.items {
            if item.deleted {
                new_deleted.insert(item.item_id.clone());
            }
            new_items.insert(item.item_id.clone(), item);
        }
        self.space = Some(updated_space);
        self.canvas = draft.canvas;
        self.items_by_id = new_items;
        self.deleted_item_ids = new_deleted;
        self.last_sequence = seq;
        self.applied_op_ids.insert(op.op_id.clone());
        self.applied_op_digests
            .insert(op.op_id.clone(), canonical_bytes);
        SharedSpaceReplicaDeltaOutcome::Applied
    }

    pub fn visible_items(&self) -> Vec<SpaceItem> {
        let mut out: Vec<SpaceItem> = self
            .items_by_id
            .values()
            .filter(|i| !i.deleted)
            .cloned()
            .collect();
        out.sort_by_key(|i| i.created_at_ms);
        out
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SharedSpaceSortOrder {
    Name,
    Size,
    UpdatedAt,
    Owner,
}

/// Deterministic cross-platform sort & filter matching Swift `SharedSpacesManager.sortAndFilterItems`
/// and TypeScript `sortAndFilterSpaceItems`: folders first, then primary key + case-folded tie-breaking.
pub fn sort_and_filter_items(
    items: &[SpaceItem],
    members_by_id: &HashMap<String, SpaceDeviceMember>,
    parent_folder_id: Option<&str>,
    search_query: &str,
    sort_order: SharedSpaceSortOrder,
    ascending: bool,
) -> Vec<SpaceItem> {
    let query = search_query.trim().to_lowercase();
    let mut filtered: Vec<SpaceItem> = items
        .iter()
        .filter(|item| {
            if item.deleted || item.parent_folder_id.as_deref() != parent_folder_id {
                return false;
            }
            if query.is_empty() {
                return true;
            }
            if item.title.to_lowercase().contains(&query) {
                return true;
            }
            if item
                .file
                .as_ref()
                .is_some_and(|f| f.display_name.to_lowercase().contains(&query))
            {
                return true;
            }
            if members_by_id
                .get(&item.author_device_id)
                .is_some_and(|m| m.display_name.to_lowercase().contains(&query))
            {
                return true;
            }
            false
        })
        .cloned()
        .collect();

    filtered.sort_by(|a, b| {
        let a_folder = a.kind == SpaceItemKind::Folder;
        let b_folder = b.kind == SpaceItemKind::Folder;
        if a_folder != b_folder {
            return if a_folder {
                Ordering::Less
            } else {
                Ordering::Greater
            };
        }

        let primary = match sort_order {
            SharedSpaceSortOrder::Name => a.title.to_lowercase().cmp(&b.title.to_lowercase()),
            SharedSpaceSortOrder::Size => {
                let sa = a.file.as_ref().map(|f| f.size_bytes).unwrap_or(0);
                let sb = b.file.as_ref().map(|f| f.size_bytes).unwrap_or(0);
                sa.cmp(&sb)
            }
            SharedSpaceSortOrder::UpdatedAt => a.updated_at_ms.cmp(&b.updated_at_ms),
            SharedSpaceSortOrder::Owner => {
                let oa = members_by_id
                    .get(&a.author_device_id)
                    .map(|m| m.display_name.as_str())
                    .unwrap_or(&a.author_device_id);
                let ob = members_by_id
                    .get(&b.author_device_id)
                    .map(|m| m.display_name.as_str())
                    .unwrap_or(&b.author_device_id);
                oa.to_lowercase().cmp(&ob.to_lowercase())
            }
        };

        let ordered = if ascending {
            primary
        } else {
            primary.reverse()
        };

        ordered
            .then_with(|| a.title.to_lowercase().cmp(&b.title.to_lowercase()))
            .then_with(|| a.item_id.cmp(&b.item_id))
    });

    filtered
}

#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct SpaceBoardBounds {
    pub min_x: f64,
    pub min_y: f64,
    pub max_x: f64,
    pub max_y: f64,
}

pub fn default_board_position(existing_count: usize) -> SpaceBoardPosition {
    let col = existing_count % 4;
    let row = existing_count / 4;
    SpaceBoardPosition {
        x: (40 + col * 260) as f64,
        y: (40 + row * 190) as f64,
        width: 240.0,
        height: 160.0,
        z_index: (existing_count + 1) as i64,
    }
}

pub fn compute_board_bounds(items: &[SpaceItem]) -> Option<SpaceBoardBounds> {
    let active: Vec<&SpaceItem> = items.iter().filter(|i| !i.deleted).collect();
    if active.is_empty() {
        return None;
    }
    let mut min_x = f64::INFINITY;
    let mut min_y = f64::INFINITY;
    let mut max_x = f64::NEG_INFINITY;
    let mut max_y = f64::NEG_INFINITY;
    for (idx, item) in active.iter().enumerate() {
        let pos = item
            .board_position
            .clone()
            .unwrap_or_else(|| default_board_position(idx));
        min_x = min_x.min(pos.x);
        min_y = min_y.min(pos.y);
        max_x = max_x.max(pos.x + pos.width);
        max_y = max_y.max(pos.y + pos.height);
    }
    Some(SpaceBoardBounds {
        min_x,
        min_y,
        max_x,
        max_y,
    })
}
