use super::engine::*;
use crate::{
    cloud::coordinator::Clock,
    models::download_job::{
        DownloadEngineKind as Kind, DownloadJob, DownloadStatus as Status, PersistedDownloadJob,
    },
    platform::SleepProtecting,
    stores::{DownloadHistoryStore, StoreError},
};
use chrono::{DateTime, Utc};
use std::{
    collections::{HashMap, HashSet},
    sync::{Arc, Mutex},
    time::Duration,
};
use tokio::sync::watch;
use uuid::Uuid;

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
}
struct State {
    jobs: Vec<DownloadJob>,
    running: HashMap<Uuid, Running>,
    resumed: HashSet<Uuid>,
    samples: HashMap<Uuid, (DateTime<Utc>, i64, Option<f64>)>,
    last_save: Option<DateTime<Utc>>,
}
struct Inner {
    state: Mutex<State>,
    store: DownloadHistoryStore,
    sleep: Arc<dyn SleepProtecting>,
    engines: HashMap<Kind, Arc<dyn DownloadEngine>>,
    clock: Arc<dyn Clock>,
    config: DownloadManagerConfig,
    events: watch::Sender<DownloadEvent>,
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
fn clear_live(j: &mut DownloadJob) {
    j.speed = None;
    j.eta = None;
    j.stage = None;
    j.peer_count = None;
    j.seeder_count = None;
    j.upload_speed = None;
    j.uploaded_bytes = None;
    j.seed_ratio = None;
    j.p2p_route = None;
}
fn resume_job(j: &mut DownloadJob) {
    j.persisted.status = Status::Queued;
    j.persisted.completed_at = None;
    j.persisted.error_message = None;
    clear_live(j);
    if j.persisted.engine_id == Kind::Torrent {
        j.persisted
            .metadata
            .insert("torrentResume".into(), "true".into());
    }
}
fn matches_request(j: &DownloadJob, r: &DownloadRequest) -> bool {
    let p = &j.persisted;
    let mut a = p.metadata.clone();
    let mut b = r.metadata.clone();
    a.remove("torrentResume");
    b.remove("torrentResume");
    p.local_path == r.local_path
        && p.source_path == r.source_path
        && p.engine_id == r.engine_id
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
impl DownloadManager {
    pub fn new(
        store: DownloadHistoryStore,
        sleep: Arc<dyn SleepProtecting>,
        engines: HashMap<Kind, Arc<dyn DownloadEngine>>,
        clock: Arc<dyn Clock>,
        mut config: DownloadManagerConfig,
    ) -> Result<Self, StoreError> {
        config.max_concurrent_downloads = config.max_concurrent_downloads.max(1);
        config.max_concurrent_torrent_downloads = config.max_concurrent_torrent_downloads.max(1);
        let jobs = store.load()?;
        let (events, _) = watch::channel(DownloadEvent { jobs: jobs.clone() });
        Ok(Self {
            inner: Arc::new(Inner {
                state: Mutex::new(State {
                    jobs,
                    running: HashMap::new(),
                    resumed: HashSet::new(),
                    samples: HashMap::new(),
                    last_save: None,
                }),
                store,
                sleep,
                engines,
                clock,
                config,
                events,
            }),
        })
    }
    pub fn subscribe(&self) -> watch::Receiver<DownloadEvent> {
        self.inner.events.subscribe()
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
                    .is_ok_and(|d| d >= self.inner.config.history_save_interval)
            }))
            && self.inner.store.save(&s.jobs).is_ok()
        {
            s.last_save = Some(now);
        }
        if self.inner.config.prevent_sleep_during_downloads
            && s.jobs.iter().any(|j| active(j.persisted.status))
        {
            self.inner.sleep.acquire()
        } else {
            self.inner.sleep.release()
        }
        self.inner.events.send_replace(DownloadEvent {
            jobs: s.jobs.clone(),
        });
    }
    pub fn update_sleep_assertion(&self) {
        let mut s = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
        self.update(&mut s, false);
    }
    pub fn enqueue(&self, requests: Vec<DownloadRequest>) -> Vec<Uuid> {
        self.enqueue_internal(requests, true)
    }
    fn enqueue_internal(&self, requests: Vec<DownloadRequest>, resume_matches: bool) -> Vec<Uuid> {
        let mut s = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
        let mut ids = Vec::new();
        for r in requests {
            if let Some(i) = s.jobs.iter().position(|j| {
                resume_matches && j.persisted.status == Status::Paused && matches_request(j, &r)
            }) {
                let id = s.jobs[i].persisted.id;
                if r.transient_source_url.is_some() {
                    s.jobs[i].transient_source_url = r.transient_source_url;
                }
                resume_job(&mut s.jobs[i]);
                s.resumed.insert(id);
                ids.push(id);
                continue;
            }
            let id = Uuid::new_v4();
            let p = PersistedDownloadJob {
                id,
                account_id: r.account_id,
                remote_name: r.remote_name,
                public_key: r.public_key,
                provider_id: r.provider_id,
                engine_id: r.engine_id,
                is_directory: r.is_directory,
                resource_type: r.resource_type,
                source_path: r.source_path,
                name: r.name,
                local_path: r.local_path,
                expected_size: r.expected_size,
                allow_overwrite: r.allow_overwrite,
                metadata: r.metadata,
                added_at: self.inner.clock.now(),
                status: Status::Queued,
                started_at: None,
                completed_at: None,
                bytes_downloaded: 0,
                total_bytes: if r.is_directory {
                    None
                } else {
                    r.expected_size
                },
                error_message: None,
                torrent: r.torrent,
                schema_version: 4,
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
            let pos = s.jobs.iter().position(|j| {
                let p = &j.persisted;
                p.status == Status::Queued
                    && (if p.engine_id == Kind::Torrent {
                        torrents < self.inner.config.max_concurrent_torrent_downloads
                    } else {
                        normal < self.inner.config.max_concurrent_downloads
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
            let control = JobControl::default();
            let (done_tx, done) = watch::channel(false);
            s.running.insert(
                id,
                Running {
                    control: control.clone(),
                    done,
                },
            );
            let manager = self.clone();
            let engine = self.inner.engines.get(&job.persisted.engine_id).cloned();
            tokio::spawn(async move {
                let outcome = if let Some(engine) = engine {
                    let m = manager.clone();
                    engine
                        .execute(
                            &job,
                            control.clone(),
                            Arc::new(move |p| m.apply_progress(id, p)),
                        )
                        .await
                } else {
                    DownloadExecutionOutcome::Failed("Download engine unavailable.".into())
                };
                manager.finish(id, control, outcome);
                done_tx.send_replace(true);
            });
        }
        self.update(&mut s, true);
    }
    pub fn apply_progress(&self, id: Uuid, p: DownloadEngineProgress) {
        let mut s = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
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
        j.p2p_route = p.p2p_route;
        if let Some(v) = p.delivered_name {
            j.persisted.name = v;
        }
        if let Some(v) = p.delivered_destination {
            j.persisted.local_path = v.to_string_lossy().into_owned();
        }
        if let Some(v) = p.delivered_is_directory {
            j.persisted.is_directory = v;
        }
        self.update(&mut s, false);
    }
    fn finish(&self, id: Uuid, control: JobControl, outcome: DownloadExecutionOutcome) {
        let mut s = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(j) = s
            .jobs
            .iter_mut()
            .find(|j| j.persisted.id == id && active(j.persisted.status))
        {
            let outcome = if control.is_cancelled() {
                DownloadExecutionOutcome::Cancelled
            } else if control.is_paused() && !matches!(outcome, DownloadExecutionOutcome::Completed)
            {
                DownloadExecutionOutcome::Paused
            } else {
                outcome
            };
            clear_live(j);
            j.persisted.error_message = None;
            j.persisted.status = match outcome {
                DownloadExecutionOutcome::Completed => Status::Completed,
                DownloadExecutionOutcome::Paused => Status::Paused,
                DownloadExecutionOutcome::Cancelled => Status::Cancelled,
                DownloadExecutionOutcome::Failed(e) => {
                    j.persisted.error_message = Some(e);
                    Status::Failed
                }
            };
            j.persisted.completed_at = if j.persisted.status == Status::Paused {
                None
            } else {
                Some(self.inner.clock.now())
            };
        }
        s.running.remove(&id);
        s.samples.remove(&id);
        self.update(&mut s, true);
        drop(s);
        self.start_next_if_needed();
    }
    pub fn can_pause(&self, j: &DownloadJob) -> bool {
        let p = &j.persisted;
        active(p.status)
            && self
                .inner
                .engines
                .get(&p.engine_id)
                .is_some_and(|e| e.supports_pause(j))
            && p.metadata
                .get("browserDownload")
                .is_none_or(|v| v != "true")
            && !(p.engine_id == Kind::Ytdlp
                && (p.metadata.contains_key("mediaLiveMinutes")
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
            let s = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
            if !s
                .jobs
                .iter()
                .any(|j| j.persisted.id == id && self.can_pause(j))
            {
                return;
            }
            s.running.get(&id).map(|r| {
                r.control.pause();
                r.done.clone()
            })
        };
        wait_done(wait).await;
    }
    pub fn resume(&self, id: Uuid) {
        let mut s = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(j) = s
            .jobs
            .iter_mut()
            .find(|j| j.persisted.id == id && j.persisted.status == Status::Paused)
        {
            resume_job(j);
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
            let Some(i) = s.jobs.iter().position(|j| j.persisted.id == id) else {
                return;
            };
            let status = s.jobs[i].persisted.status;
            if active(status) {
                (
                    s.running.get(&id).map(|r| {
                        r.control.cancel();
                        r.done.clone()
                    }),
                    None,
                )
            } else if matches!(status, Status::Queued | Status::Paused) {
                let j = &mut s.jobs[i];
                let old = j.clone();
                j.persisted.status = Status::Cancelled;
                j.persisted.completed_at = Some(self.inner.clock.now());
                if status == Status::Queued {
                    j.persisted.error_message = Some("Download cancelled before starting.".into());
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
            let mut queued = Vec::new();
            let now = self.inner.clock.now();
            for job in &mut s.jobs {
                if job.persisted.status == Status::Queued {
                    queued.push(job.clone());
                    job.persisted.status = Status::Cancelled;
                    job.persisted.completed_at = Some(now);
                    job.persisted.error_message =
                        Some("Download cancelled before starting.".into());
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
        self.inner.sleep.release();
    }
    pub fn can_retry(&self, j: &DownloadJob) -> bool {
        let p = &j.persisted;
        let e = self.inner.engines.get(&p.engine_id);
        (j.is_retryable()
            || (p.engine_id == Kind::P2pShare
                && matches!(p.status, Status::Failed | Status::Interrupted)
                && e.is_some_and(|e| e.has_resumable_state(p.id))))
            && (p.engine_id != Kind::Torrent || e.is_some_and(|e| e.has_torrent_source(p.id)))
    }
    pub fn retry(&self, id: Uuid) -> Option<Uuid> {
        let mut s = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
        let j = s.jobs.iter().find(|j| j.persisted.id == id)?.clone();
        if !self.can_retry(&j) {
            return None;
        }
        if j.persisted.engine_id == Kind::P2pShare
            && matches!(j.persisted.status, Status::Failed | Status::Interrupted)
            && self
                .inner
                .engines
                .get(&Kind::P2pShare)
                .is_some_and(|e| e.has_resumable_state(id))
        {
            let j = s.jobs.iter_mut().find(|j| j.persisted.id == id)?;
            resume_job(j);
            s.resumed.insert(id);
            self.update(&mut s, true);
            drop(s);
            self.start_next_if_needed();
            return Some(id);
        }
        drop(s);
        let mut r = DownloadRequest::from(&j);
        if r.engine_id != Kind::P2pShare {
            r.allow_overwrite = true;
        }
        if r.engine_id == Kind::Torrent {
            r.metadata.insert("torrentResume".into(), "true".into());
        }
        self.enqueue_internal(vec![r], false).into_iter().next()
    }
    pub fn can_redownload(&self, j: &DownloadJob) -> bool {
        let p = &j.persisted;
        p.status == Status::Completed
            && !matches!(p.engine_id, Kind::P2pShare | Kind::LanShare)
            && (p.engine_id != Kind::Torrent
                || self
                    .inner
                    .engines
                    .get(&p.engine_id)
                    .is_some_and(|e| e.has_torrent_source(p.id)))
    }
    pub fn redownload(&self, id: Uuid) -> Option<Uuid> {
        let j = self.jobs().into_iter().find(|j| j.persisted.id == id)?;
        if !self.can_redownload(&j) {
            return None;
        }
        let mut r = DownloadRequest::from(&j);
        r.allow_overwrite = true;
        self.enqueue_internal(vec![r], false).into_iter().next()
    }
    fn remove_where(&self, pred: impl Fn(&DownloadJob) -> bool) {
        let mut s = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
        let removed: Vec<_> = s
            .jobs
            .iter()
            .filter(|j| pred(j))
            .map(|j| (j.persisted.engine_id, j.persisted.id))
            .collect();
        s.jobs.retain(|j| !pred(j));
        for (kind, id) in removed {
            if let Some(e) = self.inner.engines.get(&kind) {
                e.cleanup_private_metadata(id);
            }
        }
        self.update(&mut s, true);
    }
    pub fn remove_job(&self, id: Uuid) {
        let mut s = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
        let Some(j) = s
            .jobs
            .iter()
            .find(|j| j.persisted.id == id && terminal(j.persisted.status))
        else {
            return;
        };
        let path = j.persisted.local_path.clone();
        let added = j.persisted.added_at;
        let prune = matches!(j.persisted.status, Status::Failed | Status::Cancelled);
        let pred = |j: &DownloadJob| {
            j.persisted.id == id
                || (prune
                    && matches!(j.persisted.status, Status::Failed | Status::Cancelled)
                    && j.persisted.local_path == path
                    && j.persisted.added_at <= added)
        };
        let removed: Vec<_> = s
            .jobs
            .iter()
            .filter(|j| pred(j))
            .map(|j| (j.persisted.engine_id, j.persisted.id))
            .collect();
        s.jobs.retain(|j| !pred(j));
        for (kind, id) in removed {
            if let Some(e) = self.inner.engines.get(&kind) {
                e.cleanup_private_metadata(id);
            }
        }
        self.update(&mut s, true);
    }
    pub fn clear_attention_jobs(&self) {
        self.remove_where(|j| matches!(j.persisted.status, Status::Failed | Status::Cancelled));
    }
    pub fn clear_history(&self) {
        self.remove_where(|j| terminal(j.persisted.status));
    }
}
