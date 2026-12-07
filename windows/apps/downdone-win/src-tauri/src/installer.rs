use crate::state::AppState;
use downdone_core::dependencies::{
    first_semantic_version, inspect_pe_file, DownloadedComponentRecord, DownloadedComponentStore,
    PeArch, UserPathStore,
};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    borrow::Cow,
    fs,
    io::{Cursor, Read},
    path::{Component, Path, PathBuf},
    time::Duration,
};
use tauri::{AppHandle, Emitter};

pub mod manifest;
mod ytdlp_signature;

const YTDLP_LATEST_RELEASE: &str = "https://api.github.com/repos/yt-dlp/yt-dlp/releases/latest";
const YTDLP_MINIMUM_VERSION: &str = "2026.11.23";
const COMPONENT_SIZE_LIMIT: u64 = 96 << 20;

struct ReleaseAsset {
    url: Cow<'static, str>,
    sha256: Cow<'static, str>,
    archive_components: &'static [&'static str],
    size_limit: u64,
    ytdlp_version: Option<String>,
    expected_binary_sha256: Option<String>,
}

fn pinned_release(id: &str) -> Option<ReleaseAsset> {
    // Archive digests are copied from the reviewed upstream releases at build time.
    // The older aria2 asset does not publish a digest, so its original ZIP was hashed directly.
    let (url, sha256, archive_components, size_limit): (_, _, &[_], _) = match id {
        "rclone" => (
            "https://downloads.rclone.org/v1.76.0/rclone-v1.76.0-windows-amd64.zip",
            "8b4fd2737ade4e70c057ef4a49deb7cffe94b0fb9d7587c189d149823f21a1dc",
            &["rclone"],
            COMPONENT_SIZE_LIMIT,
        ),
        "aria2" => (
            "https://github.com/aria2/aria2/releases/download/release-1.37.0/aria2-1.37.0-win-64bit-build1.zip",
            "67d015301eef0b612191212d564c5bb0a14b5b9c4796b76454276a4d28d9b288",
            &["aria2"],
            COMPONENT_SIZE_LIMIT,
        ),
        "ffmpeg" | "ffprobe" => (
            "https://github.com/GyanD/codexffmpeg/releases/download/9.1/ffmpeg-9.1-full_build.zip",
            "f9a83be8f97b8989a223a15e4af234accd0842bacf7c126af5a3aae759785e48",
            &["ffmpeg", "ffprobe"],
            270 << 20,
        ),
        "quickjs" => (
            "https://github.com/quickjs-ng/quickjs/releases/download/v0.18.0/qjs-windows-x86_64.exe",
            "ff03398d74ea6e6bd3a8e58058f7003225abcac229d7d57775b7aaae812a49c7",
            &[],
            COMPONENT_SIZE_LIMIT,
        ),
        _ => return None,
    };
    Some(ReleaseAsset {
        url: url.into(),
        sha256: sha256.into(),
        archive_components,
        size_limit,
        ytdlp_version: None,
        expected_binary_sha256: None,
    })
}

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
    url: &str,
    cap: u64,
    component: Option<(&AppHandle, &str)>,
) -> Result<Vec<u8>, String> {
    let parsed = reqwest::Url::parse(url).map_err(|e| e.to_string())?;
    if !allowed(&parsed) {
        return Err("Untrusted download URL".into());
    }
    let mut request = client.get(parsed);
    if component.is_none() {
        request = request.timeout(Duration::from_secs(15));
    }
    let mut response = request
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
        if let Some((app, id)) = component {
            progress(app, id, "downloading", data.len() as u64, total, None);
        }
    }
    Ok(data)
}
fn verify_digest(data: &[u8], expected: &str) -> Result<(), String> {
    if format!("{:x}", Sha256::digest(data)) != expected {
        return Err("Download checksum mismatch".into());
    }
    Ok(())
}
fn extract(data: &[u8], names: &[&str], cap: u64) -> Result<Vec<Vec<u8>>, String> {
    let mut zip = zip::ZipArchive::new(Cursor::new(data)).map_err(|e| e.to_string())?;
    let mut result: Vec<Option<Vec<u8>>> = vec![None; names.len()];
    for i in 0..zip.len() {
        let mut entry = zip.by_index(i).map_err(|e| e.to_string())?;
        let raw = entry.name().map_err(|e| e.to_string())?;
        if raw.contains('\\')
            || raw.starts_with('/')
            || raw.split('/').any(|p| p == ".." || p.contains(':'))
            || Path::new(raw.as_ref())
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
    let root = state
        .dependencies
        .components_dir
        .as_ref()
        .ok_or("Component directory unavailable")?;
    let component_store = DownloadedComponentStore::new(root.clone());
    let release = if id == "yt-dlp" {
        let (version, sha256, base) = latest_ytdlp_release(&client).await?;
        if component_store
            .resolve(id)
            .is_some_and(|(_, installed)| is_newer_ytdlp_version(&version, &installed.version))
        {
            return Err("Refusing to install an older version of yt-dlp".into());
        }
        ReleaseAsset {
            url: format!("{base}/{}", ytdlp_signature::ASSET_NAME).into(),
            sha256: sha256.into(),
            archive_components: &[],
            size_limit: COMPONENT_SIZE_LIMIT,
            ytdlp_version: Some(version),
            expected_binary_sha256: None,
        }
    } else {
        pinned_release(id).ok_or("Unknown component")?
    };
    install_asset(app, state, &client, id, release).await
}

async fn install_asset(
    app: &AppHandle,
    state: &AppState,
    client: &reqwest::Client,
    id: &str,
    release: ReleaseAsset,
) -> Result<(), String> {
    let root = state
        .dependencies
        .components_dir
        .as_ref()
        .ok_or("Component directory unavailable")?;
    let component_store = DownloadedComponentStore::new(root.clone());
    let data = fetch(client, &release.url, release.size_limit, Some((app, id))).await?;
    progress(
        app,
        id,
        "verifying",
        data.len() as u64,
        Some(data.len() as u64),
        None,
    );
    // Verify the complete artifact before parsing ZIP/PE bytes, writing, or probing a binary.
    verify_digest(&data, &release.sha256)?;
    let archive = !release.archive_components.is_empty();
    let ids = if archive {
        release.archive_components
    } else {
        std::slice::from_ref(&id)
    };
    let descriptors: Vec<_> = ids
        .iter()
        .map(|id| {
            state
                .dependencies
                .descriptors
                .iter()
                .find(|d| d.id == *id)
                .ok_or("Component descriptor missing")
        })
        .collect::<Result<_, _>>()?;
    let names: Vec<_> = descriptors
        .iter()
        .map(|d| d.executable_name.as_str())
        .collect();
    progress(app, id, "extracting", 0, None, None);
    let binaries = if archive {
        extract(&data, &names, release.size_limit)?
    } else {
        vec![data]
    };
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
        let arguments = if release.ytdlp_version.is_some() {
            vec![
                "--ignore-config".into(),
                "--no-plugin-dirs".into(),
                "--version".into(),
            ]
        } else {
            desc.version_args.clone()
        };
        let output = state
            .runner
            .run(&path, &arguments, Duration::from_secs(15), None, None)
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
        let version = if let Some(expected) = release.ytdlp_version.as_ref() {
            if String::from_utf8_lossy(&output.stdout).trim() != expected {
                return Err("Verified yt-dlp executable has an unexpected release version".into());
            }
            expected.clone()
        } else {
            first_semantic_version(&text).unwrap_or_else(|| "unknown".into())
        };
        let hash = format!("{:x}", Sha256::digest(&bytes));
        if let Some(expected_bin_sha) = release.expected_binary_sha256.as_deref() {
            if desc.id == id && hash != expected_bin_sha {
                return Err("Extracted component binary SHA-256 mismatch".into());
            }
        }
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
        component_store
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
    let (version, _, _) = latest_ytdlp_release(&client).await?;
    Ok(version)
}

async fn fetch_verified_manifest(
    client: &reqwest::Client,
    minimum_revision: u64,
) -> Result<manifest::ComponentsManifest, String> {
    let (manifest_bytes, sig_bytes) = tokio::try_join!(
        fetch(client, manifest::MANIFEST_URL, manifest::MAX_MANIFEST_BYTES, None),
        fetch(client, manifest::SIGNATURE_URL, manifest::MAX_SIGNATURE_BYTES, None),
    )?;
    let sig_text = std::str::from_utf8(&sig_bytes).map_err(|_| "Invalid signature encoding")?;
    manifest::verify_and_decode(
        &manifest_bytes,
        sig_text,
        manifest::PUBLIC_KEY_B64,
        minimum_revision,
    )
}

fn manifest_archive_components(id: &str, has_member: bool) -> &'static [&'static str] {
    if !has_member {
        return &[];
    }
    match id {
        "rclone" => &["rclone"],
        "aria2" => &["aria2"],
        "ffmpeg" | "ffprobe" => &["ffmpeg", "ffprobe"],
        _ => &[],
    }
}

