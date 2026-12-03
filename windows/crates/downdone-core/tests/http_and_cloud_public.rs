use base64::Engine;
use downdone_core::downloads::engine::{
    DownloadEngine, DownloadExecutionOutcome, JobControl, ProgressSink,
};
use downdone_core::http::aria2_engine::Aria2DownloadEngine;
use downdone_core::http::aria2_rpc::{build_aria2_args, Aria2RpcClient};
use downdone_core::http::policy::{
    extract_clipboard_url, is_blocked_ip, parse_content_disposition_filename, safe_local_name,
    validate_public_url, HttpError,
};
use downdone_core::http::public_http_engine::PublicHttpDownloadEngine;
use downdone_core::http::resolvers::{
    build_dropbox_direct_url, build_dropbox_usercontent_url, build_google_drive_confirmed_urls,
    classify_google_drive_html, extract_html_title, google_drive_download_url,
    is_onedrive_folder_url, is_onedrive_public_url, is_yandex_public_url,
    normalize_yandex_public_url, parse_dropbox_url, parse_google_drive_url, DropboxUrlKind,
    GoogleDocKind, GoogleDriveHtmlClassification, GoogleDriveUrlKind, HttpResolverClient,
    ResolvedLinkKind,
};
use downdone_core::http::safe_proxy::SafeHttpProxy;
use downdone_core::models::download_job::{
    DownloadEngineKind, DownloadJob, PersistedDownloadJob,
};
use std::net::IpAddr;
use std::sync::{Arc, Mutex};
use tempfile::tempdir;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use url::Url;
use uuid::Uuid;

// ============================================================================
// 1. HTTP URL Policy & SSRF Protection Tests
// ============================================================================

#[test]
fn ssrf_blocks_private_reserved_and_mapped_ips() {
    let blocked = [
        // IPv4 unspecified, loopback, RFC 1918, CGNAT, metadata/link-local, test-net, multicast, broadcast
        "0.0.0.0",
        "0.1.2.3",
        "10.0.0.1",
        "10.255.255.254",
        "100.64.0.1",
        "100.127.255.254",
        "127.0.0.1",
        "127.1.2.3",
        "169.254.169.254",
        "169.254.0.1",
        "172.16.0.1",
        "172.31.255.254",
        "192.0.0.1",
        "192.0.2.1",
        "192.88.99.1",
        "192.168.0.1",
        "192.168.255.254",
        "198.18.0.1",
        "198.19.255.254",
        "198.51.100.1",
        "203.0.113.1",
        "224.0.0.1",
        "240.0.0.1",
        "255.255.255.255",
        // IPv6 unspecified, loopback, ULA, link-local, multicast, doc, IPv4-mapped, NAT64
        "::",
        "::1",
        "fc00::1",
        "fd12:3456::1",
        "fe80::1",
        "ff02::1",
        "2001:db8::1",
        "::ffff:127.0.0.1",
        "::ffff:10.0.0.5",
        "::ffff:169.254.169.254",
        "::ffff:192.168.1.10",
        "::ffff:100.64.0.1",
        "64:ff9b::127.0.0.1",
        "64:ff9b::169.254.169.254",
        "64:ff9b::10.0.0.1",
        "64:ff9b:1::1",
    ];

    for raw in blocked {
        let ip: IpAddr = raw.parse().unwrap_or_else(|_| panic!("invalid test IP {raw}"));
        assert!(is_blocked_ip(ip), "expected {raw} to be blocked");
    }

    let allowed = [
        "1.1.1.1",
        "8.8.8.8",
        "93.184.216.34",
        "100.63.255.255",
        "100.128.0.1",
        "172.15.255.255",
        "172.32.0.1",
        "2606:2800:220:1:248:1893:25c8:1946",
        "::ffff:93.184.216.34",
        "64:ff9b::8.8.8.8",
    ];
    for raw in allowed {
        let ip: IpAddr = raw.parse().unwrap_or_else(|_| panic!("invalid test IP {raw}"));
        assert!(!is_blocked_ip(ip), "expected {raw} to be allowed");
    }
}

