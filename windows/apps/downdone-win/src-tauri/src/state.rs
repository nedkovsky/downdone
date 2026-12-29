use crate::{
    dto::{CommandError, OAuthPendingResultDto, PendingOpenTargetDto},
    settings::{AppSettings, AppSettingsStore, P2pConnectivitySettings},
};
use async_trait::async_trait;
use chrono::{DateTime, Utc};
use downdone_core::{
    archive::{
        ArchiveExtractionDownloadEngine, ArchiveExtractionPlanStore, ArchiveIndexCache,
        ArchiveSessionManager,
    },
    cloud::{
        account_manager::{account_from_record, classify_preflight_failure, Account, AccountManager, RemoteConnection},
        coordinator::{
            Clock, CloudCredentialCoordinator, CoordinatorConfig, PreflightFailure,
            PreflightRefreshResult, SystemClock, TokenRefreshProvider,
        },
        icloud::{self, ICloudDownloadEngine},
        providers::{CloudAccountCredentials, CloudProviderKind},
        rclone_config::{extract_token_json_from_config, RcloneRemoteConfig},
        runtime_session::{DefaultLivenessChecker, RcloneRuntimeSession},
    },
    dependencies::{DependencyManager, HostArch, UserPathStore},
    downloads::{
        cleanup_rclone_job_partials, is_resumable_rclone_job,
        prepare_rclone_session_for_termination, DownloadEngine, DownloadExecutionOutcome,
        DownloadManager, DownloadManagerConfig, JobControl, LinkReplacementVerifySession,
        ProgressSink, RcloneDownloadEngine,
    },
    http::{
        link_replacement::DownloadLinkReplacementVerifier, Aria2DownloadEngine, Aria2PathResolver,
        CloudPublicDownloadEngine, PublicHttpDownloadEngine, SafeHttpProxy,
    },
    lan::manager::{LanIdentity, LanShareManager},
    media::{
        MediaCookieStore, MediaError, MediaExportOptions, MediaMetadataCache, MediaProxyFactory,
        MediaProxyGuard, MediaService, MediaToolPaths, YtdlpDownloadEngine,
    },
    models::{
        account::AccountSource,
        download_job::{DownloadEngineKind, DownloadJob, DownloadStatus, TorrentSettings},
    },
    p2p::{P2pReceiveSession, P2pResumeStore},
    platform::{
        ApplicationPathsProvider, DependencyLocating, ProcessRunning, SecretStore, SleepProtecting,
    },
    preview::{
        cache::PreviewCache,
        reader::{CloudExecutionContext, CloudPreviewContextProvider, RemoteFileReader},
        service::PreviewService,
        PreviewError,
    },
    rclone::{RcloneConfigMode, RcloneService, StorageItem},
    spaces::{
        SecretStoreSpaceKeyStore, SharedSpaceInviteLink, SharedSpaceStore, SpaceDeviceIdentity,
    },
    stores::{AccountStore, DownloadHistoryStore},
    torrent::{TorrentDownloadEngine, TorrentRuntimeConfig},
};
use std::{
    collections::{BTreeMap, HashMap, VecDeque},
    path::PathBuf,
    sync::{Arc, Mutex, RwLock},
    time::Duration,
};
use uuid::Uuid;

pub fn component_user_path_key(id_or_key: &str) -> Option<&'static str> {
    match id_or_key {
        "rclone" | "rcloneCustomPath" => Some("rcloneCustomPath"),
        "aria2" | "aria2CustomPath" => Some("aria2CustomPath"),
        "yt-dlp" | "ytDlpCustomPath" => Some("ytDlpCustomPath"),
        "ffmpeg" | "ffmpegCustomPath" => Some("ffmpegCustomPath"),
        "ffprobe" | "ffprobeCustomPath" => Some("ffprobeCustomPath"),
        "quickjs" | "quickJSCustomPath" => Some("quickJSCustomPath"),
        _ => None,
    }
}

pub fn component_id_for_user_path_key(key: &str) -> Option<&'static str> {
    match key {
        "rcloneCustomPath" => Some("rclone"),
        "aria2CustomPath" => Some("aria2"),
        "ytDlpCustomPath" => Some("yt-dlp"),
        "ffmpegCustomPath" => Some("ffmpeg"),
        "ffprobeCustomPath" => Some("ffprobe"),
        "quickJSCustomPath" => Some("quickjs"),
        _ => None,
    }
}

pub fn default_hostname() -> String {
    std::env::var("COMPUTERNAME")
        .ok()
        .filter(|v| !v.trim().is_empty())
        .or_else(|| {
            std::env::var("HOSTNAME")
                .ok()
                .filter(|v| !v.trim().is_empty())
        })
        .unwrap_or_else(|| "DownDone PC".into())
}

pub struct SettingsUserPathStore {
    pub settings: Arc<RwLock<AppSettings>>,
    pub store: Arc<AppSettingsStore>,
}
impl UserPathStore for SettingsUserPathStore {
    fn get(&self, key: &str) -> Option<PathBuf> {
        let guard = self.settings.read().unwrap_or_else(|e| e.into_inner());
        let map = &guard.custom_component_paths;
        let value = map
            .get(key)
            .filter(|v| !v.trim().is_empty())
            .or_else(|| {
                component_user_path_key(key)
                    .and_then(|canonical| map.get(canonical))
                    .filter(|v| !v.trim().is_empty())
            })
            .or_else(|| {
                component_id_for_user_path_key(key)
                    .and_then(|legacy_id| map.get(legacy_id))
                    .filter(|v| !v.trim().is_empty())
            });
        value.map(PathBuf::from)
    }
    fn set(&self, key: &str, path: Option<PathBuf>) {
        let mut settings = self.settings.write().unwrap_or_else(|e| e.into_inner());
        let mut updated = settings.clone();
        let canonical_key = component_user_path_key(key).unwrap_or(key);
        if let Some(legacy_id) = component_id_for_user_path_key(canonical_key) {
            updated.custom_component_paths.remove(legacy_id);
        }
        if let Some(path) = path.filter(|p| !p.as_os_str().is_empty()) {
            updated
                .custom_component_paths
                .insert(canonical_key.into(), path.to_string_lossy().into_owned());
        } else {
            updated.custom_component_paths.remove(canonical_key);
            updated.custom_component_paths.remove(key);
        }
        match self.store.save(&updated) {
            Ok(()) => *settings = updated,
            Err(e) => tracing::warn!("Could not persist component path: {e}"),
        }
    }
}
fn backend(provider: &str) -> Option<(&'static str, BTreeMap<String, String>)> {
    let kind = match provider {
        "google-drive" => CloudProviderKind::GoogleDrive,
        "dropbox" => CloudProviderKind::Dropbox,
        "onedrive" => CloudProviderKind::Onedrive,
        "yandex-disk" => return Some(("yandex", BTreeMap::new())),
        _ => return None,
    };
    let profile = kind.profile();
    Some((profile.backend_type, profile.default_options))
}
pub struct RcloneTokenRefreshProvider {
    pub dependencies: Arc<DependencyManager>,
    pub accounts: AccountStore,
    pub runner: Arc<dyn ProcessRunning>,
    pub session: Arc<RcloneRuntimeSession>,
}
#[async_trait]
impl TokenRefreshProvider for RcloneTokenRefreshProvider {
    async fn refresh(
        &self,
        id: Uuid,
        credentials: &CloudAccountCredentials,
    ) -> PreflightRefreshResult {
        let Some(path) = self.dependencies.sync_candidate_path("rclone") else {
            return PreflightRefreshResult::Failed(PreflightFailure::Network);
        };
        let Some(record) = self
            .accounts
            .load()
            .ok()
            .and_then(|v| v.into_iter().find(|r| r.id == id))
        else {
            return PreflightRefreshResult::Failed(PreflightFailure::InvalidGrant);
        };
        let Some((backend, mut options)) = backend(&record.provider_id) else {
            return PreflightRefreshResult::Failed(PreflightFailure::InvalidGrant);
        };
        options.extend(credentials.options.clone());
        if let Some(v) = &credentials.client_id {
            options.insert("client_id".into(), v.clone());
        }
        if let Some(v) = &credentials.client_secret {
            options.insert("client_secret".into(), v.clone());
        }
        let config = RcloneRemoteConfig {
            remote_name: record.remote_name.clone(),
            backend_type: backend.into(),
            token_json: credentials.token.clone(),
            options,
        };
        let Some(temp) = config
            .render_ini()
            .ok()
            .and_then(|s| self.session.create_ephemeral_config(&s).ok())
        else {
            return PreflightRefreshResult::Failed(PreflightFailure::Network);
        };
        let args = vec![
            "about".into(),
            format!("{}:", record.remote_name),
            "--config".into(),
            temp.config_path().to_string_lossy().into_owned(),
        ];
        match self
            .runner
            .run(&path, &args, Duration::from_secs(60), None, None)
            .await
        {
            Ok(result) if result.exit_code == 0 && !result.timed_out => match temp
                .read_contents()
                .ok()
                .and_then(|s| extract_token_json_from_config(&s, &record.remote_name))
            {
                Some(token) if token != credentials.token => {
                    PreflightRefreshResult::Refreshed(token)
                }
                _ => PreflightRefreshResult::Unchanged,
            },
            Ok(result) => PreflightRefreshResult::Failed(classify_preflight_failure(
                &String::from_utf8_lossy(&result.stderr),
                result.timed_out,
                false,
            )),
            Err(_) => PreflightRefreshResult::Failed(PreflightFailure::Network),
        }
    }
}
fn mode_for_account(
    id: &str,
    accounts: &AccountStore,
    secrets: &dyn SecretStore,
    remotes: &[RemoteConnection],
) -> Result<RcloneConfigMode, CommandError> {
    if let Some(record) = accounts
        .load()
        .map_err(|e| CommandError::new("accounts", e.to_string()))?
        .into_iter()
        .find(|r| r.id.to_string() == id)
    {
        let secret = secrets
            .read_token(record.id)
            .map_err(|e| CommandError::new("credentials", e.to_string()))?
            .ok_or_else(|| CommandError::new("credentials", "Missing account credentials"))?;
        let credentials = serde_json::from_str(&secret)
            .map_err(|_| CommandError::new("credentials", "Invalid account credentials"))?;
        let (backend_type, _) = backend(&record.provider_id)
            .ok_or_else(|| CommandError::new("account", "Unsupported provider"))?;
        return Ok(RcloneConfigMode::ManagedCloud {
            remote_name: record.remote_name,
            backend_type: backend_type.into(),
            app_account_id: record.id,
            initial_credentials: credentials,
        });
    }
    if remotes
        .iter()
        .any(|r| r.name == id || format!("rclone:{}", r.name) == id)
    {
        Ok(RcloneConfigMode::Standard)
    } else {
        Err(CommandError::new("account", "Account not found"))
    }
}
pub struct DynamicRcloneDownloadEngine {
    pub dependencies: Arc<DependencyManager>,
    pub accounts: AccountStore,
    pub remotes: Arc<RwLock<Vec<RemoteConnection>>>,
    pub secrets: Arc<dyn SecretStore>,
    pub runner: Arc<dyn ProcessRunning>,
    pub session: Arc<RcloneRuntimeSession>,
    pub coordinator: Arc<CloudCredentialCoordinator>,
}
#[async_trait]
impl DownloadEngine for DynamicRcloneDownloadEngine {
    fn kind(&self) -> DownloadEngineKind {
        DownloadEngineKind::Rclone
    }

