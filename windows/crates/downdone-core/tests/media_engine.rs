use downdone_core::{
    downloads::engine::{
        DownloadEngine, DownloadEngineProgress, DownloadExecutionOutcome, JobControl,
    },
    media::{
        build_format_selector, build_hardened_ytdlp_args, classify_media_url,
        classify_ytdlp_error, detect_image_extension,
        engine::{
            build_download_args, parse_ffprobe_json, resolve_destination_path, safe_base_name,
            verify_probed_media, MediaProgressParser,
        },
        parse_photo_post_html, parse_ytdlp_json, photo::download_photo_item_with_fetcher,
        sanitize_error_message, supports_photo_post_url, MediaAudioFormat, MediaCookieStore,
        MediaDownloadMode, MediaError, MediaExportOptions, MediaMetadataCache, MediaPlatform,
        MediaService, MediaToolPaths, MediaUrlKind, MediaVideoContainer, YtdlpArgsConfig,
        YtdlpDownloadEngine,
    },
    models::download_job::{
        DownloadEngineKind, DownloadJob, DownloadStatus, LinkResourceType, PersistedDownloadJob,
    },
    platform::{PlatformError, SecretStore},
};
use chrono::Utc;
use std::{
    collections::{BTreeMap, HashMap},
    path::{Path, PathBuf},
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};
use tempfile::TempDir;
use uuid::Uuid;

// MARK: - Test helpers

#[derive(Default)]
struct InMemorySecretStore {
    tokens: Mutex<HashMap<Uuid, String>>,
}

impl SecretStore for InMemorySecretStore {
    fn save_token(&self, token: &str, account_id: Uuid) -> Result<(), PlatformError> {
        self.tokens
            .lock()
            .unwrap()
            .insert(account_id, token.to_string());
        Ok(())
    }

    fn read_token(&self, account_id: Uuid) -> Result<Option<String>, PlatformError> {
        Ok(self.tokens.lock().unwrap().get(&account_id).cloned())
    }

    fn delete_token(&self, account_id: Uuid) -> Result<(), PlatformError> {
        self.tokens.lock().unwrap().remove(&account_id);
        Ok(())
    }
}

fn youtube_multi_stream_fixture() -> serde_json::Value {
    serde_json::json!({
        "id": "dQw4w9WgXcQ",
        "title": "  Sample Multi-Stream Video  ",
        "uploader": "Test Channel",
        "duration": 212.5,
        "thumbnail": "https://i.ytimg.com/vi/dQw4w9WgXcQ/maxresdefault.jpg",
        "webpage_url": "https://www.youtube.com/watch?v=dQw4w9WgXcQ",
        "extractor_key": "Youtube",
        "subtitles": {
            "en": [{ "ext": "vtt", "url": "https://secret.cdn.example/subs.vtt" }],
            "es": [{ "ext": "srt" }]
        },
        "formats": [
            {
                "format_id": "sb0",
                "ext": "mhtml",
                "vcodec": "none",
                "acodec": "none",
                "url": "https://secret.cdn.example/sb.mhtml"
            },
            {
                "format_id": "137",
                "ext": "mp4",
                "width": 1920,
                "height": 1080,
                "fps": 30,
                "vcodec": "avc1.640028",
                "acodec": "none",
                "tbr": 3800.0,
                "filesize": 45000000,
                "url": "https://rr1---sn.googlevideo.com/videoplayback?sig=SECRET",
                "http_headers": { "Cookie": "SID=TOPSECRET" }
            },
            {
                "format_id": "248",
                "ext": "webm",
                "width": 1920,
                "height": 1080,
                "fps": 60,
                "vcodec": "vp09.00.40.08",
                "acodec": "none",
                "tbr": 4200.0,
                "filesize": 48000000
            },
            {
                "format_id": "399",
                "ext": "mp4",
                "width": 1920,
                "height": 1080,
                "fps": 60,
                "vcodec": "av01.0.08M.08",
                "acodec": "none",
                "tbr": 2900.0,
                "filesize_approx": 35000000
            },
            {
                "format_id": "136",
                "ext": "mp4",
                "width": 1280,
                "height": 720,
                "fps": 30,
                "vcodec": "avc1.4d401f",
                "acodec": "none",
                "tbr": 1800.0,
                "filesize": 20000000
            },
            {
                "format_id": "140",
                "ext": "m4a",
                "vcodec": "none",
                "acodec": "mp4a.40.2",
                "abr": 128.0,
                "filesize": 3200000,
                "language": "en"
            },
            {
                "format_id": "140-es",
                "ext": "m4a",
                "vcodec": "none",
                "acodec": "mp4a.40.2",
                "abr": 128.0,
                "filesize": 3100000,
                "language": "es"
            },
            {
                "format_id": "251",
                "ext": "webm",
                "vcodec": "none",
                "acodec": "opus",
                "abr": 160.0,
                "filesize": 3800000,
                "language": "en"
            },
            {
                "format_id": "drm-999",
                "ext": "mp4",
                "width": 3840,
                "height": 2160,
                "vcodec": "avc1.640033",
                "acodec": "none",
                "has_drm": true
            }
        ]
    })
}

fn youtube_shorts_vertical_fixture() -> serde_json::Value {
    serde_json::json!({
        "id": "abcDEF12345",
        "title": "Vertical Short",
        "uploader": "Creator",
        "duration": 35,
        "thumbnail": "http://insecure.example/thumb.jpg",
        "webpage_url": "https://www.youtube.com/shorts/abcDEF12345",
        "extractor_key": "Youtube",
        "formats": [
            {
                "format_id": "v1080",
                "ext": "mp4",
                "width": 1080,
                "height": 1920,
                "fps": 60,
                "vcodec": "avc1.64002a",
                "acodec": "none",
                "filesize": 12000000
            },
            {
                "format_id": "v720",
                "ext": "mp4",
                "width": 720,
                "height": 1280,
                "fps": 30,
                "vcodec": "avc1.4d401f",
                "acodec": "none",
                "filesize": 6000000
            },
            {
                "format_id": "a140",
                "ext": "m4a",
                "vcodec": "none",
                "acodec": "mp4a.40.2",
                "abr": 128.0,
                "filesize": 600000
            }
        ]
    })
}

fn facebook_incomplete_fixture() -> serde_json::Value {
    serde_json::json!({
        "id": "fb123",
        "title": "Facebook Reel",
        "uploader": "Page Name",
        "webpage_url": "https://www.facebook.com/watch/?v=123",
        "extractor_key": "Facebook",
        "formats": [
            {
                "format_id": "sd",
                "ext": "mp4",
                "video_ext": "mp4",
                "audio_ext": "none",
                "tbr": 800.0
            },
            {
                "format_id": "hd",
                "ext": "mp4",
                "video_ext": "mp4",
                "audio_ext": "none",
                "tbr": 2200.0,
                "filesize_approx": 15000000
            }
        ]
    })
}

// MARK: - 1. Platform Allowlist Tests