#[test]
fn validate_public_url_rejects_ssrf_userinfo_and_bad_schemes() {
    let rejected = [
        "ftp://example.com/file.zip",
        "file:///etc/passwd",
        "javascript:alert(1)",
        "data:text/plain;base64,SGVsbG8=",
        "https://user:pass@example.com/file.zip",
        "https://user@example.com/file.zip",
        "https://@example.com/file.zip",
        "http://localhost/secret",
        "http://api.localhost/secret",
        "http://printer.local/status",
        "http://metadata.google.internal/computeMetadata/v1/",
        "http://host.docker.internal:8080/",
        "http://127.0.0.1/admin",
        "http://169.254.169.254/latest/meta-data/",
        "http://10.0.0.1/internal",
        "http://100.64.0.1/cgnat",
        "http://192.168.1.1/router",
        "http://[::1]/secret",
        "http://[::ffff:127.0.0.1]/secret",
        "http://[fc00::1]/ula",
        "http://[fe80::1]/link-local",
        "https://example.com:0/file.zip",
        "",
        "   ",
    ];

    for raw in rejected {
        assert!(
            validate_public_url(raw).is_err(),
            "expected URL to be rejected: {raw}"
        );
    }

    assert!(matches!(
        validate_public_url("ftp://example.com/a"),
        Err(HttpError::UnsupportedScheme)
    ));
    assert!(matches!(
        validate_public_url("https://alice:secret@example.com/a"),
        Err(HttpError::CredentialsNotAllowed)
    ));
    assert!(matches!(
        validate_public_url("http://169.254.169.254/latest/meta-data/"),
        Err(HttpError::BlockedAddress(_))
    ));
    assert!(matches!(
        validate_public_url("http://localhost/test"),
        Err(HttpError::ForbiddenHost(_))
    ));
    assert!(matches!(
        validate_public_url("https://example.com:0/a"),
        Err(HttpError::InvalidPort(0))
    ));

    let valid = validate_public_url("https://example.com/files/archive.zip?v=1#section").unwrap();
    assert_eq!(valid.as_str(), "https://example.com/files/archive.zip?v=1");
    assert!(valid.fragment().is_none());
}

// ============================================================================
// 2. safe_local_name, Content-Disposition & Clipboard Extractor Tests
// ============================================================================

#[test]
fn safe_local_name_sanitizes_traversal_windows_reserved_and_length() {
    let traversal = safe_local_name("../../etc/passwd", "download");
    assert!(!traversal.contains('/'));
    assert!(!traversal.contains('\\'));
    assert!(!traversal.contains(".."));

    assert_eq!(safe_local_name("..", "fallback.bin"), "fallback.bin");
    assert_eq!(safe_local_name(".", "fallback.bin"), "fallback.bin");
    assert_eq!(safe_local_name("   ", "fallback.bin"), "fallback.bin");

    // Windows reserved device names
    assert_eq!(safe_local_name("CON.txt", "download"), "_CON.txt");
    assert_eq!(safe_local_name("NUL", "download"), "_NUL");
    assert_eq!(safe_local_name("nul.pdf", "download"), "_nul.pdf");
    assert_eq!(safe_local_name("com1.log", "download"), "_com1.log");
    assert_eq!(safe_local_name("LPT9", "download"), "_LPT9");
    assert_eq!(safe_local_name("prn", "download"), "_prn");
    assert_eq!(safe_local_name("aux.zip", "download"), "_aux.zip");

    // Windows invalid characters & control characters & trailing dots/spaces
    let invalid = safe_local_name("a<b>c:d\"e/f\\g|h?i*j\x07\n.txt..  ", "download");
    assert!(!invalid.chars().any(|c| matches!(c, '<' | '>' | ':' | '"' | '/' | '\\' | '|' | '?' | '*')));
    assert!(!invalid.chars().any(char::is_control));
    assert!(!invalid.ends_with('.'));
    assert!(!invalid.ends_with(' '));

    // Truncation preserving extension (<= 180 chars)
    let long_stem = "a".repeat(250);
    let long_name = format!("{long_stem}.tar.gz");
    let truncated = safe_local_name(&long_name, "download");
    assert!(truncated.chars().count() <= 180);
    assert!(truncated.ends_with(".gz"));
}

#[test]
fn parse_content_disposition_handles_rfc5987_quoted_unquoted_and_rfc2047() {
    assert_eq!(
        parse_content_disposition_filename(
            "attachment; filename=\"fallback.pdf\"; filename*=UTF-8''%D0%BE%D1%82%D1%87%D0%B5%D1%82%202026.pdf"
        )
        .as_deref(),
        Some("отчет 2026.pdf")
    );

    assert_eq!(
        parse_content_disposition_filename("attachment; filename=\"hello \\\"world\\\".zip\"")
            .as_deref(),
        Some("hello \"world\".zip")
    );

    assert_eq!(
        parse_content_disposition_filename("attachment; filename=archive.tar.gz").as_deref(),
        Some("archive.tar.gz")
    );

    let encoded = base64::engine::general_purpose::STANDARD.encode("пример.pdf");
    let rfc2047 = format!("attachment; filename=\"=?UTF-8?B?{encoded}?=\"");
    assert_eq!(
        parse_content_disposition_filename(&rfc2047).as_deref(),
        Some("пример.pdf")
    );

    assert_eq!(parse_content_disposition_filename("inline"), None);
}