pub async fn check_component_updates(
    state: &AppState,
    force: bool,
) -> Result<manifest::ComponentUpdatesCheckDto, String> {
    let mut check_state = manifest::ManifestCheckState::load(&state.app_support_dir);
    let now = manifest::now_ms();
    if !force && !check_state.is_due(now) {
        return Ok(manifest::ComponentUpdatesCheckDto {
            checked: false,
            offers: Vec::new(),
            error: None,
        });
    }

    let client = client()?;
    let min_rev = check_state.last_revision.max(1);
    let (manifest_res, ytdlp_res) = tokio::join!(
        fetch_verified_manifest(&client, min_rev),
        latest_ytdlp_release(&client),
    );

    let verified_manifest = manifest_res.ok();
    let official_ytdlp = ytdlp_res.ok().map(|(v, _, _)| v);

    if let Some(m) = verified_manifest.as_ref() {
        check_state.last_revision = check_state.last_revision.max(m.revision);
    }
    if verified_manifest.is_some() || official_ytdlp.is_some() {
        check_state.last_checked_at_ms = now;
        check_state.save(&state.app_support_dir);
    } else {
        return Ok(manifest::ComponentUpdatesCheckDto {
            checked: true,
            offers: Vec::new(),
            error: Some("Could not check for component updates.".into()),
        });
    }

    let statuses = state.dependencies.validate_all().await;
    let mut offers: Vec<manifest::ComponentUpdateOfferDto> = Vec::new();

    if let Some(platform) = verified_manifest
        .as_ref()
        .and_then(|m| m.platforms.get(manifest::PLATFORM_KEY))
    {
        for status in &statuses {
            if state.user_paths.get(&status.id).is_some() {
                continue;
            }
            let Some(entry) = platform.get(&status.id) else {
                continue;
            };
            let current = status.version.as_deref().unwrap_or("");
            if !current.is_empty() && manifest::is_newer_version(current, &entry.version) {
                offers.push(manifest::ComponentUpdateOfferDto {
                    id: status.id.clone(),
                    current_version: status.version.clone(),
                    available_version: entry.version.clone(),
                    source: "manifest".into(),
                });
            }
        }
    }

    if let Some(latest_ytdlp) = official_ytdlp {
        if state.user_paths.get("yt-dlp").is_none() {
            if let Some(status) = statuses.iter().find(|s| s.id == "yt-dlp") {
                let installed = status.version.as_deref().unwrap_or("");
                let existing_pos = offers.iter().position(|o| o.id == "yt-dlp");
                let baseline = existing_pos
                    .map(|idx| offers[idx].available_version.as_str())
                    .unwrap_or(installed);
                if !installed.is_empty() && manifest::is_newer_version(baseline, &latest_ytdlp) {
                    let offer = manifest::ComponentUpdateOfferDto {
                        id: "yt-dlp".into(),
                        current_version: status.version.clone(),
                        available_version: latest_ytdlp,
                        source: "ytdlp_official".into(),
                    };
                    if let Some(idx) = existing_pos {
                        offers[idx] = offer;
                    } else {
                        offers.push(offer);
                    }
                }
            }
        }
    }

    Ok(manifest::ComponentUpdatesCheckDto {
        checked: true,
        offers,
        error: None,
    })
}