#[test]
fn platform_allowlist_covers_all_11_platforms_and_families() {
    assert_eq!(MediaPlatform::ALL.len(), 11);

    let cases = [
        ("https://www.youtube.com/watch?v=dQw4w9WgXcQ", MediaPlatform::Youtube, "youtube"),
        ("https://youtu.be/dQw4w9WgXcQ", MediaPlatform::Youtube, "youtube"),
        ("https://www.youtube.com/shorts/abc123", MediaPlatform::YoutubeShorts, "youtube"),
        ("https://m.youtube.com/shorts/xyz789", MediaPlatform::YoutubeShorts, "youtube"),
        ("https://www.instagram.com/reel/CxYz123/", MediaPlatform::Instagram, "instagram"),
        ("https://www.tiktok.com/@user/video/7123456789", MediaPlatform::Tiktok, "tiktok"),
        ("https://x.com/user/status/123456", MediaPlatform::X, "x"),
        ("https://mobile.twitter.com/user/status/123456", MediaPlatform::X, "x"),
        ("https://www.facebook.com/watch/?v=123456", MediaPlatform::Facebook, "facebook"),
        ("https://fb.watch/abcd1234/", MediaPlatform::Facebook, "facebook"),
        ("https://vimeo.com/123456789", MediaPlatform::Vimeo, "vimeo"),
        ("https://vk.com/video-12345_67890", MediaPlatform::Vk, "vk"),
        ("https://vkvideo.ru/video-12345_67890", MediaPlatform::Vk, "vk"),
        ("https://rutube.ru/video/abcdef123456/", MediaPlatform::Rutube, "rutube"),
        ("https://ok.ru/video/987654321", MediaPlatform::Ok, "ok"),
        ("https://www.pinterest.com/pin/123456789/", MediaPlatform::Pinterest, "pinterest"),
        ("https://pin.it/abc123", MediaPlatform::Pinterest, "pinterest"),
    ];

    for (raw, expected_platform, expected_family) in cases {
        let matched = classify_media_url(raw).unwrap_or_else(|| panic!("failed to classify {raw}"));
        assert_eq!(matched.platform, expected_platform, "for {raw}");
        assert_eq!(matched.platform.family(), expected_family, "for {raw}");
        assert!(!matched.platform.id().is_empty());
        assert!(!matched.platform.display_name().is_empty());
        assert!(!matched.platform.allowed_cookie_domains().is_empty());
        assert!(matched.normalized_url.starts_with("https://"));
    }

    // HTTP is upgraded to HTTPS
    let http_match = classify_media_url("http://vimeo.com:80/12345").unwrap();
    assert_eq!(http_match.platform, MediaPlatform::Vimeo);
    assert_eq!(http_match.normalized_url, "https://vimeo.com/12345");
}

#[test]
fn platform_distinguishes_youtube_shorts_watch_with_list_playlists_and_channels() {
    // Watch URL with ?v=...&list=... MUST stay a single video!
    let watch_with_list =
        classify_media_url("https://www.youtube.com/watch?v=dQw4w9WgXcQ&list=PL12345").unwrap();
    assert_eq!(watch_with_list.platform, MediaPlatform::Youtube);
    assert_eq!(watch_with_list.kind, MediaUrlKind::Video);
    assert!(!watch_with_list.is_collection);

    // Explicit playlist
    let playlist =
        classify_media_url("https://www.youtube.com/playlist?list=PL12345").unwrap();
    assert_eq!(playlist.platform, MediaPlatform::Youtube);
    assert_eq!(playlist.kind, MediaUrlKind::Playlist);
    assert!(playlist.is_collection);

    // Channels: /@handle, /channel/..., /c/..., /user/...
    for channel_url in [
        "https://www.youtube.com/@rustlang",
        "https://www.youtube.com/channel/UC_x5XG1OV2P6uZZ5FSM9Ttw",
        "https://www.youtube.com/c/GoogleDevelopers",
        "https://www.youtube.com/user/Google",
    ] {
        let m = classify_media_url(channel_url).unwrap();
        assert_eq!(m.platform, MediaPlatform::Youtube);
        assert_eq!(m.kind, MediaUrlKind::Channel, "for {channel_url}");
        assert!(m.is_collection, "for {channel_url}");
    }

    // Shorts stays single video with YoutubeShorts platform
    let short = classify_media_url("https://www.youtube.com/shorts/abc123").unwrap();
    assert_eq!(short.platform, MediaPlatform::YoutubeShorts);
    assert_eq!(short.kind, MediaUrlKind::Video);
    assert!(!short.is_collection);
}

#[test]
fn platform_rejects_spoofed_domains_private_hosts_userinfo_and_bad_ports() {
    let rejected = [
        "https://evil-youtube.com/watch?v=123",
        "https://notyoutube.com/watch?v=123",
        "https://youtube.com.attacker.net/watch?v=123",
        "https://faketiktok.com/@a/video/1",
        "https://example.com/video.mp4",
        "https://user:pass@www.youtube.com/watch?v=123",
        "https://user@www.youtube.com/watch?v=123",
        "https://www.youtube.com:8443/watch?v=123",
        "http://www.youtube.com:8080/watch?v=123",
        "https://www.youtube.com:80/watch?v=123",
        "https://www.youtube.com./watch?v=123",
        "http://127.0.0.1/watch?v=123",
        "http://localhost/watch?v=123",
        "http://youtube.local/watch?v=123",
        "http://192.168.1.10/video",
        "http://169.254.169.254/latest/meta-data",
        "http://[::1]/watch?v=123",
        "ftp://youtube.com/watch?v=123",
        "file:///etc/passwd",
        "javascript:alert(1)",
        "",
    ];

    for url in rejected {
        assert!(
            classify_media_url(url).is_none(),
            "expected URL to be rejected: {url}"
        );
    }
}

// MARK: - 2. Metadata Parser Tests

#[test]
fn metadata_parser_extracts_youtube_multi_stream_safely() {
    let raw = serde_json::to_vec(&youtube_multi_stream_fixture()).unwrap();
    let meta = parse_ytdlp_json(
        &raw,
        MediaPlatform::Youtube,
        "https://www.youtube.com/watch?v=dQw4w9WgXcQ",
    )
    .unwrap();

    assert_eq!(meta.platform, MediaPlatform::Youtube);
    assert_eq!(meta.platform_name, "YouTube");
    assert_eq!(meta.title, "Sample Multi-Stream Video");
    assert_eq!(meta.author.as_deref(), Some("Test Channel"));
    assert_eq!(meta.duration_seconds, Some(212.5));
    assert_eq!(
        meta.thumbnail_url.as_deref(),
        Some("https://i.ytimg.com/vi/dQw4w9WgXcQ/maxresdefault.jpg")
    );
    assert!(!meta.is_live);
    assert!(!meta.is_incomplete_metadata);
    assert!(meta.has_subtitles);
    assert_eq!(meta.subtitle_languages, vec!["en", "es"]);

    // Audio languages sorted
    let langs: Vec<&str> = meta.audio_languages.iter().map(|l| l.code.as_str()).collect();
    assert_eq!(langs, vec!["en", "es"]);

    // Qualities: max, 1080p, 720p (DRM 2160p MUST be excluded!)
    let ids: Vec<&str> = meta.video_qualities.iter().map(|q| q.id.as_str()).collect();
    assert_eq!(ids, vec!["max", "1080p", "720p"]);
    assert_eq!(meta.video_qualities[0].height, None);
    assert_eq!(meta.video_qualities[0].fps, Some(60));
    assert_eq!(meta.video_qualities[1].height, Some(1080));
    assert_eq!(meta.video_qualities[1].fps, Some(60));
    assert!(meta.video_qualities[1].has_mp4_compatible);
    assert!(meta.video_qualities[1].has_webm_compatible);
    assert_eq!(meta.video_qualities[2].height, Some(720));
    assert!(meta.video_qualities[2].has_mp4_compatible);
    assert!(!meta.video_qualities[2].has_webm_compatible);

    // Containers available
    assert_eq!(
        meta.available_containers,
        vec![
            MediaVideoContainer::Auto,
            MediaVideoContainer::Mp4,
            MediaVideoContainer::Mkv,
            MediaVideoContainer::Webm,
        ]
    );

    // Serialized domain JSON MUST NOT leak CDN URLs or cookies
    let serialized = serde_json::to_string(&meta).unwrap();
    assert!(!serialized.contains("googlevideo.com"));
    assert!(!serialized.contains("TOPSECRET"));
    assert!(!serialized.contains("secret.cdn.example"));
}

#[test]
fn metadata_parser_uses_short_edge_for_vertical_shorts_and_strips_http_thumbnail() {
    let raw = serde_json::to_vec(&youtube_shorts_vertical_fixture()).unwrap();
    let meta = parse_ytdlp_json(
        &raw,
        MediaPlatform::YoutubeShorts,
        "https://www.youtube.com/shorts/abcDEF12345",
    )
    .unwrap();

    assert_eq!(meta.platform, MediaPlatform::YoutubeShorts);
    // HTTP thumbnail stripped
    assert_eq!(meta.thumbnail_url, None);

    // 1080x1920 -> 1080p, 720x1280 -> 720p (NOT 1920p / 1280p!)
    let ids: Vec<&str> = meta.video_qualities.iter().map(|q| q.id.as_str()).collect();
    assert_eq!(ids, vec!["max", "1080p", "720p"]);
    assert_eq!(meta.video_qualities[1].height, Some(1080));
    assert_eq!(meta.video_qualities[2].height, Some(720));
}

