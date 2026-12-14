use downdone_core::downloads::engine::{
    DownloadEngine, DownloadExecutionOutcome, JobControl, ProgressSink,
};
use downdone_core::http::link_replacement::{
    sanitize_identity_url, Aria2ControlStateSummary, DownloadIdentityEvidence,
    DownloadLinkReplacementVerifier, LinkReplacementVerificationOutcome, LocalPartialInspection,
    PartialFormatKind, StrictResumeValidationError,
};
use downdone_core::http::public_http_engine::PublicHttpDownloadEngine;
use downdone_core::models::download_job::DownloadJob;
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use tempfile::tempdir;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use url::Url;

// ============================================================================
// Synthetic loopback HTTP fixture server (127.0.0.1 only)
// ============================================================================

#[derive(Debug)]
struct TestRequest {
    method: String,
    path: String,
    range_start: Option<u64>,
    range_end: Option<u64>,
}

#[derive(Debug)]
struct TestHttpResponse {
    status: u16,
    headers: Vec<(String, String)>,
    body: Vec<u8>,
}

fn http_response(
    status: u16,
    headers: Vec<(&'static str, String)>,
    body: Vec<u8>,
) -> TestHttpResponse {
    TestHttpResponse {
        status,
        headers: headers
            .into_iter()
            .map(|(name, value)| (name.to_string(), value))
            .collect(),
        body,
    }
}

fn reason_phrase(status: u16) -> &'static str {
    match status {
        200 => "OK",
        206 => "Partial Content",
        416 => "Range Not Satisfiable",
        _ => "Synthetic Response",
    }
}

async fn start_server<F>(handler: F) -> std::net::SocketAddr
where
    F: Fn(TestRequest) -> TestHttpResponse + Send + Sync + 'static,
{
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let handler = Arc::new(handler);

    tokio::spawn(async move {
        loop {
            let Ok((mut stream, _)) = listener.accept().await else {
                break;
            };
            let handler = Arc::clone(&handler);
            tokio::spawn(async move {
                let Some(request) = read_http_request(&mut stream).await else {
                    return;
                };
                let is_head = request.method.eq_ignore_ascii_case("HEAD");
                let response = (*handler)(request);
                let content_length = response.body.len();
                let mut head = format!(
                    "HTTP/1.1 {} {}\r\nConnection: close\r\nContent-Length: {}\r\n",
                    response.status,
                    reason_phrase(response.status),
                    content_length
                );
                for (name, value) in response.headers {
                    head.push_str(&format!("{name}: {value}\r\n"));
                }
                head.push_str("\r\n");
                let _ = stream.write_all(head.as_bytes()).await;
                if !is_head {
                    let _ = stream.write_all(&response.body).await;
                }
                let _ = stream.shutdown().await;
            });
        }
    });

    addr
}

async fn read_http_request(stream: &mut TcpStream) -> Option<TestRequest> {
    let mut buffer = Vec::new();
    let mut chunk = [0u8; 2048];
    while !buffer.windows(4).any(|window| window == b"\r\n\r\n") {
        let read = stream.read(&mut chunk).await.ok()?;
        if read == 0 {
            break;
        }
        buffer.extend_from_slice(&chunk[..read]);
        if buffer.len() > 64 * 1024 {
            return None;
        }
    }

    let text = String::from_utf8_lossy(&buffer);
    let mut lines = text.split("\r\n");
    let first = lines.next()?;
    let mut parts = first.split_whitespace();
    let method = parts.next()?.to_string();
    let path = parts.next()?.to_string();

    let mut range_start = None;
    let mut range_end = None;
    for line in lines {
        if line.is_empty() {
            break;
        }
        let Some((name, value)) = line.split_once(':') else {
            continue;
        };
        if name.eq_ignore_ascii_case("range") {
            if let Some(spec) = value.trim().strip_prefix("bytes=") {
                if let Some((start, end)) = spec.split_once('-') {
                    range_start = start.parse::<u64>().ok();
                    range_end = if end.is_empty() {
                        None
                    } else {
                        end.parse::<u64>().ok()
                    };
                }
            }
        }
    }

    Some(TestRequest {
        method,
        path,
        range_start,
        range_end,
    })
}

