use async_trait::async_trait;
use chrono::{DateTime, Utc};
use downdone_core::{
    cloud::coordinator::Clock,
    downloads::{
        DownloadEngine, DownloadEngineProgress, DownloadExecutionOutcome, DownloadManager,
        DownloadManagerConfig, DownloadRequest, JobControl, ProgressSink,
    },
    models::download_job::{
        DownloadEngineKind as Kind, DownloadJob, DownloadStatus as Status, LinkResourceType,
        PersistedDownloadJob, TorrentSettings,
    },
    platform::SleepProtecting,
    stores::DownloadHistoryStore,
};
use std::{
    collections::{BTreeMap, HashMap},
    sync::{
        atomic::{AtomicBool, AtomicUsize, Ordering},
        Arc, Mutex,
    },
};
use tempfile::TempDir;
use tokio::sync::Notify;
use uuid::Uuid;

struct ManualClock(Mutex<DateTime<Utc>>);
impl Clock for ManualClock {
    fn now(&self) -> DateTime<Utc> {
        *self.0.lock().unwrap()
    }
}
impl ManualClock {
    fn advance(&self, seconds: i64) {
        let mut t = self.0.lock().unwrap();
        *t += chrono::Duration::seconds(seconds);
    }
}
#[derive(Default)]
struct Sleep {
    active: AtomicBool,
    acquire_count: AtomicUsize,
    release_count: AtomicUsize,
}
impl SleepProtecting for Sleep {
    fn acquire(&self) {
        self.acquire_count.fetch_add(1, Ordering::SeqCst);
        self.active.store(true, Ordering::SeqCst);
    }
    fn release(&self) {
        self.release_count.fetch_add(1, Ordering::SeqCst);
        self.active.store(false, Ordering::SeqCst);
    }
    fn is_active(&self) -> bool {
        self.active.load(Ordering::SeqCst)
    }
}
struct Engine {
    kind: Kind,
    done: Notify,
    cancelled: Mutex<Vec<Uuid>>,
    stopped_seeding: Mutex<Vec<Uuid>>,
    pause: bool,
    fail: AtomicBool,
    resumable: bool,
}
impl Engine {
    fn new(kind: Kind) -> Self {
        Self {
            kind,
            done: Notify::new(),
            cancelled: Mutex::new(Vec::new()),
            stopped_seeding: Mutex::new(Vec::new()),
            pause: true,
            fail: AtomicBool::new(false),
            resumable: kind == Kind::P2pShare,
        }
    }
}
#[async_trait]
impl DownloadEngine for Engine {
    fn kind(&self) -> Kind {
        self.kind
    }
    fn supports_pause(&self, _: &DownloadJob) -> bool {
        self.pause && self.kind != Kind::Rclone
    }
    async fn execute(
        &self,
        _: &DownloadJob,
        control: JobControl,
        _: ProgressSink,
    ) -> DownloadExecutionOutcome {
        tokio::select! {_ = self.done.notified()=>if self.fail.load(Ordering::SeqCst) { DownloadExecutionOutcome::Failed("failure".into()) } else { DownloadExecutionOutcome::Completed },_ = control.cancelled()=>DownloadExecutionOutcome::Paused,_ = control.paused()=>DownloadExecutionOutcome::Paused}
    }
    async fn cancel_queued(&self, j: &DownloadJob) {
        self.cancelled.lock().unwrap().push(j.persisted.id);
    }
    async fn stop_seeding(&self, job_id: Uuid) {
        self.stopped_seeding.lock().unwrap().push(job_id);
    }
    fn has_resumable_state(&self, _: Uuid) -> bool {
        self.resumable
    }
    fn has_torrent_source(&self, _: Uuid) -> bool {
        true
    }
}
struct Fixture {
    _dir: TempDir,
    manager: DownloadManager,
    sleep: Arc<Sleep>,
    clock: Arc<ManualClock>,
    normal: Arc<Engine>,
    torrent: Arc<Engine>,
    p2p: Arc<Engine>,
    rclone: Arc<Engine>,
}
impl Fixture {
    fn new(limit: usize) -> Self {
        let dir = tempfile::tempdir().unwrap();
        let sleep = Arc::new(Sleep::default());
        let clock = Arc::new(ManualClock(Mutex::new(Utc::now())));
        let normal = Arc::new(Engine::new(Kind::PublicHttp));
        let torrent = Arc::new(Engine::new(Kind::Torrent));
        let p2p = Arc::new(Engine::new(Kind::P2pShare));
        let rclone = Arc::new(Engine::new(Kind::Rclone));
        let mut engines: HashMap<Kind, Arc<dyn DownloadEngine>> = HashMap::new();
        engines.insert(Kind::PublicHttp, normal.clone());
        engines.insert(Kind::Torrent, torrent.clone());
        engines.insert(Kind::Rclone, rclone.clone());
        engines.insert(Kind::P2pShare, p2p.clone());
        for kind in [
            Kind::Aria2,
            Kind::CloudPublic,
            Kind::Ytdlp,
            Kind::Webkit,
            Kind::LanShare,
        ] {
            engines.insert(kind, Arc::new(Engine::new(kind)));
        }
        let config = DownloadManagerConfig {
            max_concurrent_downloads: limit,
            ..Default::default()
        };
        let manager = DownloadManager::new(
            DownloadHistoryStore::new(dir.path()),
            sleep.clone(),
            engines,
            clock.clone(),
            config,
        )
        .unwrap();
        Self {
            _dir: dir,
            manager,
            sleep,
            clock,
            normal,
            torrent,
            p2p,
            rclone,
        }
    }
}
fn request(kind: Kind, name: &str) -> DownloadRequest {
    DownloadRequest {
        account_id: String::new(),
        remote_name: String::new(),
        public_key: None,
        provider_id: String::new(),
        engine_id: kind,
        is_directory: false,
        resource_type: LinkResourceType::File,
        source_path: name.into(),
        name: name.into(),
        local_path: name.into(),
        expected_size: Some(1000),
        allow_overwrite: false,
        metadata: BTreeMap::new(),
        torrent: None,
        transient_source_url: None,
    }
}
fn status(m: &DownloadManager, id: Uuid) -> Status {
    m.jobs()
        .into_iter()
        .find(|j| j.persisted.id == id)
        .unwrap()
        .persisted
        .status
}
async fn tick() {
    for _ in 0..10 {
        tokio::task::yield_now().await;
    }
}
#[tokio::test]
async fn sequential_fifo_and_sleep() {
    let f = Fixture::new(1);
    let ids = f.manager.enqueue(vec![
        request(Kind::PublicHttp, "a"),
        request(Kind::PublicHttp, "b"),
        request(Kind::PublicHttp, "c"),
    ]);
    tick().await;
    assert_eq!(status(&f.manager, ids[0]), Status::Preparing);
    assert!(f.sleep.is_active());
    for id in &ids {
        f.clock.advance(1);
        f.normal.done.notify_one();
        tick().await;
        assert_eq!(status(&f.manager, *id), Status::Completed);
    }
    assert!(!f.sleep.is_active());
    let jobs = f.manager.jobs();
    for pair in jobs.windows(2) {
        assert!(pair[1].persisted.started_at >= pair[0].persisted.completed_at);
    }
}
#[tokio::test]
async fn rclone_account_serialization() {
    let f = Fixture::new(2);
    let mut a = request(Kind::Rclone, "a");
    a.account_id = "A".into();
    let mut b = request(Kind::Rclone, "b");
    b.account_id = "A".into();
    let mut c = request(Kind::Rclone, "c");
    c.account_id = "B".into();
    let ids = f.manager.enqueue(vec![a, b, c]);
    assert_eq!(status(&f.manager, ids[0]), Status::Preparing);
    assert_eq!(status(&f.manager, ids[1]), Status::Queued);
    assert_eq!(status(&f.manager, ids[2]), Status::Preparing);
    tick().await;
    f.rclone.done.notify_one();
    tick().await;
    // Either active transfer may finish first; A2 only starts after A1.
    if status(&f.manager, ids[0]) == Status::Preparing {
        assert_eq!(status(&f.manager, ids[1]), Status::Queued);
        f.rclone.done.notify_one();
        tick().await;
    }
    assert_eq!(status(&f.manager, ids[0]), Status::Completed);
    assert_eq!(status(&f.manager, ids[1]), Status::Preparing);
}
#[tokio::test]
async fn torrent_pool_and_pause() {
    let f = Fixture::new(1);
    let ids = f.manager.enqueue(vec![
        request(Kind::PublicHttp, "a"),
        request(Kind::Torrent, "b"),
        request(Kind::Torrent, "c"),
    ]);
    tick().await;
    assert_eq!(status(&f.manager, ids[0]), Status::Preparing);
    assert_eq!(status(&f.manager, ids[1]), Status::Preparing);
    assert_eq!(status(&f.manager, ids[2]), Status::Queued);
    f.manager.pause(ids[1]).await;
    assert_eq!(status(&f.manager, ids[1]), Status::Paused);
    assert_eq!(status(&f.manager, ids[2]), Status::Preparing);
    let _ = &f.torrent;
}
#[tokio::test]
async fn pause_resume_and_duplicate() {
    let f = Fixture::new(1);
    let r = request(Kind::PublicHttp, "a");
    let ids = f
        .manager
        .enqueue(vec![r.clone(), request(Kind::PublicHttp, "b")]);
    tick().await;
    f.manager.apply_progress(
        ids[0],
        DownloadEngineProgress {
            bytes_downloaded: 42,
            ..Default::default()
        },
    );
    let original = f.manager.jobs()[0].clone();
    assert!(f.manager.can_pause(&original));
    let mut job = original.clone();
    job.persisted
        .metadata
        .insert("browserDownload".into(), "true".into());
    assert!(!f.manager.can_pause(&job));
    job = original.clone();
    job.persisted.engine_id = Kind::Aria2;
    job.persisted
        .metadata
        .insert("acceptRanges".into(), "false".into());
    assert!(!f.manager.can_pause(&job));
    job = original.clone();
    job.persisted.engine_id = Kind::Torrent;
    job.stage = Some("seeding".into());
    assert!(!f.manager.can_pause(&job));
    job = original.clone();
    job.persisted.engine_id = Kind::P2pShare;
    job.stage = Some("verifying".into());
    assert!(!f.manager.can_pause(&job));
    job = original;
    job.persisted.engine_id = Kind::Rclone;
    assert!(!f.manager.can_pause(&job));
    f.manager.pause(ids[0]).await;
    assert_eq!(status(&f.manager, ids[0]), Status::Paused);
    assert_eq!(status(&f.manager, ids[1]), Status::Preparing);
    assert_eq!(f.manager.enqueue(vec![r]), vec![ids[0]]);
    assert_eq!(status(&f.manager, ids[0]), Status::Queued);
    assert_eq!(f.manager.jobs()[0].persisted.bytes_downloaded, 42);
}
#[tokio::test]
async fn cancel_retry_redownload() {
    let f = Fixture::new(1);
    let ids = f.manager.enqueue(vec![
        request(Kind::PublicHttp, "a"),
        request(Kind::PublicHttp, "b"),
    ]);
    tick().await;
    f.manager.cancel(ids[1]).await;
    assert_eq!(status(&f.manager, ids[1]), Status::Cancelled);
    assert_eq!(*f.normal.cancelled.lock().unwrap(), vec![ids[1]]);
    f.manager.cancel(ids[0]).await;
    assert_eq!(status(&f.manager, ids[0]), Status::Cancelled);
    let new = f.manager.retry(ids[0]).unwrap();
    tick().await;
    f.normal.done.notify_one();
    tick().await;
    assert_eq!(status(&f.manager, new), Status::Completed);
    assert_ne!(f.manager.redownload(new).unwrap(), new);
    let mut web = f.manager.jobs()[0].clone();
    web.persisted.engine_id = Kind::Webkit;
    assert!(!f.manager.can_retry(&web));
    web.persisted.engine_id = Kind::LanShare;
    assert!(!f.manager.can_retry(&web));

    let p = Fixture::new(1);
    p.p2p.fail.store(true, Ordering::SeqCst);
    let id = p.manager.enqueue(vec![request(Kind::P2pShare, "peer")])[0];
    tick().await;
    p.manager.apply_progress(
        id,
        DownloadEngineProgress {
            bytes_downloaded: 123,
            ..Default::default()
        },
    );
    p.p2p.done.notify_one();
    tick().await;
    assert_eq!(status(&p.manager, id), Status::Failed);
    assert_eq!(p.manager.retry(id), Some(id));
    assert_eq!(p.manager.jobs()[0].persisted.bytes_downloaded, 123);
    assert!(!p.manager.jobs()[0].persisted.allow_overwrite);
}
#[tokio::test]
async fn history_cleanup_and_persistence() {
    let f = Fixture::new(1);
    let ids = f.manager.enqueue(vec![
        request(Kind::PublicHttp, "a"),
        request(Kind::PublicHttp, "b"),
    ]);
    tick().await;
    f.manager.remove_job(ids[0]);
    f.manager.clear_history();
    assert_eq!(f.manager.jobs().len(), 2);
    let path = f._dir.path().join("download-history.json");
    let before = std::fs::read(&path).unwrap();
    f.manager.apply_progress(
        ids[0],
        DownloadEngineProgress {
            bytes_downloaded: 77,
            ..Default::default()
        },
    );
    assert_eq!(std::fs::read(&path).unwrap(), before);
    f.clock.advance(10);
    f.manager.apply_progress(
        ids[0],
        DownloadEngineProgress {
            bytes_downloaded: 88,
            ..Default::default()
        },
    );
    assert_ne!(std::fs::read(&path).unwrap(), before);
    f.manager.cancel(ids[1]).await;
    f.manager.clear_attention_jobs();
    assert_eq!(f.manager.jobs().len(), 1);
    let g = Fixture::new(1);
    g.normal.fail.store(true, Ordering::SeqCst);
    let ids = g.manager.enqueue(vec![
        request(Kind::PublicHttp, "same"),
        request(Kind::PublicHttp, "same"),
        request(Kind::PublicHttp, "last"),
    ]);
    tick().await;
    g.normal.done.notify_one();
    tick().await;
    assert_eq!(status(&g.manager, ids[0]), Status::Failed);
    assert_eq!(status(&g.manager, ids[1]), Status::Preparing);
    g.normal.done.notify_one();
    tick().await;
    assert_eq!(status(&g.manager, ids[1]), Status::Failed);
    assert_eq!(status(&g.manager, ids[2]), Status::Preparing);
    g.manager.remove_job(ids[1]);
    assert_eq!(g.manager.jobs().len(), 1);
    g.manager.pause(ids[2]).await;
    g.manager.clear_history();
    assert_eq!(status(&g.manager, ids[2]), Status::Paused);
}
#[tokio::test]
async fn speed_ema_and_indeterminate() {
    let f = Fixture::new(1);
    let id = f.manager.enqueue(vec![request(Kind::PublicHttp, "a")])[0];
    let progress = |n| DownloadEngineProgress {
        bytes_downloaded: n,
        total_bytes: Some(1000),
        ..Default::default()
    };
    f.manager.apply_progress(id, progress(0));
    f.clock.advance(1);
    f.manager.apply_progress(id, progress(100));
    assert_eq!(f.manager.jobs()[0].speed, Some(100.0));
    f.clock.advance(1);
    f.manager.apply_progress(id, progress(300));
    assert_eq!(f.manager.jobs()[0].speed, Some(130.0));
    f.manager.apply_progress(
        id,
        DownloadEngineProgress {
            indeterminate: true,
            ..progress(400)
        },
    );
    let j = &f.manager.jobs()[0];
    assert_eq!(j.persisted.bytes_downloaded, 0);
    assert_eq!(j.persisted.total_bytes, None);
    assert_eq!(j.speed, None);
}