#[test]
fn metadata_parser_handles_facebook_incomplete_metadata_fallback() {
    let raw = serde_json::to_vec(&facebook_incomplete_fixture()).unwrap();
    let meta = parse_ytdlp_json(
        &raw,
        MediaPlatform::Facebook,
        "https://www.facebook.com/watch/?v=123",
    )
    .unwrap();

    assert!(meta.is_incomplete_metadata);
    assert_eq!(meta.video_qualities.len(), 1);
    assert_eq!(meta.video_qualities[0].id, "max");
    assert_eq!(meta.video_qualities[0].height, None);
    assert_eq!(meta.video_qualities[0].estimated_size_bytes, Some(15_000_000));
    assert_eq!(meta.available_containers, vec![MediaVideoContainer::Auto]);
}

#[test]
fn metadata_parser_extracts_playlist_entries_and_filters_private_or_bad_urls() {
    let fixture = serde_json::json!({
        "_type": "playlist",
        "title": "Rust Talks",
        "uploader": "Rust Conf",
        "webpage_url": "https://www.youtube.com/playlist?list=PL123",
        "extractor_key": "YoutubeTab",
        "entries": [
            {
                "_type": "url",
                "id": "vid11111111",
                "title": "Opening Keynote",
                "url": "https://www.youtube.com/watch?v=vid11111111&list=PL123&index=1",
                "duration": 1800,
                "thumbnail": "https://i.ytimg.com/vi/vid11111111/hqdefault.jpg"
            },
            {
                "_type": "url",
                "id": "priv2222222",
                "title": "[Private video]",
                "url": "https://www.youtube.com/watch?v=priv2222222"
            },
            {
                "_type": "url",
                "id": "drm33333333",
                "title": "DRM Movie",
                "url": "https://www.youtube.com/watch?v=drm33333333",
                "has_drm": true
            },
            {
                "_type": "url",
                "id": "evil4444444",
                "title": "Evil Link",
                "url": "https://evil.example/watch?v=evil4444444"
            },
            {
                "_type": "url",
                "id": "vid55555555",
                "title": "Async Deep Dive",
                "url": "vid55555555",
                "duration": 900
            }
        ]
    });

    let raw = serde_json::to_vec(&fixture).unwrap();
    let meta = parse_ytdlp_json(
        &raw,
        MediaPlatform::Youtube,
        "https://www.youtube.com/playlist?list=PL123",
    )
    .unwrap();

    assert_eq!(meta.title, "Rust Talks");
    assert_eq!(meta.playlist_items.len(), 2);
    assert_eq!(meta.playlist_items[0].id, "vid11111111");
    assert_eq!(
        meta.playlist_items[0].url,
        "https://www.youtube.com/watch?v=vid11111111"
    );
    assert_eq!(meta.playlist_items[1].id, "vid55555555");
    assert_eq!(
        meta.playlist_items[1].url,
        "https://www.youtube.com/watch?v=vid55555555"
    );
}

#[test]
fn metadata_parser_enforces_size_and_format_caps_and_upcoming_live() {
    // > 16 MiB rejected
    let oversized = vec![b' '; 16 * 1024 * 1024 + 1];
    assert!(matches!(
        parse_ytdlp_json(&oversized, MediaPlatform::Youtube, "https://youtu.be/abc"),
        Err(MediaError::MetadataInvalid(_))
    ));

    // > 500 formats capped at 500
    let many_formats: Vec<serde_json::Value> = (0..600)
        .map(|i| {
            serde_json::json!({
                "format_id": format!("f{i}"),
                "ext": "mp4",
                "width": 1280,
                "height": 720,
                "vcodec": "avc1.4d401f",
                "acodec": "mp4a.40.2"
            })
        })
        .collect();
    let big_fixture = serde_json::json!({
        "title": "Huge Formats",
        "formats": many_formats
    });
    let meta = parse_ytdlp_json(
        &serde_json::to_vec(&big_fixture).unwrap(),
        MediaPlatform::Youtube,
        "https://youtu.be/abc",
    )
    .unwrap();
    assert_eq!(meta.formats.len(), 500);

    // Upcoming live rejected
    let upcoming = serde_json::json!({
        "title": "Upcoming Stream",
        "live_status": "is_upcoming",
        "formats": []
    });
    assert_eq!(
        parse_ytdlp_json(
            &serde_json::to_vec(&upcoming).unwrap(),
            MediaPlatform::Youtube,
            "https://youtu.be/abc"
        ),
        Err(MediaError::LiveUpcoming)
    );
}

// MARK: - 3. Format Selector Tests

#[test]
fn format_selector_handles_video_containers_and_blocks_downgrade() {
    let raw = serde_json::to_vec(&youtube_multi_stream_fixture()).unwrap();
    let meta = parse_ytdlp_json(
        &raw,
        MediaPlatform::Youtube,
        "https://www.youtube.com/watch?v=dQw4w9WgXcQ",
    )
    .unwrap();

    // Video Auto at max -> selects 1080p H.264/MP4 or MKV cleanly
    let auto_plan = build_format_selector(&meta, &MediaExportOptions::default()).unwrap();
    assert_eq!(auto_plan.format_selector, "137+251");
    assert_eq!(auto_plan.merge_output_format.as_deref(), Some("mkv"));

    // Video MP4 at 1080p -> prefers MP4 video + AAC audio + faststart
    let mp4_plan = build_format_selector(
        &meta,
        &MediaExportOptions {
            mode: MediaDownloadMode::Video,
            quality_id: "1080p".into(),
            video_container: MediaVideoContainer::Mp4,
            ..Default::default()
        },
    )
    .unwrap();
    assert_eq!(mp4_plan.video_format_id.as_deref(), Some("248"));
    assert_eq!(mp4_plan.audio_format_id.as_deref(), Some("140"));
    assert_eq!(mp4_plan.merge_output_format.as_deref(), Some("mp4"));
    assert!(mp4_plan
        .postprocessor_args
        .contains(&"Merger:-movflags +faststart".to_string()));

    // Video WebM at 1080p -> VP9 + Opus
    let webm_plan = build_format_selector(
        &meta,
        &MediaExportOptions {
            mode: MediaDownloadMode::Video,
            quality_id: "1080p".into(),
            video_container: MediaVideoContainer::Webm,
            ..Default::default()
        },
    )
    .unwrap();
    assert_eq!(webm_plan.format_selector, "248+251");
    assert_eq!(webm_plan.merge_output_format.as_deref(), Some("webm"));

    // Video MKV at 720p -> H.264 720p + best audio
    let mkv_plan = build_format_selector(
        &meta,
        &MediaExportOptions {
            mode: MediaDownloadMode::Video,
            quality_id: "720p".into(),
            video_container: MediaVideoContainer::Mkv,
            ..Default::default()
        },
    )
    .unwrap();
    assert_eq!(mkv_plan.format_selector, "136+251");
    assert_eq!(mkv_plan.merge_output_format.as_deref(), Some("mkv"));

    // WebM at 720p -> only H.264 exists at 720p, MUST fail rather than downgrade or re-encode!
    assert!(matches!(
        build_format_selector(
            &meta,
            &MediaExportOptions {
                mode: MediaDownloadMode::Video,
                quality_id: "720p".into(),
                video_container: MediaVideoContainer::Webm,
                ..Default::default()
            }
        ),
        Err(MediaError::IncompatibleContainer(_))
    ));

    // Requesting unavailable 2160p -> MUST fail (no silent quality downgrade!)
    assert!(matches!(
        build_format_selector(
            &meta,
            &MediaExportOptions {
                mode: MediaDownloadMode::Video,
                quality_id: "2160p".into(),
                ..Default::default()
            }
        ),
        Err(MediaError::QualityUnavailable(_))
    ));

    // Audio language selection ("es") selects 140-es!
    let es_plan = build_format_selector(
        &meta,
        &MediaExportOptions {
            mode: MediaDownloadMode::Video,
            quality_id: "720p".into(),
            video_container: MediaVideoContainer::Mp4,
            audio_language: Some("es".into()),
            ..Default::default()
        },
    )
    .unwrap();
    assert_eq!(es_plan.format_selector, "136+140-es");
}

