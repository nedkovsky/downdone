use super::engine::*;
use super::volume::{DestinationVolumes, SystemVolumes, VOLUME_KEY};
use crate::{
    cloud::coordinator::Clock,
    downloads::upload::{UPLOAD_PERMISSION_DENIED_MARKER, UPLOAD_PERMISSION_DENIED_MESSAGE},
    models::download_job::{
        DownloadEngineKind as Kind, DownloadJob, DownloadStatus as Status, JobDirection,
        PersistedDownloadJob,
    },
    platform::SleepProtecting,
    stores::{DownloadHistoryStore, StoreError},
};
use chrono::{DateTime, Utc};
use std::{collections::BTreeMap, path::Path};
use std::{
    collections::{HashMap, HashSet},
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc, Mutex, RwLock,
    },
    time::Duration,
};
use tokio::sync::watch;
use uuid::Uuid;

pub const MAX_NETWORK_RETRY_ATTEMPTS: u32 = 3;

#[derive(Debug, Clone)]
pub struct DownloadManagerConfig {
    pub max_concurrent_downloads: usize,
    pub max_concurrent_torrent_downloads: usize,
    pub history_save_interval: Duration,
    pub prevent_sleep_during_downloads: bool,
}
impl Default for DownloadManagerConfig {
    fn default() -> Self {
        Self {
            max_concurrent_downloads: 1,
            max_concurrent_torrent_downloads: 1,
            history_save_interval: Duration::from_secs(10),
            prevent_sleep_during_downloads: true,
        }
    }
}
#[derive(Debug, Clone)]
pub struct DownloadEvent {
    pub jobs: Vec<DownloadJob>,
}
struct Running {
    control: JobControl,
    done: watch::Receiver<bool>,
    abort: tokio::task::AbortHandle,
    kind: Kind,
}
struct State {
    jobs: Vec<DownloadJob>,
    running: HashMap<Uuid, Running>,
    resumed: HashSet<Uuid>,
    stopping_seeding: HashSet<Uuid>,
    disk_interruptions: HashSet<Uuid>,
    samples: HashMap<Uuid, (DateTime<Utc>, i64, Option<f64>)>,
    pending_network_retries: Vec<Uuid>,
    network_retry_attempts: HashMap<Uuid, u32>,
    network_watcher: Option<tokio::task::AbortHandle>,
    last_save: Option<DateTime<Utc>>,
    config: DownloadManagerConfig,
    sleep_held: bool,
    shutting_down: bool,
}

pub type RclonePauseChecker = Arc<dyn Fn(&DownloadJob) -> bool + Send + Sync>;

struct Inner {
    state: Mutex<State>,
    store: DownloadHistoryStore,
    sleep: Arc<dyn SleepProtecting>,
    engines: HashMap<Kind, Arc<dyn DownloadEngine>>,
    clock: Arc<dyn Clock>,
    events: watch::Sender<DownloadEvent>,
    is_shutting_down: AtomicBool,
    rclone_pause_checker: RwLock<Option<RclonePauseChecker>>,
    volumes: Arc<dyn DestinationVolumes>,
}
impl Drop for Inner {
    fn drop(&mut self) {
        let mut s = self.state.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(watcher) = s.network_watcher.take() {
            watcher.abort();
        }
        if s.sleep_held {
            self.sleep.release();
            s.sleep_held = false;
        }
    }
}
#[derive(Clone)]
pub struct DownloadManager {
    inner: Arc<Inner>,
}
fn active(s: Status) -> bool {
    matches!(s, Status::Preparing | Status::Downloading)
}
fn terminal(s: Status) -> bool {
    matches!(
        s,
        Status::Completed | Status::Failed | Status::Cancelled | Status::Interrupted
    )
}
fn cancelled_before_start_message(job: &DownloadJob) -> &'static str {
    if job.persisted.direction == JobDirection::Upload {
        "Upload cancelled before starting."
    } else {
        "Download cancelled before starting."
    }
}
fn clear_live(j: &mut DownloadJob) {
    j.speed = None;
    j.eta = None;
    j.stage = None;
    j.peer_count = None;
    j.seeder_count = None;
    j.upload_speed = None;
    j.uploaded_bytes = None;
    j.seed_ratio = None;
    j.torrent_privacy = None;
    j.p2p_route = None;
    j.archive_current_entry = None;
}
fn prepare_job_for_requeue(j: &mut DownloadJob) {
    j.persisted.status = Status::Queued;
    j.persisted.completed_at = None;
    j.persisted.error_message = None;
    j.persisted.metadata.remove("uploadNeedsReconnect");
    if j.persisted.direction == JobDirection::Upload {
        j.persisted.bytes_downloaded = 0;
    }
    clear_live(j);
    if j.persisted.engine_id == Kind::Torrent {
        j.persisted
            .metadata
            .insert("torrentResume".into(), "true".into());
    }
    if j.persisted.engine_id == Kind::Rclone
        && j.persisted.is_directory
        && j.persisted.direction != JobDirection::Upload
    {
        j.persisted
            .metadata
            .insert("rcloneResume".into(), "true".into());
    }
    if j.persisted.engine_id == Kind::ArchiveExtract {
        j.persisted
            .metadata
            .insert("archiveResume".into(), "true".into());
    }
}
fn matches_request(j: &DownloadJob, r: &DownloadRequest) -> bool {
    let p = &j.persisted;
    let mut a = p.metadata.clone();
    let mut b = r.metadata.clone();
    a.remove("destinationVolumeLabel");
    b.remove("destinationVolumeLabel");
    a.remove("torrentResume");
    b.remove("torrentResume");
    a.remove("rcloneResume");
    b.remove("rcloneResume");
    a.remove("archiveResume");
    b.remove("archiveResume");
    p.local_path == r.local_path
        && p.source_path == r.source_path
        && p.engine_id == r.engine_id
        && p.direction == r.direction
        && p.destination_remote_path == r.destination_remote_path
        && p.provider_id == r.provider_id
        && p.account_id == r.account_id
        && p.remote_name == r.remote_name
        && p.public_key == r.public_key
        && p.is_directory == r.is_directory
        && p.allow_overwrite == r.allow_overwrite
        && p.torrent.as_ref().map(|t| &t.selected_indices)
            == r.torrent.as_ref().map(|t| &t.selected_indices)
        && a == b
}
async fn wait_done(wait: Option<watch::Receiver<bool>>) {
    if let Some(mut r) = wait {
        while !*r.borrow_and_update() {
            if r.changed().await.is_err() {
                break;
            }
        }
    }
}