#[test]
fn extract_clipboard_url_handles_valid_links_and_ignores_documents() {
    assert_eq!(
        extract_clipboard_url("  https://example.com/file.zip  ").as_deref(),
        Some("https://example.com/file.zip")
    );
    assert_eq!(
        extract_clipboard_url("\n\nnot a url\nhttp://downloads.example.org/a.iso\n").as_deref(),
        Some("http://downloads.example.org/a.iso")
    );
    assert_eq!(
        extract_clipboard_url("magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&dn=test")
            .as_deref(),
        Some("magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&dn=test")
    );
    assert_eq!(
        extract_clipboard_url("downdone://share/room123#secret").as_deref(),
        Some("downdone://share/room123#secret")
    );

    // Must not scrape documents with > 5 non-empty lines
    let doc = "line 1\nline 2\nline 3\nline 4\nline 5\nhttps://example.com/hidden.zip\n";
    assert_eq!(extract_clipboard_url(doc), None);

    // Must not extract URLs embedded inside prose sentences
    assert_eq!(
        extract_clipboard_url("Check out https://example.com/file.zip for details"),
        None
    );

    // Must reject oversized payloads
    let huge = "a".repeat(40_000);
    assert_eq!(extract_clipboard_url(&huge), None);
}

// ============================================================================
// 3. Cloud Public URL Pattern & HTML Classification Tests
// ============================================================================

#[test]
fn google_drive_url_parsing_and_virus_confirm_html() {
    let file_url = Url::parse("https://drive.google.com/file/d/1AbCdEfGhIj/view?usp=sharing&resourcekey=0-xyz").unwrap();
    let parsed = parse_google_drive_url(&file_url).unwrap();
    assert_eq!(
        parsed,
        GoogleDriveUrlKind::File {
            id: "1AbCdEfGhIj".into(),
            resource_key: Some("0-xyz".into()),
        }
    );
    let direct = google_drive_download_url(&parsed).unwrap();
    assert_eq!(
        direct.as_str(),
        "https://drive.google.com/uc?id=1AbCdEfGhIj&export=download&resourcekey=0-xyz"
    );

    let open_url = Url::parse("https://drive.google.com/open?id=FileId99").unwrap();
    assert_eq!(
        parse_google_drive_url(&open_url),
        Some(GoogleDriveUrlKind::File {
            id: "FileId99".into(),
            resource_key: None,
        })
    );

    let folder_url = Url::parse("https://drive.google.com/drive/u/0/folders/FolderXYZ").unwrap();
    assert_eq!(
        parse_google_drive_url(&folder_url),
        Some(GoogleDriveUrlKind::Folder {
            id: "FolderXYZ".into()
        })
    );

    let doc_url = Url::parse("https://docs.google.com/document/d/Doc123/edit").unwrap();
    let doc_kind = parse_google_drive_url(&doc_url).unwrap();
    assert_eq!(
        doc_kind,
        GoogleDriveUrlKind::Doc {
            kind: GoogleDocKind::Document,
            id: "Doc123".into(),
        }
    );
    assert_eq!(
        google_drive_download_url(&doc_kind).unwrap().as_str(),
        "https://docs.google.com/document/d/Doc123/export?format=docx"
    );

    let sheet_url = Url::parse("https://docs.google.com/spreadsheets/d/Sheet456/edit").unwrap();
    assert_eq!(
        google_drive_download_url(&parse_google_drive_url(&sheet_url).unwrap())
            .unwrap()
            .as_str(),
        "https://docs.google.com/spreadsheets/d/Sheet456/export?format=xlsx"
    );

    let slides_url = Url::parse("https://docs.google.com/presentation/d/Slide789/edit").unwrap();
    assert_eq!(
        google_drive_download_url(&parse_google_drive_url(&slides_url).unwrap())
            .unwrap()
            .as_str(),
        "https://docs.google.com/presentation/d/Slide789/export?format=pptx"
    );

    // Virus-scan confirmation HTML
    let confirm_html = r#"
        <html><head><title>Google Drive - Virus scan warning</title></head><body>
        <p>Google Drive can't scan this file for viruses.</p>
        <form id="download-form" action="https://drive.usercontent.google.com/download" method="get">
            <input type="hidden" name="id" value="1AbCdEfGhIj">
            <input type="hidden" name="export" value="download">
            <input type="hidden" name="confirm" value="t">
            <input type="hidden" name="uuid" value="aaa-111-bbb">
        </form>
        </body></html>
    "#;
    match classify_google_drive_html(confirm_html) {
        GoogleDriveHtmlClassification::VirusScanConfirm {
            action,
            uuid,
            fields,
        } => {
            assert_eq!(
                action.as_deref(),
                Some("https://drive.usercontent.google.com/download")
            );
            assert_eq!(uuid.as_deref(), Some("aaa-111-bbb"));
            assert_eq!(fields.len(), 4);
        }
        other => panic!("expected VirusScanConfirm, got {other:?}"),
    }

    let confirmed = build_google_drive_confirmed_urls(confirm_html, &direct, Some("0-xyz"));
    assert!(!confirmed.is_empty());
    let first = confirmed[0].as_str();
    assert!(first.starts_with("https://drive.usercontent.google.com/download?"));
    assert!(first.contains("confirm=t"));
    assert!(first.contains("uuid=aaa-111-bbb"));
    assert!(first.contains("resourcekey=0-xyz"));

    assert_eq!(
        classify_google_drive_html(
            "Sorry, you can't view or download this file at this time. Too many users have viewed or downloaded this file recently."
        ),
        GoogleDriveHtmlClassification::QuotaExceeded
    );
    assert_eq!(
        classify_google_drive_html("<html>Please sign in at accounts.google.com</html>"),
        GoogleDriveHtmlClassification::LoginRequired
    );
    assert_eq!(
        extract_html_title("<html><head><title>  Hello &amp; World  </title></head></html>")
            .as_deref(),
        Some("Hello & World")
    );
}

