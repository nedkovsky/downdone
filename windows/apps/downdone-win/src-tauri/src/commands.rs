use crate::{
    dto::*,
    settings::AppSettings,
    state::{AccountUiStatus, AppState, PendingOAuthSession},
};
use downdone_core::{
    cloud::{
        account_manager::{validate_yandex_token, Account},
        oauth::CloudOAuthService,
        providers::{CloudAccountCredentials, CloudProviderKind},
    },
    dependencies::{
        ComponentStatus, DependencyComponentSource, DependencyValidationState, UserPathStore,
    },
    downloads::DownloadRequest,
    models::{
        account::AccountSource,
        download_job::{DownloadEngineKind, DownloadJob, DownloadStatus, LinkResourceType},
    },
    rclone::{RcloneConfigMode, RcloneService, StorageItemKind},
};
use serde::Deserialize;
use std::{
    collections::{BTreeMap, HashSet},
    path::{Path, PathBuf},
    sync::Arc,
};
use tauri::{AppHandle, State};
use tauri_plugin_dialog::DialogExt;
use uuid::Uuid;

type Shared<'a> = State<'a, Arc<AppState>>;
fn err(code: &str, e: impl std::fmt::Display) -> CommandError {
    CommandError::new(code, e.to_string())
}
fn id(value: &str) -> Result<Uuid, CommandError> {
    Uuid::parse_str(value).map_err(|e| err("invalid_id", e))
}
fn account_dto(state: &AppState, a: Account) -> AccountDto {
    let status = state
        .account_statuses
        .read()
        .unwrap_or_else(|e| e.into_inner())
        .get(&a.id)
        .cloned()
        .unwrap_or_default();
    AccountDto {
        id: a.id,
        display_name: a.display_name,
        provider: a.provider_id,
        remote_name: a.remote_name,
        source: match a.source {
            AccountSource::OAuthToken => "oauthToken",
            AccountSource::RcloneConfig => "rcloneConfig",
        }
        .into(),
        is_deletable: a.is_deletable,
        status: if status.status.is_empty() {
            "unchecked".into()
        } else {
            status.status
        },
        error_message: status.error_message,
        backoff_remaining_seconds: status.backoff_remaining_seconds,
        needs_reconnect: status.needs_reconnect,
    }
}
fn component_dto(state: &AppState, c: ComponentStatus) -> ComponentStatusDto {
    let has_custom_path = state.user_paths.get(&c.id).is_some();
    let status = match &c.state {
        DependencyValidationState::Ready => "ready",
        DependencyValidationState::Warning(_) => "warning",
        DependencyValidationState::Failed(_) if c.path.is_none() => "missing",
        DependencyValidationState::Failed(_) => "error",
    };
    ComponentStatusDto {
        id: c.id,
        display_name: c.display_name,
        state: status.into(),
        source: match c.source {
            Some(DependencyComponentSource::Bundled) => "bundled",
            Some(DependencyComponentSource::VerifiedUpdate) => "verifiedUpdate",
            Some(DependencyComponentSource::Downloaded) => "downloaded",
            Some(DependencyComponentSource::User) => "user",
            Some(DependencyComponentSource::System) => "system",
            None => "none",
        }
        .into(),
        version: c.version,
        path: c.path.map(|p| p.to_string_lossy().into_owned()),
        architecture: c.architecture,
        integrity: if c.integrity_verified {
            "verified"
        } else {
            "unknown"
        }
        .into(),
        message: c.message,
        has_custom_path,
    }
}
pub(crate) fn job_dto(state: &AppState, j: &DownloadJob) -> DownloadJobDto {
    let p = &j.persisted;
    let display = state
        .accounts()
        .unwrap_or_default()
        .into_iter()
        .find(|a| a.id == p.account_id)
        .map(|a| a.display_name)
        .unwrap_or_else(|| p.remote_name.clone());
    DownloadJobDto {
        id: p.id.to_string(),
        name: p.name.clone(),
        remote_path: p.source_path.clone(),
        account_id: p.account_id.clone(),
        account_display_name: display,
        engine_kind: serde_json::to_value(p.engine_id)
            .unwrap()
            .as_str()
            .unwrap_or_default()
            .into(),
        is_directory: p.is_directory,
        destination_path: p.local_path.clone(),
        status: serde_json::to_value(p.status)
            .unwrap()
            .as_str()
            .unwrap_or_default()
            .into(),
        downloaded_bytes: p.bytes_downloaded,
        total_bytes: p.total_bytes,
        speed_bytes_per_sec: j.speed,
        eta_seconds: j.eta,
        error_message: p
            .error_message
            .as_ref()
            .map(|e| downdone_core::cloud::oauth::redact_secrets(e)),
        created_at: p.added_at.to_rfc3339(),
        finished_at: p.completed_at.map(|v| v.to_rfc3339()),
        destination_exists: Path::new(&p.local_path).exists(),
        can_retry: state.download_manager.can_retry(j),
        can_redownload: state.download_manager.can_redownload(j),
        can_pause: state.download_manager.can_pause(j),
        can_resume: p.status == DownloadStatus::Paused,
        can_cancel: matches!(
            p.status,
            DownloadStatus::Queued
                | DownloadStatus::Preparing
                | DownloadStatus::Downloading
                | DownloadStatus::Paused
        ),
    }
}
#[tauri::command]
pub fn get_settings(state: Shared<'_>) -> AppSettings {
    state
        .settings
        .read()
        .unwrap_or_else(|e| e.into_inner())
        .clone()
}
#[tauri::command]
pub fn update_settings(
    state: Shared<'_>,
    mut settings: AppSettings,
) -> Result<AppSettings, CommandError> {
    let current = get_settings(state.clone());
    settings.lan_device_id = current.lan_device_id;
    settings.lan_receiving_enabled = current.lan_receiving_enabled;
    state.update_settings(settings)?;
    Ok(get_settings(state))
}
#[tauri::command]
pub fn get_no_sleep(state: Shared<'_>) -> bool {
    *state
        .manual_sleep_enabled
        .lock()
        .unwrap_or_else(|e| e.into_inner())
}
#[tauri::command]
pub fn toggle_no_sleep(state: Shared<'_>) -> bool {
    let enabled = !get_no_sleep(state.clone());
    state.set_no_sleep(enabled);
    enabled
}
async fn pick(
    app: AppHandle,
    initial_dir: Option<String>,
    folder: bool,
) -> Result<Option<String>, CommandError> {
    let mut dialog = app.dialog().file();
    if let Some(dir) = initial_dir {
        dialog = dialog.set_directory(dir);
    }
    let (tx, rx) = tokio::sync::oneshot::channel();
    let callback = move |path: Option<tauri_plugin_dialog::FilePath>| {
        let _ = tx.send(path);
    };
    if folder {
        dialog.pick_folder(callback);
    } else {
        dialog.pick_file(callback);
    }
    let result = rx.await.map_err(|e| err("dialog", e))?;
    result
        .map(|p| {
            p.into_path()
                .map(|p| p.to_string_lossy().into_owned())
                .map_err(|e| err("dialog", e))
        })
        .transpose()
}
#[tauri::command]
pub async fn pick_folder(
    app: AppHandle,
    initial_dir: Option<String>,
) -> Result<Option<String>, CommandError> {
    pick(app, initial_dir, true).await
}
#[tauri::command]
pub async fn pick_executable(
    app: AppHandle,
    initial_dir: Option<String>,
) -> Result<Option<String>, CommandError> {
    pick(app, initial_dir, false).await
}
#[tauri::command]
pub fn reveal_in_explorer(path: String) -> Result<(), CommandError> {
    let p = Path::new(&path);
    if !p.exists() {
        return Err(CommandError::new("path", "Path does not exist"));
    }
    #[cfg(windows)]
    let mut command = {
        use std::os::windows::process::CommandExt;
        if path.contains('"') {
            return Err(CommandError::new("path", "Invalid path characters"));
        }
        let normalized = path.replace('/', "\\");
        let mut c = std::process::Command::new("explorer.exe");
        c.raw_arg(format!("/select,\"{normalized}\""));
        c
    };
    #[cfg(target_os = "macos")]
    let mut command = {
        let mut c = std::process::Command::new("open");
        c.args(["-R", &path]);
        c
    };
    #[cfg(all(not(windows), not(target_os = "macos")))]
    let mut command = {
        let mut c = std::process::Command::new("xdg-open");
        c.arg(if p.is_dir() {
            p
        } else {
            p.parent().unwrap_or(p)
        });
        c
    };
    command.spawn().map_err(|e| err("path", e))?;
    Ok(())
}
#[tauri::command]
pub fn check_paths_exist(paths: Vec<String>) -> Vec<bool> {
    paths.iter().map(|p| Path::new(p).exists()).collect()
}
#[tauri::command]
pub async fn download_component(
    app: AppHandle,
    state: Shared<'_>,
    id: String,
) -> Result<ComponentStatusDto, CommandError> {
    crate::installer::download(&app, &state, &id)
        .await
        .map_err(|e| err("component_download", e))?;
    Ok(component_dto(
        &state,
        state.dependencies.validate(&id).await,
    ))
}
#[tauri::command]
pub async fn download_missing_components(
    app: AppHandle,
    state: Shared<'_>,
) -> Result<Vec<ComponentStatusDto>, CommandError> {
    let mut result = Vec::new();
    for id in state.dependencies.component_ids() {
        let mut status = state.dependencies.validate(&id).await;
        if !status.is_available {
            crate::installer::download(&app, &state, &id)
                .await
                .map_err(|e| err("component_download", e))?;
            status = state.dependencies.validate(&id).await;
        }
        result.push(component_dto(&state, status));
    }
    Ok(result)
}
#[tauri::command]
pub async fn remove_downloaded_component(
    state: Shared<'_>,
    id: String,
) -> Result<ComponentStatusDto, CommandError> {
    crate::installer::remove_downloaded(&state, &id).map_err(|e| err("component_download", e))?;
    Ok(component_dto(
        &state,
        state.dependencies.validate(&id).await,
    ))
}
#[tauri::command]
pub async fn list_components(state: Shared<'_>) -> Result<Vec<ComponentStatusDto>, CommandError> {
    validate_all_components(state).await
}
#[tauri::command]
pub async fn validate_all_components(
    state: Shared<'_>,
) -> Result<Vec<ComponentStatusDto>, CommandError> {
    Ok(state
        .dependencies
        .validate_all()
        .await
        .into_iter()
        .map(|c| component_dto(&state, c))
        .collect())
}
#[tauri::command]
pub async fn validate_component(
    state: Shared<'_>,
    id: String,
) -> Result<ComponentStatusDto, CommandError> {
    Ok(component_dto(
        &state,
        state.dependencies.validate(&id).await,
    ))
}
#[tauri::command]
pub async fn set_custom_component_path(
    state: Shared<'_>,
    id: String,
    path: String,
) -> Result<ComponentStatusDto, CommandError> {
    let mut settings = state
        .settings
        .read()
        .unwrap_or_else(|e| e.into_inner())
        .clone();
    settings.custom_component_paths.insert(id.clone(), path);
    state.update_settings(settings)?;
    validate_component(state, id).await
}
#[tauri::command]
pub async fn reset_component_path(
    state: Shared<'_>,
    id: String,
) -> Result<ComponentStatusDto, CommandError> {
    let mut settings = state
        .settings
        .read()
        .unwrap_or_else(|e| e.into_inner())
        .clone();
    settings.custom_component_paths.remove(&id);
    state.update_settings(settings)?;
    validate_component(state, id).await
}
#[tauri::command]
pub fn list_accounts(state: Shared<'_>) -> Result<Vec<AccountDto>, CommandError> {
    Ok(state
        .accounts()?
        .into_iter()
        .map(|a| account_dto(&state, a))
        .collect())
}
#[tauri::command]
pub async fn refresh_accounts(state: Shared<'_>) -> Result<Vec<AccountDto>, CommandError> {
    Ok(state
        .refresh_accounts()
        .await?
        .into_iter()
        .map(|a| account_dto(&state, a))
        .collect())
}
#[tauri::command]
pub async fn check_account(
    state: Shared<'_>,
    account_id: String,
) -> Result<AccountDto, CommandError> {
    let a = state
        .accounts()?
        .into_iter()
        .find(|a| a.id == account_id)
        .ok_or_else(|| CommandError::new("account", "Account not found"))?;
    state
        .account_statuses
        .write()
        .unwrap_or_else(|e| e.into_inner())
        .insert(
            account_id.clone(),
            AccountUiStatus {
                status: "checking".into(),
                ..Default::default()
            },
        );
    let result = match state.rclone_path() {
        Ok(path) => state
            .account_manager
            .check_account(&path, &a)
            .await
            .map_err(|e| err("account", e)),
        Err(e) => Err(e),
    };
    let status = match &result {
        Ok(()) => AccountUiStatus {
            status: "connected".into(),
            ..Default::default()
        },
        Err(e) => AccountUiStatus {
            status: "error".into(),
            error_message: Some(e.message.clone()),
            ..Default::default()
        },
    };
    state
        .account_statuses
        .write()
        .unwrap_or_else(|e| e.into_inner())
        .insert(account_id, status);
    result?;
    Ok(account_dto(&state, a))
}
#[tauri::command]
pub async fn verify_yandex_token(state: Shared<'_>, token: String) -> Result<(), CommandError> {
    let token = validate_yandex_token(&token).map_err(|e| err("credentials", e))?;
    let path = state.rclone_path()?;
    RcloneService::new(
        &path,
        state.runner.as_ref(),
        &state.session,
        None,
        RcloneConfigMode::TemporaryYandex {
            remote_name: "verify".into(),
            normalized_token_json: token,
        },
    )
    .check_connection("verify")
    .await
    .map_err(|e| err("credentials", e))
}
fn existing(state: &AppState) -> HashSet<String> {
    state
        .system_remotes
        .read()
        .unwrap_or_else(|e| e.into_inner())
        .iter()
        .map(|r| r.name.clone())
        .collect()
}
#[tauri::command]
pub fn add_yandex_account(
    state: Shared<'_>,
    display_name: String,
    token: String,
) -> Result<AccountDto, CommandError> {
    let a = state
        .account_manager
        .add_yandex_account(&display_name, &token, &existing(&state))
        .map_err(|e| err("account", e))?;
    Ok(account_dto(&state, a))
}
#[tauri::command]
pub async fn start_cloud_oauth(
    state: Shared<'_>,
    provider: String,
    client_id: Option<String>,
    client_secret: Option<String>,
    onedrive_drive_type: Option<String>,
) -> Result<OAuthPendingResultDto, CommandError> {
    let kind = match provider.as_str() {
        "google-drive" => CloudProviderKind::GoogleDrive,
        "dropbox" => CloudProviderKind::Dropbox,
        "onedrive" => CloudProviderKind::Onedrive,
        _ => return Err(CommandError::new("provider", "Unsupported provider")),
    };
    let profile = kind.profile();
    let mut options = profile.default_options.clone();
    if let Some(v) = onedrive_drive_type {
        if kind == CloudProviderKind::Onedrive {
            options.insert("drive_type".into(), v);
        }
    }
    let mut authorize_options = options.clone();
    if let Some(v) = &client_id {
        authorize_options.insert("client_id".into(), v.clone());
    }
    if let Some(v) = &client_secret {
        authorize_options.insert("client_secret".into(), v.clone());
    }
    let path = state.rclone_path()?;
    let runner = state.runner.clone();
    let profile_clone = profile.clone();
    let task = tokio::spawn(async move {
        CloudOAuthService
            .authorize(&path, &profile_clone, &authorize_options, runner.as_ref())
            .await
    });
    {
        let mut active = state
            .active_oauth_abort
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        if active.is_some() {
            task.abort();
            return Err(CommandError::new(
                "oauth",
                "Authorization already in progress",
            ));
        }
        *active = Some(task.abort_handle());
    }
    let result = task.await;
    state
        .active_oauth_abort
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .take();
    let token = result
        .map_err(|e| err("oauth", e))?
        .map_err(|e| err("oauth", e))?;
    Ok(state.store_pending_oauth(PendingOAuthSession {
        provider_id: provider,
        credentials: CloudAccountCredentials {
            client_id,
            client_secret,
            options,
            token,
        },
        suggested_display_name: profile.id.into(),
        drive_info_summary: None,
        created_at: state.clock.now(),
    }))
}
#[tauri::command]
pub fn cancel_cloud_oauth(state: Shared<'_>) {
    state.cancel_oauth();
}
#[tauri::command]
pub fn complete_cloud_oauth(
    state: Shared<'_>,
    session_id: String,
    display_name: String,
    reconnect_account_id: Option<String>,
) -> Result<AccountDto, CommandError> {
    let pending = state
        .consume_pending_oauth(&session_id)
        .ok_or_else(|| CommandError::new("oauth", "Session expired or not found"))?;
    let a = if let Some(id) = reconnect_account_id {
        let a = state
            .accounts()?
            .into_iter()
            .find(|a| a.id == id && a.provider_id == pending.provider_id)
            .ok_or_else(|| {
                CommandError::new("account", "Account not found or provider mismatch")
            })?;
        state
            .account_manager
            .reconnect_account(&id, pending.credentials)
            .map_err(|e| err("account", e))?;
        state
            .account_statuses
            .write()
            .unwrap_or_else(|e| e.into_inner())
            .remove(&id);
        a
    } else {
        state
            .account_manager
            .add_cloud_account(
                &pending.provider_id,
                &display_name,
                pending.credentials,
                &existing(&state),
            )
            .map_err(|e| err("account", e))?
    };
    Ok(account_dto(&state, a))
}
#[tauri::command]
pub fn rename_account(
    state: Shared<'_>,
    account_id: String,
    new_display_name: String,
) -> Result<AccountDto, CommandError> {
    let a = state
        .account_manager
        .rename_account(&account_id, &new_display_name)
        .map_err(|e| err("account", e))?;
    Ok(account_dto(&state, a))
}
#[tauri::command]
pub fn delete_account(state: Shared<'_>, account_id: String) -> Result<(), CommandError> {
    state.delete_account(&account_id)
}
#[tauri::command]
pub async fn list_directory(
    state: Shared<'_>,
    account_id: String,
    remote_path: String,
) -> Result<DirectoryListingDto, CommandError> {
    let items = state
        .list_directory(&account_id, &remote_path)
        .await?
        .into_iter()
        .map(|i| StorageItemDto {
            id: i.id,
            name: i.name,
            remote_path: i.path,
            is_directory: i.kind == StorageItemKind::Folder,
            size_bytes: i.size.and_then(|n| u64::try_from(n).ok()),
            modified_at: i.modified.map(|d| d.to_rfc3339()),
        })
        .collect();
    Ok(DirectoryListingDto {
        account_id,
        remote_path,
        items,
    })
}
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct EnqueueItem {
    pub remote_path: String,
    pub name: String,
    pub is_directory: bool,
    pub size_bytes: Option<i64>,
}
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct EnqueueRcloneRequest {
    pub account_id: String,
    pub destination_dir: String,
    pub items: Vec<EnqueueItem>,
    #[serde(default)]
    pub allow_overwrite: bool,
}
#[tauri::command]
pub fn list_downloads(state: Shared<'_>) -> Vec<DownloadJobDto> {
    state
        .download_manager
        .jobs()
        .iter()
        .map(|j| job_dto(&state, j))
        .collect()
}
#[tauri::command]
pub fn enqueue_rclone_downloads(
    state: Shared<'_>,
    request: EnqueueRcloneRequest,
) -> Result<Vec<String>, CommandError> {
    if request.destination_dir.trim().is_empty() {
        return Err(CommandError::new("path", "Destination folder is required"));
    }
    let a = state
        .accounts()?
        .into_iter()
        .find(|a| a.id == request.account_id)
        .ok_or_else(|| CommandError::new("account", "Account not found"))?;
    let mut requests = Vec::new();
    for item in request.items {
        let name = Path::new(&item.name);
        if name.components().count() != 1
            || !matches!(
                name.components().next(),
                Some(std::path::Component::Normal(_))
            )
        {
            return Err(CommandError::new("path", "Invalid item name"));
        }
        requests.push(DownloadRequest {
            account_id: a.id.clone(),
            remote_name: a.remote_name.clone(),
            public_key: None,
            provider_id: a.provider_id.clone(),
            engine_id: DownloadEngineKind::Rclone,
            is_directory: item.is_directory,
            resource_type: if item.is_directory {
                LinkResourceType::Folder
            } else {
                LinkResourceType::File
            },
            source_path: item.remote_path,
            local_path: PathBuf::from(&request.destination_dir)
                .join(&item.name)
                .to_string_lossy()
                .into_owned(),
            name: item.name,
            expected_size: item.size_bytes,
            allow_overwrite: request.allow_overwrite,
            metadata: BTreeMap::new(),
            torrent: None,
            transient_source_url: None,
        });
    }
    Ok(state
        .download_manager
        .enqueue(requests)
        .into_iter()
        .map(|id| id.to_string())
        .collect())
}
#[tauri::command]
pub async fn pause_download(state: Shared<'_>, job_id: String) -> Result<(), CommandError> {
    state.download_manager.pause(id(&job_id)?).await;
    Ok(())
}
#[tauri::command]
pub fn resume_download(state: Shared<'_>, job_id: String) -> Result<(), CommandError> {
    state.download_manager.resume(id(&job_id)?);
    Ok(())
}
#[tauri::command]
pub async fn pause_all_downloads(state: Shared<'_>) -> Result<(), CommandError> {
    for j in state.download_manager.jobs() {
        state.download_manager.pause(j.persisted.id).await;
    }
    Ok(())
}
#[tauri::command]
pub fn resume_all_downloads(state: Shared<'_>) {
    state.download_manager.resume_all();
}
#[tauri::command]
pub async fn cancel_download(state: Shared<'_>, job_id: String) -> Result<(), CommandError> {
    state.download_manager.cancel(id(&job_id)?).await;
    Ok(())
}
#[tauri::command]
pub async fn cancel_all_downloads(state: Shared<'_>) -> Result<(), CommandError> {
    state.download_manager.cancel_all_immediately().await;
    Ok(())
}
#[tauri::command]
pub fn retry_download(state: Shared<'_>, job_id: String) -> Result<Option<String>, CommandError> {
    Ok(state
        .download_manager
        .retry(id(&job_id)?)
        .map(|id| id.to_string()))
}
#[tauri::command]
pub fn redownload(state: Shared<'_>, job_id: String) -> Result<Option<String>, CommandError> {
    Ok(state
        .download_manager
        .redownload(id(&job_id)?)
        .map(|id| id.to_string()))
}
#[tauri::command]
pub fn remove_download(state: Shared<'_>, job_id: String) -> Result<(), CommandError> {
    state.download_manager.remove_job(id(&job_id)?);
    Ok(())
}
#[tauri::command]
pub fn clear_download_history(state: Shared<'_>) {
    state.download_manager.clear_history();
}
#[tauri::command]
pub fn clear_attention_downloads(state: Shared<'_>) {
    state.download_manager.clear_attention_jobs();
}

