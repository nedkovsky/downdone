pub mod commands;
mod lan_zip;
mod local_disks;
pub mod dto;
pub mod installer;
mod mobile_transfer;
#[cfg(not(windows))]
pub mod platform_fallback;
pub mod settings;
#[cfg(debug_assertions)]
pub mod spaces_commands;
pub mod state;

use std::sync::{atomic::Ordering, Arc};
use tauri::{
    menu::{Menu, MenuItem, PredefinedMenuItem},
    tray::{MouseButton, MouseButtonState, TrayIconBuilder, TrayIconEvent},
    Emitter, Manager,
};

pub(crate) fn build_tray_menu(
    app: &tauri::AppHandle,
    open_label: &str,
    phone_label: &str,
    quit_label: &str,
) -> tauri::Result<Menu<tauri::Wry>> {
    let open_item = MenuItem::with_id(app, "tray-open", open_label, true, None::<&str>)?;
    let phone_item = MenuItem::with_id(app, "tray-phone-qr", phone_label, true, None::<&str>)?;
    let separator = PredefinedMenuItem::separator(app)?;
    let quit_item = MenuItem::with_id(app, "tray-quit", quit_label, true, None::<&str>)?;
    Menu::with_items(app, &[&open_item, &phone_item, &separator, &quit_item])
}

fn apply_safe_window_bounds(window: &tauri::WebviewWindow, clamp_initial_size: bool) {
    let Some(monitor) = window
        .current_monitor()
        .ok()
        .flatten()
        .or_else(|| window.primary_monitor().ok().flatten())
    else {
        return;
    };
    let work_area = monitor.work_area();
    let scale = window
        .scale_factor()
        .unwrap_or_else(|_| monitor.scale_factor())
        .max(0.5);
    let max_min_w = (work_area.size.width * 3 / 4).max(280);
    let max_min_h = (work_area.size.height * 3 / 4).max(280);
    let min_w = ((360.0 * scale).round() as u32).min(max_min_w).max(280);
    let min_h = ((360.0 * scale).round() as u32).min(max_min_h).max(280);
    let _ = window.set_min_size(Some(tauri::Size::Physical(tauri::PhysicalSize::new(
        min_w, min_h,
    ))));

    if clamp_initial_size && !window.is_maximized().unwrap_or(false) {
        if let (Ok(inner), Ok(outer)) = (window.inner_size(), window.outer_size()) {
            let frame_w = outer
                .width
                .saturating_sub(inner.width)
                .min((64.0 * scale).round() as u32);
            let frame_h = outer
                .height
                .saturating_sub(inner.height)
                .min((96.0 * scale).round() as u32);
            let max_w = work_area.size.width.saturating_sub(frame_w).max(min_w);
            let max_h = work_area.size.height.saturating_sub(frame_h).max(min_h);
            if inner.width > max_w || inner.height > max_h {
                let _ = window.set_size(tauri::Size::Physical(tauri::PhysicalSize::new(
                    inner.width.min(max_w),
                    inner.height.min(max_h),
                )));
                let _ = window.center();
            }
        }
    }
}

fn show_main_window(app: &tauri::AppHandle) {
    if let Some(window) = app.get_webview_window("main") {
        #[cfg(windows)]
        if let Ok(handle) = window.hwnd() {
            use windows_sys::Win32::UI::WindowsAndMessaging::{
                IsIconic, SetForegroundWindow, ShowWindow, SW_RESTORE, SW_SHOW,
            };
            // The tray and a second launch can see native visibility changes
            // before Tauri has updated its cached state. Preserve maximized windows.
            // SAFETY: this is the live main window owned by the current app.
            unsafe {
                let hwnd = handle.0 as windows_sys::Win32::Foundation::HWND;
                let action = if IsIconic(hwnd) != 0 { SW_RESTORE } else { SW_SHOW };
                ShowWindow(hwnd, action);
                SetForegroundWindow(hwnd);
            }
            let _ = window.set_focus();
            return;
        }
        let _ = window.unminimize();
        let _ = window.show();
        let _ = window.set_focus();
    }
}

