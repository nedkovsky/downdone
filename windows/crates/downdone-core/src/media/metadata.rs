use crate::media::{
    platforms::{classify_media_url, is_public_https_url, MediaPlatform},
    MediaError,
};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::{BTreeMap, BTreeSet, HashSet};
use url::Url;

/// Maximum accepted raw JSON output from `yt-dlp` (16 MiB).
pub const MAX_METADATA_JSON_BYTES: usize = 16 * 1024 * 1024;
/// Maximum number of stream formats parsed from a single `yt-dlp` JSON payload.
pub const MAX_FORMATS: usize = 500;
/// Allowed MP3 output bitrates in kbps.
pub const ALLOWED_MP3_BITRATES: [u32; 4] = [320, 256, 192, 128];
/// Allowed WAV sample rates in Hz.
pub const ALLOWED_WAV_SAMPLE_RATES: [u32; 3] = [44_100, 48_000, 96_000];
/// Allowed WAV channel counts.
pub const ALLOWED_WAV_CHANNELS: [u8; 2] = [1, 2];
/// Minimum live recording duration in seconds (1 minute).
pub const MIN_LIVE_DURATION_SECONDS: u32 = 60;
/// Maximum live recording duration in seconds (4 hours).
pub const MAX_LIVE_DURATION_SECONDS: u32 = 14_400;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum MediaDownloadMode {
    Video,
    Audio,
}

impl Default for MediaDownloadMode {
    fn default() -> Self {
        Self::Video
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum MediaVideoContainer {
    Auto,
    Mp4,
    Mkv,
    Webm,
}

impl Default for MediaVideoContainer {
    fn default() -> Self {
        Self::Auto
    }
}

impl MediaVideoContainer {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Auto => "auto",
            Self::Mp4 => "mp4",
            Self::Mkv => "mkv",
            Self::Webm => "webm",
        }
    }

    pub fn from_str_value(raw: &str) -> Option<Self> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "auto" => Some(Self::Auto),
            "mp4" => Some(Self::Mp4),
            "mkv" => Some(Self::Mkv),
            "webm" => Some(Self::Webm),
            _ => None,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum MediaAudioFormat {
    Original,
    Mp3,
    M4a,
    Flac,
    Wav,
}

impl Default for MediaAudioFormat {
    fn default() -> Self {
        Self::Original
    }
}

impl MediaAudioFormat {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Original => "original",
            Self::Mp3 => "mp3",
            Self::M4a => "m4a",
            Self::Flac => "flac",
            Self::Wav => "wav",
        }
    }

    pub fn from_str_value(raw: &str) -> Option<Self> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "original" => Some(Self::Original),
            "mp3" => Some(Self::Mp3),
            "m4a" => Some(Self::M4a),
            "flac" => Some(Self::Flac),
            "wav" => Some(Self::Wav),
            _ => None,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum MediaTrackState {
    Present,
    Absent,
    Unknown,
}

/// Safe parsed representation of a single stream format from `yt-dlp`.
/// Intentionally excludes CDN URLs, headers, cookies, fragments, and raw JSON.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MediaStreamFormat {
    pub format_id: String,
    pub ext: String,
    pub width: Option<u32>,
    pub height: Option<u32>,
    pub fps: Option<f64>,
    pub video_codec: Option<String>,
    pub audio_codec: Option<String>,
    pub total_bitrate: Option<f64>,
    pub audio_bitrate: Option<f64>,
    pub file_size: Option<u64>,
    pub file_size_approx: Option<u64>,
    pub language: Option<String>,
    pub has_drm: bool,
    pub video_state: MediaTrackState,
    pub audio_state: MediaTrackState,
    pub is_hls: bool,
}

impl MediaStreamFormat {
    pub fn has_video(&self) -> bool {
        self.video_state == MediaTrackState::Present
    }

    pub fn has_audio(&self) -> bool {
        self.audio_state == MediaTrackState::Present
    }

    /// Short-edge resolution: for vertical 1080x1920 video returns 1080, not 1920.
    pub fn effective_height(&self) -> Option<u32> {
        match (self.width, self.height) {
            (Some(w), Some(h)) => Some(w.min(h).max(1)),
            (None, Some(h)) => Some(h.max(1)),
            (Some(w), None) => Some(w.max(1)),
            (None, None) => None,
        }
    }

    pub fn size_or_estimate(&self) -> Option<u64> {
        self.file_size
            .filter(|&s| s > 0)
            .or_else(|| self.file_size_approx.filter(|&s| s > 0))
    }

    pub fn is_portrait(&self) -> bool {
        matches!((self.width, self.height), (Some(w), Some(h)) if h > w)
    }

    pub fn has_incomplete_video_details(&self) -> bool {
        self.has_video()
            && (self.video_codec.is_none()
                || self.effective_height().is_none()
                || self.audio_state == MediaTrackState::Unknown)
    }

    pub fn is_mp4_compatible_video(&self) -> bool {
        matches!(
            self.video_codec.as_deref(),
            Some("h264" | "hevc" | "av1" | "vp9")
        ) && self.audio_state != MediaTrackState::Unknown
    }