fn ranged_response(req: &TestRequest, data: &[u8], etag: &str) -> TestHttpResponse {
    let content_type = ("Content-Type", "application/octet-stream".to_string());
    let accept_ranges = ("Accept-Ranges", "bytes".to_string());

    if req.method.eq_ignore_ascii_case("HEAD") {
        return http_response(
            200,
            vec![content_type, accept_ranges, ("ETag", etag.to_string())],
            data.to_vec(),
        );
    }

    match (req.range_start, req.range_end) {
        (Some(start), Some(end)) if start < data.len() as u64 => {
            let end = end.min(data.len() as u64 - 1);
            let body = data[start as usize..=end as usize].to_vec();
            http_response(
                206,
                vec![
                    content_type,
                    ("ETag", etag.to_string()),
                    ("Content-Range", format!("bytes {start}-{end}/{}", data.len())),
                ],
                body,
            )
        }
        _ => http_response(
            200,
            vec![content_type, accept_ranges, ("ETag", etag.to_string())],
            data.to_vec(),
        ),
    }
}

// ============================================================================
// Deterministic local fixtures
// ============================================================================

fn synthetic_bytes(count: usize, seed: u8) -> Vec<u8> {
    (0..count)
        .map(|index| ((index.wrapping_mul(37).wrapping_add(seed as usize)) & 0xff) as u8)
        .collect()
}

fn make_job(
    url: &str,
    destination: &Path,
    total: u64,
    metadata: BTreeMap<String, String>,
) -> DownloadJob {
    let mut job = DownloadJob::new_http(
        url,
        "fixture.bin",
        destination.to_string_lossy().into_owned(),
        Some(total as i64),
    );
    job.persisted.metadata = metadata;
    job
}

fn evidence_metadata(
    total: u64,
    origin_host: Option<&str>,
    canonical_url: Option<&str>,
    strong_etag: Option<&str>,
) -> BTreeMap<String, String> {
    let evidence = DownloadIdentityEvidence {
        provider_id: Some("http".to_string()),
        expected_total_size: Some(total),
        origin_host: origin_host.map(str::to_string),
        canonical_url: canonical_url.map(str::to_string),
        strong_etag: strong_etag.map(str::to_string),
        ..Default::default()
    };
    let mut metadata = BTreeMap::new();
    evidence.apply_to_metadata(&mut metadata);
    metadata
}

fn seed_contiguous_partial(destination: &Path, data: &[u8], etag: Option<&str>) {
    let parent = destination.parent().unwrap();
    std::fs::create_dir_all(parent).unwrap();
    let mut part_name = std::ffi::OsString::from(".");
    part_name.push(destination.file_name().unwrap());
    part_name.push(".downdone.part");
    let part_path = parent.join(part_name);
    std::fs::write(&part_path, data).unwrap();

    let mut sidecar_name = part_path.as_os_str().to_os_string();
    sidecar_name.push(".json");
    let mut sidecar = serde_json::json!({ "identity": "stage6-fixture" });
    if let Some(etag) = etag {
        sidecar["etag"] = serde_json::Value::String(etag.to_string());
    }
    std::fs::write(PathBuf::from(sidecar_name), sidecar.to_string()).unwrap();
}

fn aria2_control(
    bitfield: u8,
    piece_length: u32,
    total_length: u64,
    in_flight_pieces: u32,
) -> Vec<u8> {
    let mut data = Vec::new();
    data.extend_from_slice(&1u16.to_be_bytes()); // version
    data.extend_from_slice(&0u32.to_be_bytes()); // extension flags
    data.extend_from_slice(&0u32.to_be_bytes()); // info hash length
    data.extend_from_slice(&piece_length.to_be_bytes());
    data.extend_from_slice(&total_length.to_be_bytes());
    data.extend_from_slice(&0u64.to_be_bytes()); // uploaded length
    data.extend_from_slice(&1u32.to_be_bytes()); // bitfield length
    data.push(bitfield);
    data.extend_from_slice(&in_flight_pieces.to_be_bytes());
    data
}