    fn supports_pause(&self, job: &DownloadJob) -> bool {
        is_resumable_rclone_job(job, self.dependencies.sync_candidate_path("aria2").is_some())
    }

    async fn prepare_for_termination(&self) {
        prepare_rclone_session_for_termination(&self.session).await;
    }

    async fn cancel_queued(&self, job: &DownloadJob) {
        cleanup_rclone_job_partials(&self.session, job);
    }

    fn cleanup_removed_job(&self, job: &DownloadJob) {
        cleanup_rclone_job_partials(&self.session, job);
    }

    async fn execute(
        &self,
        job: &DownloadJob,
        control: JobControl,
        progress: ProgressSink,
    ) -> DownloadExecutionOutcome {
        let Some(path) = self.dependencies.sync_candidate_path("rclone") else {
            return DownloadExecutionOutcome::Failed("rclone not found".into());
        };
        let mode = mode_for_account(
            &job.persisted.account_id,
            &self.accounts,
            self.secrets.as_ref(),
            &self.remotes.read().unwrap_or_else(|e| e.into_inner()),
        );
        let mode = match mode {
            Ok(mode) => mode,
            Err(e) => return DownloadExecutionOutcome::Failed(e.message),
        };
        RcloneDownloadEngine {
            rclone_path: path,
            runner: self.runner.clone(),
            session: self.session.clone(),
            coordinator: Some(self.coordinator.clone()),
            mode,
        }
        .execute(job, control, progress)
        .await
    }
}

pub fn safe_media_proxy_factory() -> MediaProxyFactory {
    Arc::new(|| {
        Box::pin(async {
            let proxy = SafeHttpProxy::start()
                .await
                .map_err(|e| MediaError::Io(format!("Failed to start safe HTTP proxy: {e}")))?;
            let url = proxy.proxy_url();
            Ok(MediaProxyGuard::with_cleanup(url, proxy))
        })
    })
}

pub struct DynamicYtdlpDownloadEngine {
    pub dependencies: Arc<DependencyManager>,
    pub cookies: Arc<MediaCookieStore>,
    pub cache: Arc<MediaMetadataCache>,
    pub proxy_factory: MediaProxyFactory,
    pub app_support_dir: PathBuf,
    pub temp_root: PathBuf,
    pub active_engines: Mutex<HashMap<Uuid, Arc<YtdlpDownloadEngine>>>,
}

impl DynamicYtdlpDownloadEngine {
    fn job_work_dir(&self, job_id: Uuid) -> PathBuf {
        self.app_support_dir
            .join("MediaWork")
            .join(job_id.to_string())
    }
}

#[async_trait]
impl DownloadEngine for DynamicYtdlpDownloadEngine {
    fn kind(&self) -> DownloadEngineKind {
        DownloadEngineKind::Ytdlp
    }

    fn supports_pause(&self, job: &DownloadJob) -> bool {
        if let Some(engine) = self
            .active_engines
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get(&job.persisted.id)
            .cloned()
        {
            return engine.supports_pause(job);
        }
        let meta = &job.persisted.metadata;
        if meta.contains_key("mediaLiveMinutes") || meta.contains_key("mediaLiveDurationSeconds") {
            return false;
        }
        !matches!(
            job.stage.as_deref(),
            Some("merging" | "converting" | "verifying" | "finishing")
        )
    }

    fn has_resumable_state(&self, job_id: Uuid) -> bool {
        let dir = self.job_work_dir(job_id);
        let Ok(entries) = std::fs::read_dir(dir) else {
            return false;
        };
        entries.flatten().any(|entry| {
            entry
                .file_name()
                .to_str()
                .is_some_and(|n| n.ends_with(".part") || n.ends_with(".ytdl"))
        })
    }

    fn cleanup_private_metadata(&self, job_id: Uuid) {
        let _ = std::fs::remove_dir_all(self.job_work_dir(job_id));
    }

    fn cleanup_removed_job(&self, job: &DownloadJob) {
        if matches!(job.persisted.status, DownloadStatus::Completed) {
            return;
        }
        if self
            .active_engines
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .contains_key(&job.persisted.id)
        {
            return;
        }
        let work_root = self.app_support_dir.join("MediaWork");
        let mut dir_names = vec![job.persisted.id.to_string()];
        if let Some(tid) = job
            .persisted
            .metadata
            .get("mediaTransferID")
            .and_then(|raw| Uuid::parse_str(raw.trim()).ok())
        {
            let tid_str = tid.to_string();
            if !dir_names.contains(&tid_str) {
                dir_names.push(tid_str);
            }
        }
        for name in dir_names {
            let candidate = work_root.join(&name);
            if let Ok(meta) = std::fs::symlink_metadata(&candidate) {
                if !meta.file_type().is_symlink() && meta.is_dir() {
                    let _ = std::fs::remove_dir_all(&candidate);
                }
            }
        }
    }

