use downdone_core::http::*;

const PAGE_URL: &str = "https://example.test/page";

#[derive(Debug, Clone, Copy)]
enum Expected {
    Temporary,
    Browser(CloudBrowserRequiredReason),
    Denied {
        can_replace_link: bool,
        with_page_url: bool,
    },
    Network,
    Policy,
}

struct ErrorCase {
    label: &'static str,
    error: HttpError,
    url: Option<&'static str>,
    http_status: Option<u16>,
    content_type: Option<&'static str>,
    is_temporary_direct_url: bool,
    started_from_browser: bool,
    expected: Expected,
}

fn assert_disposition(case: &ErrorCase, disposition: &CloudLinkDisposition) {
    match (case.expected, disposition) {
        (Expected::Temporary, CloudLinkDisposition::TemporaryUrlRefreshNeeded { .. }) => {}
        (
            Expected::Browser(expected_reason),
            CloudLinkDisposition::BrowserRequired {
                reason, page_url, ..
            },
        ) => {
            assert_eq!(
                *reason, expected_reason,
                "{}: unexpected browser reason",
                case.label
            );
            assert_eq!(
                page_url, PAGE_URL,
                "{}: unexpected browser page URL",
                case.label
            );
        }
        (
            Expected::Denied {
                can_replace_link,
                with_page_url,
            },
            CloudLinkDisposition::AccessDeniedOrRemoved {
                page_url,
                can_replace_link: actual_can_replace,
                ..
            },
        ) => {
            assert_eq!(
                *actual_can_replace, can_replace_link,
                "{}: unexpected can_replace_link",
                case.label
            );
            if with_page_url {
                assert_eq!(
                    page_url.as_deref(),
                    Some(PAGE_URL),
                    "{}: expected preserved page URL",
                    case.label
                );
            } else {
                assert_eq!(
                    page_url.as_deref(),
                    None,
                    "{}: expected no page URL",
                    case.label
                );
            }
        }
        (Expected::Network, CloudLinkDisposition::NetworkUnavailable { .. }) => {}
        (Expected::Policy, CloudLinkDisposition::PolicyBlocked { .. }) => {}
        (expected, actual) => panic!("{}: expected {:?}, got {:?}", case.label, expected, actual),
    }
}

fn assert_table(cases: Vec<ErrorCase>) {
    for case in cases {
        let disposition = classify_cloud_link_error(
            &case.error,
            case.url,
            case.http_status,
            case.content_type,
            case.is_temporary_direct_url,
            case.started_from_browser,
            false,
        );
        assert_disposition(&case, &disposition);
    }
}

#[test]
fn expired_temporary_direct_urls_request_refresh() {
    assert_table(vec![
        ErrorCase {
            label: "temporary AccessDenied 401",
            error: HttpError::AccessDenied(401),
            url: Some(PAGE_URL),
            http_status: Some(401),
            content_type: None,
            is_temporary_direct_url: true,
            started_from_browser: false,
            expected: Expected::Temporary,
        },
        ErrorCase {
            label: "temporary AccessDenied 403",
            error: HttpError::AccessDenied(403),
            url: Some(PAGE_URL),
            http_status: Some(403),
            content_type: None,
            is_temporary_direct_url: true,
            started_from_browser: false,
            expected: Expected::Temporary,
        },
        ErrorCase {
            label: "temporary NotFound 410",
            error: HttpError::NotFound(410),
            url: Some(PAGE_URL),
            http_status: Some(410),
            content_type: None,
            is_temporary_direct_url: true,
            started_from_browser: false,
            expected: Expected::Temporary,
        },
        ErrorCase {
            label: "temporary direct URL without status",
            error: HttpError::AccessDenied(403),
            url: Some(PAGE_URL),
            http_status: None,
            content_type: None,
            is_temporary_direct_url: true,
            started_from_browser: false,
            expected: Expected::Temporary,
        },
    ]);
}