fn aria2_path(destination: &Path) -> PathBuf {
    let mut path = destination.as_os_str().to_os_string();
    path.push(".aria2");
    PathBuf::from(path)
}

// ============================================================================
// 1. Full-prefix verification gating, success, and wire-byte accounting
// ============================================================================

#[tokio::test]
async fn full_prefix_sha256_verification_succeeds_and_tracks_wire_bytes() {
    let total = 2048usize;
    let prefix_len = 512u64;
    let data = synthetic_bytes(total, 7);
    let server_data = data.clone();
    let addr = start_server(move |request| {
        ranged_response(&request, &server_data, "\"v1\"")
    })
    .await;

    let temp = tempdir().unwrap();
    let destination = temp.path().join("full-prefix.bin");
    seed_contiguous_partial(&destination, &data[..prefix_len as usize], None);

    let url = format!("http://{addr}/full-prefix.bin");
    let job = make_job(
        &url,
        &destination,
        total as u64,
        evidence_metadata(total as u64, None, None, None),
    );
    let verifier = DownloadLinkReplacementVerifier::new(true);

    let gated = verifier.verify(&job, &url, None, None, false).await;
    match gated {
        LinkReplacementVerificationOutcome::RequiresPrefixVerification {
            prefix_length, ..
        } => assert_eq!(prefix_length, prefix_len),
        other => panic!("expected RequiresPrefixVerification, got {other:?}"),
    }

    let verified = verifier.verify(&job, &url, None, None, true).await;
    match verified {
        LinkReplacementVerificationOutcome::VerifiedDirectResume {
            resume_offset,
            verification_wire_bytes,
            ..
        } => {
            assert_eq!(resume_offset, prefix_len);
            assert!(
                verification_wire_bytes > prefix_len,
                "probe + prefix fetch must account for more than the prefix length"
            );
        }
        other => panic!("expected VerifiedDirectResume, got {other:?}"),
    }
}

// ============================================================================
// 2. File B pattern: identical size/first/last bytes, one mid-prefix change
// ============================================================================

#[tokio::test]
async fn mid_prefix_byte_difference_fails_despite_matching_size_and_boundaries() {
    let total = 2048usize;
    let prefix_len = 512usize;
    let file_a = synthetic_bytes(total, 11);
    let mut file_b = file_a.clone();
    file_b[256] ^= 0xff;

    assert_eq!(file_a.len(), file_b.len());
    assert_eq!(&file_a[..64], &file_b[..64]);
    assert_eq!(&file_a[total - 64..], &file_b[total - 64..]);
    assert_ne!(file_a[256], file_b[256]);

    let server_data = file_b.clone();
    let addr = start_server(move |request| {
        ranged_response(&request, &server_data, "\"file-b\"")
    })
    .await;

    let temp = tempdir().unwrap();
    let destination = temp.path().join("file-b.bin");
    seed_contiguous_partial(&destination, &file_a[..prefix_len], None);

    let url = format!("http://{addr}/file-b.bin");
    let job = make_job(
        &url,
        &destination,
        total as u64,
        evidence_metadata(total as u64, None, None, None),
    );
    let verifier = DownloadLinkReplacementVerifier::new(true);
    let outcome = verifier.verify(&job, &url, None, None, true).await;
    assert!(
        matches!(outcome, LinkReplacementVerificationOutcome::Mismatch(_)),
        "one mid-prefix byte difference must be a mismatch, got {outcome:?}"
    );
}

// ============================================================================
// 3. Cross-origin strong ETag must never be accepted as Tier 1 proof
// ============================================================================

