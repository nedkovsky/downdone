use super::account::{
    default_provider, serialize_date, serialize_optional_date, serialize_version_four, version_one,
};
use chrono::{DateTime, Utc};
use serde::{Deserialize, Deserializer, Serialize};
use std::collections::BTreeMap;
use url::Url;
use uuid::Uuid;

/// Direction of a transfer job. Persisted jobs written before this field
/// existed decode as downloads, so older history never becomes uploads.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum JobDirection {
    #[default]
    Download,
    Upload,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum DownloadStatus {
    Queued,
    Preparing,
    Downloading,
    Paused,
    Completed,
    Failed,
    Cancelled,
    Interrupted,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum DownloadEngineKind {
    Rclone,
    IcloudDrive,
    #[serde(rename = "publicHTTP")]
    PublicHttp,
    Aria2,
    Webkit,
    CloudPublic,
    Ytdlp,
    Torrent,
    P2pShare,
    LanShare,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum LinkResourceType {
    File,
    Folder,
    Video,
    Playlist,
    Torrent,
    WebPage,
    Unknown,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum TorrentSourceKind {
    Magnet,
    TorrentFile,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TorrentFileEntry {
    pub index: i64,
    pub path_components: Vec<String>,
    pub length: i64,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TorrentMetadata {
    pub info_hash: String,
    pub name: String,
    pub control_name: String,
    pub files: Vec<TorrentFileEntry>,
    pub total_size: i64,
    pub piece_length: i64,
    pub is_private: bool,
    pub source_kind: TorrentSourceKind,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub sanitized_magnet: Option<String>,
    pub warnings: Vec<String>,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TorrentOutputPlan {
    pub root_name: String,
    pub control_name: String,
    pub is_directory: bool,
    pub relative_paths: BTreeMap<i64, String>,
    pub warnings: Vec<String>,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TorrentJobInfo {
    pub metadata: TorrentMetadata,
    pub selected_indices: Vec<i64>,
    pub output: TorrentOutputPlan,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct TorrentSettings {
    pub max_concurrent_torrents: usize,
    pub max_download_limit_kbps: u64,
    pub max_upload_limit_kbps: u64,
    pub seed_after_download: bool,
    pub seed_ratio_limit: f64,
    pub seed_time_minutes: u32,
    pub require_encryption: bool,
    pub anonymous_mode: bool,
    pub trackers_only: bool,
    pub enable_ipv6_dht: bool,
    pub listen_port: u16,
    pub dht_listen_port: u16,
}
impl Default for TorrentSettings {
    fn default() -> Self {
        Self {
            max_concurrent_torrents: 2,
            max_download_limit_kbps: 0,
            max_upload_limit_kbps: 0,
            seed_after_download: true,
            seed_ratio_limit: 1.0,
            seed_time_minutes: 60,
            require_encryption: true,
            anonymous_mode: true,
            trackers_only: false,
            enable_ipv6_dht: true,
            listen_port: 0,
            dht_listen_port: 0,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TorrentPrivacyModes {
    pub require_encryption: bool,
    pub anonymous_mode: bool,
}

impl TorrentSettings {
    pub fn privacy_modes(&self) -> TorrentPrivacyModes {
        TorrentPrivacyModes {
            require_encryption: self.require_encryption,
            anonymous_mode: self.anonymous_mode,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PersistedDownloadJob {
    pub id: Uuid,
    #[serde(rename = "accountID")]
    pub account_id: String,
    pub remote_name: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub public_key: Option<String>,
    #[serde(rename = "providerID")]
    pub provider_id: String,
    #[serde(rename = "engineID")]
    pub engine_id: DownloadEngineKind,
    #[serde(default)]
    pub direction: JobDirection,
    /// Upload jobs only: destination path inside the remote (no `remote:`
    /// prefix). Empty for downloads.
    #[serde(rename = "destinationRemotePath", default)]
    pub destination_remote_path: String,
    pub is_directory: bool,
    pub resource_type: LinkResourceType,
    pub source_path: String,
    pub name: String,
    pub local_path: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub expected_size: Option<i64>,
    pub allow_overwrite: bool,
    pub metadata: BTreeMap<String, String>,
    #[serde(serialize_with = "serialize_date")]
    pub added_at: DateTime<Utc>,
    pub status: DownloadStatus,
    #[serde(
        skip_serializing_if = "Option::is_none",
        serialize_with = "serialize_optional_date"
    )]
    pub started_at: Option<DateTime<Utc>>,
    #[serde(
        skip_serializing_if = "Option::is_none",
        serialize_with = "serialize_optional_date"
    )]
    pub completed_at: Option<DateTime<Utc>>,
    pub bytes_downloaded: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub total_bytes: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error_message: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub torrent: Option<TorrentJobInfo>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub media_options_json: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub selected_torrent_files: Option<Vec<u32>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub torrent_metadata_path: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub provider_label: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub media_thumbnail_url: Option<String>,
    #[serde(serialize_with = "serialize_version_four")]
    pub schema_version: i32,
}
fn yes() -> bool {
    true
}
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct JobInput {
    id: Uuid,
    local_path: String,
    status: DownloadStatus,
    #[serde(rename = "accountID", default)]
    account_id: String,
    #[serde(default)]
    remote_name: String,
    #[serde(default)]
    public_key: Option<String>,
    #[serde(rename = "providerID", default = "default_provider")]
    provider_id: String,
    #[serde(rename = "engineID", default)]
    engine_id: Option<DownloadEngineKind>,
    #[serde(default)]
    direction: JobDirection,
    #[serde(default)]
    destination_remote_path: String,
    #[serde(default)]
    is_directory: bool,
    #[serde(default)]
    resource_type: Option<LinkResourceType>,
    #[serde(default)]
    source_path: String,
    #[serde(default)]
    name: String,
    #[serde(default)]
    expected_size: Option<i64>,
    #[serde(default = "yes")]
    allow_overwrite: bool,
    #[serde(default)]
    metadata: BTreeMap<String, String>,
    #[serde(default = "Utc::now")]
    added_at: DateTime<Utc>,
    #[serde(default)]
    started_at: Option<DateTime<Utc>>,
    #[serde(default)]
    completed_at: Option<DateTime<Utc>>,
    #[serde(default)]
    bytes_downloaded: i64,
    #[serde(default)]
    total_bytes: Option<i64>,
    #[serde(default)]
    error_message: Option<String>,
    #[serde(default)]
    torrent: Option<TorrentJobInfo>,
    #[serde(default)]
    media_options_json: Option<String>,
    #[serde(default)]
    selected_torrent_files: Option<Vec<u32>>,
    #[serde(default)]
    torrent_metadata_path: Option<String>,
    #[serde(default)]
    provider_label: Option<String>,
    #[serde(default)]
    media_thumbnail_url: Option<String>,
    #[serde(default = "version_one")]
    schema_version: i32,
}
impl<'de> Deserialize<'de> for PersistedDownloadJob {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let j = JobInput::deserialize(deserializer)?;
        let engine_id = j.engine_id.unwrap_or_else(|| match j.provider_id.as_str() {
            "media" => DownloadEngineKind::Ytdlp,
            "p2p-share" => DownloadEngineKind::P2pShare,
            "torrent" => DownloadEngineKind::Torrent,
            "http" => DownloadEngineKind::Aria2,
            _ if j.public_key.is_some() => DownloadEngineKind::PublicHttp,
            _ => DownloadEngineKind::Rclone,
        });
        Ok(Self {
            id: j.id,
            account_id: j.account_id,
            remote_name: j.remote_name,
            public_key: j.public_key,
            provider_id: j.provider_id,
            engine_id,
            direction: j.direction,
            destination_remote_path: j.destination_remote_path,
            is_directory: j.is_directory,
            resource_type: j.resource_type.unwrap_or(if j.is_directory {
                LinkResourceType::Folder
            } else {
                LinkResourceType::File
            }),
            source_path: j.source_path,
            name: j.name,
            local_path: j.local_path,
            expected_size: j.expected_size,
            allow_overwrite: j.allow_overwrite,
            metadata: j.metadata,
            added_at: j.added_at,
            status: j.status,
            started_at: j.started_at,
            completed_at: j.completed_at,
            bytes_downloaded: j.bytes_downloaded,
            total_bytes: j.total_bytes,
            error_message: j.error_message,
            torrent: j.torrent,
            media_options_json: j.media_options_json,
            selected_torrent_files: j.selected_torrent_files,
            torrent_metadata_path: j.torrent_metadata_path,
            provider_label: j.provider_label,
            media_thumbnail_url: j.media_thumbnail_url,
            schema_version: j.schema_version,
        })
    }
}
#[derive(Debug, Clone, PartialEq)]
pub struct DownloadJob {
    pub persisted: PersistedDownloadJob,
    pub speed: Option<f64>,
    pub eta: Option<f64>,
    pub transient_source_url: Option<Url>,
    pub stage: Option<String>,
    pub peer_count: Option<i64>,
    pub seeder_count: Option<i64>,
    pub upload_speed: Option<f64>,
    pub uploaded_bytes: Option<i64>,
    pub seed_ratio: Option<f64>,
    pub torrent_privacy: Option<TorrentPrivacyModes>,
    pub p2p_route: Option<String>,
}
impl From<PersistedDownloadJob> for DownloadJob {
    fn from(persisted: PersistedDownloadJob) -> Self {
        Self {
            persisted,
            speed: None,
            eta: None,
            transient_source_url: None,
            stage: None,
            peer_count: None,
            seeder_count: None,
            upload_speed: None,
            uploaded_bytes: None,
            seed_ratio: None,
            torrent_privacy: None,
            p2p_route: None,
        }
    }
}
impl DownloadJob {
    fn base_persisted(
        provider_id: String,
        provider_label: Option<String>,
        engine_id: DownloadEngineKind,
        resource_type: LinkResourceType,
        source_path: String,
        name: String,
        local_path: String,
        expected_size: Option<i64>,
        is_directory: bool,
    ) -> PersistedDownloadJob {
        PersistedDownloadJob {
            id: Uuid::new_v4(),
            account_id: String::new(),
            remote_name: String::new(),
            public_key: None,
            provider_id,
            engine_id,
            direction: JobDirection::Download,
            destination_remote_path: String::new(),
            is_directory,
            resource_type,
            source_path,
            name,
            local_path,
            expected_size,
            allow_overwrite: false,
            metadata: BTreeMap::new(),
            added_at: Utc::now(),
            status: DownloadStatus::Queued,
            started_at: None,
            completed_at: None,
            bytes_downloaded: 0,
            total_bytes: if is_directory { None } else { expected_size },
            error_message: None,
            torrent: None,
            media_options_json: None,
            selected_torrent_files: None,
            torrent_metadata_path: None,
            provider_label,
            media_thumbnail_url: None,
            schema_version: 5,
        }
    }

    pub fn new_http(
        url: impl Into<String>,
        name: impl Into<String>,
        local_path: impl Into<String>,
        expected_size: Option<i64>,
    ) -> Self {
        let source_path = url.into();
        let transient_source_url = Url::parse(&source_path).ok();
        let persisted = Self::base_persisted(
            "http".into(),
            Some("Direct HTTP".into()),
            DownloadEngineKind::Aria2,
            LinkResourceType::File,
            source_path,
            name.into(),
            local_path.into(),
            expected_size,
            false,
        );
        let mut job = Self::from(persisted);
        job.transient_source_url = transient_source_url;
        job
    }

    pub fn new_cloud_public(
        provider_id: impl Into<String>,
        provider_label: impl Into<String>,
        source_url: impl Into<String>,
        name: impl Into<String>,
        local_path: impl Into<String>,
        expected_size: Option<i64>,
    ) -> Self {
        let source_path = source_url.into();
        let label = provider_label.into();
        let transient_source_url = Url::parse(&source_path).ok();
        let mut persisted = Self::base_persisted(
            provider_id.into(),
            (!label.is_empty()).then_some(label),
            DownloadEngineKind::CloudPublic,
            LinkResourceType::File,
            source_path.clone(),
            name.into(),
            local_path.into(),
            expected_size,
            false,
        );
        persisted.public_key = Some(source_path);
        let mut job = Self::from(persisted);
        job.transient_source_url = transient_source_url;
        job
    }

    pub fn new_media(
        source_url: impl Into<String>,
        name: impl Into<String>,
        local_path: impl Into<String>,
        media_options_json: Option<String>,
        thumbnail_url: Option<String>,
    ) -> Self {
        let source_path = source_url.into();
        let mut persisted = Self::base_persisted(
            "media".into(),
            Some("Media".into()),
            DownloadEngineKind::Ytdlp,
            LinkResourceType::Video,
            source_path,
            name.into(),
            local_path.into(),
            None,
            false,
        );
        persisted.media_options_json = media_options_json;
        persisted.media_thumbnail_url = thumbnail_url;
        Self::from(persisted)
    }

    pub fn new_torrent(
        source: impl Into<String>,
        name: impl Into<String>,
        local_path: impl Into<String>,
        torrent: Option<TorrentJobInfo>,
        selected_files: Option<Vec<u32>>,
        metadata_path: Option<String>,
    ) -> Self {
        let is_directory = torrent.as_ref().is_some_and(|t| t.output.is_directory);
        let expected_size = torrent.as_ref().map(|t| t.metadata.total_size);
        let mut persisted = Self::base_persisted(
            "torrent".into(),
            Some("BitTorrent".into()),
            DownloadEngineKind::Torrent,
            LinkResourceType::Torrent,
            source.into(),
            name.into(),
            local_path.into(),
            expected_size,
            is_directory,
        );
        persisted.total_bytes = expected_size;
        persisted.torrent = torrent;
        persisted.selected_torrent_files = selected_files;
        persisted.torrent_metadata_path = metadata_path;
        Self::from(persisted)
    }

    pub fn new_p2p_share(
        share_url: impl Into<String>,
        name: impl Into<String>,
        local_path: impl Into<String>,
        expected_size: Option<i64>,
    ) -> Self {
        let source_path = share_url.into();
        let transient_source_url = Url::parse(&source_path).ok();
        let persisted = Self::base_persisted(
            "p2p-share".into(),
            Some("P2P Share".into()),
            DownloadEngineKind::P2pShare,
            LinkResourceType::File,
            source_path,
            name.into(),
            local_path.into(),
            expected_size,
            false,
        );
        let mut job = Self::from(persisted);
        job.transient_source_url = transient_source_url;
        job
    }

    /// Upload jobs only. The local item being copied is stored in
    /// `local_path`; `destination_remote_path` names the cloud destination.
    pub fn is_upload(&self) -> bool {
        self.persisted.direction == JobDirection::Upload
    }

    /// Set when a provider rejected an upload for missing write permission.
    /// The UI can offer a direct reconnect action without affecting downloads.
    pub fn upload_needs_reconnect(&self) -> bool {
        self.is_upload()
            && self
                .persisted
                .metadata
                .get("uploadNeedsReconnect")
                .is_some_and(|v| v == "true")
    }

    /// `REMOTE:path` destination for an upload. An empty remote name is only
    /// valid for local-folder (iCloud Drive) jobs, which never call rclone.
    pub fn upload_destination_spec(&self) -> Option<String> {
        if !self.is_upload() {
            return None;
        }
        crate::downloads::upload::upload_destination_spec_optional(
            &self.persisted.remote_name,
            &self.persisted.destination_remote_path,
        )
        .ok()
    }

    /// Human-readable destination for UI. Uploads show the remote path;
    /// downloads keep showing the local path.
    pub fn display_destination(&self) -> String {
        if self.is_upload() {
            return self
                .upload_destination_spec()
                .unwrap_or_else(|| self.persisted.destination_remote_path.clone());
        }
        self.persisted.local_path.clone()
    }

    pub fn source_spec(&self) -> String {
        let remote = self
            .persisted
            .remote_name
            .trim_matches(|c: char| c.is_whitespace() && c != '\n' && c != '\r');
        if remote.is_empty() {
            return self.persisted.source_path.clone();
        }
        let remote = remote.strip_suffix(':').unwrap_or(remote);
        let path = self.persisted.source_path.trim_matches('/');
        format!("{remote}:{path}")
    }
    pub fn is_retryable(&self) -> bool {
        let j = &self.persisted;
        matches!(
            j.status,
            DownloadStatus::Failed | DownloadStatus::Cancelled | DownloadStatus::Interrupted
        ) && !matches!(
            j.engine_id,
            DownloadEngineKind::Webkit | DownloadEngineKind::LanShare
        ) && !(j.engine_id == DownloadEngineKind::Torrent && j.torrent.is_none())
            && !(j.engine_id == DownloadEngineKind::P2pShare && self.transient_source_url.is_none())
            && !(j
                .metadata
                .get("browserDownload")
                .is_some_and(|v| v == "true")
                && self.transient_source_url.is_none()
                && j.metadata
                    .get("browserStaticDirectURL")
                    .is_none_or(|v| v != "true"))
    }
    pub fn is_unfinished_at_launch(&self) -> bool {
        matches!(
            self.persisted.status,
            DownloadStatus::Queued | DownloadStatus::Preparing | DownloadStatus::Downloading
        )
    }
    pub fn recover_at_launch(&mut self) {
        if self.is_unfinished_at_launch() {
            self.persisted.status = DownloadStatus::Interrupted;
        }
        self.speed = None;
        self.eta = None;
    }
}