#[test]
fn format_selector_handles_audio_modes_and_incomplete_metadata() {
    let raw = serde_json::to_vec(&youtube_multi_stream_fixture()).unwrap();
    let meta = parse_ytdlp_json(
        &raw,
        MediaPlatform::Youtube,
        "https://www.youtube.com/watch?v=dQw4w9WgXcQ",
    )
    .unwrap();

    // Audio Original -> best audio (251 Opus 160k) without re-encoding
    let orig = build_format_selector(
        &meta,
        &MediaExportOptions {
            mode: MediaDownloadMode::Audio,
            audio_format: MediaAudioFormat::Original,
            ..Default::default()
        },
    )
    .unwrap();
    assert_eq!(orig.format_selector, "251");
    assert!(!orig.extract_audio);
    assert_eq!(orig.expected_extension, "webm");

    // Audio MP3 320 kbps
    let mp3 = build_format_selector(
        &meta,
        &MediaExportOptions {
            mode: MediaDownloadMode::Audio,
            audio_format: MediaAudioFormat::Mp3,
            mp3_bitrate_kbps: 320,
            ..Default::default()
        },
    )
    .unwrap();
    assert!(mp3.extract_audio);
    assert_eq!(mp3.audio_format.as_deref(), Some("mp3"));
    assert_eq!(mp3.audio_quality.as_deref(), Some("320K"));

    // Audio M4A -> picks native AAC stream 140 without transcoding
    let m4a = build_format_selector(
        &meta,
        &MediaExportOptions {
            mode: MediaDownloadMode::Audio,
            audio_format: MediaAudioFormat::M4a,
            ..Default::default()
        },
    )
    .unwrap();
    assert_eq!(m4a.format_selector, "140");
    assert!(!m4a.extract_audio);
    assert_eq!(m4a.expected_extension, "m4a");

    // Audio FLAC
    let flac = build_format_selector(
        &meta,
        &MediaExportOptions {
            mode: MediaDownloadMode::Audio,
            audio_format: MediaAudioFormat::Flac,
            ..Default::default()
        },
    )
    .unwrap();
    assert!(flac.extract_audio);
    assert_eq!(flac.audio_format.as_deref(), Some("flac"));

    // Audio WAV with RF64, 48000 Hz, stereo
    let wav = build_format_selector(
        &meta,
        &MediaExportOptions {
            mode: MediaDownloadMode::Audio,
            audio_format: MediaAudioFormat::Wav,
            wav_sample_rate: Some(48_000),
            wav_channels: Some(2),
            ..Default::default()
        },
    )
    .unwrap();
    assert!(wav.extract_audio);
    assert_eq!(wav.audio_format.as_deref(), Some("wav"));
    assert_eq!(
        wav.postprocessor_args,
        vec!["ExtractAudio+ffmpeg_o:-rf64 auto -ar 48000 -ac 2"]
    );

    // Facebook incomplete metadata -> Auto succeeds with bv*+ba/b, explicit MP4 fails
    let fb_raw = serde_json::to_vec(&facebook_incomplete_fixture()).unwrap();
    let fb_meta = parse_ytdlp_json(
        &fb_raw,
        MediaPlatform::Facebook,
        "https://www.facebook.com/watch/?v=123",
    )
    .unwrap();
    let fb_plan = build_format_selector(&fb_meta, &MediaExportOptions::default()).unwrap();
    assert_eq!(fb_plan.format_selector, "bv*+ba/b");
    assert!(fb_plan.is_limited_metadata);
    assert!(matches!(
        build_format_selector(
            &fb_meta,
            &MediaExportOptions {
                video_container: MediaVideoContainer::Mp4,
                ..Default::default()
            }
        ),
        Err(MediaError::IncompatibleContainer(_))
    ));
}

// MARK: - 4. MediaMetadataCache Tests

#[test]
fn metadata_cache_enforces_ttl_capacity_format_budget_and_family_invalidation() {
    let clock = Arc::new(Mutex::new(Instant::now()));
    let clock_clone = Arc::clone(&clock);
    let cache = MediaMetadataCache::with_clock(
        Duration::from_secs(60),
        8,
        1500,
        Arc::new(move || *clock_clone.lock().unwrap()),
    );

    let raw = serde_json::to_vec(&youtube_multi_stream_fixture()).unwrap();
    let sample_meta = parse_ytdlp_json(
        &raw,
        MediaPlatform::Youtube,
        "https://www.youtube.com/watch?v=1",
    )
    .unwrap();

    // Store and retrieve before 60s TTL
    let rev = cache.auth_revision("youtube");
    cache.put(
        "https://www.youtube.com/watch?v=1",
        MediaPlatform::Youtube,
        rev,
        sample_meta.clone(),
    );
    assert!(cache
        .get("https://www.youtube.com/watch?v=1", MediaPlatform::Youtube)
        .is_some());

    // Shorts shares family "youtube", invalidating family increments revision and evicts
    let new_rev = cache.invalidate_family("youtube");
    assert_eq!(new_rev, rev + 1);
    assert!(cache
        .get("https://www.youtube.com/watch?v=1", MediaPlatform::Youtube)
        .is_none());

    // Stale put with old revision is ignored
    cache.put(
        "https://www.youtube.com/watch?v=1",
        MediaPlatform::Youtube,
        rev,
        sample_meta.clone(),
    );
    assert!(cache.is_empty());

    // Store with new revision, then advance clock 60s -> expired!
    cache.put(
        "https://www.youtube.com/watch?v=1",
        MediaPlatform::Youtube,
        new_rev,
        sample_meta.clone(),
    );
    assert_eq!(cache.len(), 1);
    *clock.lock().unwrap() += Duration::from_secs(60);
    assert!(cache
        .get("https://www.youtube.com/watch?v=1", MediaPlatform::Youtube)
        .is_none());
    assert_eq!(cache.len(), 0);

    // Max 8 entries eviction (oldest evicted when inserting 10)
    for i in 0..10 {
        cache.put(
            &format!("https://www.youtube.com/watch?v={i}"),
            MediaPlatform::Youtube,
            new_rev,
            sample_meta.clone(),
        );
    }
    assert_eq!(cache.len(), 8);
    assert!(cache
        .get("https://www.youtube.com/watch?v=0", MediaPlatform::Youtube)
        .is_none());
    assert!(cache
        .get("https://www.youtube.com/watch?v=1", MediaPlatform::Youtube)
        .is_none());
    assert!(cache
        .get("https://www.youtube.com/watch?v=9", MediaPlatform::Youtube)
        .is_some());

    // Format budget eviction (1500 total formats max)
    cache.clear();
    let mut heavy = sample_meta.clone();
    heavy.formats = (0..500).map(|_| sample_meta.formats[0].clone()).collect();
    for i in 0..4 {
        cache.put(
            &format!("https://vimeo.com/{i}"),
            MediaPlatform::Vimeo,
            0,
            heavy.clone(),
        );
    }
    assert_eq!(cache.len(), 3);
    assert_eq!(cache.total_formats(), 1500);
    assert!(cache.get("https://vimeo.com/0", MediaPlatform::Vimeo).is_none());
    assert!(cache.get("https://vimeo.com/3", MediaPlatform::Vimeo).is_some());

    // Live streams are never cached
    let mut live_meta = sample_meta;
    live_meta.is_live = true;
    cache.put(
        "https://www.youtube.com/watch?v=live1",
        MediaPlatform::Youtube,
        new_rev,
        live_meta,
    );
    assert!(cache
        .get(
            "https://www.youtube.com/watch?v=live1",
            MediaPlatform::Youtube
        )
        .is_none());
}

// MARK: - 5. MediaCookieStore Tests

