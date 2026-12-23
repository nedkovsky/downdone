use crate::{
    dto::*,
    settings::{AppSettings, OverwriteBehavior},
    state::{
        default_hostname, AccountUiStatus, ActiveP2pReceive, AppState, PendingOAuthSession,
    },
};
use downdone_core::http::browser_output::BrowserOutput;
use downdone_core::{
    cloud::{
        account_manager::{validate_yandex_token, Account},
        oauth::CloudOAuthService,
        providers::{CloudAccountCredentials, CloudProviderKind},
    },
    dependencies::{ComponentStatus, DependencyComponentSource, DependencyValidationState},
    downloads::{
        upload::{
            destination_remote_path, local_item_size, local_source_is_directory,
            upload_destination_spec, validate_item_name, validate_local_source,
            validate_remote_name, validate_remote_path, CloudUploadAuthorizationState,
        },
        DownloadRequest,
    },
    http::{
        extract_clipboard_url, resolve_link, safe_local_name, validate_public_url,
        ResolvedLinkKind, SafeHttpProxy,
    },
    lan::manager::LanSnapshot,
    media::{
        classify_media_url, load_photo_post, supports_photo_post_url, MediaError, MediaPlatform,
    },
    models::{
        account::AccountSource,
        download_job::{
            history_website_url, DownloadEngineKind, DownloadJob, DownloadStatus, LinkResourceType,
            TorrentFileEntry as JobTorrentFileEntry, TorrentJobInfo,
            TorrentMetadata as JobTorrentMetadata, TorrentOutputPlan, TorrentSourceKind,
        },
    },
    p2p::{
        compute_file_sha256, parse_p2p_share_link, prepare_send_manifest,
        read_image_for_thumbnail, read_verified_chunk, verify_sender_tail_hash, P2pManifest,
        P2pReceiveSession, P2pResumeCheckpoint, MAX_THUMBNAIL_SOURCE_BYTES,
        P2P_LOCAL_RESUME_RETENTION_SECS,
    },
    preview::{
        service::{ArchivePreviewContext, PreviewOpenOutcome, PreviewOpenRequest},
        PreviewError, PreviewFormat, PreviewSourceTier, RemoteFileTarget,
    },
    rclone::{RcloneConfigMode, RcloneService, StorageItemKind},
    torrent::{
        clear_metadata_cache, create_torrent_from_path, parse_magnet_uri, parse_torrent_bytes,
        resolve_magnet_metadata as core_resolve_magnet_metadata, TorrentMetadata,
    },
};
use serde::Deserialize;
use std::{
    collections::{BTreeMap, HashMap, HashSet},
    path::{Path, PathBuf},
    sync::{atomic::Ordering, Arc, Mutex},
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};
use tauri::{AppHandle, Emitter, Manager, State};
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
    let upload_authorization = state
        .account_manager
        .upload_authorization_state(&a)
        .as_str()
        .to_string();
    AccountDto {
        id: a.id,
        display_name: a.display_name,
        provider: a.provider_id,
        remote_name: a.remote_name,
        source: match a.source {
            AccountSource::OAuthToken => "oauthToken",
            AccountSource::RcloneConfig => "rcloneConfig",
            AccountSource::LocalFolder => "localFolder",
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
        upload_authorization,
    }
}
fn component_dto(state: &AppState, c: ComponentStatus) -> ComponentStatusDto {
    let has_custom_path = state.has_custom_component_path(&c.id);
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
pub(crate) fn job_dto_with_accounts(
    state: &AppState,
    j: &DownloadJob,
    account_names: &HashMap<String, String>,
) -> DownloadJobDto {
    let p = &j.persisted;
    let display = account_names
        .get(&p.account_id)
        .cloned()
        .unwrap_or_else(|| {
            if !p.remote_name.is_empty() {
                p.remote_name.clone()
            } else {
                p.provider_label.clone().unwrap_or_default()
            }
        });
    let is_seeding = matches!(
        p.status,
        DownloadStatus::Preparing | DownloadStatus::Downloading
    ) && j.stage.as_deref() == Some("seeding");
    let can_stop_seeding = is_seeding && p.engine_id == DownloadEngineKind::Torrent;
    DownloadJobDto {
        id: p.id.to_string(),
        name: p.name.clone(),
        source: j
            .history_source_folder()
            .filter(|_| account_names.contains_key(&p.account_id))
            .map(|path| DownloadSourceDto::StorageFolder { path })
            .or_else(|| {
                j.history_source_url().map(|url| DownloadSourceDto::Website {
                    url: url.to_string(),
                })
            }),
        account_id: p.account_id.clone(),
        account_display_name: display,
        engine_kind: serde_json::to_value(p.engine_id)
            .unwrap()
            .as_str()
            .unwrap_or_default()
            .into(),
        direction: serde_json::to_value(p.direction)
            .unwrap()
            .as_str()
            .unwrap_or_default()
            .into(),
        is_upload: j.is_upload(),
        upload_needs_reconnect: j.upload_needs_reconnect(),
        is_directory: p.is_directory,
        destination_path: j.display_destination(),
        destination_volume_label: p.metadata.get("destinationVolumeLabel").cloned(),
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
        destination_exists: !j.is_upload() && Path::new(&p.local_path).exists(),
        can_retry: state.download_manager.can_retry(j),
        can_redownload: state.download_manager.can_redownload(j),
        can_pause: state.download_manager.can_pause(j),
        can_resume: p.status == DownloadStatus::Paused,
        can_cancel: matches!(
            p.status,
            DownloadStatus::Queued
                | DownloadStatus::WaitingForDisk
                | DownloadStatus::Preparing
                | DownloadStatus::Downloading
                | DownloadStatus::Paused
        ),
        can_replace_link: !j.is_upload()
            && !p.is_directory
            && matches!(
                p.status,
                DownloadStatus::Paused
                    | DownloadStatus::Failed
                    | DownloadStatus::Interrupted
                    | DownloadStatus::WaitingForDisk
            )
            && !matches!(
                p.engine_id,
                DownloadEngineKind::P2pShare
                    | DownloadEngineKind::LanShare
                    | DownloadEngineKind::Torrent
                    | DownloadEngineKind::ArchiveExtract
            ),
        provider_label: p.provider_label.clone(),
        torrent_peers: j.peer_count.and_then(|v| u32::try_from(v).ok()),
        torrent_seeders: j.seeder_count.and_then(|v| u32::try_from(v).ok()),
        torrent_privacy: j.torrent_privacy,
        upload_speed_bytes_per_sec: j.upload_speed,
        share_ratio: j.seed_ratio,
        is_seeding,
        can_stop_seeding,
        thumbnail_url: p.media_thumbnail_url.clone(),
        archive_extracted_files: j.archive_extracted_files(),
        archive_total_files: j.archive_total_files(),
        archive_uncompressed_written: j.archive_uncompressed_written(),
        archive_uncompressed_total: j.archive_uncompressed_total(),
        archive_current_entry: j.archive_current_entry.clone(),
        archive_entry_paths: j.archive_entry_paths(),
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
#[tauri::command]
pub fn set_no_sleep(state: Shared<'_>, enabled: bool) -> bool {
    state.set_no_sleep(enabled);
    enabled
}
#[tauri::command]
pub async fn sleep_computer(state: Shared<'_>) -> Result<(), CommandError> {
    state.set_no_sleep(false);
    state.download_manager.update_sleep_assertion();
    #[cfg(windows)]
    {
        tokio::task::spawn_blocking(downdone_platform_win::suspend_system)
            .await
            .map_err(|e| err("power", e))?
            .map_err(|e| err("power", e))?;
        Ok(())
    }
    #[cfg(not(windows))]
    {
        Err(err("power", "System sleep is only supported on Windows"))
    }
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
pub async fn pick_download_folder(
    app: AppHandle,
    initial_dir: Option<String>,
) -> Result<Option<String>, CommandError> {
    use downdone_core::downloads::volume::{DestinationVolumes, SystemVolumes};
    let Some(path) = pick(app, initial_dir, true).await? else { return Ok(None) };
    let pinned = SystemVolumes.bind(Path::new(&path)).map_err(|e| err("path", e))?;
    Ok(Some(pinned.map(|target| target.path.to_string_lossy().into_owned()).unwrap_or(path)))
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
    let key = state.user_path_key_for_component(&id)?;
    let mut settings = state
        .settings
        .read()
        .unwrap_or_else(|e| e.into_inner())
        .clone();
    settings.custom_component_paths.remove(&id);
    if path.trim().is_empty() {
        settings.custom_component_paths.remove(&key);
    } else {
        settings.custom_component_paths.insert(key, path);
    }
    state.update_settings(settings)?;
    validate_component(state, id).await
}
#[tauri::command]
pub async fn reset_component_path(
    state: Shared<'_>,
    id: String,
) -> Result<ComponentStatusDto, CommandError> {
    let key = state.user_path_key_for_component(&id)?;
    let mut settings = state
        .settings
        .read()
        .unwrap_or_else(|e| e.into_inner())
        .clone();
    settings.custom_component_paths.remove(&id);
    settings.custom_component_paths.remove(&key);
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
pub async fn connect_icloud_drive(
    app: AppHandle,
    state: Shared<'_>,
) -> Result<Option<AccountDto>, CommandError> {
    let initial_dir = std::env::var_os("USERPROFILE")
        .map(|home| PathBuf::from(home).join("iCloud Drive"))
        .filter(|path| path.is_dir())
        .map(|path| path.to_string_lossy().into_owned());
    let Some(folder) = pick(app, initial_dir, true).await? else {
        return Ok(None);
    };
    let a = state
        .account_manager
        .add_icloud_folder(Path::new(&folder))
        .map_err(|e| err("account", e))?;
    state.refresh_account_name_cache();
    Ok(Some(account_dto(&state, a)))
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
    let result = if a.source == AccountSource::LocalFolder {
        match a.folder_path.clone() {
            Some(folder) => tokio::task::spawn_blocking(move || {
                downdone_core::cloud::icloud::list_directory(&folder, "", "").map(|_| ())
            })
            .await
            .map_err(|e| err("account", e))
            .and_then(|result| result.map_err(|e| err("account", e))),
            None => Err(CommandError::new("account", "The iCloud Drive folder is unavailable")),
        }
    } else {
        match state.rclone_path() {
            Ok(path) => state
                .account_manager
                .check_account(&path, &a)
                .await
                .map_err(|e| err("account", e)),
            Err(e) => Err(e),
        }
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
    state.refresh_account_name_cache();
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
    state.refresh_account_name_cache();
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
    state.refresh_account_name_cache();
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
    pub relative_path: Option<Vec<String>>,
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
    let account_names = state.account_display_names();
    state
        .download_manager
        .jobs()
        .iter()
        .map(|j| job_dto_with_accounts(&state, j, &account_names))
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
    let destination_dir = PathBuf::from(&request.destination_dir);
    let planned = request.items.iter().any(|item| item.relative_path.is_some());
    let mut folders = HashSet::new();
    let mut planned_paths = HashSet::new();
    let mut required = 0u64;
    if planned && (!destination_dir.is_dir() || !destination_dir.is_absolute()) {
        return Err(CommandError::new("path", "Destination folder is unavailable"));
    }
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
        let destination = if planned {
            let components = item.relative_path.as_ref()
                .filter(|parts| parts.last() == Some(&item.name))
                .ok_or_else(|| CommandError::new("path", "Invalid cloud download plan target"))?;
            let target = planned_cloud_destination(&destination_dir, components, item.is_directory)?;
            let target_key = target.to_string_lossy().to_lowercase();
            let relative_source = components.join("/");
            let source_matches = item.remote_path == relative_source || item.remote_path
                .strip_suffix(&relative_source).is_some_and(|prefix| prefix.ends_with('/'));
            if !planned_paths.insert(target_key) || !source_matches {
                return Err(CommandError::new("path", "Invalid cloud download plan target"));
            }
            if item.is_directory {
                folders.insert(target);
                continue;
            }
            let size = item.size_bytes.and_then(|size| u64::try_from(size).ok())
                .ok_or_else(|| CommandError::new("path", "Cloud file size is unknown"))?;
            required = required.checked_add(size)
                .ok_or_else(|| CommandError::new("path", "Cloud download size is too large"))?;
            if let Some(parent) = target.parent() {
                folders.insert(parent.to_owned());
            }
            target
        } else {
            destination_dir.join(name)
        };
        let engine_id = if a.source == AccountSource::LocalFolder {
            if item.remote_path.rsplit('/').next() != Some(item.name.as_str()) {
                return Err(CommandError::new("path", "Invalid iCloud Drive item name"));
            }
            DownloadEngineKind::IcloudDrive
        } else {
            DownloadEngineKind::Rclone
        };
        requests.push(DownloadRequest {
            account_id: a.id.clone(),
            remote_name: a.remote_name.clone(),
            public_key: None,
            provider_id: a.provider_id.clone(),
            engine_id,
            direction: downdone_core::models::download_job::JobDirection::Download,
            destination_remote_path: String::new(),
            is_directory: item.is_directory,
            resource_type: if item.is_directory {
                LinkResourceType::Folder
            } else {
                LinkResourceType::File
            },
            source_path: item.remote_path,
            local_path: destination.to_string_lossy().into_owned(),
            name: item.name,
            expected_size: item.size_bytes,
            allow_overwrite: request.allow_overwrite,
            metadata: BTreeMap::new(),
            torrent: None,
            transient_source_url: None,
        });
    }
    if planned {
        let available = downdone_core::local_disks::available_bytes(&destination_dir)
            .map_err(|e| err("path", e))?;
        if required > available {
            return Err(CommandError::new("path", "Insufficient destination space"));
        }
        for folder in folders {
            std::fs::create_dir_all(folder).map_err(|e| err("path", e))?;
        }
    }
    Ok(state
        .download_manager
        .enqueue(requests)
        .into_iter()
        .map(|id| id.to_string())
        .collect())
}
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct UploadItem {
    pub local_path: String,
    #[serde(default)]
    pub allow_overwrite: bool,
}
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct EnqueueUploadRequest {
    pub account_id: String,
    pub remote_parent_path: String,
    pub items: Vec<UploadItem>,
}
#[tauri::command]
pub fn upload_authorization_state(
    state: Shared<'_>,
    account_id: String,
) -> Result<String, CommandError> {
    let account = state
        .accounts()?
        .into_iter()
        .find(|a| a.id == account_id)
        .ok_or_else(|| CommandError::new("account", "Account not found"))?;
    Ok(state
        .account_manager
        .upload_authorization_state(&account)
        .as_str()
        .into())
}
#[tauri::command]
pub async fn enqueue_uploads(
    state: Shared<'_>,
    request: EnqueueUploadRequest,
) -> Result<Vec<String>, CommandError> {
    let account = state
        .accounts()?
        .into_iter()
        .find(|a| a.id == request.account_id)
        .ok_or_else(|| CommandError::new("account", "Account not found"))?;
    let authorization = state.account_manager.upload_authorization_state(&account);
    match authorization {
        CloudUploadAuthorizationState::RequiresReconnect => {
            return Err(CommandError::new(
                "upload_permission",
                "Uploading is not allowed for this account. Reconnect it and grant write access.",
            ))
        }
        CloudUploadAuthorizationState::Unsupported => {
            return Err(CommandError::new(
                "upload_unsupported",
                "Upload is not available for this account. Reconnect it with write access.",
            ))
        }
        CloudUploadAuthorizationState::Available | CloudUploadAuthorizationState::Unknown => {}
    }
    let parent = validate_remote_path(&request.remote_parent_path)
        .map_err(|e| err("path", e))?;
    let local_folder = account.source == AccountSource::LocalFolder;
    if !local_folder {
        validate_remote_name(&account.remote_name).map_err(|e| err("path", e))?;
        upload_destination_spec(&account.remote_name, &parent).map_err(|e| err("path", e))?;
    }
    let account_id = account.id.clone();
    let remote_name = account.remote_name.clone();
    let provider_id = account.provider_id.clone();
    let scan_parent = parent.clone();
    let items = request.items;
    // Stat and validate selected sources on the blocking pool. Directory sizes
    // are intentionally not pre-scanned: rclone reports actual progress, and a
    // large recursive walk must not stall the Tauri command thread.
    let validated = tokio::task::spawn_blocking(move || {
        let mut validated = Vec::with_capacity(items.len());
        for item in items {
            let source = PathBuf::from(&item.local_path);
            let is_directory = local_source_is_directory(&source).map_err(|e| err("path", e))?;
            validate_local_source(&source, is_directory).map_err(|e| err("path", e))?;
            let name = source
                .file_name()
                .and_then(|n| n.to_str())
                .ok_or_else(|| CommandError::new("path", "Invalid file or folder name for upload"))?;
            let name = validate_item_name(name).map_err(|e| err("path", e))?;
            let destination =
                destination_remote_path(&scan_parent, &name).map_err(|e| err("path", e))?;
            let size = if is_directory {
                None
            } else {
                local_item_size(&source, false)
            };
            validated.push((
                item.local_path,
                name,
                is_directory,
                destination,
                size,
                item.allow_overwrite,
            ));
        }
        Ok::<_, CommandError>(validated)
    })
    .await
    .map_err(|e| CommandError::new("upload", e.to_string()))??;
    if validated.is_empty() {
        return Err(CommandError::new("path", "No files selected for upload."));
    }
    let engine_id = if local_folder {
        DownloadEngineKind::IcloudDrive
    } else {
        DownloadEngineKind::Rclone
    };
    let requests = validated
        .into_iter()
        .map(
            |(local_path, name, is_directory, destination, size, allow_overwrite)| {
                DownloadRequest::new_upload(
                    account_id.clone(),
                    remote_name.clone(),
                    provider_id.clone(),
                    engine_id,
                    local_path,
                    destination,
                    name,
                    is_directory,
                    size,
                    allow_overwrite,
                )
            },
        )
        .collect();
    Ok(state
        .download_manager
        .enqueue(requests)
        .into_iter()
        .map(|id| id.to_string())
        .collect())
}

fn planned_cloud_destination(
    root: &Path,
    components: &[String],
    directory: bool,
) -> Result<PathBuf, CommandError> {
    downdone_core::torrent::path_policy::validate_relative_path(components)
        .map_err(|e| err("path", e))?;
    let canonical_root = std::fs::canonicalize(root).map_err(|e| err("path", e))?;
    let mut target = root.to_owned();
    for (index, component) in components.iter().enumerate() {
        target.push(component);
        match std::fs::symlink_metadata(&target) {
            Ok(info) => {
                let expects_directory = index + 1 < components.len() || directory;
                let canonical = std::fs::canonicalize(&target).map_err(|e| err("path", e))?;
                if info.is_dir() != expects_directory
                    || info.file_type().is_symlink()
                    || !canonical.starts_with(&canonical_root)
                {
                    return Err(CommandError::new("path", "Cloud download plan target conflicts"));
                }
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            Err(e) => return Err(err("path", e)),
        }
    }
    Ok(target)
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
// Async on purpose: note persistence spawns LAN sync tasks and therefore needs
// a Tokio runtime context; sync commands may run outside the reactor.
#[tauri::command]
pub async fn lan_add_note(
    state: Shared<'_>,
    text: String,
) -> Result<downdone_core::lan::notes::LanNote, CommandError> {
    state
        .lan_manager
        .add_note(&text)
        .map_err(|e| err("lan", e))
}
// Same runtime requirement as lan_add_note: deletion also broadcasts notes.
#[tauri::command]
pub async fn lan_delete_note(
    state: Shared<'_>,
    note_id: String,
) -> Result<bool, CommandError> {
    Ok(state.lan_manager.delete_note(&note_id))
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
pub async fn lan_set_browsing(
    state: Shared<'_>,
    enabled: bool,
    sharing: Option<bool>,
) -> Result<(), CommandError> {
    let sharing = sharing.unwrap_or(enabled);
    if !sharing {
        state.mobile_transfer.stop_pairing();
    }
    state.lan_manager.set_zip_preparation_allowed(sharing);
    state
        .lan_manager
        .set_browsing_enabled(enabled)
        .await
        .map_err(|e| err("lan", e))
}
#[tauri::command]
pub fn lan_mobile_get_state(state: Shared<'_>) -> crate::mobile_transfer::MobileSnapshot {
    state.mobile_transfer.snapshot()
}
#[tauri::command]
pub async fn lan_mobile_start(
    state: Shared<'_>,
    window: tauri::WebviewWindow,
) -> Result<crate::mobile_transfer::MobileSnapshot, CommandError> {
    if window.label() == "phone-qr" {
        return Ok(state.mobile_transfer.start_from_tray());
    }
    state.mobile_transfer.start().map_err(|e| err("lan", e))
}
#[tauri::command]
pub fn lan_mobile_stop(state: Shared<'_>) {
    state.mobile_transfer.stop();
}
#[tauri::command]
pub async fn lan_mobile_send(state: Shared<'_>, paths: Vec<String>) -> Result<(), CommandError> {
    state.mobile_transfer.send(paths.into_iter().map(Into::into).collect())
        .await.map_err(|e| err("lan", e))
}
#[tauri::command]
pub fn lan_ftp_get_state(state: Shared<'_>) -> Option<downdone_core::lan::ftp::FtpSettings> {
    state.ftp_receiver.snapshot()
}
#[tauri::command]
pub fn lan_ftp_latest_photo(state: Shared<'_>) -> Option<downdone_core::lan::ftp::FtpPhotoPreview> {
    state.ftp_receiver.latest_photo()
}

#[tauri::command]
pub async fn lan_ftp_start(
    state: Shared<'_>,
    destination: PathBuf,
    app: AppHandle,
) -> Result<downdone_core::lan::ftp::FtpSettings, CommandError> {
    state.ftp_receiver.start(
        &destination, state.lan_manager.clone(), state.download_manager.clone(),
        move || { let _ = app.emit("lan:ftp-photo", ()); },
    ).map_err(|error| err("lan", error))
}
#[tauri::command]
pub async fn lan_ftp_set_password(
    state: Shared<'_>,
    password: String,
) -> Result<Option<downdone_core::lan::ftp::FtpSettings>, CommandError> {
    state.ftp_receiver.set_password(password).map_err(|error| err("lan", error))
}
#[tauri::command]
pub async fn lan_ftp_set_destination(
    state: Shared<'_>,
    destination: PathBuf,
) -> Result<downdone_core::lan::ftp::FtpSettings, CommandError> {
    state.ftp_receiver.set_destination(&destination).map_err(|error| err("lan", error))
}
#[tauri::command]
pub async fn lan_ftp_stop(state: Shared<'_>) -> Result<(), CommandError> {
    if let Some(task) = state.ftp_receiver.stop() {
        task.await.map_err(|error| err("lan", error))?;
    }
    Ok(())
}
#[tauri::command]
pub async fn share_file_details(paths: Vec<String>) -> Result<Vec<Option<ShareFileDetails>>, CommandError> {
    tokio::task::spawn_blocking(move || {
        paths.iter().map(|path| {
            let metadata = std::fs::metadata(path).ok()?;
            Some(ShareFileDetails {
                is_directory: metadata.is_dir(),
                size_bytes: metadata.is_file().then(|| metadata.len()),
            })
        }).collect()
    }).await.map_err(|error| err("lan", error))
}

#[derive(serde::Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ShareFileDetails {
    is_directory: bool,
    size_bytes: Option<u64>,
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
pub async fn lan_send_zip(
    state: Shared<'_>,
    peer_id: String,
    paths: Vec<String>,
) -> Result<Uuid, CommandError> {
    let paths: Vec<std::path::PathBuf> = paths.into_iter().map(Into::into).collect();
    let preparation = state
        .lan_manager
        .begin_outgoing_preparation(&peer_id)
        .map_err(|e| err("lan", e))?;
    let id = preparation.id();
    tokio::task::spawn_blocking(move || {
        let mut last_progress = None;
        let result = crate::lan_zip::create_owned(
            &paths,
            || preparation.is_cancelled(),
            |bytes, total, file| {
                let now = Instant::now();
                let publish = last_progress
                    .is_none_or(|last: Instant| {
                        now.duration_since(last) >= Duration::from_millis(100)
                    })
                    || bytes == 0
                    || bytes >= total;
                if publish {
                    preparation.report(bytes, total, file);
                    last_progress = Some(now);
                }
            },
            crate::lan_zip::available_bytes,
        );
        match result {
            Ok(crate::lan_zip::PreparedZip { path, directory }) => {
                let _ = preparation.handoff(path, directory);
            }
            Err(error) => {
                let cancelled = preparation.is_cancelled()
                    || error.kind() == std::io::ErrorKind::Interrupted;
                if cancelled {
                    preparation.cancel();
                } else {
                    preparation.fail(&error.to_string());
                }
            }
        }
    });
    Ok(id)
}

#[tauri::command]
pub fn lan_cancel_transfer(state: Shared<'_>, transfer_id: Uuid) {
    state.lan_manager.cancel_transfer(transfer_id);
}
#[tauri::command]
pub fn lan_resume_transfer(state: Shared<'_>, transfer_id: Uuid) -> Result<(), CommandError> {
    state
        .lan_manager
        .resume_transfer(transfer_id)
        .map_err(|e| err("lan", e))
}
#[tauri::command]
pub fn lan_forget_resume(state: Shared<'_>, transfer_id: Uuid) {
    state.lan_manager.forget_resume(transfer_id);
}
#[tauri::command]
pub fn lan_accept_incoming(
    state: Shared<'_>,
    request_id: Uuid,
    destination_dir: Option<String>,
    remember: Option<bool>,
) -> Result<(), CommandError> {
    let dest = destination_dir
        .map(Into::into)
        .unwrap_or_else(|| get_settings(state.clone()).effective_download_dir());
    let remember = remember.unwrap_or_default();
    if remember && state.mobile_transfer.remember_upload(request_id, dest.clone())
        .map_err(|e| err("lan", e))? {
        return Ok(());
    }
    state.lan_manager.accept_incoming(request_id, dest, remember).map_err(|e| err("lan", e))
}
#[tauri::command]
pub fn lan_dismiss_last_received(state: Shared<'_>, transfer_id: Uuid) {
    state.lan_manager.dismiss_last_received(transfer_id);
}

#[tauri::command]
pub fn lan_forget_trusted_senders(state: Shared<'_>) -> Result<(), CommandError> {
    state.lan_manager.forget_trusted_senders().map_err(|e| err("lan", e))
}

#[tauri::command]
pub fn lan_decline_incoming(state: Shared<'_>, request_id: Uuid) {
    state.lan_manager.decline_incoming(request_id);
}

#[tauri::command]
pub fn lan_set_device_name(state: Shared<'_>, name: String) -> Result<LanSnapshot, CommandError> {
    let trimmed = name.trim();
    let mut settings = get_settings(state.clone());
    settings.lan_device_name = (!trimmed.is_empty()).then(|| trimmed.to_string());
    state.update_settings(settings)?;
    let effective = if trimmed.is_empty() {
        default_hostname()
    } else {
        trimmed.to_string()
    };
    state.lan_manager.set_device_name(effective);
    Ok(state.lan_manager.snapshot())
}

#[tauri::command]
pub fn stop_seeding(state: Shared<'_>, job_id: String) -> Result<(), CommandError> {
    state.download_manager.stop_seeding(id(&job_id)?);
    Ok(())
}

async fn pick_filtered_file(
    app: AppHandle,
    filter_name: &str,
    extensions: &[&str],
) -> Result<Option<String>, CommandError> {
    let (tx, rx) = tokio::sync::oneshot::channel();
    app.dialog()
        .file()
        .add_filter(filter_name, extensions)
        .pick_file(move |path| {
            let _ = tx.send(path);
        });
    rx.await
        .map_err(|e| err("dialog", e))?
        .map(|p| {
            p.into_path()
                .map(|p| p.to_string_lossy().into_owned())
                .map_err(|e| err("dialog", e))
        })
        .transpose()
}

#[tauri::command]
pub async fn pick_torrent_file(app: AppHandle) -> Result<Option<String>, CommandError> {
    pick_filtered_file(app, "BitTorrent", &["torrent"]).await
}

#[tauri::command]
pub async fn pick_cookies_file(app: AppHandle) -> Result<Option<String>, CommandError> {
    pick_filtered_file(app, "Cookies", &["txt"]).await
}

#[tauri::command]
pub fn extract_clipboard_link(text: String) -> Option<String> {
    extract_clipboard_url(&text)
}

#[tauri::command]
pub async fn resolve_any_link(
    state: Shared<'_>,
    url: String,
) -> Result<ResolvedAnyLinkDto, CommandError> {
    let trimmed = url.trim();
    if trimmed.is_empty() {
        return Err(CommandError::new("invalid_url", "URL cannot be empty"));
    }
    let lower = trimmed.to_ascii_lowercase();

    // 1. P2P share link
    if let Ok(link) = parse_p2p_share_link(trimmed) {
        return Ok(ResolvedAnyLinkDto::P2pShare {
            session_id: link.session_id,
            secret: link.secret,
            signaling_origin: link.signaling_origin,
            canonical_web_url: link.canonical_web_url,
        });
    }
    if lower.starts_with("downdone://")
        || lower.starts_with("https://dd.denbych.com/s/")
        || lower.starts_with("https://downdone.denbych.com/s/")
        || lower.starts_with("http://dd.denbych.com/s/")
        || lower.starts_with("http://downdone.denbych.com/s/")
    {
        return Err(parse_p2p_share_link(trimmed)
            .map_err(|e| err("p2p_link", e))
            .unwrap_err());
    }

    // 2. Magnet link
    if lower.starts_with("magnet:") {
        let parsed = parse_magnet_uri(trimmed).map_err(|e| err("magnet", e))?;
        let aria2_missing = state.dependencies.sync_candidate_path("aria2").is_none();
        return Ok(ResolvedAnyLinkDto::Magnet {
            info_hash: parsed.info_hash,
            display_name: parsed.display_name,
            trackers: parsed.trackers,
            raw_uri: parsed.raw_uri,
            aria2_missing,
        });
    }

    // 3. Media link (closed 11-platform allowlist)
    if let Some(matched) = classify_media_url(trimmed) {
        let mut missing_tools = Vec::new();
        for tool_id in ["yt-dlp", "ffmpeg", "ffprobe", "quickjs"] {
            if state.dependencies.sync_candidate_path(tool_id).is_none() {
                missing_tools.push(tool_id.to_string());
            }
        }
        let photo_platform = supports_photo_post_url(&matched.normalized_url);
        if missing_tools.iter().any(|t| t == "yt-dlp") {
            if let Some(photo_plat) = photo_platform {
                if photo_plat == MediaPlatform::Tiktok {
                    let post = load_photo_post(&matched.normalized_url)
                        .await
                        .map_err(|e| err("media", e))?;
                    return Ok(ResolvedAnyLinkDto::Media {
                        metadata: post.to_media_metadata(),
                        missing_tools,
                    });
                }
                if let Ok(post) = load_photo_post(&matched.normalized_url).await {
                    return Ok(ResolvedAnyLinkDto::Media {
                        metadata: post.to_media_metadata(),
                        missing_tools,
                    });
                }
            }
            return Ok(ResolvedAnyLinkDto::MediaToolMissing {
                original_url: matched.normalized_url,
                platform_id: matched.platform.id().to_string(),
                platform_name: matched.platform.display_name().to_string(),
                missing_tools,
            });
        }
        let media_service = state.build_media_service()?;
        let metadata = media_service
            .probe_metadata(&matched.normalized_url)
            .await
            .map_err(|e| match e {
                MediaError::AuthenticationRequired(_) => {
                    CommandError::new("media_auth_required", e.to_string())
                }
                other => err("media", other),
            })?;
        return Ok(ResolvedAnyLinkDto::Media {
            metadata,
            missing_tools,
        });
    }

    // 4. Cloud Public & Direct HTTP
    let candidate_url = if trimmed.contains("://")
        || trimmed
            .split_once(':')
            .is_some_and(|(scheme, _)| {
                !scheme.is_empty()
                    && scheme
                        .chars()
                        .all(|c| c.is_ascii_alphanumeric() || matches!(c, '+' | '-' | '.'))
            }) {
        trimmed.to_string()
    } else {
        format!("https://{trimmed}")
    };

    if let Err(policy_err) = validate_public_url(&candidate_url) {
        let disposition = downdone_core::http::classify_cloud_link_error(
            &policy_err,
            Some(&candidate_url),
            None,
            None,
            false,
            false,
            false,
        );
        return Ok(ResolvedAnyLinkDto::LinkIssue {
            original_url: trimmed.to_string(),
            disposition,
        });
    }

    let resolved = match resolve_link(&candidate_url).await {
        Ok(r) => r,
        Err(e) => {
            let disposition = downdone_core::http::classify_cloud_link_error(
                &e,
                Some(&candidate_url),
                None,
                None,
                false,
                false,
                false,
            );
            match disposition {
                downdone_core::http::CloudLinkDisposition::BrowserRequired {
                    reason,
                    page_url,
                    message,
                } => {
                    return Ok(ResolvedAnyLinkDto::HtmlPage {
                        original_url: page_url,
                        title: None,
                        warning: Some(message),
                        browser_reason: Some(reason),
                    });
                }
                other => {
                    return Ok(ResolvedAnyLinkDto::LinkIssue {
                        original_url: trimmed.to_string(),
                        disposition: other,
                    });
                }
            }
        }
    };
    match resolved.kind {
        ResolvedLinkKind::DirectHttp => Ok(ResolvedAnyLinkDto::DirectHttp {
            original_url: resolved.original_url.clone(),
            direct_url: resolved.direct_url.unwrap_or(resolved.original_url),
            provider_id: resolved.provider_id,
            provider_name: resolved.provider_name,
            file_name: resolved.file_name,
            size_bytes: resolved.size_bytes,
            supports_resume: resolved.supports_resume,
            warning: resolved.warning,
        }),
        ResolvedLinkKind::YandexPublicFile
        | ResolvedLinkKind::YandexPublicFolder
        | ResolvedLinkKind::GoogleDrivePublic
        | ResolvedLinkKind::DropboxPublic
        | ResolvedLinkKind::OneDrivePublic => Ok(ResolvedAnyLinkDto::CloudPublic {
            original_url: resolved.original_url,
            provider_id: resolved.provider_id,
            provider_name: resolved.provider_name,
            file_name: resolved.file_name,
            size_bytes: resolved.size_bytes,
            is_folder: resolved.is_folder,
            folder_item_count: resolved.folder_items.as_ref().map(Vec::len),
            supports_resume: resolved.supports_resume,
            warning: resolved.warning,
        }),
        ResolvedLinkKind::HtmlPage { ref title } => {
            let page_title = title.clone();
            let disposition = downdone_core::http::classify_resolved_link(&resolved, false);
            match disposition {
                downdone_core::http::CloudLinkDisposition::BrowserRequired {
                    reason,
                    page_url,
                    message,
                } => Ok(ResolvedAnyLinkDto::HtmlPage {
                    original_url: page_url,
                    title: page_title,
                    warning: Some(message),
                    browser_reason: Some(reason),
                }),
                other => Ok(ResolvedAnyLinkDto::LinkIssue {
                    original_url: resolved.original_url,
                    disposition: other,
                }),
            }
        }
    }
}

#[tauri::command]
pub fn enqueue_http_download(
    state: Shared<'_>,
    request: EnqueueHttpRequest,
) -> Result<String, CommandError> {
    if request.destination_dir.trim().is_empty() {
        return Err(CommandError::new("path", "Destination folder is required"));
    }
    validate_public_url(&request.url).map_err(|e| err("http", e))?;
    let safe_name = safe_local_name(&request.file_name, "download");
    let local_path = PathBuf::from(&request.destination_dir)
        .join(&safe_name)
        .to_string_lossy()
        .into_owned();
    let expected_size = request.size_bytes.and_then(|s| i64::try_from(s).ok());
    let allow_overwrite = matches!(
        get_settings(state.clone()).overwrite_behavior,
        OverwriteBehavior::Replace
    );

    let mut job = match request.engine_kind.as_str() {
        "cloudPublic" => {
            let label = request
                .provider_label
                .clone()
                .filter(|s| !s.trim().is_empty())
                .unwrap_or_else(|| "Cloud Public".into());
            let mut j = DownloadJob::new_cloud_public(
                "cloud-public",
                label,
                request.url,
                safe_name,
                local_path,
                expected_size,
            );
            j.persisted.is_directory = request.is_folder;
            if request.is_folder {
                j.persisted.resource_type = LinkResourceType::Folder;
            }
            j
        }
        "publicHTTP" | "publicHttp" => {
            let mut j = DownloadJob::new_http(request.url, safe_name, local_path, expected_size);
            j.persisted.engine_id = DownloadEngineKind::PublicHttp;
            if let Some(label) = request.provider_label.filter(|s| !s.trim().is_empty()) {
                j.persisted.provider_label = Some(label);
            }
            j
        }
        _ => {
            let mut j = DownloadJob::new_http(request.url, safe_name, local_path, expected_size);
            if let Some(label) = request.provider_label.filter(|s| !s.trim().is_empty()) {
                j.persisted.provider_label = Some(label);
            }
            j
        }
    };
    job.persisted.allow_overwrite = allow_overwrite;

    let enqueued = state.download_manager.enqueue_job(job);
    Ok(enqueued.persisted.id.to_string())
}

#[tauri::command]
pub fn enqueue_media_downloads(
    state: Shared<'_>,
    request: EnqueueMediaRequest,
) -> Result<Vec<String>, CommandError> {
    if request.destination_dir.trim().is_empty() {
        return Err(CommandError::new("path", "Destination folder is required"));
    }
    if request.items.is_empty() {
        return Err(CommandError::new("media", "No media items selected"));
    }
    let allow_overwrite = matches!(
        get_settings(state.clone()).overwrite_behavior,
        OverwriteBehavior::Replace
    );

    let mut ids = Vec::with_capacity(request.items.len());
    for item in request.items {
        let matched = classify_media_url(&item.url)
            .ok_or_else(|| CommandError::new("media", "Unsupported media URL"))?;
        let mut item_options = request.options.clone();
        if item.photo_index.is_some() {
            item_options.photo_index = item.photo_index;
        }
        let options_json =
            serde_json::to_string(&item_options).map_err(|e| err("media", e))?;
        let safe_name = safe_local_name(&item.title, "media");
        let local_path = PathBuf::from(&request.destination_dir)
            .join(&safe_name)
            .to_string_lossy()
            .into_owned();
        let mut job = DownloadJob::new_media(
            matched.normalized_url,
            safe_name,
            local_path,
            Some(options_json),
            item.thumbnail_url,
        );
        job.persisted.provider_label = item
            .platform_name
            .filter(|s| !s.trim().is_empty())
            .or_else(|| Some(matched.platform.display_name().to_string()));
        job.persisted.allow_overwrite = allow_overwrite;
        if let Some(secs) = item_options.live_duration_seconds {
            job.persisted
                .metadata
                .insert("mediaLiveDurationSeconds".into(), secs.to_string());
        }
        if let Some(photo_idx) = item_options.photo_index {
            job.persisted
                .metadata
                .insert("mediaPhotoIndex".into(), photo_idx.to_string());
        }
        let enqueued = state.download_manager.enqueue_job(job);
        ids.push(enqueued.persisted.id.to_string());
    }
    Ok(ids)
}

const MAX_TORRENT_FILE_BYTES: u64 = 16 * 1024 * 1024;

fn read_torrent_file_checked(path: &Path) -> Result<(Vec<u8>, TorrentMetadata), CommandError> {
    let meta = std::fs::symlink_metadata(path).map_err(|e| err("torrent", e))?;
    if meta.file_type().is_symlink() || !meta.is_file() {
        return Err(CommandError::new(
            "torrent",
            "Torrent path must be a regular file",
        ));
    }
    if meta.len() > MAX_TORRENT_FILE_BYTES {
        return Err(CommandError::new(
            "torrent",
            "Torrent file exceeds maximum allowed size (16 MiB)",
        ));
    }
    let bytes = std::fs::read(path).map_err(|e| err("torrent", e))?;
    let parsed = parse_torrent_bytes(&bytes).map_err(|e| err("torrent", e))?;
    Ok((bytes, parsed))
}

fn build_torrent_job_info(
    meta: &TorrentMetadata,
    source_kind: TorrentSourceKind,
    sanitized_magnet: Option<String>,
    selected_indices: Option<&[u32]>,
) -> TorrentJobInfo {
    let files: Vec<JobTorrentFileEntry> = meta
        .files
        .iter()
        .map(|f| JobTorrentFileEntry {
            index: i64::from(f.index),
            path_components: f.path.split('/').map(ToOwned::to_owned).collect(),
            length: i64::try_from(f.size_bytes).unwrap_or(i64::MAX),
        })
        .collect();
    let is_directory = meta.files.len() > 1
        || meta
            .files
            .first()
            .is_some_and(|f| f.path.contains('/'));
    let relative_paths: BTreeMap<i64, String> = meta
        .files
        .iter()
        .map(|f| (i64::from(f.index), f.path.clone()))
        .collect();
    let selected: Vec<i64> = match selected_indices {
        Some(indices) if !indices.is_empty() => indices.iter().map(|&i| i64::from(i)).collect(),
        _ => meta.files.iter().map(|f| i64::from(f.index)).collect(),
    };
    TorrentJobInfo {
        metadata: JobTorrentMetadata {
            info_hash: meta.info_hash.clone(),
            name: meta.name.clone(),
            control_name: format!("{}.aria2", meta.name),
            files,
            total_size: i64::try_from(meta.total_size_bytes).unwrap_or(i64::MAX),
            piece_length: i64::try_from(meta.piece_length).unwrap_or(i64::MAX),
            is_private: meta.is_private,
            source_kind,
            sanitized_magnet,
            warnings: Vec::new(),
        },
        selected_indices: selected,
        output: TorrentOutputPlan {
            root_name: meta.name.clone(),
            control_name: format!("{}.aria2", meta.name),
            is_directory,
            relative_paths,
            warnings: Vec::new(),
        },
    }
}

#[tauri::command]
pub fn inspect_torrent_file(
    state: Shared<'_>,
    path: String,
) -> Result<TorrentInspectionDto, CommandError> {
    let (_, metadata) = read_torrent_file_checked(Path::new(&path))?;
    let aria2_missing = state.dependencies.sync_candidate_path("aria2").is_none();
    Ok(TorrentInspectionDto {
        metadata,
        torrent_path: path,
        aria2_missing,
    })
}

#[tauri::command]
pub async fn resolve_magnet_metadata(
    state: Shared<'_>,
    magnet_uri: String,
) -> Result<TorrentInspectionDto, CommandError> {
    let aria2_path = state
        .dependencies
        .sync_candidate_path("aria2")
        .ok_or_else(|| {
            CommandError::new(
                "aria2_missing",
                "aria2c executable was not found. Install aria2 first.",
            )
        })?;
    let proxy = SafeHttpProxy::start()
        .await
        .map_err(|e| err("proxy", e))?;
    let cache_dir = state.app_support_dir.join("TorrentCache");
    let privacy = state
        .torrent_settings
        .read()
        .unwrap_or_else(|e| e.into_inner())
        .privacy_modes();
    let (cached_path, metadata) = core_resolve_magnet_metadata(
        &aria2_path,
        &magnet_uri,
        &cache_dir,
        Some(&proxy.proxy_url()),
        privacy,
        Duration::from_secs(45),
    )
    .await
    .map_err(|e| err("torrent", e))?;
    Ok(TorrentInspectionDto {
        metadata,
        torrent_path: cached_path.to_string_lossy().into_owned(),
        aria2_missing: false,
    })
}

#[tauri::command]
pub fn enqueue_torrent_download(
    state: Shared<'_>,
    request: EnqueueTorrentRequest,
) -> Result<String, CommandError> {
    if request.destination_dir.trim().is_empty() {
        return Err(CommandError::new("path", "Destination folder is required"));
    }
    let dest_dir = PathBuf::from(&request.destination_dir);
    std::fs::create_dir_all(&dest_dir).map_err(|e| err("path", e))?;

    let is_magnet = request
        .source_path
        .trim()
        .to_ascii_lowercase()
        .starts_with("magnet:");
    let sanitized_magnet = if is_magnet {
        Some(
            parse_magnet_uri(&request.source_path)
                .map_err(|e| err("magnet", e))?
                .sanitized_uri(),
        )
    } else {
        None
    };

    let torrent_file_path = request
        .torrent_metadata_path
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToOwned::to_owned)
        .or_else(|| (!is_magnet).then(|| request.source_path.trim().to_string()));

    let torrent_job_info = if let Some(ref tf_path) = torrent_file_path {
        let (_, meta) = read_torrent_file_checked(Path::new(tf_path))?;
        Some(build_torrent_job_info(
            &meta,
            if is_magnet {
                TorrentSourceKind::Magnet
            } else {
                TorrentSourceKind::TorrentFile
            },
            sanitized_magnet.clone(),
            request.selected_file_indices.as_deref(),
        ))
    } else {
        None
    };

    let display_name = if request.name.trim().is_empty() {
        torrent_job_info
            .as_ref()
            .map(|t| t.metadata.name.clone())
            .unwrap_or_else(|| "Torrent Download".into())
    } else {
        request.name.trim().to_string()
    };

    let source_spec = sanitized_magnet
        .clone()
        .unwrap_or_else(|| request.source_path.trim().to_string());

    let mut job = DownloadJob::new_torrent(
        source_spec,
        display_name,
        dest_dir.to_string_lossy().into_owned(),
        torrent_job_info,
        request.selected_file_indices.clone(),
        torrent_file_path.clone(),
    );

    if let Some(size) = request
        .total_size_bytes
        .and_then(|s| i64::try_from(s).ok())
    {
        job.persisted.expected_size = Some(size);
        job.persisted.total_bytes = Some(size);
    }

    if let Some(ref tf_path) = torrent_file_path {
        job.persisted
            .metadata
            .insert("torrentFilePath".into(), tf_path.clone());
    }

    if let Some(ref indices) = request.selected_file_indices {
        let valid: Vec<String> = indices
            .iter()
            .copied()
            .filter(|&i| i > 0)
            .map(|i| i.to_string())
            .collect();
        if !valid.is_empty() {
            job.persisted
                .metadata
                .insert("selectedTorrentFiles".into(), valid.join(","));
        }
    }

    let enqueued = state.download_manager.enqueue_job(job);
    Ok(enqueued.persisted.id.to_string())
}

#[tauri::command]
pub async fn test_p2p_connectivity(
    check_backup_stun: bool,
    check_router: bool,
) -> Result<P2pConnectivityTestDto, CommandError> {
    use downdone_core::torrent::port_mapper::{probe_router, probe_stun};
    let timeout = Duration::from_millis(2500);
    let primary_mapped = probe_stun("stun:dd.denbych.com:3478", timeout).await;
    let backup_mapped = if check_backup_stun {
        probe_stun("stun:stun.cloudflare.com:3478", timeout).await
    } else {
        None
    };
    let router_kind = if check_router {
        probe_router().await.map(|k| k.label().to_string())
    } else {
        None
    };
    Ok(P2pConnectivityTestDto {
        primary_stun_ok: primary_mapped.is_some(),
        primary_stun_mapped: primary_mapped,
        backup_stun_checked: check_backup_stun,
        backup_stun_ok: backup_mapped.is_some(),
        backup_stun_mapped: backup_mapped,
        router_checked: check_router,
        router_kind,
    })
}

#[tauri::command]
pub async fn create_torrent_share(
    state: Shared<'_>,
    source_path: String,
    trackers: Vec<String>,
) -> Result<CreatedTorrentShareDto, CommandError> {
    let source = PathBuf::from(&source_path);
    let parent_dir = source
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .map(Path::to_path_buf)
        .ok_or_else(|| CommandError::new("torrent", "Source path has no parent directory"))?;

    let shares_dir = state.app_support_dir.join("TorrentShares");
    std::fs::create_dir_all(&shares_dir).map_err(|e| err("torrent", e))?;
    let stem = source
        .file_name()
        .and_then(|n| n.to_str())
        .map(|s| safe_local_name(s, "share"))
        .unwrap_or_else(|| "share".into());
    let short_id = &Uuid::new_v4().simple().to_string()[..8];
    let output_torrent_path = shares_dir.join(format!("{stem}-{short_id}.torrent"));

    let include_creator = !state
        .torrent_settings
        .read()
        .unwrap_or_else(|e| e.into_inner())
        .anonymous_mode;
    let created = tokio::task::spawn_blocking(move || {
        create_torrent_from_path(&source, &output_torrent_path, &trackers, include_creator)
    })
    .await
    .map_err(|e| err("torrent", e))?
    .map_err(|e| err("torrent", e))?;

    let torrent_path_str = created.torrent_path.to_string_lossy().into_owned();
    let (_, parsed_meta) = read_torrent_file_checked(&created.torrent_path)?;
    let job_info = build_torrent_job_info(
        &parsed_meta,
        TorrentSourceKind::TorrentFile,
        Some(created.magnet_uri.clone()),
        None,
    );

    let mut job = DownloadJob::new_torrent(
        torrent_path_str.clone(),
        created.name.clone(),
        parent_dir.to_string_lossy().into_owned(),
        Some(job_info),
        None,
        Some(torrent_path_str.clone()),
    );
    job.persisted
        .metadata
        .insert("torrentFilePath".into(), torrent_path_str.clone());
    job.persisted
        .metadata
        .insert("torrentShareSeed".into(), "true".into());
    let total_i64 = i64::try_from(created.total_size_bytes).unwrap_or(i64::MAX);
    job.persisted.expected_size = Some(total_i64);
    job.persisted.total_bytes = Some(total_i64);

    let enqueued = state.download_manager.enqueue_job(job);

    Ok(CreatedTorrentShareDto {
        torrent_path: torrent_path_str,
        info_hash: created.info_hash,
        magnet_uri: created.magnet_uri,
        name: created.name,
        total_size_bytes: created.total_size_bytes,
        file_count: created.file_count,
        job_id: enqueued.persisted.id.to_string(),
    })
}

#[tauri::command]
pub fn clear_torrent_metadata_cache(state: Shared<'_>) -> Result<u64, CommandError> {
    let cache_dir = state.app_support_dir.join("TorrentCache");
    let protected_ids = state.download_manager.protected_torrent_job_ids();
    if protected_ids.is_empty() {
        return clear_metadata_cache(&cache_dir).map_err(|e| err("torrent", e));
    }
    if !cache_dir.exists() {
        return Ok(0);
    }
    let dir_meta = std::fs::symlink_metadata(&cache_dir).map_err(|e| err("torrent", e))?;
    if dir_meta.file_type().is_symlink() || !dir_meta.is_dir() {
        return Err(CommandError::new(
            "torrent",
            "TorrentCache is not a real directory",
        ));
    }
    let mut protected_hashes = HashSet::new();
    let mut protected_paths = HashSet::new();
    fn record_protected_path(
        raw: &str,
        protected_hashes: &mut HashSet<String>,
        protected_paths: &mut HashSet<PathBuf>,
    ) {
        let p = PathBuf::from(raw);
        if let Some(name) = p.file_name().and_then(|n| n.to_str()) {
            protected_hashes.insert(name.to_ascii_lowercase());
        }
        protected_paths.insert(p);
    }
    for job in state.download_manager.jobs() {
        if !protected_ids.contains(&job.persisted.id) {
            continue;
        }
        if let Some(ref t) = job.persisted.torrent {
            protected_hashes.insert(format!(
                "{}.torrent",
                t.metadata.info_hash.to_ascii_lowercase()
            ));
        } else if let Ok(parsed) = parse_magnet_uri(&job.persisted.source_path) {
            protected_hashes.insert(format!(
                "{}.torrent",
                parsed.info_hash.to_ascii_lowercase()
            ));
        }
        if let Some(ref path) = job.persisted.torrent_metadata_path {
            record_protected_path(path, &mut protected_hashes, &mut protected_paths);
        }
        if let Some(path) = job.persisted.metadata.get("torrentFilePath") {
            record_protected_path(path, &mut protected_hashes, &mut protected_paths);
        }
        if let Some(path) = job.persisted.metadata.get("torrent_file_path") {
            record_protected_path(path, &mut protected_hashes, &mut protected_paths);
        }
    }
    let mut freed_bytes: u64 = 0;
    for entry in std::fs::read_dir(&cache_dir).map_err(|e| err("torrent", e))? {
        let entry = match entry {
            Ok(e) => e,
            Err(_) => continue,
        };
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
        if !is_torrent {
            continue;
        }
        let file_name_lower = path
            .file_name()
            .and_then(|n| n.to_str())
            .map(str::to_ascii_lowercase)
            .unwrap_or_default();
        if protected_hashes.contains(&file_name_lower) || protected_paths.contains(&path) {
            continue;
        }
        let size = meta.len();
        if std::fs::remove_file(&path).is_ok() {
            freed_bytes = freed_bytes.saturating_add(size);
        }
    }
    Ok(freed_bytes)
}

#[tauri::command]
pub fn import_media_cookies(
    state: Shared<'_>,
    platform_family: String,
    file_path: String,
) -> Result<usize, CommandError> {
    let path = Path::new(&file_path);
    let meta = std::fs::symlink_metadata(path).map_err(|e| err("media_cookies", e))?;
    if meta.file_type().is_symlink() || !meta.is_file() {
        return Err(CommandError::new(
            "media_cookies",
            "Cookies path must be a regular file",
        ));
    }
    if meta.len() > 1024 * 1024 {
        return Err(CommandError::new(
            "media_cookies",
            "Cookies file exceeds maximum allowed size",
        ));
    }
    let text = std::fs::read_to_string(path).map_err(|e| err("media_cookies", e))?;
    state
        .media_cookies
        .import_cookies(&platform_family, &text)
        .map_err(|e| err("media_cookies", e))
}

#[tauri::command]
pub fn list_media_cookie_families(state: Shared<'_>) -> Result<Vec<String>, CommandError> {
    state
        .media_cookies
        .list_cookie_families()
        .map_err(|e| err("media_cookies", e))
}

#[tauri::command]
pub fn delete_media_cookies(
    state: Shared<'_>,
    platform_family: String,
) -> Result<(), CommandError> {
    state
        .media_cookies
        .delete_cookies(&platform_family)
        .map_err(|e| err("media_cookies", e))
}

#[tauri::command]
pub async fn p2p_prepare_send(
    state: Shared<'_>,
    paths: Vec<String>,
) -> Result<P2pPreparedSendDto, CommandError> {
    let path_bufs: Vec<PathBuf> = paths.into_iter().map(PathBuf::from).collect();
    let (manifest, sources) =
        tokio::task::spawn_blocking(move || prepare_send_manifest(&path_bufs))
            .await
            .map_err(|e| err("p2p", e))?
            .map_err(|e| err("p2p", e))?;
    let send_id = Uuid::new_v4().to_string();
    state
        .p2p_sends
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .insert(send_id.clone(), sources);
    Ok(P2pPreparedSendDto { send_id, manifest })
}

#[tauri::command]
pub async fn p2p_read_chunk(
    state: Shared<'_>,
    send_id: String,
    file_id: u32,
    offset: u64,
    length: usize,
) -> Result<String, CommandError> {
    let source_path = {
        let sends = state.p2p_sends.lock().unwrap_or_else(|e| e.into_inner());
        let files = sends
            .get(&send_id)
            .ok_or_else(|| CommandError::new("p2p", "Unknown P2P send session"))?;
        files
            .get(file_id as usize)
            .cloned()
            .ok_or_else(|| CommandError::new("p2p", "Unknown file id in P2P send session"))?
    };
    let bytes =
        tokio::task::spawn_blocking(move || read_verified_chunk(&source_path, offset, length))
            .await
            .map_err(|e| err("p2p", e))?
            .map_err(|e| err("p2p", e))?;
    Ok(base64_encode(&bytes))
}

#[tauri::command]
pub async fn p2p_read_image_for_thumbnail(
    state: Shared<'_>,
    send_id: String,
    file_id: u32,
    max_source_bytes: Option<usize>,
) -> Result<Option<String>, CommandError> {
    let source_path = {
        let sends = state.p2p_sends.lock().unwrap_or_else(|e| e.into_inner());
        let files = sends
            .get(&send_id)
            .ok_or_else(|| CommandError::new("p2p", "Unknown P2P send session"))?;
        files
            .get(file_id as usize)
            .cloned()
            .ok_or_else(|| CommandError::new("p2p", "Unknown file id in P2P send session"))?
    };
    let ext_allowed = source_path
        .extension()
        .and_then(|e| e.to_str())
        .is_some_and(|ext| {
            matches!(
                ext.to_ascii_lowercase().as_str(),
                "jpg" | "jpeg" | "png" | "webp" | "gif" | "bmp" | "ico" | "avif"
            )
        });
    if !ext_allowed {
        return Ok(None);
    }
    let cap = max_source_bytes
        .unwrap_or(MAX_THUMBNAIL_SOURCE_BYTES)
        .min(MAX_THUMBNAIL_SOURCE_BYTES);
    let result =
        tokio::task::spawn_blocking(move || read_image_for_thumbnail(&source_path, cap))
            .await
            .map_err(|e| err("p2p", e))?;
    match result {
        Ok(bytes) => Ok(Some(base64_encode(&bytes))),
        Err(_) => Ok(None),
    }
}

#[tauri::command]
pub async fn p2p_file_sha256(
    state: Shared<'_>,
    send_id: String,
    file_id: u32,
) -> Result<String, CommandError> {
    let source_path = {
        let sends = state.p2p_sends.lock().unwrap_or_else(|e| e.into_inner());
        let files = sends
            .get(&send_id)
            .ok_or_else(|| CommandError::new("p2p", "Unknown P2P send session"))?;
        files
            .get(file_id as usize)
            .cloned()
            .ok_or_else(|| CommandError::new("p2p", "Unknown file id in P2P send session"))?
    };
    tokio::task::spawn_blocking(move || compute_file_sha256(&source_path))
        .await
        .map_err(|e| err("p2p", e))?
        .map_err(|e| err("p2p", e))
}

#[tauri::command]
pub fn p2p_close_send(state: Shared<'_>, send_id: String) -> Result<(), CommandError> {
    state
        .p2p_sends
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .remove(&send_id);
    Ok(())
}

#[tauri::command]
pub fn p2p_begin_receive(
    state: Shared<'_>,
    manifest: P2pManifest,
    destination_dir: String,
    job_id: Option<String>,
) -> Result<P2pReceiveStartedDto, CommandError> {
    if destination_dir.trim().is_empty() {
        return Err(CommandError::new("path", "Destination folder is required"));
    }
    let dest = Path::new(&destination_dir);
    if !dest.exists() {
        std::fs::create_dir_all(dest).map_err(|e| err("path", e))?;
    }
    let session =
        P2pReceiveSession::new(dest, manifest.clone()).map_err(|e| err("p2p", e))?;
    let job_uuid = match job_id.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
        Some(raw) => id(raw)?,
        None => Uuid::new_v4(),
    };
    let total_bytes = i64::try_from(manifest.total_bytes).ok();
    let dest_preview = dest
        .join(&manifest.root_name)
        .to_string_lossy()
        .into_owned();
    state.download_manager.update_external_job(job_uuid, |j| {
        j.persisted.name = manifest.root_name.clone();
        j.persisted.local_path = dest_preview;
        j.persisted.is_directory = manifest.is_directory;
        j.persisted.resource_type = if manifest.is_directory {
            LinkResourceType::Folder
        } else {
            LinkResourceType::File
        };
        j.persisted.provider_id = "p2p-share".into();
        j.persisted.provider_label = Some("P2P Share".into());
        j.persisted.engine_id = DownloadEngineKind::P2pShare;
        j.persisted.expected_size = total_bytes;
        j.persisted.total_bytes = total_bytes;
        j.persisted.bytes_downloaded = 0;
        j.persisted.status = DownloadStatus::Downloading;
        j.persisted.started_at = Some(state.clock.now());
        j.persisted.completed_at = None;
        j.persisted.error_message = None;
        j.stage = Some("downloading".into());
    });

    let receive_id = Uuid::new_v4().to_string();
    let staging_dir = session.staging_dir().to_string_lossy().into_owned();
    state
        .p2p_receives
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .insert(
            receive_id.clone(),
            ActiveP2pReceive {
                job_id: job_uuid,
                destination_dir: dest.to_path_buf(),
                session,
            },
        );
    state
        .p2p_receive_offsets
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .insert(receive_id.clone(), HashMap::new());
    Ok(P2pReceiveStartedDto {
        receive_id,
        job_id: job_uuid.to_string(),
        staging_dir,
    })
}

#[tauri::command]
pub fn p2p_write_chunk(
    state: Shared<'_>,
    receive_id: String,
    file_id: u32,
    data_base64: String,
) -> Result<u64, CommandError> {
    let bytes = base64_decode(&data_base64).map_err(|e| CommandError::new("p2p", e))?;
    let mut receives = state
        .p2p_receives
        .lock()
        .unwrap_or_else(|e| e.into_inner());
    let active = receives
        .get_mut(&receive_id)
        .ok_or_else(|| CommandError::new("p2p", "Unknown P2P receive session"))?;
    let mut all_offsets = state
        .p2p_receive_offsets
        .lock()
        .unwrap_or_else(|e| e.into_inner());
    let offsets = all_offsets.entry(receive_id).or_default();
    let offset = *offsets.entry(file_id).or_insert(0);
    let written = active
        .session
        .write_chunk(file_id, offset, &bytes)
        .map_err(|e| err("p2p", e))?;
    offsets.insert(file_id, written);
    Ok(written)
}

#[tauri::command]
pub fn p2p_finish_file(
    state: Shared<'_>,
    receive_id: String,
    file_id: u32,
    expected_sha256: String,
) -> Result<(), CommandError> {
    let mut receives = state
        .p2p_receives
        .lock()
        .unwrap_or_else(|e| e.into_inner());
    let active = receives
        .get_mut(&receive_id)
        .ok_or_else(|| CommandError::new("p2p", "Unknown P2P receive session"))?;
    active
        .session
        .verify_file(file_id, &expected_sha256)
        .map_err(|e| err("p2p", e))?;
    Ok(())
}

#[tauri::command]
pub fn p2p_finalize_receive(
    state: Shared<'_>,
    receive_id: String,
) -> Result<String, CommandError> {
    let active = state
        .p2p_receives
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .remove(&receive_id)
        .ok_or_else(|| CommandError::new("p2p", "Unknown P2P receive session"))?;
    let job_uuid = active.job_id;
    let session = active.session;
    state
        .p2p_receive_offsets
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .remove(&receive_id);
    match session.finalize() {
        Ok(published) => {
            let published_str = published.to_string_lossy().into_owned();
            let delivered_name = published
                .file_name()
                .and_then(|n| n.to_str())
                .map(ToOwned::to_owned);
            state.download_manager.update_external_job(job_uuid, |j| {
                if let Some(name) = delivered_name {
                    j.persisted.name = name;
                }
                j.persisted.local_path = published_str.clone();
                if let Some(total) = j.persisted.total_bytes {
                    j.persisted.bytes_downloaded = total;
                }
                j.persisted.status = DownloadStatus::Completed;
                j.persisted.completed_at = Some(state.clock.now());
                j.persisted.error_message = None;
                j.speed = None;
                j.eta = None;
                j.stage = None;
            });
            Ok(published_str)
        }
        Err(e) => {
            let msg = e.to_string();
            state.download_manager.update_external_job(job_uuid, |j| {
                j.persisted.status = DownloadStatus::Failed;
                j.persisted.error_message = Some(msg.clone());
                j.persisted.completed_at = Some(state.clock.now());
                j.speed = None;
                j.eta = None;
                j.stage = None;
            });
            Err(CommandError::new("p2p", msg))
        }
    }
}

#[tauri::command]
pub fn p2p_abort_receive(
    state: Shared<'_>,
    receive_id: String,
    error_message: Option<String>,
) -> Result<(), CommandError> {
    let entry = state
        .p2p_receives
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .remove(&receive_id);
    state
        .p2p_receive_offsets
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .remove(&receive_id);
    if let Some(active) = entry {
        let job_uuid = active.job_id;
        active.session.abort();
        state.download_manager.update_external_job(job_uuid, |j| {
            let cleaned_err = error_message.clone().filter(|s| !s.trim().is_empty());
            j.persisted.status = if cleaned_err.is_some() {
                DownloadStatus::Failed
            } else {
                DownloadStatus::Cancelled
            };
            j.persisted.error_message = cleaned_err;
            j.persisted.completed_at = Some(state.clock.now());
            j.speed = None;
            j.eta = None;
            j.stage = None;
        });
    }
    Ok(())
}

#[tauri::command]
pub fn p2p_update_receive_progress(
    state: Shared<'_>,
    receive_id: String,
    downloaded_bytes: u64,
    speed_bytes_per_sec: Option<f64>,
) -> Result<(), CommandError> {
    let job_uuid = {
        let receives = state
            .p2p_receives
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        receives
            .get(&receive_id)
            .map(|active| active.job_id)
            .ok_or_else(|| CommandError::new("p2p", "Unknown P2P receive session"))?
    };
    state.download_manager.update_external_job(job_uuid, |j| {
        j.persisted.status = DownloadStatus::Downloading;
        let bytes = i64::try_from(downloaded_bytes).unwrap_or(i64::MAX);
        j.persisted.bytes_downloaded = bytes;
        j.speed = speed_bytes_per_sec.filter(|v| v.is_finite() && *v >= 0.0);
        j.eta = match (j.persisted.total_bytes, j.speed) {
            (Some(total), Some(speed)) if speed > 0.0 && total > bytes => {
                Some((total - bytes) as f64 / speed)
            }
            _ => None,
        };
        j.stage = Some("downloading".into());
    });
    Ok(())
}

#[tauri::command]
pub fn p2p_load_resume_state(
    state: Shared<'_>,
    session_id: String,
) -> Result<Option<P2pResumeCheckpoint>, CommandError> {
    state
        .p2p_resume_store
        .load(&session_id)
        .map_err(|e| err("p2p_resume", e))
}

#[tauri::command]
pub fn p2p_save_resume_state(
    state: Shared<'_>,
    checkpoint: P2pResumeCheckpoint,
) -> Result<(), CommandError> {
    state
        .p2p_resume_store
        .save(&checkpoint)
        .map_err(|e| err("p2p_resume", e))
}

#[tauri::command]
pub fn p2p_clear_resume_state(
    state: Shared<'_>,
    session_id: String,
) -> Result<(), CommandError> {
    if let Ok(Some(cp)) = state.p2p_resume_store.load(&session_id) {
        let in_use = state
            .p2p_receives
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .values()
            .any(|active| active.session.staging_dir() == cp.staging_dir);
        if !in_use {
            if let Some(name) = cp.staging_dir.file_name().and_then(|n| n.to_str()) {
                if name.starts_with(".downdone-p2p-") {
                    if let Ok(meta) = std::fs::symlink_metadata(&cp.staging_dir) {
                        if !meta.file_type().is_symlink() && meta.is_dir() {
                            let _ = std::fs::remove_dir_all(&cp.staging_dir);
                        }
                    }
                }
            }
        }
    }
    state
        .p2p_resume_store
        .remove(&session_id)
        .map_err(|e| err("p2p_resume", e))
}

#[tauri::command]
pub fn p2p_begin_resume_receive(
    state: Shared<'_>,
    session_id: String,
    job_id: Option<String>,
) -> Result<P2pReceiveStartedDto, CommandError> {
    let checkpoint = state
        .p2p_resume_store
        .load(&session_id)
        .map_err(|e| err("p2p_resume", e))?
        .ok_or_else(|| {
            CommandError::new(
                "p2p_resume",
                "No valid P2P resume checkpoint found (missing or expired)",
            )
        })?;
    let session = P2pReceiveSession::resume_existing(
        checkpoint.manifest.clone(),
        &checkpoint.destination_dir,
        &checkpoint.staging_dir,
        &checkpoint.completed_file_ids,
    )
    .map_err(|e| err("p2p_resume", e))?;
    let job_uuid = match job_id.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
        Some(raw) => id(raw)?,
        None => Uuid::new_v4(),
    };

    let completed_set: HashSet<u32> = checkpoint.completed_file_ids.iter().copied().collect();
    let mut offsets = HashMap::new();
    let mut resumed_bytes: u64 = 0;
    for file in &checkpoint.manifest.files {
        if completed_set.contains(&file.id) {
            offsets.insert(file.id, file.size_bytes);
            resumed_bytes = resumed_bytes.saturating_add(file.size_bytes);
        }
    }
    if let Some(cur_id) = checkpoint.current_file_id {
        if !completed_set.contains(&cur_id) {
            offsets.insert(cur_id, checkpoint.current_file_offset);
            resumed_bytes = resumed_bytes.saturating_add(checkpoint.current_file_offset);
        }
    }
    let clamped_bytes = resumed_bytes.min(checkpoint.manifest.total_bytes);
    let total_bytes = i64::try_from(checkpoint.manifest.total_bytes).ok();
    let initial_bytes = i64::try_from(clamped_bytes).unwrap_or(i64::MAX);
    let dest_preview = checkpoint
        .destination_dir
        .join(&checkpoint.manifest.root_name)
        .to_string_lossy()
        .into_owned();

    state.download_manager.update_external_job(job_uuid, |j| {
        j.persisted.name = checkpoint.manifest.root_name.clone();
        j.persisted.local_path = dest_preview;
        j.persisted.is_directory = checkpoint.manifest.is_directory;
        j.persisted.resource_type = if checkpoint.manifest.is_directory {
            LinkResourceType::Folder
        } else {
            LinkResourceType::File
        };
        j.persisted.provider_id = "p2p-share".into();
        j.persisted.provider_label = Some("P2P Share".into());
        j.persisted.engine_id = DownloadEngineKind::P2pShare;
        j.persisted.expected_size = total_bytes;
        j.persisted.total_bytes = total_bytes;
        j.persisted.bytes_downloaded = initial_bytes;
        j.persisted.status = DownloadStatus::Downloading;
        j.persisted.started_at = Some(state.clock.now());
        j.persisted.completed_at = None;
        j.persisted.error_message = None;
        j.stage = Some("downloading".into());
    });

    let receive_id = Uuid::new_v4().to_string();
    let staging_dir = session.staging_dir().to_string_lossy().into_owned();
    state
        .p2p_receives
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .insert(
            receive_id.clone(),
            ActiveP2pReceive {
                job_id: job_uuid,
                destination_dir: checkpoint.destination_dir,
                session,
            },
        );
    state
        .p2p_receive_offsets
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .insert(receive_id.clone(), offsets);

    Ok(P2pReceiveStartedDto {
        receive_id,
        job_id: job_uuid.to_string(),
        staging_dir,
    })
}

#[tauri::command]
pub async fn p2p_tail_hash(
    state: Shared<'_>,
    receive_id: String,
    file_id: u32,
    offset: u64,
) -> Result<Option<String>, CommandError> {
    let state_arc = state.inner().clone();
    tokio::task::spawn_blocking(move || {
        let receives = state_arc
            .p2p_receives
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let active = receives
            .get(&receive_id)
            .ok_or_else(|| CommandError::new("p2p_resume", "Unknown P2P receive session"))?;
        active
            .session
            .compute_file_tail_hash(file_id, offset)
            .map_err(|e| err("p2p_resume", e))
    })
    .await
    .map_err(|e| err("p2p_resume", e))?
}

#[tauri::command]
pub async fn p2p_truncate_receive_file(
    state: Shared<'_>,
    receive_id: String,
    file_id: u32,
    offset: u64,
) -> Result<u64, CommandError> {
    let state_arc = state.inner().clone();
    tokio::task::spawn_blocking(move || {
        let mut receives = state_arc
            .p2p_receives
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let active = receives
            .get_mut(&receive_id)
            .ok_or_else(|| CommandError::new("p2p_resume", "Unknown P2P receive session"))?;
        active
            .session
            .truncate_file_to(file_id, offset)
            .map_err(|e| err("p2p_resume", e))?;
        let mut all_offsets = state_arc
            .p2p_receive_offsets
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        all_offsets
            .entry(receive_id)
            .or_default()
            .insert(file_id, offset);
        Ok(offset)
    })
    .await
    .map_err(|e| err("p2p_resume", e))?
}

#[allow(clippy::too_many_arguments)]
#[tauri::command]
pub fn p2p_pause_receive_for_resume(
    state: Shared<'_>,
    receive_id: String,
    session_id: String,
    resume_token_hex: String,
    resume_auth_key_hex: String,
    completed_file_ids: Vec<u32>,
    current_file_id: Option<u32>,
    current_file_offset: u64,
) -> Result<(), CommandError> {
    let mut active = state
        .p2p_receives
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .remove(&receive_id)
        .ok_or_else(|| CommandError::new("p2p_resume", "Unknown P2P receive session"))?;
    state
        .p2p_receive_offsets
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .remove(&receive_id);

    let now_unix = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs();
    let checkpoint = P2pResumeCheckpoint {
        session_id,
        resume_token_hex,
        resume_auth_key_hex,
        manifest: active.session.manifest().clone(),
        destination_dir: active.destination_dir.clone(),
        staging_dir: active.session.staging_dir().to_path_buf(),
        completed_file_ids,
        current_file_id,
        current_file_offset,
        created_at_unix: now_unix,
        expires_at_unix: now_unix.saturating_add(P2P_LOCAL_RESUME_RETENTION_SECS),
    };
    state
        .p2p_resume_store
        .save(&checkpoint)
        .map_err(|e| err("p2p_resume", e))?;

    active.session.keep_staging_on_drop(true);
    let job_uuid = active.job_id;
    drop(active);

    state.download_manager.update_external_job(job_uuid, |j| {
        j.persisted.status = DownloadStatus::Paused;
        j.persisted.error_message = None;
        j.speed = None;
        j.eta = None;
        j.stage = Some("paused".into());
    });
    Ok(())
}

#[tauri::command]
pub async fn p2p_verify_sender_tail_hash(
    state: Shared<'_>,
    send_id: String,
    file_id: u32,
    offset: u64,
    expected_hex: String,
) -> Result<bool, CommandError> {
    let source_path = {
        let sends = state.p2p_sends.lock().unwrap_or_else(|e| e.into_inner());
        let files = sends
            .get(&send_id)
            .ok_or_else(|| CommandError::new("p2p_resume", "Unknown P2P send session"))?;
        files
            .get(file_id as usize)
            .cloned()
            .ok_or_else(|| {
                CommandError::new("p2p_resume", "Unknown file id in P2P send session")
            })?
    };
    tokio::task::spawn_blocking(move || verify_sender_tail_hash(&source_path, offset, &expected_hex))
        .await
        .map_err(|e| err("p2p_resume", e))?
        .map_err(|e| err("p2p_resume", e))
}

fn unique_target_path(dir: &Path, safe_name: &str) -> PathBuf {
    let initial = dir.join(safe_name);
    if !initial.exists() {
        return initial;
    }
    let candidate = Path::new(safe_name);
    let stem = candidate
        .file_stem()
        .and_then(|s| s.to_str())
        .filter(|s| !s.is_empty())
        .unwrap_or(safe_name);
    let ext = candidate.extension().and_then(|e| e.to_str());
    for n in 2..10_000u32 {
        let name = match ext {
            Some(ext) if !ext.is_empty() => format!("{stem} ({n}).{ext}"),
            _ => format!("{stem} ({n})"),
        };
        let path = dir.join(name);
        if !path.exists() {
            return path;
        }
    }
    dir.join(format!("{stem}-{}", Uuid::new_v4().simple()))
}

#[cfg(windows)]
struct BrowserNetwork {
    proxy: SafeHttpProxy,
    profile: PathBuf,
}

#[cfg(windows)]
impl BrowserNetwork {
    async fn start(temp_dir: &Path, label: &str) -> Result<Self, CommandError> {
        let proxy = SafeHttpProxy::start_for_browser()
            .await
            .map_err(|e| err("browser", e))?;
        let profile = temp_dir.join(format!("DownDone-{label}"));
        std::fs::create_dir(&profile).map_err(|e| err("browser", e))?;
        Ok(Self { proxy, profile })
    }

    fn browser_arguments(&self) -> String {
        // Chromium otherwise bypasses its proxy for loopback and link-local addresses.
        // Disable alternate transports with direct UDP egress.
        format!(
            "--proxy-server=http://{} --proxy-bypass-list=\"<-loopback>\" \
             --disable-quic --force-webrtc-ip-handling-policy=disable_non_proxied_udp",
            self.proxy.addr()
        )
    }
}

#[cfg(windows)]
impl Drop for BrowserNetwork {
    fn drop(&mut self) {
        let profile = std::mem::take(&mut self.profile);
        // WebView2 can still be releasing profile files when the window closes.
        tauri::async_runtime::spawn(async move {
            for _ in 0..10 {
                match tokio::fs::remove_dir_all(&profile).await {
                    Ok(()) => break,
                    Err(err) if err.kind() == std::io::ErrorKind::NotFound => break,
                    Err(_) => tokio::time::sleep(Duration::from_millis(250)).await,
                }
            }
        });
    }
}

#[tauri::command]
pub async fn open_browser_download(
    app: AppHandle,
    state: Shared<'_>,
    url: String,
    destination_dir: Option<String>,
) -> Result<(), CommandError> {
    let validated = validate_public_url(&url).map_err(|e| err("browser", e))?;
    let parsed_url = tauri::Url::parse(validated.as_str()).map_err(|e| err("browser", e))?;
    let target_dir = destination_dir
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| state.effective_download_dir());
    // Pin an external disk before the browser opens, even when the caller
    // supplied a drive letter rather than a path returned by the picker.
    use downdone_core::downloads::volume::{DestinationVolumes, SystemVolumes};
    let target_dir = SystemVolumes.bind(&target_dir)
        .map_err(|e| err("path", e))?
        .map(|bound| bound.path)
        .unwrap_or(target_dir);
    std::fs::create_dir_all(&target_dir).map_err(|e| err("path", e))?;

    let label = format!("browser-{}", Uuid::new_v4().simple());
    let overwrite_behavior = get_settings(state.clone()).overwrite_behavior;
    #[cfg(windows)]
    let browser_network = BrowserNetwork::start(&state.temp_dir, &label).await?;
    let in_flight: Arc<Mutex<HashMap<String, (Uuid, BrowserOutput, String)>>> =
        Arc::new(Mutex::new(HashMap::new()));
    let deduplicator: Arc<Mutex<downdone_core::http::BrowserDownloadDeduplicator>> =
        Arc::new(Mutex::new(downdone_core::http::BrowserDownloadDeduplicator::default()));
    let state_for_dl = state.inner().clone();
    let app_for_dl = app.clone();
    #[cfg(windows)]
    let app_for_new_window = app.clone();
    #[cfg(windows)]
    let label_for_new_window = label.clone();

    let builder =
        tauri::webview::WebviewWindowBuilder::new(&app, label.clone(), tauri::WebviewUrl::External(parsed_url))
            .title("DownDone Browser")
            .inner_size(1040.0, 720.0)
            .resizable(true)
            .incognito(true)
            .on_navigation(|nav_url| validate_public_url(nav_url.as_str()).is_ok());
    #[cfg(windows)]
    let builder = builder
        .data_directory(browser_network.profile.clone())
        .additional_browser_args(&browser_network.browser_arguments())
        .on_new_window(move |nav_url, _features| {
            if validate_public_url(nav_url.as_str()).is_ok() {
                if let Some(win) = app_for_new_window.get_webview_window(&label_for_new_window) {
                    let _ = win.navigate(nav_url);
                }
            }
            tauri::webview::NewWindowResponse::Deny
        });
    let deduplicator_for_dl = deduplicator.clone();
    let in_flight_for_close = in_flight.clone();
    let state_for_close = state.inner().clone();
    let window = builder
        .on_download(move |webview, event| match event {
            tauri::webview::DownloadEvent::Requested {
                url: dl_url,
                destination,
            } => {
                // The proxy stays alive for this WebView's entire callback lifetime.
                #[cfg(windows)]
                let _network = &browser_network;
                if validate_public_url(dl_url.as_str()).is_err() {
                    return false;
                }
                let raw_name = destination
                    .file_name()
                    .and_then(|n| n.to_str())
                    .filter(|s| !s.trim().is_empty())
                    .map(ToOwned::to_owned)
                    .or_else(|| {
                        dl_url
                            .path_segments()
                            .and_then(|mut segs| segs.rfind(|s| !s.is_empty()))
                            .map(ToOwned::to_owned)
                    })
                    .unwrap_or_else(|| "download".into());
                let safe_name = safe_local_name(&raw_name, "download");

                let dl_url_str = dl_url.as_str().to_string();
                let decision = deduplicator_for_dl
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .should_accept_at(&dl_url_str, &safe_name, std::time::Instant::now());
                if decision != downdone_core::http::BrowserDownloadDedupDecision::Accept {
                    return false;
                }

                let initial_target = target_dir.join(&safe_name);
                let final_path = match overwrite_behavior {
                    OverwriteBehavior::Replace => initial_target,
                    OverwriteBehavior::Skip => {
                        if initial_target.exists() {
                            deduplicator_for_dl
                                .lock()
                                .unwrap_or_else(|e| e.into_inner())
                                .mark_released_at(&dl_url_str, &safe_name, std::time::Instant::now());
                            return false;
                        }
                        initial_target
                    }
                    OverwriteBehavior::Ask => unique_target_path(&target_dir, &safe_name),
                };
                let final_file_name = final_path
                    .file_name()
                    .and_then(|n| n.to_str())
                    .unwrap_or(&safe_name)
                    .to_string();

                let job_id = Uuid::new_v4();
                let source_page = webview
                    .url()
                    .ok()
                    .filter(|page| page != &dl_url)
                    .and_then(|page| history_website_url(page.as_str(), None));
                let source_page_str = source_page.as_ref().map(|u| u.to_string());
                let safe_source_path = downdone_core::http::sanitize_browser_source_path(
                    source_page_str.as_deref(),
                    &dl_url_str,
                    false,
                );
                let final_path_str = final_path.to_string_lossy().into_owned();
                state_for_dl.download_manager.update_external_job(job_id, |j| {
                    j.persisted.name = final_file_name.clone();
                    j.persisted.source_path = safe_source_path;
                    j.persisted.local_path = final_path_str;
                    j.persisted.is_directory = false;
                    j.persisted.resource_type = LinkResourceType::File;
                    j.persisted.provider_id = "browser".into();
                    j.persisted.provider_label = Some("Browser".into());
                    j.persisted.engine_id = DownloadEngineKind::Webkit;
                    j.persisted.expected_size = None;
                    j.persisted.total_bytes = None;
                    j.persisted.bytes_downloaded = 0;
                    j.persisted.status = DownloadStatus::Downloading;
                    j.persisted.started_at = Some(state_for_dl.clock.now());
                    j.persisted.completed_at = None;
                    j.persisted.error_message = None;
                    j.persisted
                        .metadata
                        .insert("browserDownload".into(), "true".into());
                    if let Some(page) = source_page_str {
                        j.persisted.metadata.insert("sourcePage".into(), page);
                    }
                    j.stage = Some("downloading".into());
                });
                let prepared = state_for_dl.download_manager.bind_external_job_destination(job_id)
                    .and_then(|_| BrowserOutput::new(final_path, matches!(overwrite_behavior, OverwriteBehavior::Replace))
                        .map_err(|e| e.to_string()));
                let output = match prepared {
                    Ok(output) => output,
                    Err(bind_err) => {
                        deduplicator_for_dl
                            .lock()
                            .unwrap_or_else(|e| e.into_inner())
                            .mark_released_at(&dl_url_str, &safe_name, std::time::Instant::now());
                        state_for_dl.download_manager.update_external_job(job_id, |j| {
                            j.persisted.status = DownloadStatus::Failed;
                            j.persisted.completed_at = Some(state_for_dl.clock.now());
                            j.persisted.error_message = Some(bind_err);
                            j.stage = None;
                        });
                        return false;
                    }
                };
                *destination = output.staging_path().to_path_buf();

                in_flight
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .insert(dl_url_str.clone(), (job_id, output, safe_name));

                let _ = app_for_dl.emit(
                    "browser:download-started",
                    BrowserDownloadStartedDto {
                        job_id: job_id.to_string(),
                        file_name: final_file_name,
                        url: dl_url_str,
                    },
                );
                true
            }
            tauri::webview::DownloadEvent::Finished {
                url: dl_url,
                path,
                success,
            } => {
                let (entry, has_more) = {
                    let mut map = in_flight.lock().unwrap_or_else(|e| e.into_inner());
                    let entry = map.remove(dl_url.as_str());
                    (entry, !map.is_empty())
                };
                if let Some((job_id, output, raw_safe_name)) = entry {
                    deduplicator_for_dl
                        .lock()
                        .unwrap_or_else(|e| e.into_inner())
                        .mark_released_at(dl_url.as_str(), &raw_safe_name, std::time::Instant::now());
                    let actual_path = output.target();
                    let actual_path_str = actual_path.to_string_lossy().into_owned();
                    let final_name = actual_path
                        .file_name()
                        .and_then(|n| n.to_str())
                        .unwrap_or("download")
                        .to_string();
                    let result = state_for_dl.download_manager.finish_browser_job(job_id, || {
                        output.finish(success, path.as_deref())
                    });
                    let success = result.is_ok();
                    let error_msg = result.err();
                    let _ = app_for_dl.emit(
                        "browser:download-finished",
                        BrowserDownloadFinishedDto {
                            job_id: job_id.to_string(),
                            file_name: final_name,
                            path: success.then_some(actual_path_str),
                            success,
                            error_message: error_msg,
                        },
                    );
                }
                if !has_more {
                    let _ = webview.window().close();
                }
                true
            }
            _ => true,
        })
        .build()
        .map_err(|e| err("browser", e))?;
    let win_handle = window.clone();
    window.on_window_event(move |event| match event {
        tauri::WindowEvent::CloseRequested { api, .. } => {
            let active = !in_flight_for_close
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .is_empty();
            if active {
                api.prevent_close();
                let _ = win_handle.hide();
            }
        }
        tauri::WindowEvent::Destroyed => {
            let abandoned: Vec<(Uuid, BrowserOutput, String)> = {
                let mut map = in_flight_for_close.lock().unwrap_or_else(|e| e.into_inner());
                map.drain().map(|(_, v)| v).collect()
            };
            for (job_id, _, _) in abandoned {
                state_for_close.download_manager.update_external_job(job_id, |j| {
                    j.persisted.status = DownloadStatus::Cancelled;
                    j.persisted.completed_at = Some(state_for_close.clock.now());
                    j.persisted.error_message = Some("Browser window was closed.".to_string());
                    j.speed = None;
                    j.eta = None;
                    j.stage = None;
                });
            }
        }
        _ => {}
    });
    Ok(())
}

#[tauri::command]
pub fn take_pending_open_target(state: Shared<'_>) -> Option<PendingOpenTargetDto> {
    state.take_pending_open_target()
}

#[tauri::command]
pub fn get_torrent_association_status() -> TorrentAssociationStatusDto {
    #[cfg(windows)]
    {
        let status = downdone_platform_win::associations::get_torrent_association_status();
        TorrentAssociationStatusDto {
            is_default: status.is_default,
            current_prog_id: status.current_prog_id,
            registered: status.registered,
            supported: true,
        }
    }
    #[cfg(not(windows))]
    {
        TorrentAssociationStatusDto {
            is_default: false,
            current_prog_id: None,
            registered: false,
            supported: false,
        }
    }
}

#[tauri::command]
pub fn register_torrent_association(
    app: AppHandle,
) -> Result<TorrentAssociationStatusDto, CommandError> {
    #[cfg(windows)]
    {
        let exe = std::env::current_exe().map_err(|e| err("associations", e))?;
        let status = downdone_platform_win::associations::register_torrent_and_protocol(&exe)
            .map_err(|e| err("associations", e))?;
        if !status.is_default {
            use tauri_plugin_opener::OpenerExt;
            let _ = app
                .opener()
                .open_url("ms-settings:defaultapps", None::<&str>);
        }
        Ok(TorrentAssociationStatusDto {
            is_default: status.is_default,
            current_prog_id: status.current_prog_id,
            registered: status.registered,
            supported: true,
        })
    }
    #[cfg(not(windows))]
    {
        let _ = app;
        Ok(TorrentAssociationStatusDto {
            is_default: false,
            current_prog_id: None,
            registered: false,
            supported: false,
        })
    }
}

#[tauri::command]
pub async fn check_ytdlp_update(state: Shared<'_>) -> Result<YtdlpUpdateInfoDto, CommandError> {
    let status = state.dependencies.validate("yt-dlp").await;
    let installed_version = status.version.filter(|v| !v.trim().is_empty());
    let latest_version = crate::installer::check_ytdlp_latest_version()
        .await
        .map_err(|e| err("ytdlp_update", e))?;
    let update_available = installed_version
        .as_deref()
        .is_some_and(|inst| crate::installer::is_newer_ytdlp_version(inst, &latest_version));
    Ok(YtdlpUpdateInfoDto {
        installed_version,
        latest_version,
        update_available,
    })
}

#[tauri::command]
pub async fn check_component_updates(
    state: Shared<'_>,
    force: Option<bool>,
) -> Result<crate::installer::manifest::ComponentUpdatesCheckDto, CommandError> {
    crate::installer::check_component_updates(&state, force.unwrap_or(false))
        .await
        .map_err(|e| err("component_update", e))
}

#[tauri::command]
pub async fn update_component(
    app: AppHandle,
    state: Shared<'_>,
    id: String,
) -> Result<ComponentStatusDto, CommandError> {
    crate::installer::update_component(&app, &state, &id)
        .await
        .map_err(|e| err("component_update", e))?;
    Ok(component_dto(
        &state,
        state.dependencies.validate(&id).await,
    ))
}

#[tauri::command]
pub async fn update_all_components(
    app: AppHandle,
    state: Shared<'_>,
) -> Result<Vec<ComponentStatusDto>, CommandError> {
    let check = crate::installer::check_component_updates(&state, true)
        .await
        .map_err(|e| err("component_update", e))?;
    let mut updated_ffmpeg = false;
    for offer in check.offers {
        if (offer.id == "ffmpeg" || offer.id == "ffprobe") && updated_ffmpeg {
            continue;
        }
        crate::installer::update_component(&app, &state, &offer.id)
            .await
            .map_err(|e| err("component_update", e))?;
        if offer.id == "ffmpeg" || offer.id == "ffprobe" {
            updated_ffmpeg = true;
        }
    }
    let statuses = state.dependencies.validate_all().await;
    Ok(statuses
        .into_iter()
        .map(|s| component_dto(&state, s))
        .collect())
}

#[tauri::command]
pub fn hide_to_tray(app: AppHandle, state: Shared<'_>) -> Result<(), CommandError> {
    if let Some(window) = app.get_webview_window("main") {
        window.hide().map_err(|e| err("window", e))?;
        state.mobile_transfer.stop_pairing();
    }
    Ok(())
}

#[tauri::command]
pub async fn quit_app(app: AppHandle, state: Shared<'_>) -> Result<(), CommandError> {
    state.force_quit.store(true, Ordering::SeqCst);
    {
        let mut receives = state
            .p2p_receives
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        for active in receives.values_mut() {
            active.session.keep_staging_on_drop(true);
        }
    }
    if !state.download_manager.is_shutting_down() {
        let _ = tokio::time::timeout(
            Duration::from_millis(1500),
            state.download_manager.shutdown_for_termination(),
        )
        .await;
    }
    state.lan_manager.shutdown_and_wait().await;
    state.shutdown();
    app.exit(0);
    Ok(())
}

#[tauri::command]
pub fn update_tray_labels(
    app: AppHandle,
    open_label: String,
    phone_label: String,
    quit_label: String,
) -> Result<(), CommandError> {
    if let Some(tray) = app.tray_by_id("main-tray") {
        let menu = crate::build_tray_menu(&app, &open_label, &phone_label, &quit_label)
            .map_err(|e| err("tray", e))?;
        tray.set_menu(Some(menu)).map_err(|e| err("tray", e))?;
    }
    if let Some(window) = app.get_webview_window("phone-qr") {
        window.set_title(&phone_label).map_err(|e| err("window", e))?;
    }
    Ok(())
}

const B64_TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

fn base64_encode(input: &[u8]) -> String {
    let mut out = String::with_capacity(input.len().div_ceil(3) * 4);
    for chunk in input.chunks(3) {
        let b0 = chunk[0];
        let b1 = *chunk.get(1).unwrap_or(&0);
        let b2 = *chunk.get(2).unwrap_or(&0);
        out.push(B64_TABLE[(b0 >> 2) as usize] as char);
        out.push(B64_TABLE[(((b0 & 0x03) << 4) | (b1 >> 4)) as usize] as char);
        if chunk.len() > 1 {
            out.push(B64_TABLE[(((b1 & 0x0f) << 2) | (b2 >> 6)) as usize] as char);
        } else {
            out.push('=');
        }
        if chunk.len() > 2 {
            out.push(B64_TABLE[(b2 & 0x3f) as usize] as char);
        } else {
            out.push('=');
        }
    }
    out
}

fn preview_source_tier_str(tier: PreviewSourceTier) -> String {
    match tier {
        PreviewSourceTier::Cache => "cache",
        PreviewSourceTier::ProviderThumbnail => "providerThumbnail",
        PreviewSourceTier::EmbeddedThumbnail => "embeddedThumbnail",
        PreviewSourceTier::PartialRead => "partialRead",
        PreviewSourceTier::FullDownload => "fullDownload",
        PreviewSourceTier::LocalDirect => "localDirect",
    }
    .into()
}

fn preview_format_str(fmt: PreviewFormat) -> String {
    match fmt {
        PreviewFormat::Jpeg => "jpeg",
        PreviewFormat::Png => "png",
        PreviewFormat::Webp => "webp",
        PreviewFormat::Gif => "gif",
        PreviewFormat::Heic => "heic",
        PreviewFormat::Heif => "heif",
        PreviewFormat::Tiff => "tiff",
        PreviewFormat::Pdf => "pdf",
        PreviewFormat::Raw => "raw",
    }
    .into()
}

async fn resolve_preview_request(
    state: &AppState,
    target: PreviewTargetDto,
    force_download: bool,
) -> Result<PreviewOpenRequest, CommandError> {
    match target {
        PreviewTargetDto::Cloud {
            account_id,
            remote_path,
            name,
            size_bytes,
            modified_at,
        } => {
            let format = PreviewFormat::from_name(&name, None)
                .ok_or_else(|| CommandError::new("preview", "Unsupported preview format"))?;
            let account = state
                .accounts()?
                .into_iter()
                .find(|a| a.id == account_id)
                .ok_or_else(|| CommandError::new("account", "Account not found"))?;
            let modified = modified_at
                .as_deref()
                .and_then(|s| chrono::DateTime::parse_from_rfc3339(s).ok())
                .map(|dt| dt.with_timezone(&chrono::Utc));
            let remote_target = if account.source == AccountSource::LocalFolder {
                let root_dir = account.folder_path.ok_or_else(|| {
                    CommandError::new("preview", "iCloud Drive folder is unavailable")
                })?;
                RemoteFileTarget::ICloud {
                    account_id: account.id.clone(),
                    root_dir,
                    relative_path: remote_path.clone(),
                    known_size: size_bytes,
                    known_modified: modified,
                }
            } else {
                RemoteFileTarget::Cloud {
                    account_id: account.id.clone(),
                    provider_id: account.provider_id.clone(),
                    remote_name: account.remote_name.clone(),
                    path: remote_path.clone(),
                    item_id: None,
                    known_size: size_bytes,
                    known_modified: modified,
                }
            };
            Ok(PreviewOpenRequest {
                id: format!("{account_id}:{remote_path}"),
                name,
                format,
                target: remote_target,
                force_download,
                archive_context: None,
            })
        }
        PreviewTargetDto::Local {
            disk_id,
            parts,
            name,
            size_bytes,
        } => {
            let format = PreviewFormat::from_name(&name, None)
                .ok_or_else(|| CommandError::new("preview", "Unsupported preview format"))?;
            let path = downdone_core::local_disks::path_on_disk(&disk_id, &parts)
                .map_err(|e| err("preview", e))?;
            Ok(PreviewOpenRequest {
                id: path.to_string_lossy().into_owned(),
                name,
                format,
                target: RemoteFileTarget::Local {
                    path,
                    account_id: format!("local:{disk_id}"),
                    known_size: size_bytes,
                    known_modified: None,
                },
                force_download,
                archive_context: None,
            })
        }
        PreviewTargetDto::ArchiveEntry {
            session_id,
            entry_id,
            name,
            size_bytes: _,
        } => {
            let session = state
                .archive_sessions
                .get_session(&session_id)
                .await
                .ok_or_else(|| CommandError::new("preview", "Archive session expired."))?;
            let entry = session
                .index
                .entries
                .iter()
                .find(|e| e.id == entry_id && !e.is_directory)
                .cloned()
                .ok_or_else(|| CommandError::new("preview", "Archive entry not found."))?;
            let effective_name = if entry.name.is_empty() {
                name
            } else {
                entry.name.clone()
            };
            let format = PreviewFormat::from_name(&effective_name, None)
                .ok_or_else(|| CommandError::new("preview", "Unsupported preview format"))?;
            let cache_target = session.target.clone();
            Ok(PreviewOpenRequest {
                id: format!("{session_id}:{}", entry.id),
                name: effective_name,
                format,
                target: cache_target.clone(),
                force_download,
                archive_context: Some(ArchivePreviewContext {
                    archive_index: session.index,
                    entry,
                    archive_target: cache_target,
                }),
            })
        }
    }
}

fn map_preview_error(error: PreviewError) -> CommandError {
    let code = match &error {
        PreviewError::AuthorizationRequired(_) => "credentials",
        PreviewError::Cancelled => "cancelled",
        PreviewError::UnsupportedFormat(_) => "unsupported",
        PreviewError::PasswordProtected => "password_protected",
        PreviewError::CorruptedFile(_) => "corrupted",
        _ => "preview",
    };
    CommandError::new(code, error.to_string())
}

#[tauri::command]
pub async fn preview_open(
    state: Shared<'_>,
    target: PreviewTargetDto,
    force_download: bool,
) -> Result<PreviewOpenDto, CommandError> {
    let req = resolve_preview_request(&state, target, force_download).await?;
    let outcome = state
        .preview_service
        .open(req)
        .await
        .map_err(map_preview_error)?;
    match outcome {
        PreviewOpenOutcome::Loaded(payload) => Ok(PreviewOpenDto::Loaded {
            data_base64: base64_encode(&payload.data),
            format: preview_format_str(payload.format),
            mime_type: payload.mime_type,
            original_width: payload.original_width,
            original_height: payload.original_height,
            original_size: payload.original_size,
            bytes_transferred: payload.bytes_transferred,
            source_tier: preview_source_tier_str(payload.source_tier),
            page_count: payload.page_count,
        }),
        PreviewOpenOutcome::NeedsConfirmation {
            size,
            limit,
            is_evicted_placeholder,
        } => Ok(PreviewOpenDto::NeedsConfirmation {
            size,
            limit,
            is_evicted_placeholder,
        }),
    }
}

#[tauri::command]
pub async fn preview_cancel(state: Shared<'_>) -> Result<(), CommandError> {
    state.preview_service.cancel_all().await;
    Ok(())
}

#[tauri::command]
pub async fn preview_prefetch(
    state: Shared<'_>,
    targets: Vec<PreviewTargetDto>,
) -> Result<(), CommandError> {
    let mut requests = Vec::new();
    for t in targets.into_iter().take(4) {
        if matches!(t, PreviewTargetDto::ArchiveEntry { .. }) {
            continue;
        }
        if let Ok(req) = resolve_preview_request(&state, t, false).await {
            requests.push(req);
        }
    }
    state.preview_service.prefetch_small_thumbnails(requests).await;
    Ok(())
}

#[tauri::command]
pub async fn preview_cache_stats(state: Shared<'_>) -> Result<PreviewCacheStatsDto, CommandError> {
    let stats = state.preview_service.cache_stats().await;
    Ok(PreviewCacheStatsDto {
        total_bytes: stats.total_bytes,
        entry_count: stats.entry_count,
        max_bytes: stats.max_bytes,
    })
}

#[tauri::command]
pub async fn preview_cache_clear(state: Shared<'_>) -> Result<u64, CommandError> {
    Ok(state.preview_service.clear_cache().await)
}

fn resolve_archive_remote_target(
    state: &AppState,
    target: ArchiveTargetDto,
) -> Result<(String, RemoteFileTarget), CommandError> {
    match target {
        ArchiveTargetDto::Cloud {
            account_id,
            remote_path,
            name,
            size_bytes,
            modified_at,
        } => {
            let account = state
                .accounts()?
                .into_iter()
                .find(|a| a.id == account_id)
                .ok_or_else(|| CommandError::new("account", "Account not found"))?;
            let modified = modified_at
                .as_deref()
                .and_then(|s| chrono::DateTime::parse_from_rfc3339(s).ok())
                .map(|dt| dt.with_timezone(&chrono::Utc));
            let remote_target = if account.source == AccountSource::LocalFolder {
                let root_dir = account.folder_path.ok_or_else(|| {
                    CommandError::new("archive", "iCloud Drive folder is unavailable")
                })?;
                RemoteFileTarget::ICloud {
                    account_id: account.id.clone(),
                    root_dir,
                    relative_path: remote_path,
                    known_size: size_bytes,
                    known_modified: modified,
                }
            } else {
                RemoteFileTarget::Cloud {
                    account_id: account.id.clone(),
                    provider_id: account.provider_id.clone(),
                    remote_name: account.remote_name.clone(),
                    path: remote_path,
                    item_id: None,
                    known_size: size_bytes,
                    known_modified: modified,
                }
            };
            Ok((name, remote_target))
        }
        ArchiveTargetDto::Local {
            disk_id,
            parts,
            name,
            size_bytes,
        } => {
            let path = downdone_core::local_disks::path_on_disk(&disk_id, &parts)
                .map_err(|e| err("archive", e))?;
            Ok((
                name,
                RemoteFileTarget::Local {
                    path,
                    account_id: format!("local:{disk_id}"),
                    known_size: size_bytes,
                    known_modified: None,
                },
            ))
        }
    }
}

fn archive_entry_to_dto(entry: downdone_core::archive::ArchiveEntry) -> ArchiveEntryDto {
    let unsupported_reason = if entry.is_symlink {
        Some("Symbolic link (blocked)".into())
    } else if entry.is_encrypted {
        Some("Encrypted / Password".into())
    } else if !entry.is_method_supported() {
        Some(entry.method().display_name())
    } else {
        None
    };
    ArchiveEntryDto {
        id: entry.id.clone(),
        entry_index: entry.entry_index,
        path: entry.path.clone(),
        name: entry.name.clone(),
        parent_path: entry.parent_path.clone(),
        is_directory: entry.is_directory,
        compression_method: entry.compression_method,
        method_display_name: entry.method().display_name(),
        compressed_size: entry.compressed_size,
        uncompressed_size: entry.uncompressed_size,
        modified_at: entry.modified.map(|dt| dt.to_rfc3339()),
        is_encrypted: entry.is_encrypted,
        is_symlink: entry.is_symlink,
        is_method_supported: entry.is_method_supported(),
        unsupported_reason,
    }
}

fn map_archive_error(error: downdone_core::archive::ArchiveError) -> CommandError {
    use downdone_core::archive::ArchiveError;
    let code = match &error {
        ArchiveError::AuthorizationRequired(_) => "credentials",
        ArchiveError::Cancelled => "cancelled",
        ArchiveError::UnsupportedSource { .. } => "unsupported_source",
        ArchiveError::MultiVolumeUnsupported => "multi_volume",
        ArchiveError::EncryptedArchive(_) => "encrypted",
        ArchiveError::VersionMismatch { .. } => "version_mismatch",
        _ => "archive",
    };
    CommandError::new(code, error.to_string())
}

#[tauri::command]
pub async fn archive_open(
    state: Shared<'_>,
    target: ArchiveTargetDto,
    encoding: Option<String>,
) -> Result<ArchiveOpenDto, CommandError> {
    use downdone_core::archive::{ArchiveError, ArchiveFilenameEncoding};
    let (archive_name, remote_target) = resolve_archive_remote_target(&state, target)?;
    let enc = encoding
        .as_deref()
        .map(ArchiveFilenameEncoding::from_wire)
        .unwrap_or(ArchiveFilenameEncoding::Auto);
    match state
        .archive_sessions
        .open(remote_target, archive_name.clone(), enc)
        .await
    {
        Ok(outcome) => Ok(ArchiveOpenDto::Open {
            session_id: outcome.session_id,
            archive_name: outcome.index.archive_name,
            file_size: outcome.index.file_size,
            is_zip64: outcome.index.is_zip64,
            encoding: outcome.index.encoding.as_str().to_string(),
            total_file_count: outcome.index.total_file_count,
            loaded_from_cache: outcome.loaded_from_cache,
            root_entries: outcome
                .root_entries
                .into_iter()
                .map(archive_entry_to_dto)
                .collect(),
        }),
        Err(ArchiveError::UnsupportedSource { size, reason }) => Ok(ArchiveOpenDto::Unsupported {
            archive_name,
            size,
            reason,
        }),
        Err(e) => Err(map_archive_error(e)),
    }
}

#[tauri::command]
pub async fn archive_cancel_open(state: Shared<'_>) -> Result<(), CommandError> {
    state.archive_sessions.cancel_open().await;
    Ok(())
}

#[tauri::command]
pub async fn archive_list_dir(
    state: Shared<'_>,
    session_id: String,
    folder_path: String,
) -> Result<Vec<ArchiveEntryDto>, CommandError> {
    let items = state
        .archive_sessions
        .list_dir(&session_id, &folder_path)
        .await
        .map_err(map_archive_error)?;
    Ok(items.into_iter().map(archive_entry_to_dto).collect())
}

#[tauri::command]
pub async fn archive_search(
    state: Shared<'_>,
    session_id: String,
    query: String,
) -> Result<Vec<ArchiveEntryDto>, CommandError> {
    let items = state
        .archive_sessions
        .search(&session_id, &query)
        .await
        .map_err(map_archive_error)?;
    Ok(items.into_iter().map(archive_entry_to_dto).collect())
}

#[tauri::command]
pub async fn archive_selection_summary(
    state: Shared<'_>,
    session_id: String,
    selected_ids: Vec<String>,
) -> Result<ArchiveSelectionSummaryDto, CommandError> {
    let summary = state
        .archive_sessions
        .selection_summary(&session_id, &selected_ids)
        .await
        .map_err(map_archive_error)?;
    Ok(ArchiveSelectionSummaryDto {
        selected_file_count: summary.selected_file_count,
        total_file_count: summary.total_file_count,
        compressed_bytes: summary.compressed_bytes,
        uncompressed_bytes: summary.uncompressed_bytes,
        selected_folder_count: summary.selected_folder_count,
    })
}

#[tauri::command]
pub async fn archive_redecode_encoding(
    state: Shared<'_>,
    session_id: String,
    encoding: String,
    current_folder: String,
) -> Result<(String, Vec<ArchiveEntryDto>), CommandError> {
    use downdone_core::archive::ArchiveFilenameEncoding;
    let enc = ArchiveFilenameEncoding::from_wire(&encoding);
    let (eff, items) = state
        .archive_sessions
        .redecode_encoding(&session_id, enc, &current_folder)
        .await
        .map_err(map_archive_error)?;
    Ok((
        eff.as_str().to_string(),
        items.into_iter().map(archive_entry_to_dto).collect(),
    ))
}

#[tauri::command]
pub async fn archive_close(state: Shared<'_>, session_id: String) -> Result<(), CommandError> {
    state.archive_sessions.close(&session_id).await;
    Ok(())
}

#[tauri::command]
pub async fn archive_cache_stats(state: Shared<'_>) -> Result<ArchiveCacheStatsDto, CommandError> {
    let stats = state.archive_index_cache.stats().await;
    Ok(ArchiveCacheStatsDto {
        total_bytes: stats.total_bytes,
        item_count: stats.item_count,
        max_bytes: stats.max_bytes,
    })
}

#[tauri::command]
pub async fn archive_cache_clear(state: Shared<'_>) -> Result<u64, CommandError> {
    Ok(state.archive_index_cache.clear_all().await)
}

#[tauri::command]
pub async fn archive_check_conflicts(
    state: Shared<'_>,
    session_id: String,
    selected_ids: Vec<String>,
    destination_dir: String,
) -> Result<usize, CommandError> {
    let session = state
        .archive_sessions
        .get_session(&session_id)
        .await
        .ok_or_else(|| CommandError::new("archive", "Archive session expired."))?;
    let selected: Vec<_> = if selected_ids.is_empty() {
        session.index.entries.clone()
    } else {
        let set: std::collections::HashSet<String> = selected_ids.into_iter().collect();
        session.index.expanded_entries(&set)
    };
    let stem = Path::new(&session.index.archive_name)
        .file_stem()
        .and_then(|s| s.to_str())
        .filter(|s| !s.is_empty())
        .unwrap_or(&session.index.archive_name);
    let dest_root = PathBuf::from(&destination_dir).join(stem);
    let mut conflicts = 0usize;
    for entry in selected.into_iter().filter(|e| !e.is_directory) {
        let mut p = dest_root.clone();
        for comp in entry.path.split('/').filter(|s| !s.is_empty()) {
            p.push(comp);
        }
        if p.exists() {
            conflicts += 1;
        }
    }
    Ok(conflicts)
}

#[tauri::command]
pub async fn archive_extract(
    state: Shared<'_>,
    request: ArchiveExtractRequest,
) -> Result<Vec<String>, CommandError> {
    use downdone_core::archive::{
        default_available_space, ArchiveExtractionPlan, EXTRACTION_TEMP_HEADROOM_BYTES,
    };

    let session = state
        .archive_sessions
        .get_session(&request.session_id)
        .await
        .ok_or_else(|| CommandError::new("archive", "Archive session expired."))?;

    let raw_selected: Vec<_> = if request.selected_ids.is_empty() {
        session.index.entries.clone()
    } else {
        let set: std::collections::HashSet<String> = request.selected_ids.into_iter().collect();
        session.index.expanded_entries(&set)
    };
    let extractable: Vec<_> = raw_selected
        .into_iter()
        .filter(|e| {
            e.is_directory || (!e.is_symlink && !e.is_encrypted && e.is_method_supported())
        })
        .collect();
    let file_entries: Vec<_> = extractable.iter().filter(|e| !e.is_directory).collect();
    if extractable.is_empty() {
        return Err(CommandError::new(
            "archive",
            "No extractable entries selected.",
        ));
    }

    let compressed_total: u64 = file_entries.iter().map(|e| e.compressed_size).sum();
    let uncompressed_total: u64 = file_entries.iter().map(|e| e.uncompressed_size).sum();
    let stem = Path::new(&session.index.archive_name)
        .file_stem()
        .and_then(|s| s.to_str())
        .filter(|s| !s.is_empty())
        .unwrap_or(&session.index.archive_name);
    let dest_root = PathBuf::from(&request.destination_dir).join(stem);

    let required_with_headroom = if uncompressed_total > 0 {
        uncompressed_total.saturating_add(EXTRACTION_TEMP_HEADROOM_BYTES)
    } else {
        0
    };
    if required_with_headroom > 0 {
        if let Some(avail) = default_available_space(&dest_root) {
            if avail < required_with_headroom {
                return Err(CommandError::new(
                    "diskSpace",
                    format!(
                        "Not enough free disk space (required {} B, available {} B).",
                        required_with_headroom, avail
                    ),
                ));
            }
        }
    }

    let job_id = Uuid::new_v4();
    let plan = ArchiveExtractionPlan::make(
        job_id,
        &session.index,
        extractable.clone(),
        &session.target,
        &request.archive_parent_path,
        request.allow_overwrite,
    )
    .map_err(|e| CommandError::new("archive", e.to_string()))?;
    state
        .archive_plan_store
        .save(&plan)
        .map_err(|e| CommandError::new("archive", e.to_string()))?;

    let display_name = if file_entries.len() == 1 {
        format!("{} → {}", session.index.archive_name, file_entries[0].name)
    } else {
        format!("{} ({} items)", session.index.archive_name, file_entries.len())
    };
    let entry_paths: Vec<String> = file_entries
        .iter()
        .take(200)
        .map(|e| e.path.clone())
        .collect();

    let mut meta = std::collections::BTreeMap::new();
    meta.insert("archiveJobId".into(), job_id.to_string());
    meta.insert("archiveExtractedFiles".into(), "0".into());
    meta.insert("archiveTotalFiles".into(), file_entries.len().to_string());
    meta.insert("archiveUncompressedWritten".into(), "0".into());
    meta.insert(
        "archiveUncompressedTotal".into(),
        i64::try_from(uncompressed_total)
            .unwrap_or(i64::MAX)
            .to_string(),
    );
    if let Ok(paths_json) = serde_json::to_string(&entry_paths) {
        meta.insert("archiveEntryPaths".into(), paths_json);
    }
    let req = DownloadRequest {
        account_id: request.account_id,
        remote_name: request.remote_name,
        public_key: None,
        provider_id: request.provider_id,
        engine_id: DownloadEngineKind::ArchiveExtract,
        direction: downdone_core::models::download_job::JobDirection::Download,
        destination_remote_path: String::new(),
        is_directory: true,
        resource_type: LinkResourceType::Folder,
        source_path: request.archive_path,
        name: display_name,
        local_path: dest_root.to_string_lossy().into_owned(),
        expected_size: Some(i64::try_from(compressed_total).unwrap_or(i64::MAX)),
        allow_overwrite: request.allow_overwrite,
        metadata: meta,
        torrent: None,
        transient_source_url: None,
    };
    let ids = state.download_manager.enqueue(vec![req]);
    Ok(ids.into_iter().map(|id| id.to_string()).collect())
}

fn base64_decode(input: &str) -> Result<Vec<u8>, String> {
    let bytes: Vec<u8> = input
        .bytes()
        .filter(|b| !b.is_ascii_whitespace())
        .collect();
    if bytes.len() % 4 != 0 {
        return Err("Invalid base64 length".into());
    }
    let mut out = Vec::with_capacity((bytes.len() / 4) * 3);
    for (idx, chunk) in bytes.chunks_exact(4).enumerate() {
        let is_last = (idx + 1) * 4 == bytes.len();
        let decode_val = |c: u8| -> Result<u8, String> {
            match c {
                b'A'..=b'Z' => Ok(c - b'A'),
                b'a'..=b'z' => Ok(c - b'a' + 26),
                b'0'..=b'9' => Ok(c - b'0' + 52),
                b'+' => Ok(62),
                b'/' => Ok(63),
                _ => Err("Invalid base64 character".into()),
            }
        };
        let a = decode_val(chunk[0])?;
        let b = decode_val(chunk[1])?;
        out.push((a << 2) | (b >> 4));
        if chunk[2] == b'=' {
            if !is_last || chunk[3] != b'=' {
                return Err("Invalid base64 padding".into());
            }
            break;
        }
        let c = decode_val(chunk[2])?;
        out.push((b << 4) | (c >> 2));
        if chunk[3] == b'=' {
            if !is_last {
                return Err("Invalid base64 padding".into());
            }
            break;
        }
        let d = decode_val(chunk[3])?;
        out.push((c << 6) | d);
    }
    Ok(out)
}

fn verification_outcome_to_dto(
    session_id: String,
    job_id: &str,
    candidate_url: &str,
    outcome: &downdone_core::http::link_replacement::LinkReplacementVerificationOutcome,
    is_ambiguous_filename: bool,
    suggested_filename: Option<String>,
) -> ReplaceLinkVerificationDto {
    use downdone_core::http::link_replacement::LinkReplacementVerificationOutcome as O;
    match outcome {
        O::VerifiedDirectResume {
            resume_offset,
            verification_wire_bytes,
            ..
        } => ReplaceLinkVerificationDto {
            session_id: Some(session_id),
            job_id: job_id.to_string(),
            outcome_kind: "verifiedDirectResume".into(),
            message: String::new(),
            resume_offset: Some(*resume_offset),
            verification_wire_bytes: Some(*verification_wire_bytes),
            prefix_length: None,
            page_url: None,
            candidate_url: candidate_url.to_string(),
            is_ambiguous_filename,
            suggested_filename,
        },
        O::RequiresPrefixVerification {
            prefix_length,
            verification_wire_bytes,
            ..
        } => ReplaceLinkVerificationDto {
            session_id: None,
            job_id: job_id.to_string(),
            outcome_kind: "requiresPrefixVerification".into(),
            message: String::new(),
            resume_offset: None,
            verification_wire_bytes: Some(*verification_wire_bytes),
            prefix_length: Some(*prefix_length),
            page_url: None,
            candidate_url: candidate_url.to_string(),
            is_ambiguous_filename,
            suggested_filename,
        },
        O::Mismatch(msg) => ReplaceLinkVerificationDto {
            session_id: None,
            job_id: job_id.to_string(),
            outcome_kind: "mismatch".into(),
            message: msg.clone(),
            resume_offset: None,
            verification_wire_bytes: None,
            prefix_length: None,
            page_url: None,
            candidate_url: candidate_url.to_string(),
            is_ambiguous_filename,
            suggested_filename,
        },
        O::RangeUnsupported(msg) => ReplaceLinkVerificationDto {
            session_id: None,
            job_id: job_id.to_string(),
            outcome_kind: "rangeUnsupported".into(),
            message: msg.clone(),
            resume_offset: None,
            verification_wire_bytes: None,
            prefix_length: None,
            page_url: None,
            candidate_url: candidate_url.to_string(),
            is_ambiguous_filename,
            suggested_filename,
        },
        O::IncompatiblePartialState(msg) => ReplaceLinkVerificationDto {
            session_id: None,
            job_id: job_id.to_string(),
            outcome_kind: "incompatiblePartialState".into(),
            message: msg.clone(),
            resume_offset: None,
            verification_wire_bytes: None,
            prefix_length: None,
            page_url: None,
            candidate_url: candidate_url.to_string(),
            is_ambiguous_filename,
            suggested_filename,
        },
        O::BrowserRequired {
            page_url, message, ..
        } => ReplaceLinkVerificationDto {
            session_id: None,
            job_id: job_id.to_string(),
            outcome_kind: "browserRequired".into(),
            message: message.clone(),
            resume_offset: None,
            verification_wire_bytes: None,
            prefix_length: None,
            page_url: page_url.clone(),
            candidate_url: candidate_url.to_string(),
            is_ambiguous_filename,
            suggested_filename,
        },
        O::PolicyBlocked(msg) => ReplaceLinkVerificationDto {
            session_id: None,
            job_id: job_id.to_string(),
            outcome_kind: "policyBlocked".into(),
            message: msg.clone(),
            resume_offset: None,
            verification_wire_bytes: None,
            prefix_length: None,
            page_url: None,
            candidate_url: candidate_url.to_string(),
            is_ambiguous_filename,
            suggested_filename,
        },
        O::NetworkUnavailable(msg) => ReplaceLinkVerificationDto {
            session_id: None,
            job_id: job_id.to_string(),
            outcome_kind: "networkUnavailable".into(),
            message: msg.clone(),
            resume_offset: None,
            verification_wire_bytes: None,
            prefix_length: None,
            page_url: None,
            candidate_url: candidate_url.to_string(),
            is_ambiguous_filename,
            suggested_filename,
        },
    }
}

#[tauri::command]
pub async fn verify_replace_download_link(
    state: Shared<'_>,
    job_id: String,
    candidate_url: String,
    allow_full_prefix_read: bool,
    source_page_url: Option<String>,
    is_capability_secret: Option<bool>,
) -> Result<ReplaceLinkVerificationDto, CommandError> {
    let job_uuid = Uuid::parse_str(&job_id).map_err(|_| err("downloads", "invalid job id"))?;
    let verifier = state.link_replacement_verifier();
    let state_for_acc = state.inner().clone();
    let account_check = move |acc_id: &str| state_for_acc.account_exists(acc_id);
    let session = state
        .download_manager
        .verify_replacement_link(
            job_uuid,
            &candidate_url,
            None,
            source_page_url.as_deref(),
            is_capability_secret.unwrap_or(false),
            allow_full_prefix_read,
            &verifier,
            Some(&account_check),
        )
        .await
        .map_err(|e| err("replaceLink", e))?;

    let session_id = Uuid::new_v4().to_string();
    let dto = verification_outcome_to_dto(
        session_id.clone(),
        &job_id,
        &candidate_url,
        &session.outcome,
        false,
        None,
    );
    if dto.session_id.is_some() {
        state
            .replace_link_sessions
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(session_id, session);
    }
    Ok(dto)
}

#[tauri::command]
pub async fn commit_replace_download_link(
    state: Shared<'_>,
    session_id: String,
) -> Result<ReplaceLinkCommitDto, CommandError> {
    let session = state
        .replace_link_sessions
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .remove(&session_id)
        .ok_or_else(|| err("replaceLink", "verification session expired or not found"))?;
    let state_for_acc = state.inner().clone();
    let account_check = move |acc_id: &str| state_for_acc.account_exists(acc_id);
    let report = state
        .download_manager
        .commit_verified_replacement(&session, true, Some(&account_check))
        .await
        .map_err(|e| err("replaceLink", e))?;
    Ok(ReplaceLinkCommitDto {
        job_id: report.job_id.to_string(),
        resume_offset: report.resume_offset,
        verification_wire_bytes: report.verification_wire_bytes,
        used_separate_restart_staging: report.used_separate_restart_staging,
        staging_file_path: report.staging_file_path,
    })
}

#[tauri::command]
pub async fn restart_download_with_new_link(
    state: Shared<'_>,
    job_id: String,
    candidate_url: String,
    confirmed: bool,
    source_page_url: Option<String>,
    is_capability_secret: Option<bool>,
) -> Result<ReplaceLinkCommitDto, CommandError> {
    let job_uuid = Uuid::parse_str(&job_id).map_err(|_| err("downloads", "invalid job id"))?;
    let state_for_acc = state.inner().clone();
    let account_check = move |acc_id: &str| state_for_acc.account_exists(acc_id);
    let report = state
        .download_manager
        .restart_job_with_new_link(
            job_uuid,
            &candidate_url,
            confirmed,
            None,
            source_page_url.as_deref(),
            is_capability_secret.unwrap_or(false),
            None,
            true,
            false,
            Some(&account_check),
        )
        .await
        .map_err(|e| err("replaceLink", e))?;
    Ok(ReplaceLinkCommitDto {
        job_id: report.job_id.to_string(),
        resume_offset: report.resume_offset,
        verification_wire_bytes: report.verification_wire_bytes,
        used_separate_restart_staging: report.used_separate_restart_staging,
        staging_file_path: report.staging_file_path,
    })
}

#[tauri::command]
pub fn cancel_replace_download_link(
    state: Shared<'_>,
    session_id: Option<String>,
    browser_session_id: Option<String>,
) {
    if let Some(sid) = session_id {
        state
            .replace_link_sessions
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(&sid);
    }
    if let Some(bsid) = browser_session_id.and_then(|s| Uuid::parse_str(&s).ok()) {
        state
            .download_manager
            .cancel_browser_replacement_session(bsid);
    }
}

#[tauri::command]
pub async fn open_browser_for_replace_link(
    app: AppHandle,
    state: Shared<'_>,
    job_id: String,
    url: String,
) -> Result<String, CommandError> {
    let job_uuid = Uuid::parse_str(&job_id).map_err(|_| err("downloads", "invalid job id"))?;
    let validated = validate_public_url(&url).map_err(|e| err("browser", e))?;
    let parsed_url = tauri::Url::parse(validated.as_str()).map_err(|e| err("browser", e))?;

    let browser_session_id = Uuid::new_v4();
    state
        .download_manager
        .register_browser_replacement_session(browser_session_id, job_uuid)
        .await
        .map_err(|e| err("replaceLink", e))?;

    let label = format!("browser-replace-{}", browser_session_id.simple());
    #[cfg(windows)]
    let browser_network = BrowserNetwork::start(&state.temp_dir, &label).await?;
    let deduplicator: Arc<Mutex<downdone_core::http::BrowserDownloadDeduplicator>> =
        Arc::new(Mutex::new(downdone_core::http::BrowserDownloadDeduplicator::default()));

    let state_for_dl = state.inner().clone();
    let app_for_dl = app.clone();
    #[cfg(windows)]
    let app_for_new_window = app.clone();
    #[cfg(windows)]
    let label_for_new_window = label.clone();

    let builder =
        tauri::webview::WebviewWindowBuilder::new(&app, label.clone(), tauri::WebviewUrl::External(parsed_url))
            .title("DownDone Browser")
            .inner_size(1040.0, 720.0)
            .resizable(true)
            .incognito(true)
            .on_navigation(|nav_url| validate_public_url(nav_url.as_str()).is_ok());
    #[cfg(windows)]
    let builder = builder
        .data_directory(browser_network.profile.clone())
        .additional_browser_args(&browser_network.browser_arguments())
        .on_new_window(move |nav_url, _features| {
            if validate_public_url(nav_url.as_str()).is_ok() {
                if let Some(win) = app_for_new_window.get_webview_window(&label_for_new_window) {
                    let _ = win.navigate(nav_url);
                }
            }
            tauri::webview::NewWindowResponse::Deny
        });

    let label_for_close = label.clone();
    let state_for_close = state.inner().clone();
    let window = builder
        .on_download(move |webview, event| {
            #[cfg(windows)]
            let _network = &browser_network;
            if let tauri::webview::DownloadEvent::Requested {
                url: dl_url,
                destination,
            } = event
            {
                if validate_public_url(dl_url.as_str()).is_err() {
                    return false;
                }
                let raw_name = destination
                    .file_name()
                    .and_then(|n| n.to_str())
                    .filter(|s| !s.trim().is_empty())
                    .map(ToOwned::to_owned)
                    .unwrap_or_else(|| "download".into());
                let safe_name = safe_local_name(&raw_name, "download");
                let dl_url_str = dl_url.as_str().to_string();
                let decision = deduplicator
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .should_accept_at(&dl_url_str, &safe_name, std::time::Instant::now());
                if decision != downdone_core::http::BrowserDownloadDedupDecision::Accept {
                    return false;
                }
                let page_url = webview.url().ok().map(|u| u.to_string());
                let state_task = state_for_dl.clone();
                let app_task = app_for_dl.clone();
                let job_id_str = job_id.clone();
                let label_done = label.clone();
                tauri::async_runtime::spawn(async move {
                    let verifier = state_task.link_replacement_verifier();
                    let state_acc = state_task.clone();
                    let acc_check = move |acc_id: &str| state_acc.account_exists(acc_id);
                    if let Ok(result) = state_task
                        .download_manager
                        .evaluate_browser_replacement_download(
                            browser_session_id,
                            &safe_name,
                            &dl_url_str,
                            page_url.as_deref(),
                            None,
                            false,
                            &verifier,
                            Some(&acc_check),
                        )
                        .await
                    {
                        let sid = Uuid::new_v4().to_string();
                        let dto = verification_outcome_to_dto(
                            sid.clone(),
                            &job_id_str,
                            &dl_url_str,
                            &result.session.outcome,
                            result.is_ambiguous_filename,
                            Some(result.suggested_filename),
                        );
                        if dto.session_id.is_some() {
                            state_task
                                .replace_link_sessions
                                .lock()
                                .unwrap_or_else(|e| e.into_inner())
                                .insert(sid, result.session);
                        }
                        let _ = app_task.emit("replace-link:captured", dto);
                    }
                    if let Some(win) = app_task.get_webview_window(&label_done) {
                        let _ = win.close();
                    }
                });
                // Cancel native WebView disk save; verification runs safely in core.
                return false;
            }
            false
        })
        .build()
        .map_err(|e| err("browser", e))?;

    window.on_window_event(move |event| {
        if matches!(event, tauri::WindowEvent::CloseRequested { .. } | tauri::WindowEvent::Destroyed) {
            state_for_close
                .download_manager
                .cancel_browser_replacement_session(browser_session_id);
            let _ = label_for_close;
        }
    });

    Ok(browser_session_id.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn base64_roundtrip_and_rejection() {
        for sample in [
            b"".as_slice(),
            b"a",
            b"ab",
            b"abc",
            b"DownDone P2P chunk!",
            &[0u8, 1, 2, 127, 128, 254, 255],
        ] {
            let encoded = base64_encode(sample);
            let decoded = base64_decode(&encoded).unwrap();
            assert_eq!(decoded, sample);
        }
        assert_eq!(base64_encode(b"Man"), "TWFu");
        assert_eq!(base64_encode(b"Ma"), "TWE=");
        assert_eq!(base64_encode(b"M"), "TQ==");
        assert!(base64_decode("abc").is_err());
        assert!(base64_decode("!!!!").is_err());
        assert!(base64_decode("TQ=A").is_err());
    }
}