#[tokio::test]
async fn cross_origin_identical_strong_etag_is_never_trusted_without_prefix_check() {
    let total = 2048usize;
    let prefix_len = 512usize;
    let data = synthetic_bytes(total, 13);
    let server_data = data.clone();
    let addr = start_server(move |request| {
        ranged_response(&request, &server_data, "\"same-etag\"")
    })
    .await;

    let temp = tempdir().unwrap();
    let destination = temp.path().join("cross-origin.bin");
    seed_contiguous_partial(&destination, &data[..prefix_len], None);

    let url = format!("http://{addr}/cross-origin.bin");
    let job = make_job(
        &url,
        &destination,
        total as u64,
        evidence_metadata(
            total as u64,
            Some("old.example.test"),
            Some("https://old.example.test/cross-origin.bin"),
            Some("\"same-etag\""),
        ),
    );
    let verifier = DownloadLinkReplacementVerifier::new(true);
    let outcome = verifier.verify(&job, &url, None, None, false).await;
    assert!(
        matches!(
            outcome,
            LinkReplacementVerificationOutcome::RequiresPrefixVerification { .. }
        ),
        "cross-origin identical ETag must require prefix verification, got {outcome:?}"
    );
}

// ============================================================================
// 4. HTTP 200 while resuming a non-empty prefix
// ============================================================================

#[tokio::test]
async fn http_200_during_prefix_resume_is_rejected_and_validator_blocks_append() {
    let total = 2048usize;
    let prefix_len = 512usize;
    let data = synthetic_bytes(total, 17);
    let server_data = data.clone();
    let addr = start_server(move |request| {
        if request.method.eq_ignore_ascii_case("HEAD") {
            return ranged_response(&request, &server_data, "\"v1\"");
        }
        http_response(
            200,
            vec![
                ("Content-Type", "application/octet-stream".to_string()),
                ("ETag", "\"v1\"".to_string()),
            ],
            server_data.clone(),
        )
    })
    .await;

    let temp = tempdir().unwrap();
    let destination = temp.path().join("http-200.bin");
    seed_contiguous_partial(&destination, &data[..prefix_len], None);

    let url = format!("http://{addr}/http-200.bin");
    let job = make_job(
        &url,
        &destination,
        total as u64,
        evidence_metadata(total as u64, None, None, None),
    );
    let verifier = DownloadLinkReplacementVerifier::new(true);
    let outcome = verifier.verify(&job, &url, None, None, true).await;
    assert!(
        matches!(outcome, LinkReplacementVerificationOutcome::RangeUnsupported(_)),
        "HTTP 200 on a non-empty resume prefix must be RangeUnsupported, got {outcome:?}"
    );

    let error = DownloadLinkReplacementVerifier::validate_resume_http_response(
        200,
        512,
        None,
        Some(total as u64),
        None,
        None,
        None,
        None,
        Some(total as u64),
        true,
    )
    .unwrap_err();
    assert_eq!(error, StrictResumeValidationError::UnexpectedHttp200OnResume);
}

// ============================================================================
// 5. HTTP 416, bad Content-Range, and gzip Content-Encoding
// ============================================================================

