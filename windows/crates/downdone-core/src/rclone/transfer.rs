use super::{
    error::{
        extract_json_log_error, sanitized_error_message, JsonLogLineBuffer, RcloneError,
        RcloneStatsSnapshot,
    },
    rc::{RcloneRCClient, RcloneRCEndpoint},
    service::{run_process, RcloneService},
};
use crate::{
    cloud::account_manager::is_authorization_failure,
    downloads::engine::JobControl,
    http::{aria2_rpc::Aria2RpcClient, safe_proxy::generate_hex_token},
    platform::{ProcessOutputHandler, ProcessStream},
};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    collections::HashMap,
    ffi::OsString,
    fs::{self, OpenOptions},
    io::Write,
    net::TcpListener,
    path::{Path, PathBuf},
    process::Stdio,
    sync::{Arc, Mutex, OnceLock},
    time::{Duration, Instant},
};
use tokio::{
    io::AsyncReadExt,
    net::TcpStream,
    process::{Child, Command},
};
use url::Url;
use uuid::Uuid;

pub const RCLONE_PARTIAL_SUFFIX: &str = ".downdone.part";
pub const RCLONE_HTTP_MIN_RESUME_BYTES: u64 = 1024 * 1024;
pub const RCLONE_HTTP_SIDECAR_SUFFIX: &str = ".downdone-rclone-http.json";

const SERVE_READY_TIMEOUT: Duration = Duration::from_secs(15);
const ARIA2_RPC_READY_TIMEOUT: Duration = Duration::from_secs(10);
const ARIA2_POLL_INTERVAL: Duration = Duration::from_millis(400);
const GRACEFUL_STOP_TIMEOUT: Duration = Duration::from_secs(5);
const TERMINATION_STOP_TIMEOUT: Duration = Duration::from_millis(1200);
const MAX_CONSECUTIVE_RPC_FAILURES: u32 = 10;
const MAX_SERVE_STDERR_BYTES: usize = 256 * 1024;

#[cfg(windows)]
const CREATE_NO_WINDOW: u32 = 0x0800_0000;

static ACTIVE_HTTP_RPCS: OnceLock<Mutex<HashMap<(String, Uuid), Arc<Aria2RpcClient>>>> =
    OnceLock::new();

fn active_http_rpcs() -> &'static Mutex<HashMap<(String, Uuid), Arc<Aria2RpcClient>>> {
    ACTIVE_HTTP_RPCS.get_or_init(|| Mutex::new(HashMap::new()))
}

struct ActiveRpcGuard {
    key: (String, Uuid),
}

impl ActiveRpcGuard {
    fn register(session_name: String, job_id: Uuid, rpc: Arc<Aria2RpcClient>) -> Self {
        let key = (session_name, job_id);
        active_http_rpcs()
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(key.clone(), rpc);
        Self { key }
    }
}

impl Drop for ActiveRpcGuard {
    fn drop(&mut self) {
        active_http_rpcs()
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(&self.key);
    }
}

pub(crate) async fn prepare_rclone_http_for_termination(session_name: &str) {
    let clients: Vec<Arc<Aria2RpcClient>> = active_http_rpcs()
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .iter()
        .filter(|((name, _), _)| name == session_name)
        .map(|(_, rpc)| rpc.clone())
        .collect();
    if clients.is_empty() {
        return;
    }
    let _ = tokio::time::timeout(TERMINATION_STOP_TIMEOUT, async move {
        let handles: Vec<_> = clients
            .into_iter()
            .map(|rpc| {
                tokio::spawn(async move {
                    let _ = rpc.shutdown(false).await;
                })
            })
            .collect();
        for handle in handles {
            let _ = handle.await;
        }
    })
    .await;
}

#[derive(Debug, Clone)]
pub struct RcloneDownloadSpec {
    pub source_spec: String,
    pub dest_path: PathBuf,
    pub is_directory: bool,
    pub allow_overwrite: bool,
    pub expected_size: Option<u64>,
}

