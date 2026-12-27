use downdone_core::{
    http::{CloudBrowserRequiredReason, CloudLinkDisposition},
    media::{MediaExportOptions, MediaMetadata},
    models::download_job::TorrentPrivacyModes,
    p2p::P2pManifest,
    torrent::TorrentMetadata,
};
use serde::{Deserialize, Serialize};
use std::fmt;

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct CommandError {
    pub code: String,
    pub message: String,
    pub retry_after_seconds: Option<u64>,
}
impl CommandError {
    pub fn new(code: impl Into<String>, message: impl AsRef<str>) -> Self {
        Self {
            code: code.into(),
            message: downdone_core::cloud::oauth::redact_secrets(message.as_ref()),
            retry_after_seconds: None,
        }
    }
}
impl fmt::Display for CommandError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.message)
    }
}
impl std::error::Error for CommandError {}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ComponentStatusDto {
    pub id: String,
    pub display_name: String,
    pub state: String,
    pub source: String,
    pub version: Option<String>,
    pub path: Option<String>,
    pub architecture: Option<String>,
    pub integrity: String,
    pub message: Option<String>,
    pub has_custom_path: bool,
}
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct AccountDto {
    pub id: String,
    pub display_name: String,
    pub provider: String,
    pub remote_name: String,
    pub source: String,
    pub is_deletable: bool,
    pub status: String,
    pub error_message: Option<String>,
    pub backoff_remaining_seconds: Option<u64>,
    pub needs_reconnect: bool,
    pub upload_authorization: String,
}
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct StorageItemDto {
    pub id: String,
    pub name: String,
    pub remote_path: String,
    pub is_directory: bool,
    pub size_bytes: Option<u64>,
    pub modified_at: Option<String>,
}
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct DirectoryListingDto {
    pub account_id: String,
    pub remote_path: String,
    pub items: Vec<StorageItemDto>,
}
#[derive(Debug, Clone, Serialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum DownloadSourceDto {
    StorageFolder { path: String },
    Website { url: String },
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct DownloadJobDto {
    pub id: String,
    pub name: String,
    pub source: Option<DownloadSourceDto>,
    pub account_id: String,
    pub account_display_name: String,
    pub engine_kind: String,
    pub direction: String,
    pub is_upload: bool,
    pub upload_needs_reconnect: bool,
    pub is_directory: bool,
    pub destination_path: String,
    pub destination_volume_label: Option<String>,
    pub status: String,
    pub downloaded_bytes: i64,
    pub total_bytes: Option<i64>,
    pub speed_bytes_per_sec: Option<f64>,
    pub eta_seconds: Option<f64>,
    pub error_message: Option<String>,
    pub created_at: String,
    pub finished_at: Option<String>,
    pub destination_exists: bool,
    pub can_retry: bool,
    pub can_redownload: bool,
    pub can_pause: bool,
    pub can_resume: bool,
    pub can_cancel: bool,
    pub can_replace_link: bool,
    pub provider_label: Option<String>,
    pub torrent_peers: Option<u32>,
    pub torrent_seeders: Option<u32>,
    pub torrent_privacy: Option<TorrentPrivacyModes>,
    pub upload_speed_bytes_per_sec: Option<f64>,
    pub share_ratio: Option<f64>,
    pub is_seeding: bool,
    pub can_stop_seeding: bool,
    pub thumbnail_url: Option<String>,
    pub archive_extracted_files: Option<usize>,
    pub archive_total_files: Option<usize>,
    pub archive_uncompressed_written: Option<i64>,
    pub archive_uncompressed_total: Option<i64>,
    pub archive_current_entry: Option<String>,
    pub archive_entry_paths: Option<Vec<String>>,
}
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct DownloadEventDto {
    pub kind: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub job_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub job: Option<DownloadJobDto>,
}
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct OAuthPendingResultDto {
    pub session_id: String,
    pub provider: String,
    pub suggested_display_name: String,
    pub drive_info_summary: Option<String>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct P2pConnectivityTestDto {
    pub primary_stun_ok: bool,
    pub primary_stun_mapped: Option<String>,
    pub backup_stun_checked: bool,
    pub backup_stun_ok: bool,
    pub backup_stun_mapped: Option<String>,
    pub router_checked: bool,
    pub router_kind: Option<String>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(
    tag = "kind",
    rename_all = "camelCase",
    rename_all_fields = "camelCase"
)]
pub enum ResolvedAnyLinkDto {
    DirectHttp {
        original_url: String,
        direct_url: String,
        provider_id: String,
        provider_name: String,
        file_name: String,
        size_bytes: Option<u64>,
        supports_resume: bool,
        warning: Option<String>,
    },
    CloudPublic {
        original_url: String,
        provider_id: String,
        provider_name: String,
        file_name: String,
        size_bytes: Option<u64>,
        is_folder: bool,
        folder_item_count: Option<usize>,
        supports_resume: bool,
        warning: Option<String>,
    },
    HtmlPage {
        original_url: String,
        title: Option<String>,
        warning: Option<String>,
        #[serde(skip_serializing_if = "Option::is_none")]
        browser_reason: Option<CloudBrowserRequiredReason>,
    },
    LinkIssue {
        original_url: String,
        disposition: CloudLinkDisposition,
    },
    Media {
        metadata: MediaMetadata,
        missing_tools: Vec<String>,
    },
    MediaToolMissing {
        original_url: String,
        platform_id: String,
        platform_name: String,
        missing_tools: Vec<String>,
    },
    Magnet {
        info_hash: String,
        display_name: Option<String>,
        trackers: Vec<String>,
        raw_uri: String,
        aria2_missing: bool,
    },
    P2pShare {
        session_id: String,
        secret: String,
        signaling_origin: String,
        canonical_web_url: String,
    },
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct EnqueueHttpRequest {
    pub url: String,
    pub file_name: String,
    pub destination_dir: String,
    #[serde(default)]
    pub size_bytes: Option<u64>,
    pub engine_kind: String,
    #[serde(default)]
    pub provider_label: Option<String>,
    #[serde(default)]
    pub is_folder: bool,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct EnqueueMediaItem {
    pub url: String,
    pub title: String,
    #[serde(default)]
    pub thumbnail_url: Option<String>,
    #[serde(default)]
    pub platform_name: Option<String>,
    #[serde(default)]
    pub photo_index: Option<usize>,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct EnqueueMediaRequest {
    pub items: Vec<EnqueueMediaItem>,
    pub destination_dir: String,
    #[serde(default)]
    pub options: MediaExportOptions,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TorrentInspectionDto {
    pub metadata: TorrentMetadata,
    pub torrent_path: String,
    pub aria2_missing: bool,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct EnqueueTorrentRequest {
    pub source_path: String,
    #[serde(default)]
    pub torrent_metadata_path: Option<String>,
    pub name: String,
    #[serde(default)]
    pub total_size_bytes: Option<u64>,
    #[serde(default)]
    pub selected_file_indices: Option<Vec<u32>>,
    pub destination_dir: String,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct CreatedTorrentShareDto {
    pub torrent_path: String,
    pub info_hash: String,
    pub magnet_uri: String,
    pub name: String,
    pub total_size_bytes: u64,
    pub file_count: usize,
    pub job_id: String,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct P2pPreparedSendDto {
    pub send_id: String,
    pub manifest: P2pManifest,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct P2pReceiveStartedDto {
    pub receive_id: String,
    pub job_id: String,
    pub staging_dir: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PendingOpenTargetDto {
    pub kind: String,
    pub value: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TorrentAssociationStatusDto {
    pub is_default: bool,
    pub current_prog_id: Option<String>,
    pub registered: bool,
    pub supported: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct YtdlpUpdateInfoDto {
    pub installed_version: Option<String>,
    pub latest_version: String,
    pub update_available: bool,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct BrowserDownloadStartedDto {
    pub job_id: String,
    pub file_name: String,
    pub url: String,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct BrowserDownloadFinishedDto {
    pub job_id: String,
    pub file_name: String,
    pub path: Option<String>,
    pub success: bool,
    pub error_message: Option<String>,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum PreviewTargetDto {
    #[serde(rename_all = "camelCase")]
    Cloud {
        account_id: String,
        remote_path: String,
        name: String,
        #[serde(default)]
        size_bytes: Option<u64>,
        #[serde(default)]
        modified_at: Option<String>,
    },
    #[serde(rename_all = "camelCase")]
    Local {
        disk_id: String,
        parts: Vec<String>,
        name: String,
        #[serde(default)]
        size_bytes: Option<u64>,
    },
    #[serde(rename_all = "camelCase")]
    ArchiveEntry {
        session_id: String,
        entry_id: String,
        name: String,
        #[serde(default)]
        size_bytes: Option<u64>,
    },
}

#[derive(Debug, Clone, Serialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum PreviewOpenDto {
    #[serde(rename_all = "camelCase")]
    Loaded {
        data_base64: String,
        format: String,
        mime_type: String,
        original_width: Option<u32>,
        original_height: Option<u32>,
        original_size: Option<u64>,
        bytes_transferred: u64,
        source_tier: String,
        page_count: Option<u32>,
    },
    #[serde(rename_all = "camelCase")]
    NeedsConfirmation {
        size: Option<u64>,
        limit: u64,
        is_evicted_placeholder: bool,
    },
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PreviewCacheStatsDto {
    pub total_bytes: u64,
    pub entry_count: usize,
    pub max_bytes: u64,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum ArchiveTargetDto {
    #[serde(rename_all = "camelCase")]
    Cloud {
        account_id: String,
        remote_path: String,
        name: String,
        #[serde(default)]
        size_bytes: Option<u64>,
        #[serde(default)]
        modified_at: Option<String>,
    },
    #[serde(rename_all = "camelCase")]
    Local {
        disk_id: String,
        parts: Vec<String>,
        name: String,
        #[serde(default)]
        size_bytes: Option<u64>,
    },
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ReplaceLinkVerificationDto {
    pub session_id: Option<String>,
    pub job_id: String,
    pub outcome_kind: String,
    pub message: String,
    pub resume_offset: Option<u64>,
    pub verification_wire_bytes: Option<u64>,
    pub prefix_length: Option<u64>,
    pub page_url: Option<String>,
    pub candidate_url: String,
    pub is_ambiguous_filename: bool,
    pub suggested_filename: Option<String>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ReplaceLinkCommitDto {
    pub job_id: String,
    pub resume_offset: u64,
    pub verification_wire_bytes: u64,
    pub used_separate_restart_staging: bool,
    pub staging_file_path: Option<String>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ArchiveEntryDto {
    pub id: String,
    pub entry_index: i64,
    pub path: String,
    pub name: String,
    pub parent_path: String,
    pub is_directory: bool,
    pub compression_method: u16,
    pub method_display_name: String,
    pub compressed_size: u64,
    pub uncompressed_size: u64,
    pub modified_at: Option<String>,
    pub is_encrypted: bool,
    pub is_symlink: bool,
    pub is_method_supported: bool,
    pub unsupported_reason: Option<String>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum ArchiveOpenDto {
    #[serde(rename_all = "camelCase")]
    Open {
        session_id: String,
        archive_name: String,
        file_size: u64,
        is_zip64: bool,
        encoding: String,
        total_file_count: usize,
        loaded_from_cache: bool,
        root_entries: Vec<ArchiveEntryDto>,
    },
    #[serde(rename_all = "camelCase")]
    Unsupported {
        archive_name: String,
        size: Option<u64>,
        reason: String,
    },
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ArchiveSelectionSummaryDto {
    pub selected_file_count: usize,
    pub total_file_count: usize,
    pub compressed_bytes: u64,
    pub uncompressed_bytes: u64,
    pub selected_folder_count: usize,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ArchiveCacheStatsDto {
    pub total_bytes: u64,
    pub item_count: usize,
    pub max_bytes: u64,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ArchiveExtractRequest {
    pub session_id: String,
    pub selected_ids: Vec<String>,
    pub destination_dir: String,
    pub allow_overwrite: bool,
    pub account_id: String,
    pub remote_name: String,
    pub provider_id: String,
    pub archive_path: String,
    pub archive_parent_path: String,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SharedSpaceSummaryDto {
    pub space_id: String,
    pub title: String,
    pub organizer_device_id: String,
    pub mode: String,
    pub preferred_view: String,
    pub state: String,
    pub manual_approval: bool,
    pub created_at_ms: i64,
    pub expires_at_ms: Option<i64>,
    pub catalog_revision: u64,
    pub item_count: usize,
    pub member_count: usize,
    pub active_invite_url: Option<String>,
    pub active_invite_id: Option<String>,
    pub is_local_organizer: bool,
    pub host_control_status: String,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct HostRegistrationDto {
    pub outcome: String,
    pub credential_state: String,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SpaceLifecycleResultDto {
    pub scope: String,
    pub server_confirmed: bool,
    pub detail: Option<SharedSpaceDetailDto>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SharedSpaceMemberDto {
    pub device_id: String,
    pub display_name: String,
    pub device_label: Option<String>,
    pub role: String,
    pub status: String,
    pub is_temporary_guest: bool,
    pub last_seen_at_ms: i64,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SharedSpaceItemDto {
    pub item_id: String,
    pub space_id: String,
    pub kind: String,
    pub author_device_id: String,
    pub owner_display_name: String,
    pub parent_folder_id: Option<String>,
    pub title: String,
    pub note_text: Option<String>,
    pub link_url: Option<String>,
    pub file_display_name: Option<String>,
    pub file_relative_path: Option<String>,
    pub size_bytes: Option<u64>,
    pub mime_type: Option<String>,
    pub content_version: Option<String>,
    pub availability: String,
    pub board_x: Option<f64>,
    pub board_y: Option<f64>,
    pub board_width: Option<f64>,
    pub board_height: Option<f64>,
    pub board_z_index: Option<i64>,
    pub revision: u64,
    pub updated_at_ms: i64,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SharedSpaceDetailDto {
    pub summary: SharedSpaceSummaryDto,
    pub members: Vec<SharedSpaceMemberDto>,
    pub items: Vec<SharedSpaceItemDto>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SharedSpaceRelinkDto {
    pub outcome: String,
    pub candidate_content_version: Option<String>,
    pub candidate_size_bytes: Option<u64>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SharedSpaceInviteParsedDto {
    pub space_id: String,
    pub invite_id: String,
    pub redacted_url: String,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SharedSpaceThumbnailDto {
    pub mime_type: String,
    pub data_url: String,
    pub width: u32,
    pub height: u32,
    pub byte_len: usize,
    pub sha256_hex: String,
}