    async fn execute(
        &self,
        job: &DownloadJob,
        control: JobControl,
        progress: ProgressSink,
    ) -> DownloadExecutionOutcome {
        let is_photo_job = job
            .persisted
            .media_options_json
            .as_deref()
            .and_then(|raw| serde_json::from_str::<MediaExportOptions>(raw).ok())
            .map(|o| o.photo_index.is_some())
            .unwrap_or_else(|| job.persisted.metadata.contains_key("mediaPhotoIndex"));
        let yt_dlp = match self.dependencies.sync_candidate_path("yt-dlp") {
            Some(path) => path,
            None if is_photo_job => PathBuf::from("yt-dlp"),
            None => {
                return DownloadExecutionOutcome::Failed(
                    "yt-dlp executable was not found. Install yt-dlp or configure its path.".into(),
                );
            }
        };
        let tools = MediaToolPaths {
            yt_dlp,
            ffmpeg: self.dependencies.sync_candidate_path("ffmpeg"),
            ffprobe: self.dependencies.sync_candidate_path("ffprobe"),
            quickjs: self.dependencies.sync_candidate_path("quickjs"),
        };
        let service = Arc::new(
            MediaService::new(tools, self.cookies.clone(), self.cache.clone())
                .with_proxy_factory(self.proxy_factory.clone())
                .with_temp_root(self.temp_root.clone()),
        );
        let engine = Arc::new(YtdlpDownloadEngine::new(service, &self.app_support_dir));
        self.active_engines
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(job.persisted.id, engine.clone());
        let outcome = engine.execute(job, control, progress).await;
        self.active_engines
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(&job.persisted.id);
        outcome
    }
}

pub fn torrent_runtime_config(
    settings: &TorrentSettings,
    p2p_connectivity: P2pConnectivitySettings,
    proxy_url: Option<String>,
    force_indefinite_seed: bool,
) -> TorrentRuntimeConfig {
    TorrentRuntimeConfig {
        max_download_limit_kbps: settings.max_download_limit_kbps,
        max_upload_limit_kbps: settings.max_upload_limit_kbps,
        seed_after_download: force_indefinite_seed || settings.seed_after_download,
        seed_ratio_limit: if force_indefinite_seed {
            0.0
        } else {
            settings.seed_ratio_limit
        },
        seed_time_minutes: if force_indefinite_seed {
            0
        } else {
            u64::from(settings.seed_time_minutes)
        },
        require_encryption: settings.require_encryption,
        anonymous_mode: settings.anonymous_mode,
        trackers_only: settings.trackers_only,
        enable_ipv6_dht: settings.enable_ipv6_dht || p2p_connectivity.enable_ipv6,
        listen_port: (settings.listen_port >= 1024).then_some(settings.listen_port),
        dht_listen_port: (settings.dht_listen_port >= 1024).then_some(settings.dht_listen_port),
        proxy_url,
        enable_port_mapping: p2p_connectivity.enable_port_mapping,
    }
}

pub struct DynamicTorrentDownloadEngine {
    pub dependencies: Arc<DependencyManager>,
    pub torrent_settings: Arc<RwLock<TorrentSettings>>,
    pub p2p_connectivity: Arc<RwLock<P2pConnectivitySettings>>,
    pub active_engines: tokio::sync::Mutex<HashMap<Uuid, Arc<TorrentDownloadEngine>>>,
}

#[async_trait]
impl DownloadEngine for DynamicTorrentDownloadEngine {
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
        let engine = self.active_engines.lock().await.get(&job_id).cloned();
        if let Some(engine) = engine {
            engine.stop_seeding(job_id).await;
        }
    }

    async fn prepare_for_termination(&self) {
        let engines: Vec<Arc<TorrentDownloadEngine>> = self
            .active_engines
            .lock()
            .await
            .values()
            .cloned()
            .collect();
        for engine in engines {
            engine.prepare_for_termination().await;
        }
    }

    async fn execute(
        &self,
        job: &DownloadJob,
        control: JobControl,
        progress: ProgressSink,
    ) -> DownloadExecutionOutcome {
        let Some(aria2_path) = self.dependencies.sync_candidate_path("aria2") else {
            return DownloadExecutionOutcome::Failed(
                "aria2c executable was not found. Install aria2 or configure its path.".into(),
            );
        };
        let _proxy = match SafeHttpProxy::start().await {
            Ok(proxy) => proxy,
            Err(e) => {
                return DownloadExecutionOutcome::Failed(format!(
                    "Failed to start safe HTTP proxy for BitTorrent: {e}"
                ))
            }
        };
        let force_indefinite_seed = job
            .persisted
            .metadata
            .get("torrentShareSeed")
            .is_some_and(|v| v == "true");
        let runtime_config = {
            let settings = self
                .torrent_settings
                .read()
                .unwrap_or_else(|e| e.into_inner());
            let p2p = *self
                .p2p_connectivity
                .read()
                .unwrap_or_else(|e| e.into_inner());
            torrent_runtime_config(&settings, p2p, Some(_proxy.proxy_url()), force_indefinite_seed)
        };
        let engine = Arc::new(TorrentDownloadEngine::new(aria2_path, runtime_config));
        self.active_engines
            .lock()
            .await
            .insert(job.persisted.id, engine.clone());
        let outcome = engine.execute(job, control, progress).await;
        self.active_engines.lock().await.remove(&job.persisted.id);
        outcome
    }
}

pub struct PendingOAuthSession {
    pub provider_id: String,
    pub credentials: CloudAccountCredentials,
    pub suggested_display_name: String,
    pub drive_info_summary: Option<String>,
    pub created_at: DateTime<Utc>,
}
#[derive(Debug, Clone, Default)]
pub struct AccountUiStatus {
    pub status: String,
    pub error_message: Option<String>,
    pub backoff_remaining_seconds: Option<u64>,
    pub needs_reconnect: bool,
}

pub struct ActiveP2pReceive {
    pub job_id: Uuid,
    pub destination_dir: PathBuf,
    pub session: P2pReceiveSession,
}

pub fn detect_open_target_from_args<I, S>(args: I) -> Option<PendingOpenTargetDto>
where
    I: IntoIterator<Item = S>,
    S: AsRef<str>,
{
    detect_open_target_from_args_in(args, None)
}

pub fn detect_open_target_from_args_in_dir<I, S>(
    args: I,
    cwd: &std::path::Path,
) -> Option<PendingOpenTargetDto>
where
    I: IntoIterator<Item = S>,
    S: AsRef<str>,
{
    detect_open_target_from_args_in(args, Some(cwd))
}

#[cfg(debug_assertions)]
fn canonical_space_invitation(raw: &str) -> Option<String> {
    use downdone_core::spaces::SharedSpaceInviteLink;
    if raw.len() > 512 {
        return None;
    }
    let link = SharedSpaceInviteLink::parse(raw, false).ok()?;
    if link.secret_bytes.len() != 32
        || !matches!(
            link.origin_url.as_str(),
            "https://dd.denbych.com/" | "https://downdone.denbych.com/"
        )
    {
        return None;
    }
    let canonical = link.shareable_url();
    (raw == canonical.as_str() || raw == link.deep_link_url().as_str())
        .then(|| canonical.to_string())
}

fn detect_open_target_from_args_in<I, S>(
    args: I,
    cwd: Option<&std::path::Path>,
) -> Option<PendingOpenTargetDto>
where
    I: IntoIterator<Item = S>,
    S: AsRef<str>,
{
    for raw in args {
        let trimmed = raw.as_ref().trim();
        if trimmed.is_empty() {
            continue;
        }
        let lower = trimmed.to_ascii_lowercase();
        if lower.starts_with("downdone://space")
            || lower.starts_with("https://dd.denbych.com/space/")
            || lower.starts_with("https://downdone.denbych.com/space/")
        {
            // Never fall through to ordinary P2P or download history, even
            // when the Space feature is disabled or the invitation is invalid.
            #[cfg(debug_assertions)]
            if let Some(value) = canonical_space_invitation(trimmed) {
                return Some(PendingOpenTargetDto {
                    kind: "spaceInvite".into(),
                    value,
                });
            }
            continue;
        }
        if lower.starts_with("downdone://") {
            return Some(PendingOpenTargetDto {
                kind: "p2pShare".into(),
                value: trimmed.to_string(),
            });
        }
        if lower.starts_with("magnet:") {
            return Some(PendingOpenTargetDto {
                kind: "link".into(),
                value: trimmed.to_string(),
            });
        }
        let path = std::path::Path::new(trimmed);
        let is_torrent_ext = path
            .extension()
            .and_then(|e| e.to_str())
            .is_some_and(|e| e.eq_ignore_ascii_case("torrent"));
        if !is_torrent_ext {
            continue;
        }
        let resolved = if path.is_absolute() {
            path.to_owned()
        } else if let Some(cwd) = cwd {
            cwd.join(path)
        } else {
            path.to_owned()
        };
        if std::fs::symlink_metadata(&resolved)
            .is_ok_and(|meta| !meta.file_type().is_symlink() && meta.is_file())
        {
            return Some(PendingOpenTargetDto {
                kind: "torrentFile".into(),
                value: resolved.to_string_lossy().into_owned(),
            });
        }
    }
    None
}

