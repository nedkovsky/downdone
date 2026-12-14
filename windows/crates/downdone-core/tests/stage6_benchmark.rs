use downdone_core::{
    cloud::coordinator::SystemClock,
    downloads::{
        DownloadEngine, DownloadManager, DownloadManagerConfig, LinkReplacementOperationError,
    },
    http::{
        link_replacement::{DownloadLinkReplacementVerifier, LinkReplacementVerificationOutcome},
        PublicHttpDownloadEngine,
    },
    models::download_job::{
        DownloadEngineKind as Kind, DownloadJob, DownloadStatus as Status, LinkResourceType,
        PersistedDownloadJob,
    },
    platform::SleepProtecting,
    stores::DownloadHistoryStore,
};
use sha2::{Digest, Sha256};
use std::{
    collections::{BTreeMap, HashMap},
    net::SocketAddr,
    path::Path,
    sync::Arc,
};
use tempfile::tempdir;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;
use uuid::Uuid;

// Kept identical to the stage 6.4 helper shape so both fixture suites share the same harness.
struct NoopSleep;
impl SleepProtecting for NoopSleep {
    fn acquire(&self) {}
    fn release(&self) {}
    fn is_active(&self) -> bool {
        false
    }
}

// Deterministic, non-periodic synthetic payload so a byte flip is the only difference.
fn synthetic_bytes(len: usize, seed: u8) -> Vec<u8> {
    let mut state: u64 = 0x9E37_79B9_7F4A_7C15 ^ (seed as u64).wrapping_mul(0x0000_0100_0000_01B3);
    let mut out = Vec::with_capacity(len);
    for _ in 0..len {
        state = state
            .wrapping_mul(6_364_136_223_846_793_005)
            .wrapping_add(1_442_695_040_888_963_407);
        out.push((state >> 33) as u8);
    }
    out
}

fn seed_contiguous_partial(dest: &Path, prefix: &[u8], etag: &str) {
    let parent = dest.parent().unwrap();
    std::fs::create_dir_all(parent).unwrap();
    let name = dest.file_name().unwrap().to_string_lossy();
    let part = parent.join(format!(".{name}.downdone-part"));
    std::fs::write(&part, prefix).unwrap();
    let sidecar = parent.join(format!(".{name}.downdone-part.json"));
    std::fs::write(
        &sidecar,
        serde_json::to_vec(&serde_json::json!({
            "identity": "seeded",
            "etag": etag,
        }))
        .unwrap(),
    )
    .unwrap();
}

fn make_paused_job(
    id: Uuid,
    source_path: &str,
    dest: &Path,
    total: u64,
    bytes_downloaded: i64,
) -> DownloadJob {
    let persisted = PersistedDownloadJob {
        id,
        account_id: "http".into(),
        remote_name: String::new(),
        public_key: None,
        provider_id: "http".into(),
        engine_id: Kind::PublicHttp,
        resource_type: LinkResourceType::File,
        direction: Default::default(),
        destination_remote_path: String::new(),
        source_path: source_path.into(),
        name: dest.file_name().unwrap().to_string_lossy().into_owned(),
        is_directory: false,
        local_path: dest.to_string_lossy().into_owned(),
        expected_size: Some(total as i64),
        allow_overwrite: false,
        metadata: BTreeMap::new(),
        status: Status::Paused,
        added_at: chrono::Utc::now(),
        started_at: None,
        completed_at: None,
        bytes_downloaded,
        total_bytes: Some(total as i64),
        error_message: None,
        torrent: None,
        media_options_json: None,
        selected_torrent_files: None,
        torrent_metadata_path: None,
        provider_label: None,
        media_thumbnail_url: None,
        schema_version: 5,
    };
    DownloadJob::from(persisted)
}

fn build_manager(store: DownloadHistoryStore) -> DownloadManager {
    let mut engines: HashMap<Kind, Arc<dyn DownloadEngine>> = HashMap::new();
    engines.insert(
        Kind::PublicHttp,
        Arc::new(PublicHttpDownloadEngine::new().with_allow_private_for_tests(true)),
    );
    DownloadManager::new(
        store,
        Arc::new(NoopSleep),
        engines,
        Arc::new(SystemClock),
        DownloadManagerConfig::default(),
    )
    .unwrap()
}