#[test]
fn dropbox_onedrive_and_yandex_url_classification() {
    // Dropbox /s/
    let db_s = Url::parse("https://www.dropbox.com/s/abc123/report.pdf?dl=0").unwrap();
    let db_s_kind = parse_dropbox_url(&db_s).unwrap();
    assert_eq!(
        db_s_kind,
        DropboxUrlKind::File {
            path: "/s/abc123/report.pdf".into()
        }
    );
    let db_s_direct = build_dropbox_direct_url(&db_s, &db_s_kind).unwrap();
    assert_eq!(
        db_s_direct.as_str(),
        "https://www.dropbox.com/s/abc123/report.pdf?dl=1"
    );

    // Dropbox /scl/fi/ preserving rlkey
    let db_fi =
        Url::parse("https://www.dropbox.com/scl/fi/id99/video.mp4?rlkey=secret123&dl=0").unwrap();
    let db_fi_kind = parse_dropbox_url(&db_fi).unwrap();
    assert_eq!(
        db_fi_kind,
        DropboxUrlKind::File {
            path: "/scl/fi/id99/video.mp4".into()
        }
    );
    let db_uc = build_dropbox_usercontent_url(&db_fi, "/scl/fi/id99/video.mp4").unwrap();
    assert_eq!(
        db_uc.as_str(),
        "https://dl.dropboxusercontent.com/scl/fi/id99/video.mp4?rlkey=secret123&dl=1"
    );

    // Dropbox /scl/fo/ folder -> ZIP download with rlkey & dl=1
    let db_fo =
        Url::parse("https://www.dropbox.com/scl/fo/fol77/photos?rlkey=key999&dl=0").unwrap();
    let db_fo_kind = parse_dropbox_url(&db_fo).unwrap();
    assert_eq!(
        db_fo_kind,
        DropboxUrlKind::ZipFolder {
            path: "/scl/fo/fol77/photos".into()
        }
    );
    assert_eq!(
        build_dropbox_direct_url(&db_fo, &db_fo_kind)
            .unwrap()
            .as_str(),
        "https://www.dropbox.com/scl/fo/fol77/photos?rlkey=key999&dl=1"
    );

    // OneDrive & SharePoint
    assert!(is_onedrive_public_url(
        &Url::parse("https://1drv.ms/u/s!AbCdEf").unwrap()
    ));
    assert!(is_onedrive_public_url(
        &Url::parse("https://onedrive.live.com/download?resid=123").unwrap()
    ));
    assert!(is_onedrive_public_url(
        &Url::parse("https://contoso.sharepoint.com/:u:/p/alice/EfGhIj").unwrap()
    ));
    assert!(is_onedrive_folder_url(
        &Url::parse("https://contoso.sharepoint.com/:f:/p/alice/Folder123").unwrap()
    ));
    assert!(!is_onedrive_folder_url(
        &Url::parse("https://contoso.sharepoint.com/:u:/p/alice/File123").unwrap()
    ));

    // Yandex Disk
    for raw in [
        "https://disk.yandex.ru/i/AbCd123",
        "https://disk.yandex.ru/d/Folder456",
        "https://disk.yandex.com/d/Global789",
        "https://yadi.sk/d/Short001",
    ] {
        let u = Url::parse(raw).unwrap();
        assert!(is_yandex_public_url(&u), "expected yandex URL: {raw}");
        assert!(normalize_yandex_public_url(&u).is_some());
    }
    assert!(!is_yandex_public_url(
        &Url::parse("https://disk.yandex.ru/client/disk").unwrap()
    ));
}

// ============================================================================
// 4. SafeHttpProxy Authentication & SSRF Enforcement Tests
// ============================================================================

async fn send_raw_proxy_request(addr: std::net::SocketAddr, request: &str) -> String {
    let mut stream = TcpStream::connect(addr).await.unwrap();
    stream.write_all(request.as_bytes()).await.unwrap();
    let mut buf = Vec::new();
    let _ = stream.read_to_end(&mut buf).await;
    String::from_utf8_lossy(&buf).into_owned()
}