pub type ProgressCallback = Arc<dyn Fn(RcloneStatsSnapshot) + Send + Sync>;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RcloneTransferOutcome {
    Completed,
    Paused,
    Terminating,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct RcloneHttpSidecar {
    pub identity: String,
    pub source_spec: String,
    pub expected_size: Option<u64>,
}

pub fn build_download_args(
    source_spec: &str,
    dest_path: &Path,
    is_directory: bool,
    config_path: Option<&Path>,
    rc_addr: Option<&str>,
) -> Vec<String> {
    let mut args = vec![
        if is_directory { "copy" } else { "copyto" }.to_string(),
        source_spec.into(),
        dest_path.to_string_lossy().into_owned(),
    ];
    if is_directory {
        args.push("--create-empty-src-dirs".into());
    }
    args.extend(
        [
            "--partial-suffix",
            RCLONE_PARTIAL_SUFFIX,
            "--multi-thread-streams",
            "8",
            "--multi-thread-cutoff",
            "100M",
            "--retries",
            "10",
            "--retries-sleep",
            "5s",
            "--low-level-retries",
            "20",
            "--stats",
            "1s",
            "--stats-one-line=false",
            "--use-json-log",
            "-v",
        ]
        .into_iter()
        .map(str::to_string),
    );
    if let Some(p) = config_path {
        args.extend(["--config".into(), p.to_string_lossy().into_owned()]);
    }
    if let Some(addr) = rc_addr {
        args.extend(["--rc".into(), "--rc-addr".into(), addr.into()]);
    }
    args
}

/// Upload specification. Sources are always local paths; destinations are
/// validated `REMOTE:path` specs. No option in this builder can sync, move, or
/// delete data.
#[derive(Debug, Clone)]
pub struct RcloneUploadSpec {
    pub local_source: PathBuf,
    pub destination_spec: String,
    pub is_directory: bool,
    pub allow_overwrite: bool,
    pub expected_size: Option<u64>,
}

/// Upload arguments. `copyto`/`copy` copy the local item into the remote
/// destination. `--ignore-existing` protects conflicts unless replacement was
/// explicitly confirmed, including races with files that appear meanwhile.
pub fn build_upload_args(
    local_source: &Path,
    destination_spec: &str,
    is_directory: bool,
    allow_overwrite: bool,
    config_path: Option<&Path>,
    rc_addr: Option<&str>,
) -> Vec<String> {
    let mut args = vec![
        if is_directory { "copy" } else { "copyto" }.to_string(),
        local_source.to_string_lossy().into_owned(),
        destination_spec.to_string(),
    ];
    if is_directory {
        args.push("--create-empty-src-dirs".into());
    }
    if !allow_overwrite {
        args.push("--ignore-existing".into());
    }
    args.extend(
        [
            "--transfers",
            "4",
            "--checkers",
            "8",
            "--retries",
            "3",
            "--retries-sleep",
            "5s",
            "--low-level-retries",
            "20",
            "--stats",
            "1s",
            "--stats-one-line=false",
            "--use-json-log",
            "-v",
        ]
        .into_iter()
        .map(str::to_string),
    );
    if let Some(p) = config_path {
        args.extend(["--config".into(), p.to_string_lossy().into_owned()]);
    }
    if let Some(addr) = rc_addr {
        args.extend(["--rc".into(), "--rc-addr".into(), addr.into()]);
    }
    args
}

pub fn build_serve_http_args(
    serve_root: &str,
    addr: &str,
    files_from_raw: &Path,
    config_path: Option<&Path>,
) -> Vec<String> {
    let mut args = vec![
        "serve".to_string(),
        "http".to_string(),
        serve_root.to_string(),
        "--addr".to_string(),
        addr.to_string(),
        "--read-only".to_string(),
        "--no-modtime".to_string(),
        "--files-from-raw".to_string(),
        files_from_raw.to_string_lossy().into_owned(),
    ];
    if let Some(p) = config_path {
        args.extend(["--config".into(), p.to_string_lossy().into_owned()]);
    }
    args
}

pub fn build_rclone_http_aria2_conf(
    rpc_port: u16,
    rpc_secret: &str,
    http_user: &str,
    http_pass: &str,
) -> String {
    let clean = |s: &str| s.replace(['\r', '\n', '\0'], "");
    format!(
        "enable-rpc=true\n\
         rpc-listen-all=false\n\
         rpc-listen-port={rpc_port}\n\
         rpc-secret={}\n\
         rpc-allow-origin-all=false\n\
         http-user={}\n\
         http-passwd={}\n\
         no-proxy=127.0.0.1\n\
         continue=true\n\
         split=8\n\
         min-split-size=1M\n\
         max-connection-per-server=8\n\
         auto-save-interval=60\n\
         file-allocation=none\n\
         allow-overwrite=true\n\
         auto-file-renaming=false\n\
         http-accept-gzip=false\n\
         summary-interval=0\n\
         console-log-level=warn\n\
         quiet=true\n\
         show-console-readout=false\n",
        clean(rpc_secret),
        clean(http_user),
        clean(http_pass),
    )
}

pub fn build_rclone_http_aria2_args(conf_path: &Path) -> Vec<String> {
    vec![
        format!("--conf-path={}", conf_path.display()),
        "--continue=true".to_string(),
        "--split=8".to_string(),
        "--auto-save-interval=60".to_string(),
        "--file-allocation=none".to_string(),
        format!("--stop-with-process={}", std::process::id()),
    ]
}

pub fn split_remote_source(source_spec: &str) -> Option<(String, String)> {
    let trimmed = source_spec.trim();
    if trimmed.is_empty() || trimmed.starts_with('/') || trimmed.starts_with('\\') {
        return None;
    }
    let bytes = trimmed.as_bytes();
    if bytes.len() >= 3
        && bytes[0].is_ascii_alphabetic()
        && bytes[1] == b':'
        && (bytes[2] == b'/' || bytes[2] == b'\\')
    {
        return None;
    }
    let (remote, rel_raw) = trimmed.split_once(':')?;
    let remote = remote.trim();
    if remote.is_empty() || remote.contains(['/', '\\', '\r', '\n', '\0']) {
        return None;
    }
    let rel = rel_raw.trim_matches('/');
    if rel.is_empty()
        || rel.contains(['\r', '\n', '\0', '\\'])
        || rel
            .split('/')
            .any(|seg| seg.is_empty() || seg == "." || seg == "..")
    {
        return None;
    }
    let (parent, name) = match rel.rsplit_once('/') {
        Some((p, n)) => (p.trim_matches('/'), n),
        None => ("", rel),
    };
    if name.is_empty() || name == "." || name == ".." {
        return None;
    }
    let serve_root = if parent.is_empty() {
        format!("{remote}:")
    } else {
        format!("{remote}:{parent}")
    };
    Some((serve_root, name.to_string()))
}

pub fn aria2_state_path(dest: &Path) -> PathBuf {
    let mut os = OsString::from(dest.as_os_str());
    os.push(".aria2");
    PathBuf::from(os)
}

pub fn rclone_http_sidecar_path(dest: &Path) -> PathBuf {
    let parent = parent_dir(dest);
    let name = dest
        .file_name()
        .and_then(|n| n.to_str())
        .filter(|s| !s.is_empty())
        .unwrap_or("download");
    parent.join(format!(".{name}{RCLONE_HTTP_SIDECAR_SUFFIX}"))
}

pub fn rclone_http_identity(source_spec: &str, expected_size: Option<u64>) -> String {
    let mut hasher = Sha256::new();
    hasher.update(source_spec.as_bytes());
    hasher.update(b"|");
    if let Some(size) = expected_size {
        hasher.update(size.to_string().as_bytes());
    } else {
        hasher.update(b"unknown");
    }
    hasher
        .finalize()
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect()
}

pub fn verify_downloaded_file(
    dest_path: &Path,
    is_directory: bool,
    expected_size: Option<u64>,
) -> Result<(), RcloneError> {
    if is_directory {
        return Ok(());
    }
    let meta = fs::symlink_metadata(dest_path).map_err(|_| {
        RcloneError::InvalidOutput(
            "downloaded file verification failed: destination file not found".into(),
        )
    })?;
    if meta.file_type().is_symlink() || !meta.is_file() {
        return Err(RcloneError::InvalidOutput(
            "downloaded file verification failed: destination is not a regular file".into(),
        ));
    }
    if let Some(expected) = expected_size.filter(|&v| v > 0) {
        let actual = meta.len();
        if actual != expected {
            return Err(RcloneError::InvalidOutput(format!(
                "downloaded file size mismatch: expected {expected} bytes, got {actual}"
            )));
        }
    }
    Ok(())
}

pub fn cleanup_orphaned_partials(dest_path: &Path, is_directory: bool) {
    if is_directory {
        return;
    }
    let Some(file_name) = dest_path.file_name().and_then(|n| n.to_str()) else {
        return;
    };
    if file_name.is_empty() {
        return;
    }
    let parent = parent_dir(dest_path);
    let Ok(entries) = fs::read_dir(parent) else {
        return;
    };
    let prefix = format!("{file_name}.");
    for entry in entries.flatten() {
        let path = entry.path();
        let Some(name) = path.file_name().and_then(|n| n.to_str()) else {
            continue;
        };
        if name.starts_with(&prefix) && name.ends_with(RCLONE_PARTIAL_SUFFIX) {
            if let Ok(meta) = fs::symlink_metadata(&path) {
                if !meta.file_type().is_symlink() && meta.is_file() {
                    let _ = fs::remove_file(&path);
                }
            }
        }
    }
}

pub fn cleanup_rclone_http_partial_files(dest_path: &Path) {
    let aria2_path = aria2_state_path(dest_path);
    let sidecar_path = rclone_http_sidecar_path(dest_path);
    let had_control = fs::symlink_metadata(&aria2_path).is_ok();
    let _ = fs::remove_file(&aria2_path);
    let _ = fs::remove_file(&sidecar_path);
    if had_control {
        if let Ok(meta) = fs::symlink_metadata(dest_path) {
            if !meta.file_type().is_symlink() && meta.is_file() {
                let _ = fs::remove_file(dest_path);
            }
        }
    }
}

fn parent_dir(path: &Path) -> &Path {
    path.parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or_else(|| Path::new("."))
}

struct Poller(tokio::task::JoinHandle<()>);
impl Drop for Poller {
    fn drop(&mut self) {
        self.0.abort();
    }
}

struct TaskAbortGuard(Option<tokio::task::JoinHandle<()>>);
impl TaskAbortGuard {
    fn new(handle: tokio::task::JoinHandle<()>) -> Self {
        Self(Some(handle))
    }
    async fn finish(&mut self, timeout: Duration) {
        if let Some(handle) = self.0.take() {
            let _ = tokio::time::timeout(timeout, handle).await;
        }
    }
    fn abort_now(&mut self) {
        if let Some(handle) = self.0.take() {
            handle.abort();
        }
    }
}
impl Drop for TaskAbortGuard {
    fn drop(&mut self) {
        if let Some(handle) = self.0.take() {
            handle.abort();
        }
    }
}

struct ChildGuard(Option<Child>);
impl ChildGuard {
    fn new(child: Child) -> Self {
        Self(Some(child))
    }
    fn try_wait(&mut self) -> Option<std::process::ExitStatus> {
        let status = self.0.as_mut().and_then(|c| c.try_wait().ok()).flatten();
        if status.is_some() {
            self.0 = None;
        }
        status
    }
    async fn stop_gracefully(&mut self, timeout: Duration) {
        if let Some(ref mut child) = self.0 {
            if tokio::time::timeout(timeout, child.wait()).await.is_err() {
                let _ = child.kill().await;
                let _ = child.wait().await;
            }
            self.0 = None;
        }
    }
    async fn kill_and_wait(&mut self) {
        if let Some(ref mut child) = self.0 {
            let _ = child.kill().await;
            let _ = tokio::time::timeout(Duration::from_secs(2), child.wait()).await;
            self.0 = None;
        }
    }
}
impl Drop for ChildGuard {
    fn drop(&mut self) {
        if let Some(ref mut child) = self.0 {
            let _ = child.start_kill();
        }
    }
}

pub struct RcloneTransferRunner<'a> {
    pub service: RcloneService<'a>,
}
impl RcloneTransferRunner<'_> {
    pub async fn execute(
        &self,
        spec: &RcloneDownloadSpec,
        progress: ProgressCallback,
    ) -> Result<(), RcloneError> {
        execute_rclone_transfer(&self.service, spec, progress).await
    }
}

