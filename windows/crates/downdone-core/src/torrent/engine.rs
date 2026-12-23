//! BitTorrent download engine powered by `aria2c` over loopback JSON-RPC,
//! plus magnet metadata resolution and metadata cache management.

use super::{
    bencode::MAX_BENCODE_BYTES,
    network::{prepare_magnet_for_aria2, prepare_torrent_for_aria2},
    parser::{parse_magnet_uri, parse_torrent_bytes, TorrentMetadata},
    path_policy, TorrentError,
};
use crate::{
    downloads::engine::{
        DownloadEngine, DownloadEngineProgress, DownloadExecutionOutcome, JobControl, ProgressSink,
    },
    http::SafeHttpProxy,
    models::download_job::{DownloadEngineKind, DownloadJob, TorrentJobInfo, TorrentPrivacyModes},
};
use async_trait::async_trait;
use base64::Engine as _;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{
    collections::{HashMap, HashSet},
    io::Read,
    net::TcpListener,
    path::{Path, PathBuf},
    process::Stdio,
    sync::{Arc, RwLock},
    time::{Duration, Instant},
};
use tokio::{
    process::{Child, Command},
    sync::{watch, Mutex},
    task::JoinSet,
};
use uuid::Uuid;

#[cfg(windows)]
const CREATE_NO_WINDOW: u32 = 0x0800_0000;

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TorrentRuntimeConfig {
    pub max_download_limit_kbps: u64,
    pub max_upload_limit_kbps: u64,
    pub seed_after_download: bool,
    pub seed_ratio_limit: f64,
    pub seed_time_minutes: u64,
    pub require_encryption: bool,
    pub anonymous_mode: bool,
    pub trackers_only: bool,
    pub enable_ipv6_dht: bool,
    pub listen_port: Option<u16>,
    pub dht_listen_port: Option<u16>,
    pub proxy_url: Option<String>,
    #[serde(default)]
    pub enable_port_mapping: bool,
}

impl Default for TorrentRuntimeConfig {
    fn default() -> Self {
        Self {
            max_download_limit_kbps: 0,
            max_upload_limit_kbps: 0,
            seed_after_download: false,
            seed_ratio_limit: 1.0,
            seed_time_minutes: 0,
            require_encryption: true,
            anonymous_mode: true,
            trackers_only: false,
            enable_ipv6_dht: false,
            listen_port: None,
            dht_listen_port: None,
            proxy_url: None,
            enable_port_mapping: false,
        }
    }
}

impl TorrentRuntimeConfig {
    fn privacy_modes(&self) -> TorrentPrivacyModes {
        TorrentPrivacyModes {
            require_encryption: self.require_encryption,
            anonymous_mode: self.anonymous_mode,
        }
    }
}

/// Resolves BitTorrent v1 metadata from a `magnet:` URI using `aria2c`,
/// checking `<cache_dir>/<info_hash>.torrent` first before spawning `aria2c`.
pub async fn resolve_magnet_metadata(
    aria2_path: &Path,
    magnet_uri: &str,
    cache_dir: &Path,
    proxy_url: Option<&str>,
    privacy: TorrentPrivacyModes,
    timeout: Duration,
) -> Result<(PathBuf, TorrentMetadata), TorrentError> {
    let parsed = parse_magnet_uri(magnet_uri)?;
    tokio::fs::create_dir_all(cache_dir).await?;

    let cached_path = cache_dir.join(format!("{}.torrent", parsed.info_hash));
    if let Ok(meta) = tokio::fs::symlink_metadata(&cached_path).await {
        if meta.is_file() && !meta.file_type().is_symlink() {
            if let Ok(bytes) = tokio::fs::read(&cached_path).await {
                if let Ok(parsed_meta) = parse_torrent_bytes(&bytes) {
                    if parsed_meta.info_hash == parsed.info_hash {
                        return Ok((cached_path, parsed_meta));
                    }
                }
            }
        }
    }

    let info_hash = parsed.info_hash.clone();
    let sanitized_magnet = prepare_magnet_for_aria2(parsed).await;
    let proxy = start_default_proxy(proxy_url).await?;
    let fallback_proxy_url = proxy.as_ref().map(SafeHttpProxy::proxy_url);
    let proxy_url = fallback_proxy_url.as_deref().or(configured_proxy_url(proxy_url));
    let mut args = vec![
        "--no-conf=true".to_string(),
        "--bt-metadata-only=true".to_string(),
        "--bt-save-metadata=true".to_string(),
        "--bt-load-saved-metadata=false".to_string(),
        "--follow-torrent=false".to_string(),
        "--file-allocation=none".to_string(),
        "--seed-time=0".to_string(),
        format!("--dir={}", cache_dir.display()),
        "--bt-enable-lpd=false".to_string(),
        "--console-log-level=warn".to_string(),
        "--summary-interval=0".to_string(),
        "--show-console-readout=false".to_string(),
        format!("--stop-with-process={}", std::process::id()),
    ];

    add_privacy_args(&mut args, privacy);
    if let Some(proxy) = proxy_url {
        add_proxy_args(&mut args, proxy);
    }
    args.push(sanitized_magnet);

    let mut cmd = Command::new(aria2_path);
    cmd.args(&args)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null());
    if proxy_url.is_some() {
        cmd.env("NO_PROXY", "").env("no_proxy", "");
    }
    #[cfg(windows)]
    {
        cmd.creation_flags(CREATE_NO_WINDOW);
    }

    let mut child = cmd
        .spawn()
        .map_err(|e| TorrentError::Engine(format!("failed to spawn aria2c: {e}")))?;

    let deadline = Instant::now() + timeout;
    loop {
        if let Ok(meta) = tokio::fs::symlink_metadata(&cached_path).await {
            if meta.is_file() && !meta.file_type().is_symlink() && meta.len() > 0 {
                if let Ok(bytes) = tokio::fs::read(&cached_path).await {
                    if let Ok(parsed_meta) = parse_torrent_bytes(&bytes) {
                        if parsed_meta.info_hash == info_hash {
                            let _ = child.kill().await;
                            let _ = child.wait().await;
                            return Ok((cached_path, parsed_meta));
                        }
                    }
                }
            }
        }

        if let Some(status) = child
            .try_wait()
            .map_err(|e| TorrentError::Engine(format!("aria2c wait error: {e}")))?
        {
            // Check one final time in case the file appeared right before exit.
            if let Ok(bytes) = tokio::fs::read(&cached_path).await {
                let parsed_meta = parse_torrent_bytes(&bytes)?;
                if parsed_meta.info_hash != info_hash {
                    return Err(TorrentError::InvalidMetadata(
                        "resolved metadata info_hash does not match magnet".into(),
                    ));
                }
                return Ok((cached_path, parsed_meta));
            }
            return Err(TorrentError::Engine(format!(
                "aria2c exited without saving metadata (status: {status})"
            )));
        }

        if Instant::now() >= deadline {
            let _ = child.kill().await;
            let _ = child.wait().await;
            return Err(TorrentError::Timeout(
                "timed out waiting for magnet metadata".into(),
            ));
        }

        tokio::time::sleep(Duration::from_millis(200)).await;
    }
}

/// Removes cached `.torrent` metadata files from `cache_dir` (skipping symlinks)
/// and returns the total number of bytes freed.
pub fn clear_metadata_cache(cache_dir: &Path) -> Result<u64, TorrentError> {
    if !cache_dir.exists() {
        return Ok(0);
    }
    let dir_meta = std::fs::symlink_metadata(cache_dir)?;
    if dir_meta.file_type().is_symlink() || !dir_meta.is_dir() {
        return Err(TorrentError::UnsafePath(
            "cache_dir is not a real directory".into(),
        ));
    }

    let mut freed_bytes: u64 = 0;
    for entry in std::fs::read_dir(cache_dir)? {
        let entry = entry?;
        let path = entry.path();
        let meta = match std::fs::symlink_metadata(&path) {
            Ok(m) => m,
            Err(_) => continue,
        };
        if meta.file_type().is_symlink() || !meta.is_file() {
            continue;
        }
        let is_torrent = path
            .extension()
            .and_then(|e| e.to_str())
            .is_some_and(|e| e.eq_ignore_ascii_case("torrent"));
        if is_torrent {
            let size = meta.len();
            if std::fs::remove_file(&path).is_ok() {
                freed_bytes = freed_bytes.saturating_add(size);
            }
        }
    }

    Ok(freed_bytes)
}

