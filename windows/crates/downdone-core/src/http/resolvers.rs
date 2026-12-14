use crate::http::policy::{
    is_attachment_disposition, parse_content_disposition_filename, percent_decode_utf8,
    resolve_and_validate_host_with_policy, safe_local_name, validate_url_with_policy, HttpError,
};
use futures_util::StreamExt;
use reqwest::header::{
    ACCEPT, ACCEPT_ENCODING, CONTENT_DISPOSITION, CONTENT_LENGTH, CONTENT_RANGE, CONTENT_TYPE,
    IF_RANGE, LOCATION, RANGE, USER_AGENT,
};
use reqwest::redirect::Policy;
use reqwest::{Client, Method, Response};
use serde::{Deserialize, Serialize};
use std::time::Duration;
use url::{Host, Url};

pub const MAX_REDIRECTS: usize = 10;
pub const MAX_HTML_PROBE_BYTES: usize = 256 * 1024;
pub const YANDEX_PUBLIC_API_BASE: &str = "https://cloud-api.yandex.net/v1/disk/public/resources";
pub const MAX_TEMPORARY_URL_REFRESH_ATTEMPTS: usize = 2;
pub const DEFAULT_BROWSER_GUIDANCE: &str =
    "To get this file, open the cloud page and click its download button.";
const DEFAULT_USER_AGENT: &str = "DownDone/1.0 (Windows)";
const YANDEX_PAGE_SIZE: usize = 200;
const YANDEX_MAX_PAGES: usize = 10_000;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum CloudBrowserRequiredReason {
    WebPage,
    HtmlInsteadOfFile,
    ConfirmationRequired,
    AuthorizationRequired,
    UnsupportedFolder,
    UnsupportedShareForm,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(
    tag = "kind",
    rename_all = "camelCase",
    rename_all_fields = "camelCase"
)]
pub enum CloudLinkDisposition {
    DirectFile,
    BrowserRequired {
        reason: CloudBrowserRequiredReason,
        page_url: String,
        message: String,
    },
    TemporaryUrlRefreshNeeded {
        reason: String,
    },
    AccessDeniedOrRemoved {
        reason: String,
        #[serde(skip_serializing_if = "Option::is_none")]
        page_url: Option<String>,
        can_replace_link: bool,
    },
    NetworkUnavailable {
        message: String,
    },
    PolicyBlocked {
        message: String,
    },
}

pub fn is_html_content_type(raw: Option<&str>) -> bool {
    let Some(raw) = raw else { return false };
    let mime = raw
        .split(';')
        .next()
        .map(|s| s.trim().to_ascii_lowercase())
        .unwrap_or_default();
    mime == "text/html" || mime == "application/xhtml+xml"
}

pub fn is_html_expected_file(file_name: &str) -> bool {
    let ext = std::path::Path::new(file_name)
        .extension()
        .and_then(|e| e.to_str())
        .map(|e| e.to_ascii_lowercase())
        .unwrap_or_default();
    matches!(ext.as_str(), "html" | "htm" | "xhtml" | "mhtml")
}

pub fn looks_like_html_payload(data: &[u8]) -> bool {
    if data.is_empty() {
        return false;
    }
    let slice = &data[..data.len().min(512)];
    let slice = slice.strip_prefix(&[0xEF, 0xBB, 0xBF]).unwrap_or(slice);
    let text = String::from_utf8_lossy(slice);
    let trimmed = text.trim_start().to_ascii_lowercase();
    trimmed.starts_with("<!doctype html")
        || trimmed.starts_with("<html")
        || trimmed.starts_with("<head")
        || trimmed.starts_with("<body")
        || trimmed.starts_with("<script")
        || (trimmed.starts_with("<!--")
            && (trimmed.contains("<html") || trimmed.contains("<!doctype html")))
}

fn sanitize_page_url(raw: Option<&str>, allow_private: bool) -> Option<String> {
    let raw = raw?.trim();
    if raw.is_empty() {
        return None;
    }
    validate_url_with_policy(raw, allow_private)
        .ok()
        .map(|u| u.to_string())
}

pub fn classify_resolved_link(
    resolved: &ResolvedLink,
    allow_private: bool,
) -> CloudLinkDisposition {
    let ResolvedLinkKind::HtmlPage { .. } = resolved.kind else {
        return CloudLinkDisposition::DirectFile;
    };
    let Some(page_url) = sanitize_page_url(Some(&resolved.original_url), allow_private) else {
        return CloudLinkDisposition::PolicyBlocked {
            message: "This link is blocked by the URL security policy.".to_string(),
        };
    };
    let reason = resolved
        .browser_reason
        .unwrap_or(CloudBrowserRequiredReason::WebPage);
    let message = resolved
        .browser_message
        .as_deref()
        .filter(|m| !m.trim().is_empty())
        .unwrap_or(DEFAULT_BROWSER_GUIDANCE)
        .to_string();
    CloudLinkDisposition::BrowserRequired {
        reason,
        page_url,
        message,
    }
}

