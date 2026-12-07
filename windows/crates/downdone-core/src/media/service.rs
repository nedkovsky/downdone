use crate::media::{
    cache::MediaMetadataCache,
    cookies::{ensure_private_dir, MediaCookieStore},
    metadata::{parse_ytdlp_json, MediaMetadata, MAX_METADATA_JSON_BYTES},
    photo::{load_photo_post, supports_photo_post_url},
    platforms::{classify_media_url, youtube_channel_listing_url, MediaPlatform, MediaUrlKind},
    MediaError,
};
use std::{
    future::Future,
    path::{Path, PathBuf},
    pin::Pin,
    process::Stdio,
    sync::Arc,
    time::Duration,
};
use tokio::{io::AsyncReadExt, process::Command};
use uuid::Uuid;

pub const DEFAULT_PROBE_TIMEOUT: Duration = Duration::from_secs(60);
const MAX_STDERR_BYTES: usize = 1024 * 1024;

#[cfg(windows)]
pub(crate) const CREATE_NO_WINDOW: u32 = 0x0800_0000;

/// Absolute paths to bundled/resolved media binaries.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MediaToolPaths {
    pub yt_dlp: PathBuf,
    pub ffmpeg: Option<PathBuf>,
    pub ffprobe: Option<PathBuf>,
    pub quickjs: Option<PathBuf>,
}

impl MediaToolPaths {
    pub fn ffmpeg_location(&self) -> Option<PathBuf> {
        self.ffmpeg.as_ref().map(|path| {
            path.parent()
                .filter(|p| !p.as_os_str().is_empty())
                .map(Path::to_path_buf)
                .unwrap_or_else(|| path.clone())
        })
    }
}

/// RAII guard keeping an injected proxy (e.g. `SafeHttpProxy`) alive for the duration of a
/// `yt-dlp` process.
pub struct MediaProxyGuard {
    proxy_url: String,
    _cleanup: Option<Box<dyn Send + Sync>>,
}

impl MediaProxyGuard {
    pub fn new(proxy_url: impl Into<String>) -> Self {
        Self {
            proxy_url: proxy_url.into(),
            _cleanup: None,
        }
    }

    pub fn with_cleanup<T: Send + Sync + 'static>(
        proxy_url: impl Into<String>,
        cleanup: T,
    ) -> Self {
        Self {
            proxy_url: proxy_url.into(),
            _cleanup: Some(Box::new(cleanup)),
        }
    }

    pub fn proxy_url(&self) -> &str {
        &self.proxy_url
    }
}

pub type MediaProxyFuture =
    Pin<Box<dyn Future<Output = Result<MediaProxyGuard, MediaError>> + Send>>;
pub type MediaProxyFactory = Arc<dyn Fn() -> MediaProxyFuture + Send + Sync>;

/// Parameters for building hardened `yt-dlp` CLI arguments.
#[derive(Debug, Clone)]
pub struct YtdlpArgsConfig<'a> {
    pub tools: &'a MediaToolPaths,
    pub proxy_url: Option<&'a str>,
    pub cookie_file: Option<&'a Path>,
    pub is_live: bool,
    pub no_playlist: bool,
    pub extra_args: &'a [String],
    pub url: &'a str,
}

