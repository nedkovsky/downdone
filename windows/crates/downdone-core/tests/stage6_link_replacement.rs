use async_trait::async_trait;
use downdone_core::{
    cloud::coordinator::SystemClock,
    downloads::{
        volume::{BoundDestination, DestinationVolumes, VOLUME_KEY},
        DownloadEngine, DownloadExecutionOutcome, DownloadManager, DownloadManagerConfig,
        DownloadRequest, JobControl, LinkReplacementOperationError, ProgressSink,
    },
    http::{
        link_replacement::{
            DownloadLinkReplacementVerifier, HTTPRangeProbeResponse,
            LinkReplacementVerificationOutcome, RangeFetchFn, ResolveFn,
        },
        resolvers::{ResolvedLink, ResolvedLinkKind},
        PublicHttpDownloadEngine,
    },
    models::download_job::{
        DownloadEngineKind as Kind, DownloadJob, DownloadStatus as Status, LinkResourceType,
        PersistedDownloadJob,
    },
    platform::SleepProtecting,
    stores::{DownloadHistoryStore, StoreError},
};
use sha2::{Digest, Sha256};
use std::{
    collections::{BTreeMap, HashMap},
    io,
    path::{Path, PathBuf},
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc, Mutex,
    },
};
use tempfile::tempdir;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;
use tokio::sync::Notify;
use uuid::Uuid;

#[derive(Default)]
struct NoopSleep;
impl SleepProtecting for NoopSleep {
    fn acquire(&self) {}
    fn release(&self) {}
    fn is_active(&self) -> bool {
        false
    }
}

struct MockVolumes {
    online_id: Mutex<String>,
    root: PathBuf,
}
impl DestinationVolumes for MockVolumes {
    fn bind(&self, destination: &Path) -> io::Result<Option<BoundDestination>> {
        if !destination.starts_with(&self.root) {
            return Ok(None);
        }
        Ok(Some(BoundDestination {
            volume_id: self.online_id.lock().unwrap().clone(),
            label: Some("BackupSSD".to_string()),
            path: destination.to_path_buf(),
        }))
    }
    fn online(&self, volume_id: &str) -> bool {
        *self.online_id.lock().unwrap() == volume_id
    }
}

struct QuiesceTestEngine {
    started: Arc<Notify>,
    stopped: Arc<AtomicBool>,
}
#[async_trait]
impl DownloadEngine for QuiesceTestEngine {
    fn kind(&self) -> Kind {
        Kind::Aria2
    }
    fn supports_pause(&self, _job: &DownloadJob) -> bool {
        true
    }
    async fn execute(
        &self,
        _job: &DownloadJob,
        control: JobControl,
        _on_progress: ProgressSink,
    ) -> DownloadExecutionOutcome {
        self.started.notify_waiters();
        tokio::select! {
            _ = control.paused() => {
                self.stopped.store(true, Ordering::SeqCst);
                DownloadExecutionOutcome::Paused
            }
            _ = control.cancelled() => {
                DownloadExecutionOutcome::Cancelled
            }
        }
    }
}

fn synthetic_bytes(len: usize, seed: u8) -> Vec<u8> {
    (0..len)
        .map(|i| ((i.wrapping_mul(37).wrapping_add(seed as usize)) & 0xff) as u8)
        .collect()
}

