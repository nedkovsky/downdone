//! BitTorrent download engine powered by `aria2c` over loopback JSON-RPC,
//! plus magnet metadata resolution and metadata cache management.

use super::{
    bencode::MAX_BENCODE_BYTES,
    network::{prepare_magnet_for_aria2, prepare_torrent_for_aria2},
    parser::{parse_magnet_uri, parse_torrent_bytes, TorrentMetadata},
    TorrentError,
};
use crate::{
    downloads::engine::{
        DownloadEngine, DownloadEngineProgress, DownloadExecutionOutcome, JobControl, ProgressSink,
    },
    http::SafeHttpProxy,
    models::download_job::{DownloadEngineKind, DownloadJob, TorrentPrivacyModes},
};
use async_trait::async_trait;
use base64::Engine as _;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{
    collections::HashMap,
    net::TcpListener,
    path::{Path, PathBuf},
    process::Stdio,
    sync::{Arc, RwLock},
    time::{Duration, Instant},
};
use tokio::{
    process::{Child, Command},
    sync::{watch, Mutex},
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

pub struct TorrentDownloadEngine {
    aria2_path: PathBuf,
    config: Arc<RwLock<TorrentRuntimeConfig>>,
    stop_seeding_senders: Arc<Mutex<HashMap<Uuid, watch::Sender<bool>>>>,
}

impl TorrentDownloadEngine {
    pub fn new(aria2_path: PathBuf, config: TorrentRuntimeConfig) -> Self {
        Self {
            aria2_path,
            config: Arc::new(RwLock::new(config)),
            stop_seeding_senders: Arc::new(Mutex::new(HashMap::new())),
        }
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
}

#[async_trait]
impl DownloadEngine for TorrentDownloadEngine {
    fn kind(&self) -> DownloadEngineKind {
        DownloadEngineKind::Torrent
    }

    fn supports_pause(&self, _job: &DownloadJob) -> bool {
        true
    }

    async fn stop_seeding(&self, job_id: Uuid) {
        let guard = self.stop_seeding_senders.lock().await;
        if let Some(tx) = guard.get(&job_id) {
            let _ = tx.send(true);
        }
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

        let outcome = self.execute_inner(job, control, &mut stop_rx, on_progress).await;

        self.stop_seeding_senders.lock().await.remove(&job_id);
        outcome
    }
}

enum ResolvedSource {
    TorrentBytes {
        bytes: Vec<u8>,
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
            _ = control.paused() => return DownloadExecutionOutcome::Paused,
            resolved = resolve_job_source(job) => match resolved {
                Ok(source) => source,
                Err(err) => return DownloadExecutionOutcome::Failed(err.to_string()),
            },
        };

        let dest_dir = match resolve_dest_dir(job).await {
            Ok(d) => d,
            Err(e) => return DownloadExecutionOutcome::Failed(e.to_string()),
        };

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

        let args = build_aria2_args(&config, rpc_port, &rpc_secret, &dest_dir, is_private);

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

        let mut child = match cmd.spawn() {
            Ok(c) => c,
            Err(e) => {
                return DownloadExecutionOutcome::Failed(format!(
                    "failed to launch aria2c: {e}"
                ))
            }
        };

        let rpc = match Aria2RpcClient::new(rpc_port, rpc_secret) {
            Ok(c) => c,
            Err(e) => {
                shutdown_child(&mut child, None, true).await;
                return DownloadExecutionOutcome::Failed(e.to_string());
            }
        };

        if let Err(e) = rpc.wait_ready(&control, Duration::from_secs(10)).await {
            shutdown_child(&mut child, Some(&rpc), true).await;
            if control.is_cancelled() {
                return DownloadExecutionOutcome::Cancelled;
            }
            return DownloadExecutionOutcome::Failed(format!(
                "aria2c RPC did not become ready: {e}"
            ));
        }

        let mut add_options = serde_json::Map::new();
        add_options.insert(
            "dir".to_string(),
            Value::String(dest_dir.to_string_lossy().into_owned()),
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
                shutdown_child(&mut child, Some(&rpc), true).await;
                return DownloadExecutionOutcome::Failed(format!(
                    "aria2 failed to add torrent: {e}"
                ));
            }
        };

        let mut consecutive_rpc_errors: u32 = 0;

        loop {
            if control.is_cancelled() {
                let _ = rpc.force_remove(&gid).await;
                shutdown_child(&mut child, Some(&rpc), true).await;
                return DownloadExecutionOutcome::Cancelled;
            }

            if control.is_paused() {
                let _ = rpc.pause(&gid).await;
                let _ = rpc.save_session().await;
                shutdown_child(&mut child, Some(&rpc), false).await;
                return DownloadExecutionOutcome::Paused;
            }

            if *stop_seeding_rx.borrow() {
                let _ = rpc.remove(&gid).await;
                shutdown_child(&mut child, Some(&rpc), false).await;
                return DownloadExecutionOutcome::Completed;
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

                    let is_seeding = status.is_seeding();
                    let mut progress = status.to_engine_progress(is_seeding);
                    progress.torrent_privacy = Some(config.privacy_modes());
                    on_progress(progress);

                    if status.is_error() {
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
                        shutdown_child(&mut child, Some(&rpc), true).await;
                        return DownloadExecutionOutcome::Failed(msg);
                    }

                    if status.status == "complete" && !is_seeding && !status.verify_pending {
                        shutdown_child(&mut child, Some(&rpc), false).await;
                        return DownloadExecutionOutcome::Completed;
                    }

                    if status.status == "removed" {
                        shutdown_child(&mut child, Some(&rpc), false).await;
                        return if *stop_seeding_rx.borrow() {
                            DownloadExecutionOutcome::Completed
                        } else {
                            DownloadExecutionOutcome::Cancelled
                        };
                    }
                }
                Err(e) => {
                    consecutive_rpc_errors += 1;
                    if let Ok(Some(_)) = child.try_wait() {
                        if *stop_seeding_rx.borrow() {
                            return DownloadExecutionOutcome::Completed;
                        }
                        return DownloadExecutionOutcome::Failed(format!(
                            "aria2c exited unexpectedly: {e}"
                        ));
                    }
                    if consecutive_rpc_errors >= 20 {
                        shutdown_child(&mut child, Some(&rpc), true).await;
                        return DownloadExecutionOutcome::Failed(format!(
                            "lost connection to aria2 RPC: {e}"
                        ));
                    }
                }
            }

            tokio::select! {
                _ = control.cancelled() => {
                    let _ = rpc.force_remove(&gid).await;
                    shutdown_child(&mut child, Some(&rpc), true).await;
                    return DownloadExecutionOutcome::Cancelled;
                }
                _ = control.paused() => {
                    let _ = rpc.pause(&gid).await;
                    let _ = rpc.save_session().await;
                    shutdown_child(&mut child, Some(&rpc), false).await;
                    return DownloadExecutionOutcome::Paused;
                }
                res = stop_seeding_rx.changed() => {
                    if res.is_ok() && *stop_seeding_rx.borrow() {
                        let _ = rpc.remove(&gid).await;
                        shutdown_child(&mut child, Some(&rpc), false).await;
                        return DownloadExecutionOutcome::Completed;
                    }
                }
                _ = tokio::time::sleep(Duration::from_millis(500)) => {}
            }
        }
    }
}