/// Builds hardened `yt-dlp` arguments with strict isolation flags and `--` separator before URL.
pub fn build_hardened_ytdlp_args(config: &YtdlpArgsConfig<'_>) -> Vec<String> {
    let mut args = vec![
        "--ignore-config".to_string(),
        "--no-config-locations".to_string(),
        "--no-plugin-dirs".to_string(),
        "--no-remote-components".to_string(),
        "--no-cache-dir".to_string(),
        "--no-warnings".to_string(),
        "--no-mark-watched".to_string(),
        "--socket-timeout".to_string(),
        "20".to_string(),
        "--retries".to_string(),
        "3".to_string(),
        "--fragment-retries".to_string(),
        "3".to_string(),
        "--downloader".to_string(),
        if config.is_live {
            "ffmpeg".to_string()
        } else {
            "native".to_string()
        },
        "--no-js-runtimes".to_string(),
    ];

    if !config.is_live
        && !config
            .extra_args
            .iter()
            .any(|a| matches!(a.as_str(), "--no-download" | "--skip-download"))
    {
        // Abort VOD HLS/DASH downloads instead of silently skipping unavailable fragments.
        args.push("--abort-on-unavailable-fragment".to_string());
    }

    if config.no_playlist {
        args.push("--no-playlist".to_string());
    }

    if let Some(qjs) = &config.tools.quickjs {
        args.push("--js-runtimes".to_string());
        args.push(format!("quickjs:{}", qjs.display()));
    }

    if let Some(ffmpeg_loc) = config.tools.ffmpeg_location() {
        args.push("--ffmpeg-location".to_string());
        args.push(ffmpeg_loc.to_string_lossy().into_owned());
    }

    if let Some(proxy) = config.proxy_url {
        args.push("--proxy".to_string());
        args.push(proxy.to_string());
        args.push("--geo-verification-proxy".to_string());
        args.push(proxy.to_string());
    }

    if let Some(cookies) = config.cookie_file {
        args.push("--cookies".to_string());
        args.push(cookies.to_string_lossy().into_owned());
    }

    args.extend(config.extra_args.iter().cloned());
    args.push("--".to_string());
    args.push(config.url.to_string());
    args
}

/// Temporary isolated HOME/XDG directory for a single `yt-dlp` execution, removed on drop.
pub(crate) struct IsolatedYtdlpEnv {
    root: PathBuf,
    config: PathBuf,
    cache: PathBuf,
}

impl IsolatedYtdlpEnv {
    pub(crate) fn create(base_temp: &Path) -> Result<Self, MediaError> {
        let root = base_temp.join(format!("DownDone-ytdlp-{}", Uuid::new_v4()));
        let config = root.join("config");
        let cache = root.join("cache");
        ensure_private_dir(&root)?;
        ensure_private_dir(&config)?;
        ensure_private_dir(&cache)?;
        Ok(Self {
            root,
            config,
            cache,
        })
    }

    pub(crate) fn root(&self) -> &Path {
        &self.root
    }

    pub(crate) fn apply(&self, cmd: &mut Command, tools: &MediaToolPaths, proxy_url: Option<&str>) {
        cmd.env("HOME", &self.root)
            .env("XDG_CONFIG_HOME", &self.config)
            .env("XDG_CACHE_HOME", &self.cache)
            .env("PYTHONNOUSERSITE", "1")
            .env("PYTHONUNBUFFERED", "1")
            .env("NO_COLOR", "1");

        if let Some(ffmpeg_dir) = tools.ffmpeg_location() {
            let current_path = std::env::var_os("PATH").unwrap_or_default();
            let mut paths = vec![ffmpeg_dir];
            paths.extend(std::env::split_paths(&current_path));
            if let Ok(joined) = std::env::join_paths(paths) {
                cmd.env("PATH", joined);
            }
        }

        if let Some(proxy) = proxy_url {
            cmd.env("http_proxy", proxy)
                .env("https_proxy", proxy)
                .env("HTTP_PROXY", proxy)
                .env("HTTPS_PROXY", proxy)
                .env("no_proxy", "")
                .env("NO_PROXY", "");
        }
    }
}

impl Drop for IsolatedYtdlpEnv {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.root);
    }
}

pub(crate) fn apply_no_window(cmd: &mut Command) {
    #[cfg(windows)]
    {
        cmd.creation_flags(CREATE_NO_WINDOW);
    }
    #[cfg(not(windows))]
    {
        let _ = cmd;
    }
}

/// Reads from an async reader up to `limit` bytes; returns `(bytes, exceeded)`.
pub(crate) async fn read_bounded<R: tokio::io::AsyncRead + Unpin>(
    mut reader: R,
    limit: usize,
) -> std::io::Result<(Vec<u8>, bool)> {
    let mut out = Vec::new();
    let mut buf = [0u8; 8192];
    let mut exceeded = false;
    loop {
        let n = reader.read(&mut buf).await?;
        if n == 0 {
            break;
        }
        if !exceeded {
            let remaining = limit.saturating_sub(out.len());
            if n <= remaining {
                out.extend_from_slice(&buf[..n]);
            } else {
                out.extend_from_slice(&buf[..remaining]);
                exceeded = true;
            }
        }
    }
    Ok((out, exceeded))
}