fn sha256_hex(data: &[u8]) -> String {
    let d = Sha256::digest(data);
    d.iter().map(|b| format!("{b:02x}")).collect()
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
    metadata: BTreeMap<String, String>,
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
        metadata,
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

fn mock_verifier(total: u64, data: Vec<u8>, etag: &str, gate: Option<(Arc<Notify>, Arc<Notify>)>) -> DownloadLinkReplacementVerifier {
    let etag_owned = etag.to_string();
    let resolver: ResolveFn = Arc::new(move |raw| {
        Box::pin(async move {
            Ok(ResolvedLink {
                original_url: raw.clone(),
                direct_url: Some(raw),
                kind: ResolvedLinkKind::DirectHttp,
                provider_id: "http".into(),
                provider_name: "HTTP".into(),
                file_name: "file.bin".into(),
                size_bytes: Some(total),
                is_folder: false,
                supports_resume: true,
                folder_items: None,
                sha256: None,
                md5: None,
                warning: None,
                browser_reason: None,
                browser_message: None,
            })
        })
    });
    let fetcher: RangeFetchFn = Arc::new(move |url, start, end, _if_range, compute_sha| {
        let data = data.clone();
        let etag = etag_owned.clone();
        let gate = gate.clone();
        Box::pin(async move {
            if start == 0 && end == 0 {
                if let Some((entered, release)) = gate {
                    entered.notify_waiters();
                    release.notified().await;
                }
            }
            let slice = &data[start as usize..=end as usize];
            let sha = compute_sha.then(|| sha256_hex(slice));
            Ok(HTTPRangeProbeResponse {
                status_code: 206,
                final_url: url,
                content_type: Some("application/octet-stream".into()),
                content_disposition_attachment: false,
                content_encoding: None,
                content_range_start: Some(start),
                content_range_end: Some(end),
                content_range_total: Some(total),
                content_length: Some(slice.len() as u64),
                raw_etag: Some(etag),
                last_modified: None,
                wire_bytes_received: slice.len() as u64,
                sha256_digest: sha,
                html_sniffed: false,
                body_too_short_or_long: false,
            })
        })
    });
    DownloadLinkReplacementVerifier::with_custom_transport(false, resolver, fetcher)
}

#[tokio::test]
async fn concurrent_replacement_is_blocked_and_active_writer_quiesces_first() {
    let dir = tempdir().unwrap();
    let history_path = dir.path().join("history.json");
    let dest = dir.path().join("quiesce.bin");
    let data = synthetic_bytes(1024, 5);
    seed_contiguous_partial(&dest, &data[..256], "\"v1\"");

    let started = Arc::new(Notify::new());
    let stopped = Arc::new(AtomicBool::new(false));
    let mut engines: HashMap<Kind, Arc<dyn DownloadEngine>> = std::collections::HashMap::new();
    engines.insert(
        Kind::Aria2,
        Arc::new(QuiesceTestEngine {
            started: Arc::clone(&started),
            stopped: Arc::clone(&stopped),
        }),
    );

    let manager = DownloadManager::new(
        DownloadHistoryStore::new(&history_path),
        Arc::new(NoopSleep),
        engines,
        Arc::new(SystemClock),
        DownloadManagerConfig::default(),
    )
    .unwrap();

    let notified = started.notified();
    let job_id = manager.enqueue(vec![DownloadRequest {
        account_id: "http".into(),
        remote_name: String::new(),
        public_key: None,
        provider_id: "http".into(),
        engine_id: Kind::Aria2,
        resource_type: LinkResourceType::File,
        direction: Default::default(),
        destination_remote_path: String::new(),
        source_path: "https://old.example.test/quiesce.bin".into(),
        name: "quiesce.bin".into(),
        is_directory: false,
        local_path: dest.to_string_lossy().into_owned(),
        expected_size: Some(1024),
        allow_overwrite: false,
        metadata: BTreeMap::new(),
        transient_source_url: None,
        torrent: None,
    }])[0];
    notified.await;

    let gate_entered = Arc::new(Notify::new());
    let gate_release = Arc::new(Notify::new());
    let entered_wait = gate_entered.notified();
    let verifier = mock_verifier(
        1024,
        data,
        "\"v1\"",
        Some((Arc::clone(&gate_entered), Arc::clone(&gate_release))),
    );

    let mgr_clone = manager.clone();
    let v_clone = verifier.clone();
    let t1 = tokio::spawn(async move {
        mgr_clone
            .verify_replacement_link(
                job_id,
                "https://mirror.example.test/quiesce.bin",
                None,
                None,
                false,
                true,
                &v_clone,
                None,
            )
            .await
    });

    entered_wait.await;
    assert!(
        stopped.load(Ordering::SeqCst),
        "active writer must stop before verification starts"
    );

    let err = manager
        .verify_replacement_link(
            job_id,
            "https://mirror.example.test/quiesce.bin",
            None,
            None,
            false,
            true,
            &verifier,
            None,
        )
        .await
        .unwrap_err();
    assert_eq!(
        err,
        LinkReplacementOperationError::ConcurrentReplacementInProgress
    );

    gate_release.notify_waiters();
    let session = t1.await.unwrap().unwrap();
    assert!(matches!(
        session.outcome,
        LinkReplacementVerificationOutcome::VerifiedDirectResume {
            resume_offset: 256,
            ..
        }
    ));
}

#[tokio::test]
async fn persistence_failure_rolls_back_in_memory_job_cleanly() {
    let dir = tempdir().unwrap();
    let history_path = dir.path().join("history.json");
    let dest = dir.path().join("rollback.bin");
    let data = synthetic_bytes(1024, 11);
    seed_contiguous_partial(&dest, &data[..256], "\"v1\"");

    let job_id = Uuid::new_v4();
    let seeded = make_paused_job(
        job_id,
        "https://old.example.test/rollback.bin",
        &dest,
        1024,
        256,
        BTreeMap::new(),
    );
    let store = DownloadHistoryStore::new(&history_path);
    store.save(&[seeded]).unwrap();

    let manager = DownloadManager::new(
        store,
        Arc::new(NoopSleep),
        std::collections::HashMap::new(),
        Arc::new(SystemClock),
        DownloadManagerConfig::default(),
    )
    .unwrap();

    let verifier = mock_verifier(1024, data, "\"v1\"", None);
    let session = manager
        .verify_replacement_link(
            job_id,
            "https://new.example.test/rollback.bin",
            None,
            None,
            false,
            true,
            &verifier,
            None,
        )
        .await
        .unwrap();

    manager.set_store_save_hook(Some(Arc::new(|_| {
        Err(StoreError::Io(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "disk full",
        )))
    })));

    let err = manager
        .commit_verified_replacement(&session, false, None)
        .await
        .unwrap_err();
    assert!(matches!(
        err,
        LinkReplacementOperationError::PersistenceFailed(_)
    ));

    let job = manager.jobs().into_iter().find(|j| j.persisted.id == job_id).unwrap();
    assert_eq!(
        job.persisted.source_path,
        "https://old.example.test/rollback.bin"
    );
    assert_eq!(job.persisted.status, Status::Paused);
}