fn same_transfer_identity(a: &DownloadJob, b: &DownloadJob) -> bool {
    if a.persisted.direction != b.persisted.direction {
        return false;
    }
    if a.persisted.local_path != b.persisted.local_path {
        return false;
    }
    if a.persisted.direction != JobDirection::Upload {
        return true;
    }
    a.persisted.account_id == b.persisted.account_id
        && a.persisted.remote_name == b.persisted.remote_name
        && a.persisted.destination_remote_path == b.persisted.destination_remote_path
}
fn is_resumable_at_launch(
    job: &DownloadJob,
    engines: &HashMap<Kind, Arc<dyn DownloadEngine>>,
) -> bool {
    let p = &job.persisted;
    if p.direction == JobDirection::Upload {
        return false;
    }
    if p.metadata
        .get("browserDownload")
        .is_some_and(|v| v == "true")
        && p.metadata
            .get("browserStaticDirectURL")
            .is_none_or(|v| v != "true")
    {
        return false;
    }
    match p.engine_id {
        Kind::Webkit | Kind::LanShare => false,
        Kind::Rclone
        | Kind::PublicHttp
        | Kind::Aria2
        | Kind::CloudPublic
        | Kind::Ytdlp
        | Kind::IcloudDrive => true,
        Kind::Torrent => {
            let engine_has_source = engines
                .get(&Kind::Torrent)
                .is_none_or(|e| e.has_torrent_source(p.id));
            let job_has_source = p.torrent.is_some()
                || !p.source_path.trim().is_empty()
                || p.torrent_metadata_path
                    .as_deref()
                    .is_some_and(|s| !s.trim().is_empty())
                || p.metadata
                    .get("torrentFilePath")
                    .is_some_and(|s| !s.trim().is_empty())
                || p.metadata
                    .get("torrent_file_path")
                    .is_some_and(|s| !s.trim().is_empty());
            engine_has_source && job_has_source
        }
        Kind::P2pShare => engines
            .get(&Kind::P2pShare)
            .is_some_and(|e| e.has_resumable_state(p.id)),
        Kind::ArchiveExtract => engines
            .get(&Kind::ArchiveExtract)
            .is_none_or(|e| e.has_archive_plan(p.id)),
    }
}

fn recover_launch_jobs(
    jobs: &mut [DownloadJob],
    engines: &HashMap<Kind, Arc<dyn DownloadEngine>>,
) -> bool {
    let mut changed = false;
    for job in jobs {
        job.speed = None;
        job.eta = None;
        if job.is_unfinished_at_launch() {
            changed = true;
            clear_live(job);
            if is_resumable_at_launch(job, engines) {
                job.persisted.status = Status::Paused;
                job.persisted.error_message = None;
                job.persisted.completed_at = None;
            } else {
                job.persisted.status = Status::Interrupted;
            }
        }
    }
    changed
}

fn contains_token(haystack_lower: &str, token: &str) -> bool {
    if token.is_empty() {
        return false;
    }
    let bytes = haystack_lower.as_bytes();
    let tbytes = token.as_bytes();
    let mut start = 0;
    while let Some(rel) = haystack_lower[start..].find(token) {
        let idx = start + rel;
        let end = idx + tbytes.len();
        let left_ok = idx == 0 || !bytes[idx - 1].is_ascii_alphanumeric();
        let right_ok = end == bytes.len() || !bytes[end].is_ascii_alphanumeric();
        if left_ok && right_ok {
            return true;
        }
        start = idx + 1;
    }
    false
}

fn contains_aria2_network_code(lower: &str) -> bool {
    const NETWORK_CODES: [&str; 6] = ["2", "6", "19", "22", "28", "29"];
    for prefix in ["error code ", "code "] {
        let mut search_from = 0;
        while let Some(rel) = lower[search_from..].find(prefix) {
            let num_start = search_from + rel + prefix.len();
            let rest = &lower[num_start..];
            for code in NETWORK_CODES {
                if let Some(after) = rest.strip_prefix(code) {
                    if after
                        .as_bytes()
                        .first()
                        .is_none_or(|b| !b.is_ascii_alphanumeric())
                    {
                        return true;
                    }
                }
            }
            search_from = num_start;
        }
    }
    false
}

pub fn is_transient_network_failure(engine: Kind, error: &str) -> bool {
    if matches!(engine, Kind::Webkit | Kind::LanShare) {
        return false;
    }
    let trimmed = error.trim();
    if trimmed.is_empty() {
        return false;
    }
    let lower = trimmed.to_ascii_lowercase();

    // Never auto-retry user actions, missing binaries, permanent HTTP client errors,
    // filesystem conflicts, integrity failures, or terminal P2P signaling errors.
    for perm in [
        "cancelled",
        "canceled",
        "paused",
        "destinationexists",
        "destination exists",
        "destination file already exists",
        "file already exists",
        "file or folder already exists",
        "overwrite is disabled",
        "sizemismatch",
        "size mismatch",
        "verificationfailed",
        "verification failed",
        "sha-256 mismatch",
        "checksum mismatch",
        "session_revoked",
        "session_expired",
        "session_completed",
        "session_not_found",
        "auth_failed",
        "unauthorized",
        "forbidden",
        "access denied",
        "invalid_grant",
        "invalid token",
        "token expired",
        "authentication required",
        "authorization required",
        "requires authentication",
        "login required",
        "private video",
        "no space left",
        "insufficient disk",
        "quota exceeded",
        "download quota exceeded",
        "permission denied",
        "missing parent directory",
        "destination folder does not exist",
        "does not support resuming",
        "partial data from a different",
        "invalid url",
        "unsupported",
        "not found",
        "forbidden by security policy",
        "blocked address",
        "too many redirects",
        "too large",
    ] {
        if lower.contains(perm) {
            return false;
        }
    }
    for code in ["401", "403", "404", "410", "451"] {
        if contains_token(&lower, code) {
            return false;
        }
    }
    if contains_token(&lower, "drm") {
        return false;
    }

    if contains_aria2_network_code(&lower) {
        return true;
    }

    for transient in [
        "timed out",
        "timeout",
        "time-out",
        "deadline has elapsed",
        "dns",
        "could not resolve host",
        "failed to resolve",
        "name resolution",
        "lookup error",
        "no such host",
        "temporary failure in name resolution",
        "nodename nor servname",
        "getaddrinfo",
        "err_name_not_resolved",
        "connection reset",
        "connection lost",
        "lost connection",
        "connection closed",
        "connection refused",
        "connection aborted",
        "broken pipe",
        "unexpected eof",
        "network error",
        "network is unreachable",
        "network unreachable",
        "host is unreachable",
        "host unreachable",
        "no route to host",
        "network changed",
        "network down",
        "internet connection",
        "not connected to the internet",
        "offline",
        "transport error",
        "socket",
        "wsarecv",
        "wsasend",
        "10053",
        "10054",
        "10060",
        "10061",
        "10065",
        "tls handshake",
        "dial tcp",
        "i/o timeout",
        "error sending request",
        "connect error",
        "502 bad gateway",
        "503 service unavailable",
        "504 gateway timeout",
        "server error (http 5",
        "rate limited",
        "too many requests",
        "temporarily unavailable",
        "try again",
        "channel closed",
        "datachannel closed",
        "signaling disconnected",
        "webrtc disconnected",
        "ice disconnected",
        "peer disconnected",
    ] {
        if lower.contains(transient) {
            return true;
        }
    }

    if contains_token(&lower, "eof") || contains_token(&lower, "429") {
        return true;
    }
    if engine == Kind::Ytdlp && lower.contains("unable to download") && lower.contains("connection")
    {
        return true;
    }
    if engine == Kind::P2pShare && lower.contains("disconnected") {
        return true;
    }

    false
}

async fn probe_network_connectivity() -> bool {
    for addr in ["1.1.1.1:443", "8.8.8.8:443"] {
        if tokio::time::timeout(Duration::from_secs(3), tokio::net::TcpStream::connect(addr))
            .await
            .is_ok_and(|res| res.is_ok())
        {
            return true;
        }
    }
    tokio::time::timeout(
        Duration::from_secs(3),
        tokio::net::lookup_host("dns.google:443"),
    )
    .await
    .is_ok_and(|res| res.is_ok_and(|mut addrs| addrs.next().is_some()))
}