    pub fn is_webm_compatible_video(&self) -> bool {
        matches!(self.video_codec.as_deref(), Some("vp8" | "vp9" | "av1"))
            && self.audio_state != MediaTrackState::Unknown
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MediaQualityOption {
    pub id: String,
    pub label: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub height: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub fps: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub estimated_size_bytes: Option<u64>,
    pub has_mp4_compatible: bool,
    pub has_webm_compatible: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MediaAudioLanguage {
    pub code: String,
    pub label: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MediaPlaylistItem {
    pub id: String,
    pub title: String,
    pub url: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub duration_seconds: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub thumbnail_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub photo_index: Option<usize>,
}

/// Safe domain metadata returned to UI and cached in memory.
/// Never contains CDN URLs, headers, cookies, or raw `yt-dlp` JSON.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MediaMetadata {
    pub platform: MediaPlatform,
    pub platform_name: String,
    pub source_url: String,
    pub title: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub author: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub duration_seconds: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub thumbnail_url: Option<String>,
    pub is_live: bool,
    pub is_incomplete_metadata: bool,
    pub video_qualities: Vec<MediaQualityOption>,
    pub available_containers: Vec<MediaVideoContainer>,
    pub audio_languages: Vec<MediaAudioLanguage>,
    pub has_subtitles: bool,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub subtitle_languages: Vec<String>,
    #[serde(default)]
    pub playlist_items: Vec<MediaPlaylistItem>,
    #[serde(default)]
    pub is_photo_post: bool,
    #[serde(default)]
    pub photo_items: Vec<MediaPlaylistItem>,
    /// Safe parsed stream list used by `build_format_selector` and cache budgeting.
    #[serde(default, skip_serializing)]
    pub formats: Vec<MediaStreamFormat>,
}

impl MediaMetadata {
    pub fn format_count(&self) -> usize {
        self.formats.len()
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MediaExportOptions {
    #[serde(default)]
    pub mode: MediaDownloadMode,
    #[serde(default = "default_quality_id")]
    pub quality_id: String,
    #[serde(default)]
    pub video_container: MediaVideoContainer,
    #[serde(default)]
    pub audio_format: MediaAudioFormat,
    #[serde(default = "default_mp3_bitrate")]
    pub mp3_bitrate_kbps: u32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub wav_sample_rate: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub wav_channels: Option<u8>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub audio_language: Option<String>,
    #[serde(default)]
    pub include_subtitles: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub subtitle_language: Option<String>,
    #[serde(default)]
    pub include_thumbnail: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub live_duration_seconds: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub photo_index: Option<usize>,
}

fn default_quality_id() -> String {
    "max".to_string()
}

fn default_mp3_bitrate() -> u32 {
    192
}

impl Default for MediaExportOptions {
    fn default() -> Self {
        Self {
            mode: MediaDownloadMode::Video,
            quality_id: default_quality_id(),
            video_container: MediaVideoContainer::Auto,
            audio_format: MediaAudioFormat::Original,
            mp3_bitrate_kbps: default_mp3_bitrate(),
            wav_sample_rate: None,
            wav_channels: None,
            audio_language: None,
            include_subtitles: false,
            subtitle_language: None,
            include_thumbnail: false,
            live_duration_seconds: None,
            photo_index: None,
        }
    }
}

impl MediaExportOptions {
    /// Deserializes export options from `PersistedDownloadJob::metadata`.
    pub fn from_job_metadata(meta: &BTreeMap<String, String>) -> Self {
        let mut opts = Self::default();
        if let Some(mode) = meta.get("mediaMode") {
            opts.mode = match mode.to_ascii_lowercase().as_str() {
                "audio" => MediaDownloadMode::Audio,
                _ => MediaDownloadMode::Video,
            };
        }
        if let Some(q) = meta.get("mediaQuality") {
            let trimmed = q.trim();
            if trimmed.eq_ignore_ascii_case("best") || trimmed.eq_ignore_ascii_case("max") {
                opts.quality_id = "max".to_string();
            } else if trimmed.ends_with('p') || trimmed.ends_with('P') {
                opts.quality_id = trimmed.to_ascii_lowercase();
            } else if let Ok(h) = trimmed.parse::<u32>() {
                opts.quality_id = format!("{h}p");
            } else if !trimmed.is_empty() {
                opts.quality_id = trimmed.to_string();
            }
        }
        if let Some(container) = meta
            .get("mediaContainer")
            .and_then(|v| MediaVideoContainer::from_str_value(v))
        {
            opts.video_container = container;
        }
        if let Some(audio) = meta
            .get("mediaAudioFormat")
            .and_then(|v| MediaAudioFormat::from_str_value(v))
        {
            opts.audio_format = audio;
        }
        if let Some(bitrate) = meta
            .get("mediaMp3Bitrate")
            .and_then(|v| v.parse::<u32>().ok())
            .filter(|b| ALLOWED_MP3_BITRATES.contains(b))
        {
            opts.mp3_bitrate_kbps = bitrate;
        }
        if let Some(rate) = meta
            .get("mediaWavSampleRate")
            .and_then(|v| v.parse::<u32>().ok())
            .filter(|r| ALLOWED_WAV_SAMPLE_RATES.contains(r))
        {
            opts.wav_sample_rate = Some(rate);
        }
        if let Some(channels) = meta
            .get("mediaWavChannels")
            .and_then(|v| v.parse::<u8>().ok())
            .filter(|c| ALLOWED_WAV_CHANNELS.contains(c))
        {
            opts.wav_channels = Some(channels);
        }
        if let Some(lang) = meta
            .get("mediaAudioLanguage")
            .filter(|v| is_valid_language_tag(v))
        {
            opts.audio_language = Some(lang.clone());
        }
        if let Some(sub) = meta
            .get("mediaSubtitleLanguage")
            .filter(|v| is_valid_language_tag(v))
        {
            opts.subtitle_language = Some(sub.clone());
            opts.include_subtitles = true;
        }
        if meta
            .get("mediaIncludeSubtitles")
            .is_some_and(|v| v == "true")
        {
            opts.include_subtitles = true;
        }
        if meta.get("mediaSaveCover").is_some_and(|v| v == "true")
            || meta
                .get("mediaIncludeThumbnail")
                .is_some_and(|v| v == "true")
        {
            opts.include_thumbnail = true;
        }
        if let Some(secs) = meta
            .get("mediaLiveDurationSeconds")
            .and_then(|v| v.parse::<u32>().ok())
        {
            opts.live_duration_seconds =
                Some(secs.clamp(MIN_LIVE_DURATION_SECONDS, MAX_LIVE_DURATION_SECONDS));
        } else if let Some(minutes) = meta
            .get("mediaLiveMinutes")
            .and_then(|v| v.parse::<u32>().ok())
        {
            let secs = minutes.saturating_mul(60);
            opts.live_duration_seconds =
                Some(secs.clamp(MIN_LIVE_DURATION_SECONDS, MAX_LIVE_DURATION_SECONDS));
        }
        if let Some(idx) = meta
            .get("mediaPhotoIndex")
            .and_then(|v| v.trim().parse::<usize>().ok())
        {
            opts.photo_index = Some(idx);
        }
        opts
    }

    /// Serializes export options into safe `PersistedDownloadJob::metadata` keys.
    pub fn to_job_metadata(&self) -> BTreeMap<String, String> {
        let mut map = BTreeMap::new();
        map.insert("media".into(), "true".into());
        map.insert(
            "mediaMode".into(),
            match self.mode {
                MediaDownloadMode::Video => "video",
                MediaDownloadMode::Audio => "audio",
            }
            .into(),
        );
        map.insert("mediaQuality".into(), self.quality_id.clone());
        map.insert(
            "mediaContainer".into(),
            self.video_container.as_str().into(),
        );
        map.insert("mediaAudioFormat".into(), self.audio_format.as_str().into());
        if self.mode == MediaDownloadMode::Audio && self.audio_format == MediaAudioFormat::Mp3 {
            map.insert("mediaMp3Bitrate".into(), self.mp3_bitrate_kbps.to_string());
        }
        if self.mode == MediaDownloadMode::Audio && self.audio_format == MediaAudioFormat::Wav {
            if let Some(rate) = self.wav_sample_rate {
                map.insert("mediaWavSampleRate".into(), rate.to_string());
            }
            if let Some(ch) = self.wav_channels {
                map.insert("mediaWavChannels".into(), ch.to_string());
            }
        }
        if let Some(lang) = &self.audio_language {
            map.insert("mediaAudioLanguage".into(), lang.clone());
        }
        if self.include_subtitles {
            map.insert("mediaIncludeSubtitles".into(), "true".into());
            if let Some(sub) = &self.subtitle_language {
                map.insert("mediaSubtitleLanguage".into(), sub.clone());
            }
        }
        if self.include_thumbnail {
            map.insert("mediaSaveCover".into(), "true".into());
            map.insert("mediaIncludeThumbnail".into(), "true".into());
        }
        if let Some(secs) = self.live_duration_seconds {
            let clamped = secs.clamp(MIN_LIVE_DURATION_SECONDS, MAX_LIVE_DURATION_SECONDS);
            map.insert("mediaLiveDurationSeconds".into(), clamped.to_string());
            map.insert("mediaLiveMinutes".into(), (clamped / 60).max(1).to_string());
        }
        if let Some(idx) = self.photo_index {
            map.insert("mediaPhotoIndex".into(), idx.to_string());
        }
        map
    }
}

/// Concrete `yt-dlp` format selection & post-processing plan computed by `build_format_selector`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FormatPlan {
    /// Exact argument for `yt-dlp -f`.
    pub format_selector: String,
    /// Optional argument for `--merge-output-format`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub merge_output_format: Option<String>,
    /// Optional argument for `--remux-video`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub remux_video: Option<String>,
    /// Whether to pass `-x` (`--extract-audio`).
    pub extract_audio: bool,
    /// Optional argument for `--audio-format`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub audio_format: Option<String>,
    /// Optional argument for `--audio-quality`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub audio_quality: Option<String>,
    /// Arguments passed via `--postprocessor-args`.
    pub postprocessor_args: Vec<String>,
    pub expected_extension: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub output_container: Option<MediaVideoContainer>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub video_format_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub audio_format_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub expected_width: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub expected_height: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub expected_video_codec: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub expected_audio_codec: Option<String>,
    pub expects_audio: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub estimated_size_bytes: Option<u64>,
    pub is_limited_metadata: bool,
    pub is_hls: bool,
    pub warnings: Vec<String>,
}

/// Validates BCP-47-like language tags accepted by `yt-dlp` (`en`, `en-US`, `ru`, `zh-Hans`, etc.).
pub fn is_valid_language_tag(tag: &str) -> bool {
    if tag.is_empty() || tag.len() > 35 || tag.eq_ignore_ascii_case("all") {
        return false;
    }
    let mut parts = tag.split('-');
    let Some(first) = parts.next() else {
        return false;
    };
    if !(2..=8).contains(&first.len()) || !first.bytes().all(|b| b.is_ascii_alphabetic()) {
        return false;
    }
    for part in parts {
        if !(1..=8).contains(&part.len()) || !part.bytes().all(|b| b.is_ascii_alphanumeric()) {
            return false;
        }
    }
    true
}

fn clean_text(raw: &str) -> String {
    raw.replace('\0', "").trim().to_string()
}

fn json_u32(val: Option<&Value>) -> Option<u32> {
    match val? {
        Value::Number(n) => n
            .as_u64()
            .and_then(|v| u32::try_from(v).ok())
            .or_else(|| n.as_f64().filter(|f| f.is_finite() && *f >= 0.0).map(|f| f as u32)),
        Value::String(s) => s.trim().parse::<u32>().ok(),
        _ => None,
    }
}

fn json_u64(val: Option<&Value>) -> Option<u64> {
    match val? {
        Value::Number(n) => n
            .as_u64()
            .or_else(|| n.as_f64().filter(|f| f.is_finite() && *f >= 0.0).map(|f| f as u64)),
        Value::String(s) => s.trim().parse::<u64>().ok(),
        _ => None,
    }
}

fn json_f64(val: Option<&Value>) -> Option<f64> {
    match val? {
        Value::Number(n) => n.as_f64().filter(|f| f.is_finite()),
        Value::String(s) => s.trim().parse::<f64>().ok().filter(|f| f.is_finite()),
        _ => None,
    }
}

pub fn normalize_video_codec(raw: Option<&str>) -> Option<String> {
    let lower = raw?.trim().to_ascii_lowercase();
    if lower.is_empty() || lower == "none" {
        return None;
    }
    if lower.starts_with("avc") || lower.starts_with("h264") {
        return Some("h264".into());
    }
    if lower.starts_with("hev") || lower.starts_with("hvc") || lower.starts_with("h265") {
        return Some("hevc".into());
    }
    if lower.starts_with("av01") || lower == "av1" {
        return Some("av1".into());
    }
    if lower.starts_with("vp09") || lower.starts_with("vp9") {
        return Some("vp9".into());
    }
    if lower.starts_with("vp08") || lower.starts_with("vp8") {
        return Some("vp8".into());
    }
    if lower.starts_with("theora") {
        return Some("theora".into());
    }
    lower.split('.').next().map(ToOwned::to_owned)
}

pub fn normalize_audio_codec(raw: Option<&str>) -> Option<String> {
    let lower = raw?.trim().to_ascii_lowercase();
    if lower.is_empty() || lower == "none" {
        return None;
    }
    if lower.starts_with("mp4a") || lower == "aac" {
        return Some("aac".into());
    }
    if lower.starts_with("opus") {
        return Some("opus".into());
    }
    if lower.starts_with("vorbis") {
        return Some("vorbis".into());
    }
    if lower.starts_with("mp3") {
        return Some("mp3".into());
    }
    if lower.starts_with("ac-3") || lower == "ac3" {
        return Some("ac3".into());
    }
    if lower.starts_with("ec-3") || lower == "eac3" {
        return Some("eac3".into());
    }
    if lower.starts_with("flac") {
        return Some("flac".into());
    }
    lower.split('.').next().map(ToOwned::to_owned)
}

fn track_state(
    raw_codec: Option<&str>,
    raw_ext: Option<&str>,
    has_dimensions: bool,
    is_video: bool,
    other_state: MediaTrackState,
) -> MediaTrackState {
    if let Some(codec) = raw_codec {
        let trimmed = codec.trim();
        if trimmed.is_empty() {
            return MediaTrackState::Unknown;
        }
        if trimmed.eq_ignore_ascii_case("none") {
            return MediaTrackState::Absent;
        }
        return MediaTrackState::Present;
    }
    if let Some(ext) = raw_ext {
        let trimmed = ext.trim().to_ascii_lowercase();
        if trimmed.is_empty() {
            return MediaTrackState::Unknown;
        }
        if trimmed == "none" {
            // `audio_ext=none` on a muxed Facebook video does not prove audio is absent.
            if !is_video && other_state == MediaTrackState::Present {
                return MediaTrackState::Unknown;
            }
            return MediaTrackState::Absent;
        }
        return MediaTrackState::Present;
    }
    if is_video && has_dimensions {
        return MediaTrackState::Present;
    }
    MediaTrackState::Unknown
}

fn parse_stream_format(obj: &serde_json::Map<String, Value>) -> Option<MediaStreamFormat> {
    let format_id = match obj.get("format_id")? {
        Value::String(s) => s.trim().to_string(),
        Value::Number(n) => n.to_string(),
        _ => return None,
    };
    if format_id.is_empty() {
        return None;
    }

    let ext = obj
        .get("ext")
        .and_then(Value::as_str)
        .map(|s| s.trim().to_ascii_lowercase())
        .unwrap_or_default();
    let raw_vcodec = obj.get("vcodec").and_then(Value::as_str);
    let raw_acodec = obj.get("acodec").and_then(Value::as_str);
    let video_codec = normalize_video_codec(raw_vcodec);
    let audio_codec = normalize_audio_codec(raw_acodec);
    let width = json_u32(obj.get("width")).filter(|&w| w > 0);
    let height = json_u32(obj.get("height")).filter(|&h| h > 0);

    let video_state = track_state(
        raw_vcodec,
        obj.get("video_ext").and_then(Value::as_str),
        width.is_some() || height.is_some(),
        true,
        MediaTrackState::Unknown,
    );
    let audio_state = track_state(
        raw_acodec,
        obj.get("audio_ext").and_then(Value::as_str),
        false,
        false,
        video_state,
    );

    if video_state != MediaTrackState::Present && audio_state != MediaTrackState::Present {
        return None;
    }

    let fps = json_f64(obj.get("fps")).filter(|&f| f > 0.0);
    let total_bitrate = json_f64(obj.get("tbr")).filter(|&v| v > 0.0);
    let audio_bitrate = json_f64(obj.get("abr")).filter(|&v| v > 0.0);
    let file_size = json_u64(obj.get("filesize")).filter(|&v| v > 0);
    let file_size_approx = json_u64(obj.get("filesize_approx")).filter(|&v| v > 0);

    let format_note = obj.get("format_note").and_then(Value::as_str).map(clean_text);
    let language = obj
        .get("language")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| is_valid_language_tag(s))
        .map(ToOwned::to_owned);

    let mut has_drm = obj.get("has_drm").and_then(Value::as_bool) == Some(true);
    if format_note
        .as_deref()
        .is_some_and(|n| n.to_ascii_lowercase().contains("drm"))
    {
        has_drm = true;
    }

    let is_hls = matches!(
        obj.get("protocol").and_then(Value::as_str),
        Some("m3u8" | "m3u8_native")
    );

    Some(MediaStreamFormat {
        format_id,
        ext,
        width,
        height,
        fps,
        video_codec,
        audio_codec,
        total_bitrate,
        audio_bitrate,
        file_size,
        file_size_approx,
        language,
        has_drm,
        video_state,
        audio_state,
        is_hls,
    })
}

fn sanitize_playlist_item_url(raw: &str, source_url: &str) -> Option<String> {
    if !is_public_https_url(raw) {
        return None;
    }
    classify_media_url(raw)?;
    let mut parsed = Url::parse(raw).ok()?;
    parsed.set_fragment(None);
    let kept: Vec<(String, String)> = parsed
        .query_pairs()
        .filter(|(k, _)| matches!(k.as_ref(), "v" | "id" | "story_fbid" | "fbid" | "video"))
        .map(|(k, v)| (k.into_owned(), v.into_owned()))
        .collect();
    if kept.is_empty() {
        parsed.set_query(None);
    } else {
        let mut pairs = parsed.query_pairs_mut();
        pairs.clear();
        for (k, v) in kept {
            pairs.append_pair(&k, &v);
        }
    }
    let final_url = parsed.to_string();
    if final_url == source_url {
        return None;
    }
    Some(final_url)
}

fn is_safe_youtube_id(id: &str) -> bool {
    (6..=24).contains(&id.len())
        && id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}

fn parse_playlist_items(
    entries: &[Value],
    platform: MediaPlatform,
    source_url: &str,
) -> Vec<MediaPlaylistItem> {
    let mut items = Vec::new();
    let mut seen = HashSet::new();

    for entry in entries.iter().take(MAX_FORMATS) {
        let Some(obj) = entry.as_object() else {
            continue;
        };
        if obj.get("has_drm").and_then(Value::as_bool) == Some(true) {
            continue;
        }
        if matches!(
            obj.get("availability").and_then(Value::as_str),
            Some("private" | "needs_auth" | "premium_only" | "subscriber_only")
        ) {
            continue;
        }
        if matches!(
            obj.get("_type").and_then(Value::as_str),
            Some("playlist" | "multi_video")
        ) {
            continue;
        }

        let is_flat = matches!(
            obj.get("_type").and_then(Value::as_str),
            Some("url" | "url_transparent")
        ) || obj.get("formats").is_none();

        let id = obj
            .get("id")
            .and_then(|v| match v {
                Value::String(s) => Some(clean_text(s)),
                Value::Number(n) => Some(n.to_string()),
                _ => None,
            })
            .unwrap_or_default();

        let candidate_url = obj
            .get("webpage_url")
            .and_then(Value::as_str)
            .map(ToOwned::to_owned)
            .or_else(|| {
                if is_flat {
                    obj.get("url").and_then(Value::as_str).map(ToOwned::to_owned)
                } else {
                    None
                }
            })
            .or_else(|| {
                if platform.family() == "youtube" && is_safe_youtube_id(&id) {
                    Some(format!("https://www.youtube.com/watch?v={id}"))
                } else {
                    None
                }
            });

        let Some(raw_url) = candidate_url else {
            continue;
        };
        let resolved_url = if raw_url.starts_with("http://") || raw_url.starts_with("https://") {
            raw_url
        } else if platform.family() == "youtube" && is_safe_youtube_id(&raw_url) {
            format!("https://www.youtube.com/watch?v={raw_url}")
        } else {
            continue;
        };

        let Some(safe_url) = sanitize_playlist_item_url(&resolved_url, source_url) else {
            continue;
        };
        if !seen.insert(safe_url.clone()) {
            continue;
        }

        let title = obj
            .get("title")
            .and_then(Value::as_str)
            .map(clean_text)
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| {
                if id.is_empty() {
                    "Untitled".to_string()
                } else {
                    id.clone()
                }
            });
        if title == "[Private video]" || title == "[Deleted video]" {
            continue;
        }

        let thumbnail_url = extract_https_thumbnail(obj);
        let duration_seconds = json_f64(obj.get("duration")).filter(|&d| d > 0.0);

        items.push(MediaPlaylistItem {
            id: if id.is_empty() {
                safe_url.clone()
            } else {
                id
            },
            title,
            url: safe_url,
            duration_seconds,
            thumbnail_url,
            photo_index: None,
        });
    }

    items
}

fn extract_https_thumbnail(obj: &serde_json::Map<String, Value>) -> Option<String> {
    if let Some(raw) = obj.get("thumbnail").and_then(Value::as_str) {
        if is_public_https_url(raw) {
            return Some(raw.trim().to_string());
        }
    }
    if let Some(arr) = obj.get("thumbnails").and_then(Value::as_array) {
        for item in arr.iter().rev() {
            if let Some(raw) = item.get("url").and_then(Value::as_str) {
                if is_public_https_url(raw) {
                    return Some(raw.trim().to_string());
                }
            }
        }
    }
    None
}

fn score_video_format(format: &MediaStreamFormat, container: MediaVideoContainer) -> i64 {
    let mut score: i64 = 0;
    if let Some(h) = format.effective_height() {
        score += i64::from(h) * 100;
    }
    if let Some(fps) = format.fps {
        score += fps.round() as i64;
    }
    if let Some(tbr) = format.total_bitrate {
        score += (tbr as i64) / 100;
    }
    match container {
        MediaVideoContainer::Auto => {
            if matches!(format.video_codec.as_deref(), Some("h264" | "hevc")) {
                score += 150;
            }
            if format.audio_codec.as_deref() == Some("aac") {
                score += 100;
            }
        }
        MediaVideoContainer::Mp4 => {
            if format.is_mp4_compatible_video() {
                score += 500;
            }
            if format.audio_codec.as_deref() == Some("aac") {
                score += 300;
            }
        }
        MediaVideoContainer::Webm => {
            if format.is_webm_compatible_video() {
                score += 500;
            }
            if matches!(format.audio_codec.as_deref(), Some("opus" | "vorbis")) {
                score += 300;
            }
        }
        MediaVideoContainer::Mkv => {
            score += 50;
        }
    }
    score
}

fn best_audio_from_pool<'a>(
    pool: &[&'a MediaStreamFormat],
    preferred_format: MediaAudioFormat,
) -> Option<&'a MediaStreamFormat> {
    let score = |f: &MediaStreamFormat| -> i64 {
        let mut s = 0i64;
        match preferred_format {
            MediaAudioFormat::M4a => {
                if f.audio_codec.as_deref() == Some("aac") || f.ext == "m4a" {
                    s += 100;
                }
            }
            MediaAudioFormat::Flac => {
                if f.audio_codec.as_deref() == Some("flac") {
                    s += 100;
                }
            }
            MediaAudioFormat::Original | MediaAudioFormat::Mp3 | MediaAudioFormat::Wav => {}
        }
        s
    };

    pool.iter().copied().reduce(|best, cand| {
        let ord = score(cand)
            .cmp(&score(best))
            .then_with(|| {
                let cr = cand.audio_bitrate.or(cand.total_bitrate).unwrap_or(0.0);
                let br = best.audio_bitrate.or(best.total_bitrate).unwrap_or(0.0);
                cr.total_cmp(&br)
            })
            .then_with(|| {
                let ca = i32::from(cand.audio_codec.as_deref() == Some("aac"));
                let ba = i32::from(best.audio_codec.as_deref() == Some("aac"));
                ca.cmp(&ba)
            })
            .then_with(|| cand.size_or_estimate().cmp(&best.size_or_estimate()));
        if ord.is_gt() {
            cand
        } else {
            best
        }
    })
}

fn webm_audio_compatible(
    audio_formats: &[&MediaStreamFormat],
    audio_only: &[&MediaStreamFormat],
    video_candidates: &[&MediaStreamFormat],
) -> bool {
    if audio_formats.is_empty() {
        return true;
    }
    if audio_only
        .iter()
        .any(|f| matches!(f.audio_codec.as_deref(), Some("opus" | "vorbis")))
    {
        return true;
    }
    video_candidates
        .iter()
        .any(|f| f.has_audio() && matches!(f.audio_codec.as_deref(), Some("opus" | "vorbis")))
}

fn language_display_label(code: &str) -> String {
    match code.to_ascii_lowercase().as_str() {
        "en" | "en-us" | "en-gb" => format!("English ({code})"),
        "ru" | "ru-ru" => format!("Russian ({code})"),
        "es" | "es-es" | "es-419" => format!("Spanish ({code})"),
        "fr" | "fr-fr" => format!("French ({code})"),
        "de" | "de-de" => format!("German ({code})"),
        "ja" | "ja-jp" => format!("Japanese ({code})"),
        "ko" | "ko-kr" => format!("Korean ({code})"),
        "zh" | "zh-hans" | "zh-hant" => format!("Chinese ({code})"),
        "pt" | "pt-br" => format!("Portuguese ({code})"),
        "it" => format!("Italian ({code})"),
        _ => code.to_string(),
    }
}

/// Parses `yt-dlp --dump-single-json` output into safe domain `MediaMetadata`.
///
/// Enforces the 16 MiB payload limit and 500 format limit, strips all CDN URLs/headers/cookies,
/// calculates short-edge heights for vertical videos, detects incomplete-metadata extractors,
/// and extracts playlist/channel entries when present.
pub fn parse_ytdlp_json(
    raw_json: &[u8],
    platform: MediaPlatform,
    source_url: &str,
) -> Result<MediaMetadata, MediaError> {
    if raw_json.len() > MAX_METADATA_JSON_BYTES {
        return Err(MediaError::MetadataInvalid(format!(
            "metadata JSON exceeds {} MiB limit",
            MAX_METADATA_JSON_BYTES / (1024 * 1024)
        )));
    }

    let root_val: Value = serde_json::from_slice(raw_json)
        .map_err(|e| MediaError::MetadataInvalid(format!("invalid JSON: {e}")))?;
    let root = root_val
        .as_object()
        .ok_or_else(|| MediaError::MetadataInvalid("expected top-level JSON object".into()))?;

    let live_status = root.get("live_status").and_then(Value::as_str);
    if live_status == Some("is_upcoming") {
        return Err(MediaError::LiveUpcoming);
    }
    let is_live = live_status == Some("is_live")
        || root.get("is_live").and_then(Value::as_bool) == Some(true);

    let extractor_key = root
        .get("extractor_key")
        .and_then(Value::as_str)
        .or_else(|| root.get("extractor").and_then(Value::as_str));
    let resolved_platform = match extractor_key.and_then(MediaPlatform::from_extractor_key) {
        Some(MediaPlatform::Youtube) if platform == MediaPlatform::YoutubeShorts => {
            MediaPlatform::YoutubeShorts
        }
        Some(detected) => detected,
        None => platform,
    };

    let title = root
        .get("title")
        .and_then(Value::as_str)
        .map(clean_text)
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "Untitled".to_string());

