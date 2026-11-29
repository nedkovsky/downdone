use std::{
    ffi::OsStr,
    path::{Path, PathBuf},
};
use uuid::Uuid;

pub fn to_wide_null(s: &str) -> Vec<u16> {
    s.encode_utf16().chain(std::iter::once(0)).collect()
}

pub fn credential_target_name(account_id: Uuid) -> String {
    format!("DownDone:oauth:{account_id}")
}

pub fn zeroize_bytes(buf: &mut [u8]) {
    for byte in buf {
        // SAFETY: each byte is a valid, uniquely borrowed location. Volatile writes
        // ensure the clearing is observable to the compiler.
        unsafe { std::ptr::write_volatile(byte, 0) };
    }
    std::sync::atomic::compiler_fence(std::sync::atomic::Ordering::SeqCst);
}

pub fn known_windows_candidate_paths(
    executable_name: &str,
    program_files: Option<&Path>,
    program_files_x86: Option<&Path>,
    local_app_data: Option<&Path>,
    user_profile: Option<&Path>,
    program_data: Option<&Path>,
) -> Vec<PathBuf> {
    known_windows_candidate_paths_with_path(
        executable_name,
        program_files,
        program_files_x86,
        local_app_data,
        user_profile,
        program_data,
        None,
    )
}

pub fn known_windows_candidate_paths_with_path(
    executable_name: &str,
    program_files: Option<&Path>,
    program_files_x86: Option<&Path>,
    local_app_data: Option<&Path>,
    user_profile: Option<&Path>,
    program_data: Option<&Path>,
    path_env: Option<&OsStr>,
) -> Vec<PathBuf> {
    let name = executable_name.to_ascii_lowercase();
    let tool = name.strip_suffix(".exe").unwrap_or(&name);
    if !matches!(
        tool,
        "rclone" | "aria2c" | "yt-dlp" | "ffmpeg" | "ffprobe" | "qjs"
    ) {
        return Vec::new();
    }
    let exe = format!("{tool}.exe");
    let mut paths = Vec::new();
    let mut seen = std::collections::HashSet::new();
    let mut add = |path: PathBuf| {
        let key = path
            .components()
            .collect::<PathBuf>()
            .to_string_lossy()
            .to_ascii_lowercase();
        if seen.insert(key) {
            paths.push(path);
        }
    };
    if let Some(path_env) = path_env {
        for directory in std::env::split_paths(path_env).filter(|p| !p.as_os_str().is_empty()) {
            add(directory.join(&exe));
        }
    }
    if let Some(root) = local_app_data {
        add(root
            .join("Microsoft")
            .join("WinGet")
            .join("Links")
            .join(&exe));
    }
    for root in [program_files, program_files_x86].into_iter().flatten() {
        add(root.join(tool).join(&exe));
        add(root.join("DownDone").join("helpers").join(&exe));
        let directory = match tool {
            "ffmpeg" | "ffprobe" => "ffmpeg",
            "aria2c" => "aria2",
            "qjs" => "quickjs",
            other => other,
        };
        add(root.join(directory).join(&exe));
        add(root.join(directory).join("bin").join(&exe));
    }
    if let Some(root) = user_profile {
        add(root.join("scoop").join("shims").join(&exe));
    }
    if let Some(root) = program_data {
        add(root.join("chocolatey").join("bin").join(&exe));
    }
    paths
}