#[tokio::test]
async fn cancel_all_cancels_active_and_queued_and_releases_sleep() {
    let f = Fixture::new(1);
    let ids = f.manager.enqueue(vec![
        request(Kind::PublicHttp, "active"),
        request(Kind::PublicHttp, "queued"),
    ]);
    tick().await;
    assert!(f.sleep.is_active());
    f.manager.cancel_all_immediately().await;
    assert!(ids
        .iter()
        .all(|id| status(&f.manager, *id) == Status::Cancelled));
    assert_eq!(*f.normal.cancelled.lock().unwrap(), vec![ids[1]]);
    assert!(!f.sleep.is_active());
}

#[tokio::test]
async fn resume_and_resume_all_mark_torrents() {
    let f = Fixture::new(2);
    let ids = f.manager.enqueue(vec![
        request(Kind::Torrent, "torrent"),
        request(Kind::PublicHttp, "one"),
        request(Kind::PublicHttp, "two"),
    ]);
    tick().await;
    for id in &ids {
        f.manager.pause(*id).await;
    }
    f.manager.resume(ids[0]);
    let job = f
        .manager
        .jobs()
        .into_iter()
        .find(|j| j.persisted.id == ids[0])
        .unwrap();
    assert_eq!(job.persisted.status, Status::Preparing);
    assert_eq!(
        job.persisted
            .metadata
            .get("torrentResume")
            .map(String::as_str),
        Some("true")
    );
    f.manager.resume_all();
    assert!(ids
        .iter()
        .all(|id| status(&f.manager, *id) == Status::Preparing));
}