impl DownloadManager {
    pub fn new(
        store: DownloadHistoryStore,
        sleep: Arc<dyn SleepProtecting>,
        engines: HashMap<Kind, Arc<dyn DownloadEngine>>,
        clock: Arc<dyn Clock>,
        config: DownloadManagerConfig,
    ) -> Result<Self, StoreError> {
        Self::with_volumes(
            store,
            sleep,
            engines,
            clock,
            config,
            Arc::new(SystemVolumes),
        )
    }

    pub fn with_volumes(
        store: DownloadHistoryStore,
        sleep: Arc<dyn SleepProtecting>,
        engines: HashMap<Kind, Arc<dyn DownloadEngine>>,
        clock: Arc<dyn Clock>,
        mut config: DownloadManagerConfig,
        volumes: Arc<dyn DestinationVolumes>,
    ) -> Result<Self, StoreError> {
        config.max_concurrent_downloads = config.max_concurrent_downloads.max(1);
        config.max_concurrent_torrent_downloads = config.max_concurrent_torrent_downloads.max(1);
        let mut jobs = store.load_raw()?;
        for job in &mut jobs {
            if job.is_unfinished_at_launch()
                && job
                    .persisted
                    .metadata
                    .get(VOLUME_KEY)
                    .is_some_and(|id| !volumes.online(id))
            {
                job.persisted.status = Status::WaitingForDisk;
            }
        }
        if recover_launch_jobs(&mut jobs, &engines) {
            let _ = store.save(&jobs);
        }
        let (events, _) = watch::channel(DownloadEvent { jobs: jobs.clone() });
        Ok(Self {
            inner: Arc::new(Inner {
                state: Mutex::new(State {
                    jobs,
                    running: HashMap::new(),
                    resumed: HashSet::new(),
                    stopping_seeding: HashSet::new(),
                    disk_interruptions: HashSet::new(),
                    samples: HashMap::new(),
                    pending_network_retries: Vec::new(),
                    network_retry_attempts: HashMap::new(),
                    network_watcher: None,
                    last_save: None,
                    config,
                    sleep_held: false,
                    shutting_down: false,
                }),
                store,
                sleep,
                engines,
                clock,
                events,
                is_shutting_down: AtomicBool::new(false),
                rclone_pause_checker: RwLock::new(None),
                volumes,
            }),
        })
    }

    pub fn is_shutting_down(&self) -> bool {
        self.inner.is_shutting_down.load(Ordering::SeqCst)
    }

    pub fn set_rclone_pause_checker(&self, checker: RclonePauseChecker) {
        *self
            .inner
            .rclone_pause_checker
            .write()
            .unwrap_or_else(|e| e.into_inner()) = Some(checker);
    }

    pub fn pending_network_retries(&self) -> Vec<Uuid> {
        self.inner
            .state
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .pending_network_retries
            .clone()
    }

    pub fn protected_torrent_job_ids(&self) -> HashSet<Uuid> {
        let s = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
        s.jobs
            .iter()
            .filter(|j| {
                j.persisted.engine_id == Kind::Torrent
                    && !matches!(j.persisted.status, Status::Completed | Status::Cancelled)
            })
            .map(|j| j.persisted.id)
            .collect()
    }

    pub fn subscribe(&self) -> watch::Receiver<DownloadEvent> {
        self.inner.events.subscribe()
    }
    pub fn config(&self) -> DownloadManagerConfig {
        self.inner
            .state
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .config
            .clone()
    }
    pub fn update_config(&self, mut config: DownloadManagerConfig) {
        config.max_concurrent_downloads = config.max_concurrent_downloads.max(1);
        config.max_concurrent_torrent_downloads = config.max_concurrent_torrent_downloads.max(1);
        {
            let mut s = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
            s.config = config;
        }
        self.update_sleep_assertion();
        self.start_next_if_needed();
    }
    pub fn jobs(&self) -> Vec<DownloadJob> {
        self.inner
            .state
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .jobs
            .clone()
    }
    fn update(&self, s: &mut State, force: bool) {
        let now = self.inner.clock.now();
        if (force
            || s.last_save.is_none_or(|t| {
                (now - t)
                    .to_std()
                    .is_ok_and(|d| d >= s.config.history_save_interval)
            }))
            && self.inner.store.save(&s.jobs).is_ok()
        {
            s.last_save = Some(now);
        }
        let should_hold = !s.shutting_down
            && !self.is_shutting_down()
            && s.config.prevent_sleep_during_downloads
            && s.jobs.iter().any(|j| active(j.persisted.status));
        if should_hold && !s.sleep_held {
            self.inner.sleep.acquire();
            s.sleep_held = true;
        } else if !should_hold && s.sleep_held {
            self.inner.sleep.release();
            s.sleep_held = false;
        }
        self.inner.events.send_replace(DownloadEvent {
            jobs: s.jobs.clone(),
        });
    }
    pub fn update_sleep_assertion(&self) {
        let mut s = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
        self.update(&mut s, false);
    }
    fn bind_destination(
        &self,
        source: &str,
        engine: Kind,
        path: &mut String,
        metadata: &mut BTreeMap<String, String>,
    ) -> Result<(), String> {
        // Uploaded files use their local input as both source and local_path.
        if matches!(engine, Kind::Rclone | Kind::IcloudDrive) && source == path {
            return Ok(());
        }
        if matches!(engine, Kind::Webkit | Kind::LanShare | Kind::P2pShare) {
            return Ok(());
        }
        if let Some(target) = self
            .inner
            .volumes
            .bind(Path::new(path))
            .map_err(|e| e.to_string())?
        {
            *path = target.path.to_string_lossy().into_owned();
            metadata.insert(VOLUME_KEY.into(), target.volume_id);
            if let Some(label) = target.label {
                metadata.insert("destinationVolumeLabel".into(), label);
            }
        }
        Ok(())
    }

    pub fn refresh_destination_volumes(&self) {
        let mut s = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
        if s.shutting_down || self.is_shutting_down() {
            return;
        }
        let mut online = HashMap::new();
        let mut resume = Vec::new();
        let mut suspend = Vec::new();
        for job in &s.jobs {
            let p = &job.persisted;
            if p.status != Status::WaitingForDisk && !active(p.status) {
                continue;
            }
            let Some(volume) = p.metadata.get(VOLUME_KEY) else {
                continue;
            };
            let present = *online
                .entry(volume.clone())
                .or_insert_with(|| self.inner.volumes.online(volume));
            if p.status == Status::WaitingForDisk && present {
                resume.push(p.id);
            }
            if active(p.status) && !present {
                suspend.push(p.id);
            }
        }
        for id in suspend {
            if s.disk_interruptions.insert(id) {
                if let Some(running) = s.running.get(&id) {
                    running.control.pause();
                }
            }
        }
        if resume.is_empty() {
            return;
        }
        for id in resume {
            if let Some(job) = s.jobs.iter_mut().find(|j| j.persisted.id == id) {
                prepare_job_for_requeue(job);
                s.resumed.insert(id);
            }
        }
        self.update(&mut s, true);
        drop(s);
        self.start_next_if_needed();
    }

