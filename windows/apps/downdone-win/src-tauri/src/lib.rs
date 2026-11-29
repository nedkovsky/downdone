pub mod commands;
pub mod dto;
pub mod installer;
#[cfg(not(windows))]
pub mod platform_fallback;
pub mod settings;
pub mod state;

use std::sync::Arc;
use tauri::{Emitter, Manager};

pub fn run() {
    tauri::Builder::default()
        .plugin(tauri_plugin_dialog::init())
        .plugin(tauri_plugin_opener::init())
        .plugin(tauri_plugin_updater::Builder::new().build())
        .setup(|app| {
            let state = Arc::new(state::AppState::new()?);
            let mut events = state.download_manager.subscribe();
            let handle = app.handle().clone();
            app.manage(state.clone());
            let lan = state.lan_manager.clone();
            let mut lan_events = lan.subscribe();
            let lan_handle = app.handle().clone();
            let receiving = state
                .settings
                .read()
                .unwrap_or_else(|e| e.into_inner())
                .lan_receiving_enabled;
            tauri::async_runtime::spawn(async move {
                if receiving {
                    if let Err(e) = lan.set_receiving_enabled(true).await {
                        tracing::warn!("Could not enable LAN receiving: {e}");
                    }
                }
                while lan_events.changed().await.is_ok() {
                    let snapshot = lan_events.borrow_and_update().clone();
                    let _ = lan_handle.emit("lan:event", snapshot);
                }
            });
            tauri::async_runtime::spawn(async move {
                while events.changed().await.is_ok() {
                    let jobs = events.borrow_and_update().jobs.clone();
                    for job in jobs {
                        let dto = commands::job_dto(&state, &job);
                        let _ = handle.emit(
                            "downloads:event",
                            dto::DownloadEventDto {
                                kind: "snapshot".into(),
                                job_id: Some(dto.id.clone()),
                                job: Some(dto),
                            },
                        );
                    }
                    let _ = handle.emit(
                        "downloads:event",
                        dto::DownloadEventDto {
                            kind: "snapshotComplete".into(),
                            job_id: None,
                            job: None,
                        },
                    );
                }
            });
            Ok(())
        })
        .invoke_handler(tauri::generate_handler![
            commands::lan_get_state,
            commands::lan_set_receiving,
            commands::lan_set_browsing,
            commands::lan_pick_files,
            commands::lan_pick_folder,
            commands::lan_send_paths,
            commands::lan_cancel_transfer,
            commands::lan_accept_incoming,
            commands::lan_decline_incoming,
            commands::get_settings,
            commands::update_settings,
            commands::get_no_sleep,
            commands::toggle_no_sleep,
            commands::pick_folder,
            commands::pick_executable,
            commands::reveal_in_explorer,
            commands::check_paths_exist,
            commands::download_component,
            commands::download_missing_components,
            commands::remove_downloaded_component,
            commands::list_components,
            commands::validate_all_components,
            commands::validate_component,
            commands::set_custom_component_path,
            commands::reset_component_path,
            commands::list_accounts,
            commands::refresh_accounts,
            commands::check_account,
            commands::verify_yandex_token,
            commands::add_yandex_account,
            commands::start_cloud_oauth,
            commands::cancel_cloud_oauth,
            commands::complete_cloud_oauth,
            commands::rename_account,
            commands::delete_account,
            commands::list_directory,
            commands::list_downloads,
            commands::enqueue_rclone_downloads,
            commands::pause_download,
            commands::resume_download,
            commands::pause_all_downloads,
            commands::resume_all_downloads,
            commands::cancel_download,
            commands::cancel_all_downloads,
            commands::retry_download,
            commands::redownload,
            commands::remove_download,
            commands::clear_download_history,
            commands::clear_attention_downloads
        ])
        .run(tauri::generate_context!())
        .expect("error while running DownDone");
}

#[cfg(test)]
mod tests {
    use super::dto::{AccountDto, DownloadJobDto, OAuthPendingResultDto};

    #[test]
    fn frontend_dtos_use_camel_case_and_exclude_credentials() {
        let account = AccountDto {
            id: "account".into(),
            display_name: "Drive".into(),
            provider: "google-drive".into(),
            remote_name: "drive".into(),
            source: "oauthToken".into(),
            is_deletable: true,
            status: "unchecked".into(),
            error_message: None,
            backoff_remaining_seconds: None,
            needs_reconnect: false,
        };
        let job = DownloadJobDto {
            id: "job".into(),
            name: "file".into(),
            remote_path: "file".into(),
            account_id: "account".into(),
            account_display_name: "Drive".into(),
            engine_kind: "rclone".into(),
            is_directory: false,
            destination_path: "/tmp/file".into(),
            status: "queued".into(),
            downloaded_bytes: 0,
            total_bytes: None,
            speed_bytes_per_sec: None,
            eta_seconds: None,
            error_message: None,
            created_at: "2026-01-01T00:00:00Z".into(),
            finished_at: None,
            destination_exists: false,
            can_retry: false,
            can_redownload: false,
            can_pause: false,
            can_resume: false,
            can_cancel: true,
        };
        let pending = OAuthPendingResultDto {
            session_id: "session".into(),
            provider: "google-drive".into(),
            suggested_display_name: "Drive".into(),
            drive_info_summary: None,
        };
        let account = serde_json::to_value(account).unwrap();
        let job = serde_json::to_value(job).unwrap();
        let pending = serde_json::to_value(pending).unwrap();
        assert_eq!(account["displayName"], "Drive");
        assert_eq!(account["remoteName"], "drive");
        assert_eq!(job["accountId"], "account");
        assert_eq!(job["downloadedBytes"], 0);
        assert_eq!(pending["sessionId"], "session");
        for value in [account, job, pending] {
            let object = value.as_object().unwrap();
            for key in ["token", "accessToken", "refreshToken", "clientSecret"] {
                assert!(!object.contains_key(key));
            }
        }
    }
}