#[test]
fn cookie_store_filters_domains_roundtrips_and_cleans_up_temp_file_on_drop() {
    let secret_store = Arc::new(InMemorySecretStore::default());
    let cache = Arc::new(MediaMetadataCache::new());
    let cookies = MediaCookieStore::with_cache(secret_store, Arc::clone(&cache));

    let sample_netscape = "\
# Netscape HTTP Cookie File
# Exported from /Users/alice/private/browser
.youtube.com\tTRUE\t/\tTRUE\t1999999999\tVISITOR\tabc123
#HttpOnly_.m.youtube.com\tTRUE\t/\tTRUE\t1999999999\tSID\tsecret_sid
youtu.be\tFALSE\t/\tTRUE\t1999999999\tPREF\tf1=500
.notyoutube.com\tTRUE\t/\tTRUE\t1999999999\tEVIL\tbad1
evil-youtube.com\tFALSE\t/\tTRUE\t1999999999\tEVIL2\tbad2
.google.com\tTRUE\t/\tTRUE\t1999999999\tHSID\tgmail_secret
";

    assert_eq!(cache.auth_revision("youtube"), 0);
    let accepted = cookies.import_cookies("youtube", sample_netscape).unwrap();
    assert_eq!(accepted, 3);
    assert_eq!(cache.auth_revision("youtube"), 1);

    // YoutubeShorts shares "youtube" family!
    assert!(cookies.has_cookies("youtube").unwrap());
    assert!(cookies.has_cookies("youtubeShorts").unwrap());
    assert_eq!(cookies.list_cookie_families().unwrap(), vec!["youtube"]);

    let temp_dir = TempDir::new().unwrap();
    let materialized_path: PathBuf;
    {
        let temp_file = cookies
            .materialize_temp_cookie_file("youtube", temp_dir.path())
            .unwrap()
            .expect("expected cookie file");
        materialized_path = temp_file.path().to_path_buf();
        assert!(materialized_path.exists());

        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = std::fs::metadata(&materialized_path)
                .unwrap()
                .permissions()
                .mode()
                & 0o777;
            assert_eq!(mode, 0o600);
        }

        let content = std::fs::read_to_string(&materialized_path).unwrap();
        assert!(content.starts_with("# Netscape HTTP Cookie File\n"));
        assert!(content.contains(".youtube.com\tTRUE"));
        assert!(content.contains("#HttpOnly_.m.youtube.com\tTRUE"));
        assert!(content.contains("youtu.be\tFALSE"));
        assert!(!content.contains("notyoutube.com"));
        assert!(!content.contains("evil-youtube.com"));
        assert!(!content.contains("google.com"));
        assert!(!content.contains("/Users/alice"));
    }
    // Automatically deleted on drop!
    assert!(!materialized_path.exists());

    // Delete invalidates cache revision and removes cookies
    cookies.delete_cookies("youtube").unwrap();
    assert_eq!(cache.auth_revision("youtube"), 2);
    assert!(!cookies.has_cookies("youtube").unwrap());
    assert!(cookies.list_cookie_families().unwrap().is_empty());

    // Importing cookies with no matching domain fails
    let wrong_domain = "# Netscape HTTP Cookie File\n.notyoutube.com\tTRUE\t/\tTRUE\t0\tA\t1\n";
    assert!(matches!(
        cookies.import_cookies("youtube", wrong_domain),
        Err(MediaError::CookiesInvalid(_))
    ));
}

// MARK: - 6. Hardened Args Builder & Error Sanitizer Tests

#[test]
fn hardened_args_include_all_isolation_flags_and_separator() {
    let tools = MediaToolPaths {
        yt_dlp: PathBuf::from("/opt/bin/yt-dlp"),
        ffmpeg: Some(PathBuf::from("/opt/bin/ffmpeg")),
        ffprobe: Some(PathBuf::from("/opt/bin/ffprobe")),
        quickjs: Some(PathBuf::from("/opt/bin/qjs")),
    };
    let extra = vec!["--dump-single-json".to_string(), "--no-download".to_string()];
    let args = build_hardened_ytdlp_args(&YtdlpArgsConfig {
        tools: &tools,
        proxy_url: Some("http://127.0.0.1:45678"),
        cookie_file: Some(Path::new("/tmp/cookies.txt")),
        is_live: false,
        no_playlist: true,
        extra_args: &extra,
        url: "https://www.youtube.com/watch?v=dQw4w9WgXcQ",
    });

    for required in [
        "--ignore-config",
        "--no-config-locations",
        "--no-plugin-dirs",
        "--no-remote-components",
        "--no-cache-dir",
        "--no-js-runtimes",
        "--no-playlist",
    ] {
        assert!(args.contains(&required.to_string()), "missing {required}");
    }

    let js_idx = args.iter().position(|a| a == "--js-runtimes").unwrap();
    assert_eq!(args[js_idx + 1], "quickjs:/opt/bin/qjs");

    let ff_idx = args.iter().position(|a| a == "--ffmpeg-location").unwrap();
    assert_eq!(args[ff_idx + 1], "/opt/bin");

    let proxy_idx = args.iter().position(|a| a == "--proxy").unwrap();
    assert_eq!(args[proxy_idx + 1], "http://127.0.0.1:45678");

    let cookie_idx = args.iter().position(|a| a == "--cookies").unwrap();
    assert_eq!(args[cookie_idx + 1], "/tmp/cookies.txt");

    // Last two args MUST be "--" followed by the URL
    assert_eq!(args[args.len() - 2], "--");
    assert_eq!(args[args.len() - 1], "https://www.youtube.com/watch?v=dQw4w9WgXcQ");

    // Error sanitizer strips URLs and secrets
    let sanitized = sanitize_error_message(
        "ERROR: failed fetching https://cdn.example/video?token=SECRET123 with Authorization: BearerXYZ",
    );
    assert!(!sanitized.contains("SECRET123"));
    assert!(!sanitized.contains("BearerXYZ"));
    assert!(sanitized.contains("<link>"));

    assert_eq!(
        classify_ytdlp_error("ERROR: Sign in to confirm your age", "", MediaPlatform::Youtube),
        MediaError::AuthenticationRequired(MediaPlatform::Youtube)
    );
}

// MARK: - 7. Progress Parser, Naming & FFprobe Verification Tests

#[test]
fn progress_parser_tracks_multistream_bytes_and_postprocessing_stages() {
    let mut parser = MediaProgressParser::new(Some(1000));

    let e1 = parser
        .parse_line("DDPROG downloading|250|600|NA|125000.5|2.8")
        .unwrap();
    assert_eq!(e1.stage, "downloading");
    assert_eq!(e1.bytes_downloaded, 250);
    assert_eq!(e1.total_bytes, Some(1000));
    assert_eq!(e1.speed, Some(125000.5));
    assert_eq!(e1.eta, Some(2.8));
    assert!(!e1.indeterminate);
    assert!(!parser.is_postprocessing());

    let e2 = parser
        .parse_line("DDPROG finished|600|600|NA|NA|NA")
        .unwrap();
    assert_eq!(e2.bytes_downloaded, 600);

    // Second stream (audio) adds on top of completed 600 bytes!
    let e3 = parser
        .parse_line("DDPROG downloading|200|400|NA|50000|4")
        .unwrap();
    assert_eq!(e3.bytes_downloaded, 800);
    assert_eq!(e3.total_bytes, Some(1000));

    // Post-processing stages
    let pp1 = parser.parse_line("DDPP started|Merger").unwrap();
    assert_eq!(pp1.stage, "merging");
    assert!(pp1.indeterminate);
    assert!(parser.is_postprocessing());

    let pp2 = parser.parse_line("[ExtractAudio] Destination: a.mp3").unwrap();
    assert_eq!(pp2.stage, "converting");

    let file_ev = parser
        .parse_line("DDFILE /tmp/work/source.mp4")
        .unwrap();
    assert_eq!(file_ev.stage, "finishing");
    assert_eq!(
        parser.reported_filepath(),
        Some(Path::new("/tmp/work/source.mp4"))
    );
}