#[test]
fn confirmation_login_and_folder_pages_require_browser() {
    assert_table(vec![
        ErrorCase {
            label: "AuthorizationRequired requires browser",
            error: HttpError::AuthorizationRequired("login required".to_string()),
            url: Some(PAGE_URL),
            http_status: None,
            content_type: None,
            is_temporary_direct_url: false,
            started_from_browser: false,
            expected: Expected::Browser(CloudBrowserRequiredReason::AuthorizationRequired),
        },
        ErrorCase {
            label: "UnsupportedFolder requires browser",
            error: HttpError::UnsupportedFolder("folder note".to_string()),
            url: Some(PAGE_URL),
            http_status: None,
            content_type: None,
            is_temporary_direct_url: false,
            started_from_browser: false,
            expected: Expected::Browser(CloudBrowserRequiredReason::UnsupportedFolder),
        },
        ErrorCase {
            label: "text/html content type is a file disguised as HTML",
            error: HttpError::InvalidResponse("html".to_string()),
            url: Some(PAGE_URL),
            http_status: None,
            content_type: Some("text/html; charset=utf-8"),
            is_temporary_direct_url: false,
            started_from_browser: false,
            expected: Expected::Browser(CloudBrowserRequiredReason::HtmlInsteadOfFile),
        },
        ErrorCase {
            label: "xhtml content type is a file disguised as HTML",
            error: HttpError::InvalidResponse("html".to_string()),
            url: Some(PAGE_URL),
            http_status: None,
            content_type: Some("application/xhtml+xml"),
            is_temporary_direct_url: false,
            started_from_browser: false,
            expected: Expected::Browser(CloudBrowserRequiredReason::HtmlInsteadOfFile),
        },
    ]);
}

#[test]
fn browser_started_sessions_never_loop_back_to_browser() {
    assert_table(vec![
        ErrorCase {
            label: "browser-started AuthorizationRequired",
            error: HttpError::AuthorizationRequired("login required".to_string()),
            url: Some(PAGE_URL),
            http_status: None,
            content_type: None,
            is_temporary_direct_url: false,
            started_from_browser: true,
            expected: Expected::Denied {
                can_replace_link: true,
                with_page_url: true,
            },
        },
        ErrorCase {
            label: "browser-started HTML content type",
            error: HttpError::InvalidResponse("html".to_string()),
            url: Some(PAGE_URL),
            http_status: None,
            content_type: Some("text/html"),
            is_temporary_direct_url: false,
            started_from_browser: true,
            expected: Expected::Denied {
                can_replace_link: true,
                with_page_url: true,
            },
        },
        ErrorCase {
            label: "browser-started UnsupportedFolder",
            error: HttpError::UnsupportedFolder("folder note".to_string()),
            url: Some(PAGE_URL),
            http_status: None,
            content_type: None,
            is_temporary_direct_url: false,
            started_from_browser: true,
            expected: Expected::Denied {
                can_replace_link: true,
                with_page_url: true,
            },
        },
        ErrorCase {
            label: "browser-started UnsupportedResource",
            error: HttpError::UnsupportedResource("share form".to_string()),
            url: Some(PAGE_URL),
            http_status: None,
            content_type: None,
            is_temporary_direct_url: false,
            started_from_browser: true,
            expected: Expected::Denied {
                can_replace_link: true,
                with_page_url: true,
            },
        },
    ]);
}

#[test]
fn removed_denied_and_quota_errors_keep_replaceable_page_url() {
    assert_table(vec![
        ErrorCase {
            label: "NotFound becomes access denied or removed",
            error: HttpError::NotFound(404),
            url: Some(PAGE_URL),
            http_status: None,
            content_type: None,
            is_temporary_direct_url: false,
            started_from_browser: false,
            expected: Expected::Denied {
                can_replace_link: true,
                with_page_url: true,
            },
        },
        ErrorCase {
            label: "AccessDenied becomes access denied or removed",
            error: HttpError::AccessDenied(403),
            url: Some(PAGE_URL),
            http_status: None,
            content_type: None,
            is_temporary_direct_url: false,
            started_from_browser: false,
            expected: Expected::Denied {
                can_replace_link: true,
                with_page_url: true,
            },
        },
        ErrorCase {
            label: "QuotaExceeded becomes access denied or removed",
            error: HttpError::QuotaExceeded("quota".to_string()),
            url: Some(PAGE_URL),
            http_status: None,
            content_type: None,
            is_temporary_direct_url: false,
            started_from_browser: false,
            expected: Expected::Denied {
                can_replace_link: true,
                with_page_url: true,
            },
        },
        ErrorCase {
            label: "NotFound without URL keeps no page URL",
            error: HttpError::NotFound(404),
            url: None,
            http_status: None,
            content_type: None,
            is_temporary_direct_url: false,
            started_from_browser: false,
            expected: Expected::Denied {
                can_replace_link: true,
                with_page_url: false,
            },
        },
    ]);
}

