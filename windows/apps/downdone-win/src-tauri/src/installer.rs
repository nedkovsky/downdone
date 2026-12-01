use crate::state::AppState;
use downdone_core::dependencies::{
    first_semantic_version, inspect_pe_file, DownloadedComponentRecord, DownloadedComponentStore,
    PeArch,
};
use serde::Serialize;
use sha2::{Digest, Sha256};
use std::{
    fs,
    io::{Cursor, Read},
    path::{Component, Path, PathBuf},
    time::Duration,
};
use tauri::{AppHandle, Emitter};

#[derive(Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ComponentDownloadProgressDto {
    pub id: String,
    pub stage: String,
    pub downloaded_bytes: u64,
    pub total_bytes: Option<u64>,
    pub message: Option<String>,
}
fn progress(
    app: &AppHandle,
    id: &str,
    stage: &str,
    downloaded: u64,
    total: Option<u64>,
    message: Option<String>,
) {
    let _ = app.emit(
        "components:progress",
        ComponentDownloadProgressDto {
            id: id.into(),
            stage: stage.into(),
            downloaded_bytes: downloaded,
            total_bytes: total,
            message,
        },
    );
}
fn allowed(url: &reqwest::Url) -> bool {
    url.scheme() == "https"
        && matches!(
            url.host_str(),
            Some(
                "downloads.rclone.org"
                    | "github.com"
                    | "objects.githubusercontent.com"
                    | "release-assets.githubusercontent.com"
                    | "api.github.com"
            )
        )
        && url.username().is_empty()
        && url.password().is_none()
        && url.port().is_none_or(|p| p == 443)
}
fn client() -> Result<reqwest::Client, String> {
    reqwest::Client::builder()
        .user_agent("DownDone-component-installer")
        .timeout(Duration::from_secs(600))
        .redirect(reqwest::redirect::Policy::custom(|attempt| {
            if attempt.previous().len() >= 10 || !allowed(attempt.url()) {
                attempt.error("Untrusted redirect")
            } else {
                attempt.follow()
            }
        }))
        .build()
        .map_err(|e| e.to_string())
}
async fn fetch(
    client: &reqwest::Client,
    app: &AppHandle,
    id: &str,
    url: &str,
    cap: u64,
) -> Result<Vec<u8>, String> {
    let parsed = reqwest::Url::parse(url).map_err(|e| e.to_string())?;
    if !allowed(&parsed) {
        return Err("Untrusted download URL".into());
    }
    let mut response = client
        .get(parsed)
        .send()
        .await
        .map_err(|e| e.to_string())?
        .error_for_status()
        .map_err(|e| e.to_string())?;
    let total = response.content_length();
    if total.is_some_and(|n| n > cap) {
        return Err("Download exceeds size limit".into());
    }
    let mut data = Vec::new();
    while let Some(chunk) = response.chunk().await.map_err(|e| e.to_string())? {
        if data.len() as u64 + chunk.len() as u64 > cap {
            return Err("Download exceeds size limit".into());
        }
        data.extend_from_slice(&chunk);
        progress(app, id, "downloading", data.len() as u64, total, None);
    }
    Ok(data)
}
fn checksum(contents: &str, filename: &str) -> Option<String> {
    contents.lines().find_map(|line| {
        let mut parts = line.split_whitespace();
        let hash = parts.next()?;
        let name = parts
            .next()?
            .trim_start_matches('*')
            .trim_start_matches("./");
        (name == filename && hash.len() == 64 && hash.bytes().all(|b| b.is_ascii_hexdigit()))
            .then(|| hash.to_ascii_lowercase())
    })
}
fn extract(data: &[u8], names: &[&str], cap: u64) -> Result<Vec<Vec<u8>>, String> {
    let mut zip = zip::ZipArchive::new(Cursor::new(data)).map_err(|e| e.to_string())?;
    let mut result: Vec<Option<Vec<u8>>> = vec![None; names.len()];
    for i in 0..zip.len() {
        let mut entry = zip.by_index(i).map_err(|e| e.to_string())?;
        let raw = entry.name();
        if raw.contains('\\')
            || raw.starts_with('/')
            || raw.split('/').any(|p| p == ".." || p.contains(':'))
            || Path::new(raw)
                .components()
                .any(|c| !matches!(c, Component::Normal(_) | Component::CurDir))
            || entry.unix_mode().is_some_and(|m| m & 0o170000 == 0o120000)
        {
            return Err("Unsafe archive entry".into());
        }
        if let Some(index) = names
            .iter()
            .position(|n| raw.rsplit('/').next() == Some(*n))
        {
            if result[index].is_some() || entry.is_dir() || entry.size() > cap {
                return Err("Invalid archive executable".into());
            }
            let mut bytes = Vec::new();
            entry
                .by_ref()
                .take(cap + 1)
                .read_to_end(&mut bytes)
                .map_err(|e| e.to_string())?;
            if bytes.len() as u64 > cap {
                return Err("Executable exceeds size limit".into());
            }
            result[index] = Some(bytes);
        }
    }
    result
        .into_iter()
        .map(|v| v.ok_or_else(|| "Executable missing from archive".to_string()))
        .collect()
}
struct Staging(PathBuf);
impl Drop for Staging {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

pub async fn download(app: &AppHandle, state: &AppState, id: &str) -> Result<(), String> {
    static INSTALL_LOCK: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());
    let _guard = INSTALL_LOCK.lock().await;
    let result = download_inner(app, state, id).await;
    if let Err(e) = &result {
        progress(app, id, "error", 0, None, Some(e.clone()));
    }
    result
}
async fn download_inner(app: &AppHandle, state: &AppState, id: &str) -> Result<(), String> {
    let client = client()?;
    let (mut url, sums, archive, ids, cap) = match id {
        "rclone" => ("https://downloads.rclone.org/v1.76.0/rclone-v1.76.0-windows-amd64.zip".to_string(), Some("https://downloads.rclone.org/v1.76.0/SHA256SUMS"), true, vec!["rclone"], 96 << 20),
        "aria2" => ("https://github.com/aria2/aria2/releases/download/release-1.37.0/aria2-1.37.0-win-64bit-build1.zip".into(), None, true, vec!["aria2"], 96 << 20),
        "yt-dlp" => ("https://github.com/yt-dlp/yt-dlp/releases/latest/download/yt-dlp.exe".into(), Some("https://github.com/yt-dlp/yt-dlp/releases/latest/download/SHA2-256SUMS"), false, vec!["yt-dlp"], 96 << 20),
        "ffmpeg" | "ffprobe" => ("https://github.com/BtbN/FFmpeg-Builds/releases/download/latest/ffmpeg-master-latest-win64-gpl.zip".into(), Some("https://github.com/BtbN/FFmpeg-Builds/releases/download/latest/checksums.sha256"), true, vec!["ffmpeg", "ffprobe"], 250 << 20),
        "quickjs" => ("https://api.github.com/repos/quickjs-ng/quickjs/releases/latest".into(), None, false, vec!["quickjs"], 96 << 20),
        _ => return Err("Unknown component".into()),
    };
    if id == "quickjs" {
        let json = fetch(&client, app, id, &url, 2 << 20).await?;
        let value: serde_json::Value = serde_json::from_slice(&json).map_err(|e| e.to_string())?;
        url = value["assets"]
            .as_array()
            .and_then(|a| {
                a.iter().find(|v| {
                    matches!(
                        v["name"].as_str(),
                        Some("qjs-windows-x86_64.exe" | "qjs-win-x86_64.exe")
                    )
                })
            })
            .and_then(|v| v["browser_download_url"].as_str())
            .ok_or("QuickJS Windows asset not found")?
            .into();
    }
    let data = fetch(&client, app, id, &url, cap).await?;
    progress(
        app,
        id,
        "verifying",
        data.len() as u64,
        Some(data.len() as u64),
        None,
    );
    if let Some(sums) = sums {
        let content = fetch(&client, app, id, sums, 8 << 20).await?;
        let name = url.rsplit('/').next().ok_or("Invalid URL")?;
        let expected = checksum(
            std::str::from_utf8(&content).map_err(|e| e.to_string())?,
            name,
        )
        .ok_or("Checksum missing")?;
        if format!("{:x}", Sha256::digest(&data)) != expected {
            return Err("Download checksum mismatch".into());
        }
    }
    let descriptors: Vec<_> = ids
        .iter()
        .map(|id| {
            state
                .dependencies
                .descriptors
                .iter()
                .find(|d| &d.id == id)
                .ok_or("Component descriptor missing")
        })
        .collect::<Result<_, _>>()?;
    let names: Vec<_> = descriptors
        .iter()
        .map(|d| d.executable_name.as_str())
        .collect();
    progress(app, id, "extracting", 0, None, None);
    let binaries = if archive {
        extract(&data, &names, cap)?
    } else {
        vec![data]
    };
    let root = state
        .dependencies
        .components_dir
        .as_ref()
        .ok_or("Component directory unavailable")?;
    fs::create_dir_all(root).map_err(|e| e.to_string())?;
    if !fs::symlink_metadata(root)
        .map_err(|e| e.to_string())?
        .file_type()
        .is_dir()
    {
        return Err("Unsafe components directory".into());
    }
    let staging = Staging(root.join(format!(".staging-{}", uuid::Uuid::new_v4())));
    fs::create_dir(&staging.0).map_err(|e| e.to_string())?;
    let mut installs = Vec::new();
    for (desc, bytes) in descriptors.iter().zip(binaries) {
        let path = staging.0.join(&desc.executable_name);
        fs::write(&path, &bytes).map_err(|e| e.to_string())?;
        if !inspect_pe_file(&path)
            .map_err(|e| e.to_string())?
            .contains(&PeArch::X86_64)
        {
            return Err("Executable is not x86_64 PE".into());
        }
        let output = state
            .runner
            .run(
                &path,
                &desc.version_args,
                Duration::from_secs(15),
                None,
                None,
            )
            .await
            .map_err(|e| e.to_string())?;
        let text = format!(
            "{}\n{}",
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr)
        );
        if output.timed_out
            || output.exit_code != 0
            || (!desc.version_output_needle.is_empty()
                && !text
                    .to_lowercase()
                    .contains(&desc.version_output_needle.to_lowercase()))
        {
            return Err("Version probe failed".into());
        }
        let version = first_semantic_version(&text).unwrap_or_else(|| "unknown".into());
        if desc.version_output_needle.is_empty() && version == "unknown" {
            return Err("Version probe failed".into());
        }
        let hash = format!("{:x}", Sha256::digest(&bytes));
        installs.push((
            desc,
            path,
            DownloadedComponentRecord {
                version,
                sha256: hash,
                executable_name: desc.executable_name.clone(),
                installed_at: chrono::Utc::now().to_rfc3339(),
            },
        ));
    }
    for (desc, path, record) in installs {
        let target = root.join(&desc.id).join(&record.sha256);
        let component_dir = root.join(&desc.id);
        fs::create_dir_all(&component_dir).map_err(|e| e.to_string())?;
        if !fs::symlink_metadata(&component_dir)
            .map_err(|e| e.to_string())?
            .file_type()
            .is_dir()
        {
            return Err("Unsafe component directory".into());
        }
        fs::create_dir_all(&target).map_err(|e| e.to_string())?;
        if !fs::symlink_metadata(&component_dir)
            .map_err(|e| e.to_string())?
            .file_type()
            .is_dir()
            || !fs::symlink_metadata(&target)
                .map_err(|e| e.to_string())?
                .file_type()
                .is_dir()
        {
            return Err("Unsafe component directory".into());
        }
        let binary = target.join(&desc.executable_name);
        let existing_valid = fs::symlink_metadata(&binary).is_ok_and(|m| m.file_type().is_file())
            && fs::read(&binary)
                .is_ok_and(|b| format!("{:x}", Sha256::digest(&b)) == record.sha256);
        if !existing_valid {
            fs::rename(path, binary).map_err(|e| e.to_string())?;
        }
        DownloadedComponentStore::new(root.clone())
            .write(&desc.id, &record)
            .map_err(|e| e.to_string())?;
        progress(app, &desc.id, "done", 0, None, None);
    }
    Ok(())
}
pub fn remove_downloaded(state: &AppState, id: &str) -> Result<(), String> {
    if !state.dependencies.component_ids().iter().any(|i| i == id) {
        return Err("Unknown component".into());
    }
    DownloadedComponentStore::new(
        state
            .dependencies
            .components_dir
            .clone()
            .ok_or("Component directory unavailable")?,
    )
    .remove(id)
    .map_err(|e| e.to_string())
}