    let author = ["uploader", "channel", "creator", "artist"]
        .into_iter()
        .find_map(|k| root.get(k).and_then(Value::as_str))
        .map(clean_text)
        .filter(|s| !s.is_empty());

    let duration_seconds = json_f64(root.get("duration")).filter(|&d| d > 0.0);
    let thumbnail_url = extract_https_thumbnail(root);

    let safe_source_url = root
        .get("webpage_url")
        .and_then(Value::as_str)
        .and_then(|u| classify_media_url(u).map(|m| m.normalized_url))
        .unwrap_or_else(|| source_url.to_string());

    // Playlist / channel extraction
    let is_playlist_type = root.get("_type").and_then(Value::as_str) == Some("playlist");
    let playlist_items = root
        .get("entries")
        .and_then(Value::as_array)
        .map(|entries| parse_playlist_items(entries, resolved_platform, &safe_source_url))
        .unwrap_or_default();

    let raw_formats = root
        .get("formats")
        .and_then(Value::as_array)
        .map(Vec::as_slice)
        .unwrap_or(&[]);

    if is_playlist_type || (!playlist_items.is_empty() && raw_formats.is_empty()) {
        if playlist_items.is_empty() {
            return Err(MediaError::NoMedia);
        }
        return Ok(MediaMetadata {
            platform: resolved_platform,
            platform_name: resolved_platform.display_name().to_string(),
            source_url: safe_source_url,
            title,
            author,
            duration_seconds,
            thumbnail_url,
            is_live: false,
            is_incomplete_metadata: false,
            video_qualities: Vec::new(),
            available_containers: Vec::new(),
            audio_languages: Vec::new(),
            has_subtitles: false,
            subtitle_languages: Vec::new(),
            playlist_items,
            is_photo_post: false,
            photo_items: Vec::new(),
            formats: Vec::new(),
        });
    }

