//! Windows per-user HKCU registry helpers for `.torrent` file association and `downdone://` protocol.

use downdone_core::platform::PlatformError;
use std::path::Path;

/// ProgID registered by DownDone under `HKCU\Software\Classes`.
pub const TORRENT_PROG_ID: &str = "DownDone.Torrent";
/// Custom URL protocol scheme registered by DownDone under `HKCU\Software\Classes`.
pub const PROTOCOL_SCHEME: &str = "downdone";

/// Current `.torrent` file association status for the signed-in Windows user.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TorrentAssociationStatus {
    pub is_default: bool,
    pub current_prog_id: Option<String>,
    pub registered: bool,
}

/// Parses a value from `reg.exe query` stdout (case-insensitive value name).
///
/// Passing an empty `value_name` or `"(Default)"` matches the key's default value entry.
pub fn parse_reg_query_value(stdout: &str, value_name: &str) -> Option<String> {
    let target = value_name.trim();
    let expected_name = if target.is_empty() {
        "(Default)"
    } else {
        target
    };

    for line in stdout.lines() {
        if let Some((name, _reg_type, value)) = split_reg_line(line) {
            if name.eq_ignore_ascii_case(expected_name) && !value.is_empty() {
                return Some(value.to_string());
            }
        }
    }

    None
}

fn split_reg_line(line: &str) -> Option<(&str, &str, &str)> {
    let trimmed = line.trim_start();
    if trimmed.is_empty()
        || trimmed.starts_with("HKEY_")
        || trimmed.starts_with("End of search")
        || trimmed.starts_with("ERROR:")
    {
        return None;
    }

    let bytes = trimmed.as_bytes();
    let len = bytes.len();
    let mut i = 0usize;
    let mut token_index = 0usize;

    while i < len {
        while i < len && bytes[i].is_ascii_whitespace() {
            i += 1;
        }
        if i >= len {
            break;
        }
        let tok_start = i;
        while i < len && !bytes[i].is_ascii_whitespace() {
            i += 1;
        }
        let tok_end = i;
        let token = &trimmed[tok_start..tok_end];

        if token_index > 0 && is_reg_value_type(token) {
            let name = trimmed[..tok_start].trim();
            let value = trimmed[tok_end..].trim();
            return Some((name, token, value));
        }
        token_index += 1;
    }

    None
}

fn is_reg_value_type(token: &str) -> bool {
    matches!(
        token,
        "REG_SZ"
            | "REG_EXPAND_SZ"
            | "REG_MULTI_SZ"
            | "REG_DWORD"
            | "REG_QWORD"
            | "REG_BINARY"
            | "REG_NONE"
    )
}

/// Queries the current `.torrent` association and registration status for the current user.
#[cfg(windows)]
pub fn get_torrent_association_status() -> TorrentAssociationStatus {
    let user_choice = reg_query_value(
        r"HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\FileExts\.torrent\UserChoice",
        Some("ProgId"),
    );
    let current_prog_id = user_choice
        .or_else(|| reg_query_value(r"HKCU\Software\Classes\.torrent", None));
    let registered = reg_query_value(
        r"HKCU\Software\Classes\DownDone.Torrent\shell\open\command",
        None,
    )
    .is_some();
    let is_default = current_prog_id
        .as_deref()
        .is_some_and(|id| id.eq_ignore_ascii_case(TORRENT_PROG_ID));

    TorrentAssociationStatus {
        is_default,
        current_prog_id,
        registered,
    }
}

