use crate::{
    http::{policy::validate_public_url, resolvers::build_pinned_client},
    media::{
        engine::resolve_destination_path,
        metadata::{MediaMetadata, MediaPlaylistItem},
        platforms::{classify_media_url, is_private_host, is_public_https_url, MediaPlatform},
        MediaError,
    },
    stores::replace_file,
};
use futures_util::StreamExt;
use reqwest::header::{ACCEPT_LANGUAGE, CONTENT_LENGTH, LOCATION};
use reqwest::Method;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::{
    collections::{HashMap, HashSet},
    fs::{self, OpenOptions},
    future::Future,
    io::Write,
    path::{Path, PathBuf},
    time::Duration,
};
use url::Url;
use uuid::Uuid;

/// Maximum accepted HTML response size for public photo post pages (6 MiB).
pub const MAX_PHOTO_HTML_BYTES: usize = 6 * 1024 * 1024;
/// Maximum accepted image file size for public photo downloads (64 MiB).
pub const MAX_PHOTO_IMAGE_BYTES: usize = 64 * 1024 * 1024;
/// Maximum HTTP redirect hops allowed when fetching photo pages or image assets.
pub const MAX_PHOTO_REDIRECTS: usize = 5;
const PHOTO_REQUEST_TIMEOUT: Duration = Duration::from_secs(45);

/// A single photo entry within a public photo post.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PhotoPostItem {
    pub index: usize,
    pub title: String,
    pub image_url: String,
}

/// Parsed public photo post from Instagram, Pinterest, or TikTok.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PhotoPost {
    pub platform: MediaPlatform,
    pub page_url: String,
    pub title: String,
    pub images: Vec<String>,
}

impl PhotoPost {
    /// Returns indexed photo items for this post.
    pub fn items(&self) -> Vec<PhotoPostItem> {
        let count = self.images.len();
        self.images
            .iter()
            .enumerate()
            .map(|(index, image_url)| PhotoPostItem {
                index,
                title: if count <= 1 {
                    self.title.clone()
                } else {
                    format!("{} ({})", self.title, index + 1)
                },
                image_url: image_url.clone(),
            })
            .collect()
    }

    /// Converts this photo post into safe domain `MediaMetadata` so it can be presented
    /// as selectable photo items in the link download UI without persisting CDN URLs as sources.
    pub fn to_media_metadata(&self) -> MediaMetadata {
        let count = self.images.len();
        let photo_items: Vec<MediaPlaylistItem> = self
            .images
            .iter()
            .enumerate()
            .map(|(index, image_url)| MediaPlaylistItem {
                id: format!("photo-{index}"),
                title: if count <= 1 {
                    self.title.clone()
                } else {
                    format!("{} ({})", self.title, index + 1)
                },
                url: self.page_url.clone(),
                duration_seconds: None,
                thumbnail_url: if is_public_https_url(image_url) {
                    Some(image_url.clone())
                } else {
                    None
                },
                photo_index: Some(index),
            })
            .collect();

        MediaMetadata {
            platform: self.platform,
            platform_name: self.platform.display_name().to_string(),
            source_url: self.page_url.clone(),
            title: self.title.clone(),
            author: None,
            duration_seconds: None,
            thumbnail_url: self
                .images
                .first()
                .filter(|u| is_public_https_url(u))
                .cloned(),
            is_live: false,
            is_incomplete_metadata: false,
            video_qualities: Vec::new(),
            available_containers: Vec::new(),
            audio_languages: Vec::new(),
            has_subtitles: false,
            subtitle_languages: Vec::new(),
            playlist_items: photo_items.clone(),
            is_photo_post: true,
            photo_items,
            formats: Vec::new(),
        }
    }
}