/// Loopback server for the benchmark fixtures: byte ranges, 206 responses with
/// `Content-Range`/`Content-Length`/`Accept-Ranges`, a strong `ETag`, and `Connection: close`.
async fn spawn_benchmark_server(payload: Vec<u8>, etag: &'static str) -> SocketAddr {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    tokio::spawn(async move {
        loop {
            let Ok((mut sock, _)) = listener.accept().await else {
                break;
            };
            let data = payload.clone();
            tokio::spawn(async move {
                let mut buf: Vec<u8> = Vec::with_capacity(8192);
                let mut chunk = [0u8; 1024];
                loop {
                    match sock.read(&mut chunk).await {
                        Ok(0) => return,
                        Ok(n) => {
                            buf.extend_from_slice(&chunk[..n]);
                            if buf.windows(4).any(|w| w == b"\r\n\r\n") || buf.len() >= 8192 {
                                break;
                            }
                        }
                        Err(_) => return,
                    }
                }
                let req = String::from_utf8_lossy(&buf);
                let head_only = req
                    .lines()
                    .next()
                    .and_then(|line| line.split_whitespace().next())
                    .is_some_and(|method| method == "HEAD");
                let range_line = req
                    .lines()
                    .find(|l| l.to_ascii_lowercase().starts_with("range:"));

                let (status, range_hdr, start, end): (&str, Option<String>, usize, usize) =
                    if let Some(rl) = range_line {
                        let spec = rl.split('=').nth(1).unwrap_or("").trim();
                        let parts: Vec<&str> = spec.split('-').collect();
                        let start: usize =
                            parts.first().and_then(|s| s.parse().ok()).unwrap_or(0);
                        if start >= data.len() {
                            ("HTTP/1.1 200 OK", None, 0, data.len().saturating_sub(1))
                        } else {
                            let end: usize = parts
                                .get(1)
                                .and_then(|s| if s.is_empty() { None } else { s.parse().ok() })
                                .filter(|e| *e < data.len())
                                .unwrap_or_else(|| data.len().saturating_sub(1))
                                .max(start);
                            (
                                "HTTP/1.1 206 Partial Content",
                                Some(format!("bytes {start}-{end}/{}", data.len())),
                                start,
                                end,
                            )
                        }
                    } else {
                        ("HTTP/1.1 200 OK", None, 0, data.len().saturating_sub(1))
                    };

                let body_len = if data.is_empty() { 0 } else { end - start + 1 };
                let mut hdrs = format!(
                    "{status}\r\nContent-Length: {body_len}\r\nContent-Type: application/octet-stream\r\nAccept-Ranges: bytes\r\nETag: {etag}\r\nConnection: close\r\n"
                );
                if let Some(rh) = range_hdr {
                    hdrs.push_str(&format!("Content-Range: {rh}\r\n"));
                }
                hdrs.push_str("\r\n");
                let _ = sock.write_all(hdrs.as_bytes()).await;
                if !head_only && !data.is_empty() {
                    let _ = sock.write_all(&data[start..=end]).await;
                }
                let _ = sock.shutdown().await;
            });
        }
    });
    addr
}

#[tokio::test]
async fn benchmark_file_a_recovers_with_exact_sha256_and_wire_telemetry() {
    let dir = tempdir().unwrap();
    let dest = dir.path().join("file-a.bin");
    let total = 2 * 1024 * 1024usize;
    let resume_offset = 524_288usize;
    let file_a = synthetic_bytes(total, 61);
    seed_contiguous_partial(&dest, &file_a[..resume_offset], "\"old-a\"");

    let addr = spawn_benchmark_server(file_a.clone(), "\"mirror-a\"").await;

    let job_id = Uuid::new_v4();
    let store = DownloadHistoryStore::new(dir.path());
    store
        .save(&[make_paused_job(
            job_id,
            "https://expired.example.test/file-a.bin",
            &dest,
            total as u64,
            resume_offset as i64,
        )])
        .unwrap();
    let manager = build_manager(store);

    let verifier = DownloadLinkReplacementVerifier::new(true);
    let mirror_url = format!("http://{addr}/file-a.bin?token=mirrorSecret");
    let session = manager
        .verify_replacement_link(
            job_id,
            &mirror_url,
            None,
            Some("https://share.example.test/page?id=bench&token=benchSecret"),
            false,
            true,
            &verifier,
            None,
        )
        .await
        .unwrap();
    let report = manager
        .commit_verified_replacement(&session, true, None)
        .await
        .unwrap();

    assert_eq!(report.job_id, job_id);
    assert_eq!(report.resume_offset, resume_offset as u64);

    for _ in 0..400 {
        let current = manager
            .jobs()
            .into_iter()
            .find(|j| j.persisted.id == job_id)
            .unwrap();
        if matches!(
            current.persisted.status,
            Status::Completed | Status::Failed | Status::Cancelled
        ) {
            break;
        }
        tokio::time::sleep(std::time::Duration::from_millis(25)).await;
    }

    let final_job = manager
        .jobs()
        .into_iter()
        .find(|j| j.persisted.id == job_id)
        .unwrap();
    assert_eq!(final_job.persisted.status, Status::Completed);
    assert_eq!(manager.jobs().len(), 1);
    assert_eq!(final_job.persisted.id, job_id);

    let delivered = std::fs::read(&dest).unwrap();
    assert_eq!(delivered, file_a, "resumed file must equal the original payload");
    assert_eq!(
        Sha256::digest(&delivered),
        Sha256::digest(&file_a),
        "resumed file must match the source SHA-256"
    );

    let metadata = &final_job.persisted.metadata;
    let ver_wire = metadata
        .get("verificationWireBytes")
        .map(String::as_str)
        .unwrap_or("");
    let res_wire = metadata
        .get("resumedWireBytes")
        .map(String::as_str)
        .unwrap_or("");
    assert_eq!(
        metadata
            .get("linkReplacementResumeOffset")
            .map(String::as_str),
        Some("524288")
    );
    assert_eq!(ver_wire, "524289", "1-byte probe + 524288-byte full-prefix read");
    assert_eq!(res_wire, "1572864", "2097152 - 524288 resumed bytes");

    eprintln!("BENCHMARK File A: total=2097152 resumeOffset={} verificationWireBytes={} resumedWireBytes={}", report.resume_offset, ver_wire, res_wire);

    let history_text =
        std::fs::read_to_string(dir.path().join("download-history.json")).unwrap();
    assert!(
        !history_text.contains("benchSecret"),
        "page capability secret must never reach history JSON"
    );
    assert!(
        !history_text.contains("mirrorSecret"),
        "mirror capability secret must never reach history JSON"
    );
    assert!(
        history_text.contains("share.example.test/page?id=bench"),
        "sanitized history must keep the stable page id"
    );
}