#[tokio::test]
async fn http_416_mismatched_content_range_and_gzip_content_encoding_are_rejected() {
    let total = 2048usize;
    let prefix_len = 512usize;
    let data = synthetic_bytes(total, 19);
    let server_data = data.clone();
    let addr = start_server(move |request| {
        if request.method.eq_ignore_ascii_case("HEAD") {
            return ranged_response(&request, &server_data, "\"v1\"");
        }
        match request.path.as_str() {
            "/gone-416" => http_response(416, vec![], vec![]),
            "/gzip-range" => http_response(
                206,
                vec![
                    ("Content-Type", "application/octet-stream".to_string()),
                    ("Content-Encoding", "gzip".to_string()),
                    ("ETag", "\"v1\"".to_string()),
                    (
                        "Content-Range",
                        format!("bytes 0-0/{}", server_data.len()),
                    ),
                ],
                vec![server_data[0]],
            ),
            _ => http_response(404, vec![], vec![]),
        }
    })
    .await;

    let temp = tempdir().unwrap();
    let verifier = DownloadLinkReplacementVerifier::new(true);

    let dest_416 = temp.path().join("gone-416.bin");
    seed_contiguous_partial(&dest_416, &data[..prefix_len], None);
    let url_416 = format!("http://{addr}/gone-416");
    let job_416 = make_job(
        &url_416,
        &dest_416,
        total as u64,
        evidence_metadata(total as u64, None, None, None),
    );
    let outcome_416 = verifier.verify(&job_416, &url_416, None, None, true).await;
    assert!(
        matches!(
            outcome_416,
            LinkReplacementVerificationOutcome::RangeUnsupported(_)
        ),
        "HTTP 416 must be RangeUnsupported, got {outcome_416:?}"
    );

    let bad_start = DownloadLinkReplacementVerifier::validate_resume_http_response(
        206,
        512,
        Some("bytes 0-511/2048"),
        Some(512),
        None,
        Some("\"v1\""),
        None,
        None,
        Some(total as u64),
        true,
    )
    .unwrap_err();
    assert!(matches!(
        bad_start,
        StrictResumeValidationError::InvalidContentRange(_)
    ));

    let bad_total = DownloadLinkReplacementVerifier::validate_resume_http_response(
        206,
        512,
        Some("bytes 512-1023/4096"),
        Some(512),
        None,
        Some("\"v1\""),
        None,
        None,
        Some(total as u64),
        true,
    )
    .unwrap_err();
    assert!(matches!(
        bad_total,
        StrictResumeValidationError::InvalidContentRange(_)
    ));

    let gzip_error = DownloadLinkReplacementVerifier::validate_resume_http_response(
        206,
        512,
        Some("bytes 512-1023/2048"),
        Some(512),
        Some("gzip"),
        Some("\"v1\""),
        None,
        None,
        Some(total as u64),
        true,
    )
    .unwrap_err();
    assert!(matches!(
        gzip_error,
        StrictResumeValidationError::UnsupportedContentEncoding(ref encoding)
            if encoding.as_str() == "gzip"
    ));

    let dest_gzip = temp.path().join("gzip-range.bin");
    seed_contiguous_partial(&dest_gzip, &data[..prefix_len], None);
    let url_gzip = format!("http://{addr}/gzip-range");
    let job_gzip = make_job(
        &url_gzip,
        &dest_gzip,
        total as u64,
        evidence_metadata(total as u64, None, None, None),
    );
    let gzip_outcome = verifier.verify(&job_gzip, &url_gzip, None, None, true).await;
    assert!(
        matches!(
            gzip_outcome,
            LinkReplacementVerificationOutcome::RangeUnsupported(_)
        ),
        "gzip range response must be RangeUnsupported, got {gzip_outcome:?}"
    );
}

// ============================================================================
// 6. Validator drift between the probe and the prefix fetch
// ============================================================================

#[tokio::test]
async fn validator_drift_between_probe_and_prefix_fetch_rejects_with_mismatch() {
    let total = 2048usize;
    let prefix_len = 512usize;
    let data = synthetic_bytes(total, 29);
    let server_data = data.clone();
    let addr = start_server(move |request| {
        if request.method.eq_ignore_ascii_case("HEAD") {
            return ranged_response(&request, &server_data, "\"v1\"");
        }
        if request.range_start == Some(0) && request.range_end == Some(0) {
            return http_response(
                206,
                vec![
                    ("Content-Type", "application/octet-stream".to_string()),
                    ("ETag", "\"v1\"".to_string()),
                    (
                        "Content-Range",
                        format!("bytes 0-0/{}", server_data.len()),
                    ),
                ],
                vec![server_data[0]],
            );
        }
        if request.range_start == Some(0) && request.range_end == Some(prefix_len as u64 - 1) {
            return http_response(
                206,
                vec![
                    ("Content-Type", "application/octet-stream".to_string()),
                    ("ETag", "\"v2\"".to_string()),
                    (
                        "Content-Range",
                        format!("bytes 0-{}/{}", prefix_len - 1, server_data.len()),
                    ),
                ],
                server_data[..prefix_len].to_vec(),
            );
        }
        http_response(404, vec![], vec![])
    })
    .await;

    let temp = tempdir().unwrap();
    let destination = temp.path().join("validator-drift.bin");
    seed_contiguous_partial(&destination, &data[..prefix_len], None);

    let url = format!("http://{addr}/validator-drift.bin");
    let job = make_job(
        &url,
        &destination,
        total as u64,
        evidence_metadata(total as u64, None, None, None),
    );
    let verifier = DownloadLinkReplacementVerifier::new(true);
    let outcome = verifier.verify(&job, &url, None, None, true).await;
    match outcome {
        LinkReplacementVerificationOutcome::Mismatch(message) => {
            assert!(
                message.to_ascii_lowercase().contains("version changed"),
                "unexpected mismatch message: {message}"
            );
        }
        other => panic!("expected Mismatch for validator drift, got {other:?}"),
    }
}

