use crate::{
    dto::{CommandError, OAuthPendingResultDto},
    settings::{AppSettings, AppSettingsStore},
};
use async_trait::async_trait;
use chrono::{DateTime, Utc};
use downdone_core::{
    cloud::{
        account_manager::{classify_preflight_failure, Account, AccountManager, RemoteConnection},
        coordinator::{
            Clock, CloudCredentialCoordinator, CoordinatorConfig, PreflightFailure,
            PreflightRefreshResult, SystemClock, TokenRefreshProvider,
        },
        providers::{CloudAccountCredentials, CloudProviderKind},
        rclone_config::{extract_token_json_from_config, RcloneRemoteConfig},
        runtime_session::RcloneRuntimeSession,
    },
    dependencies::{DependencyManager, HostArch, UserPathStore},
    downloads::{
        DownloadEngine, DownloadExecutionOutcome, DownloadManager, DownloadManagerConfig,
        JobControl, ProgressSink, RcloneDownloadEngine,
    },
    lan::manager::{LanIdentity, LanShareManager},
    models::{
        account::AccountSource,
        download_job::{DownloadEngineKind, DownloadJob, DownloadStatus},
    },
    platform::{
        ApplicationPathsProvider, DependencyLocating, ProcessRunning, SecretStore, SleepProtecting,
    },
    rclone::{RcloneConfigMode, RcloneService, StorageItem},
    stores::{AccountStore, DownloadHistoryStore},
};
use std::{
    collections::{BTreeMap, HashMap},
    path::PathBuf,
    sync::{Arc, Mutex, RwLock},
    time::Duration,
};
use uuid::Uuid;

pub struct SettingsUserPathStore {
    pub settings: Arc<RwLock<AppSettings>>,
    pub store: Arc<AppSettingsStore>,
}
impl UserPathStore for SettingsUserPathStore {
    fn get(&self, key: &str) -> Option<PathBuf> {
        self.settings
            .read()
            .unwrap_or_else(|e| e.into_inner())
            .custom_component_paths
            .get(key)
            .map(PathBuf::from)
    }
    fn set(&self, key: &str, path: Option<PathBuf>) {
        let mut settings = self.settings.write().unwrap_or_else(|e| e.into_inner());
        let mut updated = settings.clone();
        if let Some(path) = path {
            updated
                .custom_component_paths
                .insert(key.into(), path.to_string_lossy().into_owned());
        } else {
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

pub struct AppState {
    pub paths: Arc<dyn ApplicationPathsProvider>,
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
    pub settings_store: Arc<AppSettingsStore>,
    pub settings: Arc<RwLock<AppSettings>>,
    pub user_paths: Arc<SettingsUserPathStore>,
    pub system_remotes: Arc<RwLock<Vec<RemoteConnection>>>,
    pub account_statuses: RwLock<HashMap<String, AccountUiStatus>>,
    pub pending_oauth_sessions: Mutex<HashMap<String, PendingOAuthSession>>,
    pub active_oauth_abort: Mutex<Option<tokio::task::AbortHandle>>,
    pub manual_sleep_enabled: Mutex<bool>,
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
        let hostname = std::env::var("COMPUTERNAME")
            .ok()
            .filter(|v| !v.trim().is_empty())
            .or_else(|| {
                std::env::var("HOSTNAME")
                    .ok()
                    .filter(|v| !v.trim().is_empty())
            })
            .unwrap_or_else(|| "DownDone PC".into());
        let lan_manager = LanShareManager::new(LanIdentity::new(device_id, &hostname))
            .map_err(|e| CommandError::new("lan", e))?;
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
            .with_components_dir(dir.join("Components")),
        );
        let session = Arc::new(
            RcloneRuntimeSession::new(&dir)
                .map_err(|e| CommandError::new("session", e.to_string()))?,
        );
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
        let account_session = RcloneRuntimeSession::new(&dir)
            .map_err(|e| CommandError::new("session", e.to_string()))?;
        let account_manager = Arc::new(AccountManager::new(
            accounts.clone(),
            secrets.clone(),
            runner.clone(),
            account_session,
            (*coordinator).clone(),
        ));
        let system_remotes = Arc::new(RwLock::new(Vec::new()));
        let engine = DynamicRcloneDownloadEngine {
            dependencies: dependencies.clone(),
            accounts,
            remotes: system_remotes.clone(),
            secrets: secrets.clone(),
            runner: runner.clone(),
            session: session.clone(),
            coordinator: coordinator.clone(),
        };
        let mut engines: HashMap<DownloadEngineKind, Arc<dyn DownloadEngine>> = HashMap::new();
        engines.insert(DownloadEngineKind::Rclone, Arc::new(engine));
        let config = {
            let s = settings.read().unwrap_or_else(|e| e.into_inner());
            DownloadManagerConfig {
                max_concurrent_downloads: s.max_concurrent_downloads,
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
        Ok(Self {
            paths,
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
            settings_store,
            settings,
            user_paths,
            system_remotes,
            account_statuses: RwLock::new(HashMap::new()),
            pending_oauth_sessions: Mutex::new(HashMap::new()),
            active_oauth_abort: Mutex::new(None),
            manual_sleep_enabled: Mutex::new(false),
            clock,
        })
    }
    pub fn update_settings(&self, mut value: AppSettings) -> Result<(), CommandError> {
        value.clamp();
        let mut settings = self.settings.write().unwrap_or_else(|e| e.into_inner());
        self.settings_store
            .save(&value)
            .map_err(|e| CommandError::new("settings", e.to_string()))?;
        *settings = value;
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
        Ok(())
    }
    pub fn accounts(&self) -> Result<Vec<Account>, CommandError> {
        let mut accounts: Vec<_> = self
            .account_manager
            .store
            .load()
            .map_err(|e| CommandError::new("accounts", e.to_string()))?
            .into_iter()
            .map(|r| Account {
                id: r.id.to_string(),
                display_name: r.display_name,
                remote_name: r.remote_name,
                provider_id: r.provider_id,
                source: AccountSource::OAuthToken,
                app_account_id: Some(r.id),
                is_deletable: true,
            })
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
                }),
        );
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
}
