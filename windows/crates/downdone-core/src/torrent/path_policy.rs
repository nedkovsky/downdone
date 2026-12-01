//! Cross-platform safe relative path validation for BitTorrent and Internet P2P transfers.

use super::TorrentError;
use std::path::PathBuf;

pub const MAX_PATH_DEPTH: usize = 32;
pub const MAX_TOTAL_PATH_LEN: usize = 240;

const WINDOWS_INVALID_CHARS: &[char] = &['<', '>', ':', '"', '/', '\\', '|', '?', '*'];

/// Validates a sequence of relative path components and returns a safe `PathBuf`.
///
/// Rejects:
/// - empty component list or empty/whitespace-only components
/// - `.` and `..` traversal segments
/// - trailing spaces or dots on components (Windows normalization hazard)
/// - NUL, ASCII control chars (`< 0x20`, `0x7F`), and Unicode BiDi override chars
/// - path separators (`/` or `\`) inside any component
/// - Windows invalid filename characters (`<>:"/\|?*`)
/// - Windows reserved device names (`CON`, `PRN`, `AUX`, `NUL`, `COM1`..`COM9`, `LPT1`..`LPT9`, etc.)
/// - depth > 32 or total `/`-joined byte length > 240
pub fn validate_relative_path(components: &[String]) -> Result<PathBuf, TorrentError> {
    if components.is_empty() {
        return Err(TorrentError::UnsafePath("path is empty".into()));
    }
    if components.len() > MAX_PATH_DEPTH {
        return Err(TorrentError::UnsafePath(format!(
            "path depth {} exceeds maximum {}",
            components.len(),
            MAX_PATH_DEPTH
        )));
    }

    let mut total_len = 0usize;
    let mut path = PathBuf::new();

    for (idx, component) in components.iter().enumerate() {
        validate_component(component)?;
        if idx > 0 {
            total_len += 1; // '/' separator
        }
        total_len += component.len();
        if total_len > MAX_TOTAL_PATH_LEN {
            return Err(TorrentError::UnsafePath(format!(
                "path length {total_len} exceeds maximum {MAX_TOTAL_PATH_LEN}"
            )));
        }
        path.push(component);
    }

    Ok(path)
}

/// Validates a single filename / directory component.
pub fn validate_component(component: &str) -> Result<(), TorrentError> {
    if component.is_empty() || component.trim().is_empty() {
        return Err(TorrentError::UnsafePath("empty path component".into()));
    }
    if component == "." || component == ".." {
        return Err(TorrentError::UnsafePath(format!(
            "traversal component '{component}' is forbidden"
        )));
    }
    if component.ends_with(' ') || component.ends_with('.') {
        return Err(TorrentError::UnsafePath(format!(
            "component '{component}' has a trailing space or dot"
        )));
    }

    for ch in component.chars() {
        if is_forbidden_char(ch) {
            return Err(TorrentError::UnsafePath(format!(
                "component '{component}' contains forbidden character"
            )));
        }
    }

    if is_windows_reserved_name(component) {
        return Err(TorrentError::UnsafePath(format!(
            "component '{component}' is a Windows reserved device name"
        )));
    }

    Ok(())
}

fn is_forbidden_char(ch: char) -> bool {
    let code = ch as u32;
    if code < 0x20 || code == 0x7F {
        return true;
    }
    // Unicode BiDi control characters (Trojan Source / filename spoofing)
    if matches!(
        code,
        0x061C | 0x200E | 0x200F | 0x202A..=0x202E | 0x2066..=0x2069
    ) {
        return true;
    }
    WINDOWS_INVALID_CHARS.contains(&ch)
}

fn is_windows_reserved_name(component: &str) -> bool {
    let stem = component
        .split('.')
        .next()
        .unwrap_or("")
        .trim_end_matches(' ')
        .to_ascii_uppercase();

    if matches!(
        stem.as_str(),
        "CON" | "PRN" | "AUX" | "NUL" | "CONIN$" | "CONOUT$"
    ) {
        return true;
    }

    if let Some(rest) = stem
        .strip_prefix("COM")
        .or_else(|| stem.strip_prefix("LPT"))
    {
        return matches!(
            rest,
            "1" | "2" | "3" | "4" | "5" | "6" | "7" | "8" | "9" | "¹" | "²" | "³"
        );
    }

    false
}