pub async fn execute_rclone_transfer(
    service: &RcloneService<'_>,
    spec: &RcloneDownloadSpec,
    progress: ProgressCallback,
) -> Result<(), RcloneError> {
    execute_rclone_transfer_with_control(service, spec, false, None, progress)
        .await
        .map(|_| ())
}

pub async fn execute_rclone_transfer_with_control(
    service: &RcloneService<'_>,
    spec: &RcloneDownloadSpec,
    can_resume_directory: bool,
    control: Option<&JobControl>,
    progress: ProgressCallback,
) -> Result<RcloneTransferOutcome, RcloneError> {
    if control.is_some_and(JobControl::is_cancelled) {
        return Err(RcloneError::Cancelled);
    }
    if control.is_some_and(JobControl::is_terminating) {
        return Ok(RcloneTransferOutcome::Terminating);
    }
    if control.is_some_and(JobControl::is_paused) {
        if spec.is_directory {
            return Ok(RcloneTransferOutcome::Paused);
        }
    }

    let dest_meta = fs::symlink_metadata(&spec.dest_path);
    let dest_exists = dest_meta.is_ok();
    if !spec.is_directory && dest_meta.as_ref().is_ok_and(|m| m.file_type().is_symlink()) {
        return Err(RcloneError::InvalidOutput(
            "destination path is a symlink".into(),
        ));
    }
    let dest_is_dir = dest_meta
        .as_ref()
        .is_ok_and(|m| !m.file_type().is_symlink() && m.is_dir());
    let allow_existing_dir = spec.is_directory && dest_is_dir && can_resume_directory;
    if dest_exists && !spec.allow_overwrite && !allow_existing_dir {
        return Err(RcloneError::DestinationExists(spec.dest_path.clone()));
    }

    let parent = parent_dir(&spec.dest_path);
    if !parent.is_dir() {
        return Err(RcloneError::MissingParentDirectory(parent.to_owned()));
    }

    cleanup_orphaned_partials(&spec.dest_path, spec.is_directory);

    let result = service
        .run_configured(|config| {
            let progress = progress.clone();
            async move {
                if control.is_some_and(JobControl::is_cancelled) {
                    return Err(RcloneError::Cancelled);
                }
                if control.is_some_and(JobControl::is_terminating) {
                    return Ok(RcloneTransferOutcome::Terminating);
                }
                if spec.is_directory && control.is_some_and(JobControl::is_paused) {
                    return Ok(RcloneTransferOutcome::Paused);
                }
                cleanup_orphaned_partials(&spec.dest_path, spec.is_directory);

                let endpoint = RcloneRCEndpoint::allocate()
                    .map_err(|e| RcloneError::LaunchFailed(e.to_string()))?;
                let client = RcloneRCClient::new(endpoint.clone());
                let callback = progress.clone();
                let poller = Poller(tokio::spawn(async move {
                    loop {
                        if let Some(stats) = client.fetch_stats().await {
                            callback(stats);
                        }
                        tokio::time::sleep(Duration::from_secs(1)).await;
                    }
                }));
                let buffer = Arc::new(Mutex::new(JsonLogLineBuffer::new()));
                let shared = buffer.clone();
                let cb = progress.clone();
                let handler: ProcessOutputHandler = Arc::new(move |stream, bytes| {
                    if stream == ProcessStream::Stderr {
                        let stats = shared.lock().unwrap_or_else(|e| e.into_inner()).push(bytes);
                        for s in stats {
                            cb(s);
                        }
                    }
                });
                let args = build_download_args(
                    &spec.source_spec,
                    &spec.dest_path,
                    spec.is_directory,
                    config.as_deref(),
                    Some(&endpoint.addr()),
                );
                let env = endpoint.env_vars();

                enum ProcessBranch {
                    Finished(Result<crate::platform::ProcessResult, RcloneError>),
                    Cancelled,
                    Paused,
                    Terminating,
                }

                let branch = if let Some(ctrl) = control {
                    tokio::select! {
                        biased;
                        _ = ctrl.cancelled() => ProcessBranch::Cancelled,
                        _ = ctrl.terminated() => ProcessBranch::Terminating,
                        _ = ctrl.paused(), if spec.is_directory => ProcessBranch::Paused,
                        res = run_process(
                            service.runner,
                            service.rclone_path,
                            &args,
                            86400,
                            Some(&env),
                            Some(handler),
                        ) => ProcessBranch::Finished(res),
                    }
                } else {
                    ProcessBranch::Finished(
                        run_process(
                            service.runner,
                            service.rclone_path,
                            &args,
                            86400,
                            Some(&env),
                            Some(handler),
                        )
                        .await,
                    )
                };

                drop(poller);
                let stats = buffer.lock().unwrap_or_else(|e| e.into_inner()).flush();
                for s in stats {
                    progress(s);
                }

                match branch {
                    ProcessBranch::Cancelled => Err(RcloneError::Cancelled),
                    ProcessBranch::Terminating => Ok(RcloneTransferOutcome::Terminating),
                    ProcessBranch::Paused => Ok(RcloneTransferOutcome::Paused),
                    ProcessBranch::Finished(res) => {
                        res?;
                        verify_downloaded_file(
                            &spec.dest_path,
                            spec.is_directory,
                            spec.expected_size,
                        )?;
                        Ok(RcloneTransferOutcome::Completed)
                    }
                }
            }
        })
        .await;

    if result.is_err() {
        cleanup_orphaned_partials(&spec.dest_path, spec.is_directory);
    }
    result
}

