use base64::Engine;
use downdone_core::downloads::engine::{
    DownloadEngine, DownloadExecutionOutcome, JobControl, ProgressSink,
};
use downdone_core::http::aria2_engine::Aria2DownloadEngine;
use downdone_core::http::aria2_rpc::{build_aria2_args, Aria2RpcClient, Aria2Status};
use downdone_core::http::cloud_public_engine::CloudPublicDownloadEngine;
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
use sha2::{Digest, Sha256};
use std::net::IpAddr;
use std::sync::atomic::{AtomicUsize, Ordering};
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
    let observed_ranges = Arc::new(Mutex::new(Vec::<String>::new()));
    let observed_ranges_srv = Arc::clone(&observed_ranges);

    let server = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let server_addr = server.local_addr().unwrap();
    tokio::spawn(async move {
        while let Ok((mut s, _)) = server.accept().await {
            let data = payload_clone.clone();
            let ranges_log = Arc::clone(&observed_ranges_srv);
            tokio::spawn(async move {
                let req = read_http_request(&mut s).await;
                let range_header = header_value(&req, "range");
                if let Some(ref rh) = range_header {
                    ranges_log.lock().unwrap().push(rh.clone());
                }
                let range_start = range_header
                    .as_deref()
                    .and_then(|v| v.to_ascii_lowercase().strip_prefix("bytes=").map(str::to_string))
                    .and_then(|v| v.split('-').next().and_then(|n| n.parse::<usize>().ok()));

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
    let part = PublicHttpDownloadEngine::partial_file_path(&dest);
    let sidecar = PublicHttpDownloadEngine::partial_sidecar_path(&part);
    let url = format!("http://{server_addr}/resumed.bin");
    let identity = PublicHttpDownloadEngine::partial_identity(&url, "", None, None, None);

    // Pre-seed the first 300 bytes + matching source identity sidecar to verify Range resume!
    std::fs::write(&part, &payload[..300]).unwrap();
    std::fs::write(
        &sidecar,
        serde_json::json!({ "identity": identity }).to_string(),
    )
    .unwrap();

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
    assert_eq!(
        observed_ranges.lock().unwrap().as_slice(),
        &["bytes=300-".to_string()]
    );
    assert!(!part.exists(), ".downdone-part should be moved into place");
    assert!(!sidecar.exists(), "sidecar should be cleaned on finalize");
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

// ============================================================================
// 6. Integrity, Partial Sidecar, Checksum, EOF & Aria2 Verification Tests
// ============================================================================

async fn read_http_request(s: &mut TcpStream) -> String {
    let mut buf = Vec::with_capacity(2048);
    let mut tmp = [0u8; 1024];
    loop {
        match s.read(&mut tmp).await {
            Ok(0) | Err(_) => break,
            Ok(n) => {
                buf.extend_from_slice(&tmp[..n]);
                if buf.windows(4).any(|w| w == b"\r\n\r\n") || buf.len() >= 16_384 {
                    break;
                }
            }
        }
    }
    String::from_utf8_lossy(&buf).into_owned()
}

fn header_value(req: &str, header_name: &str) -> Option<String> {
    let prefix = format!("{}:", header_name.to_ascii_lowercase());
    req.lines().find_map(|line| {
        let lower = line.to_ascii_lowercase();
        if lower.starts_with(&prefix) {
            Some(line[prefix.len()..].trim().to_string())
        } else {
            None
        }
    })
}

fn sha256_hex(data: &[u8]) -> String {
    let digest = Sha256::digest(data);
    let mut out = String::with_capacity(digest.len() * 2);
    for b in digest {
        out.push_str(&format!("{b:02x}"));
    }
    out
}

fn make_zip_with_comment(comment: &[u8]) -> Vec<u8> {
    let mut out = b"PK\x03\x04minimal-zip-body".to_vec();
    let comment_len = u16::try_from(comment.len()).unwrap();
    out.extend_from_slice(&[0x50, 0x4B, 0x05, 0x06]);
    out.extend_from_slice(&[0u8; 16]);
    out.extend_from_slice(&comment_len.to_le_bytes());
    out.extend_from_slice(comment);
    out
}

#[tokio::test]
async fn public_http_engine_isolates_partial_across_sources_and_missing_sidecar() {
    let payload: Vec<u8> = (0..1024u32).map(|i| ((i * 7 + 3) % 251) as u8).collect();
    let payload_clone = payload.clone();
    let observed_ranges = Arc::new(Mutex::new(Vec::<String>::new()));
    let observed_ranges_srv = Arc::clone(&observed_ranges);

    let server = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = server.local_addr().unwrap();
    tokio::spawn(async move {
        while let Ok((mut s, _)) = server.accept().await {
            let data = payload_clone.clone();
            let ranges_log = Arc::clone(&observed_ranges_srv);
            tokio::spawn(async move {
                let req = read_http_request(&mut s).await;
                if let Some(rh) = header_value(&req, "range") {
                    ranges_log.lock().unwrap().push(rh);
                }
                let hdr = format!(
                    "HTTP/1.1 200 OK\r\nAccept-Ranges: bytes\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                    data.len()
                );
                let _ = s.write_all(hdr.as_bytes()).await;
                let _ = s.write_all(&data).await;
            });
        }
    });

    let engine = PublicHttpDownloadEngine::new().with_allow_private_for_tests(true);
    let tmp = tempdir().unwrap();

    // Case A: Pre-seeded partial belongs to a different source link -> must NOT splice via Range.
    let dest_a = tmp.path().join("crosslink.bin");
    let part_a = PublicHttpDownloadEngine::partial_file_path(&dest_a);
    let sidecar_a = PublicHttpDownloadEngine::partial_sidecar_path(&part_a);
    let wrong_identity = PublicHttpDownloadEngine::partial_identity(
        "https://example.com/other-source.bin",
        "",
        None,
        None,
        None,
    );
    std::fs::write(&part_a, vec![0xAAu8; 400]).unwrap();
    std::fs::write(
        &sidecar_a,
        serde_json::json!({ "identity": wrong_identity }).to_string(),
    )
    .unwrap();

    let link_b = format!("http://{addr}/link-b.bin");
    let job_a = make_test_job(&link_b, dest_a.to_str().unwrap(), DownloadEngineKind::PublicHttp);
    let outcome_a = engine
        .execute(&job_a, JobControl::default(), Arc::new(|_| {}))
        .await;
    assert_eq!(outcome_a, DownloadExecutionOutcome::Completed);
    assert!(
        observed_ranges.lock().unwrap().is_empty(),
        "cross-link partial must be wiped rather than resumed with Range"
    );
    assert_eq!(std::fs::read(&dest_a).unwrap(), payload);
    assert!(!part_a.exists());
    assert!(!sidecar_a.exists());

    // Case B: Orphaned .downdone-part without .json sidecar -> must restart cleanly from byte 0.
    let dest_b = tmp.path().join("nosidecar.bin");
    let part_b = PublicHttpDownloadEngine::partial_file_path(&dest_b);
    let sidecar_b = PublicHttpDownloadEngine::partial_sidecar_path(&part_b);
    std::fs::write(&part_b, vec![0xBBu8; 300]).unwrap();
    assert!(!sidecar_b.exists());

    let job_b = make_test_job(&link_b, dest_b.to_str().unwrap(), DownloadEngineKind::PublicHttp);
    let outcome_b = engine
        .execute(&job_b, JobControl::default(), Arc::new(|_| {}))
        .await;
    assert_eq!(outcome_b, DownloadExecutionOutcome::Completed);
    assert!(
        observed_ranges.lock().unwrap().is_empty(),
        "partial without sidecar must not send Range"
    );
    assert_eq!(std::fs::read(&dest_b).unwrap(), payload);
    assert!(!part_b.exists());
    assert!(!sidecar_b.exists());
}

#[tokio::test]
async fn public_http_engine_sends_if_range_handles_200_reset_and_ignores_weak_etag() {
    let payload: Vec<u8> = (0..1024u32).map(|i| (i % 199) as u8).collect();
    let payload_clone = payload.clone();
    let recorded_if_ranges = Arc::new(Mutex::new(Vec::<Option<String>>::new()));
    let recorded_clone = Arc::clone(&recorded_if_ranges);

    let server = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = server.local_addr().unwrap();
    tokio::spawn(async move {
        while let Ok((mut s, _)) = server.accept().await {
            let data = payload_clone.clone();
            let log = Arc::clone(&recorded_clone);
            tokio::spawn(async move {
                let req = read_http_request(&mut s).await;
                let range_hdr = header_value(&req, "range");
                let if_range_hdr = header_value(&req, "if-range");
                log.lock().unwrap().push(if_range_hdr.clone());

                let start = range_hdr
                    .as_deref()
                    .and_then(|v| v.to_ascii_lowercase().strip_prefix("bytes=").map(str::to_string))
                    .and_then(|v| v.split('-').next().and_then(|n| n.parse::<usize>().ok()));

                if let (Some(off), Some(ir)) = (start, if_range_hdr) {
                    if ir == "\"fresh-v2\"" {
                        let slice = &data[off..];
                        let hdr = format!(
                            "HTTP/1.1 206 Partial Content\r\nETag: \"fresh-v2\"\r\nContent-Range: bytes {off}-{}/{}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                            data.len() - 1,
                            data.len(),
                            slice.len()
                        );
                        let _ = s.write_all(hdr.as_bytes()).await;
                        let _ = s.write_all(slice).await;
                        return;
                    }
                }

                // Stale If-Range triggers 200 OK full reset from byte 0.
                let hdr = format!(
                    "HTTP/1.1 200 OK\r\nETag: \"fresh-v2\"\r\nAccept-Ranges: bytes\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                    data.len()
                );
                let _ = s.write_all(hdr.as_bytes()).await;
                let _ = s.write_all(&data).await;
            });
        }
    });

    let engine = PublicHttpDownloadEngine::new().with_allow_private_for_tests(true);
    let url = format!("http://{addr}/validated.bin");
    let identity = PublicHttpDownloadEngine::partial_identity(&url, "", None, None, None);
    let tmp = tempdir().unwrap();

    // 1. Stale strong ETag -> sends If-Range: "stale-v1", server replies 200 OK -> wipes garbage partial cleanly.
    let dest1 = tmp.path().join("stale-etag.bin");
    let part1 = PublicHttpDownloadEngine::partial_file_path(&dest1);
    let sidecar1 = PublicHttpDownloadEngine::partial_sidecar_path(&part1);
    std::fs::write(&part1, vec![0xEEu8; 350]).unwrap();
    std::fs::write(
        &sidecar1,
        serde_json::json!({ "identity": identity, "etag": "\"stale-v1\"" }).to_string(),
    )
    .unwrap();
    let job1 = make_test_job(&url, dest1.to_str().unwrap(), DownloadEngineKind::PublicHttp);
    assert_eq!(
        engine.execute(&job1, JobControl::default(), Arc::new(|_| {})).await,
        DownloadExecutionOutcome::Completed
    );
    assert_eq!(std::fs::read(&dest1).unwrap(), payload);

    // 2. Matching strong ETag -> sends If-Range: "fresh-v2", server replies 206 Partial Content.
    let dest2 = tmp.path().join("fresh-etag.bin");
    let part2 = PublicHttpDownloadEngine::partial_file_path(&dest2);
    let sidecar2 = PublicHttpDownloadEngine::partial_sidecar_path(&part2);
    std::fs::write(&part2, &payload[..350]).unwrap();
    std::fs::write(
        &sidecar2,
        serde_json::json!({ "identity": identity, "etag": "\"fresh-v2\"" }).to_string(),
    )
    .unwrap();
    let job2 = make_test_job(&url, dest2.to_str().unwrap(), DownloadEngineKind::PublicHttp);
    assert_eq!(
        engine.execute(&job2, JobControl::default(), Arc::new(|_| {})).await,
        DownloadExecutionOutcome::Completed
    );
    assert_eq!(std::fs::read(&dest2).unwrap(), payload);

    // 3. Weak ETag + Last-Modified -> must NOT send weak ETag, falls back to Last-Modified.
    let dest3 = tmp.path().join("weak-etag.bin");
    let part3 = PublicHttpDownloadEngine::partial_file_path(&dest3);
    let sidecar3 = PublicHttpDownloadEngine::partial_sidecar_path(&part3);
    let lm = "Wed, 21 Oct 2015 07:28:00 GMT";
    std::fs::write(&part3, vec![0x11u8; 200]).unwrap();
    std::fs::write(
        &sidecar3,
        serde_json::json!({
            "identity": identity,
            "etag": "W/\"weak-1\"",
            "lastModified": lm
        })
        .to_string(),
    )
    .unwrap();
    let job3 = make_test_job(&url, dest3.to_str().unwrap(), DownloadEngineKind::PublicHttp);
    assert_eq!(
        engine.execute(&job3, JobControl::default(), Arc::new(|_| {})).await,
        DownloadExecutionOutcome::Completed
    );
    assert_eq!(std::fs::read(&dest3).unwrap(), payload);

    let captured = recorded_if_ranges.lock().unwrap();
    assert_eq!(
        captured.as_slice(),
        &[
            Some("\"stale-v1\"".to_string()),
            Some("\"fresh-v2\"".to_string()),
            Some(lm.to_string()),
        ]
    );
}

#[tokio::test]
async fn public_http_engine_enforces_checksum_and_refuses_blind_size_only_skip() {
    let authentic = b"authentic-verified-file-contents-1234567890".to_vec();
    let valid_sha256 = sha256_hex(&authentic);
    let serve_corrupt = Arc::new(std::sync::atomic::AtomicBool::new(false));
    let serve_corrupt_srv = Arc::clone(&serve_corrupt);
    let hits = Arc::new(AtomicUsize::new(0));
    let hits_srv = Arc::clone(&hits);
    let data_srv = authentic.clone();

    let server = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = server.local_addr().unwrap();
    tokio::spawn(async move {
        while let Ok((mut s, _)) = server.accept().await {
            let valid = data_srv.clone();
            let corrupt_flag = Arc::clone(&serve_corrupt_srv);
            let counter = Arc::clone(&hits_srv);
            tokio::spawn(async move {
                let _req = read_http_request(&mut s).await;
                counter.fetch_add(1, Ordering::SeqCst);
                let body = if corrupt_flag.load(Ordering::SeqCst) {
                    vec![b'Z'; valid.len()]
                } else {
                    valid
                };
                let hdr = format!(
                    "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                    body.len()
                );
                let _ = s.write_all(hdr.as_bytes()).await;
                let _ = s.write_all(&body).await;
            });
        }
    });

    let engine = PublicHttpDownloadEngine::new().with_allow_private_for_tests(true);
    let url = format!("http://{addr}/asset.bin");
    let tmp = tempdir().unwrap();
    let dest = tmp.path().join("asset.bin");
    let garbage = vec![b'X'; authentic.len()];

    // 1. Existing file with matching size & !allow_overwrite -> must fail conflict, 0 HTTP hits.
    std::fs::write(&dest, &garbage).unwrap();
    let mut job_no_overwrite = make_test_job(&url, dest.to_str().unwrap(), DownloadEngineKind::PublicHttp);
    job_no_overwrite.persisted.allow_overwrite = false;
    job_no_overwrite.persisted.expected_size = Some(authentic.len() as i64);
    job_no_overwrite
        .persisted
        .metadata
        .insert("sha256".into(), valid_sha256.clone());
    assert!(matches!(
        engine.execute(&job_no_overwrite, JobControl::default(), Arc::new(|_| {})).await,
        DownloadExecutionOutcome::Failed(_)
    ));
    assert_eq!(hits.load(Ordering::SeqCst), 0);
    assert_eq!(std::fs::read(&dest).unwrap(), garbage);

    // 2. Existing file with matching size & allow_overwrite = true WITHOUT checksum -> must NOT blindly skip!
    let mut job_overwrite_no_hash = make_test_job(&url, dest.to_str().unwrap(), DownloadEngineKind::PublicHttp);
    job_overwrite_no_hash.persisted.allow_overwrite = true;
    job_overwrite_no_hash.persisted.expected_size = Some(authentic.len() as i64);
    assert_eq!(
        engine
            .execute(&job_overwrite_no_hash, JobControl::default(), Arc::new(|_| {}))
            .await,
        DownloadExecutionOutcome::Completed
    );
    assert_eq!(hits.load(Ordering::SeqCst), 1);
    assert_eq!(std::fs::read(&dest).unwrap(), authentic);

    // 3. Existing file corrupted again, same size, allow_overwrite = true WITH sha256 -> re-downloads!
    std::fs::write(&dest, &garbage).unwrap();
    let mut job_with_hash = make_test_job(&url, dest.to_str().unwrap(), DownloadEngineKind::PublicHttp);
    job_with_hash.persisted.allow_overwrite = true;
    job_with_hash.persisted.expected_size = Some(authentic.len() as i64);
    job_with_hash
        .persisted
        .metadata
        .insert("sha256".into(), valid_sha256.clone());
    assert_eq!(
        engine.execute(&job_with_hash, JobControl::default(), Arc::new(|_| {})).await,
        DownloadExecutionOutcome::Completed
    );
    assert_eq!(hits.load(Ordering::SeqCst), 2);
    assert_eq!(std::fs::read(&dest).unwrap(), authentic);

    // 4. Existing file has valid sha256 & allow_overwrite = true -> skips cleanly with 0 extra HTTP hits!
    assert_eq!(
        engine.execute(&job_with_hash, JobControl::default(), Arc::new(|_| {})).await,
        DownloadExecutionOutcome::Completed
    );
    assert_eq!(hits.load(Ordering::SeqCst), 2);

    // 5. partial_size == expected_size with matching sidecar:
    //    - Corrupt partial fails SHA-256 and re-downloads cleanly.
    //    - Valid partial finalizes directly without HTTP hits.
    std::fs::remove_file(&dest).unwrap();
    let part = PublicHttpDownloadEngine::partial_file_path(&dest);
    let sidecar = PublicHttpDownloadEngine::partial_sidecar_path(&part);
    let hash_identity = PublicHttpDownloadEngine::partial_identity(
        &url,
        "",
        Some(authentic.len() as u64),
        Some(&valid_sha256),
        None,
    );
    std::fs::write(&part, &garbage).unwrap();
    std::fs::write(
        &sidecar,
        serde_json::json!({ "identity": hash_identity }).to_string(),
    )
    .unwrap();
    assert_eq!(
        engine.execute(&job_with_hash, JobControl::default(), Arc::new(|_| {})).await,
        DownloadExecutionOutcome::Completed
    );
    assert_eq!(hits.load(Ordering::SeqCst), 3);
    assert_eq!(std::fs::read(&dest).unwrap(), authentic);

    std::fs::remove_file(&dest).unwrap();
    std::fs::write(&part, &authentic).unwrap();
    std::fs::write(
        &sidecar,
        serde_json::json!({ "identity": hash_identity }).to_string(),
    )
    .unwrap();
    assert_eq!(
        engine.execute(&job_with_hash, JobControl::default(), Arc::new(|_| {})).await,
        DownloadExecutionOutcome::Completed
    );
    assert_eq!(hits.load(Ordering::SeqCst), 3);
    assert_eq!(std::fs::read(&dest).unwrap(), authentic);
    assert!(!part.exists());
    assert!(!sidecar.exists());

    // 6. Server delivers wrong bytes for declared SHA-256 -> deletes partial & sidecar and fails!
    std::fs::remove_file(&dest).unwrap();
    serve_corrupt.store(true, Ordering::SeqCst);
    let outcome = engine
        .execute(&job_with_hash, JobControl::default(), Arc::new(|_| {}))
        .await;
    match outcome {
        DownloadExecutionOutcome::Failed(msg) => assert!(msg.contains("SHA-256"), "got: {msg}"),
        other => panic!("expected Failed on checksum mismatch, got {other:?}"),
    }
    assert!(!dest.exists());
    assert!(!part.exists());
    assert!(!sidecar.exists());

    // 7. MD5-only verification: rejects corrupt bytes & accepts authentic bytes + verified skip.
    let valid_md5 = "490b91a979c9760b5816c03e32606962".to_string();
    let mut job_with_md5 = make_test_job(&url, dest.to_str().unwrap(), DownloadEngineKind::PublicHttp);
    job_with_md5.persisted.allow_overwrite = true;
    job_with_md5.persisted.expected_size = Some(authentic.len() as i64);
    job_with_md5
        .persisted
        .metadata
        .insert("md5".into(), valid_md5.clone());

    let md5_fail = engine
        .execute(&job_with_md5, JobControl::default(), Arc::new(|_| {}))
        .await;
    match md5_fail {
        DownloadExecutionOutcome::Failed(msg) => assert!(msg.contains("MD5"), "got: {msg}"),
        other => panic!("expected Failed on MD5 mismatch, got {other:?}"),
    }
    assert!(!dest.exists());
    assert!(!part.exists());
    assert!(!sidecar.exists());

    serve_corrupt.store(false, Ordering::SeqCst);
    let hits_before_md5 = hits.load(Ordering::SeqCst);
    assert_eq!(
        engine.execute(&job_with_md5, JobControl::default(), Arc::new(|_| {})).await,
        DownloadExecutionOutcome::Completed
    );
    assert_eq!(hits.load(Ordering::SeqCst), hits_before_md5 + 1);
    assert_eq!(std::fs::read(&dest).unwrap(), authentic);

    // Re-running with valid MD5 on existing file skips cleanly with 0 extra HTTP hits.
    assert_eq!(
        engine.execute(&job_with_md5, JobControl::default(), Arc::new(|_| {})).await,
        DownloadExecutionOutcome::Completed
    );
    assert_eq!(hits.load(Ordering::SeqCst), hits_before_md5 + 1);
}

#[tokio::test]
async fn yandex_public_api_decodes_hashes_validates_folder_items_and_refreshes_expired_single_link() {
    let a_bytes = b"verified-folder-item-A!".to_vec();
    let a_sha256 = sha256_hex(&a_bytes);
    let nohash_bytes = b"no-hash-ok".to_vec();
    let single_bytes = b"single-yandex-file-payload-ok".to_vec();
    let single_sha256 = sha256_hex(&single_bytes);

    let a_hits = Arc::new(AtomicUsize::new(0));
    let nohash_hits = Arc::new(AtomicUsize::new(0));
    let cdn_single_calls = Arc::new(AtomicUsize::new(0));
    let dl_api_calls = Arc::new(AtomicUsize::new(0));

    let a_hits_srv = Arc::clone(&a_hits);
    let nohash_hits_srv = Arc::clone(&nohash_hits);
    let cdn_single_srv = Arc::clone(&cdn_single_calls);
    let dl_api_srv = Arc::clone(&dl_api_calls);

    let a_sha_srv = a_sha256.to_ascii_uppercase();
    let single_sha_srv = single_sha256.to_ascii_uppercase();
    let a_data_srv = a_bytes.clone();
    let nohash_data_srv = nohash_bytes.clone();
    let single_data_srv = single_bytes.clone();

    let server = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = server.local_addr().unwrap();
    let base_api = format!("http://{addr}/v1/disk/public/resources");

    tokio::spawn(async move {
        while let Ok((mut s, _)) = server.accept().await {
            let a_hits_c = Arc::clone(&a_hits_srv);
            let nohash_hits_c = Arc::clone(&nohash_hits_srv);
            let cdn_single_c = Arc::clone(&cdn_single_srv);
            let dl_api_c = Arc::clone(&dl_api_srv);
            let a_sha_c = a_sha_srv.clone();
            let single_sha_c = single_sha_srv.clone();
            let a_data = a_data_srv.clone();
            let nohash_data = nohash_data_srv.clone();
            let single_data = single_data_srv.clone();

            tokio::spawn(async move {
                let req = read_http_request(&mut s).await;
                let target = req
                    .lines()
                    .next()
                    .and_then(|l| l.split_whitespace().nth(1))
                    .unwrap_or("/");

                let (status_line, content_type, body): (&str, &str, Vec<u8>) =
                    if target.starts_with("/v1/disk/public/resources/download") {
                        dl_api_c.fetch_add(1, Ordering::SeqCst);
                        let href = if target.contains("SingleHash99") {
                            let seq = dl_api_c.load(Ordering::SeqCst);
                            format!("http://{addr}/cdn/single?gen={seq}")
                        } else if target.contains("nohash.bin") {
                            format!("http://{addr}/cdn/nohash.bin")
                        } else {
                            format!("http://{addr}/cdn/a.bin")
                        };
                        (
                            "200 OK",
                            "application/json",
                            serde_json::json!({"href": href, "method": "GET", "templated": false})
                                .to_string()
                                .into_bytes(),
                        )
                    } else if target.starts_with("/v1/disk/public/resources") {
                        if target.contains("SingleHash99") {
                            (
                                "200 OK",
                                "application/json",
                                serde_json::json!({
                                    "name": "single.bin",
                                    "type": "file",
                                    "path": "/",
                                    "size": single_data.len(),
                                    "sha256": format!("  {single_sha_c} "),
                                    "md5": " 6C2F5DC65FD97920625AA4A0CA3CC190 "
                                })
                                .to_string()
                                .into_bytes(),
                            )
                        } else {
                            (
                                "200 OK",
                                "application/json",
                                serde_json::json!({
                                    "name": "HashFolder",
                                    "type": "dir",
                                    "path": "/",
                                    "_embedded": {
                                        "total": 2,
                                        "items": [
                                            {
                                                "name": "a.bin",
                                                "type": "file",
                                                "path": "/a.bin",
                                                "size": a_data.len(),
                                                "sha256": format!(" {a_sha_c} "),
                                                "md5": "42D2B52E5AE92FCBE9655BC78DEC8495"
                                            },
                                            {
                                                "name": "nohash.bin",
                                                "type": "file",
                                                "path": "/nohash.bin",
                                                "size": nohash_data.len()
                                            }
                                        ]
                                    }
                                })
                                .to_string()
                                .into_bytes(),
                            )
                        }
                    } else if target.starts_with("/cdn/a.bin") {
                        a_hits_c.fetch_add(1, Ordering::SeqCst);
                        ("200 OK", "application/octet-stream", a_data)
                    } else if target.starts_with("/cdn/nohash.bin") {
                        nohash_hits_c.fetch_add(1, Ordering::SeqCst);
                        ("200 OK", "application/octet-stream", nohash_data)
                    } else if target.starts_with("/cdn/single") {
                        let n = cdn_single_c.fetch_add(1, Ordering::SeqCst);
                        if n == 0 {
                            ("403 Forbidden", "text/plain", b"expired".to_vec())
                        } else {
                            ("200 OK", "application/octet-stream", single_data)
                        }
                    } else {
                        ("404 Not Found", "text/plain", b"missing".to_vec())
                    };

                let hdr = format!(
                    "HTTP/1.1 {status_line}\r\nContent-Type: {content_type}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                    body.len()
                );
                let _ = s.write_all(hdr.as_bytes()).await;
                let _ = s.write_all(&body).await;
            });
        }
    });

    let resolver = HttpResolverClient::with_test_policy(true, Some(base_api.clone()));
    let folder_link = resolver
        .resolve_link("https://disk.yandex.ru/d/FolderHashes")
        .await
        .unwrap();
    assert_eq!(folder_link.kind, ResolvedLinkKind::YandexPublicFolder);
    let items = folder_link.folder_items.unwrap();
    assert_eq!(items[0].sha256.as_deref(), Some(a_sha256.as_str()));
    assert_eq!(
        items[0].md5.as_deref(),
        Some("42d2b52e5ae92fcbe9655bc78dec8495")
    );
    assert_eq!(items[1].sha256, None);

    let single_link = resolver
        .resolve_link("https://disk.yandex.ru/i/SingleHash99")
        .await
        .unwrap();
    assert_eq!(single_link.kind, ResolvedLinkKind::YandexPublicFile);
    assert_eq!(single_link.sha256.as_deref(), Some(single_sha256.as_str()));
    assert_eq!(
        single_link.md5.as_deref(),
        Some("6c2f5dc65fd97920625aa4a0ca3cc190")
    );

    let public_http = PublicHttpDownloadEngine::new()
        .with_allow_private_for_tests(true)
        .with_yandex_api_base_url(base_api);
    let aria2 = Aria2DownloadEngine::new(Arc::new(|| None))
        .with_allow_private_for_tests(true)
        .with_fallback_engine(public_http.clone());
    let cloud_engine = CloudPublicDownloadEngine::with_components(resolver, aria2, public_http.clone());

    let tmp = tempdir().unwrap();
    let folder_dest = tmp.path().join("HashFolder");
    std::fs::create_dir_all(&folder_dest).unwrap();
    // Same length garbage for a.bin must NOT be skipped; valid nohash.bin skips with allow_overwrite = true.
    std::fs::write(folder_dest.join("a.bin"), vec![b'B'; a_bytes.len()]).unwrap();
    std::fs::write(folder_dest.join("nohash.bin"), &nohash_bytes).unwrap();

    let mut folder_job = make_test_job(
        "https://disk.yandex.ru/d/FolderHashes",
        folder_dest.to_str().unwrap(),
        DownloadEngineKind::CloudPublic,
    );
    folder_job.persisted.allow_overwrite = true;
    assert_eq!(
        cloud_engine
            .execute(&folder_job, JobControl::default(), Arc::new(|_| {}))
            .await,
        DownloadExecutionOutcome::Completed
    );
    assert_eq!(a_hits.load(Ordering::SeqCst), 1);
    assert_eq!(nohash_hits.load(Ordering::SeqCst), 0);
    assert_eq!(std::fs::read(folder_dest.join("a.bin")).unwrap(), a_bytes);

    // Single Yandex file via DownloadJob::new_cloud_public (note new_cloud_public populates
    // public_key + transient_source_url with share URL; PublicHttpDownloadEngine resolves API fresh
    // and refreshes after first 403 expired CDN response while verifying SHA-256).
    let single_dest = tmp.path().join("single.bin");
    let single_job = DownloadJob::new_cloud_public(
        "yandex-disk",
        "Yandex Disk",
        "https://disk.yandex.ru/i/SingleHash99",
        "single.bin",
        single_dest.to_str().unwrap(),
        None,
    );
    assert_eq!(
        public_http
            .execute(&single_job, JobControl::default(), Arc::new(|_| {}))
            .await,
        DownloadExecutionOutcome::Completed
    );
    assert_eq!(std::fs::read(&single_dest).unwrap(), single_bytes);
    assert!(cdn_single_calls.load(Ordering::SeqCst) >= 2);
    assert!(dl_api_calls.load(Ordering::SeqCst) >= 3);

    // Also verify CloudPublicDownloadEngine -> Aria2 fallback -> PublicHttpDownloadEngine on single Yandex link.
    let single_dest2 = tmp.path().join("single-via-cloud.bin");
    let single_job2 = make_test_job(
        "https://disk.yandex.ru/i/SingleHash99",
        single_dest2.to_str().unwrap(),
        DownloadEngineKind::CloudPublic,
    );
    assert_eq!(
        cloud_engine
            .execute(&single_job2, JobControl::default(), Arc::new(|_| {}))
            .await,
        DownloadExecutionOutcome::Completed
    );
    assert_eq!(std::fs::read(&single_dest2).unwrap(), single_bytes);
}

#[tokio::test]
async fn public_http_engine_rejects_premature_eof_bad_content_range_416_and_empty_unknown_size() {
    let payload: Vec<u8> = (0..2048u32).map(|i| (i % 241) as u8).collect();
    let trunc_attempt = Arc::new(AtomicUsize::new(0));
    let trunc_attempt_srv = Arc::clone(&trunc_attempt);
    let payload_srv = payload.clone();

    let server = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = server.local_addr().unwrap();
    tokio::spawn(async move {
        while let Ok((mut s, _)) = server.accept().await {
            let trunc_c = Arc::clone(&trunc_attempt_srv);
            let data = payload_srv.clone();
            tokio::spawn(async move {
                let req = read_http_request(&mut s).await;
                let target = req
                    .lines()
                    .next()
                    .and_then(|l| l.split_whitespace().nth(1))
                    .unwrap_or("/");
                let range_start = header_value(&req, "range")
                    .and_then(|v| v.to_ascii_lowercase().strip_prefix("bytes=").map(str::to_string))
                    .and_then(|v| v.split('-').next().and_then(|n| n.parse::<usize>().ok()));

                if target == "/trunc-then-recover" {
                    let n = trunc_c.fetch_add(1, Ordering::SeqCst);
                    if n == 0 {
                        // Advertise 2048 bytes, cut off stream at 700 bytes.
                        let hdr = format!(
                            "HTTP/1.1 200 OK\r\nAccept-Ranges: bytes\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                            data.len()
                        );
                        let _ = s.write_all(hdr.as_bytes()).await;
                        let _ = s.write_all(&data[..700]).await;
                    } else {
                        let start = range_start.unwrap_or(0);
                        let slice = &data[start..];
                        let hdr = format!(
                            "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes {start}-{}/{}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                            data.len() - 1,
                            data.len(),
                            slice.len()
                        );
                        let _ = s.write_all(hdr.as_bytes()).await;
                        let _ = s.write_all(slice).await;
                    }
                } else if target == "/bad-content-range" {
                    let hdr = "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 0-999/1000\r\nContent-Length: 1000\r\nConnection: close\r\n\r\n";
                    let _ = s.write_all(hdr.as_bytes()).await;
                    let _ = s.write_all(&data[..1000]).await;
                } else if target == "/gone-416" {
                    let _ = s
                        .write_all(b"HTTP/1.1 416 Range Not Satisfiable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
                        .await;
                } else if target == "/chunked-empty" {
                    let _ = s
                        .write_all(b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n0\r\n\r\n")
                        .await;
                } else if target == "/explicit-empty" {
                    let _ = s
                        .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
                        .await;
                }
            });
        }
    });

    let engine = PublicHttpDownloadEngine::new().with_allow_private_for_tests(true);
    let tmp = tempdir().unwrap();

    // 1. Premature EOF caught at Content-Length mismatch -> retries & resumes to completion.
    let dest_trunc = tmp.path().join("trunc.bin");
    let mut job_trunc = make_test_job(
        &format!("http://{addr}/trunc-then-recover"),
        dest_trunc.to_str().unwrap(),
        DownloadEngineKind::PublicHttp,
    );
    job_trunc.persisted.expected_size = Some(payload.len() as i64);
    assert_eq!(
        engine.execute(&job_trunc, JobControl::default(), Arc::new(|_| {})).await,
        DownloadExecutionOutcome::Completed
    );
    assert_eq!(std::fs::read(&dest_trunc).unwrap(), payload);
    assert!(trunc_attempt.load(Ordering::SeqCst) >= 2);

    // 2. Bad Content-Range start offset -> fails cleanly rather than corrupting partial.
    let dest_cr = tmp.path().join("badcr.bin");
    let part_cr = PublicHttpDownloadEngine::partial_file_path(&dest_cr);
    let sidecar_cr = PublicHttpDownloadEngine::partial_sidecar_path(&part_cr);
    let url_cr = format!("http://{addr}/bad-content-range");
    let id_cr = PublicHttpDownloadEngine::partial_identity(&url_cr, "", None, None, None);
    std::fs::write(&part_cr, vec![1u8; 500]).unwrap();
    std::fs::write(&sidecar_cr, serde_json::json!({ "identity": id_cr }).to_string()).unwrap();
    let job_cr = make_test_job(&url_cr, dest_cr.to_str().unwrap(), DownloadEngineKind::PublicHttp);
    assert!(matches!(
        engine.execute(&job_cr, JobControl::default(), Arc::new(|_| {})).await,
        DownloadExecutionOutcome::Failed(_)
    ));
    assert!(!dest_cr.exists());

    // 3. 416 removes both partial and sidecar on failure.
    let dest_416 = tmp.path().join("416.bin");
    let part_416 = PublicHttpDownloadEngine::partial_file_path(&dest_416);
    let sidecar_416 = PublicHttpDownloadEngine::partial_sidecar_path(&part_416);
    let url_416 = format!("http://{addr}/gone-416");
    let id_416 = PublicHttpDownloadEngine::partial_identity(&url_416, "", Some(1024), None, None);
    std::fs::write(&part_416, vec![1u8; 300]).unwrap();
    std::fs::write(&sidecar_416, serde_json::json!({ "identity": id_416 }).to_string()).unwrap();
    let mut job_416 = make_test_job(&url_416, dest_416.to_str().unwrap(), DownloadEngineKind::PublicHttp);
    job_416.persisted.expected_size = Some(1024);
    assert!(matches!(
        engine.execute(&job_416, JobControl::default(), Arc::new(|_| {})).await,
        DownloadExecutionOutcome::Failed(_)
    ));
    assert!(!part_416.exists());
    assert!(!sidecar_416.exists());

    // 4. Unknown-size 0-byte chunked body without Content-Length: 0 fails & cleans sidecar.
    let dest_empty = tmp.path().join("chunked-empty.bin");
    let part_empty = PublicHttpDownloadEngine::partial_file_path(&dest_empty);
    let sidecar_empty = PublicHttpDownloadEngine::partial_sidecar_path(&part_empty);
    let job_empty = make_test_job(
        &format!("http://{addr}/chunked-empty"),
        dest_empty.to_str().unwrap(),
        DownloadEngineKind::PublicHttp,
    );
    assert!(matches!(
        engine.execute(&job_empty, JobControl::default(), Arc::new(|_| {})).await,
        DownloadExecutionOutcome::Failed(_)
    ));
    assert!(!part_empty.exists());
    assert!(!sidecar_empty.exists());
    assert!(!dest_empty.exists());

    // 5. Explicit Content-Length: 0 completes cleanly with empty file.
    let dest_zero = tmp.path().join("explicit-empty.bin");
    let job_zero = make_test_job(
        &format!("http://{addr}/explicit-empty"),
        dest_zero.to_str().unwrap(),
        DownloadEngineKind::PublicHttp,
    );
    assert_eq!(
        engine.execute(&job_zero, JobControl::default(), Arc::new(|_| {})).await,
        DownloadExecutionOutcome::Completed
    );
    assert_eq!(std::fs::read(&dest_zero).unwrap(), b"");
}

#[tokio::test]
async fn aria2_engine_cleans_orphaned_state_enforces_range_loss_and_verifies_zip_eocd() {
    let tmp = tempdir().unwrap();

    // 1. Orphaned `.aria2` control file + sidecar when `dest` is missing -> both removed cleanly.
    let dest_orphan = tmp.path().join("orphan.bin");
    let ctrl_orphan = Aria2DownloadEngine::control_file_path(&dest_orphan);
    let sidecar_orphan = Aria2DownloadEngine::http_sidecar_path(&dest_orphan);
    std::fs::write(&ctrl_orphan, b"stale-control-state").unwrap();
    std::fs::write(&sidecar_orphan, b"{\"identity\":\"old\"}").unwrap();

    let job_orphan = make_test_job(
        "https://example.com/orphan.bin",
        dest_orphan.to_str().unwrap(),
        DownloadEngineKind::Aria2,
    );
    Aria2DownloadEngine::prepare_destination_for_job(&job_orphan, true)
        .await
        .unwrap();
    assert!(!ctrl_orphan.exists(), "orphaned .aria2 must be deleted");
    assert!(sidecar_orphan.is_file(), "fresh sidecar must be created");

    // 2. Existing dest + `.aria2` from a DIFFERENT source -> refuses to mix downloads.
    let dest_mix = tmp.path().join("mix.bin");
    let ctrl_mix = Aria2DownloadEngine::control_file_path(&dest_mix);
    let sidecar_mix = Aria2DownloadEngine::http_sidecar_path(&dest_mix);
    std::fs::write(&dest_mix, b"partial-from-other-link").unwrap();
    std::fs::write(&ctrl_mix, b"ctrl").unwrap();
    std::fs::write(&sidecar_mix, b"{\"identity\":\"other\"}").unwrap();
    let job_mix = make_test_job(
        "https://example.com/mix.bin",
        dest_mix.to_str().unwrap(),
        DownloadEngineKind::Aria2,
    );
    assert!(Aria2DownloadEngine::prepare_destination_for_job(&job_mix, true)
        .await
        .is_err());
    assert!(dest_mix.is_file());
    assert!(ctrl_mix.is_file());

    // 3. Matching state + !accepts_ranges: keeps files if !allow_overwrite; cleans for restart if allow_overwrite.
    let dest_nr = tmp.path().join("nonresumable.bin");
    let ctrl_nr = Aria2DownloadEngine::control_file_path(&dest_nr);
    let sidecar_nr = Aria2DownloadEngine::http_sidecar_path(&dest_nr);
    let mut job_nr = make_test_job(
        "https://example.com/nonresumable.bin",
        dest_nr.to_str().unwrap(),
        DownloadEngineKind::Aria2,
    );
    let id_nr = Aria2DownloadEngine::partial_identity_for_job(&job_nr);
    std::fs::write(&dest_nr, b"partial-bytes").unwrap();
    std::fs::write(&ctrl_nr, b"ctrl").unwrap();
    std::fs::write(&sidecar_nr, serde_json::json!({ "identity": id_nr }).to_string()).unwrap();

    job_nr.persisted.allow_overwrite = false;
    assert!(Aria2DownloadEngine::prepare_destination_for_job(&job_nr, false)
        .await
        .is_err());
    assert!(dest_nr.is_file());
    assert!(ctrl_nr.is_file());

    job_nr.persisted.allow_overwrite = true;
    Aria2DownloadEngine::prepare_destination_for_job(&job_nr, false)
        .await
        .unwrap();
    assert!(!dest_nr.exists(), "overwrite restart must remove partial dest");
    assert!(!ctrl_nr.exists(), "overwrite restart must remove .aria2");

    // 4. verify_download_result: complete status, absent .aria2, unknown-size non-empty & ZIP EOCD.
    let valid_zip = make_zip_with_comment(b"ok-comment");
    let zip_path = tmp.path().join("archive.zip");
    std::fs::write(&zip_path, &valid_zip).unwrap();
    assert!(Aria2DownloadEngine::has_valid_zip_eocd(&zip_path, valid_zip.len() as u64).await);

    let complete_status = Aria2Status {
        gid: "g1".into(),
        status: "complete".into(),
        total_length: None,
        completed_length: valid_zip.len() as u64,
        download_speed: None,
        connections: None,
        error_code: None,
        error_message: None,
    };
    let zip_job = make_test_job(
        "https://example.com/archive.zip",
        zip_path.to_str().unwrap(),
        DownloadEngineKind::Aria2,
    );
    Aria2DownloadEngine::verify_download_result(&zip_job, None, Some(&complete_status), true)
        .await
        .unwrap();

    // Must reject if status is not "complete"
    let active_status = Aria2Status {
        status: "active".into(),
        ..complete_status.clone()
    };
    assert!(Aria2DownloadEngine::verify_download_result(&zip_job, None, Some(&active_status), true)
        .await
        .is_err());

    // Must reject if `.aria2` still survives on disk
    let zip_ctrl = Aria2DownloadEngine::control_file_path(&zip_path);
    std::fs::write(&zip_ctrl, b"leftover").unwrap();
    assert!(Aria2DownloadEngine::verify_download_result(&zip_job, None, Some(&complete_status), true)
        .await
        .is_err());
    std::fs::remove_file(&zip_ctrl).unwrap();

    // Truncated unknown-size ZIP (missing tail of comment / EOCD) MUST be rejected!
    let truncated = &valid_zip[..valid_zip.len() - 5];
    std::fs::write(&zip_path, truncated).unwrap();
    assert!(!Aria2DownloadEngine::has_valid_zip_eocd(&zip_path, truncated.len() as u64).await);
    assert!(Aria2DownloadEngine::verify_download_result(&zip_job, None, Some(&complete_status), true)
        .await
        .is_err());

    // Same truncated check when extension isn't .zip but metadata["folderZip"] == "true"
    let folder_zip_path = tmp.path().join("DropboxFolder");
    std::fs::write(&folder_zip_path, truncated).unwrap();
    let mut folder_zip_job = make_test_job(
        "https://www.dropbox.com/scl/fo/abc/fol",
        folder_zip_path.to_str().unwrap(),
        DownloadEngineKind::CloudPublic,
    );
    folder_zip_job
        .persisted
        .metadata
        .insert("folderZip".into(), "true".into());
    assert!(Aria2DownloadEngine::verify_download_result(
        &folder_zip_job,
        None,
        Some(&complete_status),
        true
    )
    .await
    .is_err());

    // Empty unknown-size file is rejected
    let empty_path = tmp.path().join("empty.bin");
    std::fs::write(&empty_path, b"").unwrap();
    let empty_job = make_test_job(
        "https://example.com/empty.bin",
        empty_path.to_str().unwrap(),
        DownloadEngineKind::Aria2,
    );
    assert!(Aria2DownloadEngine::verify_download_result(
        &empty_job,
        None,
        Some(&Aria2Status {
            completed_length: 0,
            ..complete_status
        }),
        true
    )
    .await
    .is_err());
}
