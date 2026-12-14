use crate::models::download_job::{
    DownloadEngineKind, DownloadJob, JobDirection, LinkResourceType, TorrentJobInfo,
    TorrentPrivacyModes,
};
use async_trait::async_trait;
use std::{collections::BTreeMap, path::PathBuf, sync::Arc};
use tokio::sync::watch;
use url::Url;
use uuid::Uuid;

#[derive(Debug, Clone, Default, PartialEq)]
pub struct DownloadEngineProgress {
    pub bytes_downloaded: i64,
    pub total_bytes: Option<i64>,
    pub speed: Option<f64>,
    pub eta: Option<f64>,
    pub stage: Option<String>,
    pub indeterminate: bool,
    pub upload_speed: Option<f64>,
    pub peer_count: Option<u32>,
    pub seeder_count: Option<u32>,
    pub uploaded_bytes: Option<i64>,
    pub seed_ratio: Option<f64>,
    pub torrent_privacy: Option<TorrentPrivacyModes>,
    pub delivered_name: Option<String>,
    pub delivered_destination: Option<PathBuf>,
    pub delivered_is_directory: Option<bool>,
    pub p2p_route: Option<String>,
    pub archive_extracted_files: Option<usize>,
    pub archive_total_files: Option<usize>,
    pub archive_uncompressed_written: Option<i64>,
    pub archive_uncompressed_total: Option<i64>,
    pub archive_current_entry: Option<String>,
    pub resumed_wire_bytes: Option<u64>,
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DownloadExecutionOutcome {
    Completed,
    Paused,
    Cancelled,
    Failed(String),
}
#[derive(Clone)]
pub struct JobControl {
    pub(crate) sender: watch::Sender<ControlState>,
}
#[derive(Clone, Copy, Default)]
pub(crate) struct ControlState {
    pub cancelled: bool,
    pub paused: bool,
    pub terminating: bool,
}
impl Default for JobControl {
    fn default() -> Self {
        let (sender, _) = watch::channel(ControlState::default());
        Self { sender }
    }
}
impl JobControl {
    pub fn is_cancelled(&self) -> bool {
        self.sender.borrow().cancelled
    }
    pub fn is_paused(&self) -> bool {
        self.sender.borrow().paused
    }
    pub fn is_terminating(&self) -> bool {
        self.sender.borrow().terminating
    }
    pub(crate) fn cancel(&self) {
        self.sender.send_modify(|s| s.cancelled = true);
    }
    pub(crate) fn pause(&self) {
        self.sender.send_modify(|s| s.paused = true);
    }
    pub(crate) fn terminate(&self) {
        self.sender.send_modify(|s| s.terminating = true);
    }
    pub async fn cancelled(&self) {
        let mut r = self.sender.subscribe();
        while !r.borrow_and_update().cancelled {
            if r.changed().await.is_err() {
                break;
            }
        }
    }
    pub async fn paused(&self) {
        let mut r = self.sender.subscribe();
        while !r.borrow_and_update().paused {
            if r.changed().await.is_err() {
                break;
            }
        }
    }
    pub async fn terminated(&self) {
        let mut r = self.sender.subscribe();
        while !r.borrow_and_update().terminating {
            if r.changed().await.is_err() {
                break;
            }
        }
    }
}
pub type ProgressSink = Arc<dyn Fn(DownloadEngineProgress) + Send + Sync>;
#[async_trait]
pub trait DownloadEngine: Send + Sync {
    fn kind(&self) -> DownloadEngineKind;
    fn supports_pause(&self, _job: &DownloadJob) -> bool {
        false
    }
    async fn execute(
        &self,
        job: &DownloadJob,
        control: JobControl,
        on_progress: ProgressSink,
    ) -> DownloadExecutionOutcome;
    async fn cancel_queued(&self, _job: &DownloadJob) {}
    async fn stop_seeding(&self, _job_id: Uuid) {}
    async fn prepare_for_termination(&self) {}
    fn has_resumable_state(&self, _job_id: Uuid) -> bool {
        false
    }
    fn has_torrent_source(&self, _job_id: Uuid) -> bool {
        false
    }
    fn has_archive_plan(&self, _job_id: Uuid) -> bool {
        false
    }
    fn cleanup_private_metadata(&self, _job_id: Uuid) {}
    fn cleanup_removed_job(&self, _job: &DownloadJob) {}
}
#[derive(Debug, Clone)]
pub struct DownloadRequest {
    pub account_id: String,
    pub remote_name: String,
    pub public_key: Option<String>,
    pub provider_id: String,
    pub engine_id: DownloadEngineKind,
    /// Download (default) or upload. Never inferred from engine kind.
    pub direction: JobDirection,
    /// Upload jobs only: destination path inside the remote.
    pub destination_remote_path: String,
    pub is_directory: bool,
    pub resource_type: LinkResourceType,
    pub source_path: String,
    pub name: String,
    pub local_path: String,
    pub expected_size: Option<i64>,
    pub allow_overwrite: bool,
    pub metadata: BTreeMap<String, String>,
    pub torrent: Option<TorrentJobInfo>,
    pub transient_source_url: Option<Url>,
}
impl From<&DownloadJob> for DownloadRequest {
    fn from(j: &DownloadJob) -> Self {
        let p = &j.persisted;
        Self {
            account_id: p.account_id.clone(),
            remote_name: p.remote_name.clone(),
            public_key: p.public_key.clone(),
            provider_id: p.provider_id.clone(),
            engine_id: p.engine_id,
            direction: p.direction,
            destination_remote_path: p.destination_remote_path.clone(),
            is_directory: p.is_directory,
            resource_type: p.resource_type,
            source_path: p.source_path.clone(),
            name: p.name.clone(),
            local_path: p.local_path.clone(),
            expected_size: p.expected_size,
            allow_overwrite: p.allow_overwrite,
            metadata: p.metadata.clone(),
            torrent: p.torrent.clone(),
            transient_source_url: j.transient_source_url.clone(),
        }
    }
}

impl DownloadRequest {
    /// Upload request: copies a local file or folder into the current remote
    /// directory. The original local item is never moved or deleted.
    #[allow(clippy::too_many_arguments)]
    pub fn new_upload(
        account_id: impl Into<String>,
        remote_name: impl Into<String>,
        provider_id: impl Into<String>,
        engine_id: DownloadEngineKind,
        local_source: impl Into<String>,
        destination_remote_path: impl Into<String>,
        name: impl Into<String>,
        is_directory: bool,
        expected_size: Option<i64>,
        allow_overwrite: bool,
    ) -> Self {
        let local_source = local_source.into();
        Self {
            account_id: account_id.into(),
            remote_name: remote_name.into(),
            public_key: None,
            provider_id: provider_id.into(),
            engine_id,
            direction: JobDirection::Upload,
            destination_remote_path: destination_remote_path.into(),
            is_directory,
            resource_type: if is_directory {
                LinkResourceType::Folder
            } else {
                LinkResourceType::File
            },
            source_path: local_source.clone(),
            name: name.into(),
            local_path: local_source,
            expected_size,
            allow_overwrite,
            metadata: BTreeMap::new(),
            torrent: None,
            transient_source_url: None,
        }
    }
}