    let mut formats = Vec::with_capacity(raw_formats.len().min(MAX_FORMATS));
    for raw in raw_formats.iter().take(MAX_FORMATS) {
        if let Some(obj) = raw.as_object() {
            if let Some(parsed) = parse_stream_format(obj) {
                formats.push(parsed);
            }
        }
    }

    let usable: Vec<&MediaStreamFormat> = formats
        .iter()
        .filter(|f| !f.has_drm && (f.has_video() || f.has_audio()))
        .collect();
    if usable.is_empty() {
        return Err(MediaError::NoMedia);
    }

    let video_formats: Vec<&MediaStreamFormat> =
        usable.iter().copied().filter(|f| f.has_video()).collect();
    let audio_formats: Vec<&MediaStreamFormat> =
        usable.iter().copied().filter(|f| f.has_audio()).collect();
    let audio_only: Vec<&MediaStreamFormat> = usable
        .iter()
        .copied()
        .filter(|f| f.has_audio() && !f.has_video())
        .collect();

    let best_audio_size = best_audio_from_pool(
        if audio_only.is_empty() {
            &audio_formats
        } else {
            &audio_only
        },
        MediaAudioFormat::Original,
    )
    .and_then(|a| a.size_or_estimate());

    let unique_heights: Vec<u32> = {
        let mut set = BTreeSet::new();
        for f in &video_formats {
            if let Some(h) = f.effective_height() {
                set.insert(h);
            }
        }
        set.into_iter().rev().collect()
    };