#[tokio::test]
async fn paused_p2p_cancel_calls_engine() {
    let f = Fixture::new(1);
    let id = f.manager.enqueue(vec![request(Kind::P2pShare, "peer")])[0];
    tick().await;
    f.manager.pause(id).await;
    f.manager.cancel(id).await;
    assert_eq!(status(&f.manager, id), Status::Cancelled);
    assert_eq!(*f.p2p.cancelled.lock().unwrap(), vec![id]);
}

#[tokio::test]
async fn progress_without_total_preserves_expected_size_and_eta() {
    let f = Fixture::new(1);
    let id = f.manager.enqueue(vec![request(Kind::PublicHttp, "sized")])[0];
    f.manager
        .apply_progress(id, DownloadEngineProgress::default());
    f.clock.advance(1);
    f.manager.apply_progress(
        id,
        DownloadEngineProgress {
            bytes_downloaded: 100,
            ..Default::default()
        },
    );
    let job = &f.manager.jobs()[0];
    assert_eq!(job.persisted.total_bytes, Some(1000));
    assert_eq!(job.eta, Some(9.0));
}

#[tokio::test]
async fn enqueue_paused_match_refreshes_transient_url() {
    let f = Fixture::new(1);
    let mut r = request(Kind::PublicHttp, "url");
    r.transient_source_url = Some(url::Url::parse("https://example.com/old").unwrap());
    let id = f.manager.enqueue(vec![r.clone()])[0];
    tick().await;
    f.manager.pause(id).await;
    r.transient_source_url = Some(url::Url::parse("https://example.com/new").unwrap());
    assert_eq!(f.manager.enqueue(vec![r]), vec![id]);
    assert_eq!(
        f.manager.jobs()[0]
            .transient_source_url
            .as_ref()
            .map(url::Url::as_str),
        Some("https://example.com/new")
    );
}

