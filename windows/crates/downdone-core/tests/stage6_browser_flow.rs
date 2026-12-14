use downdone_core::downloads::engine::{
    DownloadEngine, DownloadExecutionOutcome, JobControl, ProgressSink,
};
use downdone_core::http::*;
use downdone_core::models::download_job::*;
use std::net::SocketAddr;
use std::sync::Arc;
use std::time::{Duration, Instant};
use tempfile::tempdir;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};

const CONFIRMATION_HTML: &str = r#"<html><body>
<form action="https://example.test/download" method="get">
  <input type="hidden" name="confirm" value="t">
  <input type="hidden" name="uuid" value="u-1">
</form>
</body></html>"#;

const FAKE_HTML: &[u8] = b"<!DOCTYPE html><html>login</html>";
const ZIP_ARCHIVE: &[u8] = b"PK\x03\x04mockzip";

#[test]
fn browser_download_deduplicator_accepts_once_then_debounces() {
    let url = "https://example.test/file.bin";
    let other = "https://example.test/other.bin";
    let mut deduplicator = BrowserDownloadDeduplicator::new(Duration::from_secs(2));

    let t0 = Instant::now();
    assert_eq!(
        deduplicator.should_accept_at(url, "file.bin", t0),
        BrowserDownloadDedupDecision::Accept,
        "first trigger must be accepted"
    );
    assert_eq!(
        deduplicator.should_accept_at(url, "file.bin", t0 + Duration::from_millis(500)),
        BrowserDownloadDedupDecision::DuplicateIgnored,
        "duplicate within the debounce window must be ignored"
    );
    assert_eq!(
        deduplicator.should_accept_at(other, "other.bin", t0 + Duration::from_millis(600)),
        BrowserDownloadDedupDecision::BusyWithOtherDownload,
        "a different file while the first is active must be reported as busy"
    );

    let t1 = t0 + Duration::from_secs(1);
    deduplicator.mark_released_at(url, "file.bin", t1);
    assert_eq!(
        deduplicator.should_accept_at(url, "file.bin", t1 + Duration::from_millis(2_500)),
        BrowserDownloadDedupDecision::Accept,
        "the same trigger must be accepted after release and the debounce window"
    );
}

#[test]
fn sanitize_browser_source_path_strips_signed_tokens() {
    let signed = "https://cdn.example.test/a.bin?token=secret&X-Amz-Signature=deadbeef";
    let sanitized = sanitize_browser_source_path(None, signed, false);
    assert_eq!(sanitized, "https://cdn.example.test/a.bin");
    assert!(!sanitized.contains("token=secret"));
    assert!(!sanitized.contains("X-Amz-Signature"));

    let page = "https://example.test/share/page";
    let preserved = sanitize_browser_source_path(Some(page), signed, false);
    assert_eq!(preserved, page, "a clean source page must be preserved");

    let dropbox = "https://www.dropbox.com/scl/fi/x/y?rlkey=dropbox-key&dl=1&token=secret";
    let sanitized_dropbox = sanitize_browser_source_path(Some(dropbox), signed, false);
    assert_eq!(
        sanitized_dropbox,
        "https://www.dropbox.com/scl/fi/x/y?rlkey=dropbox-key"
    );
    assert!(sanitized_dropbox.contains("rlkey=dropbox-key"));
    assert!(!sanitized_dropbox.contains("token=secret"));
    assert!(!sanitized_dropbox.contains("dl=1"));
}

async fn read_http_request(socket: &mut TcpStream) -> String {
    let mut buffer = Vec::new();
    let mut chunk = [0u8; 1024];
    loop {
        let read = match socket.read(&mut chunk).await {
            Ok(0) | Err(_) => break,
            Ok(n) => n,
        };
        buffer.extend_from_slice(&chunk[..read]);
        if buffer.windows(4).any(|window| window == &b"\r\n\r\n"[..])
            || buffer.len() >= 16_384
        {
            break;
        }
    }
    String::from_utf8_lossy(&buffer).into_owned()
}

async fn write_http_response(
    socket: &mut TcpStream,
    status: &str,
    headers: &[(&str, &str)],
    body: &[u8],
    with_body: bool,
) {
    let mut response = format!(
        "HTTP/1.1 {status}\r\nContent-Length: {}\r\nConnection: close\r\n",
        body.len()
    );
    for (name, value) in headers {
        response.push_str(name);
        response.push_str(": ");
        response.push_str(value);
        response.push_str("\r\n");
    }
    response.push_str("\r\n");

    let mut payload = response.into_bytes();
    if with_body {
        payload.extend_from_slice(body);
    }
    let _ = socket.write_all(&payload).await;
    let _ = socket.flush().await;
    let _ = socket.shutdown().await;
}