/// Builds the `aria2c` command-line arguments for a loopback JSON-RPC BitTorrent daemon.
pub fn build_aria2_args(
    config: &TorrentRuntimeConfig,
    rpc_port: u16,
    rpc_secret: &str,
    dest_dir: &Path,
    is_private: bool,
) -> Vec<String> {
    let allow_discovery = !is_private && !config.trackers_only;
    let enable_dht6 = allow_discovery && config.enable_ipv6_dht;

    let mut args = vec![
        "--no-conf=true".to_string(),
        "--enable-rpc=true".to_string(),
        "--rpc-listen-all=false".to_string(),
        format!("--rpc-listen-port={rpc_port}"),
        format!("--rpc-secret={rpc_secret}"),
        format!("--dir={}", dest_dir.display()),
        "--bt-load-saved-metadata=false".to_string(),
        "--bt-enable-lpd=false".to_string(),
        format!(
            "--enable-dht={}",
            if allow_discovery { "true" } else { "false" }
        ),
        format!(
            "--enable-dht6={}",
            if enable_dht6 { "true" } else { "false" }
        ),
        format!(
            "--enable-peer-exchange={}",
            if allow_discovery { "true" } else { "false" }
        ),
        "--file-allocation=none".to_string(),
        "--console-log-level=warn".to_string(),
        "--summary-interval=0".to_string(),
        "--show-console-readout=false".to_string(),
        format!("--stop-with-process={}", std::process::id()),
    ];

    add_privacy_args(&mut args, config.privacy_modes());

    if config.seed_after_download {
        let ratio = if config.seed_ratio_limit.is_finite() && config.seed_ratio_limit > 0.0 {
            config.seed_ratio_limit.min(100.0)
        } else {
            0.0
        };
        args.push(format!("--seed-ratio={ratio:.2}"));
        if config.seed_time_minutes > 0 {
            args.push(format!("--seed-time={}", config.seed_time_minutes));
        }
    } else {
        args.push("--seed-ratio=0".to_string());
        args.push("--seed-time=0".to_string());
    }

    if config.max_download_limit_kbps > 0 {
        args.push(format!(
            "--max-overall-download-limit={}K",
            config.max_download_limit_kbps
        ));
    } else {
        args.push("--max-overall-download-limit=0".to_string());
    }

    if config.max_upload_limit_kbps > 0 {
        args.push(format!(
            "--max-overall-upload-limit={}K",
            config.max_upload_limit_kbps
        ));
    } else {
        args.push("--max-overall-upload-limit=0".to_string());
    }

    if let Some(port) = config.listen_port.filter(|&p| p >= 1024) {
        args.push(format!("--listen-port={port}"));
    }
    if let Some(port) = config.dht_listen_port.filter(|&p| p >= 1024) {
        args.push(format!("--dht-listen-port={port}"));
    }
    if let Some(proxy) = configured_proxy_url(config.proxy_url.as_deref()) {
        add_proxy_args(&mut args, proxy);
    }

    args
}

fn configured_proxy_url(proxy: Option<&str>) -> Option<&str> {
    proxy.map(str::trim).filter(|s| !s.is_empty())
}

fn add_privacy_args(args: &mut Vec<String>, privacy: TorrentPrivacyModes) {
    args.push(format!("--bt-require-crypto={}", privacy.require_encryption));
    if privacy.require_encryption {
        args.push("--bt-min-crypto-level=arc4".into());
    }
    if privacy.anonymous_mode {
        args.extend([
            "--peer-id-prefix=".into(),
            "--peer-agent=BitTorrent".into(),
            "--user-agent=BitTorrent".into(),
        ]);
    }
}

async fn start_default_proxy(proxy: Option<&str>) -> Result<Option<SafeHttpProxy>, TorrentError> {
    if configured_proxy_url(proxy).is_some() {
        return Ok(None);
    }
    SafeHttpProxy::start()
        .await
        .map(Some)
        .map_err(|err| TorrentError::Engine(format!("failed to start torrent proxy: {err}")))
}