#[tokio::test]
async fn browser_proxy_keeps_public_address_policy_without_proxy_credentials() {
    let proxy = SafeHttpProxy::start_for_browser().await.unwrap();
    assert!(proxy.addr().ip().is_loopback());
    let response = send_raw_proxy_request(
        proxy.addr(),
        "CONNECT localhost:443 HTTP/1.1\r\nHost: localhost:443\r\n\r\n",
    )
    .await;
    assert!(response.starts_with("HTTP/1.1 403"));
}

#[tokio::test]
async fn safe_proxy_rejects_unauthenticated_with_407_and_blocks_ssrf_with_403() {
    let proxy = SafeHttpProxy::start().await.unwrap();
    let addr = proxy.addr();

    // Missing Proxy-Authorization -> 407
    let resp_missing = send_raw_proxy_request(
        addr,
        "CONNECT example.com:443 HTTP/1.1\r\nHost: example.com:443\r\n\r\n",
    )
    .await;
    assert!(
        resp_missing.starts_with("HTTP/1.1 407"),
        "expected 407 for missing auth, got: {resp_missing}"
    );
    assert!(resp_missing.contains("Proxy-Authenticate: Basic"));

    // Wrong Proxy-Authorization -> 407
    let resp_wrong = send_raw_proxy_request(
        addr,
        "CONNECT example.com:443 HTTP/1.1\r\nHost: example.com:443\r\nProxy-Authorization: Basic d3Jvbmc6dG9rZW4=\r\n\r\n",
    )
    .await;
    assert!(
        resp_wrong.starts_with("HTTP/1.1 407"),
        "expected 407 for wrong auth, got: {resp_wrong}"
    );

    let auth = proxy.authorization_header();

    // Authenticated CONNECT to 127.0.0.1 -> 403 Forbidden
    let resp_loopback_connect = send_raw_proxy_request(
        addr,
        &format!(
            "CONNECT 127.0.0.1:80 HTTP/1.1\r\nHost: 127.0.0.1:80\r\nProxy-Authorization: {auth}\r\n\r\n"
        ),
    )
    .await;
    assert!(
        resp_loopback_connect.starts_with("HTTP/1.1 403"),
        "expected 403 for loopback CONNECT, got: {resp_loopback_connect}"
    );

    // Authenticated plain HTTP GET to 127.0.0.1 -> 403 Forbidden
    let resp_loopback_get = send_raw_proxy_request(
        addr,
        &format!(
            "GET http://127.0.0.1:80/secret HTTP/1.1\r\nHost: 127.0.0.1\r\nProxy-Authorization: {auth}\r\n\r\n"
        ),
    )
    .await;
    assert!(
        resp_loopback_get.starts_with("HTTP/1.1 403"),
        "expected 403 for loopback GET, got: {resp_loopback_get}"
    );

    // Authenticated CONNECT to metadata IP 169.254.169.254 -> 403 Forbidden
    let resp_metadata = send_raw_proxy_request(
        addr,
        &format!(
            "CONNECT 169.254.169.254:80 HTTP/1.1\r\nHost: 169.254.169.254:80\r\nProxy-Authorization: {auth}\r\n\r\n"
        ),
    )
    .await;
    assert!(
        resp_metadata.starts_with("HTTP/1.1 403"),
        "expected 403 for metadata CONNECT, got: {resp_metadata}"
    );

    // Authenticated CONNECT to localhost -> 403 Forbidden
    let resp_localhost = send_raw_proxy_request(
        addr,
        &format!(
            "CONNECT localhost:80 HTTP/1.1\r\nHost: localhost:80\r\nProxy-Authorization: {auth}\r\n\r\n"
        ),
    )
    .await;
    assert!(
        resp_localhost.starts_with("HTTP/1.1 403"),
        "expected 403 for localhost CONNECT, got: {resp_localhost}"
    );
}

#[tokio::test]
async fn safe_proxy_forwards_plain_http_when_policy_allows_test_loopback() {
    // Tiny upstream HTTP server on loopback
    let upstream = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let upstream_addr = upstream.local_addr().unwrap();
    tokio::spawn(async move {
        if let Ok((mut s, _)) = upstream.accept().await {
            let mut req_buf = [0u8; 2048];
            let _ = s.read(&mut req_buf).await;
            let _ = s
                .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello")
                .await;
        }
    });

    let proxy = SafeHttpProxy::start_with_policy(true).await.unwrap();
    let auth = proxy.authorization_header();
    let resp = send_raw_proxy_request(
        proxy.addr(),
        &format!(
            "GET http://{upstream_addr}/test HTTP/1.1\r\nHost: {upstream_addr}\r\nProxy-Authorization: {auth}\r\n\r\n"
        ),
    )
    .await;
    assert!(resp.contains("HTTP/1.1 200 OK"), "unexpected response: {resp}");
    assert!(resp.ends_with("hello"), "unexpected body: {resp}");
}