    pub fn enqueue(&self, requests: Vec<DownloadRequest>) -> Vec<Uuid> {
        self.enqueue_internal(requests, true)
    }
    pub fn enqueue_job(&self, mut job: DownloadJob) -> DownloadJob {
        let p = &mut job.persisted;
        let bind_error = self
            .bind_destination(
                &p.source_path,
                p.engine_id,
                &mut p.local_path,
                &mut p.metadata,
            )
            .err();
        let id = {
            let mut s = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(existing) = s.jobs.iter().find(|j| {
                matches!(
                    j.persisted.status,
                    Status::Queued
                        | Status::Preparing
                        | Status::Downloading
                        | Status::WaitingForDisk
                ) && j.persisted.engine_id == job.persisted.engine_id
                    && j.persisted.direction == job.persisted.direction
                    && j.persisted.destination_remote_path
                        == job.persisted.destination_remote_path
                    && j.persisted.account_id == job.persisted.account_id
                    && j.persisted.remote_name == job.persisted.remote_name
                    && j.persisted.source_path == job.persisted.source_path
                    && j.persisted.local_path == job.persisted.local_path
            }) {
                return existing.clone();
            }
            if let Some(i) = s.jobs.iter().position(|j| {
                j.persisted.status == Status::Paused
                    && j.persisted.engine_id == job.persisted.engine_id
                    && j.persisted.direction == job.persisted.direction
                    && j.persisted.destination_remote_path
                        == job.persisted.destination_remote_path
                    && j.persisted.account_id == job.persisted.account_id
                    && j.persisted.remote_name == job.persisted.remote_name
                    && j.persisted.source_path == job.persisted.source_path
                    && j.persisted.local_path == job.persisted.local_path
            }) {
                let existing_id = s.jobs[i].persisted.id;
                if job.transient_source_url.is_some() {
                    s.jobs[i].transient_source_url = job.transient_source_url;
                }
                prepare_job_for_requeue(&mut s.jobs[i]);
                s.resumed.insert(existing_id);
                self.update(&mut s, true);
                existing_id
            } else {
                job.persisted.status = if bind_error.is_some() {
                    Status::Failed
                } else {
                    Status::Queued
                };

                job.persisted.added_at = self.inner.clock.now();
                job.persisted.started_at = None;
                job.persisted.completed_at = None;
                job.persisted.error_message = bind_error;
                job.persisted.schema_version = 5;
                if job.persisted.total_bytes.is_none()
                    && (!job.persisted.is_directory
                        || job.persisted.direction == JobDirection::Upload)
                {
                    job.persisted.total_bytes = job.persisted.expected_size;
                }
                clear_live(&mut job);
                let new_id = job.persisted.id;
                s.jobs.push(job);
                self.update(&mut s, true);
                new_id
            }
        };
        self.start_next_if_needed();
        self.jobs()
            .into_iter()
            .find(|j| j.persisted.id == id)
            .expect("enqueued job must exist in state")
    }
    pub fn update_external_job(&self, job_id: Uuid, mutate: impl FnOnce(&mut DownloadJob)) {
        if self.is_shutting_down() {
            return;
        }
        let mut s = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
        if s.shutting_down {
            return;
        }
        let force = if let Some(j) = s.jobs.iter_mut().find(|j| j.persisted.id == job_id) {
            let prev_status = j.persisted.status;
            mutate(j);
            j.persisted.id = job_id;
            j.persisted.status != prev_status
        } else {
            let mut job = DownloadJob::new_p2p_share("", "", "", None);
            job.persisted.id = job_id;
            job.persisted.added_at = self.inner.clock.now();
            job.persisted.status = Status::Preparing;
            mutate(&mut job);
            job.persisted.id = job_id;
            s.jobs.push(job);
            true
        };
        self.update(&mut s, force);
    }

    pub fn bind_external_job_destination(&self, job_id: Uuid) -> Result<(), String> {
        let mut s = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
        let Some(idx) = s.jobs.iter().position(|j| j.persisted.id == job_id) else {
            return Ok(());
        };
        let (source_path, engine_id, mut local_path, mut metadata) = {
            let p = &s.jobs[idx].persisted;
            (
                p.source_path.clone(),
                p.engine_id,
                p.local_path.clone(),
                p.metadata.clone(),
            )
        };
        self.bind_destination(&source_path, engine_id, &mut local_path, &mut metadata)?;
        if let Some(j) = s.jobs.iter_mut().find(|j| j.persisted.id == job_id) {
            j.persisted.local_path = local_path;
            j.persisted.metadata = metadata;
        }
        self.update(&mut s, false);
        Ok(())
    }
    pub fn stop_seeding(&self, job_id: Uuid) {
        let action = {
            let mut s = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
            let Some(i) = s.jobs.iter().position(|j| {
                j.persisted.id == job_id
                    && active(j.persisted.status)
                    && j.stage.as_deref() == Some("seeding")
            }) else {
                return;
            };
            let engine_id = s.jobs[i].persisted.engine_id;
            let engine = self.inner.engines.get(&engine_id).cloned();
            if let Some((control, done)) = s
                .running
                .get(&job_id)
                .map(|r| (r.control.clone(), r.done.clone()))
            {
                s.stopping_seeding.insert(job_id);
                Some((engine, control, done))
            } else {
                let j = &mut s.jobs[i];
                clear_live(j);
                j.persisted.error_message = None;
                j.persisted.status = Status::Completed;
                j.persisted.completed_at = Some(self.inner.clock.now());
                self.update(&mut s, true);
                None
            }
        };
        let Some((engine, control, mut done)) = action else {
            self.start_next_if_needed();
            return;
        };
        if let Ok(handle) = tokio::runtime::Handle::try_current() {
            handle.spawn(async move {
                if let Some(engine) = engine {
                    engine.stop_seeding(job_id).await;
                }
                tokio::task::yield_now().await;
                tokio::task::yield_now().await;
                if !*done.borrow_and_update() {
                    control.cancel();
                }
            });
        } else {
            control.cancel();
        }
    }

    pub async fn shutdown_for_termination(&self) {
        if self.inner.is_shutting_down.swap(true, Ordering::SeqCst) {
            return;
        }
        let (running_entries, mut aria2_pauses) = {
            let mut s = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
            s.shutting_down = true;
            if let Some(watcher) = s.network_watcher.take() {
                watcher.abort();
            }
            s.pending_network_retries.clear();
            let now = self.inner.clock.now();
            // Persist history FIRST while active/queued jobs are still active/queued.
            if self.inner.store.save(&s.jobs).is_ok() {
                s.last_save = Some(now);
            }
            if s.sleep_held {
                self.inner.sleep.release();
                s.sleep_held = false;
            }
            let mut entries = Vec::with_capacity(s.running.len());
            let mut pauses = Vec::new();
            for r in s.running.values() {
                r.control.terminate();
                entries.push((r.kind, r.control.clone(), r.done.clone(), r.abort.clone()));
                if matches!(r.kind, Kind::Aria2 | Kind::CloudPublic | Kind::Torrent) {
                    pauses.push((r.control.clone(), r.done.clone()));
                }
            }
            self.inner.events.send_replace(DownloadEvent {
                jobs: s.jobs.clone(),
            });
            (entries, pauses)
        };

        // Allow each engine to flush checkpoints cleanly during termination.
        let engine_futs: Vec<_> = self
            .inner
            .engines
            .values()
            .cloned()
            .map(|engine| {
                tokio::spawn(async move {
                    engine.prepare_for_termination().await;
                })
            })
            .collect();
        let _ = tokio::time::timeout(Duration::from_millis(500), async move {
            for handle in engine_futs {
                let _ = handle.await;
            }
        })
        .await;

        // Wait briefly for termination-aware engines (such as Rclone) to wrap up cleanly.
        let termination_waits: Vec<_> = running_entries
            .iter()
            .map(|(_, _, done, _)| {
                let mut rx = done.clone();
                tokio::spawn(async move {
                    while !*rx.borrow_and_update() {
                        if rx.changed().await.is_err() {
                            break;
                        }
                    }
                })
            })
            .collect();
        let _ = tokio::time::timeout(Duration::from_millis(500), async move {
            for handle in termination_waits {
                let _ = handle.await;
            }
        })
        .await;

        // Flush unowned aria2/torrent engines that save `.aria2` control files via `paused()`.
        let pending_pauses: Vec<_> = aria2_pauses
            .drain(..)
            .filter_map(|(control, done)| {
                if *done.borrow() {
                    None
                } else {
                    control.pause();
                    let mut rx = done;
                    Some(tokio::spawn(async move {
                        while !*rx.borrow_and_update() {
                            if rx.changed().await.is_err() {
                                break;
                            }
                        }
                    }))
                }
            })
            .collect();
        if !pending_pauses.is_empty() {
            let _ = tokio::time::timeout(Duration::from_millis(400), async move {
                for handle in pending_pauses {
                    let _ = handle.await;
                }
            })
            .await;
        }

        for (_, _, _, abort) in running_entries {
            abort.abort();
        }
        let mut s = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
        if s.sleep_held {
            self.inner.sleep.release();
            s.sleep_held = false;
        }
    }