/// Checks whether `url` matches a supported public photo post URL pattern:
/// - Pinterest: `/pin/<id>` or host `pin.it`
/// - Instagram: `/p/<id>` or `/<user>/p/<id>`
/// - TikTok: `/<user>/photo/<id>`
pub fn supports_photo_post_url(url: &str) -> Option<MediaPlatform> {
    let matched = classify_media_url(url)?;
    let parsed = Url::parse(&matched.normalized_url).ok()?;
    let host = parsed.host_str()?.to_ascii_lowercase();
    let parts: Vec<&str> = parsed
        .path()
        .split('/')
        .filter(|segment| !segment.is_empty())
        .collect();

    match matched.platform {
        MediaPlatform::Pinterest => {
            let is_pin_path = parts.len() == 2 && parts[0].eq_ignore_ascii_case("pin");
            let is_short_pin = host == "pin.it" && !parts.is_empty();
            if is_pin_path || is_short_pin {
                Some(MediaPlatform::Pinterest)
            } else {
                None
            }
        }
        MediaPlatform::Instagram => {
            if (2..=3).contains(&parts.len()) && parts[parts.len() - 2].eq_ignore_ascii_case("p") {
                Some(MediaPlatform::Instagram)
            } else {
                None
            }
        }
        MediaPlatform::Tiktok => {
            if parts.len() == 3 && parts[1].eq_ignore_ascii_case("photo") {
                Some(MediaPlatform::Tiktok)
            } else {
                None
            }
        }
        _ => None,
    }
}

/// Parses a public photo post HTML document for TikTok, Pinterest, or Instagram.
pub fn parse_photo_post_html(
    html: &str,
    page_url: &str,
    platform: MediaPlatform,
) -> Result<PhotoPost, MediaError> {
    let detected = supports_photo_post_url(page_url).ok_or(MediaError::NoMedia)?;
    if detected != platform {
        return Err(MediaError::NoMedia);
    }

    let matched = classify_media_url(page_url).ok_or(MediaError::UnsupportedPlatform)?;
    let page = Url::parse(&matched.normalized_url)
        .map_err(|e| MediaError::InvalidUrl(e.to_string()))?;

    if platform == MediaPlatform::Tiktok {
        return parse_tiktok_photo_html(html, &page, &matched.normalized_url);
    }

    parse_opengraph_photo_html(html, &page, &matched.normalized_url, platform)
}

fn parse_tiktok_photo_html(
    html: &str,
    page: &Url,
    normalized_page_url: &str,
) -> Result<PhotoPost, MediaError> {
    let expected_id = last_path_segment(page).ok_or(MediaError::NoMedia)?;
    let script_body = extract_script_by_id(html, "__UNIVERSAL_DATA_FOR_REHYDRATION__")
        .ok_or(MediaError::NoMedia)?;

    let root: Value =
        serde_json::from_str(script_body.trim()).map_err(|_| MediaError::NoMedia)?;
    let item = root
        .get("__DEFAULT_SCOPE__")
        .and_then(|v| v.get("webapp.video-detail"))
        .and_then(|v| v.get("itemInfo"))
        .and_then(|v| v.get("itemStruct"))
        .and_then(Value::as_object)
        .ok_or(MediaError::NoMedia)?;

    let item_id = match item.get("id") {
        Some(Value::String(s)) => s.as_str().to_string(),
        Some(Value::Number(n)) => n.to_string(),
        _ => return Err(MediaError::NoMedia),
    };
    if item_id != expected_id {
        return Err(MediaError::NoMedia);
    }

    let entries = item
        .get("imagePost")
        .and_then(|v| v.get("images"))
        .and_then(Value::as_array)
        .ok_or(MediaError::NoMedia)?;

    let mut images = Vec::new();
    let mut seen = HashSet::new();
    for entry in entries {
        let Some(url_list) = entry
            .get("imageURL")
            .and_then(|v| v.get("urlList"))
            .and_then(Value::as_array)
        else {
            continue;
        };
        if let Some(first_public) = url_list
            .iter()
            .filter_map(Value::as_str)
            .map(str::trim)
            .find(|raw| is_public_https_url(raw))
        {
            let owned = first_public.to_string();
            if seen.insert(owned.clone()) {
                images.push(owned);
            }
        }
    }

    if images.is_empty() {
        return Err(MediaError::NoMedia);
    }

    let title = item
        .get("desc")
        .and_then(Value::as_str)
        .map(clean_text)
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| expected_id.to_string());

    Ok(PhotoPost {
        platform: MediaPlatform::Tiktok,
        page_url: normalized_page_url.to_string(),
        title,
        images,
    })
}