// ============================================================================
// 5. Loopback Resolver, Streaming Engine & Aria2 RPC Tests
// ============================================================================

fn make_test_job(url: &str, local_path: &str, engine: DownloadEngineKind) -> DownloadJob {
    let persisted: PersistedDownloadJob = serde_json::from_value(serde_json::json!({
        "id": Uuid::new_v4(),
        "providerID": "http",
        "engineID": engine,
        "sourcePath": url,
        "name": "file.bin",
        "localPath": local_path,
        "allowOverwrite": true,
        "status": "queued"
    }))
    .unwrap();
    DownloadJob::from(persisted)
}

#[tokio::test]
async fn public_http_engine_streams_and_resumes_with_range() {
    let payload: Vec<u8> = (0..1024u32).map(|i| (i % 251) as u8).collect();
    let payload_clone = payload.clone();

    let server = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let server_addr = server.local_addr().unwrap();
    tokio::spawn(async move {
        while let Ok((mut s, _)) = server.accept().await {
            let data = payload_clone.clone();
            tokio::spawn(async move {
                let mut buf = vec![0u8; 4096];
                let n = s.read(&mut buf).await.unwrap_or(0);
                let req = String::from_utf8_lossy(&buf[..n]);
                let range_start = req.lines().find_map(|line| {
                    let lower = line.to_ascii_lowercase();
                    lower
                        .strip_prefix("range:")
                        .and_then(|v| v.trim().strip_prefix("bytes="))
                        .and_then(|v| v.split('-').next())
                        .and_then(|v| v.parse::<usize>().ok())
                });

                if let Some(start) = range_start {
                    let slice = &data[start..];
                    let end = data.len() - 1;
                    let total = data.len();
                    let header = format!(
                        "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes {start}-{end}/{total}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                        slice.len()
                    );
                    let _ = s.write_all(header.as_bytes()).await;
                    let _ = s.write_all(slice).await;
                } else {
                    let header = format!(
                        "HTTP/1.1 200 OK\r\nAccept-Ranges: bytes\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                        data.len()
                    );
                    let _ = s.write_all(header.as_bytes()).await;
                    let _ = s.write_all(&data).await;
                }
            });
        }
    });

    let tmp = tempdir().unwrap();
    let dest = tmp.path().join("resumed.bin");
    let part = tmp.path().join("resumed.bin.downdone.part");

    // Pre-seed the first 300 bytes to verify Range resume!
    std::fs::write(&part, &payload[..300]).unwrap();

    let url = format!("http://{server_addr}/resumed.bin");
    let job = make_test_job(&url, dest.to_str().unwrap(), DownloadEngineKind::PublicHttp);

    // Use Aria2DownloadEngine with missing aria2c to verify fallback to PublicHttpDownloadEngine!
    let engine = Aria2DownloadEngine::new(Arc::new(|| None))
        .with_allow_private_for_tests(true);
    let progress_events = Arc::new(Mutex::new(Vec::new()));
    let events_clone = Arc::clone(&progress_events);
    let sink: ProgressSink = Arc::new(move |p| {
        events_clone.lock().unwrap().push(p);
    });

    let outcome = engine.execute(&job, JobControl::default(), sink).await;
    assert_eq!(outcome, DownloadExecutionOutcome::Completed);
    assert!(!part.exists(), ".downdone.part should be moved into place");
    let downloaded = std::fs::read(&dest).unwrap();
    assert_eq!(downloaded, payload);
    assert!(!progress_events.lock().unwrap().is_empty());
}

#[tokio::test]
async fn resolver_handles_head_405_fallback_and_html_pages() {
    let server = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = server.local_addr().unwrap();

    tokio::spawn(async move {
        while let Ok((mut s, _)) = server.accept().await {
            tokio::spawn(async move {
                let mut buf = vec![0u8; 4096];
                let n = s.read(&mut buf).await.unwrap_or(0);
                let req = String::from_utf8_lossy(&buf[..n]);
                let first_line = req.lines().next().unwrap_or("");
                if first_line.starts_with("HEAD /file") {
                    let _ = s
                        .write_all(b"HTTP/1.1 405 Method Not Allowed\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
                        .await;
                } else if first_line.starts_with("GET /file") {
                    let _ = s
                        .write_all(
                            b"HTTP/1.1 206 Partial Content\r\nContent-Type: application/octet-stream\r\nContent-Disposition: attachment; filename=\"release.bin\"\r\nContent-Range: bytes 0-0/4096\r\nContent-Length: 1\r\nConnection: close\r\n\r\nx",
                        )
                        .await;
                } else if first_line.starts_with("HEAD /page") {
                    let _ = s
                        .write_all(
                            b"HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: 48\r\nConnection: close\r\n\r\n",
                        )
                        .await;
                } else if first_line.starts_with("GET /page") {
                    let body = b"<html><head><title>Landing Page</title></head></html>";
                    let hdr = format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                        body.len()
                    );
                    let _ = s.write_all(hdr.as_bytes()).await;
                    let _ = s.write_all(body).await;
                }
            });
        }
    });

    let resolver = HttpResolverClient::with_test_policy(true, None);

    let file_link = resolver
        .resolve_link(&format!("http://{addr}/file"))
        .await
        .unwrap();
    assert_eq!(file_link.kind, ResolvedLinkKind::DirectHttp);
    assert_eq!(file_link.file_name, "release.bin");
    assert_eq!(file_link.size_bytes, Some(4096));
    assert!(file_link.supports_resume);

    let page_link = resolver
        .resolve_link(&format!("http://{addr}/page"))
        .await
        .unwrap();
    assert_eq!(
        page_link.kind,
        ResolvedLinkKind::HtmlPage {
            title: Some("Landing Page".into())
        }
    );
    assert!(page_link.direct_url.is_none());
}