#[tokio::test]
async fn benchmark_file_b_rejects_mid_prefix_flip_with_mismatch_and_preserves_partial() {
    let dir = tempdir().unwrap();
    let dest = dir.path().join("file-b.bin");
    let total = 2 * 1024 * 1024usize;
    let resume_offset = 524_288usize;
    let file_a = synthetic_bytes(total, 61);
    let mut file_b = file_a.clone();
    file_b[131_072] ^= 0x01;

    // The benchmark is only meaningful because head and tail are identical.
    assert_eq!(file_b.len(), file_a.len());
    assert_eq!(&file_b[..65_536], &file_a[..65_536]);
    assert_eq!(&file_b[total - 65_536..], &file_a[total - 65_536..]);
    assert_ne!(file_b[131_072], file_a[131_072]);

    seed_contiguous_partial(&dest, &file_a[..resume_offset], "\"old-b\"");
    let part_path = dir.path().join(".file-b.bin.downdone-part");
    let prefix_before = std::fs::read(&part_path).unwrap();

    let addr = spawn_benchmark_server(file_b, "\"mirror-b\"").await;

    let job_id = Uuid::new_v4();
    let original_source = "https://expired.example.test/file-b.bin";
    let store = DownloadHistoryStore::new(dir.path());
    store
        .save(&[make_paused_job(
            job_id,
            original_source,
            &dest,
            total as u64,
            resume_offset as i64,
        )])
        .unwrap();
    let manager = build_manager(store);

    let verifier = DownloadLinkReplacementVerifier::new(true);
    let mirror_url = format!("http://{addr}/file-b.bin?token=mirrorSecret");
    let session = manager
        .verify_replacement_link(job_id, &mirror_url, None, None, false, true, &verifier, None)
        .await
        .unwrap();
    assert!(
        matches!(session.outcome, LinkReplacementVerificationOutcome::Mismatch(_)),
        "expected Mismatch outcome on mid-prefix byte flip, got {:?}",
        session.outcome
    );

    let err = manager
        .commit_verified_replacement(&session, true, None)
        .await
        .unwrap_err();

    assert!(
        matches!(
            &err,
            LinkReplacementOperationError::VerificationRejected(
                LinkReplacementVerificationOutcome::Mismatch(_)
            )
        ),
        "expected a mismatch rejection on commit for the mid-prefix byte flip, got {err:?}"
    );

    let prefix_after = std::fs::read(&part_path).unwrap();
    assert_eq!(
        prefix_after, prefix_before,
        "local partial file must stay byte-for-byte identical after rejection"
    );

    let in_memory = manager
        .jobs()
        .into_iter()
        .find(|j| j.persisted.id == job_id)
        .unwrap();
    assert_eq!(in_memory.persisted.source_path, original_source);

    let persisted = DownloadHistoryStore::new(dir.path()).load().unwrap();
    let persisted_job = persisted
        .into_iter()
        .find(|j| j.persisted.id == job_id)
        .unwrap();
    assert_eq!(
        persisted_job.persisted.source_path, original_source,
        "saved history must still point at the original source link"
    );

    let history_text =
        std::fs::read_to_string(dir.path().join("download-history.json")).unwrap();
    assert!(!history_text.contains("benchSecret"));
    assert!(!history_text.contains("mirrorSecret"));
}