#[test]
fn safe_naming_and_ffprobe_verification_validate_video_and_audio() {
    assert_eq!(safe_base_name("CON"), "_CON");
    assert_eq!(safe_base_name("a/b:c*d?e\"f<g>h|i"), "a b c d e f g h i");
    assert_eq!(safe_base_name("..."), "video");

    let dir = TempDir::new().unwrap();
    std::fs::write(dir.path().join("clip.mp4"), b"existing").unwrap();
    let dest = resolve_destination_path(dir.path(), "clip", "mp4", false);
    assert_eq!(dest, dir.path().join("clip (2).mp4"));

    // FFprobe JSON validation for vertical 1080x1920 MP4
    let ffprobe_video = serde_json::json!({
        "format": { "format_name": "mov,mp4,m4a,3gp,3g2,mj2" },
        "streams": [
            {
                "codec_type": "video",
                "codec_name": "h264",
                "width": 1920,
                "height": 1080,
                "side_data_list": [{ "rotation": -90 }]
            },
            {
                "codec_type": "audio",
                "codec_name": "aac"
            }
        ]
    });
    let probed = parse_ffprobe_json(&serde_json::to_vec(&ffprobe_video).unwrap()).unwrap();
    let shorts_meta = parse_ytdlp_json(
        &serde_json::to_vec(&youtube_shorts_vertical_fixture()).unwrap(),
        MediaPlatform::YoutubeShorts,
        "https://www.youtube.com/shorts/abcDEF12345",
    )
    .unwrap();
    let opts = MediaExportOptions {
        mode: MediaDownloadMode::Video,
        quality_id: "1080p".into(),
        video_container: MediaVideoContainer::Mp4,
        ..Default::default()
    };
    let plan = build_format_selector(&shorts_meta, &opts).unwrap();
    verify_probed_media(&probed, &opts, &plan, "mp4").unwrap();

    // Missing audio fails verification when audio was expected
    let mut no_audio = probed.clone();
    no_audio.streams.retain(|s| s.codec_type != "audio");
    assert!(matches!(
        verify_probed_media(&no_audio, &opts, &plan, "mp4"),
        Err(MediaError::FileVerificationFailed(_))
    ));

    // WAV verification checks PCM codec, sample rate, and channels
    let ffprobe_wav = serde_json::json!({
        "format": { "format_name": "wav" },
        "streams": [{
            "codec_type": "audio",
            "codec_name": "pcm_s16le",
            "sample_rate": "48000",
            "channels": 2
        }]
    });
    let probed_wav = parse_ffprobe_json(&serde_json::to_vec(&ffprobe_wav).unwrap()).unwrap();
    let wav_opts = MediaExportOptions {
        mode: MediaDownloadMode::Audio,
        audio_format: MediaAudioFormat::Wav,
        wav_sample_rate: Some(48_000),
        wav_channels: Some(2),
        ..Default::default()
    };
    let yt_meta = parse_ytdlp_json(
        &serde_json::to_vec(&youtube_multi_stream_fixture()).unwrap(),
        MediaPlatform::Youtube,
        "https://www.youtube.com/watch?v=dQw4w9WgXcQ",
    )
    .unwrap();
    let wav_plan = build_format_selector(&yt_meta, &wav_opts).unwrap();
    verify_probed_media(&probed_wav, &wav_opts, &wav_plan, "wav").unwrap();

    // Download args include expected progress templates and audio flags
    let tools = MediaToolPaths {
        yt_dlp: PathBuf::from("/bin/yt-dlp"),
        ffmpeg: Some(PathBuf::from("/bin/ffmpeg")),
        ffprobe: Some(PathBuf::from("/bin/ffprobe")),
        quickjs: None,
    };
    let dl_args = build_download_args(
        &tools,
        "https://www.youtube.com/watch?v=dQw4w9WgXcQ",
        dir.path(),
        &wav_plan,
        &wav_opts,
        None,
        None,
        false,
        &[],
    );
    assert!(dl_args.contains(&"-x".to_string()));
    assert!(dl_args.contains(&"wav".to_string()));
    assert!(dl_args
        .iter()
        .any(|a| a.starts_with("download:DDPROG ")));
}

// MARK: - 8. End-to-End Engine Execution with Mock Scripts (Unix)

#[cfg(unix)]
#[tokio::test]
async fn ytdlp_engine_executes_verifies_and_delivers_file_and_supports_pause() {
    use std::os::unix::fs::PermissionsExt;

    let tmp = TempDir::new().unwrap();
    let bin_dir = tmp.path().join("bin");
    let app_support = tmp.path().join("app_support");
    let dest_dir = tmp.path().join("downloads");
    std::fs::create_dir_all(&bin_dir).unwrap();
    std::fs::create_dir_all(&dest_dir).unwrap();

    let fixture_json = serde_json::to_string(&youtube_multi_stream_fixture()).unwrap();
    let fixture_path = tmp.path().join("fixture.json");
    std::fs::write(&fixture_path, &fixture_json).unwrap();

    // Mock yt-dlp script supporting both --dump-single-json and download mode
    let fake_ytdlp = bin_dir.join("yt-dlp");
    let ytdlp_script = format!(
        r#"#!/bin/sh
for arg in "$@"; do
  if [ "$arg" = "--dump-single-json" ]; then
    cat "{}"
    exit 0
  fi
done
WORK_DIR=""
PREV=""
for arg in "$@"; do
  if [ "$PREV" = "--paths" ]; then
    WORK_DIR="$arg"
  fi
  PREV="$arg"
done
echo "DDPROG downloading|512|1024|NA|1000|1"
echo "DDPROG finished|1024|1024|NA|1000|0"
echo "DDPP started|Merger"
printf 'FAKE_MKV_CONTENT' > "$WORK_DIR/source.mkv"
echo "DDFILE $WORK_DIR/source.mkv"
exit 0
"#,
        fixture_path.display()
    );
    std::fs::write(&fake_ytdlp, ytdlp_script).unwrap();
    std::fs::set_permissions(&fake_ytdlp, std::fs::Permissions::from_mode(0o755)).unwrap();

    // Mock ffprobe script returning valid MKV 1080p video + opus audio
    let fake_ffprobe = bin_dir.join("ffprobe");
    let ffprobe_script = r#"#!/bin/sh
echo '{"format":{"format_name":"matroska,webm"},"streams":[{"codec_type":"video","codec_name":"h264","width":1920,"height":1080},{"codec_type":"audio","codec_name":"opus"}]}'
exit 0
"#;
    std::fs::write(&fake_ffprobe, ffprobe_script).unwrap();
    std::fs::set_permissions(&fake_ffprobe, std::fs::Permissions::from_mode(0o755)).unwrap();

    let tools = MediaToolPaths {
        yt_dlp: fake_ytdlp,
        ffmpeg: None,
        ffprobe: Some(fake_ffprobe),
        quickjs: None,
    };
    let secret_store = Arc::new(InMemorySecretStore::default());
    let cache = Arc::new(MediaMetadataCache::new());
    let cookies = Arc::new(MediaCookieStore::with_cache(secret_store, Arc::clone(&cache)));
    let service = Arc::new(
        MediaService::new(tools, cookies, cache).with_temp_root(tmp.path().join("temp")),
    );
    let engine = YtdlpDownloadEngine::new(service, &app_support);

    assert_eq!(engine.kind(), DownloadEngineKind::Ytdlp);

    let mut metadata = BTreeMap::new();
    metadata.insert("mediaMode".into(), "video".into());
    metadata.insert("mediaQuality".into(), "1080p".into());
    metadata.insert("mediaContainer".into(), "mkv".into());

    let job_id = Uuid::new_v4();
    let job = DownloadJob::from(PersistedDownloadJob {
        id: job_id,
        account_id: String::new(),
        remote_name: String::new(),
        public_key: None,
        provider_id: "media".into(),
        engine_id: DownloadEngineKind::Ytdlp,
        is_directory: false,
        resource_type: LinkResourceType::Video,
        source_path: "https://www.youtube.com/watch?v=dQw4w9WgXcQ".into(),
        name: "My Video".into(),
        local_path: dest_dir.join("My Video.mkv").to_string_lossy().into_owned(),
        expected_size: None,
        allow_overwrite: false,
        metadata,
        added_at: Utc::now(),
        status: DownloadStatus::Preparing,
        started_at: None,
        completed_at: None,
        bytes_downloaded: 0,
        total_bytes: None,
        error_message: None,
        torrent: None,
        media_options_json: None,
        selected_torrent_files: None,
        torrent_metadata_path: None,
        provider_label: None,
        media_thumbnail_url: None,
        schema_version: 4,
    });

    assert!(engine.supports_pause(&job));

    let stages: Arc<Mutex<Vec<String>>> = Arc::new(Mutex::new(Vec::new()));
    let stages_clone = Arc::clone(&stages);
    let outcome = engine
        .execute(
            &job,
            JobControl::default(),
            Arc::new(move |p: DownloadEngineProgress| {
                if let Some(s) = p.stage {
                    stages_clone.lock().unwrap().push(s);
                }
            }),
        )
        .await;

    assert_eq!(outcome, DownloadExecutionOutcome::Completed);
    let delivered = dest_dir.join("My Video.mkv");
    assert!(delivered.exists());
    assert_eq!(std::fs::read(&delivered).unwrap(), b"FAKE_MKV_CONTENT");
    // Working directory cleaned up on completion
    assert!(!engine.job_work_dir(job_id).exists());

    let recorded = stages.lock().unwrap();
    assert!(recorded.contains(&"preparing".to_string()));
    assert!(recorded.contains(&"downloading".to_string()));
    assert!(recorded.contains(&"merging".to_string()));
    assert!(recorded.contains(&"verifying".to_string()));
    assert!(recorded.contains(&"finishing".to_string()));
}