#[tokio::test]
async fn aria2_rpc_client_and_args_work_against_mock_server() {
    let args = build_aria2_args(16800, "secret123", "http://dd:tok@127.0.0.1:9999");
    assert!(args.contains(&"--enable-rpc=true".to_string()));
    assert!(args.contains(&"--rpc-listen-all=false".to_string()));
    assert!(args.contains(&"--rpc-listen-port=16800".to_string()));
    assert!(args.contains(&"--rpc-secret=secret123".to_string()));
    assert!(args.contains(&"--all-proxy=http://dd:tok@127.0.0.1:9999".to_string()));
    assert!(args.contains(&"--max-connection-per-server=8".to_string()));
    assert!(args.contains(&"--split=8".to_string()));
    assert!(args.contains(&"--min-split-size=1M".to_string()));
    assert!(args.contains(&"--continue=true".to_string()));
    assert!(args.contains(&"--file-allocation=none".to_string()));

    // Mock JSON-RPC server on 127.0.0.1
    let server = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = server.local_addr().unwrap().port();

    tokio::spawn(async move {
        while let Ok((mut s, _)) = server.accept().await {
            tokio::spawn(async move {
                let mut buf = vec![0u8; 8192];
                let n = s.read(&mut buf).await.unwrap_or(0);
                let text = String::from_utf8_lossy(&buf[..n]);
                let body = text.split("\r\n\r\n").nth(1).unwrap_or("{}");
                let req: serde_json::Value = serde_json::from_str(body).unwrap_or_default();
                let id = req.get("id").cloned().unwrap_or(serde_json::json!("1"));
                let method = req.get("method").and_then(|m| m.as_str()).unwrap_or("");
                let result = match method {
                    "aria2.getVersion" => serde_json::json!({"version": "1.37.0"}),
                    "aria2.addUri" => serde_json::json!("gid0001"),
                    "aria2.tellStatus" => serde_json::json!({
                        "gid": "gid0001",
                        "status": "active",
                        "totalLength": "1000",
                        "completedLength": "400",
                        "downloadSpeed": "200",
                        "connections": "4"
                    }),
                    "aria2.pause" | "aria2.unpause" | "aria2.forceRemove" => {
                        serde_json::json!("gid0001")
                    }
                    "aria2.shutdown" => serde_json::json!("OK"),
                    _ => serde_json::json!("OK"),
                };
                let resp_body =
                    serde_json::json!({"id": id, "jsonrpc": "2.0", "result": result}).to_string();
                let resp = format!(
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{resp_body}",
                    resp_body.len()
                );
                let _ = s.write_all(resp.as_bytes()).await;
            });
        }
    });

    let rpc = Aria2RpcClient::connect(port, "testsecret".to_string()).unwrap();
    assert_eq!(rpc.get_version().await.unwrap(), "1.37.0");
    let gid = rpc
        .add_uri(&["https://example.com/a.bin".to_string()], serde_json::json!({}))
        .await
        .unwrap();
    assert_eq!(gid, "gid0001");
    let status = rpc.tell_status(&gid).await.unwrap();
    assert_eq!(status.status, "active");
    assert_eq!(status.total_length, Some(1000));
    assert_eq!(status.completed_length, 400);
    assert_eq!(status.download_speed, Some(200.0));
    assert_eq!(status.connections, Some(4));
    assert_eq!(rpc.pause(&gid).await.unwrap(), "gid0001");
    assert_eq!(rpc.unpause(&gid).await.unwrap(), "gid0001");
    assert_eq!(rpc.force_remove(&gid).await.unwrap(), "gid0001");
    rpc.shutdown(false).await.unwrap();

    // Verify PublicHttpDownloadEngine reports pause support cleanly.
    let http_engine = PublicHttpDownloadEngine::new();
    let dummy_job = make_test_job("https://example.com/a.bin", "/tmp/a.bin", DownloadEngineKind::PublicHttp);
    assert!(http_engine.supports_pause(&dummy_job));
    assert_eq!(http_engine.kind(), DownloadEngineKind::PublicHttp);
}

