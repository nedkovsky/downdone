use super::limits::{SharedSpaceLimits, SPACE_LIMITS};
use serde::{Deserialize, Serialize};
use url::Url;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SpaceMode {
    Folder,
    Board,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SpaceViewMode {
    List,
    Board,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SpaceState {
    Active,
    Paused,
    Expired,
    Closed,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SpaceRole {
    Organizer,
    Member,
    Viewer,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum MembershipStatus {
    Pending,
    Approved,
    Revoked,
    Left,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SpaceItemKind {
    File,
    Folder,
    Note,
    Link,
    Reference,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SpaceFileAvailability {
    Available,
    OwnerOffline,
    OrganizerOffline,
    VolumeDisconnected,
    FileMoved,
    VersionChanged,
    AccessDenied,
    Unpublished,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SpaceOperationAction {
    CreateItem,
    UpdateNote,
    UpdateLink,
    MoveItem,
    RenameItem,
    UnpublishItem,
    DeleteItem,
    UpdateFileState,
    UpdateFileVersion,
    CreateZone,
    RenameZone,
    MoveZone,
    DissolveZone,
    PutItemInZone,
    TransferItemZone,
    ExtractItemFromZone,
    MoveCanvasItem,
    SetMemberRole,
    RevokeMember,
    SaveSpace,
    ExtendExpiry,
    CloseSpace,
}

impl SpaceOperationAction {
    pub fn as_str(&self) -> &'static str {
        match self {
            Self::CreateItem => "create_item",
            Self::UpdateNote => "update_note",
            Self::UpdateLink => "update_link",
            Self::MoveItem => "move_item",
            Self::RenameItem => "rename_item",
            Self::UnpublishItem => "unpublish_item",
            Self::DeleteItem => "delete_item",
            Self::UpdateFileState => "update_file_state",
            Self::UpdateFileVersion => "update_file_version",
            Self::CreateZone => "create_zone",
            Self::RenameZone => "rename_zone",
            Self::MoveZone => "move_zone",
            Self::DissolveZone => "dissolve_zone",
            Self::PutItemInZone => "put_item_in_zone",
            Self::TransferItemZone => "transfer_item_zone",
            Self::ExtractItemFromZone => "extract_item_from_zone",
            Self::MoveCanvasItem => "move_canvas_item",
            Self::SetMemberRole => "set_member_role",
            Self::RevokeMember => "revoke_member",
            Self::SaveSpace => "save_space",
            Self::ExtendExpiry => "extend_expiry",
            Self::CloseSpace => "close_space",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct SpaceBoardPosition {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
    pub z_index: i64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SharedSpace {
    pub space_id: String,
    pub title: String,
    pub organizer_device_id: String,
    pub mode: SpaceMode,
    pub preferred_view: SpaceViewMode,
    pub state: SpaceState,
    #[serde(default)]
    pub manual_approval: bool,
    pub created_at_ms: i64,
    #[serde(default)]
    pub expires_at_ms: Option<i64>,
    pub catalog_revision: u64,
    pub access_generation: u64,
    #[serde(default)]
    pub last_synced_at_ms: Option<i64>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SpaceDeviceMember {
    pub device_id: String,
    pub public_key_b64: String,
    pub display_name: String,
    #[serde(default)]
    pub device_label: Option<String>,
    pub role: SpaceRole,
    pub status: MembershipStatus,
    pub is_temporary_guest: bool,
    pub joined_at_ms: i64,
    pub last_seen_at_ms: i64,
    pub access_generation: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SpaceFileMetadata {
    pub source_device_id: String,
    pub display_name: String,
    pub relative_path: String,
    pub size_bytes: u64,
    pub mime_type: String,
    pub content_version: String,
    #[serde(default)]
    pub sha256_hex: Option<String>,
    pub availability: SpaceFileAvailability,
    #[serde(default)]
    pub thumbnail_ref: Option<String>,
    #[serde(default)]
    pub thumbnail_width: Option<u32>,
    #[serde(default)]
    pub thumbnail_height: Option<u32>,
    #[serde(default)]
    pub thumbnail_bytes: Option<usize>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct SpaceItem {
    pub item_id: String,
    pub space_id: String,
    pub kind: SpaceItemKind,
    pub author_device_id: String,
    #[serde(default)]
    pub parent_folder_id: Option<String>,
    /// A canvas group is independent of the original folder hierarchy.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub zone_id: Option<String>,
    pub title: String,
    #[serde(default)]
    pub note_text: Option<String>,
    #[serde(default)]
    pub link_url: Option<String>,
    #[serde(default)]
    pub file: Option<SpaceFileMetadata>,
    #[serde(default)]
    pub board_position: Option<SpaceBoardPosition>,
    pub revision: u64,
    pub created_at_ms: i64,
    pub updated_at_ms: i64,
    pub deleted: bool,
}

/// Private owner-only local file binding. Must NEVER be included in shared
/// snapshots, operations, or network messages.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SpaceLocalFileBinding {
    pub item_id: String,
    pub space_id: String,
    pub local_path: String,
    pub volume_identifier: String,
    pub volume_name: String,
    pub expected_size_bytes: u64,
    pub expected_modified_at_ms: i64,
    pub verified_content_version: String,
    #[serde(default)]
    pub verified_sha256_hex: Option<String>,
    #[serde(default)]
    pub bookmark_b64: Option<String>,
    pub readable: bool,
    pub last_checked_at_ms: i64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SpaceOperation {
    pub op_id: String,
    pub space_id: String,
    #[serde(default)]
    pub sequence: Option<u64>,
    pub author_device_id: String,
    pub base_item_revision: u64,
    pub action: SpaceOperationAction,
    #[serde(default)]
    pub target_item_id: Option<String>,
    pub access_generation: u64,
    pub created_at_ms: i64,
    pub payload_json: String,
    pub signature_b64: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SpaceTransferGrant {
    pub grant_id: String,
    pub space_id: String,
    pub access_generation: u64,
    pub organizer_device_id: String,
    pub requester_device_id: String,
    pub owner_device_id: String,
    pub item_id: String,
    pub content_version: String,
    pub transfer_id: String,
    pub issued_at_ms: i64,
    pub expires_at_ms: i64,
    pub signature_b64: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SpaceInviteRecord {
    pub invite_id: String,
    pub space_id: String,
    pub default_role: SpaceRole,
    pub created_at_ms: i64,
    #[serde(default)]
    pub expires_at_ms: Option<i64>,
    pub revoked: bool,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct SpaceSnapshotPage {
    pub protocol_version: u32,
    pub space: SharedSpace,
    pub members: Vec<SpaceDeviceMember>,
    pub page_index: usize,
    pub total_pages: usize,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub snapshot_sequence: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub canvas: Option<super::canvas::SpaceCanvasLayout>,
    pub items: Vec<SpaceItem>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SpaceClosedTombstone {
    pub space_id: String,
    pub closed_at_ms: i64,
    pub access_generation: u64,
    pub reason: String,
}

#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum SharedSpaceValidationError {
    #[error("empty field: {0}")]
    EmptyField(String),
    #[error("field '{field}' exceeds max byte length ({bytes} > {max_bytes})")]
    FieldTooLong {
        field: String,
        bytes: usize,
        max_bytes: usize,
    },
    #[error("forbidden character in field: {0}")]
    ForbiddenCharacter(String),
    #[error("invalid URL scheme: {0}")]
    InvalidScheme(String),
    #[error("unsafe relative path: {0}")]
    UnsafeRelativePath(String),
    #[error("invalid board lifetime: {0}")]
    InvalidLifetime(i64),
}

pub fn validate_identifier(
    value: &str,
    field: &str,
    max_bytes: usize,
) -> Result<(), SharedSpaceValidationError> {
    if value.is_empty() {
        return Err(SharedSpaceValidationError::EmptyField(field.to_string()));
    }
    if value.len() > max_bytes {
        return Err(SharedSpaceValidationError::FieldTooLong {
            field: field.to_string(),
            bytes: value.len(),
            max_bytes,
        });
    }
    if value
        .chars()
        .any(|c| c == '|' || c == '\0' || (c as u32) < 0x20 || (c as u32) == 0x7f)
    {
        return Err(SharedSpaceValidationError::ForbiddenCharacter(
            field.to_string(),
        ));
    }
    Ok(())
}

pub fn validate_title(
    title: &str,
    limits: &SharedSpaceLimits,
) -> Result<String, SharedSpaceValidationError> {
    let trimmed = title.trim();
    if trimmed.is_empty() {
        return Err(SharedSpaceValidationError::EmptyField("title".to_string()));
    }
    if trimmed.len() > limits.max_title_bytes {
        return Err(SharedSpaceValidationError::FieldTooLong {
            field: "title".to_string(),
            bytes: trimmed.len(),
            max_bytes: limits.max_title_bytes,
        });
    }
    if trimmed
        .chars()
        .any(|c| c == '\0' || ((c as u32) < 0x20 && c != '\t'))
    {
        return Err(SharedSpaceValidationError::ForbiddenCharacter(
            "title".to_string(),
        ));
    }
    Ok(trimmed.to_string())
}

pub fn validate_device_name(
    name: &str,
    limits: &SharedSpaceLimits,
) -> Result<String, SharedSpaceValidationError> {
    let trimmed = name.trim();
    if trimmed.is_empty() {
        return Err(SharedSpaceValidationError::EmptyField(
            "display_name".to_string(),
        ));
    }
    if trimmed.len() > limits.max_device_name_bytes {
        return Err(SharedSpaceValidationError::FieldTooLong {
            field: "display_name".to_string(),
            bytes: trimmed.len(),
            max_bytes: limits.max_device_name_bytes,
        });
    }
    if trimmed.chars().any(|c| c == '\0' || (c as u32) < 0x20) {
        return Err(SharedSpaceValidationError::ForbiddenCharacter(
            "display_name".to_string(),
        ));
    }
    Ok(trimmed.to_string())
}

pub fn validate_note_text(
    note: &str,
    limits: &SharedSpaceLimits,
) -> Result<(), SharedSpaceValidationError> {
    if note.len() > limits.max_note_bytes {
        return Err(SharedSpaceValidationError::FieldTooLong {
            field: "note_text".to_string(),
            bytes: note.len(),
            max_bytes: limits.max_note_bytes,
        });
    }
    if note.contains('\0') {
        return Err(SharedSpaceValidationError::ForbiddenCharacter(
            "note_text".to_string(),
        ));
    }
    Ok(())
}

pub fn validate_link_url(
    raw_url: &str,
    limits: &SharedSpaceLimits,
) -> Result<Url, SharedSpaceValidationError> {
    let trimmed = raw_url.trim();
    if trimmed.is_empty() {
        return Err(SharedSpaceValidationError::EmptyField(
            "link_url".to_string(),
        ));
    }
    if trimmed.len() > limits.max_url_bytes {
        return Err(SharedSpaceValidationError::FieldTooLong {
            field: "link_url".to_string(),
            bytes: trimmed.len(),
            max_bytes: limits.max_url_bytes,
        });
    }
    let parsed = Url::parse(trimmed)
        .map_err(|_| SharedSpaceValidationError::InvalidScheme(trimmed.to_string()))?;
    let scheme = parsed.scheme().to_ascii_lowercase();
    if (scheme != "http" && scheme != "https") || parsed.host_str().is_none_or(|h| h.is_empty()) {
        return Err(SharedSpaceValidationError::InvalidScheme(
            trimmed.to_string(),
        ));
    }
    Ok(parsed)
}

pub fn validate_relative_path(rel_path: &str) -> Result<(), SharedSpaceValidationError> {
    if rel_path.is_empty()
        || rel_path.starts_with('/')
        || rel_path.contains('\\')
        || rel_path.contains('\0')
    {
        return Err(SharedSpaceValidationError::UnsafeRelativePath(
            rel_path.to_string(),
        ));
    }
    let bytes = rel_path.as_bytes();
    if bytes.len() >= 2 && bytes[1] == b':' && bytes[0].is_ascii_alphabetic() {
        return Err(SharedSpaceValidationError::UnsafeRelativePath(
            rel_path.to_string(),
        ));
    }
    for segment in rel_path.split('/') {
        if segment.is_empty() || segment == "." || segment == ".." {
            return Err(SharedSpaceValidationError::UnsafeRelativePath(
                rel_path.to_string(),
            ));
        }
    }
    Ok(())
}

pub fn validate_board_lifetime(
    seconds: i64,
    limits: &SharedSpaceLimits,
) -> Result<(), SharedSpaceValidationError> {
    if seconds < limits.min_board_lifetime_seconds || seconds > limits.max_board_lifetime_seconds
    {
        return Err(SharedSpaceValidationError::InvalidLifetime(seconds));
    }
    Ok(())
}

pub fn validate_board_lifetime_default(seconds: i64) -> Result<(), SharedSpaceValidationError> {
    validate_board_lifetime(seconds, &SPACE_LIMITS)
}
