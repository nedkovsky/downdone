//! Media platform resolver, metadata parser, cache, cookie store, and yt-dlp engine (W3).

pub mod cache;
pub mod cookies;
pub mod engine;
pub mod metadata;
pub mod photo;
pub mod platforms;
pub mod service;

use thiserror::Error;

/// Errors returned by media URL classification, probing, cookies, and downloads.
#[derive(Debug, Clone, PartialEq, Eq, Error)]
pub enum MediaError {
    #[error("This platform is not supported for video downloads.")]
    UnsupportedPlatform,
    #[error("Invalid media URL: {0}")]
    InvalidUrl(String),
    #[error("This live broadcast has not started yet.")]
    LiveUpcoming,
    #[error("No downloadable media was found at this URL.")]
    NoMedia,
    #[error("This {} post requires sign-in. Import cookies for this platform.", .0.display_name())]
    AuthenticationRequired(MediaPlatform),
    #[error("Media is unavailable: {0}")]
    Unavailable(String),
    #[error("Failed to parse media metadata: {0}")]
    MetadataInvalid(String),
    #[error("Required media component is unavailable: {0}")]
    ToolUnavailable(String),
    #[error("Selected quality {0} is no longer available; automatic downgrade is disabled.")]
    QualityUnavailable(String),
    #[error("Selected container is incompatible with available streams: {0}")]
    IncompatibleContainer(String),
    #[error("Selected format is unavailable: {0}")]
    FormatUnavailable(String),
    #[error("yt-dlp failed: {0}")]
    DownloadFailed(String),
    #[error("yt-dlp reported success, but the output file was not found.")]
    OutputMissing,
    #[error("Output file resolved outside the job working directory.")]
    OutputOutsideWorkingDirectory,
    #[error("Destination file already exists: {0}")]
    DestinationExists(String),
    #[error("Output file failed verification: {0}")]
    FileVerificationFailed(String),
    #[error("Cookies file rejected: {0}")]
    CookiesInvalid(String),
    #[error("Secret store error: {0}")]
    Store(String),
    #[error("I/O error: {0}")]
    Io(String),
}

impl MediaError {
    pub fn is_format_unavailable(&self) -> bool {
        matches!(self, Self::FormatUnavailable(_))
    }
}

pub use cache::{MediaCacheKey, MediaMetadataCache};
pub use cookies::{MediaCookieStore, TempCookieFile};
pub use engine::{
    MediaProgressEvent, MediaProgressParser, ProbedMedia, ProbedMediaStream, YtdlpDownloadEngine,
};
pub use metadata::{
    build_format_selector, parse_ytdlp_json, FormatPlan, MediaAudioFormat, MediaAudioLanguage,
    MediaDownloadMode, MediaExportOptions, MediaMetadata, MediaPlaylistItem, MediaQualityOption,
    MediaStreamFormat, MediaTrackState, MediaVideoContainer,
};
pub use photo::{
    detect_image_extension, download_photo_item, load_photo_post, parse_photo_post_html,
    supports_photo_post_url, PhotoPost, PhotoPostItem, MAX_PHOTO_HTML_BYTES, MAX_PHOTO_IMAGE_BYTES,
    MAX_PHOTO_REDIRECTS,
};
pub use platforms::{classify_media_url, MediaPlatform, MediaPlatformMatch, MediaUrlKind};
pub use service::{
    build_hardened_ytdlp_args, classify_ytdlp_error, sanitize_error_message, MediaProxyFactory,
    MediaProxyFuture, MediaProxyGuard, MediaService, MediaToolPaths, YtdlpArgsConfig,
};