#[test]
fn offline_and_server_errors_are_network_unavailable() {
    assert_table(vec![
        ErrorCase {
            label: "network timeout",
            error: HttpError::Network("timeout".to_string()),
            url: Some(PAGE_URL),
            http_status: None,
            content_type: None,
            is_temporary_direct_url: false,
            started_from_browser: false,
            expected: Expected::Network,
        },
        ErrorCase {
            label: "unresolved host",
            error: HttpError::UnresolvedHost("example.test".to_string()),
            url: Some(PAGE_URL),
            http_status: None,
            content_type: None,
            is_temporary_direct_url: false,
            started_from_browser: false,
            expected: Expected::Network,
        },
        ErrorCase {
            label: "rate limited",
            error: HttpError::RateLimited,
            url: Some(PAGE_URL),
            http_status: None,
            content_type: None,
            is_temporary_direct_url: false,
            started_from_browser: false,
            expected: Expected::Network,
        },
        ErrorCase {
            label: "server error",
            error: HttpError::ServerError(503, "unavailable".to_string()),
            url: Some(PAGE_URL),
            http_status: None,
            content_type: None,
            is_temporary_direct_url: false,
            started_from_browser: false,
            expected: Expected::Network,
        },
        ErrorCase {
            label: "HTTP 503 status",
            error: HttpError::InvalidResponse("unavailable".to_string()),
            url: Some(PAGE_URL),
            http_status: Some(503),
            content_type: None,
            is_temporary_direct_url: false,
            started_from_browser: false,
            expected: Expected::Network,
        },
    ]);
}

#[test]
fn url_policy_blocks_even_when_browser_help_is_suggested() {
    assert_table(vec![
        ErrorCase {
            label: "BlockedAddress policy error",
            error: HttpError::BlockedAddress("127.0.0.1".to_string()),
            url: Some(PAGE_URL),
            http_status: Some(503),
            content_type: Some("text/html"),
            is_temporary_direct_url: false,
            started_from_browser: false,
            expected: Expected::Policy,
        },
        ErrorCase {
            label: "ForbiddenHost policy error",
            error: HttpError::ForbiddenHost("localhost".to_string()),
            url: Some(PAGE_URL),
            http_status: Some(503),
            content_type: Some("text/html"),
            is_temporary_direct_url: false,
            started_from_browser: false,
            expected: Expected::Policy,
        },
        ErrorCase {
            label: "UnsupportedScheme policy error",
            error: HttpError::UnsupportedScheme,
            url: Some(PAGE_URL),
            http_status: Some(503),
            content_type: Some("text/html"),
            is_temporary_direct_url: false,
            started_from_browser: false,
            expected: Expected::Policy,
        },
        ErrorCase {
            label: "http://127.0.0.1/a.zip URL",
            error: HttpError::AuthorizationRequired("login".to_string()),
            url: Some("http://127.0.0.1/a.zip"),
            http_status: Some(503),
            content_type: Some("text/html"),
            is_temporary_direct_url: false,
            started_from_browser: false,
            expected: Expected::Policy,
        },
        ErrorCase {
            label: "http://localhost/file URL",
            error: HttpError::AuthorizationRequired("login".to_string()),
            url: Some("http://localhost/file"),
            http_status: Some(503),
            content_type: Some("text/html"),
            is_temporary_direct_url: false,
            started_from_browser: false,
            expected: Expected::Policy,
        },
        ErrorCase {
            label: "javascript:alert(1) URL",
            error: HttpError::AuthorizationRequired("login".to_string()),
            url: Some("javascript:alert(1)"),
            http_status: Some(503),
            content_type: Some("text/html"),
            is_temporary_direct_url: false,
            started_from_browser: false,
            expected: Expected::Policy,
        },
        ErrorCase {
            label: "file:///etc/passwd URL",
            error: HttpError::AuthorizationRequired("login".to_string()),
            url: Some("file:///etc/passwd"),
            http_status: Some(503),
            content_type: Some("text/html"),
            is_temporary_direct_url: false,
            started_from_browser: false,
            expected: Expected::Policy,
        },
    ]);
}

#[test]
fn html_content_type_table() {
    let rows = [
        ("text/html", Some("text/html"), true),
        (
            "text/html with charset",
            Some("text/html; charset=utf-8"),
            true,
        ),
        ("application/xhtml+xml", Some("application/xhtml+xml"), true),
        ("application/pdf", Some("application/pdf"), false),
        ("application/zip", Some("application/zip"), false),
        ("no content type", None, false),
    ];
    for (label, content_type, expected) in rows {
        assert_eq!(
            is_html_content_type(content_type),
            expected,
            "is_html_content_type: {label}"
        );
    }
}

