use super::engine::{
    DownloadEngine, DownloadEngineProgress, DownloadExecutionOutcome, JobControl, ProgressSink,
};
use crate::{
    cloud::{coordinator::CloudCredentialCoordinator, runtime_session::RcloneRuntimeSession},
    models::download_job::{DownloadEngineKind, DownloadJob},
    platform::ProcessRunning,
    rclone::{
        service::{RcloneConfigMode, RcloneService},
        transfer::{execute_rclone_transfer, RcloneDownloadSpec},
    },
};
use async_trait::async_trait;
use std::{path::PathBuf, sync::Arc};

pub struct RcloneDownloadEngine {
    pub rclone_path: PathBuf,
    pub runner: Arc<dyn ProcessRunning>,
    pub session: Arc<RcloneRuntimeSession>,
    pub coordinator: Option<Arc<CloudCredentialCoordinator>>,
    pub mode: RcloneConfigMode,
}
#[async_trait]
impl DownloadEngine for RcloneDownloadEngine {
    fn kind(&self) -> DownloadEngineKind {
        DownloadEngineKind::Rclone
    }
    async fn execute(
        &self,
        job: &DownloadJob,
        control: JobControl,
        on_progress: ProgressSink,
    ) -> DownloadExecutionOutcome {
        let service = RcloneService::new(
            &self.rclone_path,
            self.runner.as_ref(),
            &self.session,
            self.coordinator.as_deref(),
            self.mode.clone(),
        );
        let spec = RcloneDownloadSpec {
            source_spec: job.source_spec(),
            dest_path: PathBuf::from(&job.persisted.local_path),
            is_directory: job.persisted.is_directory,
            allow_overwrite: job.persisted.allow_overwrite,
        };
        let callback = Arc::new(move |s: crate::rclone::error::RcloneStatsSnapshot| {
            on_progress(DownloadEngineProgress {
                bytes_downloaded: s.bytes,
                total_bytes: s.total_bytes,
                speed: s.speed,
                eta: s.eta,
                ..Default::default()
            });
        });
        tokio::select! { result = execute_rclone_transfer(&service, &spec, callback) => match result { Ok(()) => DownloadExecutionOutcome::Completed, Err(e) => DownloadExecutionOutcome::Failed(e.to_string()) }, _ = control.cancelled() => DownloadExecutionOutcome::Cancelled }
    }
}
