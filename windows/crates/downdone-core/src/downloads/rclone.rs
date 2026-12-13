use super::engine::{
    DownloadEngine, DownloadEngineProgress, DownloadExecutionOutcome, JobControl, ProgressSink,
};
use crate::{
    cloud::{coordinator::CloudCredentialCoordinator, runtime_session::RcloneRuntimeSession},
    dependencies::DownloadedComponentStore,
    downloads::upload::{
        local_item_size, upload_destination_spec, validate_local_source,
        UPLOAD_PERMISSION_DENIED_MARKER,
    },
    models::download_job::{DownloadEngineKind, DownloadJob, DownloadStatus},
    platform::ProcessRunning,
    rclone::{
        service::{RcloneConfigMode, RcloneService},
        transfer::{
            cleanup_orphaned_partials, cleanup_rclone_http_partial_files,
            execute_rclone_http_aria2_transfer, execute_rclone_transfer_with_control,
            execute_rclone_upload_with_control, prepare_rclone_http_for_termination,
            split_remote_source, RcloneDownloadSpec, RcloneTransferOutcome, RcloneUploadSpec,
            RCLONE_HTTP_MIN_RESUME_BYTES,
        },
    },
};
use async_trait::async_trait;
use std::{
    collections::HashSet,
    ffi::OsStr,
    fs,
    path::{Path, PathBuf},
    sync::{Arc, Mutex, OnceLock},
};
use uuid::Uuid;

pub type Aria2BinaryResolver = Arc<dyn Fn() -> Option<PathBuf> + Send + Sync>;

static DEFAULT_ARIA2_RESOLVER: OnceLock<Aria2BinaryResolver> = OnceLock::new();
static PAUSED_FOLDER_JOBS: OnceLock<Mutex<HashSet<(String, Uuid)>>> = OnceLock::new();

pub fn set_default_aria2_resolver(resolver: Aria2BinaryResolver) {
    let _ = DEFAULT_ARIA2_RESOLVER.set(resolver);
}

fn paused_folder_jobs() -> &'static Mutex<HashSet<(String, Uuid)>> {
    PAUSED_FOLDER_JOBS.get_or_init(|| Mutex::new(HashSet::new()))
}

fn insert_paused_folder_job(session_name: &str, job_id: Uuid) {
    paused_folder_jobs()
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .insert((session_name.to_string(), job_id));
}

fn take_paused_folder_job(session_name: &str, job_id: Uuid) -> bool {
    paused_folder_jobs()
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .remove(&(session_name.to_string(), job_id))
}

fn remove_paused_folder_job(session_name: &str, job_id: Uuid) {
    paused_folder_jobs()
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .remove(&(session_name.to_string(), job_id));
}

fn is_regular_executable(path: &Path) -> bool {
    fs::symlink_metadata(path).is_ok_and(|m| !m.file_type().is_symlink() && m.is_file())
}

pub fn resolve_aria2_for_rclone(
    rclone_path: &Path,
    session: &RcloneRuntimeSession,
) -> Option<PathBuf> {
    if let Some(parent) = rclone_path.parent().filter(|p| !p.as_os_str().is_empty()) {
        for name in ["aria2c.exe", "aria2c"] {
            let candidate = parent.join(name);
            if is_regular_executable(&candidate) {
                return Some(candidate);
            }
        }
    }
    if session.base_dir.file_name() == Some(OsStr::new("RuntimeConfigs")) {
        if let Some(app_support_dir) = session.base_dir.parent() {
            let verified_dir = app_support_dir.join("VerifiedComponents");
            if let Some((path, _)) = DownloadedComponentStore::new(verified_dir).resolve("aria2") {
                if is_regular_executable(&path) {
                    return Some(path);
                }
            }
        }
    }
    if let Some(resolver) = DEFAULT_ARIA2_RESOLVER.get() {
        if let Some(path) = resolver() {
            if is_regular_executable(&path) {
                return Some(path);
            }
        }
    }
    None
}

pub fn is_resumable_rclone_job(job: &DownloadJob, aria2_available: bool) -> bool {
    if job.is_upload() {
        return false;
    }
    if job.persisted.is_directory {
        return true;
    }
    if !aria2_available {
        return false;
    }
    let expected = job
        .persisted
        .expected_size
        .or(job.persisted.total_bytes)
        .filter(|&s| s > 0)
        .map(|s| s as u64);
    expected.is_some_and(|s| s >= RCLONE_HTTP_MIN_RESUME_BYTES)
        && split_remote_source(&job.source_spec()).is_some()
}