struct RcloneRunner {
    pending: bool,
}
#[async_trait]
impl downdone_core::platform::ProcessRunning for RcloneRunner {
    async fn run(
        &self,
        _: &std::path::Path,
        _: &[String],
        _: std::time::Duration,
        _: Option<&HashMap<String, String>>,
        handler: Option<downdone_core::platform::ProcessOutputHandler>,
    ) -> Result<downdone_core::platform::ProcessResult, downdone_core::platform::PlatformError>
    {
        if self.pending {
            std::future::pending::<()>().await;
        }
        if let Some(handler) = handler {
            handler(
                downdone_core::platform::ProcessStream::Stderr,
                b"{\"stats\":{\"bytes\":17,\"totalBytes\":30}}\n",
            );
        }
        Ok(downdone_core::platform::ProcessResult {
            exit_code: 0,
            stdout: vec![],
            stderr: vec![],
            timed_out: false,
        })
    }
}

#[tokio::test]
async fn rclone_engine_completes_and_cancels() {
    use downdone_core::{
        cloud::runtime_session::RcloneRuntimeSession, downloads::RcloneDownloadEngine,
        rclone::service::RcloneConfigMode,
    };
    let dir = tempfile::tempdir().unwrap();
    for pending in [false, true] {
        let engine = Arc::new(RcloneDownloadEngine {
            rclone_path: "rclone".into(),
            runner: Arc::new(RcloneRunner { pending }),
            session: Arc::new(RcloneRuntimeSession::new(dir.path()).unwrap()),
            coordinator: None,
            mode: RcloneConfigMode::Standard,
        });
        let mut engines: HashMap<Kind, Arc<dyn DownloadEngine>> = HashMap::new();
        engines.insert(Kind::Rclone, engine);
        let manager = DownloadManager::new(
            DownloadHistoryStore::new(dir.path().join(if pending {
                "pending"
            } else {
                "complete"
            })),
            Arc::new(Sleep::default()),
            engines,
            Arc::new(ManualClock(Mutex::new(Utc::now()))),
            DownloadManagerConfig::default(),
        )
        .unwrap();
        let mut r = request(Kind::Rclone, "file");
        r.local_path = dir
            .path()
            .join(if pending {
                "pending-file"
            } else {
                "completed-file"
            })
            .to_string_lossy()
            .into_owned();
        let id = manager.enqueue(vec![r])[0];
        tick().await;
        if pending {
            manager.cancel(id).await;
        }
        assert_eq!(
            status(&manager, id),
            if pending {
                Status::Cancelled
            } else {
                Status::Completed
            }
        );
    }
}