pub async fn update_component(
    app: &AppHandle,
    state: &AppState,
    id: &str,
) -> Result<(), String> {
    if !state.dependencies.component_ids().iter().any(|c| c == id) {
        return Err("Unknown component".into());
    }
    if id == "yt-dlp" {
        return download(app, state, "yt-dlp").await;
    }

    static UPDATE_LOCK: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());
    let _guard = UPDATE_LOCK.lock().await;

    let result = async {
        let client = client()?;
        let mut check_state = manifest::ManifestCheckState::load(&state.app_support_dir);
        let verified = fetch_verified_manifest(&client, check_state.last_revision.max(1)).await?;
        check_state.last_revision = check_state.last_revision.max(verified.revision);
        check_state.last_checked_at_ms = manifest::now_ms();
        check_state.save(&state.app_support_dir);

        let entry = verified
            .platforms
            .get(manifest::PLATFORM_KEY)
            .and_then(|p| p.get(id))
            .ok_or("Component not found in signed manifest")?;
        manifest::validate_entry(entry)?;

        let status = state.dependencies.validate(id).await;
        if let Some(installed) = status.version.as_deref() {
            if !installed.is_empty() && !manifest::is_newer_version(installed, &entry.version) {
                return Ok(());
            }
        }

        let archive_components = manifest_archive_components(id, entry.archive_member.is_some());
        let release = ReleaseAsset {
            url: Cow::Owned(entry.url.clone()),
            sha256: Cow::Owned(entry.archive_sha256.clone()),
            archive_components,
            size_limit: entry.size_limit,
            ytdlp_version: None,
            expected_binary_sha256: entry.binary_sha256.clone(),
        };
        install_asset(app, state, &client, id, release).await
    }
    .await;

    if let Err(e) = &result {
        progress(app, id, "error", 0, None, Some(e.clone()));
    }
    result
}