fn parse_opengraph_photo_html(
    html: &str,
    page: &Url,
    normalized_page_url: &str,
    platform: MediaPlatform,
) -> Result<PhotoPost, MediaError> {
    let properties = extract_meta_properties(html);

    // Reject video posts (anything exposing `og:video*`).
    if properties.keys().any(|key| key.starts_with("og:video")) {
        return Err(MediaError::NoMedia);
    }

    let types: Vec<String> = properties
        .get("og:type")
        .map(|vals| vals.iter().map(|v| v.trim().to_ascii_lowercase()).collect())
        .unwrap_or_default();

    let typed_photo = types.iter().any(|t| {
        matches!(
            t.as_str(),
            "pinterestapp:pin" | "pinterest:pin" | "instapp:photo" | "instagram:photo"
        )
    });

    let instagram_article_photo = platform == MediaPlatform::Instagram
        && types.iter().any(|t| t == "article")
        && properties
            .get("medium")
            .and_then(|v| v.first())
            .is_some_and(|m| m.trim().eq_ignore_ascii_case("image"))
        && !properties
            .get("twitter:title")
            .and_then(|v| v.first())
            .is_some_and(|t| {
                let lower = t.trim().to_ascii_lowercase();
                lower.ends_with("instagram video") || lower.ends_with("instagram reel")
            });

    if !typed_photo && !instagram_article_photo {
        return Err(MediaError::NoMedia);
    }

    let canonical_raw = properties
        .get("og:url")
        .and_then(|v| v.first())
        .map(|s| s.trim())
        .filter(|s| !s.is_empty())
        .ok_or(MediaError::NoMedia)?;

    if !is_public_https_url(canonical_raw) {
        return Err(MediaError::NoMedia);
    }
    if supports_photo_post_url(canonical_raw) != Some(platform) {
        return Err(MediaError::NoMedia);
    }
    let canonical = Url::parse(canonical_raw).map_err(|_| MediaError::NoMedia)?;

    let is_short_pin = page
        .host_str()
        .is_some_and(|h| h.eq_ignore_ascii_case("pin.it"));
    if !is_short_pin {
        let page_id = post_id(page, platform).ok_or(MediaError::NoMedia)?;
        let canonical_id = post_id(&canonical, platform).ok_or(MediaError::NoMedia)?;
        if page_id != canonical_id {
            return Err(MediaError::NoMedia);
        }
    }

    let mut seen = HashSet::new();
    let mut images = Vec::new();
    if let Some(raw_images) = properties.get("og:image") {
        for raw in raw_images {
            let trimmed = raw.trim();
            if is_public_https_url(trimmed) && seen.insert(trimmed.to_string()) {
                images.push(trimmed.to_string());
            }
        }
    }

    if images.is_empty() {
        return Err(MediaError::NoMedia);
    }

    let title = properties
        .get("og:title")
        .and_then(|v| v.first())
        .map(|s| clean_text(s))
        .filter(|s| !s.is_empty())
        .or_else(|| last_path_segment(&canonical).map(ToOwned::to_owned))
        .unwrap_or_else(|| "photo".to_string());

    Ok(PhotoPost {
        platform,
        page_url: normalized_page_url.to_string(),
        title,
        images,
    })
}