#[tokio::test]
async fn cloud_public_engine_downloads_yandex_folder_recursively_without_persisting_tokens() {
    use downdone_core::http::cloud_public_engine::CloudPublicDownloadEngine;

    let server = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = server.local_addr().unwrap();
    let base_api = format!("http://{addr}/v1/disk/public/resources");

    tokio::spawn(async move {
        while let Ok((mut s, _)) = server.accept().await {
            tokio::spawn(async move {
                let mut buf = vec![0u8; 4096];
                let n = s.read(&mut buf).await.unwrap_or(0);
                let req = String::from_utf8_lossy(&buf[..n]);
                let target = req
                    .lines()
                    .next()
                    .and_then(|l| l.split_whitespace().nth(1))
                    .unwrap_or("/");

                let (content_type, body): (&str, Vec<u8>) = if target.starts_with("/v1/disk/public/resources/download") {
                    let href = if target.contains("sub%2Fb.txt") || target.contains("sub/b.txt") {
                        format!("http://{addr}/cdn/b.txt?token=ephemeral2")
                    } else {
                        format!("http://{addr}/cdn/a.txt?token=ephemeral1")
                    };
                    (
                        "application/json",
                        serde_json::json!({"href": href, "method": "GET", "templated": false})
                            .to_string()
                            .into_bytes(),
                    )
                } else if target.starts_with("/v1/disk/public/resources") {
                    if target.contains("path=%2Fsub") || target.contains("path=/sub") {
                        (
                            "application/json",
                            serde_json::json!({
                                "name": "sub",
                                "type": "dir",
                                "path": "/sub",
                                "_embedded": {
                                    "total": 1,
                                    "items": [
                                        {"name": "b.txt", "type": "file", "path": "/sub/b.txt", "size": 5}
                                    ]
                                }
                            })
                            .to_string()
                            .into_bytes(),
                        )
                    } else {
                        (
                            "application/json",
                            serde_json::json!({
                                "name": "SharedAlbum",
                                "type": "dir",
                                "path": "/",
                                "_embedded": {
                                    "total": 2,
                                    "items": [
                                        {"name": "a.txt", "type": "file", "path": "/a.txt", "size": 4},
                                        {"name": "sub", "type": "dir", "path": "/sub"}
                                    ]
                                }
                            })
                            .to_string()
                            .into_bytes(),
                        )
                    }
                } else if target.starts_with("/cdn/a.txt") {
                    ("application/octet-stream", b"AAAA".to_vec())
                } else if target.starts_with("/cdn/b.txt") {
                    ("application/octet-stream", b"BBBBB".to_vec())
                } else {
                    ("text/plain", b"not found".to_vec())
                };

                let hdr = format!(
                    "HTTP/1.1 200 OK\r\nContent-Type: {content_type}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                    body.len()
                );
                let _ = s.write_all(hdr.as_bytes()).await;
                let _ = s.write_all(&body).await;
            });
        }
    });

    let tmp = tempdir().unwrap();
    let dest_dir = tmp.path().join("SharedAlbum");
    let resolver = HttpResolverClient::with_test_policy(true, Some(base_api.clone()));
    let public_http = PublicHttpDownloadEngine::new()
        .with_allow_private_for_tests(true)
        .with_yandex_api_base_url(base_api);
    let aria2 = Aria2DownloadEngine::new(Arc::new(|| None))
        .with_allow_private_for_tests(true)
        .with_fallback_engine(public_http.clone());
    let engine = CloudPublicDownloadEngine::with_components(resolver, aria2, public_http);

    let job = make_test_job(
        "https://disk.yandex.ru/d/TestFolder123",
        dest_dir.to_str().unwrap(),
        DownloadEngineKind::CloudPublic,
    );
    assert_eq!(engine.kind(), DownloadEngineKind::CloudPublic);
    assert!(engine.supports_pause(&job));

    let outcome = engine
        .execute(&job, JobControl::default(), Arc::new(|_| {}))
        .await;
    assert_eq!(outcome, DownloadExecutionOutcome::Completed);

    // Ensure temporary tokenized URLs were never persisted on the job.
    assert!(job.transient_source_url.is_none());
    assert_eq!(
        job.persisted.source_path,
        "https://disk.yandex.ru/d/TestFolder123"
    );

    assert_eq!(std::fs::read(dest_dir.join("a.txt")).unwrap(), b"AAAA");
    assert_eq!(
        std::fs::read(dest_dir.join("sub").join("b.txt")).unwrap(),
        b"BBBBB"
    );
}