/// Sanitizes error output from `yt-dlp` by stripping URLs and sensitive credential tokens.
pub fn sanitize_error_message(raw: &str) -> String {
    let lines: Vec<&str> = raw
        .lines()
        .map(str::trim)
        .filter(|l| !l.is_empty())
        .collect();
    let selected = lines
        .iter()
        .rev()
        .find(|l| l.to_ascii_lowercase().starts_with("error:"))
        .or_else(|| lines.last())
        .copied()
        .unwrap_or("");

    let stripped_urls = redact_urls(selected);
    let stripped_secrets = redact_secret_fields(&stripped_urls);

    let mut out = stripped_secrets;
    if out.chars().count() > 300 {
        out = out.chars().take(300).collect();
        out.push('…');
    }
    out
}

fn redact_urls(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    let mut rest = input;
    while let Some(pos) = find_http_scheme(rest) {
        out.push_str(&rest[..pos]);
        out.push_str("<link>");
        let after = &rest[pos..];
        let end = after
            .find(|c: char| c.is_whitespace() || matches!(c, '"' | '\'' | '<' | '>'))
            .unwrap_or(after.len());
        rest = &after[end..];
    }
    out.push_str(rest);
    out
}

fn find_http_scheme(s: &str) -> Option<usize> {
    let lower = s.to_ascii_lowercase();
    let a = lower.find("https://");
    let b = lower.find("http://");
    match (a, b) {
        (Some(x), Some(y)) => Some(x.min(y)),
        (Some(x), None) => Some(x),
        (None, Some(y)) => Some(y),
        (None, None) => None,
    }
}

fn redact_secret_fields(input: &str) -> String {
    let mut result = String::with_capacity(input.len());
    let tokens: Vec<&str> = input.split_whitespace().collect();
    let mut skip_next = false;
    for (idx, tok) in tokens.iter().enumerate() {
        if idx > 0 {
            result.push(' ');
        }
        if skip_next {
            result.push_str("***");
            skip_next = false;
            continue;
        }
        let lower = tok.to_ascii_lowercase();
        if let Some(sep_pos) = lower.find(|c| c == '=' || c == ':') {
            let key = &lower[..sep_pos];
            if matches!(key, "cookie" | "authorization" | "token") {
                result.push_str(&tok[..=sep_pos]);
                if sep_pos + 1 < tok.len() {
                    result.push_str("***");
                } else {
                    skip_next = true;
                }
                continue;
            }
        }
        result.push_str(tok);
    }
    result
}

/// Classifies `yt-dlp` stderr/stdout into domain `MediaError` variants.
pub fn classify_ytdlp_error(stderr: &str, stdout: &str, platform: MediaPlatform) -> MediaError {
    let combined = format!("{stderr}\n{stdout}").to_ascii_lowercase();

    if combined.contains("private video")
        || combined.contains("login required")
        || combined.contains("sign in")
        || combined.contains("log in")
        || combined.contains("requires authentication")
        || combined.contains("use --cookies")
        || combined.contains("cookies-from-browser")
        || combined.contains("account credentials")
        || combined.contains("this video is only available")
        || combined.contains("http error 401")
        || combined.contains("http error 403")
    {
        return MediaError::AuthenticationRequired(platform);
    }

    if combined.contains("drm") {
        return MediaError::Unavailable("This post is DRM-protected and cannot be downloaded.".into());
    }

    if combined.contains("not available in your country")
        || combined.contains("geo restricted")
        || combined.contains("geo-restricted")
    {
        return MediaError::Unavailable("This post is not available in your region.".into());
    }

    if combined.contains("live event will begin")
        || combined.contains("will begin in")
        || combined.contains("premieres in")
    {
        return MediaError::LiveUpcoming;
    }

    if combined.contains("requested format is not available")
        || combined.contains("requested format not available")
        || combined.contains("format is not available")
        || combined.contains("no such format")
    {
        return MediaError::FormatUnavailable(sanitize_error_message(stderr));
    }

    if combined.contains("unsupported url") || combined.contains("no video formats found") {
        return MediaError::NoMedia;
    }

    if combined.contains("video unavailable")
        || combined.contains("has been removed")
        || combined.contains("has been deleted")
        || combined.contains("does not exist")
        || combined.contains("http error 404")
    {
        return MediaError::Unavailable("This post has been removed or is unavailable.".into());
    }

    MediaError::DownloadFailed(sanitize_error_message(stderr))
}

