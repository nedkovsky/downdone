use downdone_core::local_disks::{self, DirectoryEntry, LocalDisk};
use std::path::Path;
use tauri::{AppHandle, WebviewWindow};
use tauri_plugin_opener::OpenerExt;

fn main_window(window: &WebviewWindow) -> Result<(), String> {
    if window.label() == "main" {
        Ok(())
    } else {
        Err("Unavailable in this window".into())
    }
}

#[tauri::command]
pub async fn list_local_disks(window: WebviewWindow) -> Result<Vec<LocalDisk>, String> {
    main_window(&window)?;
    tokio::task::spawn_blocking(local_disks::mounted_disks)
        .await
        .map_err(|e| e.to_string())?
        .map_err(|e| e.to_string())
}

#[tauri::command]
pub async fn list_local_folder(
    window: WebviewWindow,
    id: String,
    parts: Vec<String>,
) -> Result<Vec<DirectoryEntry>, String> {
    main_window(&window)?;
    tokio::task::spawn_blocking(move || {
        local_disks::list_directory(&local_disks::path_on_disk(&id, &parts)?)
    })
    .await
    .map_err(|e| e.to_string())?
    .map_err(|e| e.to_string())
}

#[tauri::command]
pub async fn local_free_space(window: WebviewWindow, path: String) -> Result<u64, String> {
    main_window(&window)?;
    tokio::task::spawn_blocking(move || local_disks::available_bytes(Path::new(&path)))
        .await
        .map_err(|e| e.to_string())?
        .map_err(|e| e.to_string())
}

#[tauri::command]
pub async fn open_local_item(
    window: WebviewWindow,
    app: AppHandle,
    id: String,
    parts: Vec<String>,
) -> Result<(), String> {
    main_window(&window)?;
    tokio::task::spawn_blocking(move || {
        let path = local_disks::path_on_disk(&id, &parts).map_err(|e| e.to_string())?;
        // Open familiar document and media formats. For other types let the user choose in Explorer.
        let extension = path
            .extension()
            .and_then(|s| s.to_str())
            .unwrap_or("")
            .to_ascii_lowercase();
        if path.is_file()
            && matches!(
                extension.as_str(),
                "jpg"
                    | "jpeg"
                    | "png"
                    | "webp"
                    | "tif"
                    | "tiff"
                    | "gif"
                    | "heic"
                    | "pdf"
                    | "txt"
                    | "mp4"
                    | "mov"
                    | "mkv"
                    | "mp3"
                    | "wav"
                    | "flac"
            )
        {
            app.opener().open_path(path.to_string_lossy(), None::<&str>)
        } else {
            app.opener().reveal_item_in_dir(path)
        }
        .map_err(|e| e.to_string())
    })
    .await
    .map_err(|e| e.to_string())?
}