pub async fn prepare_rclone_session_for_termination(session: &RcloneRuntimeSession) {
    prepare_rclone_http_for_termination(&session.current_session_name).await;
}

pub fn cleanup_rclone_job_partials(session: &RcloneRuntimeSession, job: &DownloadJob) {
    remove_paused_folder_job(&session.current_session_name, job.persisted.id);
    if job.is_upload() {
        return;
    }
    if !matches!(job.persisted.status, DownloadStatus::Completed) && !job.persisted.is_directory {
        let dest = PathBuf::from(&job.persisted.local_path);
        cleanup_orphaned_partials(&dest, false);
        cleanup_rclone_http_partial_files(&dest);
    }
}

pub struct RcloneDownloadEngine {
    pub rclone_path: PathBuf,
    pub runner: Arc<dyn ProcessRunning>,
    pub session: Arc<RcloneRuntimeSession>,
    pub coordinator: Option<Arc<CloudCredentialCoordinator>>,
    pub mode: RcloneConfigMode,
}

impl RcloneDownloadEngine {
    fn resolve_aria2_path(&self) -> Option<PathBuf> {
        resolve_aria2_for_rclone(&self.rclone_path, &self.session)
    }

    async fn execute_upload(
        &self,
        job: &DownloadJob,
        service: &RcloneService<'_>,
        control: JobControl,
        on_progress: ProgressSink,
    ) -> DownloadExecutionOutcome {
        let source = PathBuf::from(&job.persisted.local_path);
        let is_directory = job.persisted.is_directory;
        if let Err(error) = validate_local_source(&source, is_directory) {
            return DownloadExecutionOutcome::Failed(error.to_string());
        }
        let destination = match upload_destination_spec(
            &job.persisted.remote_name,
            &job.persisted.destination_remote_path,
        ) {
            Ok(value) => value,
            Err(error) => return DownloadExecutionOutcome::Failed(error.to_string()),
        };
        let total = job
            .persisted
            .expected_size
            .filter(|size| *size > 0)
            .or_else(|| {
                if is_directory {
                    None
                } else {
                    local_item_size(&source, false)
                }
            });
        on_progress(DownloadEngineProgress {
            bytes_downloaded: 0,
            total_bytes: total,
            indeterminate: false,
            ..Default::default()
        });
        let fallback_total = total;
        let callback = Arc::new(move |snapshot: crate::rclone::error::RcloneStatsSnapshot| {
            on_progress(DownloadEngineProgress {
                bytes_downloaded: snapshot.bytes,
                total_bytes: snapshot.total_bytes.or(fallback_total),
                speed: snapshot.speed,
                eta: snapshot.eta,
                indeterminate: false,
                ..Default::default()
            });
        });
        let spec = RcloneUploadSpec {
            local_source: source,
            destination_spec: destination,
            is_directory,
            allow_overwrite: job.persisted.allow_overwrite,
            expected_size: total.and_then(|value| u64::try_from(value).ok()),
        };
        match execute_rclone_upload_with_control(service, &spec, &control, callback).await {
            Ok(RcloneTransferOutcome::Completed) => DownloadExecutionOutcome::Completed,
            Ok(RcloneTransferOutcome::Paused | RcloneTransferOutcome::Terminating) => {
                DownloadExecutionOutcome::Paused
            }
            Err(crate::rclone::error::RcloneError::Cancelled) => {
                DownloadExecutionOutcome::Cancelled
            }
            Err(crate::rclone::error::RcloneError::UploadPermissionDenied) => {
                DownloadExecutionOutcome::Failed(UPLOAD_PERMISSION_DENIED_MARKER.into())
            }
            Err(error) => DownloadExecutionOutcome::Failed(error.to_string()),
        }
    }
}

#[async_trait]
impl DownloadEngine for RcloneDownloadEngine {
    fn kind(&self) -> DownloadEngineKind {
        DownloadEngineKind::Rclone
    }

    fn supports_pause(&self, job: &DownloadJob) -> bool {
        if job.is_upload() {
            return false;
        }
        if job.persisted.is_directory {
            return true;
        }
        is_resumable_rclone_job(job, self.resolve_aria2_path().is_some())
    }