    pub fn shutdown(&self) {
        if self.inner.is_shutting_down.swap(true, Ordering::SeqCst) {
            let mut s = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
            s.shutting_down = true;
            if let Some(watcher) = s.network_watcher.take() {
                watcher.abort();
            }
            if s.sleep_held {
                self.inner.sleep.release();
                s.sleep_held = false;
            }
            return;
        }
        let mut s = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
        s.shutting_down = true;
        if let Some(watcher) = s.network_watcher.take() {
            watcher.abort();
        }
        s.pending_network_retries.clear();
        let now = self.inner.clock.now();
        for r in s.running.values() {
            r.control.cancel();
        }
        for job in &mut s.jobs {
            if job.persisted.status == Status::Queued || active(job.persisted.status) {
                job.persisted.status = Status::Cancelled;
                job.persisted.completed_at = Some(now);
                clear_live(job);
            }
        }
        if s.sleep_held {
            self.inner.sleep.release();
            s.sleep_held = false;
        }
        if self.inner.store.save(&s.jobs).is_ok() {
            s.last_save = Some(now);
        }
        self.inner.events.send_replace(DownloadEvent {
            jobs: s.jobs.clone(),
        });
    }
    fn enqueue_internal(&self, requests: Vec<DownloadRequest>, resume_matches: bool) -> Vec<Uuid> {
        let mut s = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
        let mut ids = Vec::new();
        for mut r in requests {
            let bind_error = self
                .bind_destination(
                    &r.source_path,
                    r.engine_id,
                    &mut r.local_path,
                    &mut r.metadata,
                )
                .err();
            if let Some(i) = s.jobs.iter().position(|j| {
                resume_matches && j.persisted.status == Status::Paused && matches_request(j, &r)
            }) {
                let id = s.jobs[i].persisted.id;
                if r.transient_source_url.is_some() {
                    s.jobs[i].transient_source_url = r.transient_source_url;
                }
                prepare_job_for_requeue(&mut s.jobs[i]);
                s.resumed.insert(id);
                ids.push(id);
                continue;
            }
            let id = r
                .metadata
                .get("archiveJobId")
                .and_then(|s| Uuid::parse_str(s).ok())
                .unwrap_or_else(Uuid::new_v4);
            let p = PersistedDownloadJob {
                id,
                account_id: r.account_id,
                remote_name: r.remote_name,
                public_key: r.public_key,
                provider_id: r.provider_id,
                engine_id: r.engine_id,
                direction: r.direction,
                destination_remote_path: r.destination_remote_path,
                is_directory: r.is_directory,
                resource_type: r.resource_type,
                source_path: r.source_path,
                name: r.name,
                local_path: r.local_path,
                expected_size: r.expected_size,
                allow_overwrite: r.allow_overwrite,
                metadata: r.metadata,
                added_at: self.inner.clock.now(),
                status: if bind_error.is_some() {
                    Status::Failed
                } else {
                    Status::Queued
                },
                started_at: None,
                completed_at: None,
                bytes_downloaded: 0,
                total_bytes: if r.is_directory
                    && r.direction != JobDirection::Upload
                    && r.engine_id != Kind::ArchiveExtract
                {
                    None
                } else {
                    r.expected_size
                },
                error_message: bind_error,
                torrent: r.torrent,
                media_options_json: None,
                selected_torrent_files: None,
                torrent_metadata_path: None,
                provider_label: None,
                media_thumbnail_url: None,
                schema_version: 5,
            };
            let mut j = DownloadJob::from(p);
            j.transient_source_url = r.transient_source_url;
            s.jobs.push(j);
            ids.push(id);
        }
        self.update(&mut s, true);
        drop(s);
        self.start_next_if_needed();
        ids
    }
    pub fn start_next_if_needed(&self) {
        let mut s = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
        if s.shutting_down || self.is_shutting_down() {
            return;
        }
        loop {
            let normal = s
                .jobs
                .iter()
                .filter(|j| active(j.persisted.status) && j.persisted.engine_id != Kind::Torrent)
                .count();
            let torrents = s
                .jobs
                .iter()
                .filter(|j| active(j.persisted.status) && j.persisted.engine_id == Kind::Torrent)
                .count();
            let max_torrents = s.config.max_concurrent_torrent_downloads;
            let max_normal = s.config.max_concurrent_downloads;
            let pos = s.jobs.iter().position(|j| {
                let p = &j.persisted;
                p.status == Status::Queued
                    && (if p.engine_id == Kind::Torrent {
                        torrents < max_torrents
                    } else {
                        normal < max_normal
                    })
                    && !(p.engine_id == Kind::Rclone
                        && !p.account_id.is_empty()
                        && s.jobs.iter().any(|a| {
                            active(a.persisted.status)
                                && a.persisted.engine_id == Kind::Rclone
                                && a.persisted.account_id == p.account_id
                        }))
            });
            let Some(i) = pos else { break };
            let id = s.jobs[i].persisted.id;
            let p = &mut s.jobs[i].persisted;
            // Recheck unbound legacy/retried jobs as well as freshly enqueued tasks.
            if !p.metadata.contains_key(VOLUME_KEY) {
                if let Err(error) = self.bind_destination(
                    &p.source_path,
                    p.engine_id,
                    &mut p.local_path,
                    &mut p.metadata,
                ) {
                    p.error_message = Some(error);
                    p.status = Status::Failed;
                    p.completed_at = Some(self.inner.clock.now());
                    self.update(&mut s, true);
                    continue;
                }
            }
            if p.metadata
                .get(VOLUME_KEY)
                .is_some_and(|id| !self.inner.volumes.online(id))
            {
                p.status = Status::WaitingForDisk;
                self.update(&mut s, true);
                continue;
            }
            let resumed = s.resumed.remove(&id);
            let j = &mut s.jobs[i];
            j.persisted.status = Status::Preparing;
            j.persisted.started_at = Some(self.inner.clock.now());
            j.persisted.completed_at = None;
            if !resumed {
                j.persisted.bytes_downloaded = 0;
            }
            clear_live(j);
            let job = j.clone();
            self.update(&mut s, true);
            let control = JobControl::default();
            let (done_tx, done) = watch::channel(false);
            let manager = self.clone();
            let engine_kind = job.persisted.engine_id;
            let engine = self.inner.engines.get(&engine_kind).cloned();
            let ctrl_for_task = control.clone();
            let handle = tokio::spawn(async move {
                let outcome = if let Some(engine) = engine {
                    let m = manager.clone();
                    engine
                        .execute(
                            &job,
                            ctrl_for_task.clone(),
                            Arc::new(move |p| m.apply_progress(id, p)),
                        )
                        .await
                } else {
                    DownloadExecutionOutcome::Failed("Download engine unavailable.".into())
                };
                manager.finish(id, ctrl_for_task, outcome);
                done_tx.send_replace(true);
            });
            s.running.insert(
                id,
                Running {
                    control,
                    done,
                    abort: handle.abort_handle(),
                    kind: engine_kind,
                },
            );
        }
        self.update(&mut s, false);
    }
    pub fn apply_progress(&self, id: Uuid, p: DownloadEngineProgress) {
        if self.is_shutting_down() {
            return;
        }
        let mut s = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
        if s.shutting_down {
            return;
        }
        let Some(i) = s
            .jobs
            .iter()
            .position(|j| j.persisted.id == id && active(j.persisted.status))
        else {
            return;
        };
        let now = self.inner.clock.now();
        let total = p.total_bytes.or(s.jobs[i].persisted.total_bytes);
        let mut speed = p.speed;
        let mut eta = p.eta;
        if s.jobs[i].persisted.engine_id == Kind::PublicHttp && !p.indeterminate && speed.is_none()
        {
            if let Some((time, bytes, prev)) = s.samples.get(&id).copied() {
                let dt = (now - time).num_milliseconds() as f64 / 1000.0;
                if dt >= 0.15 {
                    let instant = (p.bytes_downloaded - bytes).max(0) as f64 / dt;
                    speed = Some(prev.map_or(instant, |v| 0.7 * v + 0.3 * instant));
                    s.samples.insert(id, (now, p.bytes_downloaded, speed));
                } else {
                    speed = prev;
                }
            } else {
                s.samples.insert(id, (now, p.bytes_downloaded, None));
            }
            if let (Some(total), Some(v)) = (total, speed) {
                if v > 0.0 {
                    eta = Some((total - p.bytes_downloaded).max(0) as f64 / v);
                }
            }
        }
        let j = &mut s.jobs[i];
        j.persisted.status = Status::Downloading;
        j.persisted.bytes_downloaded = if p.indeterminate {
            0
        } else {
            p.bytes_downloaded
        };
        j.persisted.total_bytes = if p.indeterminate { None } else { total };
        j.speed = if p.indeterminate { None } else { speed };
        j.eta = if p.indeterminate { None } else { eta };
        j.stage = p.stage;
        j.upload_speed = if p.indeterminate {
            None
        } else {
            p.upload_speed
        };
        j.peer_count = p.peer_count.map(i64::from);
        j.seeder_count = p.seeder_count.map(i64::from);
        j.uploaded_bytes = p.uploaded_bytes;
        j.seed_ratio = p.seed_ratio;
        if let Some(privacy) = p.torrent_privacy {
            j.torrent_privacy = Some(privacy);
        }
        j.p2p_route = p.p2p_route;
        if let Some(extracted) = p.archive_extracted_files {
            j.persisted
                .metadata
                .insert("archiveExtractedFiles".into(), extracted.to_string());
        }
        if let Some(total_files) = p.archive_total_files {
            j.persisted
                .metadata
                .insert("archiveTotalFiles".into(), total_files.to_string());
        }
        if let Some(written) = p.archive_uncompressed_written {
            j.persisted
                .metadata
                .insert("archiveUncompressedWritten".into(), written.to_string());
        }
        if let Some(uncomp_total) = p.archive_uncompressed_total {
            j.persisted
                .metadata
                .insert("archiveUncompressedTotal".into(), uncomp_total.to_string());
        }
        if let Some(entry_name) = p.archive_current_entry {
            j.archive_current_entry = Some(entry_name);
        }
        if let Some(v) = p.delivered_name {
            j.persisted.name = v;
        }
        if let Some(v) = p.delivered_destination {
            if let Some(id) = j.persisted.metadata.get(VOLUME_KEY) {
                if let Ok(Some(target)) = self.inner.volumes.bind(&v) {
                    if &target.volume_id == id {
                        j.persisted.local_path = target.path.to_string_lossy().into_owned();
                    }
                }
            } else {
                j.persisted.local_path = v.to_string_lossy().into_owned();
            }
        }
        if let Some(v) = p.delivered_is_directory {
            j.persisted.is_directory = v;
        }
        self.update(&mut s, false);
    }

