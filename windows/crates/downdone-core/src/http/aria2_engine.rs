use crate::downloads::engine::{
    DownloadEngine, DownloadEngineProgress, DownloadExecutionOutcome, JobControl, ProgressSink,
};
use crate::http::aria2_rpc::{Aria2Process, Aria2Status};
use crate::http::policy::validate_url_with_policy;
use crate::http::public_http_engine::PublicHttpDownloadEngine;
use crate::http::safe_proxy::SafeHttpProxy;
use crate::models::download_job::{DownloadEngineKind, DownloadJob};
use async_trait::async_trait;
use serde_json::json;
use std::ffi::OsString;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

const POLL_INTERVAL: Duration = Duration::from_millis(400);
const RPC_READY_TIMEOUT: Duration = Duration::from_secs(10);
const GRACEFUL_EXIT_TIMEOUT: Duration = Duration::from_secs(5);
const MAX_CONSECUTIVE_RPC_FAILURES: u32 = 10;

pub type Aria2PathResolver = Arc<dyn Fn() -> Option<PathBuf> + Send + Sync>;

#[derive(Clone)]
pub struct Aria2DownloadEngine {
    aria2_resolver: Aria2PathResolver,
    fallback_http: PublicHttpDownloadEngine,
    require_aria2: bool,
    allow_private_for_tests: bool,
}

impl Aria2DownloadEngine {
    pub fn new(aria2_resolver: Aria2PathResolver) -> Self {
        Self {
            aria2_resolver,
            fallback_http: PublicHttpDownloadEngine::new(),
            require_aria2: false,
            allow_private_for_tests: false,
        }
    }

    pub fn with_require_aria2(mut self, require: bool) -> Self {
        self.require_aria2 = require;
        self
    }

    pub fn with_allow_private_for_tests(mut self, allow: bool) -> Self {
        self.allow_private_for_tests = allow;
        self.fallback_http = self.fallback_http.with_allow_private_for_tests(allow);
        self
    }

    pub fn with_fallback_engine(mut self, fallback: PublicHttpDownloadEngine) -> Self {
        self.fallback_http = fallback;
        self
    }

    fn resolve_aria2_binary(&self) -> Option<PathBuf> {
        (self.aria2_resolver)().filter(|p| p.is_file())
    }
}

#[async_trait]
impl DownloadEngine for Aria2DownloadEngine {
    fn kind(&self) -> DownloadEngineKind {
        DownloadEngineKind::Aria2
    }

    fn supports_pause(&self, _job: &DownloadJob) -> bool {
        true
    }