    let is_incomplete_metadata = !video_formats.is_empty()
        && video_formats
            .iter()
            .all(|f| f.has_incomplete_video_details());

    let mut video_qualities = Vec::new();
    let mut available_containers = Vec::new();

    if !video_formats.is_empty() {
        if unique_heights.is_empty() || is_incomplete_metadata && unique_heights.is_empty() {
            let best = video_formats.iter().copied().max_by(|lhs, rhs| {
                let ls = lhs.size_or_estimate().unwrap_or(0);
                let rs = rhs.size_or_estimate().unwrap_or(0);
                ls.cmp(&rs).then_with(|| {
                    lhs.total_bitrate
                        .unwrap_or(0.0)
                        .total_cmp(&rhs.total_bitrate.unwrap_or(0.0))
                })
            });
            video_qualities.push(MediaQualityOption {
                id: "max".to_string(),
                label: "Maximum available".to_string(),
                height: None,
                fps: None,
                estimated_size_bytes: best.and_then(|f| f.size_or_estimate()),
                has_mp4_compatible: false,
                has_webm_compatible: false,
            });
            available_containers.push(MediaVideoContainer::Auto);
        } else {
            let make_option = |id: String, height_field: Option<u32>, target_height: u32| {
                let candidates: Vec<&MediaStreamFormat> = video_formats
                    .iter()
                    .copied()
                    .filter(|f| f.effective_height() == Some(target_height))
                    .collect();
                let best = candidates.iter().copied().max_by_key(|f| {
                    score_video_format(f, MediaVideoContainer::Auto)
                });
                let best_fps = candidates
                    .iter()
                    .filter_map(|f| f.fps)
                    .max_by(|a, b| a.total_cmp(b))
                    .map(|f| f.round() as u32);

                let estimated_size_bytes = best.and_then(|b| {
                    let own = b.size_or_estimate();
                    if b.has_audio() {
                        own
                    } else {
                        match (own, best_audio_size) {
                            (Some(v), Some(a)) => Some(v.saturating_add(a)),
                            (Some(v), None) => Some(v),
                            (None, Some(a)) => Some(a),
                            (None, None) => None,
                        }
                    }
                });

                let has_mp4 = candidates.iter().any(|f| f.is_mp4_compatible_video());
                let has_webm = candidates.iter().any(|f| f.is_webm_compatible_video())
                    && webm_audio_compatible(&audio_formats, &audio_only, &candidates);

                let label = if height_field.is_none() {
                    if let Some(fps) = best_fps.filter(|&f| f > 30) {
                        format!("Maximum ({target_height}p · {fps} fps)")
                    } else {
                        format!("Maximum ({target_height}p)")
                    }
                } else if let Some(fps) = best_fps.filter(|&f| f > 30) {
                    format!("{target_height}p · {fps} fps")
                } else {
                    format!("{target_height}p")
                };

                MediaQualityOption {
                    id,
                    label,
                    height: height_field,
                    fps: best_fps,
                    estimated_size_bytes,
                    has_mp4_compatible: has_mp4,
                    has_webm_compatible: has_webm,
                }
            };

            if let Some(&top) = unique_heights.first() {
                video_qualities.push(make_option("max".to_string(), None, top));
            }
            for &h in &unique_heights {
                video_qualities.push(make_option(format!("{h}p"), Some(h), h));
            }

            if is_incomplete_metadata {
                available_containers.push(MediaVideoContainer::Auto);
            } else {
                available_containers.push(MediaVideoContainer::Auto);
                if video_formats.iter().any(|f| f.is_mp4_compatible_video()) {
                    available_containers.push(MediaVideoContainer::Mp4);
                }
                available_containers.push(MediaVideoContainer::Mkv);
                if video_formats.iter().any(|f| f.is_webm_compatible_video())
                    && webm_audio_compatible(&audio_formats, &audio_only, &video_formats)
                {
                    available_containers.push(MediaVideoContainer::Webm);
                }
            }
        }
    }