    fn ensure_network_watcher_locked(&self, s: &mut State) {
        if s.shutting_down
            || self.is_shutting_down()
            || s.pending_network_retries.is_empty()
            || s.network_watcher.as_ref().is_some_and(|h| !h.is_finished())
        {
            return;
        }
        let Ok(handle) = tokio::runtime::Handle::try_current() else {
            return;
        };
        let manager = self.clone();
        let join = handle.spawn(async move {
            const BACKOFFS_SECS: [u64; 4] = [5, 10, 15, 30];
            let mut attempt_idx = 0usize;
            loop {
                let secs = BACKOFFS_SECS[attempt_idx.min(BACKOFFS_SECS.len() - 1)];
                tokio::time::sleep(Duration::from_secs(secs)).await;
                {
                    let mut s = manager
                        .inner
                        .state
                        .lock()
                        .unwrap_or_else(|e| e.into_inner());
                    if s.shutting_down
                        || manager.is_shutting_down()
                        || s.pending_network_retries.is_empty()
                    {
                        s.network_watcher = None;
                        return;
                    }
                }
                if probe_network_connectivity().await {
                    manager.trigger_network_restored();
                    let mut s = manager
                        .inner
                        .state
                        .lock()
                        .unwrap_or_else(|e| e.into_inner());
                    if s.shutting_down
                        || manager.is_shutting_down()
                        || s.pending_network_retries.is_empty()
                    {
                        s.network_watcher = None;
                        return;
                    }
                }
                attempt_idx = attempt_idx.saturating_add(1);
            }
        });
        s.network_watcher = Some(join.abort_handle());
    }