pub fn classify_cloud_link_error(
    error: &HttpError,
    url: Option<&str>,
    http_status: Option<u16>,
    content_type: Option<&str>,
    is_temporary_direct_url: bool,
    started_from_browser: bool,
    allow_private: bool,
) -> CloudLinkDisposition {
    match error {
        HttpError::InvalidUrl(_)
        | HttpError::UnsupportedScheme
        | HttpError::CredentialsNotAllowed
        | HttpError::UrlTooLong
        | HttpError::ForbiddenHost(_)
        | HttpError::BlockedAddress(_)
        | HttpError::InvalidPort(_) => {
            return CloudLinkDisposition::PolicyBlocked {
                message: error.to_string(),
            };
        }
        _ => {}
    }

    let safe_page_url = match url {
        Some(raw) => match sanitize_page_url(Some(raw), allow_private) {
            Some(valid) => Some(valid),
            None => {
                return CloudLinkDisposition::PolicyBlocked {
                    message: "This link is blocked by the URL security policy.".to_string(),
                };
            }
        },
        None => None,
    };

    if is_html_content_type(content_type) {
        if !started_from_browser {
            if let Some(page_url) = safe_page_url {
                return CloudLinkDisposition::BrowserRequired {
                    reason: CloudBrowserRequiredReason::HtmlInsteadOfFile,
                    page_url,
                    message: DEFAULT_BROWSER_GUIDANCE.to_string(),
                };
            }
        }
        return CloudLinkDisposition::AccessDeniedOrRemoved {
            reason: "The link returned an HTML web page instead of the expected file.".to_string(),
            page_url: safe_page_url,
            can_replace_link: true,
        };
    }

    if let Some(status) = http_status {
        if is_temporary_direct_url && matches!(status, 401 | 403 | 407 | 410) {
            return CloudLinkDisposition::TemporaryUrlRefreshNeeded {
                reason: "The temporary download address expired; refreshing from the source link."
                    .to_string(),
            };
        }
        if status == 429 || (500..=599).contains(&status) {
            return CloudLinkDisposition::NetworkUnavailable {
                message: format!("The server is temporarily unavailable (HTTP {status})."),
            };
        }
    }

    match error {
        HttpError::AuthorizationRequired(details) => {
            if !started_from_browser {
                if let Some(page_url) = safe_page_url {
                    return CloudLinkDisposition::BrowserRequired {
                        reason: CloudBrowserRequiredReason::AuthorizationRequired,
                        page_url,
                        message: DEFAULT_BROWSER_GUIDANCE.to_string(),
                    };
                }
            }
            CloudLinkDisposition::AccessDeniedOrRemoved {
                reason: details.clone(),
                page_url: safe_page_url,
                can_replace_link: true,
            }
        }
        HttpError::UnsupportedFolder(details) => {
            if !started_from_browser {
                if let Some(page_url) = safe_page_url {
                    let message = if details.trim().is_empty() {
                        DEFAULT_BROWSER_GUIDANCE.to_string()
                    } else {
                        format!("{DEFAULT_BROWSER_GUIDANCE} {details}")
                    };
                    return CloudLinkDisposition::BrowserRequired {
                        reason: CloudBrowserRequiredReason::UnsupportedFolder,
                        page_url,
                        message,
                    };
                }
            }
            CloudLinkDisposition::AccessDeniedOrRemoved {
                reason: error.to_string(),
                page_url: safe_page_url,
                can_replace_link: true,
            }
        }
        HttpError::AccessDenied(_) => {
            if is_temporary_direct_url {
                CloudLinkDisposition::TemporaryUrlRefreshNeeded {
                    reason: error.to_string(),
                }
            } else {
                CloudLinkDisposition::AccessDeniedOrRemoved {
                    reason: error.to_string(),
                    page_url: safe_page_url,
                    can_replace_link: true,
                }
            }
        }
        HttpError::NotFound(code) => {
            if is_temporary_direct_url && *code == 410 {
                CloudLinkDisposition::TemporaryUrlRefreshNeeded {
                    reason: error.to_string(),
                }
            } else {
                CloudLinkDisposition::AccessDeniedOrRemoved {
                    reason: error.to_string(),
                    page_url: safe_page_url,
                    can_replace_link: true,
                }
            }
        }
        HttpError::QuotaExceeded(_) => CloudLinkDisposition::AccessDeniedOrRemoved {
            reason: error.to_string(),
            page_url: safe_page_url,
            can_replace_link: true,
        },
        HttpError::UnsupportedResource(_) | HttpError::TooManyRedirects => {
            if !started_from_browser {
                if let Some(page_url) = safe_page_url {
                    return CloudLinkDisposition::BrowserRequired {
                        reason: CloudBrowserRequiredReason::UnsupportedShareForm,
                        page_url,
                        message: DEFAULT_BROWSER_GUIDANCE.to_string(),
                    };
                }
            }
            CloudLinkDisposition::AccessDeniedOrRemoved {
                reason: error.to_string(),
                page_url: safe_page_url,
                can_replace_link: true,
            }
        }
        HttpError::Network(_)
        | HttpError::UnresolvedHost(_)
        | HttpError::RateLimited
        | HttpError::ServerError(_, _) => CloudLinkDisposition::NetworkUnavailable {
            message: error.to_string(),
        },
        HttpError::InvalidResponse(_) | HttpError::Proxy(_) | HttpError::Rpc(_) | HttpError::Io(_) => {
            CloudLinkDisposition::AccessDeniedOrRemoved {
                reason: error.to_string(),
                page_url: safe_page_url,
                can_replace_link: true,
            }
        }
        _ => CloudLinkDisposition::AccessDeniedOrRemoved {
            reason: error.to_string(),
            page_url: safe_page_url,
            can_replace_link: true,
        },
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PublicFolderItem {
    pub name: String,
    pub path: String,
    pub is_directory: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub size_bytes: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub mime_type: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sha256: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub md5: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ResolvedLinkKind {
    DirectHttp,
    YandexPublicFile,
    YandexPublicFolder,
    GoogleDrivePublic,
    DropboxPublic,
    OneDrivePublic,
    HtmlPage {
        #[serde(skip_serializing_if = "Option::is_none")]
        title: Option<String>,
    },
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ResolvedLink {
    pub original_url: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub direct_url: Option<String>,
    pub kind: ResolvedLinkKind,
    pub provider_id: String,
    pub provider_name: String,
    pub file_name: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub size_bytes: Option<u64>,
    pub is_folder: bool,
    pub supports_resume: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub folder_items: Option<Vec<PublicFolderItem>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sha256: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub md5: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub warning: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub browser_reason: Option<CloudBrowserRequiredReason>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub browser_message: Option<String>,
}

// ============================================================================
// Pure Cloud URL Pattern Classifiers & HTML Parsers
// ============================================================================

const YANDEX_PUBLIC_HOSTS: &[&str] = &[
    "disk.yandex.ru",
    "disk.yandex.com",
    "disk.yandex.kz",
    "disk.yandex.by",
    "disk.yandex.ua",
    "disk.yandex.com.tr",
    "yadi.sk",
];

const YANDEX_DOWNLOAD_DOMAINS: &[&str] = &[
    "yandex.ru",
    "yandex.com",
    "yandex.net",
    "yandex.kz",
    "yandex.by",
    "yandex.ua",
    "yandex.com.tr",
    "yadi.sk",
];

pub fn is_yandex_public_url(url: &Url) -> bool {
    normalize_yandex_public_url(url).is_some()
}

pub fn normalize_yandex_public_url(url: &Url) -> Option<Url> {
    if !matches!(url.scheme(), "http" | "https") {
        return None;
    }
    let host = url.host_str()?.to_ascii_lowercase();
    if !YANDEX_PUBLIC_HOSTS.contains(&host.as_str()) {
        return None;
    }
    let path = url.path();
    if !(path.starts_with("/d/") || path.starts_with("/i/")) {
        return None;
    }
    if path.len() <= 3 || path[3..].trim_matches('/').is_empty() {
        return None;
    }
    let mut normalized = Url::parse(&format!("https://{host}{path}")).ok()?;
    normalized.set_fragment(None);
    Some(normalized)
}

pub(crate) fn normalize_yandex_public_key_str(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    let candidate = if trimmed.contains("://") {
        trimmed.to_string()
    } else {
        format!("https://{trimmed}")
    };
    let parsed = Url::parse(&candidate).ok()?;
    normalize_yandex_public_url(&parsed).map(|u| u.to_string())
}

pub(crate) fn is_allowed_yandex_download_url(url: &Url) -> bool {
    if url.scheme() != "https" {
        return false;
    }
    let Some(Host::Domain(host)) = url.host() else {
        return false;
    };
    let lower = host.to_ascii_lowercase();
    YANDEX_DOWNLOAD_DOMAINS
        .iter()
        .any(|d| lower == *d || lower.ends_with(&format!(".{d}")))
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum GoogleDocKind {
    Document,
    Spreadsheets,
    Presentation,
}

impl GoogleDocKind {
    pub fn path_segment(self) -> &'static str {
        match self {
            Self::Document => "document",
            Self::Spreadsheets => "spreadsheets",
            Self::Presentation => "presentation",
        }
    }

    pub fn default_export_format(self) -> &'static str {
        match self {
            Self::Document => "docx",
            Self::Spreadsheets => "xlsx",
            Self::Presentation => "pptx",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum GoogleDriveUrlKind {
    File {
        id: String,
        resource_key: Option<String>,
    },
    Folder {
        id: String,
    },
    Doc {
        kind: GoogleDocKind,
        id: String,
    },
}

pub fn parse_google_drive_url(url: &Url) -> Option<GoogleDriveUrlKind> {
    let host = url.host_str()?.to_ascii_lowercase();
    if host != "drive.google.com" && host != "docs.google.com" {
        return None;
    }

    let resource_key = url
        .query_pairs()
        .find(|(k, _)| k == "resourcekey")
        .map(|(_, v)| v.into_owned())
        .filter(|v| !v.is_empty());

    let query_id = url
        .query_pairs()
        .find(|(k, _)| k == "id")
        .map(|(_, v)| v.into_owned())
        .filter(|v| !v.is_empty());

    let path = url.path();
    let segments: Vec<&str> = path.split('/').filter(|s| !s.is_empty()).collect();

    if host == "drive.google.com" {
        if let Some(id) = query_id {
            if matches!(path, "/open" | "/uc" | "/u" | "/" | "") {
                return Some(GoogleDriveUrlKind::File { id, resource_key });
            }
        }
        if segments.len() >= 3 && segments[0] == "file" && segments[1] == "d" {
            return Some(GoogleDriveUrlKind::File {
                id: segments[2].to_string(),
                resource_key,
            });
        }
        // /drive/folders/<id>, /folders/<id>, /drive/u/0/folders/<id>
        if let Some(pos) = segments.iter().position(|&s| s == "folders") {
            if let Some(id) = segments.get(pos + 1) {
                if !id.is_empty() {
                    return Some(GoogleDriveUrlKind::Folder { id: (*id).to_string() });
                }
            }
        }
        return None;
    }

    // docs.google.com/{document,spreadsheets,presentation}/d/<id>
    if host == "docs.google.com" {
        let mut idx = 0;
        let doc_kind = match segments.get(idx).copied() {
            Some("document") => Some(GoogleDocKind::Document),
            Some("spreadsheets") => Some(GoogleDocKind::Spreadsheets),
            Some("presentation") => Some(GoogleDocKind::Presentation),
            _ => None,
        }?;
        idx += 1;
        // Handle optional `/u/<n>` before `/d/<id>`
        if segments.get(idx) == Some(&"u") && segments.len() > idx + 2 {
            idx += 2;
        }
        if segments.get(idx) == Some(&"d") {
            if let Some(id) = segments.get(idx + 1) {
                if !id.is_empty() {
                    return Some(GoogleDriveUrlKind::Doc {
                        kind: doc_kind,
                        id: (*id).to_string(),
                    });
                }
            }
        }
    }

    None
}

pub fn google_drive_download_url(kind: &GoogleDriveUrlKind) -> Option<Url> {
    match kind {
        GoogleDriveUrlKind::File { id, resource_key } => {
            let mut url = Url::parse("https://drive.google.com/uc").ok()?;
            {
                let mut pairs = url.query_pairs_mut();
                pairs.append_pair("id", id);
                pairs.append_pair("export", "download");
                if let Some(rk) = resource_key {
                    pairs.append_pair("resourcekey", rk);
                }
            }
            Some(url)
        }
        GoogleDriveUrlKind::Doc { kind, id } => {
            let base = format!(
                "https://docs.google.com/{}/d/{}/export",
                kind.path_segment(),
                id
            );
            let mut url = Url::parse(&base).ok()?;
            url.query_pairs_mut()
                .append_pair("format", kind.default_export_format());
            Some(url)
        }
        GoogleDriveUrlKind::Folder { .. } => None,
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum GoogleDriveHtmlClassification {
    VirusScanConfirm {
        action: Option<String>,
        uuid: Option<String>,
        fields: Vec<(String, String)>,
    },
    QuotaExceeded,
    LoginRequired,
    NotFound,
    Unknown,
}

pub fn classify_google_drive_html(html: &str) -> GoogleDriveHtmlClassification {
    let lower = html.to_ascii_lowercase();

    let fields = extract_html_form_inputs(html);
    let action = extract_html_form_action(html);
    let has_confirm_form = fields
        .iter()
        .any(|(k, v)| k.eq_ignore_ascii_case("confirm") && !v.is_empty())
        || lower.contains("id=\"download-form\"")
        || lower.contains("id='download-form'");

    if lower.contains("virus scan warning")
        || lower.contains("google drive cannot scan this file for viruses")
        || lower.contains("cannot scan this file")
        || has_confirm_form
    {
        let uuid = fields
            .iter()
            .find(|(k, _)| k.eq_ignore_ascii_case("uuid"))
            .map(|(_, v)| v.clone())
            .filter(|v| !v.is_empty())
            .or_else(|| extract_query_token(html, "uuid="));
        return GoogleDriveHtmlClassification::VirusScanConfirm {
            action,
            uuid,
            fields,
        };
    }

    if lower.contains("too many users have viewed or downloaded this file recently")
        || lower.contains("download quota exceeded")
        || lower.contains("quota exceeded")
        || lower.contains("tried to download at the same time")
    {
        return GoogleDriveHtmlClassification::QuotaExceeded;
    }

    if lower.contains("accounts.google.com")
        || lower.contains("sign in")
        || lower.contains("servicelogin")
    {
        return GoogleDriveHtmlClassification::LoginRequired;
    }

    if lower.contains("file you have requested does not exist")
        || lower.contains("sorry, unable to open the file")
        || lower.contains("error 404")
        || lower.contains("not found")
    {
        return GoogleDriveHtmlClassification::NotFound;
    }

    GoogleDriveHtmlClassification::Unknown
}

pub fn build_google_drive_confirmed_urls(
    html: &str,
    fallback_direct: &Url,
    resource_key: Option<&str>,
) -> Vec<Url> {
    let mut candidates = Vec::new();
    let fields = extract_html_form_inputs(html);
    let form_action = extract_html_form_action(html)
        .unwrap_or_else(|| "https://drive.usercontent.google.com/download".to_string());

    if !fields.is_empty() {
        if let Ok(mut action_url) = Url::parse(&form_action) {
            let mut existing_keys: Vec<String> = action_url
                .query_pairs()
                .map(|(k, _)| k.into_owned())
                .collect();
            {
                let mut pairs = action_url.query_pairs_mut();
                for (name, value) in &fields {
                    if !value.is_empty() && !existing_keys.iter().any(|k| k == name) {
                        pairs.append_pair(name, value);
                        existing_keys.push(name.clone());
                    }
                }
                if let Some(rk) = resource_key {
                    if !rk.is_empty() && !existing_keys.iter().any(|k| k == "resourcekey") {
                        pairs.append_pair("resourcekey", rk);
                    }
                }
            }
            candidates.push(action_url);
        }
    }

    let uuid = fields
        .iter()
        .find(|(k, _)| k.eq_ignore_ascii_case("uuid"))
        .map(|(_, v)| v.clone())
        .filter(|v| !v.is_empty())
        .or_else(|| extract_query_token(html, "uuid="));

    let mut legacy = fallback_direct.clone();
    let has_confirm = legacy.query_pairs().any(|(k, _)| k == "confirm");
    let has_uuid = legacy.query_pairs().any(|(k, _)| k == "uuid");
    {
        let mut pairs = legacy.query_pairs_mut();
        if !has_confirm {
            pairs.append_pair("confirm", "t");
        }
        if let Some(u) = uuid {
            if !has_uuid {
                pairs.append_pair("uuid", &u);
            }
        }
    }
    candidates.push(legacy);
    candidates
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DropboxUrlKind {
    File { path: String },
    ZipFolder { path: String },
    LegacyFolder { path: String },
}

pub fn parse_dropbox_url(url: &Url) -> Option<DropboxUrlKind> {
    let host = url.host_str()?.to_ascii_lowercase();
    if host != "dropbox.com"
        && host != "www.dropbox.com"
        && host != "dl.dropboxusercontent.com"
    {
        return None;
    }

    let segments: Vec<&str> = url.path().split('/').filter(|s| !s.is_empty()).collect();
    if segments.first() == Some(&"s") && segments.len() >= 2 {
        let path = if segments.len() >= 3 {
            format!("/s/{}/{}", segments[1], segments[2])
        } else {
            format!("/s/{}", segments[1])
        };
        return Some(DropboxUrlKind::File { path });
    }
    if segments.len() >= 3 && segments[0] == "scl" && segments[1] == "fi" {
        let name = segments.get(3).copied().filter(|s| !s.is_empty()).unwrap_or("file");
        return Some(DropboxUrlKind::File {
            path: format!("/scl/fi/{}/{}", segments[2], name),
        });
    }
    if segments.len() >= 3 && segments[0] == "scl" && segments[1] == "fo" {
        let name = segments.get(3).copied().filter(|s| !s.is_empty()).unwrap_or("folder");
        return Some(DropboxUrlKind::ZipFolder {
            path: format!("/scl/fo/{}/{}", segments[2], name),
        });
    }
    if segments.first() == Some(&"sh") && segments.len() >= 2 {
        return Some(DropboxUrlKind::LegacyFolder {
            path: url.path().to_string(),
        });
    }
    None
}

/// Builds a canonical `www.dropbox.com` direct download URL preserving `rlkey` and setting `dl=1`.
pub fn build_dropbox_direct_url(url: &Url, kind: &DropboxUrlKind) -> Option<Url> {
    let path = match kind {
        DropboxUrlKind::File { path } | DropboxUrlKind::ZipFolder { path } => path.as_str(),
        DropboxUrlKind::LegacyFolder { .. } => return None,
    };
    let mut out = Url::parse(&format!("https://www.dropbox.com{path}")).ok()?;
    {
        let mut pairs = out.query_pairs_mut();
        for (k, v) in url.query_pairs() {
            if k != "dl" && k != "raw" {
                pairs.append_pair(&k, &v);
            }
        }
        pairs.append_pair("dl", "1");
    }
    Some(out)
}

/// Builds a `dl.dropboxusercontent.com` URL preserving `rlkey` and setting `dl=1`.
pub fn build_dropbox_usercontent_url(url: &Url, path: &str) -> Option<Url> {
    let mut out = Url::parse(&format!("https://dl.dropboxusercontent.com{path}")).ok()?;
    {
        let mut pairs = out.query_pairs_mut();
        for (k, v) in url.query_pairs() {
            if k != "dl" && k != "raw" {
                pairs.append_pair(&k, &v);
            }
        }
        pairs.append_pair("dl", "1");
    }
    Some(out)
}

pub fn is_onedrive_public_url(url: &Url) -> bool {
    let Some(host) = url.host_str().map(|h| h.to_ascii_lowercase()) else {
        return false;
    };
    if host == "1drv.ms" || host == "onedrive.live.com" {
        return true;
    }
    host == "sharepoint.com" || host.ends_with(".sharepoint.com")
}

pub fn is_onedrive_folder_url(url: &Url) -> bool {
    let lower_path = url.path().to_ascii_lowercase();
    if let Some(host) = url.host_str().map(|h| h.to_ascii_lowercase()) {
        if host == "onedrive.live.com"
            && lower_path.split('/').any(|s| s == "folders")
            && !lower_path.contains("download")
        {
            return true;
        }
        if (host == "sharepoint.com" || host.ends_with(".sharepoint.com"))
            && lower_path.contains("/:f:/")
        {
            return true;
        }
    }
    false
}

// ============================================================================
// HTML Helpers (no regex dependency required)
// ============================================================================

pub fn extract_html_title(html: &str) -> Option<String> {
    let lower = html.to_ascii_lowercase();
    let start_tag = lower.find("<title")?;
    let after_open = html[start_tag..].find('>')? + start_tag + 1;
    let close_rel = lower[after_open..].find("</title>")?;
    let raw = html[after_open..after_open + close_rel].trim();
    let collapsed = raw.split_whitespace().collect::<Vec<_>>().join(" ");
    if collapsed.is_empty() {
        None
    } else {
        Some(decode_basic_html_entities(&collapsed))
    }
}

fn extract_html_form_action(html: &str) -> Option<String> {
    let mut rest = html;
    while let Some(pos) = find_ascii_case_insensitive(rest, "<form") {
        let tag_start = &rest[pos..];
        let Some(end) = tag_start.find('>') else {
            break;
        };
        let tag = &tag_start[..=end];
        if let Some(action) = extract_html_attr(tag, "action") {
            let decoded = decode_basic_html_entities(&action);
            if decoded.starts_with("http://") || decoded.starts_with("https://") {
                return Some(decoded);
            }
            if decoded.starts_with('/') {
                return Some(format!("https://drive.usercontent.google.com{decoded}"));
            }
        }
        rest = &tag_start[end + 1..];
    }
    None
}

fn extract_html_form_inputs(html: &str) -> Vec<(String, String)> {
    let mut fields = Vec::new();
    let mut rest = html;
    while let Some(pos) = find_ascii_case_insensitive(rest, "<input") {
        let tag_start = &rest[pos..];
        let Some(end) = tag_start.find('>') else {
            break;
        };
        let tag = &tag_start[..=end];
        if let Some(name) = extract_html_attr(tag, "name") {
            let value = extract_html_attr(tag, "value")
                .map(|v| decode_basic_html_entities(&v))
                .unwrap_or_default();
            fields.push((decode_basic_html_entities(&name), value));
        }
        rest = &tag_start[end + 1..];
    }
    fields
}

fn extract_html_attr(tag: &str, attr_name: &str) -> Option<String> {
    let bytes = tag.as_bytes();
    let target = attr_name.as_bytes();
    let mut i = 0;
    while i + target.len() < bytes.len() {
        // Ensure attribute name starts on a boundary (whitespace before name).
        let boundary_ok = i == 0 || bytes[i - 1].is_ascii_whitespace();
        if boundary_ok && bytes[i..i + target.len()].eq_ignore_ascii_case(target) {
            let mut j = i + target.len();
            while j < bytes.len() && bytes[j].is_ascii_whitespace() {
                j += 1;
            }
            if j < bytes.len() && bytes[j] == b'=' {
                j += 1;
                while j < bytes.len() && bytes[j].is_ascii_whitespace() {
                    j += 1;
                }
                if j >= bytes.len() {
                    return None;
                }
                let quote = bytes[j];
                if quote == b'"' || quote == b'\'' {
                    let start = j + 1;
                    let mut end = start;
                    while end < bytes.len() && bytes[end] != quote {
                        end += 1;
                    }
                    if end <= bytes.len() {
                        return Some(tag[start..end].to_string());
                    }
                } else {
                    let start = j;
                    let mut end = start;
                    while end < bytes.len()
                        && !bytes[end].is_ascii_whitespace()
                        && bytes[end] != b'>'
                        && bytes[end] != b'/'
                    {
                        end += 1;
                    }
                    return Some(tag[start..end].to_string());
                }
            }
        }
        i += 1;
    }
    None
}

fn extract_query_token(text: &str, prefix: &str) -> Option<String> {
    let pos = text.find(prefix)?;
    let rest = &text[pos + prefix.len()..];
    let token: String = rest
        .chars()
        .take_while(|c| c.is_ascii_alphanumeric() || *c == '-' || *c == '_')
        .collect();
    if token.is_empty() {
        None
    } else {
        Some(token)
    }
}

fn find_ascii_case_insensitive(haystack: &str, needle: &str) -> Option<usize> {
    let h = haystack.as_bytes();
    let n = needle.as_bytes();
    if n.is_empty() || n.len() > h.len() {
        return None;
    }
    for i in 0..=h.len() - n.len() {
        if h[i..i + n.len()].eq_ignore_ascii_case(n) {
            return Some(i);
        }
    }
    None
}

fn decode_basic_html_entities(input: &str) -> String {
    input
        .replace("&amp;", "&")
        .replace("&lt;", "<")
        .replace("&gt;", ">")
        .replace("&quot;", "\"")
        .replace("&#39;", "'")
        .replace("&apos;", "'")
}

// ============================================================================
// Safe IP-Pinned HTTP Client & Probe
// ============================================================================

pub(crate) async fn build_pinned_client(
    url: &Url,
    allow_private: bool,
    timeout: Duration,
) -> Result<Client, HttpError> {
    let host = url
        .host_str()
        .ok_or_else(|| HttpError::InvalidUrl("missing host".to_string()))?;
    let port = url
        .port_or_known_default()
        .ok_or_else(|| HttpError::InvalidUrl("missing port".to_string()))?;
    let addrs = resolve_and_validate_host_with_policy(host, port, allow_private).await?;

    let mut builder = Client::builder()
        .redirect(Policy::none())
        .timeout(timeout)
        .connect_timeout(Duration::from_secs(20))
        .user_agent(DEFAULT_USER_AGENT);

    if matches!(url.host(), Some(Host::Domain(_))) {
        builder = builder.resolve_to_addrs(host, &addrs);
    }

    builder
        .build()
        .map_err(|e| HttpError::Network(format!("failed to build HTTP client: {e}")))
}

/// Sends an HTTP request following redirects manually, validating every hop
/// against SSRF rules and pinning resolved IPs. Never sends cookies or Authorization.
pub(crate) async fn send_following_safe_redirects(
    initial_url: &Url,
    method: Method,
    range: Option<&str>,
    allow_private: bool,
    timeout: Duration,
) -> Result<(Url, Response), HttpError> {
    send_following_safe_redirects_with_if_range(
        initial_url,
        method,
        range,
        None,
        allow_private,
        timeout,
    )
    .await
}

pub(crate) async fn send_following_safe_redirects_with_if_range(
    initial_url: &Url,
    method: Method,
    range: Option<&str>,
    if_range: Option<&str>,
    allow_private: bool,
    timeout: Duration,
) -> Result<(Url, Response), HttpError> {
    let mut current = validate_url_with_policy(initial_url.as_str(), allow_private)?;

    for _hop in 0..=MAX_REDIRECTS {
        let client = build_pinned_client(&current, allow_private, timeout).await?;
        let mut req = client
            .request(method.clone(), current.clone())
            .header(USER_AGENT, DEFAULT_USER_AGENT)
            .header(ACCEPT, "*/*")
            .header(ACCEPT_ENCODING, "identity");
        if let Some(r) = range {
            req = req.header(RANGE, r);
            if let Some(ir) = if_range.map(str::trim).filter(|v| !v.is_empty()) {
                req = req.header(IF_RANGE, ir);
            }
        }

        let resp = req
            .send()
            .await
            .map_err(|e| HttpError::Network(e.to_string()))?;

        let status = resp.status().as_u16();
        if (300..=399).contains(&status) {
            let loc = resp
                .headers()
                .get(LOCATION)
                .and_then(|v| v.to_str().ok())
                .ok_or_else(|| {
                    HttpError::InvalidResponse("redirect response missing Location header".into())
                })?;
            let next = current
                .join(loc)
                .map_err(|e| HttpError::InvalidUrl(e.to_string()))?;
            current = validate_url_with_policy(next.as_str(), allow_private)?;
            continue;
        }

        return Ok((current, resp));
    }

    Err(HttpError::TooManyRedirects)
}

async fn read_bounded_text(resp: Response, max_bytes: usize) -> Result<String, HttpError> {
    let mut stream = resp.bytes_stream();
    let mut buf = Vec::new();
    while let Some(chunk) = stream.next().await {
        let chunk = chunk.map_err(|e| HttpError::Network(e.to_string()))?;
        let remaining = max_bytes.saturating_sub(buf.len());
        if remaining == 0 {
            break;
        }
        let take = remaining.min(chunk.len());
        buf.extend_from_slice(&chunk[..take]);
        if buf.len() >= max_bytes {
            break;
        }
    }
    Ok(String::from_utf8_lossy(&buf).into_owned())
}

#[derive(Debug, Clone)]
pub(crate) struct HttpProbeInfo {
    pub final_url: Url,
    pub file_name: String,
    pub size_bytes: Option<u64>,
    pub supports_resume: bool,
    pub is_html: bool,
    pub html_snippet: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct ContentRangeParts {
    pub start: u64,
    pub end: u64,
    pub total: Option<u64>,
}

pub(crate) fn parse_content_range(header: &str) -> Option<ContentRangeParts> {
    // e.g. "bytes 0-1023/12345" or "bytes 0-1023/*"
    let trimmed = header.trim();
    let prefix = trimmed.get(..6)?;
    if !prefix.eq_ignore_ascii_case("bytes ") {
        return None;
    }
    let remainder = trimmed.get(6..)?.trim();
    let (range_part, total_part) = remainder.split_once('/')?;
    let range_part = range_part.trim();
    let total_part = total_part.trim();
    if range_part == "*" || range_part.is_empty() {
        return None;
    }
    let (start_str, end_str) = range_part.split_once('-')?;
    let start = start_str.trim().parse::<u64>().ok()?;
    let end = end_str.trim().parse::<u64>().ok()?;
    if end < start {
        return None;
    }
    let total = if total_part == "*" {
        None
    } else {
        let parsed_total = total_part.parse::<u64>().ok()?;
        if parsed_total <= end {
            return None;
        }
        Some(parsed_total)
    };
    Some(ContentRangeParts { start, end, total })
}

fn parse_content_range_total(header: &str) -> Option<u64> {
    parse_content_range(header).and_then(|parts| parts.total)
}

fn header_str<'a>(resp: &'a Response, name: &reqwest::header::HeaderName) -> Option<&'a str> {
    resp.headers().get(name).and_then(|v| v.to_str().ok())
}

fn normalized_mime(raw: Option<&str>) -> Option<String> {
    raw.and_then(|s| s.split(';').next())
        .map(|s| s.trim().to_ascii_lowercase())
        .filter(|s| !s.is_empty())
}

fn derive_file_name(
    disposition: Option<&str>,
    final_url: &Url,
    content_type: Option<&str>,
    fallback: &str,
) -> String {
    if let Some(cd) = disposition {
        if let Some(name) = parse_content_disposition_filename(cd) {
            return safe_local_name(&name, fallback);
        }
    }

    if let Some(seg) = final_url
        .path_segments()
        .and_then(|mut s| s.rfind(|part| !part.is_empty()))
    {
        let decoded = percent_decode_utf8(seg).unwrap_or_else(|| seg.to_string());
        let trimmed = decoded.trim();
        if !trimmed.is_empty() && trimmed != "." && trimmed != ".." {
            return safe_local_name(trimmed, fallback);
        }
    }

    let ext = match content_type {
        Some("video/mp4") => ".mp4",
        Some("audio/mpeg") => ".mp3",
        Some("application/pdf") => ".pdf",
        Some("application/zip") => ".zip",
        Some("image/jpeg") => ".jpg",
        Some("image/png") => ".png",
        _ => "",
    };
    safe_local_name(&format!("{fallback}{ext}"), fallback)
}

fn map_http_status_error(status: u16) -> HttpError {
    match status {
        401 | 403 | 407 => HttpError::AccessDenied(status),
        404 | 410 => HttpError::NotFound(status),
        429 => HttpError::RateLimited,
        500..=599 => HttpError::ServerError(status, "upstream server error".to_string()),
        _ => HttpError::InvalidResponse(format!("unexpected HTTP status {status}")),
    }
}

fn should_fallback_to_get(status: u16) -> bool {
    matches!(status, 400 | 403 | 405 | 406 | 501)
}

// ============================================================================
// Yandex Disk Public API Client
// ============================================================================

#[derive(Debug, Deserialize)]
struct YandexResourceDto {
    name: Option<String>,
    #[serde(rename = "type")]
    resource_type: Option<String>,
    path: Option<String>,
    size: Option<u64>,
    mime_type: Option<String>,
    sha256: Option<String>,
    md5: Option<String>,
    #[serde(rename = "_embedded")]
    embedded: Option<YandexEmbeddedDto>,
}

fn normalize_hex_opt(raw: Option<String>) -> Option<String> {
    raw.map(|s| s.trim().to_ascii_lowercase())
        .filter(|s| !s.is_empty())
}

#[derive(Debug, Deserialize)]
struct YandexEmbeddedDto {
    items: Option<Vec<YandexResourceDto>>,
    total: Option<usize>,
}

#[derive(Debug, Deserialize)]
struct YandexDownloadLinkDto {
    href: Option<String>,
    method: Option<String>,
    templated: Option<bool>,
}

#[derive(Debug, Deserialize)]
struct YandexErrorDto {
    error: Option<String>,
    description: Option<String>,
    message: Option<String>,
}

#[derive(Debug, Clone)]
pub struct YandexPublicApiClient {
    base_url: String,
    allow_private: bool,
}

impl Default for YandexPublicApiClient {
    fn default() -> Self {
        Self::new()
    }
}

impl YandexPublicApiClient {
    pub fn new() -> Self {
        Self {
            base_url: YANDEX_PUBLIC_API_BASE.to_string(),
            allow_private: false,
        }
    }

    pub fn with_base_url(base_url: String, allow_private: bool) -> Self {
        Self {
            base_url,
            allow_private,
        }
    }

    async fn get_json_bytes(&self, url: &Url) -> Result<Vec<u8>, HttpError> {
        let mut last_err = None;
        for attempt in 0..2 {
            let client = build_pinned_client(url, self.allow_private, Duration::from_secs(30)).await?;
            let resp = client
                .get(url.clone())
                .header(ACCEPT, "application/json")
                .header(USER_AGENT, DEFAULT_USER_AGENT)
                .send()
                .await
                .map_err(|e| HttpError::Network(e.to_string()))?;

            let status = resp.status().as_u16();
            let body = resp
                .bytes()
                .await
                .map_err(|e| HttpError::Network(e.to_string()))?;

            if (200..=299).contains(&status) {
                return Ok(body.to_vec());
            }

            let detail = serde_json::from_slice::<YandexErrorDto>(&body)
                .ok()
                .and_then(|e| e.description.or(e.message).or(e.error))
                .unwrap_or_else(|| format!("HTTP {status}"));

            let err = match status {
                401 => HttpError::AuthorizationRequired(detail),
                403 => HttpError::AccessDenied(403),
                404 | 410 => HttpError::NotFound(status),
                429 => HttpError::RateLimited,
                500..=599 => HttpError::ServerError(status, detail),
                _ => HttpError::InvalidResponse(detail),
            };

            if attempt == 0 && matches!(err, HttpError::RateLimited | HttpError::ServerError(_, _)) {
                last_err = Some(err);
                tokio::time::sleep(Duration::from_secs(1)).await;
                continue;
            }
            return Err(err);
        }
        Err(last_err.unwrap_or_else(|| HttpError::Network("Yandex API request failed".into())))
    }

    fn build_endpoint_url(
        &self,
        suffix: &str,
        public_key: &str,
        path: Option<&str>,
        limit: Option<usize>,
        offset: Option<usize>,
    ) -> Result<Url, HttpError> {
        let endpoint = format!("{}{suffix}", self.base_url.trim_end_matches('/'));
        let mut url =
            Url::parse(&endpoint).map_err(|e| HttpError::InvalidUrl(e.to_string()))?;
        {
            let mut pairs = url.query_pairs_mut();
            pairs.append_pair("public_key", public_key);
            if let Some(p) = path {
                let trimmed = p.trim();
                if !trimmed.is_empty() && trimmed != "/" {
                    let normalized = if trimmed.starts_with('/') {
                        trimmed.to_string()
                    } else {
                        format!("/{trimmed}")
                    };
                    pairs.append_pair("path", &normalized);
                }
            }
            if let Some(l) = limit {
                pairs.append_pair("limit", &l.to_string());
            }
            if let Some(o) = offset {
                pairs.append_pair("offset", &o.to_string());
            }
        }
        Ok(url)
    }

    pub async fn fetch_resource_meta(
        &self,
        public_key: &str,
        path: &str,
    ) -> Result<PublicFolderItem, HttpError> {
        let url = self.build_endpoint_url("", public_key, Some(path), None, None)?;
        let bytes = self.get_json_bytes(&url).await?;
        let dto: YandexResourceDto = serde_json::from_slice(&bytes)
            .map_err(|e| HttpError::InvalidResponse(format!("invalid Yandex API JSON: {e}")))?;
        Ok(PublicFolderItem {
            name: dto
                .name
                .filter(|s| !s.trim().is_empty())
                .unwrap_or_else(|| "Yandex Disk Item".to_string()),
            path: dto.path.unwrap_or_else(|| path.to_string()),
            is_directory: dto.resource_type.as_deref() == Some("dir"),
            size_bytes: dto.size,
            mime_type: dto.mime_type,
            sha256: normalize_hex_opt(dto.sha256),
            md5: normalize_hex_opt(dto.md5),
        })
    }

    pub async fn list_folder_all(
        &self,
        public_key: &str,
        path: &str,
    ) -> Result<Vec<PublicFolderItem>, HttpError> {
        let mut all = Vec::new();
        let mut offset = 0usize;

        for _ in 0..YANDEX_MAX_PAGES {
            let url = self.build_endpoint_url(
                "",
                public_key,
                Some(path),
                Some(YANDEX_PAGE_SIZE),
                Some(offset),
            )?;
            let bytes = self.get_json_bytes(&url).await?;
            let dto: YandexResourceDto = serde_json::from_slice(&bytes)
                .map_err(|e| HttpError::InvalidResponse(format!("invalid Yandex API JSON: {e}")))?;

            if dto.resource_type.as_deref() != Some("dir") {
                return Ok(Vec::new());
            }

            let embedded = dto.embedded;
            let items = embedded
                .as_ref()
                .and_then(|e| e.items.as_ref())
                .map(|v| v.as_slice())
                .unwrap_or(&[]);
            let count = items.len();
            let total = embedded.as_ref().and_then(|e| e.total).unwrap_or(all.len() + count);

            for item in items {
                all.push(PublicFolderItem {
                    name: item
                        .name
                        .clone()
                        .filter(|s| !s.trim().is_empty())
                        .unwrap_or_else(|| "item".to_string()),
                    path: item.path.clone().unwrap_or_default(),
                    is_directory: item.resource_type.as_deref() == Some("dir"),
                    size_bytes: item.size,
                    mime_type: item.mime_type.clone(),
                    sha256: normalize_hex_opt(item.sha256.clone()),
                    md5: normalize_hex_opt(item.md5.clone()),
                });
            }

            offset += count;
            if count == 0 || offset >= total || count < YANDEX_PAGE_SIZE {
                break;
            }
        }

        Ok(all)
    }

    pub async fn fetch_download_url(
        &self,
        public_key: &str,
        path: &str,
    ) -> Result<Url, HttpError> {
        let url = self.build_endpoint_url("/download", public_key, Some(path), None, None)?;
        let bytes = self.get_json_bytes(&url).await?;
        let dto: YandexDownloadLinkDto = serde_json::from_slice(&bytes)
            .map_err(|e| HttpError::InvalidResponse(format!("invalid Yandex download JSON: {e}")))?;

        if dto.templated == Some(true)
            || dto
                .method
                .as_deref()
                .is_some_and(|m| m.eq_ignore_ascii_case("POST"))
        {
            return Err(HttpError::InvalidResponse(
                "Yandex returned unsupported download link".into(),
            ));
        }
        let href = dto.href.ok_or_else(|| {
            HttpError::InvalidResponse("Yandex download link response missing href".into())
        })?;
        let validated = validate_url_with_policy(&href, self.allow_private)?;
        if !self.allow_private && self.base_url == YANDEX_PUBLIC_API_BASE && !is_allowed_yandex_download_url(&validated) {
            return Err(HttpError::ForbiddenHost(
                validated.host_str().unwrap_or_default().to_string(),
            ));
        }
        Ok(validated)
    }
}

// ============================================================================
// Unified Resolver Client
// ============================================================================

#[derive(Debug, Clone)]
pub struct HttpResolverClient {
    allow_private: bool,
    yandex_api: YandexPublicApiClient,
}

impl Default for HttpResolverClient {
    fn default() -> Self {
        Self::new()
    }
}

impl HttpResolverClient {
    pub fn new() -> Self {
        Self {
            allow_private: false,
            yandex_api: YandexPublicApiClient::new(),
        }
    }

    pub fn with_test_policy(allow_private: bool, yandex_api_base: Option<String>) -> Self {
        let yandex_api = match yandex_api_base {
            Some(base) => YandexPublicApiClient::with_base_url(base, allow_private),
            None => YandexPublicApiClient {
                base_url: YANDEX_PUBLIC_API_BASE.to_string(),
                allow_private,
            },
        };
        Self {
            allow_private,
            yandex_api,
        }
    }

    /// Resolves any public HTTP(S) or cloud public link in strict priority order:
    /// 1. Yandex Disk Public
    /// 2. Google Drive Public
    /// 3. Dropbox Public
    /// 4. OneDrive Public
    /// 5. Direct HTTP/HTTPS
    pub async fn resolve_link(&self, raw_url: &str) -> Result<ResolvedLink, HttpError> {
        let url = validate_url_with_policy(raw_url, self.allow_private)?;

        if let Some(normalized) = normalize_yandex_public_url(&url) {
            return self.resolve_yandex(&normalized).await;
        }
        if let Some(gdrive_kind) = parse_google_drive_url(&url) {
            return self.resolve_google_drive(&url, gdrive_kind).await;
        }
        if let Some(dropbox_kind) = parse_dropbox_url(&url) {
            return self.resolve_dropbox(&url, dropbox_kind).await;
        }
        if is_onedrive_public_url(&url) {
            return self.resolve_onedrive(&url).await;
        }
        self.resolve_direct_http(&url).await
    }

    async fn resolve_yandex(&self, normalized: &Url) -> Result<ResolvedLink, HttpError> {
        let public_key = normalized.as_str();
        let meta = self.yandex_api.fetch_resource_meta(public_key, "/").await?;

        if meta.is_directory {
            let items = self.yandex_api.list_folder_all(public_key, "/").await?;
            let known_total: u64 = items.iter().filter_map(|i| i.size_bytes).sum();
            let size_bytes = if known_total > 0 {
                Some(known_total)
            } else {
                meta.size_bytes
            };
            return Ok(ResolvedLink {
                original_url: normalized.to_string(),
                direct_url: None,
                kind: ResolvedLinkKind::YandexPublicFolder,
                provider_id: "yandex-disk".to_string(),
                provider_name: "Yandex Disk".to_string(),
                file_name: safe_local_name(&meta.name, "Yandex Disk Folder"),
                size_bytes,
                is_folder: true,
                supports_resume: true,
                folder_items: Some(items),
                sha256: meta.sha256.clone(),
                md5: meta.md5.clone(),
                warning: None,
                browser_reason: None,
                browser_message: None,
            });
        }

        let direct = self.yandex_api.fetch_download_url(public_key, "/").await?;
        Ok(ResolvedLink {
            original_url: normalized.to_string(),
            direct_url: Some(direct.to_string()),
            kind: ResolvedLinkKind::YandexPublicFile,
            provider_id: "yandex-disk".to_string(),
            provider_name: "Yandex Disk".to_string(),
            file_name: safe_local_name(&meta.name, "Yandex Disk File"),
            size_bytes: meta.size_bytes,
            is_folder: false,
            supports_resume: true,
            folder_items: None,
            sha256: meta.sha256,
            md5: meta.md5,
            warning: None,
            browser_reason: None,
            browser_message: None,
        })
    }

    async fn resolve_google_drive(
        &self,
        original: &Url,
        kind: GoogleDriveUrlKind,
    ) -> Result<ResolvedLink, HttpError> {
        match &kind {
            GoogleDriveUrlKind::Folder { .. } => {
                return Err(HttpError::UnsupportedFolder(
                    "Public Google Drive folders cannot be downloaded without OAuth; open in browser."
                        .to_string(),
                ));
            }
            GoogleDriveUrlKind::Doc { .. } => {
                let direct = google_drive_download_url(&kind)
                    .ok_or_else(|| HttpError::InvalidUrl("could not build export URL".into()))?;
                let probe = self.probe_http(&direct, "Google Document").await?;
                if !probe.is_html {
                    return Ok(ResolvedLink {
                        original_url: original.to_string(),
                        direct_url: Some(probe.final_url.to_string()),
                        kind: ResolvedLinkKind::GoogleDrivePublic,
                        provider_id: "google-drive".to_string(),
                        provider_name: "Google Drive".to_string(),
                        file_name: probe.file_name,
                        size_bytes: probe.size_bytes,
                        is_folder: false,
                        supports_resume: probe.supports_resume,
                        folder_items: None,
                        sha256: None,
                        md5: None,
                        warning: None,
                        browser_reason: None,
                        browser_message: None,
                    });
                }
                let html = self.fetch_html_snippet(&probe).await?;
                match classify_google_drive_html(&html) {
                    GoogleDriveHtmlClassification::QuotaExceeded => {
                        return Err(HttpError::QuotaExceeded(
                            "Google Drive download quota exceeded for this document.".into(),
                        ));
                    }
                    GoogleDriveHtmlClassification::NotFound => return Err(HttpError::NotFound(404)),
                    _ => {
                        return Err(HttpError::AuthorizationRequired(
                            "Sign-in is required to export this Google Document.".into(),
                        ));
                    }
                }
            }
            GoogleDriveUrlKind::File { resource_key, .. } => {
                let direct = google_drive_download_url(&kind)
                    .ok_or_else(|| HttpError::InvalidUrl("could not build download URL".into()))?;
                let probe = self.probe_http(&direct, "Google Drive File").await?;
                if !probe.is_html {
                    return Ok(ResolvedLink {
                        original_url: original.to_string(),
                        direct_url: Some(probe.final_url.to_string()),
                        kind: ResolvedLinkKind::GoogleDrivePublic,
                        provider_id: "google-drive".to_string(),
                        provider_name: "Google Drive".to_string(),
                        file_name: probe.file_name,
                        size_bytes: probe.size_bytes,
                        is_folder: false,
                        supports_resume: probe.supports_resume,
                        folder_items: None,
                        sha256: None,
                        md5: None,
                        warning: None,
                        browser_reason: None,
                        browser_message: None,
                    });
                }

                let html = self.fetch_html_snippet(&probe).await?;
                match classify_google_drive_html(&html) {
                    GoogleDriveHtmlClassification::QuotaExceeded => {
                        return Err(HttpError::QuotaExceeded(
                            "Google Drive download quota exceeded for this file.".into(),
                        ));
                    }
                    GoogleDriveHtmlClassification::NotFound => return Err(HttpError::NotFound(404)),
                    GoogleDriveHtmlClassification::LoginRequired => {
                        return Err(HttpError::AuthorizationRequired(
                            "Google Drive requires sign-in to access this file.".into(),
                        ));
                    }
                    GoogleDriveHtmlClassification::VirusScanConfirm { .. }
                    | GoogleDriveHtmlClassification::Unknown => {
                        let candidates = build_google_drive_confirmed_urls(
                            &html,
                            &direct,
                            resource_key.as_deref(),
                        );
                        for candidate in candidates {
                            if let Ok(confirmed) =
                                self.probe_http(&candidate, "Google Drive File").await
                            {
                                if !confirmed.is_html {
                                    return Ok(ResolvedLink {
                                        original_url: original.to_string(),
                                        direct_url: Some(confirmed.final_url.to_string()),
                                        kind: ResolvedLinkKind::GoogleDrivePublic,
                                        provider_id: "google-drive".to_string(),
                                        provider_name: "Google Drive".to_string(),
                                        file_name: confirmed.file_name,
                                        size_bytes: confirmed.size_bytes,
                                        is_folder: false,
                                        supports_resume: confirmed.supports_resume,
                                        folder_items: None,
                                        sha256: None,
                                        md5: None,
                                        warning: None,
                                        browser_reason: None,
                                        browser_message: None,
                                    });
                                }
                                if let Ok(next_html) = self.fetch_html_snippet(&confirmed).await {
                                    if matches!(
                                        classify_google_drive_html(&next_html),
                                        GoogleDriveHtmlClassification::QuotaExceeded
                                    ) {
                                        return Err(HttpError::QuotaExceeded(
                                            "Google Drive download quota exceeded for this file."
                                                .into(),
                                        ));
                                    }
                                }
                            }
                        }

                        Ok(ResolvedLink {
                            original_url: original.to_string(),
                            direct_url: None,
                            kind: ResolvedLinkKind::HtmlPage {
                                title: extract_html_title(&html),
                            },
                            provider_id: "google-drive".to_string(),
                            provider_name: "Google Drive".to_string(),
                            file_name: "Google Drive Page".to_string(),
                            size_bytes: None,
                            is_folder: false,
                            supports_resume: false,
                            folder_items: None,
                            sha256: None,
                            md5: None,
                            warning: Some(
                                "Google Drive requires manual confirmation in a browser.".into(),
                            ),
                            browser_reason: Some(CloudBrowserRequiredReason::ConfirmationRequired),
                            browser_message: Some(DEFAULT_BROWSER_GUIDANCE.to_string()),
                        })
                    }
                }
            }
        }
    }

    async fn resolve_dropbox(
        &self,
        original: &Url,
        kind: DropboxUrlKind,
    ) -> Result<ResolvedLink, HttpError> {
        match &kind {
            DropboxUrlKind::LegacyFolder { .. } => Err(HttpError::UnsupportedFolder(
                "Legacy Dropbox /sh/ folder links do not support anonymous ZIP downloads.".into(),
            )),
            DropboxUrlKind::File { path } => {
                let primary = build_dropbox_usercontent_url(original, path)
                    .ok_or_else(|| HttpError::InvalidUrl("invalid Dropbox URL".into()))?;
                let probe = self.probe_http(&primary, "Dropbox File").await?;
                if !probe.is_html {
                    return Ok(ResolvedLink {
                        original_url: original.to_string(),
                        direct_url: Some(probe.final_url.to_string()),
                        kind: ResolvedLinkKind::DropboxPublic,
                        provider_id: "dropbox".to_string(),
                        provider_name: "Dropbox".to_string(),
                        file_name: probe.file_name,
                        size_bytes: probe.size_bytes,
                        is_folder: false,
                        supports_resume: probe.supports_resume,
                        folder_items: None,
                        sha256: None,
                        md5: None,
                        warning: None,
                        browser_reason: None,
                        browser_message: None,
                    });
                }

                let html = self.fetch_html_snippet(&probe).await.unwrap_or_default();
                let lower = html.to_ascii_lowercase();
                if lower.contains("link is not available")
                    || lower.contains("file has been deleted")
                    || lower.contains("link you followed has expired")
                {
                    return Err(HttpError::NotFound(404));
                }

                let fallback = build_dropbox_direct_url(original, &kind)
                    .ok_or_else(|| HttpError::InvalidUrl("invalid Dropbox URL".into()))?;
                let fb_probe = self.probe_http(&fallback, "Dropbox File").await?;
                if !fb_probe.is_html {
                    return Ok(ResolvedLink {
                        original_url: original.to_string(),
                        direct_url: Some(fb_probe.final_url.to_string()),
                        kind: ResolvedLinkKind::DropboxPublic,
                        provider_id: "dropbox".to_string(),
                        provider_name: "Dropbox".to_string(),
                        file_name: fb_probe.file_name,
                        size_bytes: fb_probe.size_bytes,
                        is_folder: false,
                        supports_resume: fb_probe.supports_resume,
                        folder_items: None,
                        sha256: None,
                        md5: None,
                        warning: None,
                        browser_reason: None,
                        browser_message: None,
                    });
                }
                let fb_html = self.fetch_html_snippet(&fb_probe).await.unwrap_or_default();
                let fb_lower = fb_html.to_ascii_lowercase();
                if fb_lower.contains("link is not available")
                    || fb_lower.contains("file has been deleted")
                    || fb_lower.contains("link you followed has expired")
                {
                    return Err(HttpError::NotFound(404));
                }
                Ok(ResolvedLink {
                    original_url: original.to_string(),
                    direct_url: None,
                    kind: ResolvedLinkKind::HtmlPage {
                        title: extract_html_title(&fb_html),
                    },
                    provider_id: "dropbox".to_string(),
                    provider_name: "Dropbox".to_string(),
                    file_name: "Dropbox Page".to_string(),
                    size_bytes: None,
                    is_folder: false,
                    supports_resume: false,
                    folder_items: None,
                    sha256: None,
                    md5: None,
                    warning: Some("Dropbox requires opening the page in a browser.".into()),
                    browser_reason: Some(CloudBrowserRequiredReason::ConfirmationRequired),
                    browser_message: Some(DEFAULT_BROWSER_GUIDANCE.to_string()),
                })
            }
            DropboxUrlKind::ZipFolder { .. } => {
                let zip_url = build_dropbox_direct_url(original, &kind)
                    .ok_or_else(|| HttpError::InvalidUrl("invalid Dropbox folder URL".into()))?;
                let probe = self.probe_http(&zip_url, "Dropbox Folder.zip").await?;
                if !probe.is_html {
                    return Ok(ResolvedLink {
                        original_url: original.to_string(),
                        direct_url: Some(probe.final_url.to_string()),
                        kind: ResolvedLinkKind::DropboxPublic,
                        provider_id: "dropbox".to_string(),
                        provider_name: "Dropbox".to_string(),
                        file_name: probe.file_name,
                        size_bytes: probe.size_bytes,
                        is_folder: false,
                        supports_resume: probe.supports_resume,
                        folder_items: None,
                        sha256: None,
                        md5: None,
                        warning: Some("Dropbox folder will be downloaded as a ZIP archive.".into()),
                        browser_reason: None,
                        browser_message: None,
                    });
                }
                let fb_html = self.fetch_html_snippet(&probe).await.unwrap_or_default();
                let fb_lower = fb_html.to_ascii_lowercase();
                if fb_lower.contains("link is not available")
                    || fb_lower.contains("file has been deleted")
                    || fb_lower.contains("link you followed has expired")
                {
                    return Err(HttpError::NotFound(404));
                }
                Ok(ResolvedLink {
                    original_url: original.to_string(),
                    direct_url: None,
                    kind: ResolvedLinkKind::HtmlPage {
                        title: extract_html_title(&fb_html),
                    },
                    provider_id: "dropbox".to_string(),
                    provider_name: "Dropbox".to_string(),
                    file_name: "Dropbox Page".to_string(),
                    size_bytes: None,
                    is_folder: false,
                    supports_resume: false,
                    folder_items: None,
                    sha256: None,
                    md5: None,
                    warning: Some("Dropbox folder requires opening in a browser.".into()),
                    browser_reason: Some(CloudBrowserRequiredReason::ConfirmationRequired),
                    browser_message: Some(DEFAULT_BROWSER_GUIDANCE.to_string()),
                })
            }
        }
    }

    async fn resolve_onedrive(&self, original: &Url) -> Result<ResolvedLink, HttpError> {
        if is_onedrive_folder_url(original) {
            return Err(HttpError::UnsupportedFolder(
                "Public OneDrive folders require a browser session and cannot be downloaded anonymously."
                    .into(),
            ));
        }

        let probe = self.probe_http(original, "OneDrive File").await?;
        if !probe.is_html {
            return Ok(ResolvedLink {
                original_url: original.to_string(),
                direct_url: Some(probe.final_url.to_string()),
                kind: ResolvedLinkKind::OneDrivePublic,
                provider_id: "onedrive".to_string(),
                provider_name: "OneDrive".to_string(),
                file_name: probe.file_name,
                size_bytes: probe.size_bytes,
                is_folder: false,
                supports_resume: probe.supports_resume,
                folder_items: None,
                sha256: None,
                md5: None,
                warning: None,
                browser_reason: None,
                browser_message: None,
            });
        }

        let html = self.fetch_html_snippet(&probe).await?;
        let lower = html.to_ascii_lowercase();
        if lower.contains("login.microsoftonline.com")
            || lower.contains("sign in to your account")
            || lower.contains("sign in")
        {
            return Err(HttpError::AuthorizationRequired(
                "OneDrive requires sign-in to access this link.".into(),
            ));
        }
        if lower.contains("item might not exist")
            || lower.contains("was deleted")
            || lower.contains("not available")
        {
            return Err(HttpError::NotFound(404));
        }

        Ok(ResolvedLink {
            original_url: original.to_string(),
            direct_url: None,
            kind: ResolvedLinkKind::HtmlPage {
                title: extract_html_title(&html),
            },
            provider_id: "onedrive".to_string(),
            provider_name: "OneDrive".to_string(),
            file_name: "OneDrive Page".to_string(),
            size_bytes: None,
            is_folder: false,
            supports_resume: false,
            folder_items: None,
            sha256: None,
            md5: None,
            warning: Some("OneDrive returned a preview or folder web page.".into()),
            browser_reason: Some(CloudBrowserRequiredReason::WebPage),
            browser_message: Some(DEFAULT_BROWSER_GUIDANCE.to_string()),
        })
    }

    async fn resolve_direct_http(&self, original: &Url) -> Result<ResolvedLink, HttpError> {
        let probe = self.probe_http(original, "download").await?;
        if probe.is_html {
            let html = self.fetch_html_snippet(&probe).await.unwrap_or_default();
            let title = extract_html_title(&html);
            return Ok(ResolvedLink {
                original_url: original.to_string(),
                direct_url: None,
                kind: ResolvedLinkKind::HtmlPage { title },
                provider_id: "http".to_string(),
                provider_name: "HTTP".to_string(),
                file_name: probe.file_name,
                size_bytes: None,
                is_folder: false,
                supports_resume: false,
                folder_items: None,
                sha256: None,
                md5: None,
                warning: Some("The URL points to an HTML web page rather than a direct file.".into()),
                browser_reason: Some(CloudBrowserRequiredReason::HtmlInsteadOfFile),
                browser_message: Some(DEFAULT_BROWSER_GUIDANCE.to_string()),
            });
        }

        Ok(ResolvedLink {
            original_url: original.to_string(),
            direct_url: Some(probe.final_url.to_string()),
            kind: ResolvedLinkKind::DirectHttp,
            provider_id: "http".to_string(),
            provider_name: "HTTP".to_string(),
            file_name: probe.file_name,
            size_bytes: probe.size_bytes,
            is_folder: false,
            supports_resume: probe.supports_resume,
            folder_items: None,
            sha256: None,
            md5: None,
            warning: None,
            browser_reason: None,
            browser_message: None,
        })
    }

    pub(crate) async fn probe_http(
        &self,
        url: &Url,
        fallback_name: &str,
    ) -> Result<HttpProbeInfo, HttpError> {
        let head_res = send_following_safe_redirects(
            url,
            Method::HEAD,
            None,
            self.allow_private,
            Duration::from_secs(20),
        )
        .await;

        let (final_url, resp, used_range) = match head_res {
            Ok((final_url, resp)) => {
                let status = resp.status().as_u16();
                if (200..=299).contains(&status) {
                    (final_url, resp, false)
                } else if should_fallback_to_get(status) {
                    let (u, r) = send_following_safe_redirects(
                        url,
                        Method::GET,
                        Some("bytes=0-0"),
                        self.allow_private,
                        Duration::from_secs(20),
                    )
                    .await?;
                    (u, r, true)
                } else {
                    return Err(map_http_status_error(status));
                }
            }
            Err(HttpError::TooManyRedirects)
            | Err(HttpError::BlockedAddress(_))
            | Err(HttpError::ForbiddenHost(_))
            | Err(HttpError::CredentialsNotAllowed)
            | Err(HttpError::UnsupportedScheme) => return Err(head_res.unwrap_err()),
            Err(_) => {
                let (u, r) = send_following_safe_redirects(
                    url,
                    Method::GET,
                    Some("bytes=0-0"),
                    self.allow_private,
                    Duration::from_secs(20),
                )
                .await?;
                (u, r, true)
            }
        };

        let status = resp.status().as_u16();
        if !(200..=299).contains(&status) {
            return Err(map_http_status_error(status));
        }

        let content_type = normalized_mime(header_str(&resp, &CONTENT_TYPE));
        let disposition = header_str(&resp, &CONTENT_DISPOSITION).map(str::to_string);
        let is_attachment = disposition
            .as_deref()
            .is_some_and(is_attachment_disposition);
        let is_html = matches!(
            content_type.as_deref(),
            Some("text/html") | Some("application/xhtml+xml")
        ) && !is_attachment;

        let size_bytes = if used_range || status == 206 {
            header_str(&resp, &CONTENT_RANGE)
                .and_then(parse_content_range_total)
                .or_else(|| {
                    if status == 200 {
                        header_str(&resp, &CONTENT_LENGTH).and_then(|s| s.trim().parse::<u64>().ok())
                    } else {
                        None
                    }
                })
        } else {
            header_str(&resp, &CONTENT_LENGTH).and_then(|s| s.trim().parse::<u64>().ok())
        };

        let accept_ranges = resp
            .headers()
            .get("accept-ranges")
            .and_then(|v| v.to_str().ok())
            .map(|s| s.to_ascii_lowercase().contains("bytes"))
            .unwrap_or(false);
        let supports_resume = if used_range {
            status == 206
        } else {
            accept_ranges
        };

        let file_name = derive_file_name(
            disposition.as_deref(),
            &final_url,
            content_type.as_deref(),
            fallback_name,
        );

        let html_snippet = if is_html && used_range && status == 200 {
            Some(read_bounded_text(resp, MAX_HTML_PROBE_BYTES).await?)
        } else {
            None
        };

        Ok(HttpProbeInfo {
            final_url,
            file_name,
            size_bytes,
            supports_resume,
            is_html,
            html_snippet,
        })
    }

    async fn fetch_html_snippet(&self, probe: &HttpProbeInfo) -> Result<String, HttpError> {
        if let Some(snippet) = &probe.html_snippet {
            return Ok(snippet.clone());
        }
        let (_final_url, resp) = send_following_safe_redirects(
            &probe.final_url,
            Method::GET,
            None,
            self.allow_private,
            Duration::from_secs(20),
        )
        .await?;
        let status = resp.status().as_u16();
        if !(200..=299).contains(&status) {
            return Err(map_http_status_error(status));
        }
        read_bounded_text(resp, MAX_HTML_PROBE_BYTES).await
    }
}

pub fn sanitize_browser_source_path(
    source_page: Option<&str>,
    download_url: &str,
    allow_private: bool,
) -> String {
    if let Some(page) = source_page.map(str::trim).filter(|s| !s.is_empty()) {
        if let Some(safe) = crate::models::download_job::history_website_url(
            page,
            Some(crate::models::download_job::DownloadEngineKind::CloudPublic),
        )
        .or_else(|| crate::models::download_job::history_website_url(page, None))
        {
            return safe.to_string();
        }
        if let Ok(mut parsed) = validate_url_with_policy(page, allow_private) {
            parsed.set_query(None);
            parsed.set_fragment(None);
            return parsed.to_string();
        }
    }
    if let Some(safe_dl) = crate::models::download_job::history_website_url(
        download_url,
        Some(crate::models::download_job::DownloadEngineKind::CloudPublic),
    )
    .or_else(|| crate::models::download_job::history_website_url(download_url, None))
    {
        return safe_dl.to_string();
    }
    if let Ok(mut parsed) = validate_url_with_policy(download_url, allow_private) {
        parsed.set_query(None);
        parsed.set_fragment(None);
        return parsed.to_string();
    }
    String::new()
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BrowserDownloadDedupDecision {
    Accept,
    DuplicateIgnored,
    BusyWithOtherDownload,
}

#[derive(Debug, Clone)]
pub struct BrowserDownloadDeduplicator {
    debounce_window: std::time::Duration,
    active_key: Option<String>,
    recent_events: std::collections::HashMap<String, std::time::Instant>,
}

impl Default for BrowserDownloadDeduplicator {
    fn default() -> Self {
        Self::new(std::time::Duration::from_secs(2))
    }
}

impl BrowserDownloadDeduplicator {
    pub fn new(debounce_window: std::time::Duration) -> Self {
        Self {
            debounce_window,
            active_key: None,
            recent_events: std::collections::HashMap::new(),
        }
    }

    pub fn fingerprint(url: &str, suggested_filename: &str) -> String {
        let trimmed_url = url.trim();
        let safe_name = safe_local_name(suggested_filename, "download").to_ascii_lowercase();
        format!("{trimmed_url}|{safe_name}")
    }

    pub fn should_accept_at(
        &mut self,
        url: &str,
        suggested_filename: &str,
        now: std::time::Instant,
    ) -> BrowserDownloadDedupDecision {
        let window = self.debounce_window;
        self.recent_events
            .retain(|_, seen| now.saturating_duration_since(*seen) < window);

        let key = Self::fingerprint(url, suggested_filename);
        if let Some(active) = &self.active_key {
            return if active == &key {
                BrowserDownloadDedupDecision::DuplicateIgnored
            } else {
                BrowserDownloadDedupDecision::BusyWithOtherDownload
            };
        }
        if let Some(seen) = self.recent_events.get(&key) {
            if now.saturating_duration_since(*seen) < window {
                return BrowserDownloadDedupDecision::DuplicateIgnored;
            }
        }
        self.recent_events.insert(key.clone(), now);
        self.active_key = Some(key);
        BrowserDownloadDedupDecision::Accept
    }

    pub fn mark_released_at(
        &mut self,
        url: &str,
        suggested_filename: &str,
        now: std::time::Instant,
    ) {
        let key = Self::fingerprint(url, suggested_filename);
        if self.active_key.as_deref() == Some(&key) {
            self.active_key = None;
        }
        self.recent_events.insert(key, now);
    }

    pub fn reset(&mut self) {
        self.active_key = None;
        self.recent_events.clear();
    }
}

/// Resolves a public link using strict SSRF protection and no cookies/credentials.
pub async fn resolve_link(raw_url: &str) -> Result<ResolvedLink, HttpError> {
    HttpResolverClient::new().resolve_link(raw_url).await
}