#[tokio::test]
async fn sleep_protector_acquires_once_across_ticks_and_releases_once() {
    let f = Fixture::new(1);
    let id = f.manager.enqueue(vec![request(Kind::PublicHttp, "tick")])[0];
    tick().await;
    assert_eq!(f.sleep.acquire_count.load(Ordering::SeqCst), 1);
    assert_eq!(f.sleep.release_count.load(Ordering::SeqCst), 0);
    for bytes in [100, 200, 300, 400, 500] {
        f.clock.advance(1);
        f.manager.apply_progress(
            id,
            DownloadEngineProgress {
                bytes_downloaded: bytes,
                total_bytes: Some(1000),
                ..Default::default()
            },
        );
    }
    assert_eq!(f.sleep.acquire_count.load(Ordering::SeqCst), 1);
    assert_eq!(f.sleep.release_count.load(Ordering::SeqCst), 0);
    f.normal.done.notify_one();
    tick().await;
    assert_eq!(status(&f.manager, id), Status::Completed);
    assert_eq!(f.sleep.acquire_count.load(Ordering::SeqCst), 1);
    assert_eq!(f.sleep.release_count.load(Ordering::SeqCst), 1);
    assert!(!f.sleep.is_active());

    // Dropping manager while an external active job holds sleep releases it cleanly.
    let dir = tempfile::tempdir().unwrap();
    let drop_sleep = Arc::new(Sleep::default());
    let manager = DownloadManager::new(
        DownloadHistoryStore::new(dir.path()),
        drop_sleep.clone(),
        HashMap::new(),
        Arc::new(ManualClock(Mutex::new(Utc::now()))),
        DownloadManagerConfig::default(),
    )
    .unwrap();
    let ext_id = Uuid::new_v4();
    manager.update_external_job(ext_id, |j| {
        j.persisted.name = "p2p.bin".into();
        j.persisted.status = Status::Downloading;
    });
    assert_eq!(drop_sleep.acquire_count.load(Ordering::SeqCst), 1);
    assert_eq!(drop_sleep.release_count.load(Ordering::SeqCst), 0);
    drop(manager);
    assert_eq!(drop_sleep.release_count.load(Ordering::SeqCst), 1);
    assert!(!drop_sleep.is_active());
}