pub async fn check_ytdlp_latest_version() -> Result<String, String> {
    let client = client()?;
    let url = "https://api.github.com/repos/yt-dlp/yt-dlp/releases/latest";
    let parsed = reqwest::Url::parse(url).map_err(|e| e.to_string())?;
    if !allowed(&parsed) {
        return Err("Untrusted update check URL".into());
    }
    let mut response = client
        .get(parsed)
        .header(reqwest::header::ACCEPT, "application/vnd.github+json")
        .timeout(Duration::from_secs(15))
        .send()
        .await
        .map_err(|e| e.to_string())?
        .error_for_status()
        .map_err(|e| e.to_string())?;
    let cap: u64 = 2 << 20;
    if response.content_length().is_some_and(|n| n > cap) {
        return Err("Release metadata exceeds size limit".into());
    }
    let mut data = Vec::new();
    while let Some(chunk) = response.chunk().await.map_err(|e| e.to_string())? {
        if data.len() as u64 + chunk.len() as u64 > cap {
            return Err("Release metadata exceeds size limit".into());
        }
        data.extend_from_slice(&chunk);
    }
    let value: serde_json::Value = serde_json::from_slice(&data).map_err(|e| e.to_string())?;
    let tag = value["tag_name"]
        .as_str()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| "Latest yt-dlp release tag missing".to_string())?;
    Ok(tag.to_string())
}