#[cfg(unix)]
#[tokio::test]
async fn media_service_probe_uses_cache_and_invalidates_on_cookie_import() {
    use std::os::unix::fs::PermissionsExt;

    let tmp = TempDir::new().unwrap();
    let fixture_path = tmp.path().join("fixture.json");
    let counter_path = tmp.path().join("invocations.txt");
    std::fs::write(
        &fixture_path,
        serde_json::to_string(&youtube_multi_stream_fixture()).unwrap(),
    )
    .unwrap();

    let fake_ytdlp = tmp.path().join("yt-dlp");
    let script = format!(
        r#"#!/bin/sh
echo "1" >> "{}"
cat "{}"
exit 0
"#,
        counter_path.display(),
        fixture_path.display()
    );
    std::fs::write(&fake_ytdlp, script).unwrap();
    std::fs::set_permissions(&fake_ytdlp, std::fs::Permissions::from_mode(0o755)).unwrap();

    let secret_store = Arc::new(InMemorySecretStore::default());
    let cache = Arc::new(MediaMetadataCache::new());
    let cookies = Arc::new(MediaCookieStore::with_cache(
        secret_store,
        Arc::clone(&cache),
    ));
    let service = MediaService::new(
        MediaToolPaths {
            yt_dlp: fake_ytdlp,
            ffmpeg: None,
            ffprobe: None,
            quickjs: None,
        },
        Arc::clone(&cookies),
        cache,
    )
    .with_temp_root(tmp.path().join("temp"));

    let url = "https://www.youtube.com/watch?v=dQw4w9WgXcQ";
    let m1 = service.probe_metadata(url).await.unwrap();
    let m2 = service.probe_metadata(url).await.unwrap();
    assert_eq!(m1.title, m2.title);
    assert_eq!(
        std::fs::read_to_string(&counter_path).unwrap().lines().count(),
        1,
        "second probe should hit MediaMetadataCache"
    );

    // Importing cookies invalidates the youtube family cache -> triggers fresh probe!
    cookies
        .import_cookies(
            "youtube",
            "# Netscape HTTP Cookie File\n.youtube.com\tTRUE\t/\tTRUE\t0\tSID\tval\n",
        )
        .unwrap();
    let _m3 = service.probe_metadata(url).await.unwrap();
    assert_eq!(
        std::fs::read_to_string(&counter_path).unwrap().lines().count(),
        2,
        "cookie import must invalidate cache and re-probe"
    );
}

// MARK: - 9. Photo-Post Detection, Parsing, Magic Bytes & Download Tests

#[test]
fn photo_post_url_detection_matches_supported_platforms_and_rejects_videos() {
    // Supported public photo-post URLs
    assert_eq!(
        supports_photo_post_url("https://www.pinterest.com/pin/123456789/"),
        Some(MediaPlatform::Pinterest)
    );
    assert_eq!(
        supports_photo_post_url("https://www.pinterest.com/pin/minimal-desk--987654321/"),
        Some(MediaPlatform::Pinterest)
    );
    assert_eq!(
        supports_photo_post_url("https://pin.it/abc123XYZ"),
        Some(MediaPlatform::Pinterest)
    );
    assert_eq!(
        supports_photo_post_url("https://www.instagram.com/p/CxYz12345/"),
        Some(MediaPlatform::Instagram)
    );
    assert_eq!(
        supports_photo_post_url("https://www.instagram.com/photographer/p/CxYz12345/"),
        Some(MediaPlatform::Instagram)
    );
    assert_eq!(
        supports_photo_post_url("https://www.tiktok.com/@creator/photo/7345678901234567890"),
        Some(MediaPlatform::Tiktok)
    );

    // Non-photo / video URLs MUST be rejected
    let rejected = [
        "https://www.instagram.com/reel/CxYz12345/",
        "https://www.instagram.com/tv/CxYz12345/",
        "https://www.instagram.com/photographer/",
        "https://www.tiktok.com/@creator/video/7345678901234567890",
        "https://www.pinterest.com/user/board-name/",
        "https://www.youtube.com/watch?v=dQw4w9WgXcQ",
        "https://www.youtube.com/shorts/abc123",
        "https://evil-pinterest.com/pin/123456789/",
        "https://127.0.0.1/pin/123456789/",
    ];
    for url in rejected {
        assert_eq!(
            supports_photo_post_url(url),
            None,
            "expected non-photo URL to be rejected: {url}"
        );
    }
}