#[tokio::test]
async fn update_config_starts_waiting_jobs_and_toggles_sleep() {
    let f = Fixture::new(1);
    let ids = f.manager.enqueue(vec![
        request(Kind::PublicHttp, "one"),
        request(Kind::PublicHttp, "two"),
        request(Kind::PublicHttp, "three"),
    ]);
    tick().await;
    assert_eq!(status(&f.manager, ids[0]), Status::Preparing);
    assert_eq!(status(&f.manager, ids[1]), Status::Queued);
    assert_eq!(status(&f.manager, ids[2]), Status::Queued);
    assert_eq!(f.sleep.acquire_count.load(Ordering::SeqCst), 1);
    assert!(f.sleep.is_active());

    let mut cfg = f.manager.config();
    cfg.max_concurrent_downloads = 3;
    cfg.prevent_sleep_during_downloads = false;
    f.manager.update_config(cfg);
    tick().await;

    assert_eq!(f.manager.config().max_concurrent_downloads, 3);
    assert!(!f.manager.config().prevent_sleep_during_downloads);
    assert_eq!(status(&f.manager, ids[1]), Status::Preparing);
    assert_eq!(status(&f.manager, ids[2]), Status::Preparing);
    assert!(!f.sleep.is_active());
    assert_eq!(f.sleep.release_count.load(Ordering::SeqCst), 1);

    let mut cfg = f.manager.config();
    cfg.prevent_sleep_during_downloads = true;
    f.manager.update_config(cfg);
    assert!(f.sleep.is_active());
    assert_eq!(f.sleep.acquire_count.load(Ordering::SeqCst), 2);
}