async fn start_mock_server() -> SocketAddr {
    let listener = TcpListener::bind("127.0.0.1:0")
        .await
        .expect("bind synthetic mock server");
    let addr = listener.local_addr().expect("mock server address");

    tokio::spawn(async move {
        loop {
            let Ok((mut socket, _)) = listener.accept().await else {
                break;
            };
            tokio::spawn(async move {
                let request = read_http_request(&mut socket).await;
                let request_line = request.lines().next().unwrap_or_default();
                let mut parts = request_line.split_whitespace();
                let method = parts.next().unwrap_or("GET");
                let target = parts.next().unwrap_or("/");
                let path = target.split('?').next().unwrap_or(target);
                let with_body = !method.eq_ignore_ascii_case("HEAD");

                match path {
                    "/confirm" => {
                        write_http_response(
                            &mut socket,
                            "200 OK",
                            &[("Content-Type", "text/html; charset=utf-8")],
                            CONFIRMATION_HTML.as_bytes(),
                            with_body,
                        )
                        .await;
                    }
                    "/redirect-zip" => {
                        write_http_response(
                            &mut socket,
                            "302 Found",
                            &[("Location", "/folder.zip")],
                            b"",
                            with_body,
                        )
                        .await;
                    }
                    "/folder.zip" => {
                        write_http_response(
                            &mut socket,
                            "200 OK",
                            &[
                                ("Content-Type", "application/zip"),
                                (
                                    "Content-Disposition",
                                    "attachment; filename=\"folder.zip\"",
                                ),
                            ],
                            ZIP_ARCHIVE,
                            with_body,
                        )
                        .await;
                    }
                    "/fake-html" => {
                        write_http_response(
                            &mut socket,
                            "200 OK",
                            &[("Content-Type", "application/octet-stream")],
                            FAKE_HTML,
                            with_body,
                        )
                        .await;
                    }
                    _ => {
                        write_http_response(
                            &mut socket,
                            "404 Not Found",
                            &[("Content-Type", "text/plain")],
                            b"not found",
                            with_body,
                        )
                        .await;
                    }
                }
            });
        }
    });

    addr
}

#[tokio::test]
async fn confirmation_html_resolves_as_browser_required() {
    let addr = start_mock_server().await;
    let resolver = HttpResolverClient::with_test_policy(true, None);
    let confirm_url = format!("http://{addr}/confirm");

    let resolved = resolver
        .resolve_link(&confirm_url)
        .await
        .expect("confirmation page must resolve");
    assert!(
        matches!(&resolved.kind, ResolvedLinkKind::HtmlPage { .. }),
        "expected HtmlPage, got {:?}",
        resolved.kind
    );

    match classify_resolved_link(&resolved, true) {
        CloudLinkDisposition::BrowserRequired {
            reason, page_url, ..
        } => {
            assert_eq!(reason, CloudBrowserRequiredReason::HtmlInsteadOfFile);
            assert_eq!(page_url, confirm_url);
        }
        other => panic!("expected BrowserRequired, got {other:?}"),
    }
}

#[tokio::test]
async fn zip_redirect_resolves_as_direct_http() {
    let addr = start_mock_server().await;
    let resolver = HttpResolverClient::with_test_policy(true, None);
    let redirect_url = format!("http://{addr}/redirect-zip");

    let resolved = resolver
        .resolve_link(&redirect_url)
        .await
        .expect("redirect to folder archive must resolve");
    assert_eq!(resolved.kind, ResolvedLinkKind::DirectHttp);
    assert_eq!(resolved.file_name, "folder.zip");
    let expected_direct = format!("http://{addr}/folder.zip");
    assert_eq!(resolved.direct_url.as_deref(), Some(expected_direct.as_str()));
    assert_eq!(
        classify_resolved_link(&resolved, true),
        CloudLinkDisposition::DirectFile
    );
}

#[tokio::test]
async fn public_http_engine_rejects_html_disguised_as_archive() {
    let addr = start_mock_server().await;
    let tmp = tempdir().expect("temp dir");
    let dest = tmp.path().join("archive.zip");
    let url = format!("http://{addr}/fake-html");

    let job = DownloadJob::new_http(
        url,
        "archive.zip",
        dest.to_string_lossy().to_string(),
        None,
    );
    let engine = PublicHttpDownloadEngine::new().with_allow_private_for_tests(true);
    let sink: ProgressSink = Arc::new(|_| {});
    let outcome = engine.execute(&job, JobControl::default(), sink).await;

    assert!(
        matches!(&outcome, DownloadExecutionOutcome::Failed(_)),
        "expected Failed for HTML disguised as a ZIP file, got {outcome:?}"
    );
    assert!(
        !dest.exists(),
        "archive.zip must not be published when the response is an HTML page"
    );
}