/// Detects the image file extension from raw file header magic bytes.
///
/// Supports JPEG (`jpg`), PNG (`png`), GIF (`gif`), WebP (`webp`), HEIC (`heic`), and AVIF (`avif`).
pub fn detect_image_extension(bytes: &[u8]) -> Option<&'static str> {
    if bytes.len() >= 3 && bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF {
        return Some("jpg");
    }
    if bytes.len() >= 8 && bytes[0..8] == [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] {
        return Some("png");
    }
    if bytes.len() >= 6 && (&bytes[0..6] == b"GIF87a" || &bytes[0..6] == b"GIF89a") {
        return Some("gif");
    }
    if bytes.len() >= 12 && &bytes[0..4] == b"RIFF" && &bytes[8..12] == b"WEBP" {
        return Some("webp");
    }
    if bytes.len() >= 12 && &bytes[4..8] == b"ftyp" {
        let major = &bytes[8..12];
        if matches!(major, b"avif" | b"avis") {
            return Some("avif");
        }
        if matches!(major, b"heic" | b"heix") {
            return Some("heic");
        }
        if matches!(major, b"mif1" | b"msf1") {
            // Inspect compatible brands inside the ftyp box to distinguish AVIF from HEIC.
            let box_size = u32::from_be_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]) as usize;
            let end = if box_size >= 16 {
                box_size.min(bytes.len()).min(128)
            } else {
                bytes.len().min(64)
            };
            let mut offset = 16;
            while offset + 4 <= end {
                let brand = &bytes[offset..offset + 4];
                if matches!(brand, b"avif" | b"avis") {
                    return Some("avif");
                }
                if matches!(brand, b"heic" | b"heix") {
                    return Some("heic");
                }
                offset += 4;
            }
            return Some("heic");
        }
    }
    None
}

/// Fetches and parses a public photo post over HTTPS without cookies.
pub async fn load_photo_post(page_url: &str) -> Result<PhotoPost, MediaError> {
    load_photo_post_with_fetcher(page_url, |url, limit| async move {
        fetch_public_https_bytes(&url, limit).await
    })
    .await
}

/// Downloads a single photo item from a public photo post, re-fetching page HTML fresh
/// so signed CDN URLs are never persisted, validating image magic bytes, and delivering
/// atomically via a `.part` temp file and `stores::replace_file`.
pub async fn download_photo_item(
    page_url: &str,
    index: usize,
    dest_dir: &Path,
    title: &str,
    allow_overwrite: bool,
) -> Result<(PathBuf, u64), MediaError> {
    download_photo_item_with_fetcher(
        page_url,
        index,
        dest_dir,
        title,
        allow_overwrite,
        |url, limit| async move { fetch_public_https_bytes(&url, limit).await },
    )
    .await
}

/// Internal testable version of `load_photo_post` accepting a custom fetcher.
pub async fn load_photo_post_with_fetcher<F, Fut>(
    page_url: &str,
    fetcher: F,
) -> Result<PhotoPost, MediaError>
where
    F: Fn(String, usize) -> Fut,
    Fut: Future<Output = Result<Vec<u8>, MediaError>>,
{
    let platform = supports_photo_post_url(page_url).ok_or(MediaError::NoMedia)?;
    let matched = classify_media_url(page_url).ok_or(MediaError::UnsupportedPlatform)?;
    let bytes = fetcher(matched.normalized_url.clone(), MAX_PHOTO_HTML_BYTES).await?;
    if bytes.is_empty() || bytes.len() > MAX_PHOTO_HTML_BYTES {
        return Err(MediaError::NoMedia);
    }
    let html = String::from_utf8_lossy(&bytes);
    parse_photo_post_html(&html, &matched.normalized_url, platform)
}