#[tokio::test]
async fn enqueue_job_and_stop_seeding_behavior() {
    let f = Fixture::new(2);
    let http1 = DownloadJob::new_http(
        "https://example.com/archive.zip",
        "archive.zip",
        "/tmp/archive.zip",
        Some(2048),
    );
    let enqueued = f.manager.enqueue_job(http1);
    assert_eq!(enqueued.persisted.engine_id, Kind::Aria2);
    assert_eq!(
        enqueued.persisted.provider_label.as_deref(),
        Some("Direct HTTP")
    );
    // Deduplicates active identical source + dest.
    let http_dup = DownloadJob::new_http(
        "https://example.com/archive.zip",
        "archive.zip",
        "/tmp/archive.zip",
        Some(2048),
    );
    let dedup = f.manager.enqueue_job(http_dup);
    assert_eq!(dedup.persisted.id, enqueued.persisted.id);

    // Torrent job: stop_seeding does nothing while downloading, completes cleanly while seeding.
    let torrent_job = DownloadJob::new_torrent(
        "magnet:?xt=urn:btih:0123456789abcdef",
        "linux.iso",
        "/tmp/linux.iso",
        None,
        Some(vec![1, 2]),
        Some("/tmp/cache.torrent".into()),
    );
    let t = f.manager.enqueue_job(torrent_job);
    tick().await;
    f.manager.apply_progress(
        t.persisted.id,
        DownloadEngineProgress {
            bytes_downloaded: 500,
            total_bytes: Some(1000),
            stage: Some("downloading".into()),
            ..Default::default()
        },
    );
    f.manager.stop_seeding(t.persisted.id);
    tick().await;
    assert_eq!(status(&f.manager, t.persisted.id), Status::Downloading);
    assert!(f.torrent.stopped_seeding.lock().unwrap().is_empty());

    f.manager.apply_progress(
        t.persisted.id,
        DownloadEngineProgress {
            bytes_downloaded: 1000,
            total_bytes: Some(1000),
            stage: Some("seeding".into()),
            ..Default::default()
        },
    );
    f.manager.stop_seeding(t.persisted.id);
    tick().await;
    assert_eq!(
        *f.torrent.stopped_seeding.lock().unwrap(),
        vec![t.persisted.id]
    );
    assert_eq!(status(&f.manager, t.persisted.id), Status::Completed);
}

#[tokio::test]
async fn external_job_and_shutdown() {
    let f = Fixture::new(1);
    let ext_id = Uuid::new_v4();
    f.manager.update_external_job(ext_id, |j| {
        j.persisted.name = "shared.zip".into();
        j.persisted.local_path = "/tmp/shared.zip".into();
        j.persisted.status = Status::Downloading;
        j.persisted.bytes_downloaded = 50;
        j.persisted.total_bytes = Some(100);
    });
    assert!(f.sleep.is_active());
    assert_eq!(status(&f.manager, ext_id), Status::Downloading);
    f.manager.update_external_job(ext_id, |j| {
        j.persisted.bytes_downloaded = 100;
        j.persisted.status = Status::Completed;
    });
    assert_eq!(status(&f.manager, ext_id), Status::Completed);
    assert!(!f.sleep.is_active());

    let ids = f.manager.enqueue(vec![
        request(Kind::PublicHttp, "run"),
        request(Kind::PublicHttp, "wait"),
    ]);
    tick().await;
    assert!(f.sleep.is_active());
    f.manager.shutdown();
    tick().await;
    assert!(!f.sleep.is_active());
    assert_eq!(status(&f.manager, ids[0]), Status::Cancelled);
    assert_eq!(status(&f.manager, ids[1]), Status::Cancelled);
}