#[cfg(windows)]
fn forward_secondary_launch(app: &tauri::AppHandle, argv: Vec<String>, cwd: String) {
    show_main_window(app);
    let Some(target) = state::detect_open_target_from_args_in_dir(
        argv.iter().skip(1),
        std::path::Path::new(&cwd),
    ) else {
        return;
    };
    if let Some(inbox) = app.try_state::<Arc<state::OpenTargetInbox>>() {
        inbox.push(target);
        let _ = app.emit("app:open-target", ());
    }
}

const TRAY_ICON_SIZE: u32 = 64;
const TRAY_ICON_ALPHA: &[u8] = include_bytes!("../icons/tray-alpha-64.bin");

fn tray_icon_for_taskbar_theme(light_taskbar: bool) -> tauri::image::Image<'static> {
    let (r, g, b) = if light_taskbar {
        (21u8, 21u8, 21u8)
    } else {
        (255u8, 255u8, 255u8)
    };
    let mut rgba = Vec::with_capacity(TRAY_ICON_ALPHA.len() * 4);
    for &a in TRAY_ICON_ALPHA {
        rgba.extend_from_slice(&[r, g, b, a]);
    }
    tauri::image::Image::new_owned(rgba, TRAY_ICON_SIZE, TRAY_ICON_SIZE)
}

#[cfg(windows)]
fn is_windows_taskbar_light() -> Option<bool> {
    use std::ffi::c_void;
    use windows_sys::Win32::Foundation::ERROR_SUCCESS;
    use windows_sys::Win32::System::Registry::{
        RegGetValueW, HKEY_CURRENT_USER, RRF_RT_REG_DWORD,
    };

    let subkey: Vec<u16> = "Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize\0"
        .encode_utf16()
        .collect();
    let value_name: Vec<u16> = "SystemUsesLightTheme\0".encode_utf16().collect();
    let mut data: u32 = 0;
    let mut size: u32 = std::mem::size_of::<u32>() as u32;

    let status = unsafe {
        RegGetValueW(
            HKEY_CURRENT_USER,
            subkey.as_ptr(),
            value_name.as_ptr(),
            RRF_RT_REG_DWORD,
            std::ptr::null_mut(),
            (&mut data as *mut u32).cast::<c_void>(),
            &mut size,
        )
    };
    if status == ERROR_SUCCESS {
        Some(data != 0)
    } else {
        None
    }
}

fn is_taskbar_light(app: &tauri::AppHandle) -> bool {
    #[cfg(windows)]
    {
        if let Some(light) = is_windows_taskbar_light() {
            return light;
        }
    }
    app.get_webview_window("main")
        .and_then(|w| w.theme().ok())
        .map(|theme| matches!(theme, tauri::Theme::Light))
        .unwrap_or(false)
}

fn refresh_tray_icon(app: &tauri::AppHandle) {
    if let Some(tray) = app.tray_by_id("main-tray") {
        let icon = tray_icon_for_taskbar_theme(is_taskbar_light(app));
        let _ = tray.set_icon(Some(icon));
    }
}

#[cfg(windows)]
fn spawn_windows_taskbar_theme_watcher(app: tauri::AppHandle, initial_light: bool) {
    std::thread::spawn(move || {
        use windows_sys::Win32::Foundation::ERROR_SUCCESS;
        use windows_sys::Win32::System::Registry::{
            RegCloseKey, RegNotifyChangeKeyValue, RegOpenKeyExW, HKEY, HKEY_CURRENT_USER,
            KEY_NOTIFY, KEY_READ, REG_NOTIFY_CHANGE_LAST_SET,
        };

        let subkey: Vec<u16> =
            "Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize\0"
                .encode_utf16()
                .collect();
        let mut hkey: HKEY = std::ptr::null_mut();
        let open_status = unsafe {
            RegOpenKeyExW(
                HKEY_CURRENT_USER,
                subkey.as_ptr(),
                0,
                KEY_READ | KEY_NOTIFY,
                &mut hkey,
            )
        };
        if open_status != ERROR_SUCCESS || hkey.is_null() {
            return;
        }

        let mut last_light = initial_light;
        loop {
            let status = unsafe {
                RegNotifyChangeKeyValue(
                    hkey,
                    0,
                    REG_NOTIFY_CHANGE_LAST_SET,
                    std::ptr::null_mut(),
                    0,
                )
            };
            if status != ERROR_SUCCESS {
                break;
            }
            let current_light = is_windows_taskbar_light().unwrap_or(last_light);
            if current_light != last_light {
                last_light = current_light;
                if let Some(tray) = app.tray_by_id("main-tray") {
                    let _ = tray.set_icon(Some(tray_icon_for_taskbar_theme(current_light)));
                }
            }
        }
        unsafe {
            RegCloseKey(hkey);
        }
    });
}