pub async fn execute_rclone_upload_with_control(
    service: &RcloneService<'_>,
    spec: &RcloneUploadSpec,
    control: &JobControl,
    progress: ProgressCallback,
) -> Result<RcloneTransferOutcome, RcloneError> {
    if control.is_cancelled() {
        return Err(RcloneError::Cancelled);
    }
    if control.is_terminating() {
        return Ok(RcloneTransferOutcome::Terminating);
    }
    if spec.local_source.as_os_str().is_empty() || spec.destination_spec.trim().is_empty() {
        return Err(RcloneError::InvalidOutput(
            "upload source or destination is empty".into(),
        ));
    }
    if spec.is_directory {
        let metadata = fs::symlink_metadata(&spec.local_source)
            .map_err(|_| RcloneError::InvalidOutput("upload source is unavailable".into()))?;
        if metadata.file_type().is_symlink() || !metadata.is_dir() {
            return Err(RcloneError::InvalidOutput(
                "upload source is not a regular directory".into(),
            ));
        }
    } else {
        let metadata = fs::symlink_metadata(&spec.local_source)
            .map_err(|_| RcloneError::InvalidOutput("upload source is unavailable".into()))?;
        if metadata.file_type().is_symlink() || !metadata.is_file() {
            return Err(RcloneError::InvalidOutput(
                "upload source is not a regular file".into(),
            ));
        }
    }

    let result = service
        .run_configured(|config| {
            let progress = progress.clone();
            async move {
                if control.is_cancelled() {
                    return Err(RcloneError::Cancelled);
                }
                if control.is_terminating() {
                    return Ok(RcloneTransferOutcome::Terminating);
                }
                let endpoint = RcloneRCEndpoint::allocate()
                    .map_err(|e| RcloneError::LaunchFailed(e.to_string()))?;
                let client = RcloneRCClient::new(endpoint.clone());
                let callback = progress.clone();
                let poller = Poller(tokio::spawn(async move {
                    loop {
                        if let Some(stats) = client.fetch_stats().await {
                            callback(stats);
                        }
                        tokio::time::sleep(Duration::from_secs(1)).await;
                    }
                }));
                let buffer = Arc::new(Mutex::new(JsonLogLineBuffer::new()));
                let shared = buffer.clone();
                let cb = progress.clone();
                let handler: ProcessOutputHandler = Arc::new(move |stream, bytes| {
                    if stream == ProcessStream::Stderr {
                        let stats = shared.lock().unwrap_or_else(|e| e.into_inner()).push(bytes);
                        for s in stats {
                            cb(s);
                        }
                    }
                });
                let args = build_upload_args(
                    &spec.local_source,
                    &spec.destination_spec,
                    spec.is_directory,
                    spec.allow_overwrite,
                    config.as_deref(),
                    Some(&endpoint.addr()),
                );
                let env = endpoint.env_vars();
                let branch = tokio::select! {
                    biased;
                    _ = control.cancelled() => None,
                    _ = control.terminated() => Some(Ok(RcloneTransferOutcome::Terminating)),
                    res = run_process(
                        service.runner,
                        service.rclone_path,
                        &args,
                        86400,
                        Some(&env),
                        Some(handler),
                    ) => Some(res.map(|_| RcloneTransferOutcome::Completed)),
                };
                drop(poller);
                let stats = buffer.lock().unwrap_or_else(|e| e.into_inner()).flush();
                for s in stats {
                    progress(s);
                }
                match branch {
                    None => Err(RcloneError::Cancelled),
                    Some(result) => result,
                }
            }
        })
        .await;

    match result {
        Ok(outcome) => Ok(outcome),
        Err(error) => {
            let text = error.to_string();
            if crate::downloads::upload::is_upload_permission_message(&text) {
                Err(RcloneError::UploadPermissionDenied)
            } else {
                Err(error)
            }
        }
    }
}