#[test]
fn persisted_job_backwards_compat_new_fields_and_torrent_settings() {
    let old_json = serde_json::json!({
        "id": Uuid::new_v4(),
        "accountID": "",
        "remoteName": "",
        "providerID": "http",
        "engineID": "aria2",
        "isDirectory": false,
        "resourceType": "file",
        "sourcePath": "https://example.com/file.bin",
        "name": "file.bin",
        "localPath": "/tmp/file.bin",
        "allowOverwrite": false,
        "metadata": {},
        "addedAt": "2026-01-01T00:00:00Z",
        "status": "completed",
        "bytesDownloaded": 100,
        "totalBytes": 100,
        "schemaVersion": 4
    });
    let parsed: PersistedDownloadJob = serde_json::from_value(old_json).unwrap();
    assert!(parsed.media_options_json.is_none());
    assert!(parsed.selected_torrent_files.is_none());
    assert!(parsed.torrent_metadata_path.is_none());
    assert!(parsed.provider_label.is_none());
    assert!(parsed.media_thumbnail_url.is_none());

    let mut media = DownloadJob::new_media(
        "https://youtube.com/watch?v=abc",
        "Demo Video",
        "/tmp/Demo Video.mp4",
        Some(r#"{"format":"mp4"}"#.into()),
        Some("https://img.example.com/thumb.jpg".into()),
    );
    media.persisted.provider_label = Some("YouTube".into());
    media.persisted.selected_torrent_files = Some(vec![1, 3]);
    media.persisted.torrent_metadata_path = Some("/tmp/meta.torrent".into());
    let serialized = serde_json::to_string(&media.persisted).unwrap();
    let roundtrip: PersistedDownloadJob = serde_json::from_str(&serialized).unwrap();
    assert_eq!(roundtrip.media_options_json.as_deref(), Some(r#"{"format":"mp4"}"#));
    assert_eq!(roundtrip.selected_torrent_files, Some(vec![1, 3]));
    assert_eq!(
        roundtrip.torrent_metadata_path.as_deref(),
        Some("/tmp/meta.torrent")
    );
    assert_eq!(roundtrip.provider_label.as_deref(), Some("YouTube"));
    assert_eq!(
        roundtrip.media_thumbnail_url.as_deref(),
        Some("https://img.example.com/thumb.jpg")
    );

    let cloud = DownloadJob::new_cloud_public(
        "google-drive",
        "Google Drive",
        "https://drive.google.com/file/d/123",
        "report.pdf",
        "/tmp/report.pdf",
        Some(512),
    );
    assert_eq!(cloud.persisted.engine_id, Kind::CloudPublic);
    assert_eq!(cloud.persisted.provider_label.as_deref(), Some("Google Drive"));
    assert_eq!(
        cloud.persisted.public_key.as_deref(),
        Some("https://drive.google.com/file/d/123")
    );

    let p2p = DownloadJob::new_p2p_share(
        "https://share.downdone.app/#token",
        "bundle.tar",
        "/tmp/bundle.tar",
        Some(4096),
    );
    assert_eq!(p2p.persisted.engine_id, Kind::P2pShare);
    assert_eq!(p2p.persisted.provider_label.as_deref(), Some("P2P Share"));

    let defaults = TorrentSettings::default();
    assert_eq!(defaults.max_concurrent_torrents, 2);
    assert_eq!(defaults.max_download_limit_kbps, 0);
    assert_eq!(defaults.max_upload_limit_kbps, 0);
    assert!(defaults.seed_after_download);
    assert_eq!(defaults.seed_ratio_limit, 1.0);
    assert_eq!(defaults.seed_time_minutes, 60);
    assert!(defaults.require_encryption);
    assert!(defaults.anonymous_mode);
    assert!(!defaults.trackers_only);
    assert!(defaults.enable_ipv6_dht);
    assert_eq!(defaults.listen_port, 0);
    assert_eq!(defaults.dht_listen_port, 0);

    let partial: TorrentSettings =
        serde_json::from_str(
            r#"{"maxConcurrentTorrents":4,"seedAfterDownload":false,"requireEncryption":false}"#,
        )
        .unwrap();
    assert_eq!(partial.max_concurrent_torrents, 4);
    assert!(!partial.seed_after_download);
    assert_eq!(partial.seed_time_minutes, 60);
    assert!(!partial.require_encryption);
    assert!(partial.anonymous_mode);
}