fn add_proxy_args(args: &mut Vec<String>, proxy: &str) {
    // aria2 can follow an HTTP redirect to FTP or SFTP. Both use its FTP proxy setting.
    args.extend([
        format!("--http-proxy={proxy}"),
        format!("--https-proxy={proxy}"),
        format!("--ftp-proxy={proxy}"),
        "--no-proxy=".into(),
    ]);
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct DestinationPreparation {
    pub control_exists: bool,
    pub should_verify_existing: bool,
}

impl DestinationPreparation {
    pub fn should_check_integrity(&self) -> bool {
        self.control_exists || self.should_verify_existing
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct TorrentProcessExit {
    pub exit_code: Option<i32>,
    pub success: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TorrentRpcError {
    Transport(String),
    Protocol(String),
}

impl std::fmt::Display for TorrentRpcError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Transport(msg) | Self::Protocol(msg) => f.write_str(msg),
        }
    }
}

impl std::error::Error for TorrentRpcError {}

impl TorrentRpcError {
    pub fn is_protocol_error(&self) -> bool {
        matches!(self, Self::Protocol(_))
    }
}

#[async_trait]
pub trait TorrentProcess: Send {
    async fn try_wait(&mut self) -> Result<Option<TorrentProcessExit>, TorrentError>;
    async fn wait(&mut self) -> Result<TorrentProcessExit, TorrentError>;
    async fn kill(&mut self) -> Result<(), TorrentError>;
}

#[async_trait]
pub trait TorrentRpcClient: Send + Sync {
    async fn get_version(&self) -> Result<(), TorrentRpcError>;
    async fn add_torrent(
        &self,
        torrent_base64: &str,
        options: Value,
    ) -> Result<String, TorrentRpcError>;
    async fn add_uri(&self, uri: &str, options: Value) -> Result<String, TorrentRpcError>;
    async fn tell_status(&self, gid: &str) -> Result<Aria2StatusSnapshot, TorrentRpcError>;
    async fn pause(&self, gid: &str) -> Result<(), TorrentRpcError>;
    async fn remove(&self, gid: &str) -> Result<(), TorrentRpcError>;
    async fn force_remove(&self, gid: &str) -> Result<(), TorrentRpcError>;
    async fn save_session(&self) -> Result<(), TorrentRpcError>;
    async fn shutdown(&self) -> Result<(), TorrentRpcError>;
    async fn force_shutdown(&self) -> Result<(), TorrentRpcError>;
}

#[async_trait]
pub trait TorrentTransport: Send + Sync {
    async fn spawn(
        &self,
        aria2_path: &Path,
        args: &[String],
        rpc_port: u16,
        rpc_secret: &str,
        has_proxy: bool,
    ) -> Result<(Box<dyn TorrentProcess>, Arc<dyn TorrentRpcClient>), TorrentError>;
}

/// Reads the 20-byte BitTorrent v1 info hash from an `.aria2` control file header
/// (8-byte header, 2-byte big-endian length `20`, followed by 20-byte hash).
pub fn read_control_file_info_hash(path: &Path) -> Option<String> {
    let meta = std::fs::symlink_metadata(path).ok()?;
    if meta.file_type().is_symlink() || !meta.is_file() {
        return None;
    }
    let mut file = std::fs::File::open(path).ok()?;
    let mut buf = [0u8; 30];
    file.read_exact(&mut buf).ok()?;
    let length = u16::from_be_bytes([buf[8], buf[9]]);
    if length != 20 {
        return None;
    }
    Some(buf[10..30].iter().map(|b| format!("{b:02x}")).collect())
}

pub fn evaluate_post_loop_completion(
    download_completed: bool,
    last_status_is_error: bool,
    last_status_error_code: Option<i32>,
    last_status_error_message: Option<&str>,
    saw_rpc_error: bool,
    process_exit: Option<TorrentProcessExit>,
    control_exists: bool,
) -> Result<(), String> {
    if download_completed {
        return Ok(());
    }
    if last_status_is_error {
        let msg = last_status_error_message
            .filter(|s| !s.is_empty())
            .map(ToOwned::to_owned)
            .unwrap_or_else(|| {
                format!(
                    "aria2 error code {}",
                    last_status_error_code.unwrap_or(-1)
                )
            });
        return Err(msg);
    }
    if saw_rpc_error {
        return Err("aria2 RPC reported an error before torrent completion".to_string());
    }
    match process_exit {
        Some(exit) if !exit.success || exit.exit_code != Some(0) => {
            let msg = match exit.exit_code {
                Some(code) if code != 0 => format!("aria2c exited with status code {code}"),
                _ => "aria2c terminated abnormally before completing the torrent".to_string(),
            };
            Err(msg)
        }
        None => Err("aria2c exited without confirmation".to_string()),
        Some(_) => {
            if control_exists {
                Err("aria2c exited before completing the torrent".to_string())
            } else {
                Ok(())
            }
        }
    }
}

pub struct TorrentDownloadEngine {
    aria2_path: PathBuf,
    config: Arc<RwLock<TorrentRuntimeConfig>>,
    stop_seeding_senders: Arc<Mutex<HashMap<Uuid, watch::Sender<bool>>>>,
    active_rpc_clients: Arc<Mutex<HashMap<Uuid, Arc<dyn TorrentRpcClient>>>>,
    transport: Option<Arc<dyn TorrentTransport>>,
}

impl TorrentDownloadEngine {
    pub fn new(aria2_path: PathBuf, config: TorrentRuntimeConfig) -> Self {
        Self {
            aria2_path,
            config: Arc::new(RwLock::new(config)),
            stop_seeding_senders: Arc::new(Mutex::new(HashMap::new())),
            active_rpc_clients: Arc::new(Mutex::new(HashMap::new())),
            transport: None,
        }
    }

    pub fn with_transport(mut self, transport: Arc<dyn TorrentTransport>) -> Self {
        self.transport = Some(transport);
        self
    }

    pub fn update_config(&self, config: TorrentRuntimeConfig) {
        if let Ok(mut guard) = self.config.write() {
            *guard = config;
        }
    }

    pub fn current_config(&self) -> TorrentRuntimeConfig {
        self.config
            .read()
            .map(|g| g.clone())
            .unwrap_or_default()
    }

    /// Validates destination path and `.aria2` control file before starting `aria2c`.
    /// Preserves existing data and sets `should_verify_existing` when resuming without a control file.
    pub fn prepare_destination(&self, job: &DownloadJob) -> Result<DestinationPreparation, TorrentError> {
        let info = job.persisted.torrent.as_ref();
        let parsed_meta = if info.is_none() {
            read_job_torrent_metadata_sync(job)?
        } else {
            None
        };
        let root_name = info
            .map(|i| i.output.root_name.as_str())
            .or_else(|| parsed_meta.as_ref().map(|m| m.name.as_str()));
        let dest_dir = resolve_dest_dir_sync(job, root_name)?;
        if !dest_dir.exists() {
            std::fs::create_dir_all(&dest_dir)?;
        }
        prepare_destination_with(&dest_dir, job, info, parsed_meta.as_ref())
    }

    /// Verifies completed torrent files on disk (and ensures `.aria2` is absent on full selections).
    pub fn verify_result(&self, job: &DownloadJob) -> Result<(), TorrentError> {
        let info = job.persisted.torrent.as_ref();
        let parsed_meta = if info.is_none() {
            read_job_torrent_metadata_sync(job)?
        } else {
            None
        };
        let root_name = info
            .map(|i| i.output.root_name.as_str())
            .or_else(|| parsed_meta.as_ref().map(|m| m.name.as_str()));
        let dest_dir = resolve_dest_dir_sync(job, root_name)?;
        verify_result_with(&dest_dir, job, info, parsed_meta.as_ref())
    }
}

#[async_trait]
impl DownloadEngine for TorrentDownloadEngine {
    fn kind(&self) -> DownloadEngineKind {
        DownloadEngineKind::Torrent
    }

    fn supports_pause(&self, _job: &DownloadJob) -> bool {
        true
    }

    fn has_torrent_source(&self, _job_id: Uuid) -> bool {
        true
    }

    async fn stop_seeding(&self, job_id: Uuid) {
        let guard = self.stop_seeding_senders.lock().await;
        if let Some(tx) = guard.get(&job_id) {
            let _ = tx.send(true);
        }
    }

    async fn prepare_for_termination(&self) {
        let clients: Vec<Arc<dyn TorrentRpcClient>> = {
            let guard = self.active_rpc_clients.lock().await;
            guard.values().cloned().collect()
        };
        if clients.is_empty() {
            return;
        }
        let mut tasks = JoinSet::new();
        for rpc in clients {
            tasks.spawn(async move {
                let _ = rpc.save_session().await;
                let _ = rpc.shutdown().await;
            });
        }
        while tasks.join_next().await.is_some() {}
    }

    async fn execute(
        &self,
        job: &DownloadJob,
        control: JobControl,
        on_progress: ProgressSink,
    ) -> DownloadExecutionOutcome {
        let job_id = job.persisted.id;
        let (stop_tx, mut stop_rx) = watch::channel(false);
        {
            self.stop_seeding_senders
                .lock()
                .await
                .insert(job_id, stop_tx);
        }

        let cfg = self.current_config();
        let port_leases = if cfg.enable_port_mapping {
            let mut leases = Vec::new();
            if let Some(p) = cfg.listen_port.filter(|&p| p >= 1024) {
                if let Some(lease) =
                    super::port_mapper::map_port(p, super::port_mapper::PortProtocol::Tcp, 3600)
                        .await
                {
                    leases.push(lease);
                }
            }
            if !cfg.trackers_only {
                if let Some(p) = cfg.dht_listen_port.filter(|&p| p >= 1024) {
                    if let Some(lease) = super::port_mapper::map_port(
                        p,
                        super::port_mapper::PortProtocol::Udp,
                        3600,
                    )
                    .await
                    {
                        leases.push(lease);
                    }
                }
            }
            leases
        } else {
            Vec::new()
        };

        let outcome = self
            .execute_inner(job, control, &mut stop_rx, on_progress)
            .await;

        for lease in port_leases {
            lease.release().await;
        }
        self.active_rpc_clients.lock().await.remove(&job_id);
        self.stop_seeding_senders.lock().await.remove(&job_id);
        outcome
    }
}

enum ResolvedSource {
    TorrentBytes {
        bytes: Vec<u8>,
        metadata: TorrentMetadata,
        is_private: bool,
    },
    Magnet {
        sanitized_uri: String,
    },
}

impl TorrentDownloadEngine {
    async fn execute_inner(
        &self,
        job: &DownloadJob,
        control: JobControl,
        stop_seeding_rx: &mut watch::Receiver<bool>,
        on_progress: ProgressSink,
    ) -> DownloadExecutionOutcome {
        let source = tokio::select! {
            biased;
            _ = control.cancelled() => return DownloadExecutionOutcome::Cancelled,
            _ = control.terminated() => return DownloadExecutionOutcome::Paused,
            _ = control.paused() => return DownloadExecutionOutcome::Paused,
            resolved = resolve_job_source(job) => match resolved {
                Ok(source) => source,
                Err(err) => return DownloadExecutionOutcome::Failed(err.to_string()),
            },
        };

        let parsed_meta = match &source {
            ResolvedSource::TorrentBytes { metadata, .. } => Some(metadata),
            ResolvedSource::Magnet { .. } => None,
        };
        if let Some(info) = job.persisted.torrent.as_ref() {
            if let Err(err) = validate_torrent_plan(job, info, parsed_meta) {
                return DownloadExecutionOutcome::Failed(err.to_string());
            }
        }

        let root_name = job
            .persisted
            .torrent
            .as_ref()
            .map(|i| i.output.root_name.as_str())
            .or_else(|| parsed_meta.map(|m| m.name.as_str()));
        let dest_dir = match resolve_dest_dir_sync(job, root_name) {
            Ok(d) => d,
            Err(e) => return DownloadExecutionOutcome::Failed(e.to_string()),
        };
        if !dest_dir.exists() {
            if let Err(e) = tokio::fs::create_dir_all(&dest_dir).await {
                return DownloadExecutionOutcome::Failed(e.to_string());
            }
        }

        let preparation = match prepare_destination_with(
            &dest_dir,
            job,
            job.persisted.torrent.as_ref(),
            parsed_meta,
        ) {
            Ok(prep) => prep,
            Err(err) => return DownloadExecutionOutcome::Failed(err.to_string()),
        };

        let control_path = resolve_control_path(&dest_dir, job.persisted.torrent.as_ref(), parsed_meta);

        let rpc_port = match allocate_loopback_port() {
            Ok(p) => p,
            Err(e) => {
                return DownloadExecutionOutcome::Failed(format!(
                    "failed to allocate loopback RPC port: {e}"
                ))
            }
        };
        let rpc_secret = format!(
            "{}{}",
            Uuid::new_v4().simple(),
            Uuid::new_v4().simple()
        );

        let mut config = self.current_config();
        let proxy = match start_default_proxy(config.proxy_url.as_deref()).await {
            Ok(proxy) => proxy,
            Err(err) => return DownloadExecutionOutcome::Failed(err.to_string()),
        };
        if let Some(proxy) = &proxy {
            config.proxy_url = Some(proxy.proxy_url());
        }
        let is_private = match &source {
            ResolvedSource::TorrentBytes { is_private, .. } => *is_private,
            ResolvedSource::Magnet { .. } => false,
        };

        let runtime_dir = match tempfile::Builder::new()
            .prefix("DownDone-aria2-")
            .tempdir()
        {
            Ok(dir) => dir,
            Err(e) => {
                return DownloadExecutionOutcome::Failed(format!(
                    "failed to create aria2 runtime directory: {e}"
                ))
            }
        };
        let session_path = runtime_dir.path().join("aria2.session");

        let mut args = build_aria2_args(&config, rpc_port, &rpc_secret, &dest_dir, is_private);
        args.extend([
            format!(
                "--check-integrity={}",
                if preparation.should_check_integrity() {
                    "true"
                } else {
                    "false"
                }
            ),
            "--bt-seed-unverified=false".to_string(),
            "--allow-overwrite=false".to_string(),
            "--auto-file-renaming=false".to_string(),
            "--bt-remove-unselected-file=false".to_string(),
            "--auto-save-interval=60".to_string(),
            "--save-session-interval=1".to_string(),
            format!("--save-session={}", session_path.display()),
        ]);

        let (mut process, rpc): (Box<dyn TorrentProcess>, Arc<dyn TorrentRpcClient>) =
            if let Some(transport) = &self.transport {
                match transport
                    .spawn(
                        &self.aria2_path,
                        &args,
                        rpc_port,
                        &rpc_secret,
                        config.proxy_url.is_some(),
                    )
                    .await
                {
                    Ok(pair) => pair,
                    Err(e) => return DownloadExecutionOutcome::Failed(e.to_string()),
                }
            } else {
                let mut cmd = Command::new(&self.aria2_path);
                cmd.args(&args)
                    .stdin(Stdio::null())
                    .stdout(Stdio::null())
                    .stderr(Stdio::null());
                if config.proxy_url.is_some() {
                    cmd.env("NO_PROXY", "").env("no_proxy", "");
                }
                #[cfg(windows)]
                {
                    cmd.creation_flags(CREATE_NO_WINDOW);
                }

                let child = match cmd.spawn() {
                    Ok(c) => c,
                    Err(e) => {
                        return DownloadExecutionOutcome::Failed(format!(
                            "failed to launch aria2c: {e}"
                        ))
                    }
                };
                let rpc = match Aria2RpcClient::new(rpc_port, rpc_secret) {
                    Ok(c) => Arc::new(c),
                    Err(e) => {
                        let mut proc = TokioTorrentProcess(child);
                        let _ = shutdown_process(&mut proc, None, true).await;
                        return DownloadExecutionOutcome::Failed(e.to_string());
                    }
                };
                (Box::new(TokioTorrentProcess(child)), rpc)
            };

        self.active_rpc_clients
            .lock()
            .await
            .insert(job.persisted.id, Arc::clone(&rpc));

        if let Err(outcome) =
            wait_for_rpc_ready(&control, &mut *process, rpc.as_ref(), Duration::from_secs(10)).await
        {
            let graceful = matches!(outcome, DownloadExecutionOutcome::Paused);
            if graceful {
                let _ = rpc.save_session().await;
            }
            let _ = shutdown_process(&mut *process, Some(rpc.as_ref()), !graceful).await;
            return outcome;
        }

        let mut add_options = serde_json::Map::new();
        add_options.insert(
            "dir".to_string(),
            Value::String(dest_dir.to_string_lossy().into_owned()),
        );
        add_options.insert(
            "check-integrity".to_string(),
            Value::String(
                if preparation.should_check_integrity() {
                    "true"
                } else {
                    "false"
                }
                .to_string(),
            ),
        );
        add_options.insert("allow-overwrite".to_string(), Value::String("false".into()));
        add_options.insert(
            "auto-file-renaming".to_string(),
            Value::String("false".into()),
        );
        add_options.insert(
            "bt-remove-unselected-file".to_string(),
            Value::String("false".into()),
        );
        if let Some(select_file) = extract_select_file(job) {
            add_options.insert("select-file".to_string(), Value::String(select_file));
        }
        let options_value = Value::Object(add_options);

        let gid_res = match &source {
            ResolvedSource::TorrentBytes { bytes, .. } => {
                let encoded = base64::engine::general_purpose::STANDARD.encode(bytes);
                rpc.add_torrent(&encoded, options_value).await
            }
            ResolvedSource::Magnet { sanitized_uri } => {
                rpc.add_uri(sanitized_uri, options_value).await
            }
        };

        let mut gid = match gid_res {
            Ok(g) => g,
            Err(e) => {
                if control.is_cancelled() {
                    let _ = shutdown_process(&mut *process, Some(rpc.as_ref()), true).await;
                    return DownloadExecutionOutcome::Cancelled;
                }
                if control.is_terminating() || control.is_paused() {
                    let _ = rpc.save_session().await;
                    let _ = shutdown_process(&mut *process, Some(rpc.as_ref()), false).await;
                    return DownloadExecutionOutcome::Paused;
                }
                let _ = shutdown_process(&mut *process, Some(rpc.as_ref()), true).await;
                return DownloadExecutionOutcome::Failed(format!(
                    "aria2 failed to add torrent: {e}"
                ));
            }
        };

        let mut consecutive_rpc_errors: u32 = 0;
        let mut last_status: Option<Aria2StatusSnapshot> = None;
        let mut saw_rpc_error = false;
        let mut entered_seeding = false;
        let mut download_completed = false;
        let mut process_exit: Option<TorrentProcessExit> = None;

        loop {
            if control.is_cancelled() {
                if entered_seeding && *stop_seeding_rx.borrow() {
                    download_completed = true;
                    break;
                }
                let _ = rpc.force_remove(&gid).await;
                let _ = shutdown_process(&mut *process, Some(rpc.as_ref()), true).await;
                return DownloadExecutionOutcome::Cancelled;
            }

            if control.is_terminating() {
                let _ = rpc.save_session().await;
                let _ = shutdown_process(&mut *process, Some(rpc.as_ref()), false).await;
                return DownloadExecutionOutcome::Paused;
            }

            if control.is_paused() && !entered_seeding {
                let _ = rpc.pause(&gid).await;
                let _ = rpc.save_session().await;
                let _ = shutdown_process(&mut *process, Some(rpc.as_ref()), false).await;
                return DownloadExecutionOutcome::Paused;
            }

            if entered_seeding && *stop_seeding_rx.borrow() {
                download_completed = true;
                break;
            }

            match rpc.tell_status(&gid).await {
                Ok(status) => {
                    consecutive_rpc_errors = 0;

                    // When magnet metadata completes, aria2 spawns a follow-up GID for the payload.
                    if let Some(next_gid) = status.followed_by.first() {
                        if !next_gid.is_empty() && next_gid != &gid {
                            gid = next_gid.clone();
                            continue;
                        }
                    }

                    last_status = Some(status.clone());
                    let is_seeding = status.is_seeding_for_config(config.seed_after_download);
                    let mut progress = status.to_engine_progress(is_seeding);
                    progress.torrent_privacy = Some(config.privacy_modes());
                    on_progress(progress);

                    if status.is_error() {
                        saw_rpc_error = true;
                        let msg = status
                            .error_message
                            .clone()
                            .filter(|s| !s.is_empty())
                            .unwrap_or_else(|| {
                                format!(
                                    "aria2 error code {}",
                                    status.error_code.unwrap_or(-1)
                                )
                            });
                        let _ = shutdown_process(&mut *process, Some(rpc.as_ref()), true).await;
                        return DownloadExecutionOutcome::Failed(msg);
                    }

                    if is_seeding {
                        entered_seeding = true;
                        download_completed = true;
                        if *stop_seeding_rx.borrow() {
                            break;
                        }
                    }

                    if status.status == "complete" && !status.verify_pending {
                        download_completed = true;
                        break;
                    }

                    if status.status == "removed" {
                        if entered_seeding && *stop_seeding_rx.borrow() {
                            let _ = shutdown_process(&mut *process, Some(rpc.as_ref()), false).await;
                            download_completed = true;
                            break;
                        }
                        if control.is_terminating() || (control.is_paused() && !entered_seeding) {
                            let _ = rpc.save_session().await;
                            let _ = shutdown_process(&mut *process, Some(rpc.as_ref()), false).await;
                            return DownloadExecutionOutcome::Paused;
                        }
                        let _ = shutdown_process(&mut *process, Some(rpc.as_ref()), false).await;
                        return DownloadExecutionOutcome::Cancelled;
                    }
                }
                Err(e) => {
                    if control.is_cancelled() {
                        if entered_seeding && *stop_seeding_rx.borrow() {
                            download_completed = true;
                            break;
                        }
                        let _ = shutdown_process(&mut *process, Some(rpc.as_ref()), true).await;
                        return DownloadExecutionOutcome::Cancelled;
                    }
                    if control.is_terminating() {
                        let _ = rpc.save_session().await;
                        let _ = shutdown_process(&mut *process, Some(rpc.as_ref()), false).await;
                        return DownloadExecutionOutcome::Paused;
                    }
                    if control.is_paused() && !entered_seeding {
                        let _ = rpc.save_session().await;
                        let _ = shutdown_process(&mut *process, Some(rpc.as_ref()), false).await;
                        return DownloadExecutionOutcome::Paused;
                    }
                    if entered_seeding && *stop_seeding_rx.borrow() {
                        download_completed = true;
                        break;
                    }
                    if e.is_protocol_error() {
                        saw_rpc_error = true;
                    }
                    match process.try_wait().await {
                        Ok(Some(exit)) => {
                            process_exit = Some(exit);
                            break;
                        }
                        Ok(None) => {
                            consecutive_rpc_errors += 1;
                            if consecutive_rpc_errors >= 20 {
                                let _ =
                                    shutdown_process(&mut *process, Some(rpc.as_ref()), true).await;
                                return DownloadExecutionOutcome::Failed(format!(
                                    "lost connection to aria2 RPC: {e}"
                                ));
                            }
                        }
                        Err(wait_err) => {
                            let _ =
                                shutdown_process(&mut *process, Some(rpc.as_ref()), true).await;
                            return DownloadExecutionOutcome::Failed(format!(
                                "aria2c wait error: {wait_err}"
                            ));
                        }
                    }
                }
            }

            tokio::select! {
                biased;
                _ = control.cancelled() => {
                    if entered_seeding && *stop_seeding_rx.borrow() {
                        download_completed = true;
                        break;
                    }
                    let _ = rpc.force_remove(&gid).await;
                    let _ = shutdown_process(&mut *process, Some(rpc.as_ref()), true).await;
                    return DownloadExecutionOutcome::Cancelled;
                }
                _ = control.terminated() => {
                    let _ = rpc.save_session().await;
                    let _ = shutdown_process(&mut *process, Some(rpc.as_ref()), false).await;
                    return DownloadExecutionOutcome::Paused;
                }
                _ = control.paused(), if !entered_seeding => {
                    let _ = rpc.pause(&gid).await;
                    let _ = rpc.save_session().await;
                    let _ = shutdown_process(&mut *process, Some(rpc.as_ref()), false).await;
                    return DownloadExecutionOutcome::Paused;
                }
                res = stop_seeding_rx.changed(), if entered_seeding => {
                    if res.is_ok() && *stop_seeding_rx.borrow() {
                        download_completed = true;
                        break;
                    }
                }
                _ = tokio::time::sleep(Duration::from_millis(500)) => {}
            }
        }

        if control.is_cancelled() && !(entered_seeding && *stop_seeding_rx.borrow()) {
            let _ = shutdown_process(&mut *process, Some(rpc.as_ref()), true).await;
            return DownloadExecutionOutcome::Cancelled;
        }
        if control.is_terminating() {
            let _ = rpc.save_session().await;
            let _ = shutdown_process(&mut *process, Some(rpc.as_ref()), false).await;
            return DownloadExecutionOutcome::Paused;
        }

        if process_exit.is_none() {
            if entered_seeding || download_completed {
                let _ = rpc.save_session().await;
            }
            process_exit = shutdown_process(&mut *process, Some(rpc.as_ref()), false).await;
        }

        if control.is_terminating() {
            return DownloadExecutionOutcome::Paused;
        }

        let control_exists = control_path
            .as_ref()
            .is_none_or(|p| std::fs::symlink_metadata(p).is_ok());

        if let Err(err_msg) = evaluate_post_loop_completion(
            download_completed,
            last_status.as_ref().is_some_and(Aria2StatusSnapshot::is_error),
            last_status.as_ref().and_then(|s| s.error_code),
            last_status.as_ref().and_then(|s| s.error_message.as_deref()),
            saw_rpc_error,
            process_exit,
            control_exists,
        ) {
            return DownloadExecutionOutcome::Failed(err_msg);
        }

        let expected_total = selected_total_bytes(job, job.persisted.torrent.as_ref(), parsed_meta)
            .or_else(|| last_status.as_ref().map(|s| s.total_length as i64))
            .unwrap_or(0);
        on_progress(DownloadEngineProgress {
            bytes_downloaded: expected_total,
            total_bytes: (expected_total > 0).then_some(expected_total),
            speed: None,
            eta: Some(0.0),
            stage: Some("verifying".to_string()),
            indeterminate: expected_total == 0,
            peer_count: Some(0),
            seeder_count: Some(0),
            torrent_privacy: Some(config.privacy_modes()),
            ..Default::default()
        });

        if let Err(err) =
            verify_result_with(&dest_dir, job, job.persisted.torrent.as_ref(), parsed_meta)
        {
            return DownloadExecutionOutcome::Failed(err.to_string());
        }

        DownloadExecutionOutcome::Completed
    }
}

async fn wait_for_rpc_ready(
    control: &JobControl,
    process: &mut dyn TorrentProcess,
    rpc: &dyn TorrentRpcClient,
    timeout: Duration,
) -> Result<(), DownloadExecutionOutcome> {
    let deadline = Instant::now() + timeout;
    let mut last_err = "timed out".to_string();

    while Instant::now() < deadline {
        if control.is_cancelled() {
            return Err(DownloadExecutionOutcome::Cancelled);
        }
        if control.is_terminating() || control.is_paused() {
            return Err(DownloadExecutionOutcome::Paused);
        }
        if let Ok(Some(exit)) = process.try_wait().await {
            let detail = match exit.exit_code {
                Some(code) => format!("exit code {code}"),
                None => "terminated by signal".to_string(),
            };
            return Err(DownloadExecutionOutcome::Failed(format!(
                "aria2c exited before RPC became ready ({detail})"
            )));
        }
        match rpc.get_version().await {
            Ok(()) => return Ok(()),
            Err(e) => {
                last_err = e.to_string();
                tokio::select! {
                    biased;
                    _ = control.cancelled() => return Err(DownloadExecutionOutcome::Cancelled),
                    _ = control.terminated() => return Err(DownloadExecutionOutcome::Paused),
                    _ = control.paused() => return Err(DownloadExecutionOutcome::Paused),
                    _ = tokio::time::sleep(Duration::from_millis(100)) => {}
                }
            }
        }
    }

    Err(DownloadExecutionOutcome::Failed(format!(
        "aria2c RPC did not become ready: {last_err}"
    )))
}

async fn resolve_job_source(job: &DownloadJob) -> Result<ResolvedSource, TorrentError> {
    // 1. Check explicit `.torrent` file path in metadata, torrent_metadata_path, or source_path
    let candidate_file = job
        .persisted
        .metadata
        .get("torrentFilePath")
        .or_else(|| job.persisted.metadata.get("torrent_file_path"))
        .map(String::as_str)
        .or(job.persisted.torrent_metadata_path.as_deref())
        .unwrap_or(job.persisted.source_path.as_str())
        .trim();

    if !candidate_file.is_empty() && !candidate_file.to_ascii_lowercase().starts_with("magnet:?") {
        let path = Path::new(candidate_file);
        if let Ok(meta) = tokio::fs::symlink_metadata(path).await {
            if meta.is_file() && !meta.file_type().is_symlink() {
                if meta.len() > MAX_BENCODE_BYTES as u64 {
                    return Err(TorrentError::TooLarge {
                        limit_bytes: MAX_BENCODE_BYTES,
                    });
                }
                let bytes = tokio::fs::read(path).await?;
                let expected = job
                    .persisted
                    .torrent
                    .as_ref()
                    .map(|torrent| torrent.metadata.info_hash.as_str());
                let (sanitized_bytes, is_private) =
                    prepare_torrent_for_aria2(&bytes, expected).await?;
                let metadata = parse_torrent_bytes(&bytes)?;
                return Ok(ResolvedSource::TorrentBytes {
                    bytes: sanitized_bytes,
                    metadata,
                    is_private,
                });
            }
        }
    }

    // 2. Fallback to magnet URI from transient_source_url or source_path
    let magnet_candidate = job
        .transient_source_url
        .as_ref()
        .map(|u| u.as_str())
        .filter(|s| s.to_ascii_lowercase().starts_with("magnet:?"))
        .or_else(|| {
            let s = job.persisted.source_path.trim();
            if s.to_ascii_lowercase().starts_with("magnet:?") {
                Some(s)
            } else {
                None
            }
        });

    if let Some(raw_magnet) = magnet_candidate {
        let parsed = parse_magnet_uri(raw_magnet)?;
        return Ok(ResolvedSource::Magnet {
            sanitized_uri: prepare_magnet_for_aria2(parsed).await,
        });
    }

    Err(TorrentError::InvalidMetadata(
        "job has neither a readable .torrent file nor a valid magnet URI".into(),
    ))
}

fn read_job_torrent_metadata_sync(job: &DownloadJob) -> Result<Option<TorrentMetadata>, TorrentError> {
    let candidate_file = job
        .persisted
        .metadata
        .get("torrentFilePath")
        .or_else(|| job.persisted.metadata.get("torrent_file_path"))
        .map(String::as_str)
        .or(job.persisted.torrent_metadata_path.as_deref())
        .unwrap_or(job.persisted.source_path.as_str())
        .trim();

    if candidate_file.is_empty() || candidate_file.to_ascii_lowercase().starts_with("magnet:?") {
        return Ok(None);
    }
    let path = Path::new(candidate_file);
    let Ok(meta) = std::fs::symlink_metadata(path) else {
        return Ok(None);
    };
    if !meta.is_file() || meta.file_type().is_symlink() {
        return Ok(None);
    }
    if meta.len() > MAX_BENCODE_BYTES as u64 {
        return Err(TorrentError::TooLarge {
            limit_bytes: MAX_BENCODE_BYTES,
        });
    }
    let bytes = std::fs::read(path)?;
    Ok(Some(parse_torrent_bytes(&bytes)?))
}

fn resolve_dest_dir_sync(
    job: &DownloadJob,
    root_name: Option<&str>,
) -> Result<PathBuf, TorrentError> {
    let local = PathBuf::from(&job.persisted.local_path);
    let target = if let Some(root) = root_name {
        let ends_with_root = local
            .file_name()
            .and_then(|n| n.to_str())
            .is_some_and(|n| n == root);
        if ends_with_root && !local.join(root).exists() {
            local
                .parent()
                .filter(|p| !p.as_os_str().is_empty())
                .map(Path::to_path_buf)
                .unwrap_or(local)
        } else if local.is_dir() {
            local
        } else if job.persisted.torrent.is_some() {
            local
                .parent()
                .filter(|p| !p.as_os_str().is_empty())
                .map(Path::to_path_buf)
                .unwrap_or(local)
        } else {
            local
        }
    } else if local.is_dir() {
        local
    } else if job.persisted.torrent.is_some() {
        local
            .parent()
            .filter(|p| !p.as_os_str().is_empty())
            .map(Path::to_path_buf)
            .unwrap_or(local)
    } else {
        local
    };

    Ok(target)
}

fn resolve_control_file_name(control_name: &str, torrent_name: &str) -> String {
    let trimmed = control_name.trim();
    if trimmed.is_empty() {
        return format!("{torrent_name}.aria2");
    }
    if trimmed != torrent_name
        && (trimmed == format!("{torrent_name}.aria2") || trimmed.ends_with(".aria2"))
    {
        trimmed.to_string()
    } else {
        format!("{trimmed}.aria2")
    }
}

fn resolve_control_path(
    dest_dir: &Path,
    info: Option<&TorrentJobInfo>,
    parsed_meta: Option<&TorrentMetadata>,
) -> Option<PathBuf> {
    if let Some(info) = info {
        let file_name =
            resolve_control_file_name(&info.output.control_name, &info.metadata.name);
        Some(dest_dir.join(file_name))
    } else {
        parsed_meta.map(|m| dest_dir.join(format!("{}.aria2", m.name)))
    }
}

fn resolve_dest_relative_path(
    rel: &str,
    index: i64,
    info: &TorrentJobInfo,
) -> Result<PathBuf, TorrentError> {
    let parts: Vec<String> = rel.split('/').map(ToOwned::to_owned).collect();
    let _ = path_policy::validate_relative_path(&parts)?;

    if !info.output.is_directory {
        if parts.len() != 1 || parts[0] != info.output.root_name {
            return Err(TorrentError::UnsafePath(
                "single-file torrent path does not match torrent root".into(),
            ));
        }
        return Ok(PathBuf::from(&parts[0]));
    }

    let file_entry_rel = info
        .metadata
        .files
        .iter()
        .find(|f| f.index == index)
        .map(|f| f.path_components.join("/"));

    let full_parts = if file_entry_rel.as_deref() == Some(rel) {
        let mut combined = Vec::with_capacity(1 + parts.len());
        combined.push(info.output.root_name.clone());
        combined.extend(parts);
        combined
    } else if parts.first().is_some_and(|p| p == &info.output.root_name) && parts.len() >= 2 {
        parts
    } else {
        return Err(TorrentError::UnsafePath(
            "path escapes the torrent root".into(),
        ));
    };

    path_policy::validate_relative_path(&full_parts)
}

fn resolved_selected_indices(
    job: &DownloadJob,
    info: &TorrentJobInfo,
) -> Result<Vec<i64>, TorrentError> {
    if !info.selected_indices.is_empty() {
        let mut sorted = info.selected_indices.clone();
        sorted.sort_unstable();
        sorted.dedup();
        if sorted.iter().any(|&i| i <= 0) {
            return Err(TorrentError::Engine("invalid torrent file selection".into()));
        }
        return Ok(sorted);
    }
    if let Some(ref indices) = job.persisted.selected_torrent_files {
        let mut sorted: Vec<i64> = indices
            .iter()
            .copied()
            .filter(|&i| i > 0)
            .map(i64::from)
            .collect();
        sorted.sort_unstable();
        sorted.dedup();
        if !sorted.is_empty() {
            return Ok(sorted);
        }
    }
    if let Some(s) = extract_select_file(job) {
        let mut sorted: Vec<i64> = s
            .split(',')
            .filter_map(|p| p.trim().parse::<i64>().ok())
            .filter(|&i| i > 0)
            .collect();
        sorted.sort_unstable();
        sorted.dedup();
        if !sorted.is_empty() {
            return Ok(sorted);
        }
    }
    Err(TorrentError::Engine("no torrent files selected".into()))
}

fn validate_torrent_plan(
    job: &DownloadJob,
    info: &TorrentJobInfo,
    parsed_meta: Option<&TorrentMetadata>,
) -> Result<(), TorrentError> {
    if let Some(meta) = parsed_meta {
        if info.metadata.info_hash != meta.info_hash {
            return Err(TorrentError::InvalidMetadata(
                "info hash does not match the saved torrent".into(),
            ));
        }
    }
    let selected = resolved_selected_indices(job, info)?;
    if info.output.relative_paths.is_empty() {
        return Err(TorrentError::UnsafePath("empty torrent output plan".into()));
    }
    path_policy::validate_component(&info.output.root_name)?;

    for index in selected {
        let rel = info.output.relative_paths.get(&index).ok_or_else(|| {
            TorrentError::UnsafePath(format!("missing output path for torrent file {index}"))
        })?;
        let _ = resolve_dest_relative_path(rel, index, info)?;
        let file = info
            .metadata
            .files
            .iter()
            .find(|f| f.index == index)
            .ok_or_else(|| TorrentError::Engine("selected file missing from metadata".into()))?;
        if file.length < 0 {
            return Err(TorrentError::InvalidMetadata(
                "negative file length in torrent metadata".into(),
            ));
        }
        if let Some(meta) = parsed_meta {
            let Some(u_idx) = u32::try_from(index).ok() else {
                return Err(TorrentError::Engine("invalid torrent file index".into()));
            };
            if !meta.files.iter().any(|f| f.index == u_idx) {
                return Err(TorrentError::Engine(
                    "selected file index missing from parsed torrent".into(),
                ));
            }
        }
    }

    Ok(())
}

fn ensure_no_symlink_components(dest_dir: &Path, relative_paths: &[PathBuf]) -> Result<(), TorrentError> {
    for rel in relative_paths {
        let mut current = dest_dir.to_path_buf();
        for comp in rel.components() {
            current.push(comp);
            match std::fs::symlink_metadata(&current) {
                Ok(meta) => {
                    if meta.file_type().is_symlink() {
                        return Err(TorrentError::UnsafePath(
                            "symbolic link inside the torrent save path".into(),
                        ));
                    }
                }
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => break,
                Err(e) => return Err(TorrentError::Io(e)),
            }
        }
    }
    Ok(())
}

fn collect_relative_paths_for_check(
    job: &DownloadJob,
    info: Option<&TorrentJobInfo>,
    parsed_meta: Option<&TorrentMetadata>,
) -> Result<Vec<PathBuf>, TorrentError> {
    if let Some(info) = info {
        let selected = resolved_selected_indices(job, info)?;
        let mut paths = Vec::with_capacity(selected.len());
        for index in selected {
            let rel = info.output.relative_paths.get(&index).ok_or_else(|| {
                TorrentError::UnsafePath(format!("missing output path for torrent file {index}"))
            })?;
            paths.push(resolve_dest_relative_path(rel, index, info)?);
        }
        return Ok(paths);
    }
    if let Some(meta) = parsed_meta {
        let is_dir = meta.files.len() > 1 || meta.files.first().is_some_and(|f| f.path.contains('/'));
        let mut paths = Vec::with_capacity(meta.files.len());
        for f in &meta.files {
            let parts: Vec<String> = if is_dir {
                let mut v = vec![meta.name.clone()];
                v.extend(f.path.split('/').map(ToOwned::to_owned));
                v
            } else {
                vec![f.path.clone()]
            };
            paths.push(path_policy::validate_relative_path(&parts)?);
        }
        return Ok(paths);
    }
    Ok(Vec::new())
}

fn prepare_destination_with(
    dest_dir: &Path,
    job: &DownloadJob,
    info: Option<&TorrentJobInfo>,
    parsed_meta: Option<&TorrentMetadata>,
) -> Result<DestinationPreparation, TorrentError> {
    let dir_meta = std::fs::symlink_metadata(dest_dir).map_err(|_| {
        TorrentError::Engine(
            "The destination folder does not exist, is not writable, or is unavailable.".into(),
        )
    })?;
    if dir_meta.file_type().is_symlink() || !dir_meta.is_dir() {
        return Err(TorrentError::Engine(
            "The destination folder does not exist, is not writable, or is unavailable.".into(),
        ));
    }

    let control_path = resolve_control_path(dest_dir, info, parsed_meta);
    if let Some(ref ctrl_path) = control_path {
        if let Some(name) = ctrl_path.file_name().and_then(|s| s.to_str()) {
            path_policy::validate_component(name)?;
        }
    }
    let is_torrent_resume = job
        .persisted
        .metadata
        .get("torrentResume")
        .is_some_and(|v| v == "true");
    let is_share_seed = job
        .persisted
        .metadata
        .get("torrentShareSeed")
        .is_some_and(|v| v == "true");

    let mut control_exists = false;
    if let Some(ref ctrl_path) = control_path {
        match std::fs::symlink_metadata(ctrl_path) {
            Ok(ctrl_meta) => {
                if ctrl_meta.file_type().is_symlink() || !ctrl_meta.is_file() {
                    return Err(TorrentError::UnsafePath(
                        "control file path is a symbolic link or non-regular file".into(),
                    ));
                }
                control_exists = true;
                let expected_hash = info
                    .map(|i| i.metadata.info_hash.as_str())
                    .or_else(|| parsed_meta.map(|m| m.info_hash.as_str()));
                let hash_matches = expected_hash.is_some_and(|expected| {
                    read_control_file_info_hash(ctrl_path)
                        .is_some_and(|h| h.eq_ignore_ascii_case(expected))
                });
                if !is_torrent_resume || !hash_matches {
                    return Err(TorrentError::Engine(
                        "The destination folder already has an incomplete aria2 torrent session. Resume the existing task or choose another folder."
                            .into(),
                    ));
                }
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            Err(e) => return Err(TorrentError::Io(e)),
        }
    }

    let dest_root_and_kind: Option<(PathBuf, bool)> = if let Some(info) = info {
        path_policy::validate_component(&info.output.root_name)?;
        Some((dest_dir.join(&info.output.root_name), info.output.is_directory))
    } else if let Some(meta) = parsed_meta {
        path_policy::validate_component(&meta.name)?;
        let is_dir = meta.files.len() > 1 || meta.files.first().is_some_and(|f| f.path.contains('/'));
        Some((dest_dir.join(&meta.name), is_dir))
    } else {
        None
    };

    let mut should_verify_existing = false;
    if let Some((destination_path, expected_is_dir)) = dest_root_and_kind {
        match std::fs::symlink_metadata(&destination_path) {
            Ok(dest_meta) => {
                if dest_meta.file_type().is_symlink() {
                    return Err(TorrentError::UnsafePath(
                        "destination folder or file is a symbolic link".into(),
                    ));
                }
                if !control_exists {
                    let actual_is_dir = dest_meta.is_dir();
                    if (is_torrent_resume || is_share_seed) && actual_is_dir == expected_is_dir {
                        // Seeding-reboot (aria2 deleted .aria2 on completion) or <1s crash
                        // before first .aria2 flush: keep existing data and verify in place.
                        should_verify_existing = true;
                    } else if actual_is_dir {
                        let is_empty = std::fs::read_dir(&destination_path)
                            .map(|mut it| it.next().is_none())
                            .unwrap_or(false);
                        if !job.persisted.allow_overwrite || !is_empty {
                            return Err(TorrentError::Engine(
                                "The destination file or folder already exists. Choose another name or remove the old data manually."
                                    .into(),
                            ));
                        }
                        let _ = std::fs::remove_dir(&destination_path);
                    } else {
                        if !job.persisted.allow_overwrite {
                            return Err(TorrentError::Engine(
                                "The destination file or folder already exists. Choose another name or remove the old data manually."
                                    .into(),
                            ));
                        }
                        let _ = std::fs::remove_file(&destination_path);
                    }
                }
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            Err(e) => return Err(TorrentError::Io(e)),
        }
    }

    let relative_paths = collect_relative_paths_for_check(job, info, parsed_meta)?;
    ensure_no_symlink_components(dest_dir, &relative_paths)?;

    Ok(DestinationPreparation {
        control_exists,
        should_verify_existing,
    })
}

fn verify_result_with(
    dest_dir: &Path,
    job: &DownloadJob,
    info: Option<&TorrentJobInfo>,
    parsed_meta: Option<&TorrentMetadata>,
) -> Result<(), TorrentError> {
    if let Some(info) = info {
        let selected = resolved_selected_indices(job, info)?;
        let selected_set: HashSet<i64> = selected.iter().copied().collect();
        let all_files_selected = !info.metadata.files.is_empty()
            && info
                .metadata
                .files
                .iter()
                .all(|f| selected_set.contains(&f.index));
        if all_files_selected {
            if let Some(ctrl_path) = resolve_control_path(dest_dir, Some(info), parsed_meta) {
                if std::fs::symlink_metadata(&ctrl_path).is_ok() {
                    return Err(TorrentError::Engine(
                        "Downloaded file verification failed: an incomplete aria2 session for this torrent was found in this folder."
                            .into(),
                    ));
                }
            }
        }

        let mut actual_total: u64 = 0;
        let mut expected_total: u64 = 0;
        let mut verified_count: usize = 0;

        for file in &info.metadata.files {
            if !selected_set.contains(&file.index) {
                continue;
            }
            let rel = info.output.relative_paths.get(&file.index).ok_or_else(|| {
                TorrentError::Engine(format!(
                    "Downloaded file verification failed: missing path for file {}",
                    file.index
                ))
            })?;
            let dest_rel = resolve_dest_relative_path(rel, file.index, info)?;
            ensure_no_symlink_components(dest_dir, std::slice::from_ref(&dest_rel))?;

            let full_path = dest_dir.join(&dest_rel);
            let meta = std::fs::symlink_metadata(&full_path).map_err(|_| {
                TorrentError::Engine(format!(
                    "Downloaded file verification failed: file not found: {}",
                    dest_rel.display()
                ))
            })?;
            if meta.file_type().is_symlink() || !meta.is_file() {
                return Err(TorrentError::Engine(format!(
                    "Downloaded file verification failed: file not found: {}",
                    dest_rel.display()
                )));
            }
            let expected_len = u64::try_from(file.length).map_err(|_| {
                TorrentError::Engine("Downloaded file verification failed: invalid file size".into())
            })?;
            if meta.len() != expected_len {
                return Err(TorrentError::Engine(format!(
                    "Downloaded file verification failed: size mismatch for \"{}\": expected {}, got {}",
                    dest_rel.display(),
                    expected_len,
                    meta.len()
                )));
            }
            actual_total = actual_total.saturating_add(meta.len());
            expected_total = expected_total.saturating_add(expected_len);
            verified_count += 1;
        }

        if verified_count != selected_set.len() || actual_total != expected_total {
            return Err(TorrentError::Engine(
                "Downloaded file verification failed: total size of selected files did not match"
                    .into(),
            ));
        }
        return Ok(());
    }

    if let Some(meta) = parsed_meta {
        let selected_u32: Option<HashSet<u32>> = extract_select_file(job).map(|s| {
            s.split(',')
                .filter_map(|p| p.trim().parse::<u32>().ok())
                .filter(|&i| i > 0)
                .collect()
        });
        let all_files_selected = selected_u32.as_ref().is_none_or(|sel| {
            !meta.files.is_empty() && meta.files.iter().all(|f| sel.contains(&f.index))
        });
        if all_files_selected {
            let ctrl_path = dest_dir.join(format!("{}.aria2", meta.name));
            if std::fs::symlink_metadata(&ctrl_path).is_ok() {
                return Err(TorrentError::Engine(
                    "Downloaded file verification failed: an incomplete aria2 session for this torrent was found in this folder."
                        .into(),
                ));
            }
        }
        let is_dir =
            meta.files.len() > 1 || meta.files.first().is_some_and(|f| f.path.contains('/'));
        let mut actual_total: u64 = 0;
        let mut expected_total: u64 = 0;
        let mut verified_count: usize = 0;
        for f in &meta.files {
            if let Some(ref sel) = selected_u32 {
                if !sel.contains(&f.index) {
                    continue;
                }
            }
            let parts: Vec<String> = if is_dir {
                let mut v = vec![meta.name.clone()];
                v.extend(f.path.split('/').map(ToOwned::to_owned));
                v
            } else {
                vec![f.path.clone()]
            };
            let dest_rel = path_policy::validate_relative_path(&parts)?;
            ensure_no_symlink_components(dest_dir, std::slice::from_ref(&dest_rel))?;
            let full_path = dest_dir.join(&dest_rel);
            let file_meta = std::fs::symlink_metadata(&full_path).map_err(|_| {
                TorrentError::Engine(format!(
                    "Downloaded file verification failed: file not found: {}",
                    dest_rel.display()
                ))
            })?;
            if file_meta.file_type().is_symlink() || !file_meta.is_file() {
                return Err(TorrentError::Engine(format!(
                    "Downloaded file verification failed: file not found: {}",
                    dest_rel.display()
                )));
            }
            if file_meta.len() != f.size_bytes {
                return Err(TorrentError::Engine(format!(
                    "Downloaded file verification failed: size mismatch for \"{}\": expected {}, got {}",
                    dest_rel.display(),
                    f.size_bytes,
                    file_meta.len()
                )));
            }
            actual_total = actual_total.saturating_add(file_meta.len());
            expected_total = expected_total.saturating_add(f.size_bytes);
            verified_count += 1;
        }
        if actual_total != expected_total
            || selected_u32
                .as_ref()
                .is_some_and(|sel| verified_count != sel.len())
        {
            return Err(TorrentError::Engine(
                "Downloaded file verification failed: total size of selected files did not match"
                    .into(),
            ));
        }
    }

    Ok(())
}

fn selected_total_bytes(
    job: &DownloadJob,
    info: Option<&TorrentJobInfo>,
    parsed_meta: Option<&TorrentMetadata>,
) -> Option<i64> {
    if let Some(info) = info {
        if let Ok(selected) = resolved_selected_indices(job, info) {
            let set: HashSet<i64> = selected.into_iter().collect();
            let sum: i64 = info
                .metadata
                .files
                .iter()
                .filter(|f| set.contains(&f.index))
                .map(|f| f.length.max(0))
                .fold(0i64, i64::saturating_add);
            return Some(sum);
        }
    }
    if let Some(meta) = parsed_meta {
        return i64::try_from(meta.total_size_bytes).ok();
    }
    job.persisted.expected_size
}

fn extract_select_file(job: &DownloadJob) -> Option<String> {
    if let Some(ref info) = job.persisted.torrent {
        if !info.selected_indices.is_empty() {
            let mut sorted = info.selected_indices.clone();
            sorted.sort_unstable();
            sorted.dedup();
            let valid: Vec<String> = sorted
                .into_iter()
                .filter(|&i| i > 0)
                .map(|i| i.to_string())
                .collect();
            if !valid.is_empty() {
                return Some(valid.join(","));
            }
        }
    }

    if let Some(ref indices) = job.persisted.selected_torrent_files {
        let mut sorted = indices.clone();
        sorted.sort_unstable();
        sorted.dedup();
        let valid: Vec<String> = sorted
            .into_iter()
            .filter(|&i| i > 0)
            .map(|i| i.to_string())
            .collect();
        if !valid.is_empty() {
            return Some(valid.join(","));
        }
    }

    job.persisted
        .metadata
        .get("selected_torrent_files")
        .or_else(|| job.persisted.metadata.get("selectedTorrentFiles"))
        .map(|s| s.trim())
        .filter(|s| {
            !s.is_empty()
                && s.split(',')
                    .all(|part| part.trim().parse::<u32>().is_ok_and(|n| n > 0))
        })
        .map(|s| {
            s.split(',')
                .map(str::trim)
                .collect::<Vec<_>>()
                .join(",")
        })
}

fn allocate_loopback_port() -> std::io::Result<u16> {
    let listener = TcpListener::bind("127.0.0.1:0")?;
    Ok(listener.local_addr()?.port())
}

struct TokioTorrentProcess(Child);

#[async_trait]
impl TorrentProcess for TokioTorrentProcess {
    async fn try_wait(&mut self) -> Result<Option<TorrentProcessExit>, TorrentError> {
        let status = self.0.try_wait()?;
        Ok(status.map(|s| TorrentProcessExit {
            exit_code: s.code(),
            success: s.success(),
        }))
    }

    async fn wait(&mut self) -> Result<TorrentProcessExit, TorrentError> {
        let status = self.0.wait().await?;
        Ok(TorrentProcessExit {
            exit_code: status.code(),
            success: status.success(),
        })
    }

    async fn kill(&mut self) -> Result<(), TorrentError> {
        self.0.kill().await?;
        Ok(())
    }
}

async fn shutdown_process(
    process: &mut dyn TorrentProcess,
    rpc: Option<&dyn TorrentRpcClient>,
    force: bool,
) -> Option<TorrentProcessExit> {
    if let Ok(Some(exit)) = process.try_wait().await {
        return Some(exit);
    }

    if let Some(client) = rpc {
        if force {
            let _ = client.force_shutdown().await;
        } else {
            let _ = client.shutdown().await;
        }
    }

    let wait_budget = if force {
        Duration::from_secs(1)
    } else {
        Duration::from_secs(5)
    };

    match tokio::time::timeout(wait_budget, process.wait()).await {
        Ok(Ok(exit)) => Some(exit),
        Ok(Err(_)) | Err(_) => {
            let _ = process.kill().await;
            process.wait().await.ok()
        }
    }
}

#[derive(Clone)]
struct Aria2RpcClient {
    url: String,
    token: String,
    http: reqwest::Client,
}

impl Aria2RpcClient {
    fn new(port: u16, secret: String) -> Result<Self, TorrentError> {
        let http = reqwest::Client::builder()
            .no_proxy()
            .timeout(Duration::from_secs(5))
            .build()
            .map_err(|e| TorrentError::Engine(format!("failed to build RPC HTTP client: {e}")))?;

        Ok(Self {
            url: format!("http://127.0.0.1:{port}/jsonrpc"),
            token: format!("token:{secret}"),
            http,
        })
    }

    async fn call(&self, method: &str, params: Vec<Value>) -> Result<Value, TorrentRpcError> {
        let body = json!({
            "jsonrpc": "2.0",
            "id": Uuid::new_v4().to_string(),
            "method": method,
            "params": params,
        });

        let resp = self
            .http
            .post(&self.url)
            .json(&body)
            .send()
            .await
            .map_err(|e| TorrentRpcError::Transport(format!("RPC request failed: {e}")))?;

        let payload: Value = resp
            .json()
            .await
            .map_err(|e| TorrentRpcError::Transport(format!("RPC invalid JSON: {e}")))?;

        if let Some(err) = payload.get("error") {
            let msg = err
                .get("message")
                .and_then(|v| v.as_str())
                .unwrap_or("unknown aria2 RPC error");
            return Err(TorrentRpcError::Protocol(msg.to_string()));
        }

        payload
            .get("result")
            .cloned()
            .ok_or_else(|| {
                TorrentRpcError::Protocol("missing 'result' in aria2 RPC response".into())
            })
    }
}

#[async_trait]
impl TorrentRpcClient for Aria2RpcClient {
    async fn get_version(&self) -> Result<(), TorrentRpcError> {
        let _ = self.call("aria2.getVersion", vec![json!(self.token)]).await?;
        Ok(())
    }

    async fn add_torrent(
        &self,
        torrent_base64: &str,
        options: Value,
    ) -> Result<String, TorrentRpcError> {
        let result = self
            .call(
                "aria2.addTorrent",
                vec![json!(self.token), json!(torrent_base64), json!([]), options],
            )
            .await?;
        result.as_str().map(str::to_string).ok_or_else(|| {
            TorrentRpcError::Protocol("aria2.addTorrent did not return a GID".into())
        })
    }

    async fn add_uri(&self, uri: &str, options: Value) -> Result<String, TorrentRpcError> {
        let result = self
            .call(
                "aria2.addUri",
                vec![json!(self.token), json!([uri]), options],
            )
            .await?;
        result.as_str().map(str::to_string).ok_or_else(|| {
            TorrentRpcError::Protocol("aria2.addUri did not return a GID".into())
        })
    }

    async fn tell_status(&self, gid: &str) -> Result<Aria2StatusSnapshot, TorrentRpcError> {
        let keys = json!([
            "gid",
            "status",
            "totalLength",
            "completedLength",
            "uploadLength",
            "downloadSpeed",
            "uploadSpeed",
            "connections",
            "numSeeders",
            "seeder",
            "errorCode",
            "errorMessage",
            "verifyIntegrityPending",
            "followedBy"
        ]);
        let result = self
            .call(
                "aria2.tellStatus",
                vec![json!(self.token), json!(gid), keys],
            )
            .await?;
        Ok(Aria2StatusSnapshot::from_json(&result))
    }

    async fn pause(&self, gid: &str) -> Result<(), TorrentRpcError> {
        let _ = self
            .call("aria2.pause", vec![json!(self.token), json!(gid)])
            .await?;
        Ok(())
    }

    async fn remove(&self, gid: &str) -> Result<(), TorrentRpcError> {
        let _ = self
            .call("aria2.remove", vec![json!(self.token), json!(gid)])
            .await?;
        Ok(())
    }

    async fn force_remove(&self, gid: &str) -> Result<(), TorrentRpcError> {
        let _ = self
            .call("aria2.forceRemove", vec![json!(self.token), json!(gid)])
            .await?;
        Ok(())
    }

    async fn save_session(&self) -> Result<(), TorrentRpcError> {
        let _ = self
            .call("aria2.saveSession", vec![json!(self.token)])
            .await?;
        Ok(())
    }

    async fn shutdown(&self) -> Result<(), TorrentRpcError> {
        let _ = self
            .call("aria2.shutdown", vec![json!(self.token)])
            .await?;
        Ok(())
    }

    async fn force_shutdown(&self) -> Result<(), TorrentRpcError> {
        let _ = self
            .call("aria2.forceShutdown", vec![json!(self.token)])
            .await?;
        Ok(())
    }
}

#[derive(Debug, Clone, Default)]
pub struct Aria2StatusSnapshot {
    pub status: String,
    pub total_length: u64,
    pub completed_length: u64,
    pub upload_length: u64,
    pub download_speed: u64,
    pub upload_speed: u64,
    pub connections: u32,
    pub num_seeders: u32,
    pub seeder: bool,
    pub error_code: Option<i32>,
    pub error_message: Option<String>,
    pub verify_pending: bool,
    pub followed_by: Vec<String>,
}

impl Aria2StatusSnapshot {
    fn from_json(v: &Value) -> Self {
        let parse_u64 = |key: &str| -> u64 {
            v.get(key)
                .and_then(|x| {
                    x.as_str()
                        .and_then(|s| s.parse::<u64>().ok())
                        .or_else(|| x.as_u64())
                })
                .unwrap_or(0)
        };
        let parse_u32 = |key: &str| -> u32 {
            v.get(key)
                .and_then(|x| {
                    x.as_str()
                        .and_then(|s| s.parse::<u32>().ok())
                        .or_else(|| x.as_u64().and_then(|n| u32::try_from(n).ok()))
                })
                .unwrap_or(0)
        };
        let parse_bool = |key: &str| -> bool {
            v.get(key)
                .and_then(|x| {
                    x.as_bool()
                        .or_else(|| x.as_str().map(|s| s.eq_ignore_ascii_case("true")))
                })
                .unwrap_or(false)
        };

        let error_code = v.get("errorCode").and_then(|x| {
            x.as_str()
                .and_then(|s| s.parse::<i32>().ok())
                .or_else(|| x.as_i64().and_then(|n| i32::try_from(n).ok()))
        });

        let followed_by = v
            .get("followedBy")
            .and_then(|x| x.as_array())
            .map(|arr| {
                arr.iter()
                    .filter_map(|item| item.as_str().map(str::to_string))
                    .collect()
            })
            .unwrap_or_default();

        Self {
            status: v
                .get("status")
                .and_then(|x| x.as_str())
                .unwrap_or("unknown")
                .to_string(),
            total_length: parse_u64("totalLength"),
            completed_length: parse_u64("completedLength"),
            upload_length: parse_u64("uploadLength"),
            download_speed: parse_u64("downloadSpeed"),
            upload_speed: parse_u64("uploadSpeed"),
            connections: parse_u32("connections"),
            num_seeders: parse_u32("numSeeders"),
            seeder: parse_bool("seeder"),
            error_code,
            error_message: v
                .get("errorMessage")
                .and_then(|x| x.as_str())
                .map(str::to_string),
            verify_pending: parse_bool("verifyIntegrityPending"),
            followed_by,
        }
    }

    pub fn is_error(&self) -> bool {
        self.status == "error" || self.error_code.is_some_and(|c| c != 0)
    }

    fn is_seeding_for_config(&self, seed_after_download: bool) -> bool {
        if !seed_after_download || self.verify_pending {
            return false;
        }
        let done_downloading =
            self.total_length > 0 && self.completed_length >= self.total_length;
        self.status == "active" && (self.seeder || done_downloading)
    }

    fn to_engine_progress(&self, is_seeding: bool) -> DownloadEngineProgress {
        let total = (self.total_length > 0).then_some(self.total_length as i64);
        let speed = (self.download_speed > 0).then_some(self.download_speed as f64);
        let upload_speed = (self.upload_speed > 0).then_some(self.upload_speed as f64);

        let eta = if is_seeding || self.status == "complete" {
            Some(0.0)
        } else if let Some(spd) = speed {
            if self.total_length > self.completed_length && spd > 0.0 {
                Some((self.total_length - self.completed_length) as f64 / spd)
            } else {
                None
            }
        } else {
            None
        };

        let share_ratio = if self.total_length > 0 {
            Some(self.upload_length as f64 / self.total_length as f64)
        } else {
            None
        };

        let stage = if is_seeding {
            "seeding"
        } else if self.verify_pending {
            "verifying"
        } else if self.completed_length == 0 && self.connections == 0 {
            "waiting_for_peers"
        } else {
            "downloading"
        };

        DownloadEngineProgress {
            bytes_downloaded: self.completed_length as i64,
            total_bytes: total,
            speed,
            eta,
            stage: Some(stage.to_string()),
            indeterminate: self.total_length == 0,
            upload_speed,
            peer_count: Some(self.connections),
            seeder_count: Some(self.num_seeders),
            uploaded_bytes: Some(self.upload_length as i64),
            seed_ratio: share_ratio,
            ..Default::default()
        }
    }
}