fn shutdown_app_for_termination(state: &Arc<state::AppState>) {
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
        let dm = state.download_manager.clone();
        if tokio::runtime::Handle::try_current().is_ok() {
            let (tx, rx) = std::sync::mpsc::sync_channel(1);
            std::thread::spawn(move || {
                tauri::async_runtime::block_on(async move {
                    let _ = tokio::time::timeout(
                        std::time::Duration::from_millis(1500),
                        dm.shutdown_for_termination(),
                    )
                    .await;
                });
                let _ = tx.send(());
            });
            let _ = rx.recv_timeout(std::time::Duration::from_millis(1600));
        } else {
            tauri::async_runtime::block_on(async move {
                let _ = tokio::time::timeout(
                    std::time::Duration::from_millis(1500),
                    dm.shutdown_for_termination(),
                )
                .await;
            });
        }
    }
    {
        let lan = state.lan_manager.clone();
        if tokio::runtime::Handle::try_current().is_ok() {
            let (tx, rx) = std::sync::mpsc::sync_channel(1);
            std::thread::spawn(move || {
                tauri::async_runtime::block_on(lan.shutdown_and_wait());
                let _ = tx.send(());
            });
            let _ = rx.recv();
        } else {
            tauri::async_runtime::block_on(lan.shutdown_and_wait());
        }
    }
    state.shutdown();
}