#[derive(Default)]
pub struct OpenTargetInbox {
    queue: Mutex<VecDeque<PendingOpenTargetDto>>,
}

impl OpenTargetInbox {
    pub fn with_startup_args<I, S>(args: I) -> Self
    where
        I: IntoIterator<Item = S>,
        S: AsRef<str>,
    {
        let mut queue = VecDeque::new();
        if let Some(target) = detect_open_target_from_args(args) {
            queue.push_back(target);
        }
        Self {
            queue: Mutex::new(queue),
        }
    }

    pub fn push(&self, target: PendingOpenTargetDto) {
        self.queue
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .push_back(target);
    }

    fn take(&self) -> Option<PendingOpenTargetDto> {
        self.queue
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .pop_front()
    }
}

pub struct AppState {
    pub paths: Arc<dyn ApplicationPathsProvider>,
    pub app_support_dir: PathBuf,
    pub temp_dir: PathBuf,
    pub secrets: Arc<dyn SecretStore>,
    pub locator: Arc<dyn DependencyLocating>,
    pub runner: Arc<dyn ProcessRunning>,
    pub sleep_protector: Arc<dyn SleepProtecting>,
    pub dependencies: Arc<DependencyManager>,
    pub coordinator: Arc<CloudCredentialCoordinator>,
    pub account_manager: Arc<AccountManager>,
    pub session: Arc<RcloneRuntimeSession>,
    pub download_manager: Arc<DownloadManager>,
    pub lan_manager: LanShareManager,
    pub(crate) mobile_transfer: crate::mobile_transfer::MobileTransfer,
    pub(crate) ftp_receiver: downdone_core::lan::ftp::FtpReceiver,
    pub settings_store: Arc<AppSettingsStore>,
    pub settings: Arc<RwLock<AppSettings>>,
    pub torrent_settings: Arc<RwLock<TorrentSettings>>,
    pub p2p_connectivity: Arc<RwLock<P2pConnectivitySettings>>,
    pub user_paths: Arc<SettingsUserPathStore>,
    pub media_cache: Arc<MediaMetadataCache>,
    pub media_cookies: Arc<MediaCookieStore>,
    pub media_service: Arc<MediaService>,
    pub preview_cache: Arc<PreviewCache>,
    pub preview_service: Arc<PreviewService>,
    pub archive_index_cache: Arc<ArchiveIndexCache>,
    pub archive_plan_store: ArchiveExtractionPlanStore,
    pub archive_sessions: Arc<ArchiveSessionManager>,
    pub p2p_sends: Mutex<HashMap<String, Vec<PathBuf>>>,
    pub p2p_receives: Mutex<HashMap<String, ActiveP2pReceive>>,
    pub p2p_receive_offsets: Mutex<HashMap<String, HashMap<u32, u64>>>,
    pub p2p_resume_store: P2pResumeStore,
    #[cfg(debug_assertions)]
    pub shared_spaces_store: Arc<SharedSpaceStore>,
    #[cfg(debug_assertions)]
    pub shared_spaces_identity: Arc<SpaceDeviceIdentity>,
    #[cfg(debug_assertions)]
    pub shared_spaces_active_invites: Mutex<HashMap<String, SharedSpaceInviteLink>>,
    #[cfg(debug_assertions)]
    pub shared_spaces_transitions: Mutex<std::collections::HashSet<String>>,
    #[cfg(debug_assertions)]
    pub shared_spaces_host_cursors:
        Mutex<HashMap<(String, String, String), downdone_core::spaces::host::HostCatalogCursor>>,
    #[cfg(debug_assertions)]
    pub shared_spaces_active_hosts: Mutex<HashMap<String, String>>,
    #[cfg(debug_assertions)]
    pub shared_spaces_file_status_sessions: Mutex<
        HashMap<
            String,
            Arc<Mutex<downdone_core::spaces::host::HostFileStatusSession>>,
        >,
    >,
    #[cfg(debug_assertions)]
    pub shared_spaces_reverify_batches: Mutex<
        HashMap<String, downdone_core::spaces::host::HostOrganizerReverifyBatch>,
    >,
    #[cfg(debug_assertions)]
    pub shared_spaces_direct_replay: downdone_core::spaces::SpaceGrantReplayGuard,
    #[cfg(debug_assertions)]
    pub shared_spaces_guest_sessions: Arc<downdone_core::spaces::GuestSessionManager>,
    pub open_targets: Arc<OpenTargetInbox>,
    pub system_remotes: Arc<RwLock<Vec<RemoteConnection>>>,
    pub cached_account_names: RwLock<HashMap<String, String>>,
    pub account_statuses: RwLock<HashMap<String, AccountUiStatus>>,
    pub pending_oauth_sessions: Mutex<HashMap<String, PendingOAuthSession>>,
    pub replace_link_sessions: Mutex<HashMap<String, LinkReplacementVerifySession>>,
    pub active_oauth_abort: Mutex<Option<tokio::task::AbortHandle>>,
    pub manual_sleep_enabled: Mutex<bool>,
    pub force_quit: std::sync::atomic::AtomicBool,
    pub clock: Arc<dyn Clock>,
}
type PlatformServices = (
    Arc<dyn ApplicationPathsProvider>,
    Arc<dyn SecretStore>,
    Arc<dyn DependencyLocating>,
    Arc<dyn ProcessRunning>,
    Arc<dyn SleepProtecting>,
);
impl AppState {
    pub fn new() -> Result<Self, CommandError> {
        Self::new_with_open_targets(Arc::new(OpenTargetInbox::default()))
    }