    async fn execute(
        &self,
        job: &DownloadJob,
        control: JobControl,
        on_progress: ProgressSink,
    ) -> DownloadExecutionOutcome {
        if control.is_cancelled() {
            return DownloadExecutionOutcome::Cancelled;
        }
        if control.is_paused() {
            return DownloadExecutionOutcome::Paused;
        }

        if job.persisted.is_directory {
            return self.fallback_http.execute(job, control, on_progress).await;
        }

        let aria2_path = match self.resolve_aria2_binary() {
            Some(path) => path,
            None => {
                if self.require_aria2 {
                    return DownloadExecutionOutcome::Failed(
                        "aria2c executable was not found. Install aria2 or configure its path."
                            .to_string(),
                    );
                }
                return self.fallback_http.execute(job, control, on_progress).await;
            }
        };

        let raw_url = job
            .transient_source_url
            .as_ref()
            .map(|u| u.to_string())
            .unwrap_or_else(|| job.persisted.source_path.clone());

        let validated_url = match validate_url_with_policy(&raw_url, self.allow_private_for_tests) {
            Ok(u) => u,
            Err(e) => return DownloadExecutionOutcome::Failed(e.to_string()),
        };

        let dest = PathBuf::from(&job.persisted.local_path);
        let Some(parent_dir) = dest.parent().filter(|p| !p.as_os_str().is_empty()) else {
            return DownloadExecutionOutcome::Failed(
                "invalid destination path: missing parent directory".to_string(),
            );
        };
        let Some(file_name) = dest.file_name().and_then(|n| n.to_str()) else {
            return DownloadExecutionOutcome::Failed(
                "invalid destination path: missing file name".to_string(),
            );
        };

        if let Err(e) = tokio::fs::create_dir_all(parent_dir).await {
            return DownloadExecutionOutcome::Failed(format!(
                "failed to create destination directory: {e}"
            ));
        }

        let control_file = aria2_control_path(&dest);
        let dest_exists = tokio::fs::try_exists(&dest).await.unwrap_or(false);
        let control_exists = tokio::fs::try_exists(&control_file).await.unwrap_or(false);
        if dest_exists && !control_exists && !job.persisted.allow_overwrite {
            return DownloadExecutionOutcome::Failed(
                "destination file already exists and overwrite is disabled".to_string(),
            );
        }

        let _proxy = match SafeHttpProxy::start_with_policy(self.allow_private_for_tests).await {
            Ok(p) => p,
            Err(e) => {
                return DownloadExecutionOutcome::Failed(format!(
                    "failed to start safe proxy for aria2: {e}"
                ))
            }
        };

        let mut proc = match Aria2Process::spawn(&aria2_path, &_proxy.proxy_url()).await {
            Ok(p) => p,
            Err(e) => return DownloadExecutionOutcome::Failed(e.to_string()),
        };

        let ready_res = tokio::select! {
            res = proc.rpc().wait_until_ready(RPC_READY_TIMEOUT) => res,
            _ = control.cancelled() => {
                proc.kill().await;
                return DownloadExecutionOutcome::Cancelled;
            }
            _ = control.paused() => {
                let _ = proc.rpc().shutdown(false).await;
                proc.wait_exit(GRACEFUL_EXIT_TIMEOUT).await;
                return DownloadExecutionOutcome::Paused;
            }
        };

        if let Err(e) = ready_res {
            proc.kill().await;
            return DownloadExecutionOutcome::Failed(format!(
                "aria2 local RPC failed to start: {e}"
            ));
        }

        let options = json!({
            "dir": parent_dir.to_string_lossy().to_string(),
            "out": file_name,
            "continue": "true",
            "allow-overwrite": "true",
            "auto-file-renaming": "false",
        });

        let gid = match proc
            .rpc()
            .add_uri(&[validated_url.to_string()], options)
            .await
        {
            Ok(gid) => gid,
            Err(e) => {
                let _ = proc.rpc().shutdown(true).await;
                proc.kill().await;
                return DownloadExecutionOutcome::Failed(format!(
                    "failed to queue download in aria2: {e}"
                ));
            }
        };

        let mut rpc_failures: u32 = 0;

        let final_status: Aria2Status = loop {
            if control.is_cancelled() {
                let _ = proc.rpc().force_remove(&gid).await;
                let _ = proc.rpc().shutdown(true).await;
                proc.wait_exit(Duration::from_secs(2)).await;
                proc.kill().await;
                cleanup_partial_aria2_files(&dest, &control_file).await;
                return DownloadExecutionOutcome::Cancelled;
            }

            if control.is_paused() {
                let _ = proc.rpc().pause(&gid).await;
                let _ = proc.rpc().shutdown(false).await;
                proc.wait_exit(GRACEFUL_EXIT_TIMEOUT).await;
                // Keep .aria2 control file and partial data so resume continues cleanly.
                return DownloadExecutionOutcome::Paused;
            }

            match proc.rpc().tell_status(&gid).await {
                Ok(status) => {
                    rpc_failures = 0;
                    emit_aria2_progress(&status, job, &dest, &on_progress);

                    if status.is_error() {
                        let msg = status.error_message.clone().unwrap_or_else(|| {
                            match status.error_code {
                                Some(code) => format!("aria2 failed with error code {code}"),
                                None => "aria2 reported a download error".to_string(),
                            }
                        });
                        let _ = proc.rpc().shutdown(true).await;
                        proc.kill().await;
                        return DownloadExecutionOutcome::Failed(msg);
                    }

                    if status.is_complete() {
                        break status;
                    }

                    if status.is_removed() {
                        let _ = proc.rpc().shutdown(true).await;
                        proc.kill().await;
                        return DownloadExecutionOutcome::Cancelled;
                    }
                }
                Err(e) => {
                    rpc_failures += 1;
                    if rpc_failures >= MAX_CONSECUTIVE_RPC_FAILURES {
                        let _ = proc.rpc().shutdown(true).await;
                        proc.kill().await;
                        return DownloadExecutionOutcome::Failed(format!(
                            "lost connection to aria2 RPC: {e}"
                        ));
                    }
                }
            }

            tokio::select! {
                _ = tokio::time::sleep(POLL_INTERVAL) => {}
                _ = control.cancelled() => {}
                _ = control.paused() => {}
            }
        };

        let _ = proc.rpc().shutdown(false).await;
        proc.wait_exit(GRACEFUL_EXIT_TIMEOUT).await;

        // Verify final file exists and check size when known.
        let meta = match tokio::fs::metadata(&dest).await {
            Ok(m) if m.is_file() => m,
            _ => {
                return DownloadExecutionOutcome::Failed(
                    "aria2 reported completion but the downloaded file was not found".to_string(),
                );
            }
        };

        let expected = final_status
            .total_length
            .or_else(|| {
                job.persisted
                    .expected_size
                    .and_then(|v| u64::try_from(v).ok())
            });
        if let Some(exp) = expected {
            if exp > 0 && meta.len() != exp {
                return DownloadExecutionOutcome::Failed(format!(
                    "downloaded file size mismatch: expected {exp} bytes, got {}",
                    meta.len()
                ));
            }
        }

        on_progress(DownloadEngineProgress {
            bytes_downloaded: meta.len() as i64,
            total_bytes: expected.or(Some(meta.len())).map(|v| v as i64),
            eta: Some(0.0),
            delivered_destination: Some(dest),
            delivered_is_directory: Some(false),
            ..Default::default()
        });

        DownloadExecutionOutcome::Completed
    }