async fn resolve_job_source(job: &DownloadJob) -> Result<ResolvedSource, TorrentError> {
    // 1. Check explicit `.torrent` file path in metadata or source_path
    let candidate_file = job
        .persisted
        .metadata
        .get("torrentFilePath")
        .or_else(|| job.persisted.metadata.get("torrent_file_path"))
        .map(String::as_str)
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
                let (bytes, is_private) = prepare_torrent_for_aria2(&bytes, expected).await?;
                return Ok(ResolvedSource::TorrentBytes { bytes, is_private });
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

async fn resolve_dest_dir(job: &DownloadJob) -> Result<PathBuf, TorrentError> {
    let local = PathBuf::from(&job.persisted.local_path);
    let target = if local.is_dir() {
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

    tokio::fs::create_dir_all(&target).await?;
    Ok(target)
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

async fn shutdown_child(child: &mut Child, rpc: Option<&Aria2RpcClient>, force: bool) {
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

    if tokio::time::timeout(wait_budget, child.wait())
        .await
        .is_err()
    {
        let _ = child.kill().await;
        let _ = child.wait().await;
    }
}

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

    async fn wait_ready(
        &self,
        control: &JobControl,
        timeout: Duration,
    ) -> Result<(), TorrentError> {
        let deadline = Instant::now() + timeout;
        let mut last_err = "timed out".to_string();

        while Instant::now() < deadline {
            if control.is_cancelled() {
                return Err(TorrentError::Engine("cancelled".into()));
            }
            match self.call("aria2.getVersion", vec![json!(self.token)]).await {
                Ok(_) => return Ok(()),
                Err(e) => {
                    last_err = e.to_string();
                    tokio::time::sleep(Duration::from_millis(150)).await;
                }
            }
        }

        Err(TorrentError::Timeout(last_err))
    }

    async fn add_torrent(
        &self,
        torrent_base64: &str,
        options: Value,
    ) -> Result<String, TorrentError> {
        let result = self
            .call(
                "aria2.addTorrent",
                vec![json!(self.token), json!(torrent_base64), json!([]), options],
            )
            .await?;
        result
            .as_str()
            .map(str::to_string)
            .ok_or_else(|| TorrentError::Engine("aria2.addTorrent did not return a GID".into()))
    }

    async fn add_uri(&self, uri: &str, options: Value) -> Result<String, TorrentError> {
        let result = self
            .call(
                "aria2.addUri",
                vec![json!(self.token), json!([uri]), options],
            )
            .await?;
        result
            .as_str()
            .map(str::to_string)
            .ok_or_else(|| TorrentError::Engine("aria2.addUri did not return a GID".into()))
    }

    async fn tell_status(&self, gid: &str) -> Result<Aria2StatusSnapshot, TorrentError> {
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

    async fn pause(&self, gid: &str) -> Result<(), TorrentError> {
        let _ = self
            .call("aria2.pause", vec![json!(self.token), json!(gid)])
            .await?;
        Ok(())
    }

    async fn remove(&self, gid: &str) -> Result<(), TorrentError> {
        let _ = self
            .call("aria2.remove", vec![json!(self.token), json!(gid)])
            .await?;
        Ok(())
    }

    async fn force_remove(&self, gid: &str) -> Result<(), TorrentError> {
        let _ = self
            .call("aria2.forceRemove", vec![json!(self.token), json!(gid)])
            .await?;
        Ok(())
    }

    async fn save_session(&self) -> Result<(), TorrentError> {
        let _ = self
            .call("aria2.saveSession", vec![json!(self.token)])
            .await?;
        Ok(())
    }

    async fn shutdown(&self) -> Result<(), TorrentError> {
        let _ = self
            .call("aria2.shutdown", vec![json!(self.token)])
            .await?;
        Ok(())
    }

    async fn force_shutdown(&self) -> Result<(), TorrentError> {
        let _ = self
            .call("aria2.forceShutdown", vec![json!(self.token)])
            .await?;
        Ok(())
    }

    async fn call(&self, method: &str, params: Vec<Value>) -> Result<Value, TorrentError> {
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
            .map_err(|e| TorrentError::Engine(format!("RPC request failed: {e}")))?;

        let payload: Value = resp
            .json()
            .await
            .map_err(|e| TorrentError::Engine(format!("RPC invalid JSON: {e}")))?;

        if let Some(err) = payload.get("error") {
            let msg = err
                .get("message")
                .and_then(|v| v.as_str())
                .unwrap_or("unknown aria2 RPC error");
            return Err(TorrentError::Engine(msg.to_string()));
        }

        payload
            .get("result")
            .cloned()
            .ok_or_else(|| TorrentError::Engine("missing 'result' in aria2 RPC response".into()))
    }
}

#[derive(Debug, Clone)]
struct Aria2StatusSnapshot {
    status: String,
    total_length: u64,
    completed_length: u64,
    upload_length: u64,
    download_speed: u64,
    upload_speed: u64,
    connections: u32,
    num_seeders: u32,
    seeder: bool,
    error_code: Option<i32>,
    error_message: Option<String>,
    verify_pending: bool,
    followed_by: Vec<String>,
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

    fn is_error(&self) -> bool {
        self.status == "error" || self.error_code.is_some_and(|c| c != 0)
    }

    fn is_seeding(&self) -> bool {
        let done_downloading =
            self.total_length > 0 && self.completed_length >= self.total_length;
        (self.status == "complete" && self.seeder)
            || (self.status == "active" && (self.seeder || done_downloading))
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