    pub fn new_with_open_targets(open_targets: Arc<OpenTargetInbox>) -> Result<Self, CommandError> {
        #[cfg(windows)]
        let (paths, secrets, locator, runner, sleep): PlatformServices = {
            use downdone_platform_win::*;
            (
                Arc::new(WindowsApplicationPaths),
                Arc::new(WindowsSecretStore),
                Arc::new(WindowsDependencyLocator),
                Arc::new(WindowsProcessRunner),
                Arc::new(WindowsSleepProtector::new()),
            )
        };
        #[cfg(not(windows))]
        let (paths, secrets, locator, runner, sleep): PlatformServices = {
            use crate::platform_fallback::*;
            (
                Arc::new(FallbackPaths),
                Arc::new(FallbackSecrets::default()),
                Arc::new(FallbackLocator),
                Arc::new(FallbackRunner),
                Arc::new(FallbackSleep),
            )
        };
        Self::with_platform(paths, secrets, locator, runner, sleep)
            .map(|mut state| {
                state.open_targets = open_targets;
                state
            })
    }
    pub fn with_platform(
        paths: Arc<dyn ApplicationPathsProvider>,
        secrets: Arc<dyn SecretStore>,
        locator: Arc<dyn DependencyLocating>,
        runner: Arc<dyn ProcessRunning>,
        sleep: Arc<dyn SleepProtecting>,
    ) -> Result<Self, CommandError> {
        let dir = paths
            .application_support_directory()
            .map_err(|e| CommandError::new("paths", e.to_string()))?;
        let temp_dir = paths.temporary_directory();
        let settings_store = Arc::new(AppSettingsStore::new(&dir));
        let mut initial_settings = settings_store.load();
        let device_id = initial_settings
            .lan_device_id
            .as_deref()
            .and_then(|id| Uuid::parse_str(id).ok())
            .unwrap_or_else(Uuid::new_v4);
        if initial_settings.lan_device_id.as_deref() != Some(&device_id.to_string()) {
            initial_settings.lan_device_id = Some(device_id.to_string());
            settings_store
                .save(&initial_settings)
                .map_err(|e| CommandError::new("settings", e.to_string()))?;
        }
        let lan_device_name = initial_settings
            .lan_device_name
            .clone()
            .filter(|v| !v.trim().is_empty())
            .unwrap_or_else(default_hostname);
        let lan_identity = LanIdentity::new(device_id, &lan_device_name);
        let lan_manager = LanShareManager::with_storage(lan_identity.clone(), Some(dir.join("lan-trust.json")))
            .or_else(|error| {
                tracing::warn!("Trusted LAN device storage unavailable: {error}");
                LanShareManager::new(lan_identity)
            })
            .map_err(|e| CommandError::new("lan", e))?;
        let torrent_settings = Arc::new(RwLock::new(initial_settings.torrent_settings.clone()));
        let p2p_connectivity = Arc::new(RwLock::new(initial_settings.p2p_connectivity));
        let settings = Arc::new(RwLock::new(initial_settings));
        let user_paths = Arc::new(SettingsUserPathStore {
            settings: settings.clone(),
            store: settings_store.clone(),
        });
        let app_dir = std::env::current_exe()
            .ok()
            .and_then(|p| p.parent().map(|p| p.to_path_buf()))
            .unwrap_or_default();
        let dependencies = Arc::new(
            DependencyManager::new(
                app_dir,
                HostArch::current(),
                runner.clone(),
                locator.clone(),
                user_paths.clone(),
            )
            // The legacy Components directory contains downloads made before publisher verification.
            .with_components_dir(dir.join("VerifiedComponents")),
        );
        let session = Arc::new(
            RcloneRuntimeSession::new(&dir)
                .map_err(|e| CommandError::new("session", e.to_string()))?,
        );
        let account_session = RcloneRuntimeSession::new(&dir)
            .map_err(|e| CommandError::new("session", e.to_string()))?;
        let liveness = DefaultLivenessChecker;
        session.cleanup_stale_sessions(&liveness);
        account_session.cleanup_stale_sessions(&liveness);

        let accounts = AccountStore::new(&dir);
        let clock: Arc<dyn Clock> = Arc::new(SystemClock);
        let refresh = Arc::new(RcloneTokenRefreshProvider {
            dependencies: dependencies.clone(),
            accounts: accounts.clone(),
            runner: runner.clone(),
            session: session.clone(),
        });
        let coordinator = Arc::new(CloudCredentialCoordinator::new(
            secrets.clone(),
            refresh,
            clock.clone(),
            CoordinatorConfig::default(),
        ));
        let account_manager = Arc::new(AccountManager::new(
            accounts.clone(),
            secrets.clone(),
            runner.clone(),
            account_session,
            (*coordinator).clone(),
        ));
        let system_remotes = Arc::new(RwLock::new(Vec::new()));

        let media_cache = Arc::new(MediaMetadataCache::new());
        let media_cookies = Arc::new(MediaCookieStore::with_cache(
            secrets.clone(),
            media_cache.clone(),
        ));
        let proxy_factory = safe_media_proxy_factory();
        let initial_media_tools = MediaToolPaths {
            yt_dlp: dependencies
                .sync_candidate_path("yt-dlp")
                .unwrap_or_else(|| PathBuf::from("yt-dlp")),
            ffmpeg: dependencies.sync_candidate_path("ffmpeg"),
            ffprobe: dependencies.sync_candidate_path("ffprobe"),
            quickjs: dependencies.sync_candidate_path("quickjs"),
        };
        let media_service = Arc::new(
            MediaService::new(
                initial_media_tools,
                media_cookies.clone(),
                media_cache.clone(),
            )
            .with_proxy_factory(proxy_factory.clone())
            .with_temp_root(temp_dir.clone()),
        );

        let rclone_engine = DynamicRcloneDownloadEngine {
            dependencies: dependencies.clone(),
            accounts: accounts.clone(),
            remotes: system_remotes.clone(),
            secrets: secrets.clone(),
            runner: runner.clone(),
            session: session.clone(),
            coordinator: coordinator.clone(),
        };
        let deps_for_aria2 = dependencies.clone();
        let aria2_resolver: Aria2PathResolver =
            Arc::new(move || deps_for_aria2.sync_candidate_path("aria2"));
        let aria2_engine = Aria2DownloadEngine::new(aria2_resolver.clone());
        let public_http_engine = PublicHttpDownloadEngine::new();
        let cloud_public_engine = CloudPublicDownloadEngine::new(aria2_resolver);
        let ytdlp_engine = DynamicYtdlpDownloadEngine {
            dependencies: dependencies.clone(),
            cookies: media_cookies.clone(),
            cache: media_cache.clone(),
            proxy_factory,
            app_support_dir: dir.clone(),
            temp_root: temp_dir.clone(),
            active_engines: Mutex::new(HashMap::new()),
        };
        let torrent_engine = DynamicTorrentDownloadEngine {
            dependencies: dependencies.clone(),
            torrent_settings: torrent_settings.clone(),
            p2p_connectivity: p2p_connectivity.clone(),
            active_engines: tokio::sync::Mutex::new(HashMap::new()),
        };

        let preview_cache = Arc::new(PreviewCache::with_default_limit(dir.join("PreviewCache")));
        let archive_index_cache = Arc::new(ArchiveIndexCache::with_default_limit(dir.join("ArchiveIndexCache")));
        let archive_plan_store = ArchiveExtractionPlanStore::new(&dir);
        let preview_context = Arc::new(TauriCloudPreviewContext {
            dependencies: dependencies.clone(),
            runner: runner.clone(),
            session: session.clone(),
            coordinator: coordinator.clone(),
            accounts: accounts.clone(),
            secrets: secrets.clone(),
            system_remotes: system_remotes.clone(),
        });
        let preview_reader = Arc::new(RemoteFileReader::new(Some(preview_context)));
        let preview_service = Arc::new(PreviewService::new(preview_reader.clone(), preview_cache.clone()));
        let archive_sessions = Arc::new(ArchiveSessionManager::new(
            preview_reader.clone(),
            archive_index_cache.clone(),
        ));
        let archive_extract_engine = ArchiveExtractionDownloadEngine::new(
            preview_reader,
            archive_plan_store.clone(),
            archive_index_cache.clone(),
        );

        let mut engines: HashMap<DownloadEngineKind, Arc<dyn DownloadEngine>> = HashMap::new();
        engines.insert(DownloadEngineKind::Rclone, Arc::new(rclone_engine));
        engines.insert(
            DownloadEngineKind::IcloudDrive,
            Arc::new(ICloudDownloadEngine(accounts.clone())),
        );
        engines.insert(DownloadEngineKind::Aria2, Arc::new(aria2_engine));
        engines.insert(DownloadEngineKind::PublicHttp, Arc::new(public_http_engine));
        engines.insert(
            DownloadEngineKind::CloudPublic,
            Arc::new(cloud_public_engine),
        );
        engines.insert(DownloadEngineKind::Ytdlp, Arc::new(ytdlp_engine));
        engines.insert(DownloadEngineKind::Torrent, Arc::new(torrent_engine));
        engines.insert(
            DownloadEngineKind::ArchiveExtract,
            Arc::new(archive_extract_engine),
        );

        let config = {
            let s = settings.read().unwrap_or_else(|e| e.into_inner());
            DownloadManagerConfig {
                max_concurrent_downloads: s.max_concurrent_downloads,
                max_concurrent_torrent_downloads: s.torrent_settings.max_concurrent_torrents,
                prevent_sleep_during_downloads: s.prevent_sleep,
                ..Default::default()
            }
        };
        let download_manager = Arc::new(
            DownloadManager::new(
                DownloadHistoryStore::new(&dir),
                sleep.clone(),
                engines,
                clock.clone(),
                config,
            )
            .map_err(|e| CommandError::new("downloads", e.to_string()))?,
        );
        let p2p_resume_store = P2pResumeStore::new(&dir);
        if let Err(e) = p2p_resume_store.prune_expired() {
            tracing::warn!("Could not prune expired P2P resume checkpoints: {e}");
        }

        let mobile_transfer = crate::mobile_transfer::MobileTransfer::new(
            lan_manager.clone(),
            download_manager.clone(),
            temp_dir.join("mobile-transfer"),
        );
        let ftp_receiver = downdone_core::lan::ftp::FtpReceiver::new(secrets.clone());
        #[cfg(debug_assertions)]
        let shared_spaces_store = Arc::new(
            SharedSpaceStore::open(dir.join("spaces"))
                .map_err(|e| CommandError::new("spaces", e.to_string()))?,
        );
        #[cfg(debug_assertions)]
        let space_key_store = SecretStoreSpaceKeyStore::new(secrets.clone());
        #[cfg(debug_assertions)]
        let shared_spaces_identity = Arc::new(
            SpaceDeviceIdentity::load_or_create(&space_key_store)
                .map_err(|e| CommandError::new("spaces", e.to_string()))?,
        );
        let state = Self {
            paths,
            app_support_dir: dir,
            temp_dir,
            secrets,
            locator,
            runner,
            sleep_protector: sleep,
            dependencies,
            coordinator,
            account_manager,
            session,
            download_manager,
            lan_manager,
            mobile_transfer,
            ftp_receiver,
            settings_store,
            settings,
            torrent_settings,
            p2p_connectivity,
            user_paths,
            media_cache,
            media_cookies,
            media_service,
            preview_cache,
            preview_service,
            archive_index_cache,
            archive_plan_store,
            archive_sessions,
            p2p_sends: Mutex::new(HashMap::new()),
            p2p_receives: Mutex::new(HashMap::new()),
            p2p_receive_offsets: Mutex::new(HashMap::new()),
            p2p_resume_store,
            #[cfg(debug_assertions)]
            shared_spaces_store,
            #[cfg(debug_assertions)]
            shared_spaces_identity,
            #[cfg(debug_assertions)]
            shared_spaces_active_invites: Mutex::new(HashMap::new()),
            #[cfg(debug_assertions)]
            shared_spaces_transitions: Mutex::new(std::collections::HashSet::new()),
            #[cfg(debug_assertions)]
            shared_spaces_host_cursors: Mutex::new(HashMap::new()),
            #[cfg(debug_assertions)]
            shared_spaces_active_hosts: Mutex::new(HashMap::new()),
            #[cfg(debug_assertions)]
            shared_spaces_file_status_sessions: Mutex::new(HashMap::new()),
            #[cfg(debug_assertions)]
            shared_spaces_reverify_batches: Mutex::new(HashMap::new()),
            #[cfg(debug_assertions)]
            shared_spaces_direct_replay: downdone_core::spaces::SpaceGrantReplayGuard::new(),
            #[cfg(debug_assertions)]
            shared_spaces_guest_sessions: Arc::new(downdone_core::spaces::GuestSessionManager::new()),
            open_targets: Arc::new(OpenTargetInbox::default()),
            system_remotes,
            cached_account_names: RwLock::new(HashMap::new()),
            account_statuses: RwLock::new(HashMap::new()),
            pending_oauth_sessions: Mutex::new(HashMap::new()),
            replace_link_sessions: Mutex::new(HashMap::new()),
            active_oauth_abort: Mutex::new(None),
            manual_sleep_enabled: Mutex::new(false),
            force_quit: std::sync::atomic::AtomicBool::new(false),
            clock,
        };
        state.refresh_account_name_cache();
        Ok(state)
    }

