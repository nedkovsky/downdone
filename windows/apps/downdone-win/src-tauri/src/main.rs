#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

fn main() {
    #[cfg(windows)]
    restore_existing_window();
    // The single-instance plugin still owns argument forwarding and process lifetime.
    downdone_win_lib::run();
}

// Restore before plugin initialization, including when the primary webview
// is still being registered and cannot yet be found by its Tauri label.
#[cfg(windows)]
fn restore_existing_window() {
    use std::os::windows::ffi::OsStringExt;
    use windows_sys::Win32::{
        Foundation::{CloseHandle, BOOL, HWND, LPARAM},
        System::Threading::{
            OpenProcess, QueryFullProcessImageNameW, PROCESS_NAME_WIN32,
            PROCESS_QUERY_LIMITED_INFORMATION,
        },
        UI::WindowsAndMessaging::{
            EnumWindows, GetWindowTextW, GetWindowThreadProcessId, IsIconic, IsWindowVisible,
            SetForegroundWindow, ShowWindowAsync, SW_RESTORE, SW_SHOW,
        },
    };

    unsafe extern "system" fn visit(hwnd: HWND, _: LPARAM) -> BOOL {
        let mut title = [0_u16; 64];
        let n = unsafe { GetWindowTextW(hwnd, title.as_mut_ptr(), title.len() as i32) };
        if n <= 0
            || !title[..n as usize]
                .iter()
                .copied()
                .eq("DownDone".encode_utf16())
        {
            return 1;
        }
        let mut pid = 0;
        unsafe { GetWindowThreadProcessId(hwnd, &mut pid) };
        if pid == 0 || pid == std::process::id() {
            return 1;
        }
        let process = unsafe { OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid) };
        if process.is_null() {
            return 1;
        }
        let mut path = vec![0_u16; 32768];
        let mut size = path.len() as u32;
        let ok = unsafe {
            let ok = QueryFullProcessImageNameW(
                process,
                PROCESS_NAME_WIN32,
                path.as_mut_ptr(),
                &mut size,
            );
            CloseHandle(process);
            ok
        };
        if ok == 0 {
            return 1;
        }
        let other = std::ffi::OsString::from_wide(&path[..size as usize]);
        let Ok(ours) = std::env::current_exe().and_then(std::fs::canonicalize) else {
            return 1;
        };
        if std::fs::canonicalize(other).ok().as_ref() != Some(&ours) {
            return 1;
        }
        // Do not wait synchronously for a window on the primary UI thread.
        unsafe {
            if IsIconic(hwnd) != 0 {
                ShowWindowAsync(hwnd, SW_RESTORE);
            } else if IsWindowVisible(hwnd) == 0 {
                ShowWindowAsync(hwnd, SW_SHOW);
            }
            SetForegroundWindow(hwnd);
        }
        0
    }
    unsafe { EnumWindows(Some(visit), 0) };
}