    let audio_languages: Vec<MediaAudioLanguage> = {
        let mut codes = BTreeSet::new();
        for f in &audio_formats {
            if let Some(lang) = &f.language {
                codes.insert(lang.clone());
            }
        }
        codes
            .into_iter()
            .map(|code| MediaAudioLanguage {
                label: language_display_label(&code),
                code,
            })
            .collect()
    };

    let subtitle_languages: Vec<String> = {
        let mut langs = BTreeSet::new();
        for field in ["subtitles", "automatic_captions"] {
            if let Some(map) = root.get(field).and_then(Value::as_object) {
                for (lang, tracks_val) in map {
                    if !is_valid_language_tag(lang) {
                        continue;
                    }
                    let has_supported = tracks_val
                        .as_array()
                        .is_some_and(|tracks| {
                            tracks.iter().any(|t| {
                                matches!(
                                    t.get("ext").and_then(Value::as_str),
                                    Some("vtt" | "srt" | "ass" | "ttml")
                                )
                            })
                        });
                    if has_supported {
                        langs.insert(lang.clone());
                    }
                }
            }
        }
        langs.into_iter().collect()
    };

    Ok(MediaMetadata {
        platform: resolved_platform,
        platform_name: resolved_platform.display_name().to_string(),
        source_url: safe_source_url,
        title,
        author,
        duration_seconds,
        thumbnail_url,
        is_live,
        is_incomplete_metadata,
        video_qualities,
        available_containers,
        audio_languages,
        has_subtitles: !subtitle_languages.is_empty(),
        subtitle_languages,
        playlist_items,
        is_photo_post: false,
        photo_items: Vec::new(),
        formats,
    })
}

fn parse_requested_height(quality_id: &str) -> Result<Option<u32>, MediaError> {
    let trimmed = quality_id.trim();
    if trimmed.is_empty()
        || trimmed.eq_ignore_ascii_case("max")
        || trimmed.eq_ignore_ascii_case("best")
    {
        return Ok(None);
    }
    let digits = trimmed
        .strip_suffix('p')
        .or_else(|| trimmed.strip_suffix('P'))
        .unwrap_or(trimmed);
    let height = digits
        .parse::<u32>()
        .ok()
        .filter(|&h| h > 0)
        .ok_or_else(|| MediaError::QualityUnavailable(trimmed.to_string()))?;
    Ok(Some(height))
}

/// Builds an exact `yt-dlp` format selector and post-processing plan without silent quality downgrades.
pub fn build_format_selector(
    metadata: &MediaMetadata,
    options: &MediaExportOptions,
) -> Result<FormatPlan, MediaError> {
    if let Some(lang) = &options.audio_language {
        if !is_valid_language_tag(lang)
            || !metadata.audio_languages.iter().any(|l| l.code == *lang)
        {
            return Err(MediaError::FormatUnavailable(format!(
                "audio language '{lang}' is not available"
            )));
        }
    }

    if let Some(sub) = &options.subtitle_language {
        if !is_valid_language_tag(sub) || !metadata.subtitle_languages.iter().any(|l| l == sub) {
            return Err(MediaError::FormatUnavailable(format!(
                "subtitle language '{sub}' is not available"
            )));
        }
    }

    if let Some(secs) = options.live_duration_seconds {
        if !(MIN_LIVE_DURATION_SECONDS..=MAX_LIVE_DURATION_SECONDS).contains(&secs) {
            return Err(MediaError::FormatUnavailable(format!(
                "live duration must be between {MIN_LIVE_DURATION_SECONDS} and {MAX_LIVE_DURATION_SECONDS} seconds"
            )));
        }
    }

    if options.mode == MediaDownloadMode::Audio {
        if options.audio_format == MediaAudioFormat::Mp3
            && !ALLOWED_MP3_BITRATES.contains(&options.mp3_bitrate_kbps)
        {
            return Err(MediaError::FormatUnavailable(format!(
                "unsupported MP3 bitrate {} kbps",
                options.mp3_bitrate_kbps
            )));
        }
        if options.audio_format == MediaAudioFormat::Wav {
            if let Some(rate) = options.wav_sample_rate {
                if !ALLOWED_WAV_SAMPLE_RATES.contains(&rate) {
                    return Err(MediaError::FormatUnavailable(format!(
                        "unsupported WAV sample rate {rate} Hz"
                    )));
                }
            }
            if let Some(ch) = options.wav_channels {
                if !ALLOWED_WAV_CHANNELS.contains(&ch) {
                    return Err(MediaError::FormatUnavailable(format!(
                        "unsupported WAV channel count {ch}"
                    )));
                }
            }
        }
    }

    // Filter stream list by requested audio language if specified.
    let usable_all: Vec<&MediaStreamFormat> = metadata
        .formats
        .iter()
        .filter(|f| !f.has_drm && (f.has_video() || f.has_audio()))
        .collect();

    let filtered: Vec<&MediaStreamFormat> = if let Some(lang) = &options.audio_language {
        let has_separate_audio = usable_all
            .iter()
            .any(|f| f.has_audio() && !f.has_video() && f.language.as_deref() == Some(lang));
        usable_all
            .into_iter()
            .filter(|f| {
                (f.has_audio() && f.language.as_deref() == Some(lang))
                    || (has_separate_audio && f.audio_state == MediaTrackState::Absent)
            })
            .collect()
    } else {
        usable_all
    };

    match options.mode {
        MediaDownloadMode::Video => build_video_plan(&filtered, options),
        MediaDownloadMode::Audio => build_audio_plan(&filtered, options),
    }
}