pub fn is_newer_ytdlp_version(installed: &str, latest: &str) -> bool {
    let norm = |s: &str| {
        s.trim()
            .trim_start_matches(['v', 'V'])
            .trim()
            .to_ascii_lowercase()
    };
    let inst = norm(installed);
    let lat = norm(latest);
    if inst.is_empty() || lat.is_empty() || inst == lat {
        return false;
    }
    let parse_parts = |s: &str| -> Option<Vec<u64>> {
        s.split('.').map(|p| p.parse::<u64>().ok()).collect()
    };
    if let (Some(a), Some(b)) = (parse_parts(&inst), parse_parts(&lat)) {
        let len = a.len().max(b.len());
        for i in 0..len {
            let av = a.get(i).copied().unwrap_or(0);
            let bv = b.get(i).copied().unwrap_or(0);
            if bv != av {
                return bv > av;
            }
        }
        return false;
    }
    inst != lat
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn host_allowlist() {
        assert!(allowed(
            &reqwest::Url::parse("https://github.com/a").unwrap()
        ));
        assert!(!allowed(
            &reqwest::Url::parse("https://github.com.evil.test/a").unwrap()
        ));
        assert!(!allowed(
            &reqwest::Url::parse("http://github.com/a").unwrap()
        ));
    }
    #[test]
    fn parses_checksums() {
        let hash = "a".repeat(64);
        assert_eq!(
            checksum(&format!("{hash} *file.exe\n"), "file.exe"),
            Some(hash)
        );
        assert_eq!(checksum("bad file.exe", "file.exe"), None);
    }
    #[test]
    fn rejects_zip_slip() {
        use std::io::Write;
        let mut writer = zip::ZipWriter::new(Cursor::new(Vec::new()));
        writer
            .start_file("../evil.exe", zip::write::SimpleFileOptions::default())
            .unwrap();
        writer.write_all(b"x").unwrap();
        let data = writer.finish().unwrap().into_inner();
        assert!(extract(&data, &["evil.exe"], 1024).is_err());
    }
    #[test]
    fn compares_ytdlp_calendar_versions() {
        assert!(is_newer_ytdlp_version("2025.01.15", "2025.03.31"));
        assert!(is_newer_ytdlp_version("2025.03.31", "2025.03.31.1"));
        assert!(!is_newer_ytdlp_version("2025.03.31", "2025.03.31"));
        assert!(!is_newer_ytdlp_version("2025.03.31", "2025.01.15"));
        assert!(!is_newer_ytdlp_version("2025.03.31", "v2025.03.31"));
    }
}