    pub fn account_exists(&self, account_id: &str) -> bool {
        self.account_manager
            .store
            .load()
            .is_ok_and(|recs| recs.iter().any(|r| r.id.to_string() == account_id))
            || self
                .system_remotes
                .read()
                .unwrap_or_else(|e| e.into_inner())
                .iter()
                .any(|rem| format!("rclone:{}", rem.name) == account_id)
    }

    pub fn link_replacement_verifier(&self) -> DownloadLinkReplacementVerifier {
        DownloadLinkReplacementVerifier::new(false)
    }

    pub fn effective_download_dir(&self) -> PathBuf {
        self.settings
            .read()
            .unwrap_or_else(|e| e.into_inner())
            .effective_download_dir()
    }

    pub fn take_pending_open_target(&self) -> Option<PendingOpenTargetDto> {
        self.open_targets.take()
    }

    pub fn shutdown(&self) {
        self.mobile_transfer.stop();
        self.ftp_receiver.stop();
        self.download_manager.shutdown();
        self.lan_manager.shutdown();
        self.p2p_receives
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clear();
        self.p2p_receive_offsets
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clear();
        self.p2p_sends
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clear();
        let mut sleep_enabled = self
            .manual_sleep_enabled
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        if *sleep_enabled {
            self.sleep_protector.release();
            *sleep_enabled = false;
        }
    }

    pub fn build_media_service(&self) -> Result<MediaService, CommandError> {
        let yt_dlp = self
            .dependencies
            .sync_candidate_path("yt-dlp")
            .ok_or_else(|| CommandError::new("media_tool_missing", "yt-dlp is not installed"))?;
        let tools = MediaToolPaths {
            yt_dlp,
            ffmpeg: self.dependencies.sync_candidate_path("ffmpeg"),
            ffprobe: self.dependencies.sync_candidate_path("ffprobe"),
            quickjs: self.dependencies.sync_candidate_path("quickjs"),
        };
        Ok(
            MediaService::new(tools, self.media_cookies.clone(), self.media_cache.clone())
                .with_proxy_factory(safe_media_proxy_factory())
                .with_temp_root(self.temp_dir.clone()),
        )
    }

    pub fn user_path_key_for_component(&self, id: &str) -> Result<String, CommandError> {
        self.dependencies
            .descriptors
            .iter()
            .find(|d| d.id == id)
            .map(|d| d.user_path_key.clone())
            .ok_or_else(|| CommandError::new("component", format!("Unknown component: {id}")))
    }

    pub fn has_custom_component_path(&self, id: &str) -> bool {
        let key = self
            .dependencies
            .descriptors
            .iter()
            .find(|d| d.id == id)
            .map(|d| d.user_path_key.as_str())
            .unwrap_or(id);
        self.user_paths.get(key).is_some()
    }

    pub fn refresh_account_name_cache(&self) {
        let mut map = HashMap::new();
        if let Ok(records) = self.account_manager.store.load() {
            for r in records {
                map.insert(r.id.to_string(), r.display_name);
            }
        }
        for remote in self
            .system_remotes
            .read()
            .unwrap_or_else(|e| e.into_inner())
            .iter()
        {
            map.insert(format!("rclone:{}", remote.name), remote.name.clone());
        }
        *self
            .cached_account_names
            .write()
            .unwrap_or_else(|e| e.into_inner()) = map;
    }

    pub fn account_display_names(&self) -> HashMap<String, String> {
        self.cached_account_names
            .read()
            .unwrap_or_else(|e| e.into_inner())
            .clone()
    }