#[tauri::command]
pub fn lan_get_state(state: Shared<'_>) -> downdone_core::lan::manager::LanSnapshot {
    state.lan_manager.snapshot()
}
#[tauri::command]
pub async fn lan_set_receiving(state: Shared<'_>, enabled: bool) -> Result<(), CommandError> {
    state
        .lan_manager
        .set_receiving_enabled(enabled)
        .await
        .map_err(|e| err("lan", e))?;
    let mut settings = get_settings(state.clone());
    settings.lan_receiving_enabled = enabled;
    if let Err(e) = state.update_settings(settings) {
        let _ = state.lan_manager.set_receiving_enabled(!enabled).await;
        return Err(e);
    }
    Ok(())
}
#[tauri::command]
pub async fn lan_set_browsing(state: Shared<'_>, enabled: bool) -> Result<(), CommandError> {
    state
        .lan_manager
        .set_browsing_enabled(enabled)
        .await
        .map_err(|e| err("lan", e))
}
#[tauri::command]
pub async fn lan_pick_files(app: AppHandle) -> Result<Vec<String>, CommandError> {
    let (tx, rx) = tokio::sync::oneshot::channel();
    app.dialog().file().pick_files(move |paths| {
        let _ = tx.send(paths);
    });
    rx.await
        .map_err(|e| err("dialog", e))?
        .unwrap_or_default()
        .into_iter()
        .map(|p| {
            p.into_path()
                .map(|p| p.to_string_lossy().into_owned())
                .map_err(|e| err("dialog", e))
        })
        .collect()
}
#[tauri::command]
pub async fn lan_pick_folder(app: AppHandle) -> Result<Option<String>, CommandError> {
    pick(app, None, true).await
}
#[tauri::command]
pub async fn lan_send_paths(
    state: Shared<'_>,
    peer_id: String,
    paths: Vec<String>,
) -> Result<Uuid, CommandError> {
    state
        .lan_manager
        .send_paths(&peer_id, paths.into_iter().map(Into::into).collect())
        .await
        .map_err(|e| err("lan", e))
}
#[tauri::command]
pub fn lan_cancel_transfer(state: Shared<'_>, transfer_id: Uuid) {
    state.lan_manager.cancel_transfer(transfer_id);
}
#[tauri::command]
pub fn lan_accept_incoming(
    state: Shared<'_>,
    request_id: Uuid,
    destination_dir: Option<String>,
) -> Result<(), CommandError> {
    let dest = destination_dir
        .map(Into::into)
        .unwrap_or_else(|| get_settings(state.clone()).effective_download_dir());
    state
        .lan_manager
        .accept_incoming(request_id, dest)
        .map_err(|e| err("lan", e))
}
#[tauri::command]
pub fn lan_decline_incoming(state: Shared<'_>, request_id: Uuid) {
    state.lan_manager.decline_incoming(request_id);
}