fn build_video_plan(
    formats: &[&MediaStreamFormat],
    options: &MediaExportOptions,
) -> Result<FormatPlan, MediaError> {
    let video_formats: Vec<&MediaStreamFormat> =
        formats.iter().copied().filter(|f| f.has_video()).collect();
    if video_formats.is_empty() {
        return Err(MediaError::NoMedia);
    }

    let audio_only: Vec<&MediaStreamFormat> = formats
        .iter()
        .copied()
        .filter(|f| f.has_audio() && !f.has_video())
        .collect();

    let requested_height = parse_requested_height(&options.quality_id)?;

    let with_height: Vec<&MediaStreamFormat> = video_formats
        .iter()
        .copied()
        .filter(|f| f.effective_height().is_some())
        .collect();

    // Incomplete metadata fallback (e.g. Facebook sd/hd without dimensions/codecs).
    if with_height.is_empty() {
        if let Some(h) = requested_height {
            return Err(MediaError::QualityUnavailable(format!("{h}p")));
        }
        if options.video_container != MediaVideoContainer::Auto {
            return Err(MediaError::IncompatibleContainer(
                "Platform did not report codec details; only Auto container is supported.".into(),
            ));
        }
        let best = video_formats
            .iter()
            .copied()
            .max_by(|lhs, rhs| {
                lhs.size_or_estimate()
                    .unwrap_or(0)
                    .cmp(&rhs.size_or_estimate().unwrap_or(0))
                    .then_with(|| {
                        lhs.total_bitrate
                            .unwrap_or(0.0)
                            .total_cmp(&rhs.total_bitrate.unwrap_or(0.0))
                    })
            })
            .ok_or(MediaError::NoMedia)?;

        let format_selector = if options.audio_language.is_some() {
            best.format_id.clone()
        } else {
            "bv*+ba/b".to_string()
        };

        return Ok(FormatPlan {
            format_selector,
            merge_output_format: None,
            remux_video: None,
            extract_audio: false,
            audio_format: None,
            audio_quality: None,
            postprocessor_args: Vec::new(),
            expected_extension: if best.ext.is_empty() {
                "mp4".to_string()
            } else {
                best.ext.clone()
            },
            output_container: None,
            video_format_id: Some(best.format_id.clone()),
            audio_format_id: None,
            expected_width: None,
            expected_height: None,
            expected_video_codec: best.video_codec.clone(),
            expected_audio_codec: best.audio_codec.clone(),
            expects_audio: best.has_audio(),
            estimated_size_bytes: best.size_or_estimate(),
            is_limited_metadata: true,
            is_hls: best.is_hls,
            warnings: vec![
                "Quality, codec, and container are not declared by the platform; selecting best available.".into(),
            ],
        });
    }

    let target_height = match requested_height {
        Some(h) => {
            if !with_height.iter().any(|f| f.effective_height() == Some(h)) {
                return Err(MediaError::QualityUnavailable(format!("{h}p")));
            }
            h
        }
        None => with_height
            .iter()
            .filter_map(|f| f.effective_height())
            .max()
            .ok_or(MediaError::NoMedia)?,
    };

    let at_quality: Vec<&MediaStreamFormat> = with_height
        .into_iter()
        .filter(|f| f.effective_height() == Some(target_height))
        .collect();
    if at_quality.is_empty() {
        return Err(MediaError::QualityUnavailable(format!("{target_height}p")));
    }

    let mut warnings = Vec::new();
    let (video, container) = match options.video_container {
        MediaVideoContainer::Auto => {
            let best = at_quality
                .iter()
                .copied()
                .max_by_key(|f| score_video_format(f, MediaVideoContainer::Auto))
                .ok_or(MediaError::NoMedia)?;

            if best.video_codec.is_none() || best.audio_state == MediaTrackState::Unknown {
                return Ok(build_partial_video_plan(best, &audio_only));
            }

            let audio_codec = if best.has_audio() {
                best.audio_codec.as_deref()
            } else {
                best_audio_from_pool(&audio_only, MediaAudioFormat::Original)
                    .and_then(|a| a.audio_codec.as_deref())
            };
            let chosen = if best.is_mp4_compatible_video()
                && (audio_codec.is_none() || audio_codec == Some("aac"))
            {
                MediaVideoContainer::Mp4
            } else if best.has_audio() && audio_only.is_empty() {
                if best.ext == "mp4" {
                    MediaVideoContainer::Mp4
                } else {
                    MediaVideoContainer::Mkv
                }
            } else {
                MediaVideoContainer::Mkv
            };
            (best, chosen)
        }
        MediaVideoContainer::Mp4 => {
            let best = at_quality
                .iter()
                .copied()
                .filter(|f| f.is_mp4_compatible_video())
                .max_by_key(|f| score_video_format(f, MediaVideoContainer::Mp4))
                .ok_or_else(|| {
                    MediaError::IncompatibleContainer(format!(
                        "No MP4-compatible video stream (H.264/HEVC/AV1/VP9) available for {target_height}p."
                    ))
                })?;
            (best, MediaVideoContainer::Mp4)
        }
        MediaVideoContainer::Webm => {
            let best = at_quality
                .iter()
                .copied()
                .filter(|f| f.is_webm_compatible_video())
                .max_by_key(|f| score_video_format(f, MediaVideoContainer::Webm))
                .ok_or_else(|| {
                    MediaError::IncompatibleContainer(format!(
                        "No WebM-compatible video stream (VP8/VP9/AV1) available for {target_height}p."
                    ))
                })?;
            if best.has_audio()
                && !matches!(best.audio_codec.as_deref(), Some("opus" | "vorbis"))
            {
                return Err(MediaError::IncompatibleContainer(
                    "Muxed video stream does not have Opus/Vorbis audio for WebM.".into(),
                ));
            }
            (best, MediaVideoContainer::Webm)
        }
        MediaVideoContainer::Mkv => {
            let best = at_quality
                .iter()
                .copied()
                .max_by_key(|f| score_video_format(f, MediaVideoContainer::Mkv))
                .ok_or(MediaError::NoMedia)?;
            if best.video_codec.is_none() || best.audio_state == MediaTrackState::Unknown {
                return Ok(build_partial_video_plan(best, &audio_only));
            }
            (best, MediaVideoContainer::Mkv)
        }
    };

    let audio: Option<&MediaStreamFormat> = if video.has_audio() {
        None
    } else {
        match container {
            MediaVideoContainer::Mp4 => {
                let aac = audio_only
                    .iter()
                    .copied()
                    .filter(|f| f.audio_codec.as_deref() == Some("aac"))
                    .reduce(|best, cand| {
                        let ord = cand
                            .audio_bitrate
                            .or(cand.total_bitrate)
                            .unwrap_or(0.0)
                            .total_cmp(&best.audio_bitrate.or(best.total_bitrate).unwrap_or(0.0))
                            .then_with(|| cand.size_or_estimate().cmp(&best.size_or_estimate()));
                        if ord.is_gt() { cand } else { best }
                    });
                if let Some(aac_stream) = aac {
                    Some(aac_stream)
                } else if let Some(any) =
                    best_audio_from_pool(&audio_only, MediaAudioFormat::Original)
                {
                    warnings.push(format!(
                        "Audio ({}) in MP4 may not be supported by some players.",
                        any.audio_codec.as_deref().unwrap_or("unknown")
                    ));
                    Some(any)
                } else {
                    return Err(MediaError::IncompatibleContainer(
                        "No audio stream available to merge.".into(),
                    ));
                }
            }
            MediaVideoContainer::Webm => {
                let compatible = audio_only
                    .iter()
                    .copied()
                    .filter(|f| matches!(f.audio_codec.as_deref(), Some("opus" | "vorbis")))
                    .reduce(|best, cand| {
                        let ord = cand
                            .audio_bitrate
                            .or(cand.total_bitrate)
                            .unwrap_or(0.0)
                            .total_cmp(&best.audio_bitrate.or(best.total_bitrate).unwrap_or(0.0))
                            .then_with(|| cand.size_or_estimate().cmp(&best.size_or_estimate()));
                        if ord.is_gt() { cand } else { best }
                    })
                    .ok_or_else(|| {
                        MediaError::IncompatibleContainer(
                            "No Opus/Vorbis audio stream available for WebM.".into(),
                        )
                    })?;
                Some(compatible)
            }
            MediaVideoContainer::Mkv | MediaVideoContainer::Auto => {
                let best = best_audio_from_pool(&audio_only, MediaAudioFormat::Original)
                    .ok_or_else(|| {
                        MediaError::IncompatibleContainer(
                            "No audio stream available to merge.".into(),
                        )
                    })?;
                Some(best)
            }
        }
    };

    let container_str = container.as_str().to_string();
    let requires_remux = video.ext != container_str
        || audio.is_some_and(|a| a.ext != container_str);

    if container == MediaVideoContainer::Mp4 && video.video_codec.as_deref() != Some("h264") {
        warnings.push(format!(
            "MP4 container selected with {} video codec.",
            video
                .video_codec
                .as_deref()
                .unwrap_or("unknown")
                .to_ascii_uppercase()
        ));
    }
    if video.is_portrait() {
        warnings.push(format!(
            "Vertical video: quality determined by short edge ({target_height}p)."
        ));
    }

    let format_selector = match audio {
        Some(a) => format!("{}+{}", video.format_id, a.format_id),
        None => video.format_id.clone(),
    };

    let mut postprocessor_args = Vec::new();
    if container == MediaVideoContainer::Mp4 {
        postprocessor_args.push("Merger:-movflags +faststart".to_string());
    }

    let estimated_size_bytes = match (video.size_or_estimate(), audio.and_then(|a| a.size_or_estimate())) {
        (Some(v), Some(a)) => Some(v.saturating_add(a)),
        (Some(v), None) => Some(v),
        (None, Some(a)) => Some(a),
        (None, None) => None,
    };

    let is_hls = match audio {
        Some(a) => video.is_hls && a.is_hls,
        None => video.is_hls,
    };

    Ok(FormatPlan {
        format_selector,
        merge_output_format: Some(container_str.clone()),
        remux_video: requires_remux.then_some(container_str.clone()),
        extract_audio: false,
        audio_format: None,
        audio_quality: None,
        postprocessor_args,
        expected_extension: container_str,
        output_container: Some(container),
        video_format_id: Some(video.format_id.clone()),
        audio_format_id: audio.map(|a| a.format_id.clone()),
        expected_width: video.width,
        expected_height: video.height,
        expected_video_codec: video.video_codec.clone(),
        expected_audio_codec: audio
            .and_then(|a| a.audio_codec.clone())
            .or_else(|| video.audio_codec.clone()),
        expects_audio: audio.is_some() || video.has_audio(),
        estimated_size_bytes,
        is_limited_metadata: false,
        is_hls,
        warnings,
    })
}