/// High-level media probing service backed by `yt-dlp`, `MediaCookieStore`, and `MediaMetadataCache`.
pub struct MediaService {
    tools: MediaToolPaths,
    cookies: Arc<MediaCookieStore>,
    cache: Arc<MediaMetadataCache>,
    proxy_factory: Option<MediaProxyFactory>,
    temp_root: PathBuf,
    probe_timeout: Duration,
}

impl MediaService {
    pub fn new(
        tools: MediaToolPaths,
        cookies: Arc<MediaCookieStore>,
        cache: Arc<MediaMetadataCache>,
    ) -> Self {
        Self {
            tools,
            cookies,
            cache,
            proxy_factory: None,
            temp_root: std::env::temp_dir(),
            probe_timeout: DEFAULT_PROBE_TIMEOUT,
        }
    }

    pub fn with_proxy_factory(mut self, factory: MediaProxyFactory) -> Self {
        self.proxy_factory = Some(factory);
        self
    }

    pub fn with_temp_root(mut self, temp_root: PathBuf) -> Self {
        self.temp_root = temp_root;
        self
    }

    pub fn with_probe_timeout(mut self, timeout: Duration) -> Self {
        self.probe_timeout = timeout;
        self
    }

    pub fn tools(&self) -> &MediaToolPaths {
        &self.tools
    }

    pub fn cookies(&self) -> &Arc<MediaCookieStore> {
        &self.cookies
    }

    pub fn cache(&self) -> &Arc<MediaMetadataCache> {
        &self.cache
    }

    pub fn temp_root(&self) -> &Path {
        &self.temp_root
    }

    pub async fn acquire_proxy(&self) -> Result<Option<MediaProxyGuard>, MediaError> {
        match &self.proxy_factory {
            Some(factory) => Ok(Some(factory().await?)),
            None => Ok(None),
        }
    }

    /// Probes metadata for an allowlisted media URL, checking `MediaMetadataCache` first.
    pub async fn probe_metadata(&self, raw_url: &str) -> Result<MediaMetadata, MediaError> {
        self.probe_metadata_inner(raw_url, true).await
    }

    /// Probes fresh metadata bypassing the cache (used for live streams or stale-format retries).
    pub async fn probe_metadata_uncached(&self, raw_url: &str) -> Result<MediaMetadata, MediaError> {
        self.probe_metadata_inner(raw_url, false).await
    }

    async fn probe_metadata_inner(
        &self,
        raw_url: &str,
        use_cache: bool,
    ) -> Result<MediaMetadata, MediaError> {
        let matched = classify_media_url(raw_url).ok_or(MediaError::UnsupportedPlatform)?;
        let auth_revision = self.cache.auth_revision(matched.platform.family());

        if use_cache {
            if let Some(cached) = self.cache.get_with_revision(
                &matched.normalized_url,
                matched.platform,
                auth_revision,
            ) {
                return Ok(cached);
            }
        }

        let photo_platform = supports_photo_post_url(&matched.normalized_url);
        if photo_platform == Some(MediaPlatform::Tiktok) {
            let post = load_photo_post(&matched.normalized_url).await?;
            let metadata = post.to_media_metadata();
            self.cache.put(
                &matched.normalized_url,
                matched.platform,
                auth_revision,
                metadata.clone(),
            );
            return Ok(metadata);
        }

        let ytdlp_result = self
            .probe_via_ytdlp(&matched.normalized_url, matched.platform, matched.kind, matched.is_collection)
            .await;

        let metadata = match ytdlp_result {
            Ok(meta)
                if photo_platform.is_some()
                    && meta.video_qualities.is_empty()
                    && meta.playlist_items.is_empty() =>
            {
                if let Ok(post) = load_photo_post(&matched.normalized_url).await {
                    post.to_media_metadata()
                } else {
                    meta
                }
            }
            Ok(meta) => meta,
            Err(err) => {
                if photo_platform.is_some() {
                    if let Ok(post) = load_photo_post(&matched.normalized_url).await {
                        let meta = post.to_media_metadata();
                        self.cache.put(
                            &matched.normalized_url,
                            matched.platform,
                            auth_revision,
                            meta.clone(),
                        );
                        return Ok(meta);
                    }
                }
                return Err(err);
            }
        };

        self.cache.put(
            &matched.normalized_url,
            matched.platform,
            auth_revision,
            metadata.clone(),
        );
        Ok(metadata)
    }