pub async fn execute_rclone_http_aria2_transfer(
    service: &RcloneService<'_>,
    aria2_path: &Path,
    job_id: Uuid,
    spec: &RcloneDownloadSpec,
    control: &JobControl,
    progress: ProgressCallback,
) -> Result<RcloneTransferOutcome, RcloneError> {
    if control.is_cancelled() {
        return Err(RcloneError::Cancelled);
    }
    if control.is_terminating() {
        return Ok(RcloneTransferOutcome::Terminating);
    }
    if control.is_paused() {
        return Ok(RcloneTransferOutcome::Paused);
    }
    if spec.is_directory {
        return Err(RcloneError::LaunchFailed(
            "HTTP serve resume requires a single file".into(),
        ));
    }
    let Some((serve_root, remote_file_name)) = split_remote_source(&spec.source_spec) else {
        return Err(RcloneError::LaunchFailed(
            "rclone source does not identify a remote file".into(),
        ));
    };

    prepare_rclone_http_destination(
        &spec.dest_path,
        &spec.source_spec,
        spec.expected_size,
        spec.allow_overwrite,
    )?;

    let sidecar_path = rclone_http_sidecar_path(&spec.dest_path);
    let aria2_state = aria2_state_path(&spec.dest_path);
    let parent = parent_dir(&spec.dest_path).to_path_buf();
    let dest_file_name = spec
        .dest_path
        .file_name()
        .and_then(|n| n.to_str())
        .filter(|s| !s.is_empty())
        .ok_or_else(|| {
            RcloneError::LaunchFailed("destination path is missing file name".into())
        })?
        .to_string();

    let serve_root_ref = &serve_root;
    let remote_file_ref = &remote_file_name;
    let parent_ref = &parent;
    let dest_name_ref = &dest_file_name;
    let sidecar_ref = &sidecar_path;
    let aria2_state_ref = &aria2_state;
    let session_name = service.session.current_session_name.clone();

    service
        .run_configured(|config| {
            let progress = progress.clone();
            let session_name = session_name.clone();
            async move {
                if control.is_cancelled() {
                    cleanup_rclone_http_partial_files(&spec.dest_path);
                    return Err(RcloneError::Cancelled);
                }
                if control.is_terminating() {
                    return Ok(RcloneTransferOutcome::Terminating);
                }
                if control.is_paused() {
                    return Ok(RcloneTransferOutcome::Paused);
                }

                let workspace = tempfile::Builder::new()
                    .prefix("dd-rclone-http-")
                    .tempdir_in(&service.session.session_dir)
                    .or_else(|_| tempfile::tempdir())
                    .map_err(|e| {
                        RcloneError::LaunchFailed(format!("failed to create temp workspace: {e}"))
                    })?;

                let files_from_path = workspace.path().join("files.raw");
                write_private_bytes(
                    &files_from_path,
                    format!("{remote_file_ref}\n").as_bytes(),
                )
                .map_err(|e| {
                    RcloneError::LaunchFailed(format!("failed to write files-from-raw: {e}"))
                })?;

                let serve_port = allocate_loopback_port()
                    .map_err(|e| RcloneError::LaunchFailed(e.to_string()))?;
                let rpc_port = allocate_loopback_port()
                    .map_err(|e| RcloneError::LaunchFailed(e.to_string()))?;

                let rclone_user = format!("dd-{}", Uuid::new_v4().simple());
                let rclone_pass = generate_hex_token(32);
                let rpc_secret = generate_hex_token(32);

                let conf_path = workspace.path().join("aria2.conf");
                let conf_body = build_rclone_http_aria2_conf(
                    rpc_port,
                    &rpc_secret,
                    &rclone_user,
                    &rclone_pass,
                );
                write_private_bytes(&conf_path, conf_body.as_bytes()).map_err(|e| {
                    RcloneError::LaunchFailed(format!("failed to write aria2.conf: {e}"))
                })?;

                let serve_addr = format!("127.0.0.1:{serve_port}");
                let serve_args = build_serve_http_args(
                    serve_root_ref,
                    &serve_addr,
                    &files_from_path,
                    config.as_deref(),
                );
                let mut serve_cmd = Command::new(service.rclone_path);
                serve_cmd
                    .args(&serve_args)
                    .env("RCLONE_USER", &rclone_user)
                    .env("RCLONE_PASS", &rclone_pass)
                    .stdin(Stdio::null())
                    .stdout(Stdio::null())
                    .stderr(Stdio::piped())
                    .kill_on_drop(true);
                #[cfg(windows)]
                {
                    serve_cmd.creation_flags(CREATE_NO_WINDOW);
                }

                let mut serve_child_raw = serve_cmd.spawn().map_err(|e| {
                    if e.kind() == std::io::ErrorKind::NotFound {
                        RcloneError::NotFound
                    } else {
                        RcloneError::LaunchFailed(format!("failed to spawn rclone serve http: {e}"))
                    }
                })?;

                let serve_stderr_buf: Arc<Mutex<Vec<u8>>> = Arc::new(Mutex::new(Vec::new()));
                let stderr_pipe = serve_child_raw.stderr.take();
                let stderr_buf_reader = serve_stderr_buf.clone();
                let mut stderr_task = TaskAbortGuard::new(tokio::spawn(async move {
                    if let Some(mut pipe) = stderr_pipe {
                        let mut buf = [0u8; 4096];
                        loop {
                            match pipe.read(&mut buf).await {
                                Ok(0) | Err(_) => break,
                                Ok(n) => {
                                    let mut guard =
                                        stderr_buf_reader.lock().unwrap_or_else(|e| e.into_inner());
                                    if guard.len() < MAX_SERVE_STDERR_BYTES {
                                        let keep = n.min(MAX_SERVE_STDERR_BYTES - guard.len());
                                        guard.extend_from_slice(&buf[..keep]);
                                    }
                                }
                            }
                        }
                    }
                }));

                let mut serve_child = ChildGuard::new(serve_child_raw);

                // Wait for loopback `rclone serve http` port readiness.
                let serve_deadline = Instant::now() + SERVE_READY_TIMEOUT;
                loop {
                    if control.is_cancelled() {
                        serve_child.kill_and_wait().await;
                        stderr_task.abort_now();
                        cleanup_rclone_http_partial_files(&spec.dest_path);
                        return Err(RcloneError::Cancelled);
                    }
                    if control.is_terminating() {
                        serve_child.kill_and_wait().await;
                        stderr_task.abort_now();
                        return Ok(RcloneTransferOutcome::Terminating);
                    }
                    if control.is_paused() {
                        serve_child.kill_and_wait().await;
                        stderr_task.abort_now();
                        return Ok(RcloneTransferOutcome::Paused);
                    }

                    if let Some(status) = serve_child.try_wait() {
                        stderr_task.finish(Duration::from_millis(250)).await;
                        let raw_err = String::from_utf8_lossy(
                            &serve_stderr_buf.lock().unwrap_or_else(|e| e.into_inner()),
                        )
                        .into_owned();
                        let msg = extract_json_log_error(&raw_err);
                        let code = status.code().unwrap_or(-1);
                        return Err(RcloneError::CommandFailed {
                            message: if msg.is_empty() {
                                format!("rclone serve http exited unexpectedly (code {code})")
                            } else {
                                msg
                            },
                            exit_code: code,
                        });
                    }

                    if tokio::time::timeout(
                        Duration::from_millis(250),
                        TcpStream::connect(("127.0.0.1", serve_port)),
                    )
                    .await
                    .is_ok_and(|res| res.is_ok())
                    {
                        break;
                    }

                    if Instant::now() >= serve_deadline {
                        serve_child.kill_and_wait().await;
                        stderr_task.finish(Duration::from_millis(250)).await;
                        let raw_err = String::from_utf8_lossy(
                            &serve_stderr_buf.lock().unwrap_or_else(|e| e.into_inner()),
                        )
                        .into_owned();
                        let msg = sanitized_error_message(&raw_err);
                        return Err(RcloneError::LaunchFailed(if msg.is_empty() {
                            "rclone serve http timed out waiting for loopback port".into()
                        } else {
                            msg
                        }));
                    }

                    tokio::select! {
                        _ = tokio::time::sleep(Duration::from_millis(75)) => {}
                        _ = control.cancelled() => {}
                        _ = control.paused() => {}
                        _ = control.terminated() => {}
                    }
                }

                // Spawn aria2c configured via private `aria2.conf`.
                let aria2_args = build_rclone_http_aria2_args(&conf_path);
                let mut aria2_cmd = Command::new(aria2_path);
                aria2_cmd
                    .args(&aria2_args)
                    .env("NO_PROXY", "127.0.0.1")
                    .env("no_proxy", "127.0.0.1")
                    .stdin(Stdio::null())
                    .stdout(Stdio::null())
                    .stderr(Stdio::null())
                    .kill_on_drop(true);
                #[cfg(windows)]
                {
                    aria2_cmd.creation_flags(CREATE_NO_WINDOW);
                }

                let mut aria2_child = match aria2_cmd.spawn() {
                    Ok(c) => ChildGuard::new(c),
                    Err(e) => {
                        serve_child.kill_and_wait().await;
                        stderr_task.abort_now();
                        return Err(RcloneError::LaunchFailed(format!(
                            "failed to spawn aria2c: {e}"
                        )));
                    }
                };

                let rpc = match Aria2RpcClient::connect(rpc_port, rpc_secret) {
                    Ok(c) => Arc::new(c),
                    Err(e) => {
                        aria2_child.kill_and_wait().await;
                        serve_child.kill_and_wait().await;
                        stderr_task.abort_now();
                        return Err(RcloneError::LaunchFailed(e.to_string()));
                    }
                };

                let ready_res = tokio::select! {
                    biased;
                    _ = control.cancelled() => Err(RcloneError::Cancelled),
                    _ = control.terminated() => {
                        let _ = rpc.shutdown(false).await;
                        aria2_child.stop_gracefully(TERMINATION_STOP_TIMEOUT).await;
                        serve_child.kill_and_wait().await;
                        stderr_task.abort_now();
                        return Ok(RcloneTransferOutcome::Terminating);
                    }
                    _ = control.paused() => {
                        let _ = rpc.shutdown(false).await;
                        aria2_child.stop_gracefully(GRACEFUL_STOP_TIMEOUT).await;
                        serve_child.kill_and_wait().await;
                        stderr_task.abort_now();
                        return Ok(RcloneTransferOutcome::Paused);
                    }
                    res = rpc.wait_until_ready(ARIA2_RPC_READY_TIMEOUT) => res
                        .map(|_| ())
                        .map_err(|e| RcloneError::LaunchFailed(format!("aria2 RPC failed to start: {e}"))),
                };

                if let Err(err) = ready_res {
                    aria2_child.kill_and_wait().await;
                    serve_child.kill_and_wait().await;
                    stderr_task.abort_now();
                    if matches!(err, RcloneError::Cancelled) {
                        cleanup_rclone_http_partial_files(&spec.dest_path);
                    }
                    return Err(err);
                }

                let _rpc_guard =
                    ActiveRpcGuard::register(session_name.clone(), job_id, rpc.clone());

                let mut serve_url = Url::parse(&format!("http://127.0.0.1:{serve_port}/"))
                    .map_err(|e| RcloneError::LaunchFailed(e.to_string()))?;
                serve_url
                    .path_segments_mut()
                    .map_err(|_| RcloneError::LaunchFailed("invalid loopback serve URL".into()))?
                    .pop_if_empty()
                    .push(remote_file_ref);

                let add_options = serde_json::json!({
                    "dir": parent_ref.to_string_lossy().to_string(),
                    "out": dest_name_ref,
                    "continue": "true",
                    "allow-overwrite": "true",
                    "auto-file-renaming": "false",
                    "max-tries": "5",
                    "retry-wait": "2",
                });

                let gid = match rpc.add_uri(&[serve_url.to_string()], add_options).await {
                    Ok(g) => g,
                    Err(e) => {
                        let _ = rpc.shutdown(true).await;
                        aria2_child.kill_and_wait().await;
                        serve_child.kill_and_wait().await;
                        stderr_task.abort_now();
                        return Err(RcloneError::LaunchFailed(format!(
                            "failed to queue loopback HTTP transfer in aria2: {e}"
                        )));
                    }
                };

                let mut rpc_failures: u32 = 0;

                loop {
                    if control.is_cancelled() {
                        let _ = rpc.force_remove(&gid).await;
                        let _ = rpc.shutdown(true).await;
                        aria2_child.kill_and_wait().await;
                        serve_child.kill_and_wait().await;
                        stderr_task.abort_now();
                        cleanup_rclone_http_partial_files(&spec.dest_path);
                        return Err(RcloneError::Cancelled);
                    }

                    if control.is_terminating() {
                        let _ = rpc.pause(&gid).await;
                        let _ = rpc.shutdown(false).await;
                        aria2_child.stop_gracefully(TERMINATION_STOP_TIMEOUT).await;
                        serve_child.kill_and_wait().await;
                        stderr_task.abort_now();
                        return Ok(RcloneTransferOutcome::Terminating);
                    }

                    if control.is_paused() {
                        let _ = rpc.pause(&gid).await;
                        let _ = rpc.shutdown(false).await;
                        aria2_child.stop_gracefully(GRACEFUL_STOP_TIMEOUT).await;
                        serve_child.kill_and_wait().await;
                        stderr_task.abort_now();

                        // If download completed right at pause boundary without .aria2, verify & complete.
                        if !aria2_state_ref.exists()
                            && verify_downloaded_file(&spec.dest_path, false, spec.expected_size)
                                .is_ok()
                        {
                            let _ = fs::remove_file(sidecar_ref);
                            return Ok(RcloneTransferOutcome::Completed);
                        }
                        return Ok(RcloneTransferOutcome::Paused);
                    }

                    if let Some(serve_status) = serve_child.try_wait() {
                        let _ = rpc.shutdown(true).await;
                        aria2_child.kill_and_wait().await;
                        stderr_task.finish(Duration::from_millis(250)).await;
                        let raw_err = String::from_utf8_lossy(
                            &serve_stderr_buf.lock().unwrap_or_else(|e| e.into_inner()),
                        )
                        .into_owned();
                        let msg = extract_json_log_error(&raw_err);
                        let code = serve_status.code().unwrap_or(-1);
                        return Err(RcloneError::CommandFailed {
                            message: if msg.is_empty() {
                                format!("rclone serve http stopped unexpectedly (code {code})")
                            } else {
                                msg
                            },
                            exit_code: code,
                        });
                    }

                    match rpc.tell_status(&gid).await {
                        Ok(status) => {
                            rpc_failures = 0;
                            let total = status
                                .total_length
                                .or(spec.expected_size)
                                .filter(|&v| v > 0);
                            let total_i64 = total.and_then(|v| i64::try_from(v).ok());
                            let completed_i64 =
                                i64::try_from(status.completed_length).unwrap_or(i64::MAX);
                            let speed = status.download_speed;
                            let eta = match (total_i64, speed) {
                                _ if status.is_complete() => Some(0.0),
                                (Some(tot), Some(spd)) if spd > 0.0 && tot > completed_i64 => {
                                    Some((tot - completed_i64) as f64 / spd)
                                }
                                _ => None,
                            };
                            progress(RcloneStatsSnapshot {
                                bytes: completed_i64,
                                total_bytes: total_i64,
                                speed,
                                eta,
                            });

                            if status.is_error() {
                                let _ = rpc.shutdown(true).await;
                                aria2_child.kill_and_wait().await;
                                serve_child.kill_and_wait().await;
                                stderr_task.finish(Duration::from_millis(250)).await;
                                let raw_serve_err = String::from_utf8_lossy(
                                    &serve_stderr_buf.lock().unwrap_or_else(|e| e.into_inner()),
                                )
                                .into_owned();
                                let serve_msg = extract_json_log_error(&raw_serve_err);
                                let aria_msg = status.error_message.clone().unwrap_or_else(|| {
                                    match status.error_code {
                                        Some(code) => {
                                            format!("aria2 failed with error code {code}")
                                        }
                                        None => "aria2 reported a download error".to_string(),
                                    }
                                });
                                let combined_msg = if is_authorization_failure(&serve_msg) {
                                    serve_msg
                                } else if !serve_msg.is_empty() {
                                    format!("{aria_msg} ({serve_msg})")
                                } else {
                                    aria_msg
                                };
                                return Err(RcloneError::CommandFailed {
                                    message: combined_msg,
                                    exit_code: status.error_code.unwrap_or(-1),
                                });
                            }

                            if status.is_complete() {
                                break;
                            }

                            if status.is_removed() {
                                let _ = rpc.shutdown(true).await;
                                aria2_child.kill_and_wait().await;
                                serve_child.kill_and_wait().await;
                                stderr_task.abort_now();
                                cleanup_rclone_http_partial_files(&spec.dest_path);
                                return Err(RcloneError::Cancelled);
                            }
                        }
                        Err(e) => {
                            if control.is_terminating() {
                                aria2_child.stop_gracefully(TERMINATION_STOP_TIMEOUT).await;
                                serve_child.kill_and_wait().await;
                                stderr_task.abort_now();
                                return Ok(RcloneTransferOutcome::Terminating);
                            }
                            if control.is_paused() {
                                aria2_child.stop_gracefully(GRACEFUL_STOP_TIMEOUT).await;
                                serve_child.kill_and_wait().await;
                                stderr_task.abort_now();
                                if !aria2_state_ref.exists()
                                    && verify_downloaded_file(
                                        &spec.dest_path,
                                        false,
                                        spec.expected_size,
                                    )
                                    .is_ok()
                                {
                                    let _ = fs::remove_file(sidecar_ref);
                                    return Ok(RcloneTransferOutcome::Completed);
                                }
                                return Ok(RcloneTransferOutcome::Paused);
                            }
                            if let Some(aria_status) = aria2_child.try_wait() {
                                if aria_status.success()
                                    && !aria2_state_ref.exists()
                                    && verify_downloaded_file(
                                        &spec.dest_path,
                                        false,
                                        spec.expected_size,
                                    )
                                    .is_ok()
                                {
                                    break;
                                }
                                serve_child.kill_and_wait().await;
                                stderr_task.finish(Duration::from_millis(250)).await;
                                let raw_serve_err = String::from_utf8_lossy(
                                    &serve_stderr_buf.lock().unwrap_or_else(|e| e.into_inner()),
                                )
                                .into_owned();
                                let serve_msg = extract_json_log_error(&raw_serve_err);
                                let code = aria_status.code().unwrap_or(-1);
                                let message = if is_authorization_failure(&serve_msg) {
                                    serve_msg
                                } else if !serve_msg.is_empty() {
                                    format!("aria2 exited with error code {code} ({serve_msg})")
                                } else {
                                    format!("aria2 exited unexpectedly with error code {code}")
                                };
                                return Err(RcloneError::CommandFailed {
                                    message,
                                    exit_code: code,
                                });
                            }
                            rpc_failures += 1;
                            if rpc_failures >= MAX_CONSECUTIVE_RPC_FAILURES {
                                let _ = rpc.shutdown(true).await;
                                aria2_child.kill_and_wait().await;
                                serve_child.kill_and_wait().await;
                                stderr_task.abort_now();
                                return Err(RcloneError::LaunchFailed(format!(
                                    "lost connection to aria2 RPC: {e}"
                                )));
                            }
                        }
                    }

                    tokio::select! {
                        _ = tokio::time::sleep(ARIA2_POLL_INTERVAL) => {}
                        _ = control.cancelled() => {}
                        _ = control.paused() => {}
                        _ = control.terminated() => {}
                    }
                }

                let _ = rpc.shutdown(false).await;
                aria2_child.stop_gracefully(GRACEFUL_STOP_TIMEOUT).await;
                serve_child.kill_and_wait().await;
                stderr_task.abort_now();

                verify_downloaded_file(&spec.dest_path, false, spec.expected_size)?;
                let _ = fs::remove_file(sidecar_ref);
                let _ = fs::remove_file(aria2_state_ref);
                if let Ok(meta) = fs::symlink_metadata(&spec.dest_path) {
                    let len = i64::try_from(meta.len()).unwrap_or(i64::MAX);
                    progress(RcloneStatsSnapshot {
                        bytes: len,
                        total_bytes: Some(len),
                        speed: None,
                        eta: Some(0.0),
                    });
                }

                Ok(RcloneTransferOutcome::Completed)
            }
        })
        .await
}