fn build_partial_video_plan(
    video: &MediaStreamFormat,
    audio_only: &[&MediaStreamFormat],
) -> FormatPlan {
    let audio = if video.audio_state == MediaTrackState::Absent {
        best_audio_from_pool(audio_only, MediaAudioFormat::Original)
    } else {
        None
    };
    let format_selector = match audio {
        Some(a) => format!("{}+{}", video.format_id, a.format_id),
        None => video.format_id.clone(),
    };
    let estimated_size_bytes = match (
        video.size_or_estimate(),
        audio.and_then(|a| a.size_or_estimate()),
    ) {
        (Some(v), Some(a)) => Some(v.saturating_add(a)),
        (Some(v), None) => Some(v),
        (None, Some(a)) => Some(a),
        (None, None) => None,
    };
    FormatPlan {
        format_selector,
        merge_output_format: None,
        remux_video: None,
        extract_audio: false,
        audio_format: None,
        audio_quality: None,
        postprocessor_args: Vec::new(),
        expected_extension: if video.ext.is_empty() {
            "mp4".to_string()
        } else {
            video.ext.clone()
        },
        output_container: None,
        video_format_id: Some(video.format_id.clone()),
        audio_format_id: audio.map(|a| a.format_id.clone()),
        expected_width: video.width,
        expected_height: video.height,
        expected_video_codec: video.video_codec.clone(),
        expected_audio_codec: audio
            .and_then(|a| a.audio_codec.clone())
            .or_else(|| video.audio_codec.clone()),
        expects_audio: audio.is_some() || video.has_audio(),
        estimated_size_bytes,
        is_limited_metadata: true,
        is_hls: video.is_hls,
        warnings: vec!["Technical details are incomplete: yt-dlp will choose the container.".into()],
    }
}

fn build_audio_plan(
    formats: &[&MediaStreamFormat],
    options: &MediaExportOptions,
) -> Result<FormatPlan, MediaError> {
    let audio_only: Vec<&MediaStreamFormat> = formats
        .iter()
        .copied()
        .filter(|f| f.has_audio() && !f.has_video())
        .collect();
    let audio_all: Vec<&MediaStreamFormat> =
        formats.iter().copied().filter(|f| f.has_audio()).collect();

    let pool = if audio_only.is_empty() {
        &audio_all
    } else {
        &audio_only
    };
    let selected = best_audio_from_pool(pool, options.audio_format).ok_or(MediaError::NoMedia)?;

    let mut extract_audio = false;
    let mut audio_format = None;
    let mut audio_quality = None;
    let mut postprocessor_args = Vec::new();
    let mut warnings = Vec::new();
    let expected_extension: String;

    match options.audio_format {
        MediaAudioFormat::Original => {
            expected_extension = if selected.ext.is_empty() {
                "m4a".to_string()
            } else {
                selected.ext.clone()
            };
            if selected.has_video() {
                extract_audio = true;
                audio_format = Some("best".to_string());
            }
        }
        MediaAudioFormat::Mp3 => {
            extract_audio = true;
            audio_format = Some("mp3".to_string());
            audio_quality = Some(format!("{}K", options.mp3_bitrate_kbps));
            expected_extension = "mp3".to_string();
        }
        MediaAudioFormat::M4a => {
            expected_extension = "m4a".to_string();
            let already_native_m4a = !selected.has_video()
                && (selected.audio_codec.as_deref() == Some("aac") || selected.ext == "m4a");
            if !already_native_m4a {
                extract_audio = true;
                audio_format = Some("m4a".to_string());
                audio_quality = Some("0".to_string());
            }
        }
        MediaAudioFormat::Flac => {
            extract_audio = true;
            audio_format = Some("flac".to_string());
            expected_extension = "flac".to_string();
        }
        MediaAudioFormat::Wav => {
            extract_audio = true;
            audio_format = Some("wav".to_string());
            expected_extension = "wav".to_string();
            let mut wav_args = String::from("-rf64 auto");
            if let Some(rate) = options.wav_sample_rate {
                wav_args.push_str(&format!(" -ar {rate}"));
            }
            if let Some(ch) = options.wav_channels {
                wav_args.push_str(&format!(" -ac {ch}"));
            }
            postprocessor_args.push(format!("ExtractAudio+ffmpeg_o:{wav_args}"));
        }
    }

    if extract_audio {
        warnings.push(format!(
            "Audio will be converted to {}.",
            expected_extension.to_ascii_uppercase()
        ));
    }

    Ok(FormatPlan {
        format_selector: selected.format_id.clone(),
        merge_output_format: None,
        remux_video: None,
        extract_audio,
        audio_format,
        audio_quality,
        postprocessor_args,
        expected_extension,
        output_container: None,
        video_format_id: None,
        audio_format_id: Some(selected.format_id.clone()),
        expected_width: None,
        expected_height: None,
        expected_video_codec: None,
        expected_audio_codec: selected.audio_codec.clone(),
        expects_audio: true,
        estimated_size_bytes: selected.size_or_estimate(),
        is_limited_metadata: false,
        is_hls: selected.is_hls,
        warnings,
    })
}