    fn finish(&self, id: Uuid, control: JobControl, outcome: DownloadExecutionOutcome) {
        if self.is_shutting_down() || control.is_terminating() {
            let mut s = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
            s.running.remove(&id);
            s.samples.remove(&id);
            return;
        }
        let mut s = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
        if s.shutting_down {
            s.running.remove(&id);
            s.samples.remove(&id);
            return;
        }
        let interrupted_by_disk = s.disk_interruptions.remove(&id);
        let stopped_seeding = s.stopping_seeding.remove(&id);
        let mut transient_failed_job = None;
        let mut final_completed = false;
        let mut user_paused_or_cancelled = false;
        if let Some(j) = s
            .jobs
            .iter_mut()
            .find(|j| j.persisted.id == id && active(j.persisted.status))
        {
            let outcome = if stopped_seeding {
                DownloadExecutionOutcome::Completed
            } else if control.is_cancelled() {
                user_paused_or_cancelled = true;
                DownloadExecutionOutcome::Cancelled
            } else if control.is_paused() && !matches!(outcome, DownloadExecutionOutcome::Completed)
            {
                user_paused_or_cancelled = true;
                DownloadExecutionOutcome::Paused
            } else {
                outcome
            };
            clear_live(j);
            j.persisted.error_message = None;
            let mut failed_err = None;
            let disk_missing = interrupted_by_disk
                || j.persisted
                    .metadata
                    .get(VOLUME_KEY)
                    .is_some_and(|volume| !self.inner.volumes.online(volume));
            j.persisted.status = match outcome {
                _ if disk_missing
                    && !control.is_cancelled()
                    && !matches!(outcome, DownloadExecutionOutcome::Completed) =>
                {
                    Status::WaitingForDisk
                }
                DownloadExecutionOutcome::Completed => {
                    final_completed = true;
                    Status::Completed
                }
                DownloadExecutionOutcome::Paused => Status::Paused,
                DownloadExecutionOutcome::Cancelled => {
                    user_paused_or_cancelled = true;
                    Status::Cancelled
                }
                DownloadExecutionOutcome::Failed(ref e) => {
                    if e == UPLOAD_PERMISSION_DENIED_MARKER {
                        j.persisted
                            .metadata
                            .insert("uploadNeedsReconnect".into(), "true".into());
                        j.persisted.error_message =
                            Some(UPLOAD_PERMISSION_DENIED_MESSAGE.into());
                        failed_err = Some(UPLOAD_PERMISSION_DENIED_MESSAGE.into());
                    } else {
                        j.persisted.error_message = Some(e.clone());
                        failed_err = Some(e.clone());
                    }
                    Status::Failed
                }
            };
            j.persisted.completed_at =
                if matches!(j.persisted.status, Status::Paused | Status::WaitingForDisk) {
                    None
                } else {
                    Some(self.inner.clock.now())
                };
            if let Some(err) = failed_err {
                transient_failed_job = Some((j.clone(), err));
            }
        }
        if final_completed || user_paused_or_cancelled {
            s.pending_network_retries.retain(|x| *x != id);
            s.network_retry_attempts.remove(&id);
        } else if let Some((failed_job, err_msg)) = transient_failed_job {
            let attempts = s.network_retry_attempts.get(&id).copied().unwrap_or(0);
            if attempts < MAX_NETWORK_RETRY_ATTEMPTS
                && self.can_retry(&failed_job)
                && is_transient_network_failure(failed_job.persisted.engine_id, &err_msg)
                && !s.pending_network_retries.contains(&id)
            {
                s.pending_network_retries.push(id);
                self.ensure_network_watcher_locked(&mut s);
            }
        }
        s.running.remove(&id);
        s.samples.remove(&id);
        self.update(&mut s, true);
        drop(s);
        self.start_next_if_needed();
    }

    pub fn trigger_network_restored(&self) -> Vec<Uuid> {
        if self.is_shutting_down() {
            return Vec::new();
        }
        let mut s = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
        if s.shutting_down {
            return Vec::new();
        }
        let pending = std::mem::take(&mut s.pending_network_retries);
        if pending.is_empty() {
            return Vec::new();
        }
        let mut retried = Vec::new();
        for id in pending {
            let attempts = s.network_retry_attempts.get(&id).copied().unwrap_or(0);
            if attempts >= MAX_NETWORK_RETRY_ATTEMPTS {
                continue;
            }
            let Some(i) = s.jobs.iter().position(|j| j.persisted.id == id) else {
                continue;
            };
            if s.jobs[i].persisted.status != Status::Failed || !self.can_retry(&s.jobs[i]) {
                continue;
            }
            s.network_retry_attempts.insert(id, attempts + 1);
            let job = &mut s.jobs[i];
            prepare_job_for_requeue(job);
            if job.persisted.engine_id != Kind::P2pShare
                && job.persisted.direction != JobDirection::Upload
            {
                job.persisted.allow_overwrite = true;
            }
            if job.persisted.direction != JobDirection::Upload {
                s.resumed.insert(id);
            }
            retried.push(id);
        }
        if !retried.is_empty() {
            self.update(&mut s, true);
        }
        drop(s);
        if !retried.is_empty() {
            self.start_next_if_needed();
        }
        retried
    }