    pub fn update_settings(&self, mut value: AppSettings) -> Result<(), CommandError> {
        value.clamp();
        let prev_lan_name = {
            let mut settings = self.settings.write().unwrap_or_else(|e| e.into_inner());
            let prev_name = settings.lan_device_name.clone();
            self.settings_store
                .save(&value)
                .map_err(|e| CommandError::new("settings", e.to_string()))?;
            *settings = value.clone();
            prev_name
        };
        *self
            .torrent_settings
            .write()
            .unwrap_or_else(|e| e.into_inner()) = value.torrent_settings.clone();
        *self
            .p2p_connectivity
            .write()
            .unwrap_or_else(|e| e.into_inner()) = value.p2p_connectivity;
        let mut dm_config = self.download_manager.config();
        dm_config.max_concurrent_downloads = value.max_concurrent_downloads;
        dm_config.max_concurrent_torrent_downloads = value.torrent_settings.max_concurrent_torrents;
        dm_config.prevent_sleep_during_downloads = value.prevent_sleep;
        self.download_manager.update_config(dm_config);
        if prev_lan_name != value.lan_device_name {
            let effective = value
                .lan_device_name
                .clone()
                .filter(|v| !v.trim().is_empty())
                .unwrap_or_else(default_hostname);
            self.lan_manager.set_device_name(effective);
        }
        Ok(())
    }
    pub fn set_no_sleep(&self, enabled: bool) {
        let mut current = self
            .manual_sleep_enabled
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        if *current != enabled {
            if enabled {
                self.sleep_protector.acquire()
            } else {
                self.sleep_protector.release()
            }
            *current = enabled;
        }
    }
    pub fn store_pending_oauth(&self, session: PendingOAuthSession) -> OAuthPendingResultDto {
        let id = Uuid::new_v4().to_string();
        let dto = OAuthPendingResultDto {
            session_id: id.clone(),
            provider: session.provider_id.clone(),
            suggested_display_name: session.suggested_display_name.clone(),
            drive_info_summary: session.drive_info_summary.clone(),
        };
        let mut sessions = self
            .pending_oauth_sessions
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        sessions.retain(|_, s| {
            self.clock.now().signed_duration_since(s.created_at) < chrono::Duration::minutes(15)
        });
        sessions.insert(id, session);
        dto
    }
    pub fn consume_pending_oauth(&self, id: &str) -> Option<PendingOAuthSession> {
        let session = self
            .pending_oauth_sessions
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(id)?;
        (self.clock.now().signed_duration_since(session.created_at) < chrono::Duration::minutes(15))
            .then_some(session)
    }
    pub fn cancel_oauth(&self) {
        if let Some(handle) = self
            .active_oauth_abort
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .take()
        {
            handle.abort();
        }
        self.pending_oauth_sessions
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clear();
    }
    pub fn ensure_account_deletable(&self, id: &str) -> Result<(), CommandError> {
        ensure_deletable(&self.download_manager.jobs(), id)
    }
    pub fn delete_account(&self, id: &str) -> Result<(), CommandError> {
        self.ensure_account_deletable(id)?;
        self.account_manager
            .delete_account(id)
            .map_err(|e| CommandError::new("account", e.to_string()))?;
        self.account_statuses
            .write()
            .unwrap_or_else(|e| e.into_inner())
            .remove(id);
        self.preview_cache.clear_account_sync(id);
        self.archive_index_cache.clear_account_sync(id);
        self.refresh_account_name_cache();
        Ok(())
    }
    pub fn accounts(&self) -> Result<Vec<Account>, CommandError> {
        let mut accounts: Vec<_> = self
            .account_manager
            .store
            .load()
            .map_err(|e| CommandError::new("accounts", e.to_string()))?
            .iter()
            .map(account_from_record)
            .collect();
        accounts.extend(
            self.system_remotes
                .read()
                .unwrap_or_else(|e| e.into_inner())
                .iter()
                .map(|r| Account {
                    id: format!("rclone:{}", r.name),
                    display_name: r.name.clone(),
                    remote_name: r.name.clone(),
                    provider_id: "rclone".into(),
                    source: AccountSource::RcloneConfig,
                    app_account_id: None,
                    is_deletable: false,
                    folder_path: None,
                }),
        );
        let mut cache = self
            .cached_account_names
            .write()
            .unwrap_or_else(|e| e.into_inner());
        cache.clear();
        for a in &accounts {
            cache.insert(a.id.clone(), a.display_name.clone());
        }
        Ok(accounts)
    }
    pub async fn refresh_accounts(&self) -> Result<Vec<Account>, CommandError> {
        let path = self.rclone_path()?;
        let remotes = self
            .account_manager
            .list_system_remotes(&path)
            .await
            .map_err(|e| CommandError::new("accounts", e.to_string()))?;
        *self
            .system_remotes
            .write()
            .unwrap_or_else(|e| e.into_inner()) = remotes;
        self.accounts()
    }
    pub fn rclone_path(&self) -> Result<PathBuf, CommandError> {
        self.dependencies
            .sync_candidate_path("rclone")
            .ok_or_else(|| CommandError::new("rclone", "rclone not found"))
    }
    pub async fn list_directory(
        &self,
        id: &str,
        path: &str,
    ) -> Result<Vec<StorageItem>, CommandError> {
        let account = self
            .accounts()?
            .into_iter()
            .find(|a| a.id == id)
            .ok_or_else(|| CommandError::new("account", "Account not found"))?;
        if account.source == AccountSource::LocalFolder {
            let folder = account.folder_path.ok_or_else(|| {
                CommandError::new("account", "The iCloud Drive folder is unavailable")
            })?;
            let path = path.to_owned();
            let listing = tokio::task::spawn_blocking(move || {
                icloud::list_directory(&folder, &path, &account.id)
            })
            .await
            .map_err(|e| CommandError::new("browse", e.to_string()))?;
            return listing.map_err(|e| CommandError::new("browse", e.to_string()));
        }
        let mode = mode_for_account(
            id,
            &self.account_manager.store,
            self.secrets.as_ref(),
            &self
                .system_remotes
                .read()
                .unwrap_or_else(|e| e.into_inner()),
        )?;
        let binary = self.rclone_path()?;
        RcloneService::new(
            &binary,
            self.runner.as_ref(),
            &self.session,
            Some(&self.coordinator),
            mode,
        )
        .list_directory(&account.remote_name, path, id)
        .await
        .map_err(|e| CommandError::new("browse", e.to_string()))
    }
}
impl Drop for AppState {
    fn drop(&mut self) {
        if *self
            .manual_sleep_enabled
            .lock()
            .unwrap_or_else(|e| e.into_inner())
        {
            self.sleep_protector.release();
        }
    }
}
fn ensure_deletable(jobs: &[DownloadJob], id: &str) -> Result<(), CommandError> {
    if jobs.iter().any(|j| {
        j.persisted.account_id == id
            && matches!(
                j.persisted.status,
                DownloadStatus::Queued
                    | DownloadStatus::Preparing
                    | DownloadStatus::Downloading
                    | DownloadStatus::Paused
            )
    }) {
        Err(CommandError::new(
            "account_has_active_downloads",
            "Account has active downloads",
        ))
    } else {
        Ok(())
    }
}

pub struct TauriCloudPreviewContext {
    pub dependencies: Arc<DependencyManager>,
    pub runner: Arc<dyn ProcessRunning>,
    pub session: Arc<RcloneRuntimeSession>,
    pub coordinator: Arc<CloudCredentialCoordinator>,
    pub accounts: AccountStore,
    pub secrets: Arc<dyn SecretStore>,
    pub system_remotes: Arc<RwLock<Vec<RemoteConnection>>>,
}

#[async_trait]
impl CloudPreviewContextProvider for TauriCloudPreviewContext {
    async fn resolve_rclone_mode(
        &self,
        account_id: &str,
    ) -> Result<CloudExecutionContext, PreviewError> {
        let rclone_path = self
            .dependencies
            .sync_candidate_path("rclone")
            .ok_or_else(|| PreviewError::OfflineOrUnavailable("rclone not found".into()))?;
        let remotes = self
            .system_remotes
            .read()
            .unwrap_or_else(|e| e.into_inner())
            .clone();
        let mode = mode_for_account(account_id, &self.accounts, self.secrets.as_ref(), &remotes)
            .map_err(|e| {
                if e.code == "credentials" {
                    PreviewError::AuthorizationRequired(e.message)
                } else {
                    PreviewError::OfflineOrUnavailable(e.message)
                }
            })?;
        Ok(CloudExecutionContext {
            rclone_path,
            runner: Arc::clone(&self.runner),
            session: Arc::clone(&self.session),
            coordinator: Some(Arc::clone(&self.coordinator)),
            mode,
        })
    }

    async fn resolve_oauth_token(&self, account_id: &str) -> Option<(String, String)> {
        let records = self.accounts.load().ok()?;
        let record = records
            .into_iter()
            .find(|r| r.id.to_string() == account_id)?;
        let secret = self.secrets.read_token(record.id).ok()??;
        let credentials: CloudAccountCredentials = serde_json::from_str(&secret).ok()?;
        let lease = self
            .coordinator
            .begin_operation(record.id, credentials, None)
            .await
            .ok()?;
        let token_json: serde_json::Value = serde_json::from_str(&lease.credentials.token).ok()?;
        let access_token = token_json
            .get("access_token")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())?
            .to_string();
        Some((access_token, record.provider_id))
    }
}

