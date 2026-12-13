use super::ArchiveError;
use crate::downloads::volume::canonical_destination;
use std::collections::HashSet;
use std::fs;
use std::path::{Path, PathBuf};

pub const MAX_PATH_DEPTH: usize = 32;
pub const MAX_TOTAL_PATH_BYTES: usize = 240;

const WINDOWS_INVALID_CHARS: &[char] = &['<', '>', ':', '"', '/', '\\', '|', '?', '*'];

pub fn validate_relative_path(
    raw_path: &str,
    is_directory: bool,
    is_symlink: bool,
) -> Result<Vec<String>, ArchiveError> {
    if is_symlink {
        return Err(ArchiveError::SymlinkUnsupported(raw_path.to_string()));
    }
    if raw_path.is_empty() || raw_path.contains('\0') {
        return Err(ArchiveError::UnsafePath(raw_path.to_string()));
    }
    if raw_path.starts_with('/') || raw_path.starts_with('\\') {
        return Err(ArchiveError::UnsafePath(raw_path.to_string()));
    }
    let bytes = raw_path.as_bytes();
    if bytes.len() >= 2 && bytes[1] == b':' && bytes[0].is_ascii_alphabetic() {
        return Err(ArchiveError::UnsafePath(raw_path.to_string()));
    }

    let mut normalized = raw_path.replace('\\', "/");
    if is_directory && normalized.ends_with('/') {
        normalized.pop();
    }
    while let Some(stripped) = normalized.strip_prefix("./") {
        normalized = stripped.to_string();
    }

    let components: Vec<String> = normalized.split('/').map(ToOwned::to_owned).collect();
    if components.is_empty() {
        return Err(ArchiveError::UnsafePath(raw_path.to_string()));
    }
    if components.len() > MAX_PATH_DEPTH {
        return Err(ArchiveError::UnsafePath(format!(
            "Path nesting exceeds maximum depth ({MAX_PATH_DEPTH})"
        )));
    }

    let mut total_len = 0usize;
    for (idx, comp) in components.iter().enumerate() {
        validate_component(comp, raw_path)?;
        if idx > 0 {
            total_len += 1;
        }
        total_len += comp.len();
    }
    if total_len > MAX_TOTAL_PATH_BYTES {
        return Err(ArchiveError::UnsafePath(format!(
            "Path length exceeds maximum ({MAX_TOTAL_PATH_BYTES} bytes)"
        )));
    }
    Ok(components)
}

pub fn validate_component(component: &str, raw_path: &str) -> Result<(), ArchiveError> {
    if component.is_empty() || component.trim().is_empty() {
        return Err(ArchiveError::UnsafePath(raw_path.to_string()));
    }
    if component == "." || component == ".." || component.starts_with('~') {
        return Err(ArchiveError::UnsafePath(raw_path.to_string()));
    }
    if component.ends_with(' ') || component.ends_with('.') {
        return Err(ArchiveError::UnsafePath(component.to_string()));
    }
    for ch in component.chars() {
        let code = ch as u32;
        if code < 0x20
            || code == 0x7F
            || matches!(
                code,
                0x061C | 0x200E | 0x200F | 0x202A..=0x202E | 0x2066..=0x2069
            )
            || WINDOWS_INVALID_CHARS.contains(&ch)
        {
            return Err(ArchiveError::UnsafePath(component.to_string()));
        }
    }
    if is_windows_reserved_name(component) {
        return Err(ArchiveError::UnsafePath(component.to_string()));
    }
    Ok(())
}

pub fn is_windows_reserved_name(component: &str) -> bool {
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

pub fn is_reparse_or_symlink(meta: &fs::Metadata) -> bool {
    if meta.file_type().is_symlink() {
        return true;
    }
    #[cfg(windows)]
    {
        use std::os::windows::fs::MetadataExt;
        const FILE_ATTRIBUTE_REPARSE_POINT: u32 = 0x0400;
        if (meta.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT) != 0 {
            return true;
        }
    }
    false
}

pub fn resolve_and_verify_no_symlinks(
    components: &[String],
    destination_root: &Path,
) -> Result<PathBuf, ArchiveError> {
    let canonical_root = canonical_destination(destination_root)
        .map_err(|_| ArchiveError::UnsafePath(destination_root.to_string_lossy().into_owned()))?;
    let mut current = canonical_root.clone();
    for comp in components {
        current.push(comp);
        if let Ok(meta) = fs::symlink_metadata(&current) {
            if is_reparse_or_symlink(&meta) {
                return Err(ArchiveError::SymlinkUnsupported(
                    current.to_string_lossy().into_owned(),
                ));
            }
        }
    }
    if let Some(parent) = current.parent() {
        if let Ok(canonical_parent) = canonical_destination(parent) {
            if !canonical_parent.starts_with(&canonical_root) {
                return Err(ArchiveError::UnsafePath(
                    current.to_string_lossy().into_owned(),
                ));
            }
        }
    }
    Ok(current)
}

pub fn deduplicate_case_insensitive_path(
    components: &[String],
    used_lower_paths: &mut HashSet<String>,
) -> Vec<String> {
    let mut candidate = components.to_vec();
    let key = candidate.join("/").to_ascii_lowercase();
    if used_lower_paths.insert(key) {
        return candidate;
    }
    let last = candidate.pop().unwrap_or_else(|| "file".to_string());
    let (stem, ext) = match last.rsplit_once('.') {
        Some((s, e)) if !s.is_empty() && !e.is_empty() => (s.to_string(), Some(e.to_string())),
        _ => (last, None),
    };
    let mut counter = 2usize;
    loop {
        let renamed = match &ext {
            Some(e) => format!("{stem} ({counter}).{e}"),
            None => format!("{stem} ({counter})"),
        };
        let mut next = candidate.clone();
        next.push(renamed);
        let next_key = next.join("/").to_ascii_lowercase();
        if used_lower_paths.insert(next_key) {
            return next;
        }
        counter += 1;
    }
}
