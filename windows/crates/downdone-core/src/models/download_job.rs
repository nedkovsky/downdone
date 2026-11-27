use super::account::{
    default_provider, serialize_date, serialize_optional_date, serialize_version_four, version_one,
};
use chrono::{DateTime, Utc};
use serde::{Deserialize, Deserializer, Serialize};
use std::collections::BTreeMap;
use url::Url;
use uuid::Uuid;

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
            p2p_route: None,
        }
    }
}
impl DownloadJob {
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
                && self.transient_source_url.is_none())
    }
    pub fn recover_at_launch(&mut self) {
        if matches!(
            self.persisted.status,
            DownloadStatus::Queued | DownloadStatus::Preparing | DownloadStatus::Downloading
        ) {
            self.persisted.status = DownloadStatus::Interrupted;
        }
        self.speed = None;
        self.eta = None;
    }
}