    pub fn can_pause(&self, j: &DownloadJob) -> bool {
        let p = &j.persisted;
        if !active(p.status) || p.direction == JobDirection::Upload {
            return false;
        }
        let engine_supports = self
            .inner
            .engines
            .get(&p.engine_id)
            .is_some_and(|e| e.supports_pause(j))
            || (p.engine_id == Kind::Rclone
                && self
                    .inner
                    .rclone_pause_checker
                    .read()
                    .unwrap_or_else(|e| e.into_inner())
                    .as_ref()
                    .is_some_and(|checker| checker(j)));
        engine_supports
            && !(p
                .metadata
                .get("browserDownload")
                .is_some_and(|v| v == "true")
                && (p
                    .metadata
                    .get("browserStaticDirectURL")
                    .is_none_or(|v| v != "true")
                    || p.metadata.get("acceptRanges").is_some_and(|v| v == "false")))
            && !(p.engine_id == Kind::Ytdlp
                && (p.metadata.contains_key("mediaLiveMinutes")
                    || p.metadata.contains_key("mediaLiveDurationSeconds")
                    || matches!(
                        j.stage.as_deref(),
                        Some("merging" | "converting" | "verifying" | "finishing")
                    )))
            && !(p.engine_id == Kind::P2pShare
                && matches!(j.stage.as_deref(), Some("verifying" | "finishing")))
            && !(matches!(p.engine_id, Kind::Aria2 | Kind::CloudPublic)
                && p.metadata.get("acceptRanges").is_some_and(|v| v == "false"))
            && !(p.engine_id == Kind::Torrent && j.stage.as_deref() == Some("seeding"))
    }
    pub async fn pause(&self, id: Uuid) {
        let wait = {
            let mut s = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
            if !s
                .jobs
                .iter()
                .any(|j| j.persisted.id == id && self.can_pause(j))
            {
                return;
            }
            s.pending_network_retries.retain(|x| *x != id);
            s.running.get(&id).map(|r| {
                r.control.pause();
                r.done.clone()
            })
        };
        wait_done(wait).await;
    }
    pub fn resume(&self, id: Uuid) {
        let mut s = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
        s.pending_network_retries.retain(|x| *x != id);
        if let Some(j) = s
            .jobs
            .iter_mut()
            .find(|j| j.persisted.id == id && j.persisted.status == Status::Paused)
        {
            prepare_job_for_requeue(j);
            s.resumed.insert(id);
            self.update(&mut s, true);
        }
        drop(s);
        self.start_next_if_needed();
    }
    pub fn resume_all(&self) {
        let ids: Vec<_> = self
            .jobs()
            .iter()
            .filter(|j| j.persisted.status == Status::Paused)
            .map(|j| j.persisted.id)
            .collect();
        for id in ids {
            self.resume(id);
        }
    }
    pub async fn cancel(&self, id: Uuid) {
        let (wait, queued) = {
            let mut s = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
            s.pending_network_retries.retain(|x| *x != id);
            s.network_retry_attempts.remove(&id);
            let Some(i) = s.jobs.iter().position(|j| j.persisted.id == id) else {
                return;
            };
            let status = s.jobs[i].persisted.status;
            if active(status) {
                if let Some(r) = s.running.get(&id) {
                    r.control.cancel();
                    (Some(r.done.clone()), None)
                } else {
                    let j = &mut s.jobs[i];
                    j.persisted.status = Status::Cancelled;
                    j.persisted.completed_at = Some(self.inner.clock.now());
                    clear_live(j);
                    self.update(&mut s, true);
                    (None, None)
                }
            } else if matches!(
                status,
                Status::Queued | Status::Paused | Status::WaitingForDisk
            ) {
                let j = &mut s.jobs[i];
                let old = j.clone();
                j.persisted.status = Status::Cancelled;
                j.persisted.completed_at = Some(self.inner.clock.now());
                if status == Status::Queued {
                    j.persisted.error_message = Some(cancelled_before_start_message(j).into());
                }
                clear_live(j);
                self.update(&mut s, true);
                (None, Some((old, status)))
            } else {
                return;
            }
        };
        if let Some((j, status)) = queued {
            if status == Status::Queued || j.persisted.engine_id == Kind::P2pShare {
                if let Some(e) = self.inner.engines.get(&j.persisted.engine_id) {
                    e.cancel_queued(&j).await;
                }
            }
            self.start_next_if_needed();
        }
        wait_done(wait).await;
    }
    pub async fn cancel_all_immediately(&self) {
        let (queued, waits) = {
            let mut s = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
            s.pending_network_retries.clear();
            s.network_retry_attempts.clear();
            if let Some(watcher) = s.network_watcher.take() {
                watcher.abort();
            }
            let mut queued = Vec::new();
            let now = self.inner.clock.now();
            let running_ids: HashSet<Uuid> = s.running.keys().copied().collect();
            for job in &mut s.jobs {
                if matches!(
                    job.persisted.status,
                    Status::Queued | Status::WaitingForDisk
                ) {
                    if job.persisted.status == Status::Queued {
                        queued.push(job.clone());
                    }
                    job.persisted.status = Status::Cancelled;
                    job.persisted.completed_at = Some(now);
                    job.persisted.error_message =
                        Some(cancelled_before_start_message(job).into());
                    clear_live(job);
                } else if active(job.persisted.status) && !running_ids.contains(&job.persisted.id) {
                    job.persisted.status = Status::Cancelled;
                    job.persisted.completed_at = Some(now);
                    clear_live(job);
                }
            }
            let waits: Vec<_> = s
                .running
                .values()
                .map(|r| {
                    r.control.cancel();
                    r.done.clone()
                })
                .collect();
            self.update(&mut s, true);
            (queued, waits)
        };
        for job in queued {
            if let Some(engine) = self.inner.engines.get(&job.persisted.engine_id) {
                engine.cancel_queued(&job).await;
            }
        }
        for wait in waits {
            wait_done(Some(wait)).await;
        }
        let mut s = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
        if s.sleep_held {
            self.inner.sleep.release();
            s.sleep_held = false;
        }
    }
    pub fn can_retry(&self, j: &DownloadJob) -> bool {
        let p = &j.persisted;
        let e = self.inner.engines.get(&p.engine_id);
        (j.is_retryable()
            || (p.engine_id == Kind::P2pShare
                && matches!(p.status, Status::Failed | Status::Interrupted)
                && e.is_some_and(|e| e.has_resumable_state(p.id))))
            && (p.engine_id != Kind::Torrent || e.is_some_and(|e| e.has_torrent_source(p.id)))
            && (p.engine_id != Kind::ArchiveExtract || e.is_some_and(|e| e.has_archive_plan(p.id)))
    }
    pub fn retry(&self, id: Uuid) -> Option<Uuid> {
        let mut s = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
        let i = s.jobs.iter().position(|j| j.persisted.id == id)?;
        if !self.can_retry(&s.jobs[i]) {
            return None;
        }
        s.pending_network_retries.retain(|x| *x != id);
        s.network_retry_attempts.remove(&id);
        let job = &mut s.jobs[i];
        prepare_job_for_requeue(job);
        if job.persisted.engine_id != Kind::P2pShare
            && job.persisted.direction != JobDirection::Upload
        {
            job.persisted.allow_overwrite = true;
        }
        if job.persisted.direction != JobDirection::Upload {
            s.resumed.insert(id);
        }
        self.update(&mut s, true);
        drop(s);
        self.start_next_if_needed();
        Some(id)
    }
    pub fn can_redownload(&self, j: &DownloadJob) -> bool {
        let p = &j.persisted;
        p.status == Status::Completed
            && !j.is_upload()
            && !matches!(p.engine_id, Kind::P2pShare | Kind::LanShare)
            && (p.engine_id != Kind::Torrent
                || self
                    .inner
                    .engines
                    .get(&p.engine_id)
                    .is_some_and(|e| e.has_torrent_source(p.id)))
            && (p.engine_id != Kind::ArchiveExtract
                || self
                    .inner
                    .engines
                    .get(&p.engine_id)
                    .is_some_and(|e| e.has_archive_plan(p.id)))
    }
    pub fn redownload(&self, id: Uuid) -> Option<Uuid> {
        let j = self.jobs().into_iter().find(|j| j.persisted.id == id)?;
        if !self.can_redownload(&j) {
            return None;
        }
        let mut r = DownloadRequest::from(&j);
        if j.persisted.engine_id == Kind::ArchiveExtract {
            r.metadata.remove("archiveJobId");
            r.metadata
                .insert("archiveSourcePlanId".into(), id.to_string());
            r.metadata.remove("archiveResume");
        }
        r.allow_overwrite = true;
        self.enqueue_internal(vec![r], false).into_iter().next()
    }
    fn remove_where(&self, pred: impl Fn(&DownloadJob) -> bool) {
        let removed_jobs = {
            let mut s = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
            let removed: Vec<DownloadJob> = s.jobs.iter().filter(|j| pred(j)).cloned().collect();
            for job in &removed {
                let id = job.persisted.id;
                s.pending_network_retries.retain(|x| *x != id);
                s.network_retry_attempts.remove(&id);
            }
            s.jobs.retain(|j| !pred(j));
            self.update(&mut s, true);
            removed
        };
        for job in removed_jobs {
            if let Some(e) = self.inner.engines.get(&job.persisted.engine_id) {
                e.cleanup_private_metadata(job.persisted.id);
                e.cleanup_removed_job(&job);
            }
        }
    }
    pub fn remove_job(&self, id: Uuid) {
        let removed_jobs = {
            let mut s = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
            let Some(j) = s
                .jobs
                .iter()
                .find(|j| j.persisted.id == id && terminal(j.persisted.status))
            else {
                return;
            };
            let target = j.clone();
            let prune = matches!(j.persisted.status, Status::Failed | Status::Cancelled);
            let added = j.persisted.added_at;
            let pred = |j: &DownloadJob| {
                j.persisted.id == id
                    || (prune
                        && matches!(j.persisted.status, Status::Failed | Status::Cancelled)
                        && same_transfer_identity(&target, j)
                        && j.persisted.added_at <= added)
            };
            let removed: Vec<DownloadJob> = s.jobs.iter().filter(|j| pred(j)).cloned().collect();
            for job in &removed {
                let removed_id = job.persisted.id;
                s.pending_network_retries.retain(|x| *x != removed_id);
                s.network_retry_attempts.remove(&removed_id);
            }
            s.jobs.retain(|j| !pred(j));
            self.update(&mut s, true);
            removed
        };
        for job in removed_jobs {
            if let Some(e) = self.inner.engines.get(&job.persisted.engine_id) {
                e.cleanup_private_metadata(job.persisted.id);
                e.cleanup_removed_job(&job);
            }
        }
    }
    pub fn clear_attention_jobs(&self) {
        self.remove_where(|j| matches!(j.persisted.status, Status::Failed | Status::Cancelled));
    }
    pub fn clear_history(&self) {
        self.remove_where(|j| terminal(j.persisted.status));
    }
}