    async fn cancel_queued(&self, job: &DownloadJob) {
        let dest = PathBuf::from(&job.persisted.local_path);
        let control_file = aria2_control_path(&dest);
        cleanup_partial_aria2_files(&dest, &control_file).await;
        self.fallback_http.cancel_queued(job).await;
    }
}

fn emit_aria2_progress(
    status: &Aria2Status,
    job: &DownloadJob,
    dest: &Path,
    on_progress: &ProgressSink,
) {
    let total = status
        .total_length
        .map(|v| v as i64)
        .or(job.persisted.expected_size);
    let completed = status.completed_length as i64;
    let speed = status.download_speed;
    let eta = match (total, speed) {
        _ if status.is_complete() => Some(0.0),
        (Some(tot), Some(spd)) if spd > 0.0 && tot > completed => {
            Some((tot - completed) as f64 / spd)
        }
        _ => None,
    };

    on_progress(DownloadEngineProgress {
        bytes_downloaded: completed,
        total_bytes: total,
        speed,
        eta,
        delivered_destination: if status.is_complete() {
            Some(dest.to_path_buf())
        } else {
            None
        },
        delivered_is_directory: if status.is_complete() {
            Some(false)
        } else {
            None
        },
        ..Default::default()
    });
}

fn aria2_control_path(dest: &Path) -> PathBuf {
    let mut os = OsString::from(dest.as_os_str());
    os.push(".aria2");
    PathBuf::from(os)
}

async fn cleanup_partial_aria2_files(dest: &Path, control_file: &Path) {
    let had_control = tokio::fs::try_exists(control_file).await.unwrap_or(false);
    let _ = tokio::fs::remove_file(control_file).await;
    if had_control {
        let _ = tokio::fs::remove_file(dest).await;
    }
}