#[test]
fn photo_post_html_meta_and_tiktok_json_parsing_and_video_rejection() {
    // 1. Pinterest OpenGraph pin (including pin.it short URL -> canonical /pin/<id>)
    let pin_html = r#"<!doctype html><html><head>
        <meta property="og:type" content="pinterestapp:pin" />
        <meta property="og:url" content="https://www.pinterest.com/pin/123456789/" />
        <meta property="og:title" content="Nordic Desk &amp; Lamp &#x27;26" />
        <meta property="og:image" content="https://i.pinimg.com/originals/aa/bb/cc/photo.jpg?foo=1&amp;bar=2" />
        <meta property="og:image" content="https://i.pinimg.com/originals/aa/bb/cc/photo.jpg?foo=1&amp;bar=2" />
    </head><body></body></html>"#;

    let pin_post = parse_photo_post_html(
        pin_html,
        "https://pin.it/shortPin1",
        MediaPlatform::Pinterest,
    )
    .expect("pin.it OpenGraph photo post should parse");
    assert_eq!(pin_post.platform, MediaPlatform::Pinterest);
    assert_eq!(pin_post.title, "Nordic Desk & Lamp '26");
    assert_eq!(
        pin_post.images,
        vec!["https://i.pinimg.com/originals/aa/bb/cc/photo.jpg?foo=1&bar=2"]
    );

    // 2. Instagram OpenGraph article+image post and safe MediaMetadata conversion
    let ig_html = r#"<html><head>
        <meta property="og:type" content="article">
        <meta name="medium" content="image">
        <meta property="og:url" content="https://www.instagram.com/p/CxYz12345/">
        <meta property="og:title" content="Sunset &quot;Alps&quot;">
        <meta name="twitter:title" content="Photographer on Instagram">
        <meta property="og:image" content="https://scontent.cdninstagram.com/v/photo1.jpg">
        <meta property="og:image" content="http://insecure.example/ignore.jpg">
        <meta property="og:image" content="https://scontent.cdninstagram.com/v/photo2.jpg">
    </head></html>"#;

    let ig_post = parse_photo_post_html(
        ig_html,
        "https://www.instagram.com/p/CxYz12345/",
        MediaPlatform::Instagram,
    )
    .expect("Instagram photo post should parse");
    assert_eq!(ig_post.title, "Sunset \"Alps\"");
    assert_eq!(ig_post.images.len(), 2);

    let meta = ig_post.to_media_metadata();
    assert!(meta.is_photo_post);
    assert_eq!(meta.photo_items.len(), 2);
    assert_eq!(meta.photo_items[0].photo_index, Some(0));
    assert_eq!(meta.photo_items[1].photo_index, Some(1));
    assert_eq!(meta.photo_items[0].title, "Sunset \"Alps\" (1)");
    assert_eq!(meta.photo_items[1].title, "Sunset \"Alps\" (2)");
    // Source URL stays the canonical page URL, never a signed CDN URL
    assert_eq!(
        meta.photo_items[0].url,
        "https://www.instagram.com/p/CxYz12345/"
    );

    // 3. TikTok __UNIVERSAL_DATA_FOR_REHYDRATION__ photo carousel parsing
    let tiktok_html = r#"<html><head>
        <script id="__UNIVERSAL_DATA_FOR_REHYDRATION__" type="application/json">{
            "__DEFAULT_SCOPE__": {
                "webapp.video-detail": {
                    "itemInfo": {
                        "itemStruct": {
                            "id": "7345678901234567890",
                            "desc": "Tokyo Street Slideshow",
                            "imagePost": {
                                "images": [
                                    { "imageURL": { "urlList": ["http://bad.example/1.jpg", "https://p16-sign.tiktokcdn.com/slide1.webp"] } },
                                    { "imageURL": { "urlList": ["https://p16-sign.tiktokcdn.com/slide2.webp"] } },
                                    { "imageURL": { "urlList": ["https://p16-sign.tiktokcdn.com/slide2.webp"] } }
                                ]
                            }
                        }
                    }
                }
            }
        }</script>
    </head></html>"#;

    let tt_post = parse_photo_post_html(
        tiktok_html,
        "https://www.tiktok.com/@creator/photo/7345678901234567890",
        MediaPlatform::Tiktok,
    )
    .expect("TikTok photo carousel should parse");
    assert_eq!(tt_post.platform, MediaPlatform::Tiktok);
    assert_eq!(tt_post.title, "Tokyo Street Slideshow");
    assert_eq!(
        tt_post.images,
        vec![
            "https://p16-sign.tiktokcdn.com/slide1.webp",
            "https://p16-sign.tiktokcdn.com/slide2.webp",
        ]
    );

    // 4. Reject video posts across platforms
    // 4a. Pinterest/Instagram page exposing og:video must be rejected
    let og_video_html = r#"<html><head>
        <meta property="og:type" content="pinterestapp:pin" />
        <meta property="og:url" content="https://www.pinterest.com/pin/123456789/" />
        <meta property="og:image" content="https://i.pinimg.com/poster.jpg" />
        <meta property="og:video:url" content="https://v1.pinimg.com/videos/mc/720p.mp4" />
    </head></html>"#;
    assert_eq!(
        parse_photo_post_html(
            og_video_html,
            "https://www.pinterest.com/pin/123456789/",
            MediaPlatform::Pinterest,
        ),
        Err(MediaError::NoMedia)
    );

    // 4b. Instagram article post with twitter:title indicating video/reel must be rejected
    let ig_video_html = r#"<html><head>
        <meta property="og:type" content="article" />
        <meta name="medium" content="image" />
        <meta property="og:url" content="https://www.instagram.com/p/CxYz12345/" />
        <meta name="twitter:title" content="Creator on Instagram: Clip • Instagram video" />
        <meta property="og:image" content="https://scontent.cdninstagram.com/v/poster.jpg" />
    </head></html>"#;
    assert_eq!(
        parse_photo_post_html(
            ig_video_html,
            "https://www.instagram.com/p/CxYz12345/",
            MediaPlatform::Instagram,
        ),
        Err(MediaError::NoMedia)
    );

    // 4c. TikTok JSON lacking imagePost (normal video) must be rejected
    let tiktok_video_html = r#"<html><head>
        <script id="__UNIVERSAL_DATA_FOR_REHYDRATION__" type="application/json">{
            "__DEFAULT_SCOPE__": {
                "webapp.video-detail": {
                    "itemInfo": {
                        "itemStruct": {
                            "id": "7345678901234567890",
                            "desc": "Video Only"
                        }
                    }
                }
            }
        }</script>
    </head></html>"#;
    assert_eq!(
        parse_photo_post_html(
            tiktok_video_html,
            "https://www.tiktok.com/@creator/photo/7345678901234567890",
            MediaPlatform::Tiktok,
        ),
        Err(MediaError::NoMedia)
    );

    // 4d. Mismatched canonical post ID must be rejected
    assert_eq!(
        parse_photo_post_html(
            pin_html,
            "https://www.pinterest.com/pin/999999999/",
            MediaPlatform::Pinterest,
        ),
        Err(MediaError::NoMedia)
    );
}

#[test]
fn photo_magic_bytes_detects_all_supported_image_formats_and_rejects_non_images() {
    // JPEG
    assert_eq!(detect_image_extension(&[0xFF, 0xD8, 0xFF, 0xE0]), Some("jpg"));
    // PNG
    assert_eq!(
        detect_image_extension(&[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00]),
        Some("png")
    );
    // GIF87a & GIF89a
    assert_eq!(detect_image_extension(b"GIF87a\x01\x00"), Some("gif"));
    assert_eq!(detect_image_extension(b"GIF89a\x01\x00"), Some("gif"));
    // WebP
    assert_eq!(
        detect_image_extension(b"RIFF\x24\x00\x00\x00WEBPVP8 "),
        Some("webp")
    );
    // HEIC direct brand (`heic`, `heix`) and `mif1` compatible brand
    assert_eq!(
        detect_image_extension(b"\x00\x00\x00\x18ftypheic\x00\x00\x00\x00heic"),
        Some("heic")
    );
    assert_eq!(
        detect_image_extension(b"\x00\x00\x00\x18ftypheix\x00\x00\x00\x00heix"),
        Some("heic")
    );
    assert_eq!(
        detect_image_extension(b"\x00\x00\x00\x18ftypmif1\x00\x00\x00\x00heic"),
        Some("heic")
    );
    // AVIF direct brand (`avif`, `avis`) and `mif1` compatible brand `avif`
    assert_eq!(
        detect_image_extension(b"\x00\x00\x00\x1Cftypavif\x00\x00\x00\x00mif1avif"),
        Some("avif")
    );
    assert_eq!(
        detect_image_extension(b"\x00\x00\x00\x1Cftypavis\x00\x00\x00\x00avis"),
        Some("avif")
    );
    assert_eq!(
        detect_image_extension(b"\x00\x00\x00\x1Cftypmif1\x00\x00\x00\x00miafavif"),
        Some("avif")
    );

    // Non-images / HTML / MP4 / truncated data must be rejected
    assert_eq!(detect_image_extension(b""), None);
    assert_eq!(detect_image_extension(b"<!DOCTYPE html><html>"), None);
    assert_eq!(detect_image_extension(b"\x00\x00\x00\x18ftypmp42\x00\x00\x00\x00isom"), None);
    assert_eq!(detect_image_extension(&[0xFF, 0xD8]), None);
}

#[tokio::test]
async fn photo_item_download_verifies_magic_bytes_and_delivers_atomically() {
    let tmp = TempDir::new().unwrap();
    let dest_dir = tmp.path().join("photos");

    let page_url = "https://www.pinterest.com/pin/123456789/";
    let image_url = "https://i.pinimg.com/originals/test/sample.png";
    let html = format!(
        r#"<html><head>
            <meta property="og:type" content="pinterestapp:pin" />
            <meta property="og:url" content="{page_url}" />
            <meta property="og:title" content="Sample Pin" />
            <meta property="og:image" content="{image_url}" />
        </head></html>"#
    );
    let png_bytes = vec![0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3, 4];

    let html_clone = html.clone();
    let png_clone = png_bytes.clone();
    let (saved_path, size) = download_photo_item_with_fetcher(
        page_url,
        0,
        &dest_dir,
        "Sample Pin",
        false,
        move |url, _limit| {
            let html = html_clone.clone();
            let png = png_clone.clone();
            async move {
                if url == page_url {
                    Ok(html.into_bytes())
                } else if url == image_url {
                    Ok(png)
                } else {
                    Err(MediaError::NoMedia)
                }
            }
        },
    )
    .await
    .expect("valid PNG photo should download and save");

    assert_eq!(saved_path, dest_dir.join("Sample Pin.png"));
    assert_eq!(size, png_bytes.len() as u64);
    assert_eq!(std::fs::read(&saved_path).unwrap(), png_bytes);

    // Invalid image payload (HTML error page instead of image bytes) must fail verification
    let html_clone = html.clone();
    let err = download_photo_item_with_fetcher(
        page_url,
        0,
        &dest_dir,
        "Bad Pin",
        false,
        move |url, _limit| {
            let html = html_clone.clone();
            async move {
                if url == page_url {
                    Ok(html.into_bytes())
                } else {
                    Ok(b"<html>403 Forbidden</html>".to_vec())
                }
            }
        },
    )
    .await
    .unwrap_err();
    assert!(matches!(err, MediaError::FileVerificationFailed(_)));
    assert!(!dest_dir.join("Bad Pin.png").exists());
}
