use super::{
    coordinator::{
        CloudCoordinatorError, CloudCredentialCoordinator, CloudCredentialUnavailableError,
        PreflightFailure,
    },
    providers::{
        has_valid_access_token, normalized_yandex_token_json, CloudAccountCredentials,
        CloudProviderKind,
    },
    rclone_config::{parse_redacted_remote_types, RcloneRemoteConfig},
    runtime_session::RcloneRuntimeSession,
    CloudConfigError,
};
use crate::{
    downloads::upload::{upload_authorization_state, CloudUploadAuthorizationState},
    models::account::{
        AccountSource, AppAccountRecord, DROPBOX, GOOGLE_DRIVE, ICLOUD_DRIVE, ONEDRIVE, YANDEX_DISK,
    },
    platform::{PlatformError, ProcessResult, ProcessRunning, SecretStore},
    stores::{AccountStore, StoreError},
};
use chrono::Utc;
use std::{
    collections::{BTreeMap, HashSet},
    path::{Path, PathBuf},
    sync::{Arc, Mutex},
    time::Duration,
};
use uuid::Uuid;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RemoteConnection {
    pub name: String,
    pub remote_type: String,
}
impl RemoteConnection {
    pub fn rclone_name(&self) -> String {
        format!("{}:", self.name)
    }
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Account {
    pub id: String,
    pub display_name: String,
    pub remote_name: String,
    pub provider_id: String,
    pub source: AccountSource,
    pub app_account_id: Option<Uuid>,
    pub is_deletable: bool,
    pub folder_path: Option<PathBuf>,
}
#[derive(Debug, thiserror::Error)]
pub enum AccountError {
    #[error("account cannot be modified")]
    NotDeletable,
    #[error("account not found")]
    NotFound,
    #[error("invalid account: {0}")]
    Invalid(String),
    #[error("rclone failed: {0}")]
    Process(String),
    #[error(transparent)]
    Store(#[from] StoreError),
    #[error(transparent)]
    Platform(#[from] PlatformError),
    #[error(transparent)]
    Coordinator(#[from] CloudCoordinatorError),
    #[error(transparent)]
    Credential(#[from] CloudCredentialUnavailableError),
    #[error(transparent)]
    Config(#[from] CloudConfigError),
    #[error(transparent)]
    Json(#[from] serde_json::Error),
}
pub struct AccountManager {
    pub store: AccountStore,
    pub secrets: Arc<dyn SecretStore>,
    pub runner: Arc<dyn ProcessRunning>,
    pub session: RcloneRuntimeSession,
    pub coordinator: CloudCredentialCoordinator,
    writes: Mutex<()>,
}
impl AccountManager {
    pub fn new(
        store: AccountStore,
        secrets: Arc<dyn SecretStore>,
        runner: Arc<dyn ProcessRunning>,
        session: RcloneRuntimeSession,
        coordinator: CloudCredentialCoordinator,
    ) -> Self {
        Self {
            store,
            secrets,
            runner,
            session,
            coordinator,
            writes: Mutex::new(()),
        }
    }
    pub async fn list_system_remotes(
        &self,
        path: &Path,
    ) -> Result<Vec<RemoteConnection>, AccountError> {
        let list = self.run(path, vec!["listremotes".into()]).await?;
        let redacted = self
            .run(path, vec!["config".into(), "redacted".into()])
            .await?;
        ensure_success(&list)?;
        ensure_success(&redacted)?;
        let names: HashSet<String> = String::from_utf8_lossy(&list.stdout)
            .lines()
            .filter_map(|s| s.trim().strip_suffix(':').map(str::to_owned))
            .collect();
        let mut result: Vec<_> =
            parse_redacted_remote_types(&String::from_utf8_lossy(&redacted.stdout))
                .into_iter()
                .filter(|(name, kind)| names.contains(name) && kind.eq_ignore_ascii_case("yandex"))
                .map(|(name, remote_type)| RemoteConnection { name, remote_type })
                .collect();
        result.sort_by(|a, b| {
            a.name
                .to_lowercase()
                .cmp(&b.name.to_lowercase())
                .then_with(|| a.name.cmp(&b.name))
        });
        Ok(result)
    }
    pub fn add_yandex_account(
        &self,
        display_name: &str,
        token: &str,
        existing: &HashSet<String>,
    ) -> Result<Account, AccountError> {
        let token = validate_yandex_token(token)?;
        self.add_cloud_account(
            YANDEX_DISK,
            display_name,
            CloudAccountCredentials {
                client_id: None,
                client_secret: None,
                options: BTreeMap::new(),
                token,
            },
            existing,
        )
    }
    pub fn add_cloud_account(
        &self,
        provider_id: &str,
        display_name: &str,
        credentials: CloudAccountCredentials,
        existing: &HashSet<String>,
    ) -> Result<Account, AccountError> {
        if display_name.trim().is_empty() {
            return Err(AccountError::Invalid("empty display name".into()));
        }
        validate_cloud_credentials(provider_id, &credentials)?;
        let _write = self.writes.lock().unwrap_or_else(|e| e.into_inner());
        let mut records = self.store.load()?;
        let mut names = existing.clone();
        names.extend(records.iter().map(|r| r.remote_name.clone()));
        let record = AppAccountRecord {
            id: Uuid::new_v4(),
            display_name: display_name.trim().into(),
            remote_name: generate_remote_name(provider_id, display_name, &names),
            created_at: Utc::now(),
            provider_id: provider_id.into(),
            schema_version: 2,
            folder_path: None,
        };
        self.secrets
            .save_token(&serde_json::to_string(&credentials)?, record.id)?;
        records.push(record.clone());
        if let Err(error) = self.store.save(&records) {
            let _ = self.secrets.delete_token(record.id);
            return Err(error.into());
        }
        Ok(account_from_record(&record))
    }

    pub fn add_icloud_folder(&self, folder: &Path) -> Result<Account, AccountError> {
        let folder = dunce::canonicalize(folder)
            .and_then(|path| super::icloud::checked_root(&path))
            .map_err(|error| AccountError::Invalid(error.to_string()))?;
        let _write = self.writes.lock().unwrap_or_else(|e| e.into_inner());
        let mut records = self.store.load()?;
        let mut connected = records.iter().filter(|record| record.provider_id == ICLOUD_DRIVE).peekable();
        let first = connected.peek().is_none();
        if let Some(existing) = connected.find(|record| record.folder_path.as_ref() == Some(&folder)) {
            return Ok(account_from_record(existing));
        }
        let display_name = if first {
            "iCloud Drive".into()
        } else {
            let name = folder.file_name().unwrap_or(folder.as_os_str());
            format!("iCloud Drive · {}", name.to_string_lossy())
        };
        let record = AppAccountRecord {
            id: Uuid::new_v4(),
            display_name,
            remote_name: String::new(),
            created_at: Utc::now(),
            provider_id: ICLOUD_DRIVE.into(),
            schema_version: 2,
            folder_path: Some(folder),
        };
        let account = account_from_record(&record);
        records.push(record);
        self.store.save(&records)?;
        Ok(account)
    }

    /// Saved authorization state for uploads. Derived from stored options so
    /// an account connected with an old read-only scope keeps reporting
    /// `requiresReconnect` after an update; downloads continue to work.
    pub fn upload_authorization_state(&self, account: &Account) -> CloudUploadAuthorizationState {
        if account.source == AccountSource::LocalFolder
            || account.source == AccountSource::RcloneConfig
        {
            return CloudUploadAuthorizationState::Available;
        }
        if account.provider_id == YANDEX_DISK {
            return CloudUploadAuthorizationState::Available;
        }
        if account.provider_id == DROPBOX {
            return CloudUploadAuthorizationState::Available;
        }
        if account.provider_id != GOOGLE_DRIVE && account.provider_id != ONEDRIVE {
            return CloudUploadAuthorizationState::Unsupported;
        }
        let Some(app_id) = account.app_account_id else {
            return CloudUploadAuthorizationState::Unknown;
        };
        let credentials = self
            .secrets
            .read_token(app_id)
            .ok()
            .flatten()
            .and_then(|raw| serde_json::from_str::<CloudAccountCredentials>(&raw).ok());
        match credentials {
            Some(credentials) => {
                upload_authorization_state(&account.provider_id, &credentials.options)
            }
            None => CloudUploadAuthorizationState::RequiresReconnect,
        }
    }

    pub fn rename_account(&self, id: &str, name: &str) -> Result<Account, AccountError> {
        if name.trim().is_empty() {
            return Err(AccountError::Invalid("empty display name".into()));
        }
        let uuid = Uuid::parse_str(id).map_err(|_| AccountError::NotDeletable)?;
        let _write = self.writes.lock().unwrap_or_else(|e| e.into_inner());
        let mut records = self.store.load()?;
        let record = records
            .iter_mut()
            .find(|r| r.id == uuid)
            .ok_or(AccountError::NotFound)?;
        record.display_name = name.trim().into();
        let account = account_from_record(record);
        self.store.save(&records)?;
        Ok(account)
    }
    pub fn reconnect_account(
        &self,
        id: &str,
        credentials: CloudAccountCredentials,
    ) -> Result<(), AccountError> {
        let uuid = Uuid::parse_str(id).map_err(|_| AccountError::NotDeletable)?;
        let records = self.store.load()?;
        let record = records
            .iter()
            .find(|r| r.id == uuid)
            .ok_or(AccountError::NotFound)?;
        validate_cloud_credentials(&record.provider_id, &credentials)?;
        self.coordinator.reconnect(uuid, credentials)?;
        Ok(())
    }
    pub fn delete_account(&self, id: &str) -> Result<(), AccountError> {
        let uuid = Uuid::parse_str(id).map_err(|_| AccountError::NotDeletable)?;
        let _write = self.writes.lock().unwrap_or_else(|e| e.into_inner());
        let mut records = self.store.load()?;
        let record = records.iter().find(|r| r.id == uuid).ok_or(AccountError::NotFound)?;
        if record.provider_id != ICLOUD_DRIVE {
            self.coordinator.delete(uuid)?;
        }
        records.retain(|r| r.id != uuid);
        self.store.save(&records)?;
        Ok(())
    }
    async fn run(&self, path: &Path, args: Vec<String>) -> Result<ProcessResult, AccountError> {
        Ok(self
            .runner
            .run(path, &args, Duration::from_secs(20), None, None)
            .await?)
    }
    pub async fn check_account(&self, path: &Path, account: &Account) -> Result<(), AccountError> {
        let Some(id) = account.app_account_id else {
            return ensure_success(
                &self
                    .run(
                        path,
                        vec![
                            "lsd".into(),
                            format!("{}:", account.remote_name),
                            "--max-depth".into(),
                            "1".into(),
                        ],
                    )
                    .await?,
            );
        };
        let secret = self.secrets.read_token(id)?.ok_or(AccountError::NotFound)?;
        let credentials: CloudAccountCredentials = serde_json::from_str(&secret)?;
        let mut lease = self
            .coordinator
            .begin_operation(id, credentials.clone(), None)
            .await?;
        for attempt in 0..2 {
            let (backend, defaults) = provider_config(&account.provider_id)?;
            let mut options = defaults;
            options.extend(lease.credentials.options.clone());
            if let Some(value) = &lease.credentials.client_id {
                options.insert("client_id".into(), value.clone());
            }
            if let Some(value) = &lease.credentials.client_secret {
                options.insert("client_secret".into(), value.clone());
            }
            let config = RcloneRemoteConfig {
                remote_name: account.remote_name.clone(),
                backend_type: backend.into(),
                token_json: lease.credentials.token.clone(),
                options,
            };
            let result = self
                .coordinator
                .with_remote_config(
                    &self.session,
                    lease.clone(),
                    config,
                    |config_path| async move {
                        self.run(
                            path,
                            vec![
                                "lsd".into(),
                                format!("{}:", account.remote_name),
                                "--max-depth".into(),
                                "1".into(),
                                "--config".into(),
                                config_path.to_string_lossy().into_owned(),
                            ],
                        )
                        .await
                    },
                )
                .await??;
            if result.exit_code == 0 && !result.timed_out {
                return Ok(());
            }
            if attempt == 0 && is_authorization_failure(&String::from_utf8_lossy(&result.stderr)) {
                lease = self
                    .coordinator
                    .begin_operation(id, credentials.clone(), Some(lease.version))
                    .await?;
            } else {
                return ensure_success(&result);
            }
        }
        Err(AccountError::Process("account verification failed".into()))
    }
}
pub fn account_from_record(r: &AppAccountRecord) -> Account {
    Account {
        id: r.id.to_string(),
        display_name: r.display_name.clone(),
        remote_name: r.remote_name.clone(),
        provider_id: r.provider_id.clone(),
        source: if r.provider_id == ICLOUD_DRIVE {
            AccountSource::LocalFolder
        } else {
            AccountSource::OAuthToken
        },
        app_account_id: Some(r.id),
        is_deletable: true,
        folder_path: r.folder_path.clone(),
    }
}
fn ensure_success(result: &ProcessResult) -> Result<(), AccountError> {
    if result.exit_code == 0 && !result.timed_out {
        Ok(())
    } else {
        Err(AccountError::Process(super::oauth::redact_secrets(
            &String::from_utf8_lossy(&result.stderr),
        )))
    }
}
fn provider_config(id: &str) -> Result<(&'static str, BTreeMap<String, String>), AccountError> {
    let kind = match id {
        YANDEX_DISK => return Ok(("yandex", BTreeMap::new())),
        GOOGLE_DRIVE => CloudProviderKind::GoogleDrive,
        DROPBOX => CloudProviderKind::Dropbox,
        ONEDRIVE => CloudProviderKind::Onedrive,
        _ => return Err(AccountError::Invalid("unsupported provider".into())),
    };
    let p = kind.profile();
    Ok((p.backend_type, p.default_options))
}
pub fn validate_yandex_token(token: &str) -> Result<String, AccountError> {
    Ok(normalized_yandex_token_json(token)?)
}
pub fn validate_cloud_credentials(
    provider: &str,
    credentials: &CloudAccountCredentials,
) -> Result<(), AccountError> {
    provider_config(provider)?;
    if !has_valid_access_token(&credentials.token) {
        return Err(AccountError::Invalid("invalid token".into()));
    }
    if provider == GOOGLE_DRIVE
        && [
            credentials.client_id.as_deref(),
            credentials.client_secret.as_deref(),
        ]
        .iter()
        .any(|v| v.is_none_or(|s| s.trim().is_empty()))
    {
        return Err(AccountError::Invalid("missing client credentials".into()));
    }
    Ok(())
}
pub fn classify_preflight_failure(
    stderr: &str,
    timed_out: bool,
    cancelled: bool,
) -> PreflightFailure {
    let s = stderr.to_ascii_lowercase();
    if [
        "invalid_grant",
        "invalid refresh",
        "token expired",
        "unauthorized_client",
        "config reconnect",
    ]
    .iter()
    .any(|p| s.contains(p))
    {
        PreflightFailure::InvalidGrant
    } else if ["429", "rate limit", "ratelimit", "too many requests"]
        .iter()
        .any(|p| s.contains(p))
    {
        PreflightFailure::RateLimit
    } else if timed_out
        || cancelled
        || ["timed out", "timeout", "context deadline exceeded"]
            .iter()
            .any(|p| s.contains(p))
    {
        PreflightFailure::Timeout
    } else {
        PreflightFailure::Network
    }
}
pub fn is_authorization_failure(stderr: &str) -> bool {
    let s = stderr.to_ascii_lowercase();
    [
        "401",
        "unauthorized",
        "token",
        "auth",
        "invalid_grant",
        "token expired",
        "invalid refresh",
        "config reconnect",
    ]
    .iter()
    .any(|p| s.contains(p))
}
pub fn generate_remote_name(
    provider: &str,
    display_name: &str,
    existing: &HashSet<String>,
) -> String {
    let prefix = match provider {
        GOOGLE_DRIVE => "GD",
        DROPBOX => "DBX",
        ONEDRIVE => "OD",
        _ => "YD",
    };
    let mut slug = String::new();
    for c in display_name.chars().flat_map(char::to_lowercase) {
        let part = match c {
            'а' => "a",
            'б' => "b",
            'в' => "v",
            'г' => "g",
            'д' => "d",
            'е' | 'ё' => "e",
            'ж' => "zh",
            'з' => "z",
            'и' | 'й' => "i",
            'к' => "k",
            'л' => "l",
            'м' => "m",
            'н' => "n",
            'о' => "o",
            'п' => "p",
            'р' => "r",
            'с' => "s",
            'т' => "t",
            'у' => "u",
            'ф' => "f",
            'х' => "kh",
            'ц' => "ts",
            'ч' => "ch",
            'ш' => "sh",
            'щ' => "shch",
            'ъ' | 'ь' => "",
            'ы' => "y",
            'э' => "e",
            'ю' => "yu",
            'я' => "ya",
            _ => "",
        };
        if c.is_ascii_alphanumeric() {
            slug.push(c);
        } else if !part.is_empty() {
            slug.push_str(part);
        } else if !matches!(c, 'ъ' | 'ь') && !slug.is_empty() && !slug.ends_with('_') {
            slug.push('_');
        }
        if slug.len() >= 32 {
            slug.truncate(32);
            break;
        }
    }
    let slug = slug.trim_matches('_');
    let base = format!(
        "{}_{}",
        prefix,
        if slug.is_empty() { "account" } else { slug }
    );
    let mut name = base.clone();
    let mut n = 2;
    while existing.iter().any(|s| s.eq_ignore_ascii_case(&name)) {
        name = format!("{base}_{n}");
        n += 1;
    }
    name
}