/// Internal testable version of `download_photo_item` accepting a custom fetcher.
pub async fn download_photo_item_with_fetcher<F, Fut>(
    page_url: &str,
    index: usize,
    dest_dir: &Path,
    title: &str,
    allow_overwrite: bool,
    fetcher: F,
) -> Result<(PathBuf, u64), MediaError>
where
    F: Fn(String, usize) -> Fut,
    Fut: Future<Output = Result<Vec<u8>, MediaError>>,
{
    let post = load_photo_post_with_fetcher(page_url, &fetcher).await?;
    let image_url = post.images.get(index).ok_or(MediaError::NoMedia)?;
    if !is_public_https_url(image_url) {
        return Err(MediaError::NoMedia);
    }

    let bytes = fetcher(image_url.clone(), MAX_PHOTO_IMAGE_BYTES).await?;
    if bytes.is_empty() || bytes.len() > MAX_PHOTO_IMAGE_BYTES {
        return Err(MediaError::FileVerificationFailed(
            "downloaded photo is empty or exceeds the 64 MiB limit.".into(),
        ));
    }

    let ext = detect_image_extension(&bytes).ok_or_else(|| {
        MediaError::FileVerificationFailed(
            "downloaded photo failed image magic-byte verification.".into(),
        )
    })?;

    fs::create_dir_all(dest_dir).map_err(|e| MediaError::Io(e.to_string()))?;

    let effective_title = if !title.trim().is_empty() {
        title.trim().to_string()
    } else if post.images.len() > 1 {
        format!("{} ({})", post.title, index + 1)
    } else {
        post.title.clone()
    };

    let destination = resolve_destination_path(dest_dir, &effective_title, ext, allow_overwrite);
    let temp_path = dest_dir.join(format!(".downdone-{}.part", Uuid::new_v4()));

    let write_res = (|| -> Result<u64, MediaError> {
        let mut file = OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&temp_path)
            .map_err(|e| MediaError::Io(e.to_string()))?;
        file.write_all(&bytes)
            .map_err(|e| MediaError::Io(e.to_string()))?;
        file.flush().map_err(|e| MediaError::Io(e.to_string()))?;
        file.sync_all().map_err(|e| MediaError::Io(e.to_string()))?;
        drop(file);

        if !allow_overwrite && destination.exists() {
            return Err(MediaError::DestinationExists(
                destination.to_string_lossy().into_owned(),
            ));
        }
        replace_file(&temp_path, &destination).map_err(|e| MediaError::Io(e.to_string()))?;
        Ok(bytes.len() as u64)
    })();

    if write_res.is_err() {
        let _ = fs::remove_file(&temp_path);
    }

    let size = write_res?;
    Ok((destination, size))
}

fn validate_strict_public_https(raw: &str) -> Result<Url, MediaError> {
    let url = validate_public_url(raw).map_err(|e| MediaError::InvalidUrl(e.to_string()))?;
    if url.scheme() != "https" {
        return Err(MediaError::InvalidUrl(
            "photo downloads require HTTPS".into(),
        ));
    }
    if let Some(port) = url.port() {
        if port != 443 {
            return Err(MediaError::InvalidUrl(
                "non-standard HTTPS port is not allowed".into(),
            ));
        }
    }
    let host = url
        .host_str()
        .ok_or_else(|| MediaError::InvalidUrl("missing host".into()))?;
    if host.is_empty() || host.ends_with('.') || is_private_host(host) {
        return Err(MediaError::InvalidUrl("host is not public".into()));
    }
    Ok(url)
}