pub fn prepare_rclone_http_destination(
    dest: &Path,
    source_spec: &str,
    expected_size: Option<u64>,
    allow_overwrite: bool,
) -> Result<RcloneHttpSidecar, RcloneError> {
    let parent = parent_dir(dest);
    if !parent.is_dir() {
        return Err(RcloneError::MissingParentDirectory(parent.to_path_buf()));
    }
    cleanup_orphaned_partials(dest, false);

    let aria2_path = aria2_state_path(dest);
    let sidecar_path = rclone_http_sidecar_path(dest);
    let expected_sidecar = RcloneHttpSidecar {
        identity: rclone_http_identity(source_spec, expected_size),
        source_spec: source_spec.to_string(),
        expected_size,
    };

    let dest_meta = fs::symlink_metadata(dest).ok();
    if dest_meta
        .as_ref()
        .is_some_and(|m| m.file_type().is_symlink())
    {
        return Err(RcloneError::InvalidOutput(
            "destination path is a symlink".into(),
        ));
    }
    if fs::symlink_metadata(&aria2_path).is_ok_and(|m| m.file_type().is_symlink()) {
        return Err(RcloneError::InvalidOutput(
            "aria2 control path is a symlink".into(),
        ));
    }
    if fs::symlink_metadata(&sidecar_path).is_ok_and(|m| m.file_type().is_symlink()) {
        return Err(RcloneError::InvalidOutput(
            "rclone HTTP sidecar path is a symlink".into(),
        ));
    }

    let dest_exists = dest_meta.is_some();
    let mut aria2_exists = fs::symlink_metadata(&aria2_path).is_ok();

    if aria2_exists && !dest_exists {
        let _ = fs::remove_file(&aria2_path);
        let _ = fs::remove_file(&sidecar_path);
        aria2_exists = false;
    }

    let matches_sidecar = fs::read(&sidecar_path)
        .ok()
        .and_then(|bytes| serde_json::from_slice::<RcloneHttpSidecar>(&bytes).ok())
        .is_some_and(|existing| existing.identity == expected_sidecar.identity);

    if aria2_exists && dest_exists {
        if !dest_meta.as_ref().is_some_and(|m| m.is_file()) {
            return Err(RcloneError::InvalidOutput(
                "destination path exists and is not a regular file".into(),
            ));
        }
        if !matches_sidecar {
            if !allow_overwrite {
                return Err(RcloneError::DestinationExists(dest.to_path_buf()));
            }
            let _ = fs::remove_file(&aria2_path);
            let _ = fs::remove_file(&sidecar_path);
            fs::remove_file(dest).map_err(|e| {
                RcloneError::LaunchFailed(format!("failed to replace existing destination: {e}"))
            })?;
        }
    } else if dest_exists {
        if !dest_meta.as_ref().is_some_and(|m| m.is_file()) {
            return Err(RcloneError::InvalidOutput(
                "destination path exists and is not a regular file".into(),
            ));
        }
        let is_own_empty_partial =
            matches_sidecar && dest_meta.as_ref().is_some_and(|m| m.len() == 0);
        if !(allow_overwrite || is_own_empty_partial) {
            return Err(RcloneError::DestinationExists(dest.to_path_buf()));
        }
        let _ = fs::remove_file(&sidecar_path);
        fs::remove_file(dest).map_err(|e| {
            RcloneError::LaunchFailed(format!("failed to replace existing destination: {e}"))
        })?;
    }

    let sidecar_bytes = serde_json::to_vec_pretty(&expected_sidecar)
        .map_err(|e| RcloneError::LaunchFailed(format!("failed to encode sidecar: {e}")))?;
    write_private_bytes(&sidecar_path, &sidecar_bytes)
        .map_err(|e| RcloneError::LaunchFailed(format!("failed to write sidecar: {e}")))?;

    Ok(expected_sidecar)
}

fn write_private_bytes(path: &Path, bytes: &[u8]) -> std::io::Result<()> {
    let parent = parent_dir(path);
    let tmp = parent.join(format!(".dd-tmp-{}", Uuid::new_v4()));
    let mut opts = OpenOptions::new();
    opts.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(0o600);
    }
    let result = (|| -> std::io::Result<()> {
        let mut f = opts.open(&tmp)?;
        f.write_all(bytes)?;
        f.flush()?;
        drop(f);
        crate::stores::replace_file(&tmp, path)
    })();
    if result.is_err() {
        let _ = fs::remove_file(&tmp);
    }
    result
}

fn allocate_loopback_port() -> std::io::Result<u16> {
    let listener = TcpListener::bind("127.0.0.1:0")?;
    let port = listener.local_addr()?.port();
    drop(listener);
    Ok(port)
}