    async fn probe_via_ytdlp(
        &self,
        normalized_url: &str,
        platform: MediaPlatform,
        kind: MediaUrlKind,
        is_collection: bool,
    ) -> Result<MediaMetadata, MediaError> {
        let probe_url = if kind == MediaUrlKind::Channel {
            youtube_channel_listing_url(normalized_url)
        } else {
            normalized_url.to_string()
        };

        let proxy_guard = self.acquire_proxy().await?;
        let env = IsolatedYtdlpEnv::create(&self.temp_root)?;
        let temp_cookie = self
            .cookies
            .materialize_temp_cookie_file(platform.family(), env.root())?;

        let mut extra_args = Vec::new();
        if is_collection {
            extra_args.extend([
                "--flat-playlist".to_string(),
                "--playlist-items".to_string(),
                "1:50".to_string(),
            ]);
        }
        extra_args.extend([
            "--dump-single-json".to_string(),
            "--no-download".to_string(),
            "--no-progress".to_string(),
        ]);

        let args = build_hardened_ytdlp_args(&YtdlpArgsConfig {
            tools: &self.tools,
            proxy_url: proxy_guard.as_ref().map(MediaProxyGuard::proxy_url),
            cookie_file: temp_cookie.as_ref().map(|c| c.path()),
            is_live: false,
            no_playlist: !is_collection,
            extra_args: &extra_args,
            url: &probe_url,
        });

        let mut cmd = Command::new(&self.tools.yt_dlp);
        cmd.args(&args)
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .kill_on_drop(true);
        apply_no_window(&mut cmd);
        env.apply(
            &mut cmd,
            &self.tools,
            proxy_guard.as_ref().map(MediaProxyGuard::proxy_url),
        );

        let mut child = cmd
            .spawn()
            .map_err(|e| MediaError::ToolUnavailable(format!("failed to start yt-dlp: {e}")))?;

        let stdout_pipe = child
            .stdout
            .take()
            .ok_or_else(|| MediaError::Io("failed to capture yt-dlp stdout".into()))?;
        let stderr_pipe = child
            .stderr
            .take()
            .ok_or_else(|| MediaError::Io("failed to capture yt-dlp stderr".into()))?;

        let run_future = async {
            let stdout_task = tokio::spawn(read_bounded(stdout_pipe, MAX_METADATA_JSON_BYTES));
            let stderr_task = tokio::spawn(read_bounded(stderr_pipe, MAX_STDERR_BYTES));
            let status = child
                .wait()
                .await
                .map_err(|e| MediaError::Io(e.to_string()))?;
            let (stdout, stdout_exceeded) = stdout_task
                .await
                .map_err(|e| MediaError::Io(e.to_string()))?
                .map_err(|e| MediaError::Io(e.to_string()))?;
            let (stderr, _) = stderr_task
                .await
                .map_err(|e| MediaError::Io(e.to_string()))?
                .map_err(|e| MediaError::Io(e.to_string()))?;
            Ok::<_, MediaError>((status, stdout, stdout_exceeded, stderr))
        };

        let (status, stdout, stdout_exceeded, stderr) =
            match tokio::time::timeout(self.probe_timeout, run_future).await {
                Ok(res) => res?,
                Err(_) => {
                    let _ = child.kill().await;
                    return Err(MediaError::Unavailable(format!(
                        "Metadata probe timed out after {} seconds.",
                        self.probe_timeout.as_secs()
                    )));
                }
            };

        if stdout_exceeded {
            return Err(MediaError::MetadataInvalid(
                "yt-dlp metadata output exceeded 16 MiB limit".into(),
            ));
        }

        if !status.success() {
            let stderr_str = String::from_utf8_lossy(&stderr);
            let stdout_str = String::from_utf8_lossy(&stdout);
            return Err(classify_ytdlp_error(&stderr_str, &stdout_str, platform));
        }

        parse_ytdlp_json(&stdout, platform, normalized_url)
    }
}