// ============================================================================
// 7. Truncated and oversized 206 prefix bodies
// ============================================================================

#[tokio::test]
async fn truncated_or_oversized_206_body_is_rejected() {
    let total = 2048usize;
    let prefix_len = 512usize;
    let data = synthetic_bytes(total, 31);
    let server_data = data.clone();
    let addr = start_server(move |request| {
        if request.method.eq_ignore_ascii_case("HEAD") {
            return ranged_response(&request, &server_data, "\"v1\"");
        }
        if request.range_start == Some(0) && request.range_end == Some(0) {
            return http_response(
                206,
                vec![
                    ("Content-Type", "application/octet-stream".to_string()),
                    ("ETag", "\"v1\"".to_string()),
                    (
                        "Content-Range",
                        format!("bytes 0-0/{}", server_data.len()),
                    ),
                ],
                vec![server_data[0]],
            );
        }
        if request.range_start == Some(0) && request.range_end == Some(prefix_len as u64 - 1) {
            let body = match request.path.as_str() {
                "/truncated" => server_data[..256].to_vec(),
                "/oversized" => synthetic_bytes(600, 41),
                _ => vec![],
            };
            return http_response(
                206,
                vec![
                    ("Content-Type", "application/octet-stream".to_string()),
                    ("ETag", "\"v1\"".to_string()),
                    (
                        "Content-Range",
                        format!("bytes 0-{}/{}", prefix_len - 1, server_data.len()),
                    ),
                ],
                body,
            );
        }
        http_response(404, vec![], vec![])
    })
    .await;

    let temp = tempdir().unwrap();
    let verifier = DownloadLinkReplacementVerifier::new(true);

    for path in ["truncated", "oversized"] {
        let destination = temp.path().join(format!("{path}.bin"));
        seed_contiguous_partial(&destination, &data[..prefix_len], None);
        let url = format!("http://{addr}/{path}");
        let job = make_job(
            &url,
            &destination,
            total as u64,
            evidence_metadata(total as u64, None, None, None),
        );
        let outcome = verifier.verify(&job, &url, None, None, true).await;
        assert!(
            matches!(
                outcome,
                LinkReplacementVerificationOutcome::RangeUnsupported(_)
            ),
            "{path} 206 body must be RangeUnsupported, got {outcome:?}"
        );
    }
}

// ============================================================================
// 8. Sparse and contiguous aria2 v1 control binaries
// ============================================================================