async fn fetch_public_https_bytes(raw_url: &str, max_bytes: usize) -> Result<Vec<u8>, MediaError> {
    let mut current = validate_strict_public_https(raw_url)?;

    for _hop in 0..=MAX_PHOTO_REDIRECTS {
        let client = build_pinned_client(&current, false, PHOTO_REQUEST_TIMEOUT)
            .await
            .map_err(|e| MediaError::DownloadFailed(e.to_string()))?;

        let resp = client
            .request(Method::GET, current.clone())
            .header(ACCEPT_LANGUAGE, "en")
            .send()
            .await
            .map_err(|e| MediaError::DownloadFailed(e.to_string()))?;

        let status = resp.status().as_u16();
        if (300..=399).contains(&status) {
            let loc = resp
                .headers()
                .get(LOCATION)
                .and_then(|v| v.to_str().ok())
                .ok_or(MediaError::NoMedia)?;
            let next = current
                .join(loc)
                .map_err(|e| MediaError::InvalidUrl(e.to_string()))?;
            current = validate_strict_public_https(next.as_str())?;
            continue;
        }

        if !resp.status().is_success() {
            return Err(MediaError::NoMedia);
        }

        if let Some(len) = resp
            .headers()
            .get(CONTENT_LENGTH)
            .and_then(|v| v.to_str().ok())
            .and_then(|s| s.trim().parse::<u64>().ok())
        {
            if len > max_bytes as u64 {
                return Err(MediaError::FileVerificationFailed(
                    "remote resource exceeds size limit.".into(),
                ));
            }
        }

        let mut stream = resp.bytes_stream();
        let mut out = Vec::new();
        while let Some(chunk) = stream.next().await {
            let chunk = chunk.map_err(|e| MediaError::DownloadFailed(e.to_string()))?;
            if out.len().saturating_add(chunk.len()) > max_bytes {
                return Err(MediaError::FileVerificationFailed(
                    "remote resource exceeded size limit.".into(),
                ));
            }
            out.extend_from_slice(&chunk);
        }

        if out.is_empty() {
            return Err(MediaError::NoMedia);
        }
        return Ok(out);
    }

    Err(MediaError::NoMedia)
}

// MARK: - HTML scanning & entity decoding helpers

fn clean_text(raw: &str) -> String {
    raw.replace('\0', "").trim().to_string()
}

fn last_path_segment(url: &Url) -> Option<&str> {
    url.path()
        .split('/')
        .rev()
        .find(|segment| !segment.is_empty())
}

fn post_id(url: &Url, platform: MediaPlatform) -> Option<String> {
    let seg = last_path_segment(url)?;
    if platform == MediaPlatform::Pinterest {
        Some(seg.rsplit("--").next().unwrap_or(seg).to_string())
    } else {
        Some(seg.to_string())
    }
}

fn decode_html_entities(text: &str) -> String {
    text.replace("&quot;", "\"")
        .replace("&#39;", "'")
        .replace("&#x27;", "'")
        .replace("&#X27;", "'")
        .replace("&apos;", "'")
        .replace("&#x2F;", "/")
        .replace("&#x2f;", "/")
        .replace("&#x26;", "&")
        .replace("&lt;", "<")
        .replace("&gt;", ">")
        .replace("&amp;", "&")
}

fn extract_script_by_id<'a>(html: &'a str, target_id: &str) -> Option<&'a str> {
    let bytes = html.as_bytes();
    let len = bytes.len();
    let mut i = 0;

    while i < len {
        let Some(rel_lt) = html[i..].find('<') else {
            break;
        };
        let tag_start = i + rel_lt;
        let rest = &html[tag_start..];
        if rest.len() >= 7 && rest[..7].eq_ignore_ascii_case("<script") {
            let next_byte = rest.as_bytes().get(7).copied();
            if next_byte.is_some_and(|b| b.is_ascii_whitespace() || b == b'>') {
                if let Some(open_end) = find_tag_end(html, tag_start) {
                    let open_tag = &html[tag_start..=open_end];
                    let attrs = parse_tag_attributes(open_tag);
                    let content_start = open_end + 1;
                    let close_pos = find_closing_script_tag(html, content_start);
                    if attrs.get("id").is_some_and(|v| v == target_id) {
                        if let Some(close_start) = close_pos {
                            return Some(&html[content_start..close_start]);
                        }
                    }
                    i = close_pos.map(|p| p + 1).unwrap_or(content_start);
                    continue;
                }
            }
        }
        i = tag_start + 1;
    }

    None
}

fn find_closing_script_tag(html: &str, from: usize) -> Option<usize> {
    let mut i = from;
    while i < html.len() {
        let rel = html[i..].find("</")?;
        let pos = i + rel;
        let rest = &html[pos..];
        if rest.len() >= 8 && rest[..8].eq_ignore_ascii_case("</script") {
            let after = rest[8..].trim_start();
            if after.starts_with('>') {
                return Some(pos);
            }
        }
        i = pos + 2;
    }
    None
}