#[cfg(all(test, not(windows)))]
mod tests {
    use super::*;
    use crate::platform_fallback::{
        FallbackLocator, FallbackRunner, FallbackSecrets, FallbackSleep,
    };
    use downdone_core::platform::PlatformError;
    struct TestPaths(PathBuf);
    impl ApplicationPathsProvider for TestPaths {
        fn application_support_directory(&self) -> Result<PathBuf, PlatformError> {
            Ok(self.0.clone())
        }
        fn temporary_directory(&self) -> PathBuf {
            self.0.clone()
        }
    }
    fn state(path: PathBuf) -> AppState {
        AppState::with_platform(
            Arc::new(TestPaths(path)),
            Arc::new(FallbackSecrets::default()),
            Arc::new(FallbackLocator),
            Arc::new(FallbackRunner),
            Arc::new(FallbackSleep),
        )
        .unwrap()
    }
    #[test]
    fn pending_oauth_is_private_expiring_and_consumed_once() {
        let dir = tempfile::tempdir().unwrap();
        let state = state(dir.path().to_owned());
        let make = |created_at| PendingOAuthSession {
            provider_id: "dropbox".into(),
            credentials: CloudAccountCredentials {
                client_id: None,
                client_secret: Some("secret".into()),
                options: BTreeMap::new(),
                token: "token".into(),
            },
            suggested_display_name: "Dropbox".into(),
            drive_info_summary: None,
            created_at,
        };
        let dto = state.store_pending_oauth(make(Utc::now()));
        let json = serde_json::to_string(&dto).unwrap();
        assert!(!json.contains("secret") && !json.contains("token"));
        assert_eq!(
            state
                .consume_pending_oauth(&dto.session_id)
                .unwrap()
                .credentials
                .token,
            "token"
        );
        assert!(state.consume_pending_oauth(&dto.session_id).is_none());
        let expired = state.store_pending_oauth(make(Utc::now() - chrono::Duration::minutes(16)));
        assert!(state.consume_pending_oauth(&expired.session_id).is_none());
        let cancelled = state.store_pending_oauth(make(Utc::now()));
        state.cancel_oauth();
        assert!(state.consume_pending_oauth(&cancelled.session_id).is_none());
        assert!(dir.path().join("settings.json").exists());
    }
    #[test]
    fn active_jobs_prevent_account_deletion() {
        use downdone_core::models::download_job::PersistedDownloadJob;
        for status in [
            "queued",
            "preparing",
            "downloading",
            "paused",
            "completed",
            "failed",
            "cancelled",
            "interrupted",
        ] {
            let job: PersistedDownloadJob = serde_json::from_value(serde_json::json!({"id": Uuid::new_v4(), "accountID": "account", "localPath": "/tmp/file", "status": status})).unwrap();
            let job = DownloadJob::from(job);
            assert_eq!(
                ensure_deletable(std::slice::from_ref(&job), "account").is_err(),
                matches!(status, "queued" | "preparing" | "downloading" | "paused")
            );
            assert!(ensure_deletable(&[job], "other").is_ok());
        }
    }

    #[test]
    fn custom_component_path_maps_keys_and_supports_legacy_ids() {
        let dir = tempfile::tempdir().unwrap();
        let mut initial = AppSettings::default();
        initial
            .custom_component_paths
            .insert("rclone".into(), "/legacy/rclone".into());
        AppSettingsStore::new(dir.path()).save(&initial).unwrap();

        let state = state(dir.path().to_owned());
        assert_eq!(
            state.user_paths.get("rcloneCustomPath"),
            Some(PathBuf::from("/legacy/rclone"))
        );
        assert!(state.has_custom_component_path("rclone"));

        state
            .user_paths
            .set("aria2", Some(PathBuf::from("/custom/aria2c")));
        assert_eq!(
            state.user_paths.get("aria2CustomPath"),
            Some(PathBuf::from("/custom/aria2c"))
        );
        assert!(state
            .settings
            .read()
            .unwrap()
            .custom_component_paths
            .contains_key("aria2CustomPath"));
        assert!(!state
            .settings
            .read()
            .unwrap()
            .custom_component_paths
            .contains_key("aria2"));
    }

    #[test]
    fn update_settings_propagates_live_to_download_manager_and_torrent_settings() {
        let dir = tempfile::tempdir().unwrap();
        let state = state(dir.path().to_owned());
        let mut updated = state.settings.read().unwrap().clone();
        updated.max_concurrent_downloads = 4;
        updated.prevent_sleep = false;
        updated.torrent_settings.max_concurrent_torrents = 3;
        updated.torrent_settings.max_upload_limit_kbps = 512;
        updated.lan_device_name = Some("Workstation".into());

        state.update_settings(updated).unwrap();

        let dm_cfg = state.download_manager.config();
        assert_eq!(dm_cfg.max_concurrent_downloads, 4);
        assert_eq!(dm_cfg.max_concurrent_torrent_downloads, 3);
        assert!(!dm_cfg.prevent_sleep_during_downloads);
        assert_eq!(
            state.torrent_settings.read().unwrap().max_upload_limit_kbps,
            512
        );
        assert_eq!(state.lan_manager.snapshot().device_name, "Workstation");
        state.shutdown();
    }

    #[test]
    fn startup_cleans_up_stale_runtime_sessions() {
        let dir = tempfile::tempdir().unwrap();
        let stale = dir
            .path()
            .join("RuntimeConfigs")
            .join(format!("session-{}", Uuid::new_v4()));
        std::fs::create_dir_all(&stale).unwrap();
        std::fs::write(stale.join("owner.pid"), "99999999\n").unwrap();

        let _state = state(dir.path().to_owned());
        assert!(!stale.exists());
    }

    #[test]
    fn space_launch_routes_are_canonical_and_debug_only() {
        let secret = "A".repeat(43);
        let https = format!("https://dd.denbych.com/space/space-123?i=inv1#{secret}");
        let deep = format!("downdone://space?id=space-123&i=inv1#{secret}");
        for input in [&https, &deep] {
            let result = detect_open_target_from_args([input]);
            if cfg!(debug_assertions) {
                let target = result.unwrap();
                assert_eq!(target.kind, "spaceInvite");
                assert_eq!(target.value, https);
            } else {
                assert!(result.is_none());
            }
        }
        for bad in [
            deep.replace("?id", "?origin=https://example.org&id"),
            deep.replace("&i=", "&pin=1234&i="),
            https.replace("?i=", "?i=bad1&i="),
            https.replace("dd.denbych.com", "example.org"),
            format!("{https}A"),
        ] {
            assert!(detect_open_target_from_args([bad]).is_none());
        }
    }

    #[test]
    fn detects_startup_p2p_and_torrent_open_targets() {
        let p2p = detect_open_target_from_args(["--flag", "DOWNDONE://s/abc#secret"]);
        assert_eq!(
            p2p,
            Some(PendingOpenTargetDto {
                kind: "p2pShare".into(),
                value: "DOWNDONE://s/abc#secret".into(),
            })
        );

        let dir = tempfile::tempdir().unwrap();
        let torrent_path = dir.path().join("ubuntu.torrent");
        std::fs::write(&torrent_path, b"d4:infod4:name1:ae").unwrap();
        let torrent_str = torrent_path.to_string_lossy().into_owned();
        let detected = detect_open_target_from_args([torrent_str.as_str()]);
        assert_eq!(
            detected,
            Some(PendingOpenTargetDto {
                kind: "torrentFile".into(),
                value: torrent_str,
            })
        );

        assert_eq!(
            detect_open_target_from_args(["/nonexistent/path/missing.torrent"]),
            None
        );
    }

    #[test]
    fn resolves_secondary_relative_torrent_against_supplied_cwd() {
        let dir = tempfile::tempdir().unwrap();
        let torrent_path = dir.path().join("relative.torrent");
        std::fs::write(&torrent_path, b"d4:infod4:name1:ae").unwrap();
        let detected =
            detect_open_target_from_args_in_dir(["downDone.exe", "relative.torrent"], dir.path());
        assert_eq!(
            detected.as_ref().map(|target| target.kind.as_str()),
            Some("torrentFile")
        );
        assert_eq!(
            detected.map(|target| target.value),
            Some(torrent_path.to_string_lossy().into_owned())
        );
    }

    #[test]
    fn detects_magnet_as_link_target() {
        assert_eq!(
            detect_open_target_from_args(["magnet:?xt=urn:btih:abc"]),
            Some(PendingOpenTargetDto {
                kind: "link".into(),
                value: "magnet:?xt=urn:btih:abc".into(),
            })
        );
    }

    #[test]
    fn open_target_inbox_preserves_startup_and_secondary_targets_once() {
        let dir = tempfile::tempdir().unwrap();
        let torrent_path = dir.path().join("startup.torrent");
        std::fs::write(&torrent_path, b"d4:infod4:name1:ae").unwrap();
        let startup = torrent_path.to_string_lossy().into_owned();
        let inbox = OpenTargetInbox::with_startup_args([startup.as_str()]);
        let secondary = PendingOpenTargetDto {
            kind: "p2pShare".into(),
            value: "downdone://s/secondary#secret".into(),
        };
        inbox.push(secondary.clone());
        assert_eq!(
            inbox.take(),
            Some(PendingOpenTargetDto {
                kind: "torrentFile".into(),
                value: startup,
            })
        );
        assert_eq!(inbox.take(), Some(secondary));
        assert_eq!(inbox.take(), None);
    }
}