/// Registers per-user HKCU `.torrent` file association (`DownDone.Torrent`), `downdone://`
/// custom URL protocol, and Windows Default Apps capabilities for `exe_path`.
#[cfg(windows)]
pub fn register_torrent_and_protocol(
    exe_path: &Path,
) -> Result<TorrentAssociationStatus, PlatformError> {
    let exe_str = exe_path
        .to_str()
        .ok_or_else(|| PlatformError::Other("executable path is not valid UTF-8".into()))?;
    if exe_str.is_empty() || exe_str.chars().any(|c| c.is_control() || c == '"') {
        return Err(PlatformError::Other(
            "executable path contains invalid characters".into(),
        ));
    }

    let open_cmd = format!("\"{exe_str}\" \"%1\"");
    let icon_val = format!("\"{exe_str}\",0");

    // 1. `.torrent` ProgID and extension binding
    reg_add(
        r"HKCU\Software\Classes\DownDone.Torrent",
        None,
        "DownDone Torrent File",
    )?;
    reg_add(
        r"HKCU\Software\Classes\DownDone.Torrent\DefaultIcon",
        None,
        &icon_val,
    )?;
    reg_add(
        r"HKCU\Software\Classes\DownDone.Torrent\shell\open\command",
        None,
        &open_cmd,
    )?;
    reg_add(r"HKCU\Software\Classes\.torrent", None, TORRENT_PROG_ID)?;
    reg_add(
        r"HKCU\Software\Classes\.torrent\OpenWithProgids",
        Some(TORRENT_PROG_ID),
        "",
    )?;

    // 2. `downdone://` custom URL protocol handler
    reg_add(
        r"HKCU\Software\Classes\downdone",
        None,
        "URL:DownDone Protocol",
    )?;
    reg_add(r"HKCU\Software\Classes\downdone", Some("URL Protocol"), "")?;
    reg_add(
        r"HKCU\Software\Classes\downdone\DefaultIcon",
        None,
        &icon_val,
    )?;
    reg_add(
        r"HKCU\Software\Classes\downdone\shell\open\command",
        None,
        &open_cmd,
    )?;

    // 3. Windows Default Apps registration capabilities
    reg_add(
        r"HKCU\Software\DownDone\Capabilities",
        Some("ApplicationName"),
        "DownDone",
    )?;
    reg_add(
        r"HKCU\Software\DownDone\Capabilities",
        Some("ApplicationDescription"),
        "DownDone download manager",
    )?;
    reg_add(
        r"HKCU\Software\DownDone\Capabilities\FileAssociations",
        Some(".torrent"),
        TORRENT_PROG_ID,
    )?;
    reg_add(
        r"HKCU\Software\DownDone\Capabilities\URLAssociations",
        Some(PROTOCOL_SCHEME),
        PROTOCOL_SCHEME,
    )?;
    reg_add(
        r"HKCU\Software\RegisteredApplications",
        Some("DownDone"),
        r"Software\DownDone\Capabilities",
    )?;

    Ok(get_torrent_association_status())
}

#[cfg(windows)]
fn run_reg(args: &[&str]) -> Result<std::process::Output, PlatformError> {
    use std::os::windows::process::CommandExt;
    const CREATE_NO_WINDOW: u32 = 0x0800_0000;

    let mut cmd = std::process::Command::new("reg");
    cmd.args(args).creation_flags(CREATE_NO_WINDOW);
    cmd.output().map_err(PlatformError::Io)
}

#[cfg(windows)]
fn reg_query_value(key: &str, value_name: Option<&str>) -> Option<String> {
    let output = match value_name.filter(|n| !n.is_empty()) {
        Some(name) => run_reg(&["query", key, "/v", name]).ok()?,
        None => run_reg(&["query", key, "/ve"]).ok()?,
    };
    if !output.status.success() {
        return None;
    }
    let stdout = String::from_utf8_lossy(&output.stdout);
    parse_reg_query_value(&stdout, value_name.unwrap_or("(Default)"))
}

#[cfg(windows)]
fn reg_add(key: &str, value_name: Option<&str>, data: &str) -> Result<(), PlatformError> {
    let output = match value_name.filter(|n| !n.is_empty()) {
        Some(name) => run_reg(&["add", key, "/v", name, "/t", "REG_SZ", "/d", data, "/f"])?,
        None => run_reg(&["add", key, "/ve", "/t", "REG_SZ", "/d", data, "/f"])?,
    };
    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr);
        return Err(PlatformError::Other(format!(
            "reg add failed for {key}: {}",
            stderr.trim()
        )));
    }
    Ok(())
}

/// Non-Windows fallback returning an unregistered, non-default status.
#[cfg(not(windows))]
pub fn get_torrent_association_status() -> TorrentAssociationStatus {
    TorrentAssociationStatus {
        is_default: false,
        current_prog_id: None,
        registered: false,
    }
}

/// Non-Windows no-op fallback returning the default unregistered status.
#[cfg(not(windows))]
pub fn register_torrent_and_protocol(
    _exe_path: &Path,
) -> Result<TorrentAssociationStatus, PlatformError> {
    Ok(get_torrent_association_status())
}
