use crate::downloads::engine::{
    DownloadEngine, DownloadEngineProgress, DownloadExecutionOutcome, JobControl, ProgressSink,
};
use crate::http::aria2_rpc::{Aria2Process, Aria2RpcClient, Aria2Status};
use crate::http::policy::validate_url_with_policy;
use crate::http::public_http_engine::PublicHttpDownloadEngine;
use crate::http::resolvers::HttpResolverClient;
use crate::http::safe_proxy::SafeHttpProxy;
use crate::models::download_job::{DownloadEngineKind, DownloadJob, DownloadStatus};
use crate::stores::replace_file;
use async_trait::async_trait;
use serde::{Deserialize, Serialize};
use serde_json::json;
use sha2::{Digest, Sha256};
use std::collections::HashMap;
use std::ffi::OsString;
use std::io::{self, ErrorKind, SeekFrom, Write};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncSeekExt};
use uuid::Uuid;

const POLL_INTERVAL: Duration = Duration::from_millis(400);
const RPC_READY_TIMEOUT: Duration = Duration::from_secs(10);
const GRACEFUL_EXIT_TIMEOUT: Duration = Duration::from_secs(5);
const MAX_CONSECUTIVE_RPC_FAILURES: u32 = 10;
const ZIP_EOCD_MAX_TAIL: u64 = 65_557;

pub type Aria2PathResolver = Arc<dyn Fn() -> Option<PathBuf> + Send + Sync>;

#[derive(Clone)]
pub struct Aria2DownloadEngine {
    aria2_resolver: Aria2PathResolver,
    fallback_http: PublicHttpDownloadEngine,
    require_aria2: bool,
    allow_private_for_tests: bool,
    active_rpcs: Arc<Mutex<HashMap<Uuid, Aria2RpcClient>>>,
}