fn extract_meta_properties(html: &str) -> HashMap<String, Vec<String>> {
    let mut properties: HashMap<String, Vec<String>> = HashMap::new();
    let len = html.len();
    let mut i = 0;

    while i < len {
        let Some(rel_lt) = html[i..].find('<') else {
            break;
        };
        let tag_start = i + rel_lt;
        let rest = &html[tag_start..];
        if rest.len() >= 5 && rest[..5].eq_ignore_ascii_case("<meta") {
            let next_byte = rest.as_bytes().get(5).copied();
            if next_byte.is_some_and(|b| b.is_ascii_whitespace() || b == b'/' || b == b'>') {
                if let Some(tag_end) = find_tag_end(html, tag_start) {
                    let tag = &html[tag_start..=tag_end];
                    let attrs = parse_tag_attributes(tag);
                    if let Some(key) = attrs.get("property").or_else(|| attrs.get("name")) {
                        if let Some(value) = attrs.get("content") {
                            properties
                                .entry(key.to_ascii_lowercase())
                                .or_default()
                                .push(value.clone());
                        }
                    }
                    i = tag_end + 1;
                    continue;
                }
            }
        }
        i = tag_start + 1;
    }

    properties
}

fn find_tag_end(html: &str, tag_start: usize) -> Option<usize> {
    let bytes = html.as_bytes();
    let mut i = tag_start + 1;
    let mut quote: Option<u8> = None;
    while i < bytes.len() {
        let b = bytes[i];
        match quote {
            Some(q) if b == q => quote = None,
            Some(_) => {}
            None if b == b'"' || b == b'\'' => quote = Some(b),
            None if b == b'>' => return Some(i),
            None => {}
        }
        i += 1;
    }
    None
}

fn parse_tag_attributes(tag: &str) -> HashMap<String, String> {
    let mut attrs = HashMap::new();
    let bytes = tag.as_bytes();
    let len = bytes.len();
    let mut i = 0;

    // Skip `<tagname`
    while i < len && bytes[i] != b'>' && !bytes[i].is_ascii_whitespace() {
        i += 1;
    }

    while i < len {
        // Skip whitespace and stray `/`
        while i < len && (bytes[i].is_ascii_whitespace() || bytes[i] == b'/' || bytes[i] == b'>') {
            i += 1;
        }
        if i >= len {
            break;
        }

        // Read attribute name
        let name_start = i;
        while i < len
            && !bytes[i].is_ascii_whitespace()
            && bytes[i] != b'='
            && bytes[i] != b'>'
            && bytes[i] != b'/'
        {
            i += 1;
        }
        if i == name_start {
            i += 1;
            continue;
        }
        let name = tag[name_start..i].to_ascii_lowercase();

        // Skip whitespace before `=`
        while i < len && bytes[i].is_ascii_whitespace() {
            i += 1;
        }
        if i >= len || bytes[i] != b'=' {
            continue;
        }
        i += 1; // skip `=`

        // Skip whitespace after `=`
        while i < len && bytes[i].is_ascii_whitespace() {
            i += 1;
        }
        if i >= len {
            break;
        }

        let value = if bytes[i] == b'"' || bytes[i] == b'\'' {
            let q = bytes[i];
            i += 1;
            let val_start = i;
            while i < len && bytes[i] != q {
                i += 1;
            }
            let raw = &tag[val_start..i];
            if i < len && bytes[i] == q {
                i += 1;
            }
            decode_html_entities(raw)
        } else {
            let val_start = i;
            while i < len && !bytes[i].is_ascii_whitespace() && bytes[i] != b'>' {
                i += 1;
            }
            decode_html_entities(&tag[val_start..i])
        };

        attrs.insert(name, value);
    }

    attrs
}
