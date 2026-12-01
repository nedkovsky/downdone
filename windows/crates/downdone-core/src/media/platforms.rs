use serde::{Deserialize, Serialize};
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};
use url::Url;

/// Closed allowlist of 11 supported media platforms.
/// Arbitrary HTTP links and unknown domains are never handed to `yt-dlp`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum MediaPlatform {
    Youtube,
    YoutubeShorts,
    Instagram,
    Tiktok,
    X,
    Facebook,
    Vimeo,
    Vk,
    Rutube,
    Ok,
    Pinterest,
}

impl MediaPlatform {
    pub const ALL: [MediaPlatform; 11] = [
        Self::Youtube,
        Self::YoutubeShorts,
        Self::Instagram,
        Self::Tiktok,
        Self::X,
        Self::Facebook,
        Self::Vimeo,
        Self::Vk,
        Self::Rutube,
        Self::Ok,
        Self::Pinterest,
    ];

    /// Unique cookie/cache families (10 total: `youtube` covers both `Youtube` and `YoutubeShorts`).
    pub const FAMILIES: [&'static str; 10] = [
        "youtube",
        "instagram",
        "tiktok",
        "x",
        "facebook",
        "vimeo",
        "vk",
        "rutube",
        "ok",
        "pinterest",
    ];

    pub const fn id(self) -> &'static str {
        match self {
            Self::Youtube => "youtube",
            Self::YoutubeShorts => "youtubeShorts",
            Self::Instagram => "instagram",
            Self::Tiktok => "tiktok",
            Self::X => "x",
            Self::Facebook => "facebook",
            Self::Vimeo => "vimeo",
            Self::Vk => "vk",
            Self::Rutube => "rutube",
            Self::Ok => "ok",
            Self::Pinterest => "pinterest",
        }
    }

    pub const fn display_name(self) -> &'static str {
        match self {
            Self::Youtube => "YouTube",
            Self::YoutubeShorts => "YouTube Shorts",
            Self::Instagram => "Instagram",
            Self::Tiktok => "TikTok",
            Self::X => "X / Twitter",
            Self::Facebook => "Facebook",
            Self::Vimeo => "Vimeo",
            Self::Vk => "VK",
            Self::Rutube => "Rutube",
            Self::Ok => "Odnoklassniki",
            Self::Pinterest => "Pinterest",
        }
    }

    /// Groups `Youtube` and `YoutubeShorts` as `"youtube"` for caching and cookies.
    pub const fn family(self) -> &'static str {
        match self {
            Self::Youtube | Self::YoutubeShorts => "youtube",
            Self::Instagram => "instagram",
            Self::Tiktok => "tiktok",
            Self::X => "x",
            Self::Facebook => "facebook",
            Self::Vimeo => "vimeo",
            Self::Vk => "vk",
            Self::Rutube => "rutube",
            Self::Ok => "ok",
            Self::Pinterest => "pinterest",
        }
    }

    /// Allowed cookie domains for this platform. Matched strictly by exact domain
    /// or dot-bounded subdomain (e.g. `youtube.com` or `m.youtube.com`, never `notyoutube.com`).
    pub const fn allowed_cookie_domains(self) -> &'static [&'static str] {
        match self {
            Self::Youtube | Self::YoutubeShorts => {
                &["youtube.com", "youtu.be", "youtube-nocookie.com"]
            }
            Self::Instagram => &["instagram.com", "cdninstagram.com"],
            Self::Tiktok => &["tiktok.com", "tiktokv.com", "tiktokcdn.com"],
            Self::X => &["x.com", "twitter.com", "twimg.com", "t.co"],
            Self::Facebook => &["facebook.com", "fb.com", "fb.watch", "fbcdn.net"],
            Self::Vimeo => &["vimeo.com", "vimeocdn.com"],
            Self::Vk => &["vk.com", "vk.ru", "vkvideo.ru", "userapi.com", "vk-cdn.net"],
            Self::Rutube => &["rutube.ru"],
            Self::Ok => &["ok.ru", "odnoklassniki.ru", "mycdn.me"],
            Self::Pinterest => &["pinterest.com", "pin.it", "pinimg.com"],
        }
    }

    pub fn from_family(family: &str) -> Option<Self> {
        match family.trim().to_ascii_lowercase().as_str() {
            "youtube" | "youtubeshorts" | "youtube_shorts" => Some(Self::Youtube),
            "instagram" => Some(Self::Instagram),
            "tiktok" => Some(Self::Tiktok),
            "x" | "twitter" => Some(Self::X),
            "facebook" => Some(Self::Facebook),
            "vimeo" => Some(Self::Vimeo),
            "vk" => Some(Self::Vk),
            "rutube" => Some(Self::Rutube),
            "ok" | "odnoklassniki" => Some(Self::Ok),
            "pinterest" => Some(Self::Pinterest),
            _ => None,
        }
    }

    pub fn from_extractor_key(key: &str) -> Option<Self> {
        let lower = key.trim().to_ascii_lowercase();
        if lower.starts_with("youtube") {
            return Some(if lower.contains("short") {
                Self::YoutubeShorts
            } else {
                Self::Youtube
            });
        }
        if lower.starts_with("instagram") {
            return Some(Self::Instagram);
        }
        if lower.starts_with("tiktok") {
            return Some(Self::Tiktok);
        }
        if lower.starts_with("twitter") {
            return Some(Self::X);
        }
        if lower.starts_with("facebook") {
            return Some(Self::Facebook);
        }
        if lower.starts_with("vimeo") {
            return Some(Self::Vimeo);
        }
        if lower.starts_with("vk") || lower.contains("vkvideo") {
            return Some(Self::Vk);
        }
        if lower.starts_with("rutube") {
            return Some(Self::Rutube);
        }
        if lower.starts_with("ok.ru") || lower.starts_with("odnoklassniki") {
            return Some(Self::Ok);
        }
        if lower.starts_with("pinterest") {
            return Some(Self::Pinterest);
        }
        None
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum MediaUrlKind {
    Video,
    Playlist,
    Channel,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MediaPlatformMatch {
    pub platform: MediaPlatform,
    pub normalized_url: String,
    pub kind: MediaUrlKind,
    pub is_collection: bool,
}

/// Checks whether `host` equals `domain` or is a dot-bounded subdomain of `domain`.
pub fn host_matches_domain(host: &str, domain: &str) -> bool {
    let host = host.to_ascii_lowercase();
    let domain = domain.to_ascii_lowercase();
    if host == domain {
        return true;
    }
    host.len() > domain.len() + 1
        && host.ends_with(&domain)
        && host.as_bytes()[host.len() - domain.len() - 1] == b'.'
}

pub fn is_private_ip(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => is_private_ipv4(v4),
        IpAddr::V6(v6) => is_private_ipv6(v6),
    }
}

fn is_private_ipv4(ip: Ipv4Addr) -> bool {
    let [a, b, _, _] = ip.octets();
    a == 0
        || a == 10
        || a == 127
        || (a == 169 && b == 254)
        || (a == 172 && (16..=31).contains(&b))
        || (a == 192 && b == 168)
        || (a == 100 && (64..=127).contains(&b))
        || a >= 224
}

fn is_private_ipv6(ip: Ipv6Addr) -> bool {
    if let Some(v4) = ip.to_ipv4_mapped() {
        return is_private_ipv4(v4);
    }
    let octets = ip.octets();
    if octets.iter().all(|&b| b == 0) {
        return true; // ::
    }
    if octets[..15].iter().all(|&b| b == 0) && octets[15] == 1 {
        return true; // ::1
    }
    if (octets[0] & 0xfe) == 0xfc {
        return true; // fc00::/7
    }
    if octets[0] == 0xfe && (octets[1] & 0xc0) == 0x80 {
        return true; // fe80::/10
    }
    if octets[0] == 0xff {
        return true; // multicast
    }
    false
}

/// Returns true if `host` is localhost, `.local`, or any IP literal in private/reserved space.
pub fn is_private_host(host: &str) -> bool {
    let trimmed = host.trim().trim_matches(|c| c == '[' || c == ']');
    let lower = trimmed.to_ascii_lowercase();
    if lower.is_empty() || lower == "localhost" || lower.ends_with(".local") {
        return true;
    }
    if let Ok(ip) = lower.parse::<IpAddr>() {
        return is_private_ip(ip);
    }
    false
}

/// Validates that a URL is public HTTPS with no userinfo, no non-standard port,
/// and no private/local literal host (used for thumbnails and playlist items).
pub fn is_public_https_url(raw: &str) -> bool {
    let Ok(url) = Url::parse(raw.trim()) else {
        return false;
    };
    if url.scheme() != "https" {
        return false;
    }
    if !url.username().is_empty() || url.password().is_some() {
        return false;
    }
    if let Some(port) = url.port() {
        if port != 443 {
            return false;
        }
    }
    let Some(host) = url.host_str() else {
        return false;
    };
    if host.is_empty() || host.ends_with('.') || is_private_host(host) {
        return false;
    }
    // Reject any literal IP addresses even if public when host is an IPv4/IPv6?
    // Public CDN IPs over HTTPS are rare, but checking `is_private_host` already blocks all private IPs.
    true
}

fn detect_platform(host: &str, path_lower: &str) -> Option<MediaPlatform> {
    if host == "youtu.be" || host_matches_domain(host, "youtube.com") {
        if path_lower == "/shorts" || path_lower.starts_with("/shorts/") {
            return Some(MediaPlatform::YoutubeShorts);
        }
        return Some(MediaPlatform::Youtube);
    }
    if host_matches_domain(host, "instagram.com") {
        return Some(MediaPlatform::Instagram);
    }
    if host_matches_domain(host, "tiktok.com") {
        return Some(MediaPlatform::Tiktok);
    }
    if host_matches_domain(host, "x.com") || host_matches_domain(host, "twitter.com") {
        return Some(MediaPlatform::X);
    }
    if host == "fb.watch"
        || host_matches_domain(host, "fb.com")
        || host_matches_domain(host, "facebook.com")
    {
        return Some(MediaPlatform::Facebook);
    }
    if host_matches_domain(host, "vimeo.com") {
        return Some(MediaPlatform::Vimeo);
    }
    if host_matches_domain(host, "vk.com")
        || host_matches_domain(host, "vk.ru")
        || host_matches_domain(host, "vkvideo.ru")
    {
        return Some(MediaPlatform::Vk);
    }
    if host_matches_domain(host, "rutube.ru") {
        return Some(MediaPlatform::Rutube);
    }
    if host_matches_domain(host, "ok.ru") || host_matches_domain(host, "odnoklassniki.ru") {
        return Some(MediaPlatform::Ok);
    }
    if host == "pin.it" || host_matches_domain(host, "pinterest.com") {
        return Some(MediaPlatform::Pinterest);
    }
    None
}

fn classify_youtube_kind(url: &Url) -> MediaUrlKind {
    let path_lower = url.path().to_ascii_lowercase();
    let segments: Vec<&str> = path_lower
        .split('/')
        .filter(|segment| !segment.is_empty())
        .collect();

    if segments.first().copied() == Some("playlist") {
        return MediaUrlKind::Playlist;
    }

    if let Some(&first) = segments.first() {
        if first.starts_with('@')
            || matches!(first, "channel" | "c" | "user") && segments.len() >= 2
        {
            return MediaUrlKind::Channel;
        }
    }

    // Watch URLs with `?v=...&list=...` explicitly stay single videos!
    MediaUrlKind::Video
}

/// Classifies a URL against the closed 11-platform media allowlist.
///
/// Rejects non-HTTP(S) schemes, userinfo (`user:pass@host`), non-standard ports,
/// trailing-dot hosts, private/local hosts, and non-allowlisted domains.
pub fn classify_media_url(raw: &str) -> Option<MediaPlatformMatch> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    let mut url = Url::parse(trimmed).ok()?;

    let scheme = url.scheme();
    if scheme != "http" && scheme != "https" {
        return None;
    }

    if !url.username().is_empty() || url.password().is_some() {
        return None;
    }

    if let Some(port) = url.port() {
        let allowed_port = (scheme == "http" && port == 80) || (scheme == "https" && port == 443);
        if !allowed_port {
            return None;
        }
    }

    let host = url.host_str()?.to_ascii_lowercase();
    if host.is_empty() || host.ends_with('.') || is_private_host(&host) {
        return None;
    }

    let path_lower = url.path().to_ascii_lowercase();
    let platform = detect_platform(&host, &path_lower)?;

    let kind = match platform {
        MediaPlatform::Youtube => classify_youtube_kind(&url),
        _ => MediaUrlKind::Video,
    };

    // Upgrade HTTP to HTTPS and drop explicit default ports.
    if url.scheme() == "http" {
        let _ = url.set_port(None);
        let _ = url.set_scheme("https");
    } else if url.port() == Some(443) {
        let _ = url.set_port(None);
    }

    Some(MediaPlatformMatch {
        platform,
        normalized_url: url.to_string(),
        kind,
        is_collection: matches!(kind, MediaUrlKind::Playlist | MediaUrlKind::Channel),
    })
}

/// Appends `/videos` to bare YouTube channel URLs so `yt-dlp --flat-playlist` lists uploads cleanly.
pub fn youtube_channel_listing_url(raw: &str) -> String {
    let Ok(mut url) = Url::parse(raw) else {
        return raw.to_string();
    };
    let segments: Vec<String> = url
        .path()
        .split('/')
        .filter(|s| !s.is_empty())
        .map(ToOwned::to_owned)
        .collect();

    let is_bare_channel = (segments.len() == 1 && segments[0].starts_with('@'))
        || (segments.len() == 2
            && matches!(
                segments[0].to_ascii_lowercase().as_str(),
                "channel" | "user" | "c"
            ));

    if is_bare_channel {
        let new_path = format!("/{}/videos", segments.join("/"));
        url.set_path(&new_path);
        return url.to_string();
    }
    raw.to_string()
}