#[tokio::test]
async fn sparse_aria2_and_contiguous_aria2_binary_control_states() {
    let temp = tempdir().unwrap();
    let piece_length: u32 = 16;
    let total_length: u64 = 64;

    let sparse_dest = temp.path().join("sparse.bin");
    std::fs::write(&sparse_dest, vec![0x5a; total_length as usize]).unwrap();
    let sparse_control = aria2_control(0b1010_0000, piece_length, total_length, 0);
    std::fs::write(aria2_path(&sparse_dest), &sparse_control).unwrap();

    let sparse_summary = Aria2ControlStateSummary::parse(&sparse_control).unwrap();
    assert!(sparse_summary.has_sparse_holes);
    assert_eq!(sparse_summary.contiguous_completed_pieces, 1);
    assert_eq!(
        sparse_summary.contiguous_byte_length,
        u64::from(piece_length)
    );

    let sparse_job = make_job(
        "http://127.0.0.1:1/sparse.bin",
        &sparse_dest,
        total_length,
        BTreeMap::new(),
    );
    let sparse_inspection = LocalPartialInspection::inspect(&sparse_job, true).unwrap();
    assert_eq!(sparse_inspection.format, PartialFormatKind::Aria2Control);
    assert!(sparse_inspection.incompatible_reason.is_some());

    let sparse_verifier = DownloadLinkReplacementVerifier::new(true);
    let sparse_outcome = sparse_verifier
        .verify(
            &sparse_job,
            "http://127.0.0.1:1/sparse.bin",
            None,
            None,
            true,
        )
        .await;
    assert!(
        matches!(
            sparse_outcome,
            LinkReplacementVerificationOutcome::IncompatiblePartialState(_)
        ),
        "sparse aria2 state must be incompatible, got {sparse_outcome:?}"
    );

    let contiguous_dest = temp.path().join("contiguous.bin");
    std::fs::write(&contiguous_dest, vec![0x33; total_length as usize]).unwrap();
    let contiguous_control = aria2_control(0b1100_0000, piece_length, total_length, 0);
    std::fs::write(aria2_path(&contiguous_dest), &contiguous_control).unwrap();

    let contiguous_summary = Aria2ControlStateSummary::parse(&contiguous_control).unwrap();
    assert!(!contiguous_summary.has_sparse_holes);
    assert_eq!(contiguous_summary.num_in_flight_pieces, 0);
    assert_eq!(contiguous_summary.contiguous_completed_pieces, 2);
    assert_eq!(
        contiguous_summary.contiguous_byte_length,
        u64::from(2 * piece_length)
    );

    let contiguous_job = make_job(
        "http://127.0.0.1:1/contiguous.bin",
        &contiguous_dest,
        total_length,
        BTreeMap::new(),
    );
    let contiguous_inspection = LocalPartialInspection::inspect(&contiguous_job, true).unwrap();
    assert_eq!(contiguous_inspection.format, PartialFormatKind::Aria2Control);
    assert!(contiguous_inspection.incompatible_reason.is_none());
    assert_eq!(
        contiguous_inspection.confirmed_prefix_length,
        u64::from(2 * piece_length)
    );
}

// ============================================================================
// 9. Public HTTP engine aborts on gzip Content-Encoding
// ============================================================================

#[tokio::test]
async fn public_http_engine_aborts_on_gzip_content_encoding() {
    let addr = start_server(|_request| {
        http_response(
            200,
            vec![
                ("Content-Type", "application/octet-stream".to_string()),
                ("Content-Encoding", "gzip".to_string()),
            ],
            b"synthetic-gzip-body".to_vec(),
        )
    })
    .await;

    let temp = tempdir().unwrap();
    let destination = temp.path().join("gzip-engine.bin");
    let url = format!("http://{addr}/gzip-engine.bin");
    let job = DownloadJob::new_http(
        url.as_str(),
        "fixture.bin",
        destination.to_string_lossy().into_owned(),
        None,
    );

    let engine = PublicHttpDownloadEngine::new().with_allow_private_for_tests(true);
    let sink: ProgressSink = Arc::new(|_| {});
    let outcome = engine
        .execute(&job, JobControl::default(), sink)
        .await;
    match outcome {
        DownloadExecutionOutcome::Failed(message) => assert!(
            message.to_ascii_lowercase().contains("gzip"),
            "gzip failure should mention the encoding, got {message}"
        ),
        other => panic!("expected Failed for gzip Content-Encoding, got {other:?}"),
    }
}

// ============================================================================
// 10. Identity URL sanitisation
// ============================================================================

#[tokio::test]
async fn url_sanitization_strips_signed_tokens_and_preserves_safe_cloud_params() {
    let url = Url::parse(
        "https://user:pass@example.test/file.bin?id=abc&token=secret&rlkey=dropbox-key&sig=signature&expires=123#fragment",
    )
    .unwrap();
    let sanitized = sanitize_identity_url(&url);

    assert_eq!(
        sanitized,
        "https://example.test/file.bin?id=abc&rlkey=dropbox-key"
    );
    assert!(!sanitized.contains("user"));
    assert!(!sanitized.contains("pass"));
    assert!(!sanitized.contains("token="));
    assert!(!sanitized.contains("sig="));
    assert!(!sanitized.contains("expires="));
    assert!(sanitized.contains("id=abc"));
    assert!(sanitized.contains("rlkey=dropbox-key"));
}