fn is_ytdlp_release_tag(tag: &str) -> bool {
    let mut parts = tag.split('.');
    let numeric =
        |part: &str, len| part.len() == len && part.bytes().all(|byte| byte.is_ascii_digit());
    parts.next().is_some_and(|part| numeric(part, 4))
        && parts.next().is_some_and(|part| numeric(part, 2))
        && parts.next().is_some_and(|part| numeric(part, 2))
        && parts
            .next()
            .is_none_or(|part| (1..=3).contains(&part.len()) && numeric(part, part.len()))
        && parts.next().is_none()
}

async fn latest_ytdlp_release(
    client: &reqwest::Client,
) -> Result<(String, String, String), String> {
    #[derive(Deserialize)]
    struct LatestRelease {
        tag_name: String,
        draft: bool,
        prerelease: bool,
    }

    let data = fetch(client, YTDLP_LATEST_RELEASE, 2 << 20, None).await?;
    let LatestRelease {
        tag_name: version,
        draft,
        prerelease,
    } = serde_json::from_slice(&data).map_err(|e| e.to_string())?;
    if draft
        || prerelease
        || !is_ytdlp_release_tag(&version)
        || is_newer_ytdlp_version(&version, YTDLP_MINIMUM_VERSION)
    {
        return Err("No supported stable yt-dlp release was announced".into());
    }

    let base = format!("https://github.com/yt-dlp/yt-dlp/releases/download/{version}");
    let checksums_url = format!("{base}/SHA2-256SUMS");
    let signature_url = format!("{checksums_url}.sig");
    let (checksums, signature) = tokio::try_join!(
        fetch(
            client,
            &checksums_url,
            ytdlp_signature::CHECKSUM_LIMIT,
            None
        ),
        fetch(
            client,
            &signature_url,
            ytdlp_signature::SIGNATURE_LIMIT,
            None
        ),
    )?;
    let sha256 = ytdlp_signature::verified_digest(&checksums, &signature)
        .ok_or("Could not verify yt-dlp publisher signature and asset checksum")?;
    Ok((version, sha256, base))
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
    let parse_parts =
        |s: &str| -> Option<Vec<u64>> { s.split('.').map(|p| p.parse::<u64>().ok()).collect() };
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
    fn checks_digest_for_all_fixed_releases_and_rejects_changed_bytes() {
        for id in ["rclone", "aria2", "ffmpeg", "ffprobe", "quickjs"] {
            let release = pinned_release(id).unwrap();
            assert!(allowed(&reqwest::Url::parse(&release.url).unwrap()));
            assert!(!release.url.contains("/latest/"));
            assert_eq!(release.sha256.len(), 64);
            assert!(release.sha256.bytes().all(|byte| byte.is_ascii_hexdigit()));
            assert!(verify_digest(b"different bytes", &release.sha256).is_err());
        }
        assert!(verify_digest(
            b"approved bytes",
            &format!("{:x}", Sha256::digest(b"approved bytes"))
        )
        .is_ok());
        assert_eq!(
            pinned_release("ffmpeg").unwrap().sha256,
            pinned_release("ffprobe").unwrap().sha256
        );
    }
    #[test]
    fn accepts_only_stable_ytdlp_tag_syntax() {
        assert!(is_ytdlp_release_tag("2026.11.23"));
        assert!(is_ytdlp_release_tag("2026.11.23.1"));
        for unsafe_tag in [
            "latest",
            "2026.11.23-nightly",
            "../2026.11.23",
            "2026.11.23.1.2",
        ] {
            assert!(!is_ytdlp_release_tag(unsafe_tag));
        }
    }
    #[test]
    fn extracts_both_executables_from_a_deflated_archive() {
        use std::io::Write;
        let mut writer = zip::ZipWriter::new(Cursor::new(Vec::new()));
        for name in ["ffmpeg.exe", "ffprobe.exe"] {
            writer
                .start_file(
                    format!("release/bin/{name}"),
                    zip::write::SimpleFileOptions::default()
                        .compression_method(zip::CompressionMethod::Deflated),
                )
                .unwrap();
            writer.write_all(name.as_bytes()).unwrap();
        }
        let archive = writer.finish().unwrap().into_inner();
        assert_eq!(
            extract(&archive, &["ffmpeg.exe", "ffprobe.exe"], 1024).unwrap(),
            [b"ffmpeg.exe".to_vec(), b"ffprobe.exe".to_vec()]
        );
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