    async fn prepare_for_termination(&self) {
        prepare_rclone_http_for_termination(&self.session.current_session_name).await;
    }

    async fn cancel_queued(&self, job: &DownloadJob) {
        remove_paused_folder_job(&self.session.current_session_name, job.persisted.id);
        if job.is_upload() {
            return;
        }
        let dest = PathBuf::from(&job.persisted.local_path);
        if !job.persisted.is_directory {
            cleanup_orphaned_partials(&dest, false);
            cleanup_rclone_http_partial_files(&dest);
        }
    }

    fn cleanup_removed_job(&self, job: &DownloadJob) {
        remove_paused_folder_job(&self.session.current_session_name, job.persisted.id);
        if job.is_upload() {
            return;
        }
        if !matches!(job.persisted.status, DownloadStatus::Completed) && !job.persisted.is_directory
        {
            let dest = PathBuf::from(&job.persisted.local_path);
            cleanup_orphaned_partials(&dest, false);
            cleanup_rclone_http_partial_files(&dest);
        }
    }

    async fn execute(
        &self,
        job: &DownloadJob,
        control: JobControl,
        on_progress: ProgressSink,
    ) -> DownloadExecutionOutcome {
        let session_name = self.session.current_session_name.clone();
        let was_paused_folder = job.persisted.is_directory
            && take_paused_folder_job(&session_name, job.persisted.id);
        let can_resume_directory = job.persisted.is_directory
            && (was_paused_folder
                || job.persisted.bytes_downloaded > 0
                || job
                    .persisted
                    .metadata
                    .get("rcloneResume")
                    .is_some_and(|v| v == "true"));

        if control.is_cancelled() {
            return DownloadExecutionOutcome::Cancelled;
        }
        if control.is_terminating() {
            return DownloadExecutionOutcome::Paused;
        }
        if control.is_paused() && self.supports_pause(job) {
            if job.persisted.is_directory {
                insert_paused_folder_job(&session_name, job.persisted.id);
            }
            return DownloadExecutionOutcome::Paused;
        }

        let service = RcloneService::new(
            &self.rclone_path,
            self.runner.as_ref(),
            &self.session,
            self.coordinator.as_deref(),
            self.mode.clone(),
        );
        if job.is_upload() {
            return self.execute_upload(job, &service, control, on_progress).await;
        }
        let expected_size = job
            .persisted
            .expected_size
            .or(job.persisted.total_bytes)
            .filter(|&s| s > 0)
            .map(|s| s as u64);
        let spec = RcloneDownloadSpec {
            source_spec: job.source_spec(),
            dest_path: PathBuf::from(&job.persisted.local_path),
            is_directory: job.persisted.is_directory,
            allow_overwrite: job.persisted.allow_overwrite,
            expected_size,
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

        let use_http_aria2 = !spec.is_directory
            && expected_size.is_some_and(|s| s >= RCLONE_HTTP_MIN_RESUME_BYTES)
            && split_remote_source(&spec.source_spec).is_some();

        let outcome = if use_http_aria2 {
            if let Some(aria2_path) = self.resolve_aria2_path() {
                execute_rclone_http_aria2_transfer(
                    &service,
                    &aria2_path,
                    job.persisted.id,
                    &spec,
                    &control,
                    callback,
                )
                .await
            } else {
                execute_rclone_transfer_with_control(
                    &service,
                    &spec,
                    can_resume_directory,
                    Some(&control),
                    callback,
                )
                .await
            }
        } else {
            execute_rclone_transfer_with_control(
                &service,
                &spec,
                can_resume_directory,
                Some(&control),
                callback,
            )
            .await
        };

        match outcome {
            Ok(RcloneTransferOutcome::Completed) => DownloadExecutionOutcome::Completed,
            Ok(RcloneTransferOutcome::Paused) => {
                if job.persisted.is_directory {
                    insert_paused_folder_job(&session_name, job.persisted.id);
                }
                DownloadExecutionOutcome::Paused
            }
            Ok(RcloneTransferOutcome::Terminating) => DownloadExecutionOutcome::Paused,
            Err(crate::rclone::error::RcloneError::Cancelled) => {
                DownloadExecutionOutcome::Cancelled
            }
            Err(e) => DownloadExecutionOutcome::Failed(e.to_string()),
        }
    }
}