impl Aria2DownloadEngine {
    pub fn new(aria2_resolver: Aria2PathResolver) -> Self {
        Self {
            aria2_resolver,
            fallback_http: PublicHttpDownloadEngine::new(),
            require_aria2: false,
            allow_private_for_tests: false,
            active_rpcs: Arc::new(Mutex::new(HashMap::new())),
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

    pub fn control_file_path(dest: &Path) -> PathBuf {
        aria2_control_path(dest)
    }

    pub fn http_sidecar_path(dest: &Path) -> PathBuf {
        http_sidecar_path(dest)
    }

    pub fn partial_identity_for_job(job: &DownloadJob) -> String {
        let source = if !job.persisted.source_path.trim().is_empty() {
            job.persisted.source_path.as_str()
        } else if let Some(u) = &job.transient_source_url {
            u.as_str()
        } else {
            ""
        };
        let size = job
            .persisted
            .expected_size
            .map(|s| s.to_string())
            .unwrap_or_else(|| "unknown".to_string());
        let digest = Sha256::digest(format!("{source}|{size}").as_bytes());
        hex_lower(&digest)
    }

    /// Validates destination path, cleans orphaned `.aria2` state files, checks source-identity
    /// sidecars against cross-link splicing, and enforces range-loss resume policy.
    pub async fn prepare_destination_for_job(
        job: &DownloadJob,
        accepts_ranges: bool,
    ) -> Result<(), String> {
        let dest = PathBuf::from(&job.persisted.local_path);
        let parent_dir = dest
            .parent()
            .filter(|p| !p.as_os_str().is_empty())
            .ok_or_else(|| "invalid destination path: missing parent directory".to_string())?;
        let _file_name = dest
            .file_name()
            .and_then(|n| n.to_str())
            .ok_or_else(|| "invalid destination path: missing file name".to_string())?;

        match tokio::fs::metadata(parent_dir).await {
            Ok(meta) if meta.is_dir() => {}
            _ => {
                return Err("destination folder does not exist or is unavailable".to_string());
            }
        }

        let control_file = aria2_control_path(&dest);
        let sidecar_file = http_sidecar_path(&dest);
        let identity = Self::partial_identity_for_job(job);

        let dest_exists = tokio::fs::try_exists(&dest).await.unwrap_or(false);
        let mut state_exists = tokio::fs::try_exists(&control_file).await.unwrap_or(false);

        // Clean orphaned `.aria2` when the target data file is gone so `aria2c --continue=true`
        // never reconstructs a sparse file full of zero-holes.
        if state_exists && !dest_exists {
            tokio::fs::remove_file(&control_file)
                .await
                .map_err(|e| format!("failed to clean orphaned .aria2 control file: {e}"))?;
            let _ = tokio::fs::remove_file(&sidecar_file).await;
            state_exists = false;
        }

        if state_exists {
            let sidecar_ok = read_http_sidecar(&sidecar_file)
                .await
                .is_some_and(|s| s.identity == identity);
            if !sidecar_ok {
                return Err(
                    "found partial data from a different source; choose another filename to avoid mixing downloads"
                        .to_string(),
                );
            }

            if !accepts_ranges {
                if !job.persisted.allow_overwrite {
                    return Err(
                        "the server does not support resuming; partial file kept — choose another name or remove it manually"
                            .to_string(),
                    );
                }
                tokio::fs::remove_file(&dest)
                    .await
                    .map_err(|e| format!("failed to remove non-resumable partial file: {e}"))?;
                tokio::fs::remove_file(&control_file)
                    .await
                    .map_err(|e| format!("failed to remove non-resumable .aria2 file: {e}"))?;
                let _ = tokio::fs::remove_file(&sidecar_file).await;
                state_exists = false;
            }
        } else if dest_exists {
            let is_own_empty_partial = match read_http_sidecar(&sidecar_file).await {
                Some(s) if s.identity == identity => tokio::fs::metadata(&dest)
                    .await
                    .ok()
                    .is_some_and(|m| m.is_file() && m.len() == 0),
                _ => false,
            };
            if !(job.persisted.allow_overwrite || is_own_empty_partial) {
                return Err(
                    "destination file already exists and overwrite is disabled".to_string()
                );
            }
            let meta = tokio::fs::metadata(&dest)
                .await
                .map_err(|e| format!("failed to inspect existing destination: {e}"))?;
            if !meta.is_file() {
                return Err("destination path exists and is not a regular file".to_string());
            }
            tokio::fs::remove_file(&dest)
                .await
                .map_err(|e| format!("failed to replace existing destination file: {e}"))?;
        }

        if !state_exists || !tokio::fs::try_exists(&sidecar_file).await.unwrap_or(false) {
            let meta = &job.persisted.metadata;
            let sidecar_payload = PartialIdentitySidecar {
                identity,
                origin_host: meta.get("identityOriginHost").cloned(),
                strong_etag: meta.get("identityStrongETag").cloned(),
                last_modified: meta.get("identityLastModified").cloned(),
                expected_size: job.persisted.expected_size.and_then(|v| u64::try_from(v).ok()),
                provider_object_id: meta.get("identityProviderObjectID").cloned(),
                provider_revision: meta.get("identityProviderRevision").cloned(),
                sha256: meta.get("sha256").cloned(),
            };
            write_http_sidecar(&sidecar_payload, &sidecar_file)
                .map_err(|e| format!("failed to write download identity sidecar: {e}"))?;
        }

        Ok(())
    }

    /// Strict completion check: requires `is_complete` status, absent `.aria2`, matching size,
    /// non-zero unknown-size file, and valid ZIP EOCD for `.zip` / `folderZip` unknown-size files.
    pub async fn verify_download_result(
        job: &DownloadJob,
        probed_size: Option<u64>,
        last_status: Option<&Aria2Status>,
        require_complete_status: bool,
    ) -> Result<(), String> {
        if require_complete_status && !last_status.is_some_and(|s| s.is_complete()) {
            let msg = match last_status.and_then(|s| s.error_code) {
                Some(code) => format!("aria2 failed to download the file (code {code})"),
                None => "aria2 did not report download completion".to_string(),
            };
            return Err(msg);
        }

        let dest = PathBuf::from(&job.persisted.local_path);
        let control_file = aria2_control_path(&dest);
        match tokio::fs::metadata(&control_file).await {
            Err(e) if e.kind() == ErrorKind::NotFound => {}
            _ => {
                return Err(
                    "aria2 control file (.aria2) still exists after reported completion".to_string(),
                );
            }
        }

        let meta = tokio::fs::metadata(&dest)
            .await
            .ok()
            .filter(|m| m.is_file())
            .ok_or_else(|| {
                "aria2 reported completion but the downloaded file was not found".to_string()
            })?;
        let actual = meta.len();

        let expected = probed_size.or_else(|| {
            job.persisted
                .expected_size
                .and_then(|v| u64::try_from(v).ok())
        });
        if let Some(exp) = expected {
            if actual != exp {
                return Err(format!(
                    "downloaded file size mismatch: expected {exp} bytes, got {actual}"
                ));
            }
            return Ok(());
        }

        if let Some(reported_total) = last_status.and_then(|s| s.total_length) {
            if reported_total > 0 && actual != reported_total {
                return Err(format!(
                    "downloaded file size mismatch: expected {reported_total} bytes, got {actual}"
                ));
            }
        }

        if actual == 0 {
            return Err("downloaded file verification failed: file is empty".to_string());
        }

        let is_zip = job
            .persisted
            .metadata
            .get("folderZip")
            .is_some_and(|v| v == "true")
            || dest
                .extension()
                .and_then(|e| e.to_str())
                .is_some_and(|e| e.eq_ignore_ascii_case("zip"));
        if is_zip && !Self::has_valid_zip_eocd(&dest, actual).await {
            return Err(
                "downloaded ZIP archive is truncated or missing End-of-Central-Directory record"
                    .to_string(),
            );
        }

        Ok(())
    }

    /// Scans the trailing up-to-65,557 bytes of a file for a ZIP EOCD signature (`PK\x05\x06`)
    /// whose declared comment length ends at exact EOF.
    pub async fn has_valid_zip_eocd(path: &Path, file_size: u64) -> bool {
        if file_size < 22 {
            return false;
        }
        let mut file = match tokio::fs::File::open(path).await {
            Ok(f) => f,
            Err(_) => return false,
        };

        let read_size = file_size.min(ZIP_EOCD_MAX_TAIL) as usize;
        if read_size < 22 {
            return false;
        }
        let tail_start = file_size - read_size as u64;
        if file.seek(SeekFrom::Start(tail_start)).await.is_err() {
            return false;
        }

        let mut buf = vec![0u8; read_size];
        if file.read_exact(&mut buf).await.is_err() {
            return false;
        }

        let max_start = buf.len() - 22;
        for index in (0..=max_start).rev() {
            if buf[index] == 0x50
                && buf[index + 1] == 0x4B
                && buf[index + 2] == 0x05
                && buf[index + 3] == 0x06
            {
                let comment_len = u16::from_le_bytes([buf[index + 20], buf[index + 21]]) as u64;
                let file_offset = tail_start + index as u64;
                if file_offset + 22 + comment_len == file_size {
                    return true;
                }
            }
        }
        false
    }
}

struct ActiveRpcGuard {
    map: Arc<Mutex<HashMap<Uuid, Aria2RpcClient>>>,
    job_id: Uuid,
}

impl Drop for ActiveRpcGuard {
    fn drop(&mut self) {
        if let Ok(mut guard) = self.map.lock() {
            guard.remove(&self.job_id);
        }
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

    async fn prepare_for_termination(&self) {
        let clients: Vec<Aria2RpcClient> = self
            .active_rpcs
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .values()
            .cloned()
            .collect();

        let mut handles = Vec::with_capacity(clients.len());
        for rpc in clients {
            handles.push(tokio::spawn(async move {
                let _ = rpc.shutdown(false).await;
            }));
        }
        for handle in handles {
            let _ = handle.await;
        }
        self.fallback_http.prepare_for_termination().await;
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
        if control.is_paused() || control.is_terminating() {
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

        let resolver = HttpResolverClient::with_test_policy(self.allow_private_for_tests, None);
        let info = tokio::select! {
            res = resolver.probe_http(&validated_url, file_name) => match res {
                Ok(info) => info,
                Err(e) => return DownloadExecutionOutcome::Failed(e.to_string()),
            },
            _ = control.cancelled() => return DownloadExecutionOutcome::Cancelled,
            _ = control.paused() => return DownloadExecutionOutcome::Paused,
            _ = control.terminated() => return DownloadExecutionOutcome::Paused,
        };

        if info.is_html {
            return DownloadExecutionOutcome::Failed(
                "The URL points to an HTML web page rather than a direct file.".to_string(),
            );
        }

        if let Err(msg) = Self::prepare_destination_for_job(job, info.supports_resume).await {
            return DownloadExecutionOutcome::Failed(msg);
        }

        let control_file = aria2_control_path(&dest);
        let sidecar_file = http_sidecar_path(&dest);

        if control.is_cancelled() {
            cleanup_partial_aria2_files(&dest, &control_file, &sidecar_file).await;
            return DownloadExecutionOutcome::Cancelled;
        }
        if control.is_paused() || control.is_terminating() {
            return DownloadExecutionOutcome::Paused;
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
                cleanup_partial_aria2_files(&dest, &control_file, &sidecar_file).await;
                return DownloadExecutionOutcome::Cancelled;
            }
            _ = control.paused() => {
                let _ = proc.rpc().shutdown(false).await;
                proc.wait_exit(GRACEFUL_EXIT_TIMEOUT).await;
                return DownloadExecutionOutcome::Paused;
            }
            _ = control.terminated() => {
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

        {
            let mut guard = self.active_rpcs.lock().unwrap_or_else(|e| e.into_inner());
            guard.insert(job.persisted.id, proc.rpc().clone());
        }
        let _rpc_guard = ActiveRpcGuard {
            map: Arc::clone(&self.active_rpcs),
            job_id: job.persisted.id,
        };

        let connections = if info.supports_resume { 8 } else { 1 };
        let options = json!({
            "dir": parent_dir.to_string_lossy().to_string(),
            "out": file_name,
            "continue": if info.supports_resume { "true" } else { "false" },
            "split": connections.to_string(),
            "max-connection-per-server": connections.to_string(),
            "min-split-size": "1M",
            "max-tries": "5",
            "retry-wait": "2",
            "connect-timeout": "20",
            "timeout": "60",
            "allow-overwrite": "true",
            "auto-file-renaming": "false",
        });

        let gid = match proc
            .rpc()
            .add_uri(&[info.final_url.to_string()], options)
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
        let mut last_snapshot: Option<Aria2Status> = None;

        let final_status: Aria2Status = loop {
            if control.is_cancelled() {
                let _ = proc.rpc().force_remove(&gid).await;
                let _ = proc.rpc().shutdown(true).await;
                proc.wait_exit(Duration::from_secs(2)).await;
                proc.kill().await;
                cleanup_partial_aria2_files(&dest, &control_file, &sidecar_file).await;
                return DownloadExecutionOutcome::Cancelled;
            }

            if control.is_terminating() {
                let _ = proc.rpc().pause(&gid).await;
                let _ = proc.rpc().shutdown(false).await;
                proc.wait_exit(GRACEFUL_EXIT_TIMEOUT).await;
                // Keep .aria2 control file, partial data, and sidecar for clean relaunch resume.
                return DownloadExecutionOutcome::Paused;
            }

            if control.is_paused() {
                let _ = proc.rpc().pause(&gid).await;
                let _ = proc.rpc().shutdown(false).await;
                proc.wait_exit(GRACEFUL_EXIT_TIMEOUT).await;

                let state_exists = tokio::fs::try_exists(&control_file).await.unwrap_or(false);
                let known_size = info
                    .size_bytes
                    .or_else(|| last_snapshot.as_ref().and_then(|s| s.total_length))
                    .or_else(|| {
                        job.persisted
                            .expected_size
                            .and_then(|v| u64::try_from(v).ok())
                    })
                    .unwrap_or(0);
                if !state_exists
                    && (last_snapshot.as_ref().is_some_and(|s| s.is_complete())
                        || known_size > 0)
                    && Self::verify_download_result(
                        job,
                        info.size_bytes,
                        last_snapshot.as_ref(),
                        false,
                    )
                    .await
                    .is_ok()
                {
                    let _ = tokio::fs::remove_file(&sidecar_file).await;
                    let final_len = tokio::fs::metadata(&dest)
                        .await
                        .map(|m| m.len())
                        .unwrap_or(known_size);
                    emit_final_progress(&dest, final_len, info.size_bytes, job, &on_progress);
                    return DownloadExecutionOutcome::Completed;
                }
                // Keep .aria2 control file and partial data so resume continues cleanly.
                return DownloadExecutionOutcome::Paused;
            }

            match proc.rpc().tell_status(&gid).await {
                Ok(status) => {
                    rpc_failures = 0;
                    last_snapshot = Some(status.clone());
                    emit_aria2_progress(&status, info.size_bytes, job, &on_progress);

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
                        if control.is_terminating() || control.is_paused() {
                            let _ = proc.rpc().shutdown(false).await;
                            proc.wait_exit(GRACEFUL_EXIT_TIMEOUT).await;
                            return DownloadExecutionOutcome::Paused;
                        }
                        let _ = proc.rpc().shutdown(true).await;
                        proc.kill().await;
                        return DownloadExecutionOutcome::Cancelled;
                    }
                }
                Err(e) => {
                    if control.is_terminating() || control.is_paused() {
                        proc.wait_exit(GRACEFUL_EXIT_TIMEOUT).await;
                        return DownloadExecutionOutcome::Paused;
                    }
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
                _ = control.terminated() => {}
            }
        };

        let _ = proc.rpc().shutdown(false).await;
        proc.wait_exit(GRACEFUL_EXIT_TIMEOUT).await;
        drop(_rpc_guard);

        if let Err(msg) =
            Self::verify_download_result(job, info.size_bytes, Some(&final_status), true).await
        {
            return DownloadExecutionOutcome::Failed(msg);
        }

        let _ = tokio::fs::remove_file(&sidecar_file).await;
        let final_len = tokio::fs::metadata(&dest)
            .await
            .map(|m| m.len())
            .unwrap_or(final_status.completed_length);
        let expected = info
            .size_bytes
            .or(final_status.total_length)
            .or_else(|| {
                job.persisted
                    .expected_size
                    .and_then(|v| u64::try_from(v).ok())
            });
        emit_final_progress(&dest, final_len, expected, job, &on_progress);

        DownloadExecutionOutcome::Completed
    }

    async fn cancel_queued(&self, job: &DownloadJob) {
        let dest = PathBuf::from(&job.persisted.local_path);
        let control_file = aria2_control_path(&dest);
        let sidecar_file = http_sidecar_path(&dest);
        cleanup_partial_aria2_files(&dest, &control_file, &sidecar_file).await;
        self.fallback_http.cancel_queued(job).await;
    }

    fn cleanup_removed_job(&self, job: &DownloadJob) {
        if matches!(job.persisted.status, DownloadStatus::Completed) {
            return;
        }
        let dest = PathBuf::from(&job.persisted.local_path);
        let control_file = aria2_control_path(&dest);
        let sidecar_file = http_sidecar_path(&dest);
        let sidecar_matches_or_missing = match std::fs::read(&sidecar_file)
            .ok()
            .and_then(|bytes| serde_json::from_slice::<PartialIdentitySidecar>(&bytes).ok())
        {
            Some(sidecar) => sidecar.identity == Self::partial_identity_for_job(job),
            None => true,
        };
        if !sidecar_matches_or_missing {
            self.fallback_http.cleanup_removed_job(job);
            return;
        }
        let had_control = control_file.exists();
        let _ = std::fs::remove_file(&control_file);
        if had_control {
            let _ = std::fs::remove_file(&dest);
            let _ = std::fs::remove_file(&sidecar_file);
        } else if !dest.exists()
            || std::fs::metadata(&dest)
                .ok()
                .is_some_and(|m| m.is_file() && m.len() == 0)
        {
            let _ = std::fs::remove_file(&sidecar_file);
        }
        self.fallback_http.cleanup_removed_job(job);
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct PartialIdentitySidecar {
    identity: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    origin_host: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    strong_etag: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    last_modified: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    expected_size: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    provider_object_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    provider_revision: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    sha256: Option<String>,
}

fn emit_aria2_progress(
    status: &Aria2Status,
    probed_size: Option<u64>,
    job: &DownloadJob,
    on_progress: &ProgressSink,
) {
    let total = status
        .total_length
        .or(probed_size)
        .map(|v| v as i64)
        .or(job.persisted.expected_size);
    let completed = status.completed_length as i64;
    let speed = status.download_speed;
    let eta = match (total, speed) {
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
        ..Default::default()
    });
}

fn emit_final_progress(
    dest: &Path,
    actual_len: u64,
    expected: Option<u64>,
    job: &DownloadJob,
    on_progress: &ProgressSink,
) {
    let total = expected
        .or_else(|| {
            job.persisted
                .expected_size
                .and_then(|v| u64::try_from(v).ok())
        })
        .or(Some(actual_len));
    on_progress(DownloadEngineProgress {
        bytes_downloaded: actual_len as i64,
        total_bytes: total.map(|v| v as i64),
        eta: Some(0.0),
        delivered_destination: Some(dest.to_path_buf()),
        delivered_is_directory: Some(false),
        ..Default::default()
    });
}

fn aria2_control_path(dest: &Path) -> PathBuf {
    let mut os = OsString::from(dest.as_os_str());
    os.push(".aria2");
    PathBuf::from(os)
}

fn http_sidecar_path(dest: &Path) -> PathBuf {
    let parent = dest.parent().unwrap_or_else(|| Path::new(""));
    match dest.file_name() {
        Some(name) => {
            let mut os = OsString::from(".");
            os.push(name);
            os.push(".downdone-http.json");
            parent.join(os)
        }
        None => {
            let mut os = OsString::from(dest.as_os_str());
            os.push(".downdone-http.json");
            PathBuf::from(os)
        }
    }
}

async fn read_http_sidecar(sidecar_path: &Path) -> Option<PartialIdentitySidecar> {
    let bytes = tokio::fs::read(sidecar_path).await.ok()?;
    serde_json::from_slice(&bytes).ok()
}

fn write_http_sidecar(sidecar: &PartialIdentitySidecar, sidecar_path: &Path) -> io::Result<()> {
    let parent = sidecar_path
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or_else(|| Path::new("."));
    std::fs::create_dir_all(parent)?;
    let bytes = serde_json::to_vec(sidecar)
        .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e.to_string()))?;
    let temp = parent.join(format!(".downdone-http-sidecar-{}.tmp", Uuid::new_v4()));

    let res = (|| -> io::Result<()> {
        let mut opts = std::fs::OpenOptions::new();
        opts.write(true).create_new(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            opts.mode(0o600);
        }
        let mut file = opts.open(&temp)?;
        file.write_all(&bytes)?;
        file.flush()?;
        file.sync_all()?;
        drop(file);
        replace_file(&temp, sidecar_path)?;
        Ok(())
    })();

    if res.is_err() {
        let _ = std::fs::remove_file(&temp);
    }
    res
}

async fn cleanup_partial_aria2_files(dest: &Path, control_file: &Path, sidecar_file: &Path) {
    let had_control = tokio::fs::try_exists(control_file).await.unwrap_or(false);
    let _ = tokio::fs::remove_file(control_file).await;
    if had_control {
        let _ = tokio::fs::remove_file(dest).await;
        let _ = tokio::fs::remove_file(sidecar_file).await;
    } else if !tokio::fs::try_exists(dest).await.unwrap_or(false)
        || tokio::fs::metadata(dest)
            .await
            .ok()
            .is_some_and(|m| m.is_file() && m.len() == 0)
    {
        let _ = tokio::fs::remove_file(sidecar_file).await;
    }
}

fn hex_lower(bytes: &[u8]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(bytes.len() * 2);
    for &b in bytes {
        out.push(HEX[(b >> 4) as usize] as char);
        out.push(HEX[(b & 0x0F) as usize] as char);
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::AsyncWriteExt;
    use tokio::net::TcpListener;

    #[tokio::test]
    async fn prepare_for_termination_sends_graceful_shutdown_to_active_rpcs() {
        let server = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = server.local_addr().unwrap().port();
        let received_method = Arc::new(Mutex::new(None::<String>));
        let received_clone = Arc::clone(&received_method);

        let srv_handle = tokio::spawn(async move {
            if let Ok((mut s, _)) = server.accept().await {
                let mut raw = Vec::with_capacity(4096);
                let mut tmp = [0u8; 1024];
                let mut expected_total: Option<usize> = None;
                loop {
                    let n = s.read(&mut tmp).await.unwrap_or(0);
                    if n == 0 {
                        break;
                    }
                    raw.extend_from_slice(&tmp[..n]);
                    if expected_total.is_none() {
                        if let Some(pos) = raw.windows(4).position(|w| w == b"\r\n\r\n") {
                            let header_end = pos + 4;
                            let headers = String::from_utf8_lossy(&raw[..header_end]);
                            let content_len = headers
                                .lines()
                                .find_map(|line| {
                                    let (k, v) = line.split_once(':')?;
                                    if k.trim().eq_ignore_ascii_case("content-length") {
                                        v.trim().parse::<usize>().ok()
                                    } else {
                                        None
                                    }
                                })
                                .unwrap_or(0);
                            expected_total = Some(header_end + content_len);
                        }
                    }
                    if let Some(total) = expected_total {
                        if raw.len() >= total {
                            break;
                        }
                    }
                }
                let text = String::from_utf8_lossy(&raw);
                let body = text.split("\r\n\r\n").nth(1).unwrap_or("{}");
                let req: serde_json::Value = serde_json::from_str(body).unwrap_or_default();
                let id = req.get("id").cloned().unwrap_or(json!("1"));
                let method = req
                    .get("method")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .to_string();
                *received_clone.lock().unwrap() = Some(method);
                let resp_body = json!({"id": id, "jsonrpc": "2.0", "result": "OK"}).to_string();
                let resp = format!(
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{resp_body}",
                    resp_body.len()
                );
                let _ = s.write_all(resp.as_bytes()).await;
            }
        });

        let rpc = Aria2RpcClient::connect(port, "termsecret".to_string()).unwrap();
        let engine = Aria2DownloadEngine::new(Arc::new(|| None));
        {
            let mut guard = engine.active_rpcs.lock().unwrap();
            guard.insert(Uuid::new_v4(), rpc);
        }

        engine.prepare_for_termination().await;
        let _ = srv_handle.await;

        assert_eq!(
            received_method.lock().unwrap().as_deref(),
            Some("aria2.shutdown")
        );
    }
}
