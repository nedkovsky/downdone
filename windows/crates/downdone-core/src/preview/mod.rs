pub mod cache;
pub mod decoder;
pub mod reader;
pub mod service;

use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use std::path::{Path, PathBuf};

pub const MAX_AUTO_IMAGE_BYTES: u64 = 25 * 1024 * 1024;
pub const MAX_AUTO_PDF_BYTES: u64 = 50 * 1024 * 1024;
pub const MAX_PREVIEW_DIMENSION: u32 = 2560;
pub const MAX_DISK_CACHE_BYTES: u64 = 500 * 1024 * 1024;
pub const MAX_CONCURRENT_REQUESTS: usize = 2;
pub const PREFETCH_RADIUS: usize = 1;
pub const PARTIAL_READ_BUDGET_BYTES: usize = 512 * 1024;
pub const MAX_EMBEDDED_READ_BYTES: u64 = 2 * 1024 * 1024;
pub const MAX_PROVIDER_THUMBNAIL_BYTES: usize = 12 * 1024 * 1024;
pub const MAX_SOURCE_IMAGE_PIXELS: u64 = 64_000_000;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum PreviewMediaKind {
    Image,
    RawImage,
    Pdf,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum PreviewFormat {
    Jpeg,
    Png,
    Webp,
    Gif,
    Heic,
    Heif,
    Tiff,
    Pdf,
    Raw,
}

impl PreviewFormat {
    pub fn kind(self) -> PreviewMediaKind {
        match self {
            Self::Pdf => PreviewMediaKind::Pdf,
            Self::Raw => PreviewMediaKind::RawImage,
            Self::Jpeg
            | Self::Png
            | Self::Webp
            | Self::Gif
            | Self::Heic
            | Self::Heif
            | Self::Tiff => PreviewMediaKind::Image,
        }
    }

    pub fn max_auto_load_bytes(self) -> u64 {
        match self.kind() {
            PreviewMediaKind::Pdf => MAX_AUTO_PDF_BYTES,
            PreviewMediaKind::Image | PreviewMediaKind::RawImage => MAX_AUTO_IMAGE_BYTES,
        }
    }

    pub fn mime_type(self) -> &'static str {
        match self {
            Self::Jpeg => "image/jpeg",
            Self::Png => "image/png",
            Self::Webp => "image/webp",
            Self::Gif => "image/gif",
            Self::Heic => "image/heic",
            Self::Heif => "image/heif",
            Self::Tiff => "image/tiff",
            Self::Pdf => "application/pdf",
            Self::Raw => "image/x-raw",
        }
    }

    pub fn from_name(file_name: &str, mime_type: Option<&str>) -> Option<Self> {
        let ext = Path::new(file_name)
            .extension()
            .and_then(|e| e.to_str())
            .map(|e| e.to_ascii_lowercase());
        if let Some(ext) = ext.as_deref() {
            let matched = match ext {
                "jpg" | "jpeg" | "jpe" | "jfif" => Some(Self::Jpeg),
                "png" => Some(Self::Png),
                "webp" => Some(Self::Webp),
                "gif" => Some(Self::Gif),
                "heic" => Some(Self::Heic),
                "heif" | "hif" => Some(Self::Heif),
                "tif" | "tiff" => Some(Self::Tiff),
                "pdf" => Some(Self::Pdf),
                "cr2" | "cr3" | "nef" | "arw" | "dng" | "raf" | "rw2" | "orf" | "pef"
                | "srw" | "sr2" => Some(Self::Raw),
                _ => None,
            };
            if matched.is_some() {
                return matched;
            }
        }
        let mime = mime_type
            .and_then(|m| m.split(';').next())
            .map(|m| m.trim().to_ascii_lowercase())?;
        match mime.as_str() {
            "image/jpeg" | "image/jpg" => Some(Self::Jpeg),
            "image/png" => Some(Self::Png),
            "image/webp" => Some(Self::Webp),
            "image/gif" => Some(Self::Gif),
            "image/heic" => Some(Self::Heic),
            "image/heif" => Some(Self::Heif),
            "image/tiff" => Some(Self::Tiff),
            "application/pdf" => Some(Self::Pdf),
            other if other.starts_with("image/x-")
                && (other.contains("raw")
                    || other.contains("dng")
                    || other.contains("nef")
                    || other.contains("cr2")) =>
            {
                Some(Self::Raw)
            }
            _ => None,
        }
    }

    pub fn sniff(bytes: &[u8]) -> Option<Self> {
        if bytes.len() < 4 {
            return None;
        }
        if bytes.starts_with(&[0xFF, 0xD8, 0xFF]) {
            return Some(Self::Jpeg);
        }
        if bytes.starts_with(&[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) {
            return Some(Self::Png);
        }
        if bytes.starts_with(b"GIF87a") || bytes.starts_with(b"GIF89a") {
            return Some(Self::Gif);
        }
        if bytes.len() >= 12 && &bytes[0..4] == b"RIFF" && &bytes[8..12] == b"WEBP" {
            return Some(Self::Webp);
        }
        let mut idx = 0usize;
        if bytes.starts_with(&[0xEF, 0xBB, 0xBF]) {
            idx = 3;
        }
        let scan_end = bytes.len().min(128);
        while idx < scan_end && matches!(bytes[idx], b' ' | b'\t' | b'\r' | b'\n') {
            idx += 1;
        }
        if bytes.get(idx..idx + 5) == Some(b"%PDF-") {
            return Some(Self::Pdf);
        }
        if bytes.starts_with(b"FUJIFILMCCD-RAW") {
            return Some(Self::Raw);
        }
        if bytes.len() >= 12 && &bytes[4..8] == b"ftyp" {
            match &bytes[8..12] {
                b"heic" | b"heix" | b"hevc" | b"hevx" => return Some(Self::Heic),
                b"mif1" | b"msf1" => return Some(Self::Heif),
                b"crx " => return Some(Self::Raw),
                _ => {}
            }
        }
        if bytes.starts_with(&[0x49, 0x49, 0x52, 0x4F])
            || bytes.starts_with(&[0x49, 0x49, 0x55, 0x00])
        {
            return Some(Self::Raw);
        }
        if bytes.starts_with(&[0x49, 0x49, 0x2A, 0x00])
            || bytes.starts_with(&[0x4D, 0x4D, 0x00, 0x2A])
        {
            if bytes.len() >= 10 && &bytes[8..10] == b"CR" {
                return Some(Self::Raw);
            }
            return Some(Self::Tiff);
        }
        None
    }

    pub fn is_actual_format_safe(bytes: &[u8], expected: PreviewMediaKind) -> bool {
        let Some(detected) = Self::sniff(bytes) else {
            return false;
        };
        match expected {
            PreviewMediaKind::Pdf => detected == Self::Pdf,
            PreviewMediaKind::Image => detected.kind() == PreviewMediaKind::Image,
            PreviewMediaKind::RawImage => {
                matches!(
                    detected.kind(),
                    PreviewMediaKind::Image | PreviewMediaKind::RawImage
                )
            }
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RemoteFileTarget {
    Cloud {
        account_id: String,
        provider_id: String,
        remote_name: String,
        path: String,
        item_id: Option<String>,
        known_size: Option<u64>,
        known_modified: Option<DateTime<Utc>>,
    },
    ICloud {
        account_id: String,
        root_dir: PathBuf,
        relative_path: String,
        known_size: Option<u64>,
        known_modified: Option<DateTime<Utc>>,
    },
    Local {
        path: PathBuf,
        account_id: String,
        known_size: Option<u64>,
        known_modified: Option<DateTime<Utc>>,
    },
    Http {
        url: String,
        account_id: String,
        headers: Vec<(String, String)>,
        allow_loopback_for_testing: bool,
    },
}

impl RemoteFileTarget {
    pub fn provider_key(&self) -> &str {
        match self {
            Self::Cloud { provider_id, .. } => provider_id.as_str(),
            Self::ICloud { .. } => "icloud-drive",
            Self::Local { .. } => "local",
            Self::Http { .. } => "http",
        }
    }

    pub fn account_key(&self) -> &str {
        match self {
            Self::Cloud { account_id, .. }
            | Self::ICloud { account_id, .. }
            | Self::Local { account_id, .. }
            | Self::Http { account_id, .. } => account_id.as_str(),
        }
    }

    pub fn normalized_path(&self) -> String {
        match self {
            Self::Cloud { path, .. } | Self::ICloud { relative_path: path, .. } => {
                path.trim_matches('/').to_string()
            }
            Self::Local { path, .. } => path.to_string_lossy().into_owned(),
            Self::Http { url, .. } => url.clone(),
        }
    }

    pub fn supports_provider_thumbnail(&self) -> bool {
        matches!(
            self,
            Self::Cloud { provider_id, .. }
            if matches!(
                provider_id.as_str(),
                "yandex-disk" | "google-drive" | "dropbox" | "onedrive"
            )
        )
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum RangeSupportState {
    Confirmed,
    Unsupported,
    Unknown,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum RemoteVersionTokenKind {
    StrongETag,
    RevisionId,
    ContentHash,
    LocalInodeMtime,
    CompositeStrong,
    WeakOrFallback,
    None,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RemoteVersionToken {
    pub kind: RemoteVersionTokenKind,
    pub value: String,
}

impl RemoteVersionToken {
    pub fn none() -> Self {
        Self {
            kind: RemoteVersionTokenKind::None,
            value: String::new(),
        }
    }

    pub fn is_strong(&self) -> bool {
        !matches!(
            self.kind,
            RemoteVersionTokenKind::WeakOrFallback | RemoteVersionTokenKind::None
        ) && !self.value.trim().is_empty()
    }

    pub fn matches(&self, other: &Self) -> bool {
        self.is_strong() && other.is_strong() && self.value == other.value
    }

    pub fn is_weak_etag(raw: &str) -> bool {
        let trimmed = raw.trim();
        trimmed.is_empty() || trimmed.starts_with("W/") || trimmed.starts_with("w/")
    }

    pub fn strong_etag(raw: &str) -> Self {
        let trimmed = raw.trim();
        if Self::is_weak_etag(trimmed) {
            Self::weak_or_fallback(trimmed)
        } else {
            Self {
                kind: RemoteVersionTokenKind::StrongETag,
                value: trimmed.to_string(),
            }
        }
    }

    pub fn revision_id(raw: &str) -> Self {
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            Self::none()
        } else {
            Self {
                kind: RemoteVersionTokenKind::RevisionId,
                value: trimmed.to_string(),
            }
        }
    }

    pub fn content_hash(raw: &str) -> Self {
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            Self::none()
        } else {
            Self {
                kind: RemoteVersionTokenKind::ContentHash,
                value: trimmed.to_string(),
            }
        }
    }

    pub fn local_inode_mtime(raw: &str) -> Self {
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            Self::none()
        } else {
            Self {
                kind: RemoteVersionTokenKind::LocalInodeMtime,
                value: trimmed.to_string(),
            }
        }
    }

    pub fn composite_strong(raw: &str) -> Self {
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            Self::none()
        } else {
            Self {
                kind: RemoteVersionTokenKind::CompositeStrong,
                value: trimmed.to_string(),
            }
        }
    }

    pub fn weak_or_fallback(raw: &str) -> Self {
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            Self::none()
        } else {
            Self {
                kind: RemoteVersionTokenKind::WeakOrFallback,
                value: trimmed.to_string(),
            }
        }
    }

    pub fn from_http_headers(
        etag: Option<&str>,
        last_modified: Option<&str>,
        size: Option<u64>,
    ) -> Self {
        if let Some(etag_raw) = etag.map(str::trim).filter(|s| !s.is_empty()) {
            if !Self::is_weak_etag(etag_raw) {
                return Self::strong_etag(&format!("etag={etag_raw}"));
            }
            let mut weak = vec![format!("etag={etag_raw}")];
            if let Some(lm) = last_modified.map(str::trim).filter(|s| !s.is_empty()) {
                weak.push(format!("lm={lm}"));
            }
            if let Some(s) = size {
                weak.push(format!("s={s}"));
            }
            return Self::weak_or_fallback(&weak.join(";"));
        }
        let mut weak = Vec::new();
        if let Some(lm) = last_modified.map(str::trim).filter(|s| !s.is_empty()) {
            weak.push(format!("lm={lm}"));
        }
        if let Some(s) = size {
            weak.push(format!("s={s}"));
        }
        if weak.is_empty() {
            Self::weak_or_fallback("http")
        } else {
            Self::weak_or_fallback(&weak.join(";"))
        }
    }

    pub fn from_rclone_metadata(
        hashes: &std::collections::BTreeMap<String, String>,
        id: Option<&str>,
        modified: Option<DateTime<Utc>>,
        size: Option<u64>,
    ) -> Self {
        let mut strong = Vec::new();
        for (k, v) in hashes {
            let trimmed = v.trim();
            if !trimmed.is_empty() {
                strong.push(format!("{k}={trimmed}"));
            }
        }
        if !strong.is_empty() {
            if let Some(s) = size {
                strong.push(format!("s={s}"));
            }
            return if strong.len() == 1 {
                Self::content_hash(&strong[0])
            } else {
                Self::composite_strong(&strong.join(";"))
            };
        }
        if let (Some(id_val), Some(m), Some(s)) = (
            id.map(str::trim).filter(|v| !v.is_empty()),
            modified,
            size,
        ) {
            return Self::composite_strong(&format!(
                "id={id_val};m={};s={s}",
                m.timestamp_millis()
            ));
        }
        let mut weak = Vec::new();
        if let Some(id_val) = id.map(str::trim).filter(|v| !v.is_empty()) {
            weak.push(format!("id={id_val}"));
        }
        if let Some(m) = modified {
            weak.push(format!("m={}", m.timestamp_millis()));
        }
        if let Some(s) = size {
            weak.push(format!("s={s}"));
        }
        if weak.is_empty() {
            Self::weak_or_fallback("cloud")
        } else {
            Self::weak_or_fallback(&weak.join(";"))
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RemoteSourceCapabilities {
    pub exact_size: Option<u64>,
    pub range_support: RangeSupportState,
    pub tail_read_supported: bool,
    pub version_token: RemoteVersionToken,
    pub efficiency_verified: bool,
    pub reason: Option<String>,
}

impl RemoteSourceCapabilities {
    pub fn supports_selective_archive_read(&self) -> bool {
        self.exact_size.is_some()
            && self.range_support == RangeSupportState::Confirmed
            && self.tail_read_supported
            && self.version_token.is_strong()
            && self.efficiency_verified
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RemoteFileMetadata {
    pub size: Option<u64>,
    pub range_support: RangeSupportState,
    pub supports_range: bool,
    pub version_id: String,
    pub version_token: RemoteVersionToken,
    pub capabilities: RemoteSourceCapabilities,
    pub supports_provider_thumbnail: bool,
    pub is_evicted_placeholder: bool,
    pub provider_file_id: Option<String>,
    pub mime_type: Option<String>,
    pub modified: Option<DateTime<Utc>>,
}

#[derive(Debug, Clone)]
pub struct RemoteReadResult {
    pub data: Vec<u8>,
    pub offset: Option<u64>,
    pub bytes_transferred: u64,
    pub total_size: Option<u64>,
    pub version_id: String,
    pub version_token: RemoteVersionToken,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TransferMetrics {
    pub requests_count: usize,
    pub bytes_transferred: u64,
    pub range_bytes_requested: u64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum PreviewSourceTier {
    Cache,
    ProviderThumbnail,
    EmbeddedThumbnail,
    PartialRead,
    FullDownload,
    LocalDirect,
}

#[derive(Debug, thiserror::Error)]
pub enum PreviewError {
    #[error("preview is not available for \"{0}\"")]
    UnsupportedFormat(String),
    #[error("file size ({size} bytes) exceeds automatic preview limit ({limit} bytes)")]
    FileTooLarge { size: u64, limit: u64 },
    #[error("server ignored the range request and tried to send the full file")]
    RangeIgnoredFullResponse,
    #[error("server returned an invalid byte range header: {0}")]
    InvalidContentRange(String),
    #[error("server returned fewer bytes than requested ({actual} of {expected})")]
    TruncatedResponse { expected: usize, actual: usize },
    #[error("file version changed in cloud storage (expected {expected}, got {actual})")]
    VersionMismatch { expected: String, actual: String },
    #[error("selective range reads are not supported: {0}")]
    RangeUnsupported(String),
    #[error("preview read exceeded the {0} byte safety limit")]
    ReadLimitExceeded(u64),
    #[error("file appears corrupted and cannot be previewed: {0}")]
    CorruptedFile(String),
    #[error("this PDF document is password-protected")]
    PasswordProtected,
    #[error("cloud placeholder requires confirmation before downloading")]
    EvictedPlaceholder { size: Option<u64> },
    #[error("file is unavailable: {0}")]
    OfflineOrUnavailable(String),
    #[error("authorization is required: {0}")]
    AuthorizationRequired(String),
    #[error("preview cancelled")]
    Cancelled,
}