pub fn run() {
    let open_targets = Arc::new(state::OpenTargetInbox::with_startup_args(
        std::env::args().skip(1),
    ));
    let builder = tauri::Builder::default().manage(Arc::clone(&open_targets));
    #[cfg(windows)]
    let builder = builder.plugin(tauri_plugin_single_instance::init(
        |app, argv, cwd| forward_secondary_launch(app, argv, cwd),
    ));
    let builder = builder
        .plugin(tauri_plugin_dialog::init())
        .plugin(tauri_plugin_opener::init())
        .plugin(tauri_plugin_updater::Builder::new().build());
    let app = builder
        .setup(|app| {
            let open_targets = app
                .state::<Arc<state::OpenTargetInbox>>()
                .inner()
                .clone();
            let state = Arc::new(state::AppState::new_with_open_targets(open_targets)?);
            let disk_queue = state.download_manager.clone();
            tauri::async_runtime::spawn(async move {
                let mut timer = tokio::time::interval(std::time::Duration::from_secs(2));
                timer.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
                loop {
                    timer.tick().await;
                    if disk_queue.is_shutting_down() { break; }
                    let queue = disk_queue.clone();
                    if tokio::task::spawn_blocking(move || queue.refresh_destination_volumes()).await.is_err() { break; }
                }
            });
            let deps_for_aria2 = state.dependencies.clone();
            downdone_core::downloads::set_default_aria2_resolver(Arc::new(move || {
                deps_for_aria2.sync_candidate_path("aria2")
            }));
            let deps_for_pause = state.dependencies.clone();
            state
                .download_manager
                .set_rclone_pause_checker(Arc::new(move |job| {
                    downdone_core::downloads::is_resumable_rclone_job(
                        job,
                        deps_for_pause.sync_candidate_path("aria2").is_some(),
                    )
                }));
            let mut events = state.download_manager.subscribe();
            let handle = app.handle().clone();
            app.manage(state.clone());

            let tray_menu =
                build_tray_menu(app.handle(), "Open DownDone", "Connect phone (QR)", "Quit DownDone")?;
            let mut tray_builder = TrayIconBuilder::with_id("main-tray")
                .menu(&tray_menu)
                .tooltip("DownDone")
                .show_menu_on_left_click(false)
                .on_menu_event(|app, event| match event.id().as_ref() {
                    "tray-open" => {
                        show_main_window(app);
                    }
                    "tray-phone-qr" => {
                        if let Some(window) = app.get_webview_window("phone-qr") {
                            let state = app.state::<Arc<state::AppState>>().inner().clone();
                            tauri::async_runtime::spawn(async move {
                                state.mobile_transfer.start_from_tray();
                                let _ = window.show();
                                let _ = window.set_focus();
                                let _ = window.emit("phone-qr:shown", ());
                            });
                        }
                    }
                    "tray-quit" => {
                        if let Some(state) = app.try_state::<Arc<state::AppState>>() {
                            state.force_quit.store(true, Ordering::SeqCst);
                            shutdown_app_for_termination(state.inner());
                        }
                        app.exit(0);
                    }
                    _ => {}
                })
                .on_tray_icon_event(|tray, event| match event {
                    TrayIconEvent::Click {
                        button: MouseButton::Left,
                        button_state: MouseButtonState::Up,
                        ..
                    }
                    | TrayIconEvent::DoubleClick {
                        button: MouseButton::Left,
                        ..
                    } => {
                        show_main_window(tray.app_handle());
                    }
                    _ => {}
                });
            let initial_light_taskbar = is_taskbar_light(app.handle());
            tray_builder = tray_builder.icon(tray_icon_for_taskbar_theme(initial_light_taskbar));
            tray_builder.build(app)?;
            #[cfg(windows)]
            spawn_windows_taskbar_theme_watcher(app.handle().clone(), initial_light_taskbar);

            let lan = state.lan_manager.clone();
            let mut lan_events = lan.subscribe();
            let lan_handle = app.handle().clone();
            let mut mobile_events = state.mobile_transfer.subscribe();
            let mobile_handle = app.handle().clone();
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
                while mobile_events.changed().await.is_ok() {
                    let snapshot = mobile_events.borrow_and_update().clone();
                    let _ = mobile_handle.emit("lan:mobile", snapshot);
                }
            });
            tauri::async_runtime::spawn(async move {
                while events.changed().await.is_ok() {
                    let jobs = events.borrow_and_update().jobs.clone();
                    let account_names = state.account_display_names();
                    for job in jobs {
                        let dto = commands::job_dto_with_accounts(&state, &job, &account_names);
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
            if let Some(main_window) = app.get_webview_window("main") {
                apply_safe_window_bounds(&main_window, true);
            }
            Ok(())
        })
        .on_window_event(|window, event| {
            if window.label() == "phone-qr" {
                if let tauri::WindowEvent::CloseRequested { api, .. } = event {
                    if let Some(state) = window.try_state::<Arc<state::AppState>>() {
                        if !state.force_quit.load(Ordering::SeqCst) {
                            api.prevent_close();
                            state.mobile_transfer.stop();
                            let _ = window.hide();
                        }
                    }
                }
                return;
            }
            if window.label() != "main" {
                return;
            }
            match event {
                tauri::WindowEvent::CloseRequested { api, .. } => {
                    if let Some(state) = window.try_state::<Arc<state::AppState>>() {
                        if state.force_quit.load(Ordering::SeqCst) {
                            return;
                        }
                        let behavior = state
                            .settings
                            .read()
                            .unwrap_or_else(|e| e.into_inner())
                            .close_behavior;
                        match behavior {
                            settings::CloseBehavior::MinimizeToTray => {
                                api.prevent_close();
                                state.mobile_transfer.stop_pairing();
                                let _ = window.hide();
                            }
                            settings::CloseBehavior::Quit => {
                                state.force_quit.store(true, Ordering::SeqCst);
                                shutdown_app_for_termination(state.inner());
                                window.app_handle().exit(0);
                            }
                            settings::CloseBehavior::Ask => {
                                api.prevent_close();
                                let _ = window.emit("app:close-requested", ());
                            }
                        }
                    }
                }
                tauri::WindowEvent::ScaleFactorChanged { .. } => {
                    if let Some(main_window) = window.app_handle().get_webview_window("main") {
                        apply_safe_window_bounds(&main_window, false);
                    }
                }
                tauri::WindowEvent::ThemeChanged(_) => {
                    refresh_tray_icon(window.app_handle());
                }
                tauri::WindowEvent::Destroyed => {
                    if let Some(state) = window.try_state::<Arc<state::AppState>>() {
                        shutdown_app_for_termination(state.inner());
                    }
                }
                _ => {}
            }
        })
        .invoke_handler(tauri::generate_handler![
            commands::lan_get_state,
            commands::lan_add_note,
            commands::lan_delete_note,
            commands::lan_mobile_get_state,
            commands::lan_mobile_start,
            commands::lan_mobile_stop,
            commands::lan_mobile_send,
            commands::lan_ftp_get_state,
            commands::lan_ftp_latest_photo,
            commands::lan_ftp_start,
            commands::lan_ftp_set_password,
            commands::lan_ftp_set_destination,
            commands::lan_ftp_stop,
            commands::lan_set_receiving,
            commands::lan_set_browsing,
            commands::lan_set_device_name,
            commands::lan_pick_files,
            commands::share_file_details,
            commands::lan_pick_folder,
            commands::lan_send_paths,
            commands::lan_send_zip,
            commands::lan_cancel_transfer,
            commands::lan_resume_transfer,
            commands::lan_forget_resume,
            commands::lan_accept_incoming,
            commands::lan_dismiss_last_received,
            commands::lan_forget_trusted_senders,
            commands::lan_decline_incoming,
            commands::get_settings,
            commands::update_settings,
            commands::get_no_sleep,
            commands::toggle_no_sleep,
            commands::set_no_sleep,
            commands::sleep_computer,
            commands::pick_folder,
            commands::pick_download_folder,
            commands::pick_executable,
            commands::pick_torrent_file,
            commands::pick_cookies_file,
            commands::reveal_in_explorer,
            local_disks::list_local_disks,
            local_disks::list_local_folder,
            local_disks::local_free_space,
            local_disks::open_local_item,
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
            commands::connect_icloud_drive,
            commands::check_account,
            commands::verify_yandex_token,
            commands::add_yandex_account,
            commands::start_cloud_oauth,
            commands::cancel_cloud_oauth,
            commands::complete_cloud_oauth,
            commands::rename_account,
            commands::delete_account,
            commands::list_directory,
            commands::upload_authorization_state,
            commands::list_downloads,
            commands::enqueue_rclone_downloads,
            commands::enqueue_uploads,
            commands::pause_download,
            commands::resume_download,
            commands::pause_all_downloads,
            commands::resume_all_downloads,
            commands::cancel_download,
            commands::cancel_all_downloads,
            commands::retry_download,
            commands::redownload,
            commands::verify_replace_download_link,
            commands::commit_replace_download_link,
            commands::restart_download_with_new_link,
            commands::cancel_replace_download_link,
            commands::open_browser_for_replace_link,
            commands::remove_download,
            commands::clear_download_history,
            commands::clear_attention_downloads,
            commands::stop_seeding,
            commands::extract_clipboard_link,
            commands::resolve_any_link,
            commands::enqueue_http_download,
            commands::enqueue_media_downloads,
            commands::inspect_torrent_file,
            commands::resolve_magnet_metadata,
            commands::enqueue_torrent_download,
            commands::create_torrent_share,
            commands::test_p2p_connectivity,
            commands::clear_torrent_metadata_cache,
            commands::preview_open,
            commands::preview_cancel,
            commands::preview_prefetch,
            commands::preview_cache_stats,
            commands::preview_cache_clear,
            commands::archive_open,
            commands::archive_cancel_open,
            commands::archive_list_dir,
            commands::archive_search,
            commands::archive_selection_summary,
            commands::archive_redecode_encoding,
            commands::archive_close,
            commands::archive_cache_stats,
            commands::archive_cache_clear,
            commands::archive_check_conflicts,
            commands::archive_extract,
            commands::import_media_cookies,
            commands::list_media_cookie_families,
            commands::delete_media_cookies,
            commands::p2p_prepare_send,
            commands::p2p_read_chunk,
            commands::p2p_read_image_for_thumbnail,
            commands::p2p_file_sha256,
            commands::p2p_close_send,
            commands::p2p_begin_receive,
            commands::p2p_write_chunk,
            commands::p2p_finish_file,
            commands::p2p_finalize_receive,
            commands::p2p_abort_receive,
            commands::p2p_update_receive_progress,
            commands::p2p_load_resume_state,
            commands::p2p_save_resume_state,
            commands::p2p_clear_resume_state,
            commands::p2p_begin_resume_receive,
            commands::p2p_tail_hash,
            commands::p2p_truncate_receive_file,
            commands::p2p_pause_receive_for_resume,
            commands::p2p_verify_sender_tail_hash,
            commands::open_browser_download,
            commands::take_pending_open_target,
            commands::get_torrent_association_status,
            commands::register_torrent_association,
            commands::check_ytdlp_update,
            commands::check_component_updates,
            commands::update_component,
            commands::update_all_components,
            commands::hide_to_tray,
            commands::quit_app,
            commands::update_tray_labels,
            #[cfg(debug_assertions)]
            spaces_commands::spaces_host_describe,
            #[cfg(debug_assertions)]
            spaces_commands::spaces_host_register,
            #[cfg(debug_assertions)]
            spaces_commands::spaces_host_proof,
            #[cfg(debug_assertions)]
            spaces_commands::spaces_host_admit,
            #[cfg(debug_assertions)]
            spaces_commands::spaces_host_disconnect,
            #[cfg(debug_assertions)]
            spaces_commands::spaces_host_catalog,
            #[cfg(debug_assertions)]
            spaces_commands::spaces_host_cursor_participants,
            #[cfg(debug_assertions)]
            spaces_commands::spaces_host_drag_target,
            #[cfg(debug_assertions)]
            spaces_commands::spaces_host_drag_operation_targets,
            #[cfg(debug_assertions)]
            spaces_commands::spaces_host_session_active,
            #[cfg(debug_assertions)]
            spaces_commands::spaces_host_organizer_drag_target,
            #[cfg(debug_assertions)]
            spaces_commands::spaces_host_organizer_drag_commit,
            #[cfg(debug_assertions)]
            spaces_commands::spaces_host_change,
            #[cfg(debug_assertions)]
            spaces_commands::spaces_host_move,
            #[cfg(debug_assertions)]
            spaces_commands::spaces_host_zone,
            #[cfg(debug_assertions)]
            spaces_commands::spaces_local_device_identity,
            #[cfg(debug_assertions)]
            spaces_commands::spaces_guest_session_begin,
            #[cfg(debug_assertions)]
            spaces_commands::spaces_guest_sign_join,
            #[cfg(debug_assertions)]
            spaces_commands::spaces_guest_confirm_admission,
            #[cfg(debug_assertions)]
            spaces_commands::spaces_guest_sign_answer,
            #[cfg(debug_assertions)]
            spaces_commands::spaces_guest_sign_move,
            #[cfg(debug_assertions)]
            spaces_commands::spaces_guest_sign_zone_command,
            #[cfg(debug_assertions)]
            spaces_commands::spaces_guest_bind_file_status_session,
            #[cfg(debug_assertions)]
            spaces_commands::spaces_guest_session_end,
            #[cfg(debug_assertions)]
            spaces_commands::spaces_guest_binding_fingerprints,
            #[cfg(debug_assertions)]
            spaces_commands::spaces_guest_verify_owned_files,
            #[cfg(debug_assertions)]
            spaces_commands::direct::spaces_host_direct_owner,
            #[cfg(debug_assertions)]
            spaces_commands::direct::spaces_host_issue_direct_grant,
            #[cfg(debug_assertions)]
            spaces_commands::direct::spaces_direct_sign,
            #[cfg(debug_assertions)]
            spaces_commands::direct::spaces_direct_redeem,
            #[cfg(debug_assertions)]
            spaces_commands::direct::spaces_direct_read_chunk,
            #[cfg(debug_assertions)]
            spaces_commands::spaces_host_file_status_open,
            #[cfg(debug_assertions)]
            spaces_commands::spaces_host_file_status_close,
            #[cfg(debug_assertions)]
            spaces_commands::spaces_host_file_status_sync_catalog,
            #[cfg(debug_assertions)]
            spaces_commands::spaces_host_file_status_subscribe,
            #[cfg(debug_assertions)]
            spaces_commands::spaces_host_file_status_disconnect_peer,
            #[cfg(debug_assertions)]
            spaces_commands::spaces_host_file_status_report,
            #[cfg(debug_assertions)]
            spaces_commands::spaces_host_file_status_invalidate,
            #[cfg(debug_assertions)]
            spaces_commands::spaces_host_file_status_invalidate_organizer,
            #[cfg(debug_assertions)]
            spaces_commands::spaces_host_file_status_reverify_organizer_begin,
            #[cfg(debug_assertions)]
            spaces_commands::spaces_host_file_status_reverify_organizer_run,
            #[cfg(debug_assertions)]
            spaces_commands::spaces_list,
            #[cfg(debug_assertions)]
            spaces_commands::spaces_create,
            #[cfg(debug_assertions)]
            spaces_commands::spaces_get_detail,
            #[cfg(debug_assertions)]
            spaces_commands::spaces_publish_paths,
            #[cfg(debug_assertions)]
            spaces_commands::spaces_relink_item,
            #[cfg(debug_assertions)]
            spaces_commands::spaces_unpublish_item,
            #[cfg(debug_assertions)]
            spaces_commands::spaces_rotate_invite,
            #[cfg(debug_assertions)]
            spaces_commands::spaces_set_view_mode,
            #[cfg(debug_assertions)]
            spaces_commands::spaces_set_manual_approval,
            #[cfg(debug_assertions)]
            spaces_commands::spaces_parse_invite_link,
            #[cfg(debug_assertions)]
            spaces_commands::spaces_create_note,
            #[cfg(debug_assertions)]
            spaces_commands::spaces_update_note,
            #[cfg(debug_assertions)]
            spaces_commands::spaces_create_link,
            #[cfg(debug_assertions)]
            spaces_commands::spaces_move_board_item,
            #[cfg(debug_assertions)]
            spaces_commands::spaces_get_item_thumbnail,
            #[cfg(debug_assertions)]
            spaces_commands::spaces_approve_member,
            #[cfg(debug_assertions)]
            spaces_commands::spaces_revoke_member,
            #[cfg(debug_assertions)]
            spaces_commands::spaces_change_member_role,
            #[cfg(debug_assertions)]
            spaces_commands::spaces_pause_space,
            #[cfg(debug_assertions)]
            spaces_commands::spaces_reopen_space,
            #[cfg(debug_assertions)]
            spaces_commands::spaces_save_space,
            #[cfg(debug_assertions)]
            spaces_commands::spaces_close_space,
            #[cfg(debug_assertions)]
            spaces_commands::spaces_leave_space
        ])
        .build(tauri::generate_context!())
        .expect("error while building DownDone");
    app.run(|app_handle, event| match event {
        tauri::RunEvent::ExitRequested { code, api, .. } => {
            if code.is_none() {
                if let Some(state) = app_handle.try_state::<Arc<state::AppState>>() {
                    if !state.force_quit.load(Ordering::SeqCst) {
                        api.prevent_exit();
                        return;
                    }
                }
            }
            if let Some(state) = app_handle.try_state::<Arc<state::AppState>>() {
                shutdown_app_for_termination(state.inner());
            }
        }
        tauri::RunEvent::Exit => {
            if let Some(state) = app_handle.try_state::<Arc<state::AppState>>() {
                shutdown_app_for_termination(state.inner());
            }
        }
        _ => {}
    });
}

#[cfg(test)]
mod tests {
    use super::dto::{
        AccountDto, CreatedTorrentShareDto, DownloadJobDto, OAuthPendingResultDto,
        P2pReceiveStartedDto, PendingOpenTargetDto, ResolvedAnyLinkDto,
        TorrentAssociationStatusDto, YtdlpUpdateInfoDto,
    };
    use downdone_core::models::download_job::TorrentPrivacyModes;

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
            upload_authorization: "available".into(),
        };
        let job = DownloadJobDto {
            id: "job".into(),
            name: "file".into(),
            source: None,
            account_id: "account".into(),
            account_display_name: "Drive".into(),
            engine_kind: "rclone".into(),
            direction: "download".into(),
            is_upload: false,
            upload_needs_reconnect: false,
            is_directory: false,
            destination_volume_label: Some("Disk".into()),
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
            can_replace_link: false,
            provider_label: Some("BitTorrent".into()),
            torrent_peers: Some(5),
            torrent_seeders: Some(2),
            torrent_privacy: Some(TorrentPrivacyModes {
                require_encryption: true,
                anonymous_mode: false,
            }),
            upload_speed_bytes_per_sec: Some(128.0),
            share_ratio: Some(0.5),
            is_seeding: false,
            can_stop_seeding: false,
            thumbnail_url: None,
            archive_extracted_files: None,
            archive_total_files: None,
            archive_uncompressed_written: None,
            archive_uncompressed_total: None,
            archive_current_entry: None,
            archive_entry_paths: None,
        };
        let pending = OAuthPendingResultDto {
            session_id: "session".into(),
            provider: "google-drive".into(),
            suggested_display_name: "Drive".into(),
            drive_info_summary: None,
        };
        let resolved = ResolvedAnyLinkDto::DirectHttp {
            original_url: "https://example.com/a.zip".into(),
            direct_url: "https://cdn.example.com/a.zip".into(),
            provider_id: "http".into(),
            provider_name: "Direct HTTP".into(),
            file_name: "a.zip".into(),
            size_bytes: Some(1024),
            supports_resume: true,
            warning: None,
        };
        let share = CreatedTorrentShareDto {
            torrent_path: "/tmp/a.torrent".into(),
            info_hash: "a".repeat(40),
            magnet_uri: "magnet:?xt=urn:btih:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa".into(),
            name: "a.zip".into(),
            total_size_bytes: 1024,
            file_count: 1,
            job_id: "job-1".into(),
        };
        let p2p_started = P2pReceiveStartedDto {
            receive_id: "recv-1".into(),
            job_id: "job-2".into(),
            staging_dir: "/tmp/.downdone-p2p-1".into(),
        };
        let account = serde_json::to_value(account).unwrap();
        let job = serde_json::to_value(job).unwrap();
        let pending = serde_json::to_value(pending).unwrap();
        let resolved = serde_json::to_value(resolved).unwrap();
        let share = serde_json::to_value(share).unwrap();
        let p2p_started = serde_json::to_value(p2p_started).unwrap();
        assert_eq!(account["displayName"], "Drive");
        assert_eq!(account["remoteName"], "drive");
        assert_eq!(job["accountId"], "account");
        assert_eq!(job["downloadedBytes"], 0);
        assert_eq!(job["providerLabel"], "BitTorrent");
        assert_eq!(job["torrentPeers"], 5);
        assert_eq!(job["torrentPrivacy"]["requireEncryption"], true);
        assert_eq!(job["torrentPrivacy"]["anonymousMode"], false);
        assert_eq!(job["canStopSeeding"], false);
        assert_eq!(pending["sessionId"], "session");
        assert_eq!(resolved["kind"], "directHttp");
        assert_eq!(resolved["originalUrl"], "https://example.com/a.zip");
        assert_eq!(resolved["supportsResume"], true);
        assert_eq!(share["totalSizeBytes"], 1024);
        assert_eq!(p2p_started["receiveId"], "recv-1");
        for value in [account, job, pending] {
            let object = value.as_object().unwrap();
            for key in ["token", "accessToken", "refreshToken", "clientSecret"] {
                assert!(!object.contains_key(key));
            }
        }
    }

    #[test]
    fn pending_open_target_and_ytdlp_update_dtos_serialize_camel_case() {
        let open_target = PendingOpenTargetDto {
            kind: "p2pShare".into(),
            value: "downdone://s/abc#secret".into(),
        };
        let open_json = serde_json::to_value(&open_target).unwrap();
        assert_eq!(open_json["kind"], "p2pShare");
        assert_eq!(open_json["value"], "downdone://s/abc#secret");
        assert_eq!(
            serde_json::from_value::<PendingOpenTargetDto>(open_json).unwrap(),
            open_target
        );

        let update_info = YtdlpUpdateInfoDto {
            installed_version: Some("2025.01.15".into()),
            latest_version: "2025.03.31".into(),
            update_available: true,
        };
        let update_json = serde_json::to_value(&update_info).unwrap();
        assert_eq!(update_json["installedVersion"], "2025.01.15");
        assert_eq!(update_json["latestVersion"], "2025.03.31");
        assert_eq!(update_json["updateAvailable"], true);
        assert_eq!(
            serde_json::from_value::<YtdlpUpdateInfoDto>(update_json).unwrap(),
            update_info
        );

        let assoc = TorrentAssociationStatusDto {
            is_default: false,
            current_prog_id: Some("DownDone.Torrent".into()),
            registered: true,
            supported: true,
        };
        let assoc_json = serde_json::to_value(&assoc).unwrap();
        assert_eq!(assoc_json["isDefault"], false);
        assert_eq!(assoc_json["currentProgId"], "DownDone.Torrent");
        assert_eq!(assoc_json["registered"], true);
        assert_eq!(assoc_json["supported"], true);
    }
}