#[test]
fn html_expected_file_table() {
    let rows = [
        ("page.html", true),
        ("page.HTM", true),
        ("page.xhtml", true),
        ("page.mhtml", true),
        ("archive.zip", false),
        ("document.pdf", false),
        ("payload.bin", false),
        ("page", false),
    ];
    for (file_name, expected) in rows {
        assert_eq!(
            is_html_expected_file(file_name),
            expected,
            "is_html_expected_file: {file_name}"
        );
    }
}

#[test]
fn html_payload_sniffing_table() {
    let html_rows: [(&str, &[u8]); 6] = [
        ("doctype", b"<!DOCTYPE html><html></html>"),
        ("html", b"<html><body></body></html>"),
        ("head", b"<head><title>x</title></head>"),
        ("body", b"<body></body>"),
        ("script", b"<script>alert(1)</script>"),
        ("comment with doctype", b"<!-- note --><!DOCTYPE html>"),
    ];
    for (label, payload) in html_rows {
        assert!(
            looks_like_html_payload(payload),
            "looks_like_html_payload should accept {label} payload"
        );
    }

    let bom_head = [&[0xEF, 0xBB, 0xBF][..], b"<head><title>x</title></head>"].concat();
    assert!(
        looks_like_html_payload(&bom_head),
        "looks_like_html_payload should accept UTF-8 BOM + <head> payload"
    );

    let binary_rows: [(&str, &[u8]); 3] = [
        ("PDF", b"%PDF-1.7"),
        ("ZIP", &[0x50, 0x4B, 0x03, 0x04, 0x14, 0x00, 0x00, 0x00]),
        ("empty", b""),
    ];
    for (label, payload) in binary_rows {
        assert!(
            !looks_like_html_payload(payload),
            "looks_like_html_payload should reject {label} payload"
        );
    }
}

fn resolved_html_link(
    url: &str,
    reason: Option<CloudBrowserRequiredReason>,
    message: Option<&str>,
) -> ResolvedLink {
    ResolvedLink {
        original_url: url.to_string(),
        direct_url: None,
        kind: ResolvedLinkKind::HtmlPage { title: None },
        provider_id: "http".to_string(),
        provider_name: "HTTP".to_string(),
        file_name: "page".to_string(),
        size_bytes: None,
        is_folder: false,
        supports_resume: false,
        folder_items: None,
        sha256: None,
        md5: None,
        warning: None,
        browser_reason: reason,
        browser_message: message.map(str::to_string),
    }
}

#[test]
fn resolved_html_pages_require_browser() {
    let rows = [
        (
            "HtmlPage defaults to WebPage",
            resolved_html_link(PAGE_URL, None, None),
            CloudBrowserRequiredReason::WebPage,
        ),
        (
            "HtmlPage keeps AuthorizationRequired reason",
            resolved_html_link(
                PAGE_URL,
                Some(CloudBrowserRequiredReason::AuthorizationRequired),
                None,
            ),
            CloudBrowserRequiredReason::AuthorizationRequired,
        ),
        (
            "HtmlPage keeps UnsupportedFolder reason",
            resolved_html_link(
                PAGE_URL,
                Some(CloudBrowserRequiredReason::UnsupportedFolder),
                None,
            ),
            CloudBrowserRequiredReason::UnsupportedFolder,
        ),
    ];

    for (label, resolved, expected_reason) in rows {
        match classify_resolved_link(&resolved, false) {
            CloudLinkDisposition::BrowserRequired {
                reason,
                page_url,
                message,
            } => {
                assert_eq!(reason, expected_reason, "{label}: reason");
                assert_eq!(page_url, PAGE_URL, "{label}: page URL");
                assert_eq!(message, DEFAULT_BROWSER_GUIDANCE, "{label}: message");
            }
            other => panic!("{label}: expected BrowserRequired, got {other:?}"),
        }
    }

    let with_message = resolved_html_link(
        PAGE_URL,
        Some(CloudBrowserRequiredReason::WebPage),
        Some("custom guidance"),
    );
    match classify_resolved_link(&with_message, false) {
        CloudLinkDisposition::BrowserRequired { message, .. } => {
            assert_eq!(message, "custom guidance");
        }
        other => panic!("custom browser message: expected BrowserRequired, got {other:?}"),
    }
}

#[test]
fn resolved_links_direct_and_policy_paths() {
    let mut direct = resolved_html_link(PAGE_URL, None, None);
    direct.kind = ResolvedLinkKind::DirectHttp;
    assert_eq!(
        classify_resolved_link(&direct, false),
        CloudLinkDisposition::DirectFile
    );

    let blocked = resolved_html_link("http://127.0.0.1/page", None, None);
    assert!(matches!(
        classify_resolved_link(&blocked, false),
        CloudLinkDisposition::PolicyBlocked { .. }
    ));
}