#[tokio::test]
async fn external_ssd_volume_guid_swap_with_same_mount_path_is_rejected() {
    let dir = tempdir().unwrap();
    let history_path = dir.path().join("history.json");
    let mount_root = dir.path().join("ExternalSSD");
    let dest = mount_root.join("Downloads").join("movie.bin");
    let data = synthetic_bytes(1024, 19);
    seed_contiguous_partial(&dest, &data[..256], "\"ssd1\"");

    let mut meta = BTreeMap::new();
    meta.insert(VOLUME_KEY.to_string(), r"\\?\Volume{11111111-1111-1111-1111-111111111111}\".to_string());
    let job_id = Uuid::new_v4();
    let seeded = make_paused_job(
        job_id,
        "https://old.example.test/movie.bin",
        &dest,
        1024,
        256,
        meta,
    );
    let store = DownloadHistoryStore::new(&history_path);
    store.save(&[seeded]).unwrap();

    let vols = Arc::new(MockVolumes {
        online_id: Mutex::new(r"\\?\Volume{11111111-1111-1111-1111-111111111111}\".to_string()),
        root: mount_root.clone(),
    });
    let manager = DownloadManager::with_volumes(
        store,
        Arc::new(NoopSleep),
        std::collections::HashMap::new(),
        Arc::new(SystemClock),
        DownloadManagerConfig::default(),
        vols.clone(),
    )
    .unwrap();

    let verifier = mock_verifier(1024, data, "\"ssd1\"", None);
    let session = manager
        .verify_replacement_link(
            job_id,
            "https://mirror.example.test/movie.bin",
            None,
            None,
            false,
            true,
            &verifier,
            None,
        )
        .await
        .unwrap();

    // Swap SSD under the exact same mount root
    *vols.online_id.lock().unwrap() =
        r"\\?\Volume{99999999-9999-9999-9999-999999999999}\".to_string();

    let err = manager
        .commit_verified_replacement(&session, false, None)
        .await
        .unwrap_err();
    assert_eq!(err, LinkReplacementOperationError::ExternalVolumeMismatch);
}

#[tokio::test]
async fn partial_mutation_during_verification_aborts_commit() {
    let dir = tempdir().unwrap();
    let history_path = dir.path().join("history.json");
    let dest = dir.path().join("mutated.bin");
    let data = synthetic_bytes(1024, 23);
    seed_contiguous_partial(&dest, &data[..256], "\"v1\"");

    let job_id = Uuid::new_v4();
    let store = DownloadHistoryStore::new(&history_path);
    store
        .save(&[make_paused_job(
            job_id,
            "https://old.example.test/mutated.bin",
            &dest,
            1024,
            256,
            BTreeMap::new(),
        )])
        .unwrap();
    let manager = DownloadManager::new(
        store,
        Arc::new(NoopSleep),
        std::collections::HashMap::new(),
        Arc::new(SystemClock),
        DownloadManagerConfig::default(),
    )
    .unwrap();

    let verifier = mock_verifier(1024, data, "\"v1\"", None);
    let session = manager
        .verify_replacement_link(
            job_id,
            "https://mirror.example.test/mutated.bin",
            None,
            None,
            false,
            true,
            &verifier,
            None,
        )
        .await
        .unwrap();

    // Tamper partial file between verify and commit
    let part = dir.path().join(".mutated.bin.downdone-part");
    std::fs::write(&part, vec![0xAAu8; 256]).unwrap();

    let err = manager
        .commit_verified_replacement(&session, false, None)
        .await
        .unwrap_err();
    assert_eq!(
        err,
        LinkReplacementOperationError::PartialMutatedDuringVerification
    );
}

#[tokio::test]
async fn browser_cancel_is_noop_and_explicit_restart_uses_separate_staging() {
    let dir = tempdir().unwrap();
    let dest = dir.path().join("restart.bin");
    let data = synthetic_bytes(1024, 31);
    seed_contiguous_partial(&dest, &data[..256], "\"v1\"");
    let old_part = dir.path().join(".restart.bin.downdone-part");

    let job_id = Uuid::new_v4();
    let store = DownloadHistoryStore::new(dir.path());
    store
        .save(&[make_paused_job(
            job_id,
            "https://old.example.test/restart.bin",
            &dest,
            1024,
            256,
            BTreeMap::new(),
        )])
        .unwrap();
    let manager = DownloadManager::new(
        store,
        Arc::new(NoopSleep),
        std::collections::HashMap::new(),
        Arc::new(SystemClock),
        DownloadManagerConfig::default(),
    )
    .unwrap();

    let sid1 = Uuid::new_v4();
    manager
        .register_browser_replacement_session(sid1, job_id)
        .await
        .unwrap();
    manager.cancel_browser_replacement_session(sid1);
    assert_eq!(
        manager.jobs()[0].persisted.source_path,
        "https://old.example.test/restart.bin"
    );

    let sid2 = Uuid::new_v4();
    manager
        .register_browser_replacement_session(sid2, job_id)
        .await
        .unwrap();
    let verifier = mock_verifier(1024, data, "\"v1\"", None);
    let decision = manager
        .evaluate_browser_replacement_download(
            sid2,
            "unexpected-name.zip",
            "https://cdn.example.test/dl?token=secret999",
            Some("https://share.example.test/page?id=1&token=secret999"),
            None,
            false,
            &verifier,
            None,
        )
        .await
        .unwrap();
    assert!(decision.is_ambiguous_filename);
    assert_eq!(
        manager.jobs()[0].persisted.source_path,
        "https://old.example.test/restart.bin"
    );

    let err = manager
        .restart_job_with_new_link(
            job_id,
            "https://new.example.test/restart.bin",
            false,
            None,
            None,
            false,
            None,
            false,
            false,
            None,
        )
        .await
        .unwrap_err();
    assert_eq!(err, LinkReplacementOperationError::RestartRequiresConfirmation);

    let report = manager
        .restart_job_with_new_link(
            job_id,
            "https://new.example.test/restart.bin?token=capSecret",
            true,
            None,
            Some("https://share.example.test/page?id=1&token=capSecret"),
            true,
            None,
            false,
            false,
            None,
        )
        .await
        .unwrap();
    assert!(report.used_separate_restart_staging);
    assert!(report
        .staging_file_path
        .as_deref()
        .is_some_and(|p| p.contains(".downdone.restart-")));
    assert!(old_part.is_file());
    let persisted_text = std::fs::read_to_string(dir.path().join("download-history.json")).unwrap();
    assert!(!persisted_text.contains("capSecret"));
}

#[tokio::test]
async fn atomic_link_replacement_resumes_same_uuid_and_separates_wire_bytes() {
    let dir = tempdir().unwrap();
    let history_path = dir.path().join("history.json");
    let dest = dir.path().join("mirror.bin");
    let payload = synthetic_bytes(4096, 41);
    let resume_offset = 1024usize;
    let etag = "\"mirror-v1\"";
    seed_contiguous_partial(&dest, &payload[..resume_offset], etag);

    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let srv_data = payload.clone();
    tokio::spawn(async move {
        loop {
            let Ok((mut sock, _)) = listener.accept().await else {
                break;
            };
            let data = srv_data.clone();
            tokio::spawn(async move {
                let mut buf = [0u8; 4096];
                let n = sock.read(&mut buf).await.unwrap_or(0);
                if n == 0 {
                    return;
                }
                let req = String::from_utf8_lossy(&buf[..n]);
                let range_line = req
                    .lines()
                    .find(|l| l.to_ascii_lowercase().starts_with("range:"));
                let (status, range_hdr, body): (&str, Option<String>, &[u8]) = if let Some(rl) =
                    range_line
                {
                    let spec = rl.split('=').nth(1).unwrap_or("").trim();
                    let parts: Vec<&str> = spec.split('-').collect();
                    let start: usize = parts.first().and_then(|s| s.parse().ok()).unwrap_or(0);
                    let end: usize = parts
                        .get(1)
                        .and_then(|s| if s.is_empty() { None } else { s.parse().ok() })
                        .unwrap_or(data.len() - 1)
                        .min(data.len() - 1);
                    (
                        "HTTP/1.1 206 Partial Content",
                        Some(format!("bytes {start}-{end}/{}", data.len())),
                        &data[start..=end],
                    )
                } else {
                    ("HTTP/1.1 200 OK", None, &data[..])
                };
                let mut hdrs = format!(
                    "{status}\r\nContent-Length: {}\r\nContent-Type: application/octet-stream\r\nAccept-Ranges: bytes\r\nETag: {etag}\r\nConnection: close\r\n",
                    body.len()
                );
                if let Some(rh) = range_hdr {
                    hdrs.push_str(&format!("Content-Range: {rh}\r\n"));
                }
                hdrs.push_str("\r\n");
                let _ = sock.write_all(hdrs.as_bytes()).await;
                let _ = sock.write_all(body).await;
            });
        }
    });

    let job_id = Uuid::new_v4();
    let store = DownloadHistoryStore::new(&history_path);
    store
        .save(&[make_paused_job(
            job_id,
            "https://expired.example.test/mirror.bin",
            &dest,
            payload.len() as u64,
            resume_offset as i64,
            BTreeMap::new(),
        )])
        .unwrap();

    let mut engines: std::collections::HashMap<Kind, Arc<dyn DownloadEngine>> =
        std::collections::HashMap::new();
    engines.insert(
        Kind::PublicHttp,
        Arc::new(PublicHttpDownloadEngine::new().with_allow_private_for_tests(true)),
    );
    let manager = DownloadManager::new(
        store,
        Arc::new(NoopSleep),
        engines,
        Arc::new(SystemClock),
        DownloadManagerConfig::default(),
    )
    .unwrap();

    let verifier = DownloadLinkReplacementVerifier::new(true);
    let mirror_url = format!("http://{addr}/mirror.bin");
    let session = manager
        .verify_replacement_link(
            job_id,
            &mirror_url,
            None,
            None,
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

    for _ in 0..200 {
        let current = manager.jobs().into_iter().find(|j| j.persisted.id == job_id).unwrap();
        if matches!(current.persisted.status, Status::Completed | Status::Failed) {
            break;
        }
        tokio::time::sleep(std::time::Duration::from_millis(25)).await;
    }

    let final_job = manager.jobs().into_iter().find(|j| j.persisted.id == job_id).unwrap();
    assert_eq!(final_job.persisted.status, Status::Completed);
    assert_eq!(std::fs::read(&dest).unwrap(), payload);
    assert_eq!(
        final_job.persisted.metadata.get("verificationWireBytes").map(String::as_str),
        Some("1025") // 1-byte probe + 1024-byte full-prefix SHA-256 read
    );
    assert_eq!(
        final_job.persisted.metadata.get("resumedWireBytes").map(String::as_str),
        Some("3072") // 4096 - 1024
    );
}
