//! Discovery, admission control and lifecycle management for LAN transfers.
use super::{
    network,
    notes::{LanNote, LanNotesPayload, LanNotesState},
    transfer,
    wire::{self, Offer},
};
use mdns_sd::{ServiceDaemon, ServiceEvent, ServiceInfo};
use ring::{
    rand::{SecureRandom, SystemRandom},
    signature::Ed25519KeyPair,
};
use serde::{Deserialize, Serialize};
use std::{
    collections::{HashMap, HashSet, VecDeque},
    io,
    net::{IpAddr, SocketAddr},
    path::{Path, PathBuf},
    sync::{
        atomic::{AtomicBool, Ordering as AtomicOrdering},
        Arc, Mutex,
    },
    time::{Duration, Instant},
};
use tokio::{
    net::{TcpListener, TcpStream},
    sync::{oneshot, watch},
    task::JoinHandle,
};
use uuid::Uuid;

const SERVICE: &str = "_downdone._tcp.local.";
const WINDOW: Duration = Duration::from_secs(60);

pub fn sanitize_device_name(hostname: &str) -> String {
    let mut name = String::new();
    for c in hostname.trim().chars().filter(|c| !network::forbidden(*c)) {
        if name.len() + c.len_utf8() > 120 {
            break;
        }
        name.push(c);
    }
    let name = name.trim().to_owned();
    if name.is_empty() {
        "DownDone".into()
    } else {
        name
    }
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct LanIdentity {
    pub id: String,
    pub name: String,
    pub os: String,
}
impl LanIdentity {
    /// The caller persists `id` and supplies it again when the application starts.
    pub fn new(id: Uuid, hostname: &str) -> Self {
        Self {
            id: id.to_string(),
            name: sanitize_device_name(hostname),
            os: if cfg!(windows) { "windows" } else { "macos" }.into(),
        }
    }
}
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct LanPeerInfo {
    pub id: String,
    pub name: String,
    pub os: String,
    pub address: SocketAddr,
    pub supports_notes: bool,
    pub notes_revision: Option<String>,
}
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct LanIncomingRequestInfo {
    pub id: Uuid,
    pub offer: Offer,
    pub sas: String,
    pub can_remember: bool,
}
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct LanTransferInfo {
    pub id: Uuid,
    pub peer_id: String,
    pub direction: String,
    pub status: String,
    pub sas: Option<String>,
    pub bytes_transferred: u64,
    pub total_bytes: u64,
    pub current_file: String,
    pub error: Option<String>,
    pub can_resume: bool,
    /// Optional preparation phase, currently `"zip"` while an archive is built.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub phase: Option<String>,
}
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct LanReceivedInfo {
    pub id: Uuid,
    pub peer_name: String,
    pub path: PathBuf,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct LanSnapshot {
    pub device_id: String,
    pub device_name: String,
    pub receiving_enabled: bool,
    pub browsing_enabled: bool,
    pub diagnostics: Vec<String>,
    pub discovery_error: Option<String>,
    pub peers: Vec<LanPeerInfo>,
    pub incoming: Vec<LanIncomingRequestInfo>,
    pub transfers: Vec<LanTransferInfo>,
    pub last_received: Option<LanReceivedInfo>,
    pub has_trusted_senders: bool,
    pub notes: Vec<LanNote>,
}

fn identity_key(id: &str) -> String {
    Uuid::parse_str(id)
        .map(|id| id.to_string())
        .unwrap_or_else(|_| id.to_owned())
}
fn same_identity(a: &str, b: &str) -> bool {
    identity_key(a) == identity_key(b)
}
/// A dropped connection can be continued; protocol or permission failures cannot.
fn is_resumable(error: &io::Error) -> bool {
    !matches!(
        error.kind(),
        io::ErrorKind::InvalidData
            | io::ErrorKind::PermissionDenied
            | io::ErrorKind::Interrupted
            | io::ErrorKind::NotFound
    )
}
#[derive(Default)]
struct RateLimits {
    connections: HashMap<IpAddr, VecDeque<Instant>>,
    ips: HashMap<IpAddr, VecDeque<Instant>>,
    senders: HashMap<String, VecDeque<Instant>>,
}
pub(super) fn attempt<K: std::hash::Hash + Eq>(
    map: &mut HashMap<K, VecDeque<Instant>>,
    key: K,
    now: Instant,
) -> bool {
    attempt_limit(map, key, now, 3)
}
fn attempt_limit<K: std::hash::Hash + Eq>(
    map: &mut HashMap<K, VecDeque<Instant>>,
    key: K,
    now: Instant,
    limit: usize,
) -> bool {
    map.retain(|_, times| {
        while times
            .front()
            .is_some_and(|t| now.duration_since(*t) >= WINDOW)
        {
            times.pop_front();
        }
        !times.is_empty()
    });
    if !map.contains_key(&key) && map.len() >= 128 {
        return false;
    }
    let times = map.entry(key).or_default();
    if times.len() >= limit {
        return false;
    }
    times.push_back(now);
    true
}
/// Sender-side state kept while a transfer waits for Continue.
#[derive(Clone)]
struct OutgoingResumeRecord {
    row_id: Uuid,
    address: SocketAddr,
    state: transfer::SendResumeState,
}
struct PreparationDone {
    finished: AtomicBool,
    notify: tokio::sync::Notify,
}
impl PreparationDone {
    fn new() -> Self {
        Self {
            finished: AtomicBool::new(false),
            notify: tokio::sync::Notify::new(),
        }
    }
    fn signal(&self) {
        self.finished.store(true, AtomicOrdering::SeqCst);
        self.notify.notify_waiters();
    }
    async fn wait(&self) {
        if self.finished.load(AtomicOrdering::SeqCst) {
            return;
        }
        let notified = self.notify.notified();
        if self.finished.load(AtomicOrdering::SeqCst) {
            return;
        }
        notified.await;
    }
}
#[derive(Clone)]
struct PreparationRecord {
    cancel: Arc<AtomicBool>,
    done: Arc<PreparationDone>,
}
/// Handle for a transfer row that is still collecting its outgoing artifact.
pub struct LanPreparation {
    manager: LanShareManager,
    id: Uuid,
    cancel: Arc<AtomicBool>,
    done: Arc<PreparationDone>,
}
impl LanPreparation {
    pub fn id(&self) -> Uuid {
        self.id
    }
    pub fn is_cancelled(&self) -> bool {
        self.cancel.load(AtomicOrdering::SeqCst)
    }
    pub fn report(&self, bytes_transferred: u64, total_bytes: u64, current_file: &str) {
        self.manager.update(|s| {
            if !s.preparations.contains_key(&self.id) {
                return;
            }
            if let Some(t) = s.snapshot.transfers.iter_mut().find(|t| t.id == self.id) {
                t.status = "preparing".into();
                t.bytes_transferred = bytes_transferred;
                t.total_bytes = total_bytes;
                t.current_file = current_file.to_owned();
            }
        });
    }
    /// Marks the row cancelled after the worker has closed and removed its artifact.
    pub fn cancel(self) {
        self.manager.abort_preparation(self.id, None);
    }
    /// Marks the row failed after the worker has closed and removed its artifact.
    pub fn fail(self, message: &str) {
        self.manager
            .abort_preparation(self.id, Some(message.to_owned()));
    }
    /// Atomically hands a finished artifact to the normal LAN send path.
    pub fn handoff(self, archive: PathBuf, owned: tempfile::TempDir) -> Result<(), String> {
        match self.manager.handoff_preparation(self.id, archive, owned) {
            Ok(()) => Ok(()),
            Err(PreparationHandoff::Cancelled) => {
                self.manager.abort_preparation(self.id, None);
                Err("ZIP preparation cancelled".into())
            }
            Err(PreparationHandoff::Failed(error)) => {
                self.manager.abort_preparation(self.id, Some(error.clone()));
                Err(error)
            }
        }
    }
}
impl Drop for LanPreparation {
    fn drop(&mut self) {
        // A panic in the worker must not leave a permanently preparing row.
        let unfinished = self
            .manager
            .inner
            .state
            .lock()
            .unwrap()
            .preparations
            .contains_key(&self.id);
        if unfinished {
            self.manager
                .abort_preparation(self.id, Some("ZIP preparation failed".into()));
        }
        self.done.signal();
    }
}
enum PreparationHandoff {
    Cancelled,
    Failed(String),
}
/// Receiver-side state kept while a transfer waits for Continue. The sender's
/// listening endpoint is resolved from live discovery when the transfer is
/// resumed, never from the ephemeral port of the interrupted connection.
#[derive(Clone)]
struct IncomingResumeRecord {
    row_id: Uuid,
    state: Box<transfer::ReceiveResumeState>,
}
/// Work selected by [`LanShareManager::resume_transfer`].
enum ResumePlan {
    Send(SocketAddr, Box<transfer::SendResumeState>),
    Receive(SocketAddr, Box<transfer::ReceiveResumeState>),
}
enum ResumeKind {
    Send(transfer::SendResumeState),
    Receive(transfer::ReceiveResumeState),
}
enum ResumeOutcome {
    Done(Option<PathBuf>),
    Interrupted,
}
struct State {
    snapshot: LanSnapshot,
    notes: LanNotesState,
    last_synced_notes_key: HashMap<String, String>,
    notes_sync_tasks: HashMap<String, JoinHandle<()>>,
    rates: RateLimits,
    trusted_senders: HashMap<String, PathBuf>,
    incoming_names: HashMap<Uuid, String>,
    incoming_ips: HashMap<Uuid, IpAddr>,
    outgoing: HashMap<Uuid, String>,
    outgoing_resumes: HashMap<String, OutgoingResumeRecord>,
    incoming_resumes: HashMap<String, IncomingResumeRecord>,
    resume_operation_rows: HashMap<Uuid, Uuid>,
    resume_gates: HashSet<Uuid>,
    cancel_requested: HashSet<Uuid>,
    preparations: HashMap<Uuid, PreparationRecord>,
    owned_dirs: HashMap<Uuid, Vec<tempfile::TempDir>>,
    send_done: HashMap<Uuid, Arc<PreparationDone>>,
    zip_preparation_allowed: bool,
    approvals: HashMap<Uuid, oneshot::Sender<Option<PathBuf>>>,
    confirms: HashMap<Uuid, (String, oneshot::Sender<bool>)>,
    cancels: HashMap<Uuid, oneshot::Sender<()>>,
    peer_names: HashMap<String, String>,
    listener: Option<JoinHandle<()>>,
    browser: Option<JoinHandle<()>>,
    service_name: Option<String>,
    listen_port: Option<u16>,
    stopped: bool,
}
// Only controlled event codes and counts. Never include raw TXT, endpoints or error messages.
fn record_event(events: &mut Vec<String>, event: &str) {
    if events.len() >= 40 {
        events.remove(0);
    }
    events.push(format!(
        "{}Z {event}",
        chrono::Utc::now().format("%H:%M:%S")
    ));
}

fn initial_snapshot(identity: &LanIdentity) -> LanSnapshot {
    LanSnapshot {
        device_id: identity.id.clone(),
        device_name: identity.name.clone(),
        receiving_enabled: false,
        browsing_enabled: false,
        diagnostics: Vec::new(),
        discovery_error: None,
        peers: vec![],
        incoming: vec![],
        transfers: vec![],
        last_received: None,
        has_trusted_senders: false,
        notes: vec![],
    }
}
#[derive(Serialize, Deserialize)]
struct TrustStore {
    key_seed: [u8; 32],
    senders: HashMap<String, PathBuf>,
}

impl TrustStore {
    fn load(path: Option<&Path>) -> io::Result<Self> {
        if let Some(path) = path {
            match std::fs::read(path) {
                Ok(data) => return Ok(serde_json::from_slice(&data)?),
                Err(error) if error.kind() == io::ErrorKind::NotFound => {}
                Err(error) => return Err(error),
            }
        }
        let mut key_seed = [0; 32];
        SystemRandom::new()
            .fill(&mut key_seed)
            .map_err(|_| io::Error::other("Random generator unavailable"))?;
        let store = Self {
            key_seed,
            senders: HashMap::new(),
        };
        if let Some(path) = path {
            crate::stores::save_json(path, &store).map_err(io::Error::other)?;
        }
        Ok(store)
    }
}

struct Inner {
    identity: LanIdentity,
    key_seed: [u8; 32],
    signing_key: Ed25519KeyPair,
    trust_path: Option<PathBuf>,
    notes_path: Option<PathBuf>,
    daemon: Option<ServiceDaemon>,
    state: Mutex<State>,
    events: watch::Sender<LanSnapshot>,
    control: tokio::sync::Mutex<()>,
    /// Deterministic loopback tests enable this on their manager only.
    #[cfg(test)]
    allow_loopback: std::sync::atomic::AtomicBool,
}
#[derive(Clone)]
pub struct LanShareManager {
    inner: Arc<Inner>,
}
impl LanShareManager {
    pub fn new(identity: LanIdentity) -> Result<Self, String> {
        Self::with_storage(identity, None)
    }

    pub fn with_storage(
        identity: LanIdentity,
        trust_path: Option<PathBuf>,
    ) -> Result<Self, String> {
        let trust = TrustStore::load(trust_path.as_deref()).map_err(|e| e.to_string())?;
        let notes_path = trust_path
            .as_ref()
            .and_then(|p| p.parent())
            .map(|dir| dir.join("lan-notes.json"));
        let notes = LanNotesState::load(notes_path.as_deref());
        let signing_key =
            Ed25519KeyPair::from_seed_unchecked(&trust.key_seed).map_err(|e| e.to_string())?;
        let uuid = Uuid::parse_str(&identity.id).map_err(|e| e.to_string())?;
        let identity = LanIdentity::new(uuid, &identity.name);
        let (daemon, discovery_error) = match ServiceDaemon::new() {
            Ok(daemon) => (Some(daemon), None),
            Err(e) => (None, Some(e.to_string())),
        };
        let mut snapshot = initial_snapshot(&identity);
        snapshot.discovery_error = discovery_error;
        snapshot.has_trusted_senders = !trust.senders.is_empty();
        snapshot.notes = notes.notes().to_vec();
        let (events, _) = watch::channel(snapshot.clone());
        Ok(Self {
            inner: Arc::new(Inner {
                identity,
                key_seed: trust.key_seed,
                signing_key,
                trust_path,
                notes_path,
                daemon,
                events,
                control: tokio::sync::Mutex::new(()),
                #[cfg(test)]
                allow_loopback: std::sync::atomic::AtomicBool::new(false),
                state: Mutex::new(State {
                    snapshot,
                    notes,
                    last_synced_notes_key: HashMap::new(),
                    notes_sync_tasks: HashMap::new(),
                    rates: RateLimits::default(),
                    trusted_senders: trust.senders,
                    incoming_names: HashMap::new(),
                    incoming_ips: HashMap::new(),
                    outgoing: HashMap::new(),
                    outgoing_resumes: HashMap::new(),
                    incoming_resumes: HashMap::new(),
                    resume_operation_rows: HashMap::new(),
                    resume_gates: HashSet::new(),
                    cancel_requested: HashSet::new(),
                    preparations: HashMap::new(),
                    owned_dirs: HashMap::new(),
                    send_done: HashMap::new(),
                    zip_preparation_allowed: false,
                    approvals: HashMap::new(),
                    confirms: HashMap::new(),
                    cancels: HashMap::new(),
                    peer_names: HashMap::new(),
                    listener: None,
                    browser: None,
                    service_name: None,
                    listen_port: None,
                    stopped: false,
                }),
            }),
        })
    }
    fn daemon(&self) -> Result<&ServiceDaemon, String> {
        self.inner.daemon.as_ref().ok_or_else(|| {
            self.snapshot()
                .discovery_error
                .unwrap_or_else(|| "LAN discovery unavailable".into())
        })
    }
    fn update<R>(&self, f: impl FnOnce(&mut State) -> R) -> R {
        let mut s = self.inner.state.lock().unwrap();
        let r = f(&mut s);
        self.inner.events.send_replace(s.snapshot.clone());
        r
    }
    fn diagnose(&self, event: &str) {
        self.update(|s| record_event(&mut s.snapshot.diagnostics, event));
    }
    fn same_subnet(&self, ip: IpAddr) -> io::Result<bool> {
        #[cfg(test)]
        if self
            .inner
            .allow_loopback
            .load(std::sync::atomic::Ordering::Relaxed)
            && ip.is_loopback()
        {
            return Ok(true);
        }
        network::same_subnet(ip)
    }
    pub fn snapshot(&self) -> LanSnapshot {
        self.inner.state.lock().unwrap().snapshot.clone()
    }
    pub fn subscribe(&self) -> watch::Receiver<LanSnapshot> {
        self.inner.events.subscribe()
    }
    fn register_mdns_service(
        &self,
        device_name: &str,
        notes_revision: &str,
        port: u16,
    ) -> Result<String, String> {
        let id = &self.inner.identity;
        let instance = format!("DownDone-{}", id.id);
        let host = format!("downdone-{}.local.", id.id);
        let properties = [
            ("v", "1"),
            ("id", id.id.as_str()),
            ("name", device_name),
            ("os", id.os.as_str()),
            ("notes", "1"),
            ("nv", notes_revision),
        ];
        let ipv4_addrs: Vec<IpAddr> = if_addrs::get_if_addrs()
            .unwrap_or_default()
            .into_iter()
            .filter_map(|iface| match iface.addr {
                if_addrs::IfAddr::V4(v4) if !v4.ip.is_loopback() && !v4.ip.is_unspecified() => {
                    Some(IpAddr::V4(v4.ip))
                }
                _ => None,
            })
            .collect();
        let info = if ipv4_addrs.is_empty() {
            ServiceInfo::new(SERVICE, &instance, &host, "", port, &properties[..])
                .map_err(|e| e.to_string())?
                .enable_addr_auto()
        } else {
            ServiceInfo::new(
                SERVICE,
                &instance,
                &host,
                ipv4_addrs.as_slice(),
                port,
                &properties[..],
            )
            .map_err(|e| e.to_string())?
        };
        let fullname = info.get_fullname().to_owned();
        self.daemon()?.register(info).map_err(|e| e.to_string())?;
        Ok(fullname)
    }
    pub fn set_device_name(&self, name: String) {
        let sanitized = sanitize_device_name(&name);
        let reregister = self.update(|s| {
            if s.snapshot.device_name == sanitized {
                return None;
            }
            s.snapshot.device_name = sanitized.clone();
            if s.snapshot.receiving_enabled && !s.stopped {
                s.listen_port
                    .map(|port| (port, sanitized, s.notes.revision()))
            } else {
                None
            }
        });
        if let Some((port, new_name, notes_rev)) = reregister {
            match self.register_mdns_service(&new_name, &notes_rev, port) {
                Ok(fullname) => {
                    self.update(|s| {
                        s.service_name = Some(fullname);
                        s.snapshot.discovery_error = None;
                    });
                }
                Err(error) => {
                    self.update(|s| {
                        s.snapshot.discovery_error = Some(error);
                    });
                }
            }
        }
    }

    pub fn notes(&self) -> Vec<LanNote> {
        self.inner.state.lock().unwrap().notes.notes().to_vec()
    }

    pub fn add_note(&self, text: &str) -> Result<LanNote, String> {
        let (device_id, device_name) = {
            let s = self.inner.state.lock().unwrap();
            (
                self.inner.identity.id.clone(),
                s.snapshot.device_name.clone(),
            )
        };
        let note = self.update(|s| {
            let note = s.notes.add(text, &device_id, &device_name)?;
            s.snapshot.notes = s.notes.notes().to_vec();
            Ok::<_, String>(note)
        })?;
        self.persist_and_broadcast_notes(None);
        Ok(note)
    }

    pub fn delete_note(&self, id: &str) -> bool {
        let changed = self.update(|s| {
            let changed = s.notes.delete(id);
            if changed {
                s.snapshot.notes = s.notes.notes().to_vec();
            }
            changed
        });
        if changed {
            self.persist_and_broadcast_notes(None);
        }
        changed
    }

    pub fn add_mobile_note(&self, text: &str, author_name: &str) -> Result<LanNote, String> {
        let note = self.update(|s| {
            let note = s.notes.add(text, "mobile", author_name)?;
            s.snapshot.notes = s.notes.notes().to_vec();
            Ok::<_, String>(note)
        })?;
        self.persist_and_broadcast_notes(None);
        Ok(note)
    }

    pub fn delete_mobile_note(&self, id: &str) -> bool {
        self.delete_note(id)
    }

    fn persist_and_broadcast_notes(&self, exclude_peer_id: Option<&str>) {
        let (notes_snapshot, reregister) = {
            let s = self.inner.state.lock().unwrap();
            let reregister = if s.snapshot.receiving_enabled && !s.stopped {
                s.listen_port
                    .map(|port| (port, s.snapshot.device_name.clone(), s.notes.revision()))
            } else {
                None
            };
            (s.notes.clone(), reregister)
        };
        notes_snapshot.save(self.inner.notes_path.as_deref());
        if let Some((port, device_name, notes_rev)) = reregister {
            if let Ok(fullname) = self.register_mdns_service(&device_name, &notes_rev, port) {
                self.update(|s| {
                    s.service_name = Some(fullname);
                });
            }
        }
        self.sync_notes_with_peers(true, exclude_peer_id);
    }

    fn sync_notes_with_peers(&self, force: bool, exclude_peer_id: Option<&str>) {
        let (targets, payload) = {
            let mut s = self.inner.state.lock().unwrap();
            if s.stopped {
                return;
            }
            let local_rev = s.notes.revision();
            let payload = s.notes.payload();
            let mut targets = Vec::new();
            for peer in s.snapshot.peers.clone() {
                if !peer.supports_notes {
                    continue;
                }
                if exclude_peer_id.is_some_and(|ex| same_identity(ex, &peer.id)) {
                    continue;
                }
                let sync_key = format!(
                    "{local_rev}:{}",
                    peer.notes_revision.as_deref().unwrap_or("")
                );
                if !force {
                    if peer.notes_revision.as_deref() == Some(local_rev.as_str()) {
                        s.last_synced_notes_key.insert(peer.id.clone(), sync_key);
                        continue;
                    }
                    if s.last_synced_notes_key.get(&peer.id) == Some(&sync_key) {
                        continue;
                    }
                }
                if let Some(existing) = s.notes_sync_tasks.get(&peer.id) {
                    if !existing.is_finished() {
                        if force {
                            if let Some(task) = s.notes_sync_tasks.remove(&peer.id) {
                                task.abort();
                            }
                        } else {
                            continue;
                        }
                    }
                }
                targets.push(peer);
            }
            (targets, payload)
        };

        for peer in targets {
            let manager = self.clone();
            let payload = payload.clone();
            let peer_id = peer.id.clone();
            let peer_rev = peer.notes_revision.clone();
            let handle = tokio::spawn(async move {
                let mut stage = "subnet";
                let work = async {
                    if !manager.same_subnet(peer.address.ip())? {
                        return Err(io::Error::new(
                            io::ErrorKind::PermissionDenied,
                            "peer is not on the local subnet",
                        ));
                    }
                    stage = "connect";
                    manager.diagnose("notes out connect");
                    let stream = tokio::time::timeout(
                        Duration::from_secs(8),
                        TcpStream::connect(peer.address),
                    )
                    .await
                    .map_err(|_| io::Error::new(io::ErrorKind::TimedOut, "timed out"))??;
                    stream.set_nodelay(true)?;
                    stage = "exchange";
                    manager.diagnose("notes out exchange");
                    transfer::sync_notes(stream, payload).await
                };
                let result = work.await;
                match &result {
                    Ok(_) => manager.diagnose("notes out OK"),
                    Err(e) => manager.diagnose(&format!("notes out {stage} {:?}", e.kind())),
                }
                if let Ok(remote) = result {
                    let changed = manager.update(|s| {
                        let changed = s.notes.merge(&remote);
                        if changed {
                            s.snapshot.notes = s.notes.notes().to_vec();
                        }
                        let rev = s.notes.revision();
                        s.last_synced_notes_key.insert(
                            peer_id.clone(),
                            format!("{rev}:{}", peer_rev.as_deref().unwrap_or("")),
                        );
                        changed
                    });
                    if changed {
                        manager.persist_and_broadcast_notes(Some(&peer_id));
                    }
                }
                manager
                    .inner
                    .state
                    .lock()
                    .unwrap()
                    .notes_sync_tasks
                    .remove(&peer_id);
            });
            self.inner
                .state
                .lock()
                .unwrap()
                .notes_sync_tasks
                .insert(peer.id, handle);
        }
    }
    pub async fn set_receiving_enabled(&self, enabled: bool) -> Result<(), String> {
        let _guard = self.inner.control.lock().await;
        if self.inner.state.lock().unwrap().stopped {
            return Err("manager is shut down".into());
        }
        if self.snapshot().receiving_enabled == enabled {
            return Ok(());
        }
        if !enabled {
            let (task, name) = self.update(|s| {
                s.snapshot.receiving_enabled = false;
                s.listen_port = None;
                (s.listener.take(), s.service_name.take())
            });
            if let Some(task) = task {
                task.abort();
                let _ = task.await;
            }
            if let Some(name) = name {
                self.daemon()?
                    .unregister(&name)
                    .map_err(|e| e.to_string())?;
            }
            return Ok(());
        }
        let listener = TcpListener::bind(("0.0.0.0", 0))
            .await
            .map_err(|e| e.to_string())?;
        let port = listener.local_addr().map_err(|e| e.to_string())?.port();
        let (device_name, notes_rev) = {
            let s = self.inner.state.lock().unwrap();
            (s.snapshot.device_name.clone(), s.notes.revision())
        };
        let fullname = self.register_mdns_service(&device_name, &notes_rev, port)?;
        let manager = self.clone();
        let task = tokio::spawn(async move {
            while let Ok((stream, addr)) = listener.accept().await {
                manager.incoming_connection(stream, addr);
            }
        });
        self.update(|s| {
            s.listener = Some(task);
            s.service_name = Some(fullname);
            s.listen_port = Some(port);
            record_event(&mut s.snapshot.diagnostics, "TCP listen IPv4");
            s.snapshot.receiving_enabled = true;
            s.snapshot.discovery_error = None;
        });
        Ok(())
    }
    pub async fn set_browsing_enabled(&self, enabled: bool) -> Result<(), String> {
        let _guard = self.inner.control.lock().await;
        if self.inner.state.lock().unwrap().stopped {
            return Err("manager is shut down".into());
        }
        if self.snapshot().browsing_enabled == enabled {
            return Ok(());
        }
        if !enabled {
            let task = self.update(|s| {
                s.snapshot.browsing_enabled = false;
                s.snapshot.peers.clear();
                s.peer_names.clear();
                s.browser.take()
            });
            if let Some(task) = task {
                task.abort();
                let _ = task.await;
            }
            self.daemon()?
                .stop_browse(SERVICE)
                .map_err(|e| e.to_string())?;
            return Ok(());
        }
        let rx = self.daemon()?.browse(SERVICE).map_err(|e| {
            let message = e.to_string();
            self.update(|s| s.snapshot.discovery_error = Some(message.clone()));
            message
        })?;
        let manager = self.clone();
        let task = tokio::spawn(async move {
            while let Ok(event) = rx.recv_async().await {
                manager.discovery_event(event);
            }
        });
        self.update(|s| {
            s.browser = Some(task);
            record_event(&mut s.snapshot.diagnostics, "mDNS browse started");
            s.snapshot.browsing_enabled = true;
            s.snapshot.discovery_error = None;
        });
        Ok(())
    }
    fn discovery_event(&self, event: ServiceEvent) {
        match event {
            ServiceEvent::ServiceResolved(info) => {
                let txt: HashMap<String, String> = ["v", "id", "name", "os", "notes", "nv"]
                    .iter()
                    .filter_map(|k| {
                        info.get_property_val_str(k)
                            .map(|v| ((*k).to_owned(), v.to_owned()))
                    })
                    .collect();
                let Some(peer) = network::validate_txt(&txt, &self.inner.identity.id) else {
                    if !txt
                        .get("id")
                        .is_some_and(|id| id.eq_ignore_ascii_case(&self.inner.identity.id))
                    {
                        self.diagnose("mDNS rejected TXT");
                    }
                    return;
                };
                let ips = info.get_addresses();
                let address = match best_address(ips, info.get_port()) {
                    Ok(address) => address,
                    Err(reason) => {
                        let v4 = ips.iter().filter(|ip| ip.is_ipv4()).count();
                        self.diagnose(&format!(
                            "mDNS {} rejected {reason} v4={v4} v6={}",
                            peer.os,
                            ips.len() - v4
                        ));
                        return;
                    }
                };
                self.update(|s| {
                    record_event(
                        &mut s.snapshot.diagnostics,
                        &format!(
                            "mDNS {} resolved IPv{} notes={}",
                            peer.os,
                            if address.is_ipv4() { 4 } else { 6 },
                            peer.supports_notes
                        ),
                    );
                    if let Some(existing) = s
                        .snapshot
                        .peers
                        .iter_mut()
                        .find(|p| same_identity(&p.id, &peer.id))
                    {
                        *existing = LanPeerInfo {
                            id: peer.id.clone(),
                            name: peer.name,
                            os: peer.os,
                            address,
                            supports_notes: peer.supports_notes,
                            notes_revision: peer.notes_revision,
                        };
                    } else if s.snapshot.peers.len() < 128 {
                        s.snapshot.peers.push(LanPeerInfo {
                            id: peer.id.clone(),
                            name: peer.name,
                            os: peer.os,
                            address,
                            supports_notes: peer.supports_notes,
                            notes_revision: peer.notes_revision,
                        });
                    } else {
                        return;
                    }
                    s.peer_names.insert(info.get_fullname().to_owned(), peer.id);
                });
                self.sync_notes_with_peers(false, None);
            }
            ServiceEvent::ServiceRemoved(_, name) => {
                self.update(|s| {
                    if let Some(id) = s.peer_names.remove(&name) {
                        record_event(&mut s.snapshot.diagnostics, "mDNS removed");
                        s.snapshot.peers.retain(|p| p.id != id);
                        s.last_synced_notes_key.remove(&id);
                        if let Some(task) = s.notes_sync_tasks.remove(&id) {
                            task.abort();
                        }
                    }
                });
            }
            _ => {}
        }
    }
    fn incoming_connection(&self, stream: TcpStream, addr: SocketAddr) {
        match self.same_subnet(addr.ip()) {
            Ok(true) => (),
            Ok(false) => return self.diagnose("TCP in rejected subnet"),
            Err(_) => return self.diagnose("TCP in interface lookup failed"),
        }
        if stream.set_nodelay(true).is_err() {
            self.diagnose("TCP in nodelay failed");
            return;
        }
        let id = Uuid::new_v4();
        let (cancel, cancelled) = oneshot::channel();
        let admitted = self.update(|s| {
            if !attempt_limit(&mut s.rates.connections, addr.ip(), Instant::now(), 24)
                || s.incoming_ips.len() >= 8
                || s.incoming_ips
                    .values()
                    .filter(|ip| **ip == addr.ip())
                    .count()
                    >= 2
            {
                return false;
            }
            record_event(&mut s.snapshot.diagnostics, "TCP in accepted");
            s.incoming_ips.insert(id, addr.ip());
            s.cancels.insert(id, cancel);
            true
        });
        if !admitted {
            self.diagnose("TCP in rejected limit");
            return;
        }
        let manager = self.clone();
        tokio::spawn(async move {
            let approval_manager = manager.clone();
            let progress_manager = manager.clone();
            let notes_manager = manager.clone();
            let incoming = transfer::receive_incoming(
                stream,
                move |offer, sas| async move {
                    let (tx, rx) = oneshot::channel();
                    let allowed = approval_manager.update(|s| {
                        if !s.snapshot.receiving_enabled
                            || !attempt(&mut s.rates.ips, addr.ip(), Instant::now())
                            || !attempt(
                                &mut s.rates.senders,
                                identity_key(&offer.sender_id),
                                Instant::now(),
                            )
                        {
                            return false;
                        }
                        let auto_destination = offer
                            .device_key
                            .as_ref()
                            .and_then(|key| s.trusted_senders.get(key))
                            .filter(|dir| dir.is_dir())
                            .cloned();
                        let automatic = auto_destination.is_some();
                        s.incoming_names
                            .insert(id, sanitize_device_name(&offer.sender_name));
                        if automatic {
                            let _ = tx.send(auto_destination);
                        } else {
                            s.snapshot.incoming.push(LanIncomingRequestInfo {
                                id,
                                can_remember: offer.device_key.is_some()
                                    && approval_manager.inner.trust_path.is_some(),
                                offer: offer.clone(),
                                sas,
                            });
                            s.approvals.insert(id, tx);
                        }
                        s.snapshot.transfers.push(LanTransferInfo {
                            id,
                            peer_id: offer.sender_id,
                            direction: "incoming".into(),
                            status: if automatic {
                                "waitingForSender"
                            } else {
                                "awaitingApproval"
                            }
                            .into(),
                            sas: None,
                            bytes_transferred: 0,
                            total_bytes: offer.total_bytes,
                            current_file: String::new(),
                            error: None,
                            can_resume: false,
                            phase: None,
                        });
                        true
                    });
                    if !allowed {
                        return None;
                    }
                    tokio::time::timeout(Duration::from_secs(60), rx)
                        .await
                        .ok()
                        .and_then(Result::ok)
                        .flatten()
                },
                move |p| progress_manager.progress(id, p),
                move |remote: LanNotesPayload| {
                    let (changed, reply) = notes_manager.update(|s| {
                        let changed = s.notes.merge(&remote);
                        if changed {
                            s.snapshot.notes = s.notes.notes().to_vec();
                        }
                        (changed, s.notes.payload())
                    });
                    if changed {
                        notes_manager.persist_and_broadcast_notes(None);
                    }
                    reply
                },
                {
                    let resume_manager = manager.clone();
                    move |request| resume_manager.resolve_resume(id, request)
                },
            );
            let result = tokio::select! {
                r = incoming => r,
                _ = cancelled => Err(std::io::Error::new(std::io::ErrorKind::Interrupted, "cancelled"))
            };
            match result {
                Ok(transfer::IncomingResult::NotesSynced) => {
                    manager.diagnose("notes in OK");
                    manager.update(|s| {
                        s.incoming_ips.remove(&id);
                        s.cancels.remove(&id);
                    });
                }
                // A resume connection is synthetic; the real row is the
                // interrupted transfer recorded by the resolver.
                Ok(transfer::IncomingResult::File(path)) => {
                    let (row, done) = manager.release_connection(id);
                    manager.finish(row, Ok(Some(path)));
                    manager.finish_connection_task(row, done);
                }
                Ok(transfer::IncomingResult::Sent) => {
                    let (row, done) = manager.release_connection(id);
                    manager.finish(row, Ok(None));
                    manager.finish_connection_task(row, done);
                }
                Ok(transfer::IncomingResult::Interrupted(state)) => {
                    let (row, done) = manager.release_connection(id);
                    manager.mark_interrupted_incoming(row, state);
                    manager.finish_connection_task(row, done);
                }
                Err(error) => {
                    let (row, done) = manager.release_connection(id);
                    manager.diagnose(&format!("TCP in exchange {:?}", error.kind()));
                    manager.fail_connection(row, error);
                    manager.finish_connection_task(row, done);
                }
            }
        });
    }
    /// Marks whether the Share workspace may start ZIP preparation. Leaving
    /// the workspace atomically blocks late IPC starts and cancels any archive
    /// already being built; ordinary LAN transfers are untouched.
    pub fn set_zip_preparation_allowed(&self, allowed: bool) {
        self.update(|s| {
            s.zip_preparation_allowed = allowed;
            if !allowed {
                for record in s.preparations.values() {
                    record.cancel.store(true, AtomicOrdering::SeqCst);
                }
            }
        });
    }

    /// Reserves a visible outgoing row while an external worker builds the
    /// artifact that will be sent. Only one ZIP preparation may run at a time.
    pub fn begin_outgoing_preparation(&self, peer_id: &str) -> Result<LanPreparation, String> {
        let id = Uuid::new_v4();
        let cancel = Arc::new(AtomicBool::new(false));
        let done = Arc::new(PreparationDone::new());
        self.update(|s| {
            if s.stopped {
                return Err("manager is shut down".to_owned());
            }
            if !s.zip_preparation_allowed {
                return Err("Share workspace is not active".to_owned());
            }
            if !s.preparations.is_empty() {
                return Err("another ZIP preparation is already running".to_owned());
            }
            if !s.outgoing.is_empty() {
                return Err("outgoing transfer limit reached".to_owned());
            }
            let peer = s
                .snapshot
                .peers
                .iter()
                .find(|peer| same_identity(&peer.id, peer_id))
                .cloned()
                .ok_or_else(|| "peer not found".to_owned())?;
            s.snapshot.transfers.push(LanTransferInfo {
                id,
                peer_id: peer.id,
                direction: "outgoing".into(),
                status: "preparing".into(),
                sas: None,
                bytes_transferred: 0,
                total_bytes: 0,
                current_file: String::new(),
                error: None,
                can_resume: false,
                phase: Some("zip".into()),
            });
            s.preparations.insert(
                id,
                PreparationRecord {
                    cancel: Arc::clone(&cancel),
                    done: Arc::clone(&done),
                },
            );
            Ok(())
        })?;
        Ok(LanPreparation {
            manager: self.clone(),
            id,
            cancel,
            done,
        })
    }

    /// Signals every in-flight artifact preparation. Rows stay visible until the
    /// worker has closed its handles, removed its temporary files, and aborted.
    pub fn cancel_preparations(&self) -> usize {
        self.update(|s| {
            let mut cancelled = 0;
            for record in s.preparations.values() {
                if !record.cancel.swap(true, AtomicOrdering::SeqCst) {
                    cancelled += 1;
                }
            }
            cancelled
        })
    }

    fn abort_preparation(&self, id: Uuid, error: Option<String>) {
        self.update(|s| {
            s.preparations.remove(&id);
            s.owned_dirs.remove(&id);
            s.outgoing.remove(&id);
            s.cancels.remove(&id);
            if let Some(t) = s.snapshot.transfers.iter_mut().find(|t| t.id == id) {
                t.status = if error.is_some() {
                    "failed".into()
                } else {
                    "cancelled".into()
                };
                t.error = error;
                t.current_file.clear();
                t.can_resume = false;
                t.phase = None;
            }
        });
    }

    fn handoff_preparation(
        &self,
        id: Uuid,
        archive: PathBuf,
        owned: tempfile::TempDir,
    ) -> Result<(), PreparationHandoff> {
        let (cancel, cancelled) = oneshot::channel();
        let send_done = Arc::new(PreparationDone::new());
        let task_done = Arc::clone(&send_done);
        let peer = self.update(|s| -> Result<LanPeerInfo, PreparationHandoff> {
            let Some(record) = s.preparations.get(&id).cloned() else {
                return Err(PreparationHandoff::Failed(
                    "ZIP preparation is no longer available".into(),
                ));
            };
            if s.stopped || record.cancel.load(AtomicOrdering::SeqCst) {
                return Err(PreparationHandoff::Cancelled);
            }
            let peer_id = s
                .snapshot
                .transfers
                .iter()
                .find(|transfer| transfer.id == id)
                .map(|transfer| transfer.peer_id.clone())
                .ok_or_else(|| {
                    PreparationHandoff::Failed("transfer row is no longer available".into())
                })?;
            let peer = s
                .snapshot
                .peers
                .iter()
                .find(|peer| same_identity(&peer.id, &peer_id))
                .cloned()
                .ok_or_else(|| PreparationHandoff::Failed("peer not found".into()))?;
            s.preparations.remove(&id);
            s.owned_dirs.entry(id).or_default().push(owned);
            s.outgoing.insert(id, peer.id.clone());
            s.cancels.insert(id, cancel);
            s.send_done.insert(id, task_done);
            if let Some(t) = s.snapshot.transfers.iter_mut().find(|t| t.id == id) {
                t.status = "connecting".into();
                t.error = None;
                t.current_file.clear();
                t.phase = None;
            }
            Ok(peer)
        })?;
        self.spawn_outgoing_send(id, peer, vec![archive], cancelled, Some(send_done));
        Ok(())
    }

    pub async fn send_paths(&self, peer_id: &str, paths: Vec<PathBuf>) -> Result<Uuid, String> {
        let id = Uuid::new_v4();
        let (cancel, cancelled) = oneshot::channel();
        let peer = self.update(|s| {
            if s.stopped
                || !s.preparations.is_empty()
                || !s.outgoing.is_empty()
                || s.outgoing.values().any(|p| same_identity(p, peer_id))
            {
                return Err("outgoing transfer limit reached".to_owned());
            }
            let peer = s
                .snapshot
                .peers
                .iter()
                .find(|p| same_identity(&p.id, peer_id))
                .cloned()
                .ok_or_else(|| "peer not found".to_owned())?;
            s.outgoing.insert(id, peer.id.clone());
            s.cancels.insert(id, cancel);
            s.snapshot.transfers.push(LanTransferInfo {
                id,
                peer_id: peer.id.clone(),
                direction: "outgoing".into(),
                status: "preparing".into(),
                sas: None,
                bytes_transferred: 0,
                total_bytes: 0,
                current_file: String::new(),
                error: None,
                can_resume: false,
                phase: None,
            });
            Ok(peer)
        })?;
        self.spawn_outgoing_send(id, peer, paths, cancelled, None);
        Ok(id)
    }

    fn spawn_outgoing_send(
        &self,
        id: Uuid,
        peer: LanPeerInfo,
        paths: Vec<PathBuf>,
        cancelled: oneshot::Receiver<()>,
        done: Option<Arc<PreparationDone>>,
    ) {
        let task_done = match done {
            Some(done) => done,
            None => {
                let done = Arc::new(PreparationDone::new());
                self.update(|s| {
                    s.send_done.insert(id, Arc::clone(&done));
                });
                done
            }
        };
        let manager = self.clone();
        let cleanup_done = Arc::clone(&task_done);
        tokio::spawn(async move {
            let transfer_id = id.to_string();
            let identity_id = manager.inner.identity.id.clone();
            let address = peer.address;
            let mut manifest_state: Option<transfer::Manifest> = None;
            let mut peer_supports_resume = false;
            let work = async {
                let device_name = manager.snapshot().device_name;
                let mut manifest = tokio::task::spawn_blocking(move || {
                    transfer::build_manifest(&paths, identity_id, device_name)
                })
                .await
                .map_err(std::io::Error::other)??;
                manifest.offer.os = manager.inner.identity.os.clone();
                manifest_state = Some(manifest.clone());
                manager.update(|s| {
                    if let Some(t) = s.snapshot.transfers.iter_mut().find(|t| t.id == id) {
                        t.total_bytes = manifest.offer.total_bytes;
                        t.status = "connecting".into();
                    }
                });
                if !manager.same_subnet(peer.address.ip())? {
                    return Err(std::io::Error::new(
                        std::io::ErrorKind::PermissionDenied,
                        "peer is not on the local subnet",
                    ));
                }
                let stream =
                    tokio::time::timeout(Duration::from_secs(20), TcpStream::connect(peer.address))
                        .await
                        .map_err(|_| {
                            std::io::Error::new(
                                std::io::ErrorKind::TimedOut,
                                "connection timed out",
                            )
                        })??;
                stream.set_nodelay(true)?;
                let confirm_manager = manager.clone();
                let progress_manager = manager.clone();
                let sent = transfer::send_transfer_resumable(
                    stream,
                    manifest,
                    manager
                        .inner
                        .trust_path
                        .as_ref()
                        .map(|_| &manager.inner.signing_key),
                    move |_sas| async move {
                        confirm_manager.update(|s| {
                            if let Some(t) = s.snapshot.transfers.iter_mut().find(|t| t.id == id) {
                                t.status = "waitingForReceiver".into();
                            }
                        });
                        true
                    },
                    move |p| progress_manager.progress(id, p),
                    Some(transfer_id.as_str()),
                    // Remember the receiver's answer as soon as it arrives: a
                    // drop while streaming must still be resumable even though
                    // the call itself ends with an error.
                    |supported| peer_supports_resume = supported,
                )
                .await;
                peer_supports_resume |= sent?;
                Ok::<(), std::io::Error>(())
            };
            let result = tokio::select! {
                biased;
                _ = cancelled => Err(std::io::Error::new(std::io::ErrorKind::Interrupted, "cancelled")),
                r = work => r
            };
            match result {
                Ok(()) => manager.finish(id, Ok(None)),
                Err(error) => match (
                    peer_supports_resume && is_resumable(&error),
                    manifest_state.take(),
                ) {
                    (true, Some(manifest)) => {
                        let state = transfer::SendResumeState {
                            transfer_id,
                            manifest_hash: manifest.hash(),
                            peer_id: peer.id.clone(),
                            sender_id: manager.inner.identity.id.clone(),
                            manifest,
                        };
                        manager.mark_interrupted_outgoing(id, address, state);
                    }
                    _ => manager.finish(id, Err(error)),
                },
            }
            manager.complete_transfer_task(id, &cleanup_done);
        });
    }

    fn mark_interrupted_outgoing(
        &self,
        id: Uuid,
        address: SocketAddr,
        state: transfer::SendResumeState,
    ) {
        let transfer_id = state.transfer_id.clone();
        self.update(|s| {
            s.outgoing.remove(&id);
            s.cancels.remove(&id);
            s.confirms.remove(&id);
            s.approvals.remove(&id);
            s.outgoing_resumes.insert(
                transfer_id,
                OutgoingResumeRecord {
                    row_id: id,
                    address,
                    state,
                },
            );
            if let Some(t) = s.snapshot.transfers.iter_mut().find(|t| t.id == id) {
                t.status = "interrupted".into();
                t.sas = None;
                t.error = Some("connection lost".into());
                t.can_resume = true;
            }
        });
    }

    /// A dropped resume keeps its retained state; anything else fails the row.
    fn fail_connection(&self, row: Uuid, error: io::Error) {
        let message = error.to_string();
        let retained = self.update(|s| {
            let known = s.outgoing_resumes.values().any(|r| r.row_id == row)
                || s.incoming_resumes.values().any(|r| r.row_id == row);
            if known && is_resumable(&error) {
                if let Some(t) = s.snapshot.transfers.iter_mut().find(|t| t.id == row) {
                    t.status = "interrupted".into();
                    t.error = Some(message.clone());
                    t.can_resume = true;
                }
                true
            } else {
                false
            }
        });
        if !retained {
            self.finish(row, Err(error));
        }
    }

    /// Clears per-connection bookkeeping and returns the transfer row it served.
    fn release_connection(&self, id: Uuid) -> (Uuid, Option<Arc<PreparationDone>>) {
        self.update(|s| {
            s.incoming_ips.remove(&id);
            s.cancels.remove(&id);
            let row = s.resume_operation_rows.remove(&id).unwrap_or(id);
            (row, s.send_done.get(&row).cloned())
        })
    }

    fn finish_connection_task(&self, row: Uuid, done: Option<Arc<PreparationDone>>) {
        if let Some(done) = done {
            self.complete_transfer_task(row, &done);
        }
    }

    fn mark_interrupted_incoming(&self, row_id: Uuid, state: Box<transfer::ReceiveResumeState>) {
        let transfer_id = state.transfer_id.clone();
        let sender_id = state.sender_id.clone();
        let sender_name = state.sender_name.clone();
        let total_bytes = state.offer.total_bytes;
        let completed_bytes = state.completed_bytes;
        self.update(|s| {
            s.cancels.remove(&row_id);
            s.incoming_ips.remove(&row_id);
            s.outgoing.remove(&row_id);
            s.resume_operation_rows.remove(&row_id);
            s.incoming_names.insert(row_id, sender_name.clone());
            s.incoming_resumes
                .insert(transfer_id, IncomingResumeRecord { row_id, state });
            if let Some(t) = s.snapshot.transfers.iter_mut().find(|t| t.id == row_id) {
                t.status = "interrupted".into();
                t.sas = None;
                t.error = Some("connection lost".into());
                t.can_resume = true;
            } else {
                s.snapshot.transfers.push(LanTransferInfo {
                    id: row_id,
                    peer_id: sender_id,
                    direction: "incoming".into(),
                    status: "interrupted".into(),
                    sas: None,
                    bytes_transferred: completed_bytes,
                    total_bytes,
                    current_file: String::new(),
                    error: Some("connection lost".into()),
                    can_resume: true,
                    phase: None,
                });
            }
        });
    }
    /// Matches a resume request against locally kept state. Consumes the record:
    /// either the transfer completes or a fresh state is stored on failure.
    fn resolve_resume(
        &self,
        id: Uuid,
        request: wire::ResumeRequest,
    ) -> Option<transfer::ResumeMatch> {
        let manager = self.clone();
        let done = Arc::new(PreparationDone::new());
        let found = self.update(|s| -> Option<(Uuid, transfer::ResumeRole)> {
            if request.direction == "sender" {
                let record = s.incoming_resumes.get(&request.transfer_id).cloned()?;
                if record.state.manifest_hash != request.manifest_hash
                    || !same_identity(&record.state.sender_id, &request.sender_id)
                {
                    return None;
                }
                let row_id = record.row_id;
                if s.resume_gates.contains(&row_id)
                    || s.send_done.contains_key(&row_id)
                    || s.resume_operation_rows.values().any(|r| *r == row_id)
                {
                    return None;
                }
                s.resume_gates.insert(row_id);
                s.resume_operation_rows.insert(id, row_id);
                s.send_done.insert(row_id, Arc::clone(&done));
                s.incoming_names
                    .insert(row_id, record.state.sender_name.clone());
                if let Some(t) = s.snapshot.transfers.iter_mut().find(|t| t.id == row_id) {
                    t.status = "waitingForSender".into();
                    t.error = None;
                    t.can_resume = false;
                }
                Some((row_id, transfer::ResumeRole::Receive(record.state)))
            } else if request.direction == "receiver" {
                let record = s.outgoing_resumes.get(&request.transfer_id).cloned()?;
                if record.state.manifest_hash != request.manifest_hash
                    || !same_identity(&record.state.sender_id, &request.sender_id)
                {
                    return None;
                }
                let row_id = record.row_id;
                if s.resume_gates.contains(&row_id)
                    || s.send_done.contains_key(&row_id)
                    || s.resume_operation_rows.values().any(|r| *r == row_id)
                {
                    return None;
                }
                s.resume_gates.insert(row_id);
                s.resume_operation_rows.insert(id, row_id);
                s.send_done.insert(row_id, Arc::clone(&done));
                if let Some(t) = s.snapshot.transfers.iter_mut().find(|t| t.id == row_id) {
                    t.status = "waitingForReceiver".into();
                    t.error = None;
                    t.can_resume = false;
                }
                Some((row_id, transfer::ResumeRole::Send(record.state)))
            } else {
                None
            }
        })?;
        let (row_id, role) = found;
        let progress_manager = manager.clone();
        Some(transfer::ResumeMatch {
            role,
            progress: Box::new(move |p| progress_manager.progress(row_id, p)),
        })
    }

    /// Continues an interrupted transfer from the side that still has state.
    pub fn resume_transfer(&self, row_id: Uuid) -> Result<(), String> {
        let (cancel, cancelled) = oneshot::channel();
        let done = Arc::new(PreparationDone::new());
        let task_done = Arc::clone(&done);
        let cleanup_done = Arc::clone(&task_done);
        let plan = self.update(|s| -> Result<ResumePlan, String> {
            if s.stopped {
                return Err("local sharing is stopped".into());
            }
            if s.cancels.contains_key(&row_id)
                || s.resume_gates.contains(&row_id)
                || s.send_done.contains_key(&row_id)
            {
                return Err("transfer already running".into());
            }
            if let Some(key) = s
                .outgoing_resumes
                .iter()
                .find(|(_, r)| r.row_id == row_id)
                .map(|(key, _)| key.clone())
            {
                let record = s.outgoing_resumes.get(&key).ok_or("nothing to resume")?;
                let plan = ResumePlan::Send(record.address, Box::new(record.state.clone()));
                s.cancels.insert(row_id, cancel);
                s.send_done.insert(row_id, Arc::clone(&done));
                s.resume_gates.insert(row_id);
                if let Some(t) = s.snapshot.transfers.iter_mut().find(|t| t.id == row_id) {
                    t.status = "connecting".into();
                    t.error = None;
                    t.can_resume = false;
                }
                return Ok(plan);
            }
            if let Some(key) = s
                .incoming_resumes
                .iter()
                .find(|(_, r)| r.row_id == row_id)
                .map(|(key, _)| key.clone())
            {
                let record = s.incoming_resumes.get(&key).ok_or("nothing to resume")?;
                let state = record.state.clone();
                // The accepted connection's source port is ephemeral. Continue
                // against the sender's current mDNS listening endpoint and give
                // up when discovery cannot provide one.
                let address = s
                    .snapshot
                    .peers
                    .iter()
                    .find(|peer| same_identity(&peer.id, &state.sender_id))
                    .map(|peer| peer.address)
                    .filter(|address| self.same_subnet(address.ip()).unwrap_or(false))
                    .ok_or_else(|| "sender is not discoverable".to_owned())?;
                let plan = ResumePlan::Receive(address, state);
                s.cancels.insert(row_id, cancel);
                s.send_done.insert(row_id, Arc::clone(&done));
                s.resume_gates.insert(row_id);
                if let Some(t) = s.snapshot.transfers.iter_mut().find(|t| t.id == row_id) {
                    t.status = "connecting".into();
                    t.error = None;
                    t.can_resume = false;
                }
                return Ok(plan);
            }
            Err("nothing to resume".into())
        })?;
        let manager = self.clone();
        tokio::spawn(async move {
            let work = async {
                let (address, plan) = match plan {
                    ResumePlan::Send(address, state) => (address, ResumeKind::Send(*state)),
                    ResumePlan::Receive(address, state) => (address, ResumeKind::Receive(*state)),
                };
                let stream =
                    tokio::time::timeout(Duration::from_secs(20), TcpStream::connect(address))
                        .await
                        .map_err(|_| {
                            std::io::Error::new(
                                std::io::ErrorKind::TimedOut,
                                "connection timed out",
                            )
                        })??;
                stream.set_nodelay(true)?;
                match plan {
                    ResumeKind::Send(state) => {
                        let progress_manager = manager.clone();
                        transfer::resume_send(stream, state, move |p| {
                            progress_manager.progress(row_id, p)
                        })
                        .await?;
                        Ok(ResumeOutcome::Done(None))
                    }
                    ResumeKind::Receive(state) => {
                        let progress_manager = manager.clone();
                        let received = transfer::resume_receive(stream, state, move |p| {
                            progress_manager.progress(row_id, p)
                        })
                        .await?;
                        match received {
                            transfer::Received::Complete(path) => {
                                Ok(ResumeOutcome::Done(Some(path)))
                            }
                            transfer::Received::Interrupted(state) => {
                                manager.mark_interrupted_incoming(row_id, state);
                                Ok(ResumeOutcome::Interrupted)
                            }
                        }
                    }
                }
            };
            let result = tokio::select! { r = work => r, _ = cancelled => Err(std::io::Error::new(std::io::ErrorKind::Interrupted, "cancelled")) };
            match result {
                Ok(ResumeOutcome::Done(path)) => manager.finish(row_id, Ok(path)),
                Ok(ResumeOutcome::Interrupted) => {}
                Err(error) => manager.resume_failed(row_id, error),
            }
            manager.complete_transfer_task(row_id, &cleanup_done);
        });
        Ok(())
    }

    fn resume_failed(&self, row_id: Uuid, error: io::Error) {
        let message = error.to_string();
        let keep = is_resumable(&error);
        let retained = self.update(|s| {
            let known = s.outgoing_resumes.values().any(|r| r.row_id == row_id)
                || s.incoming_resumes.values().any(|r| r.row_id == row_id);
            if keep && known {
                s.cancels.remove(&row_id);
                if let Some(t) = s.snapshot.transfers.iter_mut().find(|t| t.id == row_id) {
                    t.status = "interrupted".into();
                    t.error = Some(message.clone());
                    t.can_resume = true;
                }
                true
            } else {
                false
            }
        });
        if !retained {
            self.finish(row_id, Err(error));
        }
    }

    /// Drops retained resume state and its staging directory.
    /// Drops retained resume state and its staging directory, unless a local or
    /// synthetic resume reader is active. In that case the reader is cancelled
    /// and owns cleanup through its normal terminal path.
    pub fn forget_resume(&self, row_id: Uuid) {
        self.cancel_or_forget(row_id, true);
    }

    fn take_row_cleanup(s: &mut State, row_id: Uuid) -> (Vec<tempfile::TempDir>, Vec<PathBuf>) {
        s.cancels.remove(&row_id);
        s.resume_gates.remove(&row_id);
        s.cancel_requested.remove(&row_id);
        s.resume_operation_rows
            .retain(|_, mapped| *mapped != row_id);
        s.outgoing_resumes
            .retain(|_, record| record.row_id != row_id);
        let dirs = s.owned_dirs.remove(&row_id).unwrap_or_default();
        let mut staging = Vec::new();
        if let Some(key) = s
            .incoming_resumes
            .iter()
            .find(|(_, record)| record.row_id == row_id)
            .map(|(key, _)| key.clone())
        {
            if let Some(record) = s.incoming_resumes.remove(&key) {
                staging.push(record.state.paths.0);
            }
        }
        if let Some(t) = s.snapshot.transfers.iter_mut().find(|t| t.id == row_id) {
            t.status = "cancelled".into();
            t.error = None;
            t.can_resume = false;
            t.phase = None;
        }
        (dirs, staging)
    }

    /// Commits the terminal outcome of a send/resume task. A pending Cancel or
    /// Forget is applied before the row gate is released; otherwise the row is
    /// simply exposed for a later resume.
    fn complete_transfer_task(&self, row_id: Uuid, done: &Arc<PreparationDone>) {
        self.complete_transfer_task_with(row_id, done, || {});
    }

    fn complete_transfer_task_with(
        &self,
        row_id: Uuid,
        done: &Arc<PreparationDone>,
        between: impl FnOnce(),
    ) {
        enum Phase {
            Released,
            Cleanup {
                dirs: Vec<tempfile::TempDir>,
                staging: Vec<PathBuf>,
            },
        }
        let phase = self.update(|s| {
            let owns_row = s
                .send_done
                .get(&row_id)
                .is_some_and(|current| Arc::ptr_eq(current, done));
            if !owns_row {
                return Phase::Released;
            }
            let interrupted = s
                .snapshot
                .transfers
                .iter()
                .any(|transfer| transfer.id == row_id && transfer.status == "interrupted");
            let cleanup = interrupted && s.cancel_requested.remove(&row_id);
            if !cleanup {
                s.cancel_requested.remove(&row_id);
                s.send_done.remove(&row_id);
                s.resume_gates.remove(&row_id);
                return Phase::Released;
            }
            let dirs = s.owned_dirs.remove(&row_id).unwrap_or_default();
            let mut staging = Vec::new();
            if let Some(key) = s
                .incoming_resumes
                .iter()
                .find(|(_, record)| record.row_id == row_id)
                .map(|(key, _)| key.clone())
            {
                if let Some(record) = s.incoming_resumes.remove(&key) {
                    staging.push(record.state.paths.0);
                }
            }
            s.cancels.remove(&row_id);
            s.resume_operation_rows
                .retain(|_, mapped| *mapped != row_id);
            s.outgoing_resumes
                .retain(|_, record| record.row_id != row_id);
            Phase::Cleanup { dirs, staging }
        });
        between();
        match phase {
            Phase::Released => {}
            Phase::Cleanup { dirs, staging } => {
                drop(dirs);
                for path in staging {
                    let _ = std::fs::remove_dir_all(path);
                }
                self.update(|s| {
                    if s.send_done
                        .get(&row_id)
                        .is_some_and(|current| Arc::ptr_eq(current, done))
                    {
                        s.send_done.remove(&row_id);
                        s.resume_gates.remove(&row_id);
                    }
                    s.cancel_requested.remove(&row_id);
                    if let Some(t) = s.snapshot.transfers.iter_mut().find(|t| t.id == row_id) {
                        t.status = "cancelled".into();
                        t.error = None;
                        t.can_resume = false;
                        t.phase = None;
                    }
                });
            }
        }
        done.signal();
    }

    fn cancel_or_forget(&self, row_id: Uuid, forget: bool) {
        enum Outcome {
            None,
            Active(Vec<oneshot::Sender<()>>),
            Cleanup {
                dirs: Vec<tempfile::TempDir>,
                staging: Vec<PathBuf>,
            },
        }
        let outcome = self.update(|s| {
            if let Some(record) = s.preparations.get(&row_id) {
                record.cancel.store(true, AtomicOrdering::SeqCst);
                return Outcome::None;
            }
            let active = s.send_done.contains_key(&row_id)
                || s.resume_gates.contains(&row_id)
                || s.cancels.contains_key(&row_id)
                || s.resume_operation_rows
                    .values()
                    .any(|mapped| *mapped == row_id);
            if active {
                let terminal = s
                    .snapshot
                    .transfers
                    .iter()
                    .find(|transfer| transfer.id == row_id)
                    .is_some_and(|transfer| {
                        matches!(
                            transfer.status.as_str(),
                            "completed" | "failed" | "declined" | "cancelled"
                        )
                    });
                if !terminal {
                    s.cancel_requested.insert(row_id);
                }
                let mut targets = Vec::new();
                if let Some(tx) = s.cancels.remove(&row_id) {
                    targets.push(tx);
                }
                let operations: Vec<Uuid> = s
                    .resume_operation_rows
                    .iter()
                    .filter(|(_, mapped)| **mapped == row_id)
                    .map(|(operation, _)| *operation)
                    .collect();
                for operation in operations {
                    if let Some(tx) = s.cancels.remove(&operation) {
                        targets.push(tx);
                    }
                }
                return Outcome::Active(targets);
            }
            let interrupted = s
                .snapshot
                .transfers
                .iter()
                .any(|transfer| transfer.id == row_id && transfer.status == "interrupted");
            if !forget && !interrupted {
                return Outcome::None;
            }
            let (dirs, staging) = Self::take_row_cleanup(s, row_id);
            Outcome::Cleanup { dirs, staging }
        });
        match outcome {
            Outcome::None => {}
            Outcome::Active(targets) => {
                for tx in targets {
                    let _ = tx.send(());
                }
            }
            Outcome::Cleanup { dirs, staging } => {
                drop(dirs);
                for path in staging {
                    let _ = std::fs::remove_dir_all(path);
                }
            }
        }
    }
    fn progress(&self, id: Uuid, p: transfer::Progress) {
        self.update(|s| {
            if let Some(t) = s.snapshot.transfers.iter_mut().find(|t| t.id == id) {
                t.status = "transferring".into();
                t.bytes_transferred = p.bytes_transferred;
                t.total_bytes = p.total_bytes;
                t.current_file = p.current_file;
            }
        });
    }
    fn finish(&self, id: Uuid, result: io::Result<Option<PathBuf>>) {
        self.update(|s| {
            let peer_name = s.incoming_names.remove(&id);
            if let (Ok(Some(path)), Some(peer_name)) = (&result, peer_name) {
                s.snapshot.last_received = Some(LanReceivedInfo {
                    id,
                    peer_name,
                    path: path.clone(),
                });
            }
            s.incoming_ips.remove(&id);
            s.outgoing.remove(&id);
            s.cancels.remove(&id);
            s.confirms.remove(&id);
            s.approvals.remove(&id);
            s.resume_operation_rows.remove(&id);
            s.resume_gates.remove(&id);
            s.outgoing_resumes.retain(|_, r| r.row_id != id);
            s.preparations.remove(&id);
            let owned = s.owned_dirs.remove(&id).unwrap_or_default();
            if let Some(key) = s
                .incoming_resumes
                .iter()
                .find(|(_, r)| r.row_id == id)
                .map(|(key, _)| key.clone())
            {
                if let Some(record) = s.incoming_resumes.remove(&key) {
                    let _ = std::fs::remove_dir_all(&record.state.paths.0);
                }
            }
            s.snapshot.incoming.retain(|r| r.id != id);
            if let Some(t) = s.snapshot.transfers.iter_mut().find(|t| t.id == id) {
                t.sas = None;
                t.can_resume = false;
                t.phase = None;
                match result {
                    Ok(_) => t.status = "completed".into(),
                    Err(e) => {
                        t.status = if e.kind() == std::io::ErrorKind::Interrupted {
                            "cancelled"
                        } else {
                            "failed"
                        }
                        .into();
                        t.error = Some(e.to_string());
                    }
                }
            }
            drop(owned);
        });
    }
    pub fn confirm_outgoing(&self, id: Uuid, code: &str) -> Result<(), String> {
        self.update(|s| {
            let (expected, _) = s
                .confirms
                .get(&id)
                .ok_or_else(|| "no pending confirmation".to_owned())?;
            let code = code.trim();
            if code.len() != 6 || !code.bytes().all(|b| b.is_ascii_digit()) || code != expected {
                return Err("incorrect confirmation code".into());
            }
            let (_, tx) = s.confirms.remove(&id).unwrap();
            tx.send(true).map_err(|_| "transfer ended".to_owned())?;
            if let Some(t) = s.snapshot.transfers.iter_mut().find(|t| t.id == id) {
                t.sas = None;
                t.status = "waitingForReceiver".into();
            }
            Ok(())
        })
    }
    pub fn cancel_transfer(&self, id: Uuid) {
        self.cancel_or_forget(id, false);
    }
    pub fn dismiss_last_received(&self, id: Uuid) {
        self.update(|s| {
            if s.snapshot
                .last_received
                .as_ref()
                .is_some_and(|entry| entry.id == id)
            {
                s.snapshot.last_received = None;
            }
        });
    }

    pub fn forget_trusted_senders(&self) -> Result<(), String> {
        self.update(|s| {
            self.save_trust(&HashMap::new())?;
            s.trusted_senders.clear();
            s.snapshot.has_trusted_senders = false;
            Ok(())
        })
    }

    fn save_trust(&self, senders: &HashMap<String, PathBuf>) -> Result<(), String> {
        let path = self
            .inner
            .trust_path
            .as_ref()
            .ok_or_else(|| "trusted device storage unavailable".to_owned())?;
        crate::stores::save_json(
            path,
            &TrustStore {
                key_seed: self.inner.key_seed,
                senders: senders.clone(),
            },
        )
        .map_err(|e| e.to_string())
    }

    pub fn accept_incoming(
        &self,
        id: Uuid,
        dest_dir: PathBuf,
        remember: bool,
    ) -> Result<(), String> {
        self.update(|s| {
            if remember {
                let key = s
                    .snapshot
                    .incoming
                    .iter()
                    .find(|request| request.id == id)
                    .and_then(|request| request.offer.device_key.as_ref())
                    .ok_or_else(|| "sender cannot be remembered".to_owned())?;
                if s.approvals.get(&id).is_none_or(oneshot::Sender::is_closed) {
                    return Err("request expired".into());
                }
                let mut senders = s.trusted_senders.clone();
                senders.insert(key.clone(), dest_dir.clone());
                self.save_trust(&senders)?;
                s.trusted_senders = senders;
                s.snapshot.has_trusted_senders = true;
            }
            let tx = s
                .approvals
                .remove(&id)
                .ok_or_else(|| "no pending request".to_owned())?;
            tx.send(Some(dest_dir))
                .map_err(|_| "request expired".to_owned())?;
            s.snapshot.incoming.retain(|r| r.id != id);
            if let Some(t) = s.snapshot.transfers.iter_mut().find(|t| t.id == id) {
                t.status = "waitingForSender".into();
            }
            Ok(())
        })
    }
    /// Feed an approved QR phone session into the same request and transfer UI as desktop LAN.
    pub fn request_mobile_upload(
        &self,
        id: Uuid,
        peer_name: String,
        name: String,
        size: u64,
        auto_destination: Option<PathBuf>,
    ) -> Result<(oneshot::Receiver<Option<PathBuf>>, oneshot::Receiver<()>), String> {
        let (approve, approval) = oneshot::channel();
        let (cancel, cancellation) = oneshot::channel();
        self.update(|state| {
            if state.stopped || state.snapshot.incoming.len() >= 4 {
                return Err("incoming transfer limit reached".into());
            }
            state.incoming_names.insert(id, peer_name.clone());
            let automatic = auto_destination.is_some();
            if automatic {
                let _ = approve.send(auto_destination);
            } else {
                state.snapshot.incoming.push(LanIncomingRequestInfo {
                    id,
                    offer: Offer {
                        sender_id: "mobile".into(),
                        sender_name: peer_name,
                        os: "mobile".into(),
                        share_name: name.clone(),
                        file_count: 1,
                        total_bytes: size,
                        preview: vec![name.clone()],
                        is_multi_file: false,
                        directory_count: 0,
                        transfer_id: None,
                        supports_resume: None,
                        device_key: None,
                        device_proof: None,
                    },
                    sas: String::new(),
                    can_remember: true,
                });
                state.approvals.insert(id, approve);
            }
            state.snapshot.transfers.push(LanTransferInfo {
                id,
                peer_id: "mobile".into(),
                direction: "incoming".into(),
                status: if automatic {
                    "waitingForSender"
                } else {
                    "awaitingApproval"
                }
                .into(),
                sas: None,
                bytes_transferred: 0,
                total_bytes: size,
                current_file: name,
                error: None,
                can_resume: false,
                phase: None,
            });
            state.cancels.insert(id, cancel);
            Ok((approval, cancellation))
        })
    }
    pub fn received_file_progress(&self, id: Uuid, bytes: u64, size: u64, name: &str) {
        self.progress(
            id,
            transfer::Progress {
                bytes_transferred: bytes,
                total_bytes: size,
                current_file: name.to_owned(),
            },
        );
    }
    pub fn finish_received_file(&self, id: Uuid, result: io::Result<PathBuf>) {
        self.finish(id, result.map(Some));
    }
    pub(super) fn begin_ftp_upload(
        &self,
        id: Uuid,
        name: &str,
    ) -> io::Result<oneshot::Receiver<()>> {
        let (cancel, cancellation) = oneshot::channel();
        self.update(|state| {
            if state.stopped {
                return Err(io::Error::new(
                    std::io::ErrorKind::Interrupted,
                    "DownDone closed",
                ));
            }
            let transfers = &mut state.snapshot.transfers;
            let terminal_ftp = |transfer: &LanTransferInfo| {
                transfer.peer_id == "ftp"
                    && matches!(
                        transfer.status.as_str(),
                        "completed" | "cancelled" | "failed"
                    )
            };
            if transfers
                .iter()
                .filter(|transfer| terminal_ftp(transfer))
                .count()
                >= 48
            {
                if let Some(oldest) = transfers.iter().position(terminal_ftp) {
                    transfers.remove(oldest);
                }
            }
            state.incoming_names.insert(id, "FTP".into());
            state.snapshot.transfers.push(LanTransferInfo {
                id,
                peer_id: "ftp".into(),
                direction: "incoming".into(),
                status: "transferring".into(),
                sas: None,
                bytes_transferred: 0,
                total_bytes: 0,
                current_file: name.into(),
                error: None,
                can_resume: false,
                phase: None,
            });
            state.cancels.insert(id, cancel);
            Ok(cancellation)
        })
    }
    pub fn decline_incoming(&self, id: Uuid) {
        self.update(|s| {
            if let Some(tx) = s.approvals.remove(&id) {
                let _ = tx.send(None);
            }
            s.snapshot.incoming.retain(|r| r.id != id);
        });
    }
    /// Signals shutdown without waiting. Async callers that own cleanup must use
    /// [`LanShareManager::shutdown_and_wait`] before process exit.
    pub fn shutdown(&self) {
        self.begin_shutdown();
    }

    /// Signals every task, then waits until ZIP workers and resume readers have
    /// closed their handles. Owned temporary directories are removed only after
    /// that wait completes.
    pub async fn shutdown_and_wait(&self) {
        let pending = self.begin_shutdown();
        for done in pending {
            done.wait().await;
        }
        let owned: Vec<tempfile::TempDir> =
            self.update(|s| s.owned_dirs.drain().flat_map(|(_, dirs)| dirs).collect());
        drop(owned);
    }

    fn begin_shutdown(&self) -> Vec<Arc<PreparationDone>> {
        let (listener, browser, service_name, was_browsing, note_tasks, pending) =
            self.update(|s| {
                s.stopped = true;
                let pending: Vec<Arc<PreparationDone>> = s
                    .preparations
                    .values()
                    .map(|record| {
                        record.cancel.store(true, AtomicOrdering::SeqCst);
                        Arc::clone(&record.done)
                    })
                    .chain(s.send_done.values().cloned())
                    .collect();
                let was_browsing = s.snapshot.browsing_enabled;
                s.snapshot.receiving_enabled = false;
                s.snapshot.browsing_enabled = false;
                s.snapshot.peers.clear();
                s.snapshot.incoming.clear();
                s.peer_names.clear();
                s.last_synced_notes_key.clear();
                s.listen_port = None;
                for (_, tx) in s.approvals.drain() {
                    let _ = tx.send(None);
                }
                for (_, (_, tx)) in s.confirms.drain() {
                    let _ = tx.send(false);
                }
                for (_, tx) in s.cancels.drain() {
                    let _ = tx.send(());
                }
                for (_, record) in s.incoming_resumes.drain() {
                    let _ = std::fs::remove_dir_all(&record.state.paths.0);
                }
                s.outgoing_resumes.clear();
                let note_tasks: Vec<_> = s.notes_sync_tasks.drain().map(|(_, h)| h).collect();
                (
                    s.listener.take(),
                    s.browser.take(),
                    s.service_name.take(),
                    was_browsing,
                    note_tasks,
                    pending,
                )
            });
        for task in note_tasks {
            task.abort();
        }
        if let Some(task) = listener {
            task.abort();
        }
        if let Some(task) = browser {
            task.abort();
        }
        if let Some(daemon) = &self.inner.daemon {
            if let Some(name) = service_name {
                let _ = daemon.unregister(&name);
            }
            if was_browsing {
                let _ = daemon.stop_browse(SERVICE);
            }
            let _ = daemon.shutdown();
        }
        pending
    }
}
fn best_address(
    addresses: &std::collections::HashSet<IpAddr>,
    port: u16,
) -> Result<SocketAddr, &'static str> {
    if addresses.is_empty() {
        return Err("empty");
    }
    let mut reason = "subnet";
    let interfaces = if_addrs::get_if_addrs().map_err(|_| "interfaces")?;
    addresses
        .iter()
        .filter(|ip| match network::same_subnet(**ip) {
            Ok(true) => {
                reason = "scope";
                true
            }
            Ok(false) => false,
            Err(_) => {
                reason = "interfaces";
                false
            }
        })
        .flat_map(|ip| {
            interfaces.iter().filter_map(move |interface| {
                let address = match (ip, &interface.addr) {
                    (IpAddr::V4(peer), if_addrs::IfAddr::V4(local))
                        if u32::from(*peer) & u32::from(local.netmask)
                            == u32::from(local.ip) & u32::from(local.netmask) =>
                    {
                        SocketAddr::new(*ip, port)
                    }
                    (IpAddr::V6(peer), if_addrs::IfAddr::V6(local))
                        if u128::from(*peer) & u128::from(local.netmask)
                            == u128::from(local.ip) & u128::from(local.netmask) =>
                    {
                        let link_local = peer.segments()[0] & 0xffc0 == 0xfe80;
                        let scope = if link_local { interface.index? } else { 0 };
                        SocketAddr::V6(std::net::SocketAddrV6::new(*peer, port, 0, scope))
                    }
                    _ => return None,
                };
                Some((
                    network::interface_priority(&interface.name),
                    address.is_ipv4(),
                    address,
                ))
            })
        })
        .max()
        .map(|(_, _, addr)| addr)
        .ok_or(reason)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn empty_discovery_has_a_distinct_reason() {
        assert_eq!(best_address(&Default::default(), 1234), Err("empty"));
    }

    #[test]
    fn diagnostics_keep_latest_events() {
        let mut events = Vec::new();
        for i in 0..45 {
            record_event(&mut events, &format!("event {i}"));
        }
        assert_eq!(events.len(), 40);
        assert!(events[0].ends_with("Z event 5"));
        assert!(events[39].ends_with("Z event 44"));
    }
    use crate::lan::{
        crypto::{handshake, Channel, Role},
        staging::Staging,
        transfer::{
            self, build_manifest, ReceiveResumeState, ResumeMatch, ResumeRole, SendResumeState,
        },
        wire::{FileComplete, Message, ResumeRequest},
    };
    use sha2::{Digest, Sha256};
    use tokio::io::{AsyncRead, AsyncWrite};

    fn test_manager() -> LanShareManager {
        let manager =
            LanShareManager::with_storage(LanIdentity::new(Uuid::new_v4(), "Test PC"), None)
                .unwrap();
        manager
            .inner
            .allow_loopback
            .store(true, std::sync::atomic::Ordering::Relaxed);
        manager.set_zip_preparation_allowed(true);
        manager
    }

    async fn lan_listener() -> (TcpListener, SocketAddr) {
        let listener = TcpListener::bind(SocketAddr::from(([127, 0, 0, 1], 0)))
            .await
            .expect("loopback listener bind");
        let address = listener.local_addr().unwrap();
        (listener, address)
    }

    fn accept_connections(manager: LanShareManager, listener: TcpListener) -> JoinHandle<()> {
        tokio::spawn(async move {
            while let Ok((stream, address)) = listener.accept().await {
                manager.incoming_connection(stream, address);
            }
        })
    }

    fn transfer_row(manager: &LanShareManager, row: Uuid) -> Option<LanTransferInfo> {
        manager
            .snapshot()
            .transfers
            .into_iter()
            .find(|transfer| transfer.id == row)
    }

    async fn wait_for(mut condition: impl FnMut() -> bool, what: &str) {
        for _ in 0..2_500 {
            if condition() {
                return;
            }
            tokio::time::sleep(Duration::from_millis(2)).await;
        }
        panic!("timed out waiting for {what}");
    }

    async fn send_message<S: AsyncWrite + Unpin>(
        stream: &mut S,
        channel: &mut Channel,
        message: Message,
    ) -> io::Result<()> {
        wire::write_frame(stream, channel.encrypt(&message.encode()?)?).await
    }

    async fn recv_message<S: AsyncRead + Unpin>(
        stream: &mut S,
        channel: &mut Channel,
    ) -> io::Result<Message> {
        Message::decode(&channel.decrypt(&wire::read_frame(stream).await?)?)
    }

    fn discovered_peer(id: &str, address: SocketAddr) -> LanPeerInfo {
        LanPeerInfo {
            id: id.to_owned(),
            name: "Peer".into(),
            os: "windows".into(),
            address,
            supports_notes: false,
            notes_revision: None,
        }
    }

    fn receive_resume_fixture(
        destination: &Path,
        sender_id: &str,
        transfer_id: &str,
    ) -> Box<ReceiveResumeState> {
        let source = tempfile::tempdir().unwrap();
        let folder = source.path().join("shared");
        std::fs::create_dir(&folder).unwrap();
        let first = vec![0x11; 1024];
        let second = vec![0x22; 2048];
        std::fs::write(folder.join("a.bin"), &first).unwrap();
        std::fs::write(folder.join("b.bin"), &second).unwrap();
        let manifest = build_manifest(
            std::slice::from_ref(&folder),
            sender_id.into(),
            "Sender".into(),
        )
        .unwrap();
        let staging = Staging::new(destination).unwrap();
        {
            use std::io::Write;
            let mut file = staging.create_file(&manifest.files[0].rel_path).unwrap();
            file.write_all(&first).unwrap();
            file.sync_all().unwrap();
        }
        Box::new(ReceiveResumeState {
            transfer_id: transfer_id.into(),
            manifest_hash: manifest.hash(),
            sender_id: sender_id.into(),
            sender_name: "Sender".into(),
            offer: manifest.offer.clone(),
            directories: manifest.directories.clone(),
            files: manifest.files.clone(),
            paths: staging.into_paths(),
            completed_count: 1,
            completed_bytes: first.len() as u64,
        })
    }

    #[test]
    fn rate_limit_expires_and_caps_keys() {
        let mut m = HashMap::new();
        let now = Instant::now();
        for _ in 0..3 {
            assert!(attempt(&mut m, 1, now));
        }
        assert!(!attempt(&mut m, 1, now));
        assert!(attempt(&mut m, 1, now + WINDOW));
        let mut m = HashMap::new();
        for i in 0..128 {
            assert!(attempt(&mut m, i, now));
        }
        assert!(!attempt(&mut m, 128, now));
    }
    #[test]
    fn snapshot_and_identity() {
        let identity = LanIdentity::new(Uuid::new_v4(), "  host\u{202e}name  ");
        let snapshot = initial_snapshot(&identity);
        assert_eq!(snapshot.device_name, "hostname");
        assert!(!snapshot.receiving_enabled && !snapshot.browsing_enabled);
        assert!(snapshot.peers.is_empty());
        let (tx, mut rx) = watch::channel(snapshot.clone());
        let mut updated = snapshot;
        updated.discovery_error = Some("test".into());
        tx.send_replace(updated);
        assert!(rx.has_changed().unwrap());
        assert_eq!(
            rx.borrow_and_update().discovery_error.as_deref(),
            Some("test")
        );
    }
    #[test]
    fn set_device_name_and_shutdown() {
        let manager = LanShareManager::new(LanIdentity::new(Uuid::new_v4(), "Initial PC")).unwrap();
        let mut rx = manager.subscribe();
        assert_eq!(manager.snapshot().device_name, "Initial PC");
        manager.set_device_name("  New\u{202e} Laptop  ".into());
        assert_eq!(manager.snapshot().device_name, "New Laptop");
        assert!(rx.has_changed().unwrap());
        assert_eq!(rx.borrow_and_update().device_name, "New Laptop");
        manager.set_device_name("   ".into());
        assert_eq!(manager.snapshot().device_name, "DownDone");
        manager.shutdown();
        assert!(manager.inner.state.lock().unwrap().stopped);
        assert!(!manager.snapshot().receiving_enabled);
        assert!(!manager.snapshot().browsing_enabled);
    }

    #[tokio::test]
    async fn outgoing_drop_after_accept_resume_retains_sender_state() {
        let (listener, address) = lan_listener().await;
        let manager = test_manager();
        let peer_id = Uuid::new_v4().to_string();
        manager.update(|s| {
            s.snapshot.peers.push(discovered_peer(&peer_id, address));
        });
        let source = tempfile::tempdir().unwrap();
        let file = source.path().join("payload.bin");
        std::fs::write(&file, vec![0x41; 512 * 1024]).unwrap();
        let observed = Arc::new(Mutex::new(None::<String>));
        let observed_by_server = Arc::clone(&observed);
        let server = tokio::spawn(async move {
            let (mut stream, _) = listener.accept().await.unwrap();
            let mut channel = handshake(&mut stream, Role::Receiver).await.unwrap();
            let offer = loop {
                match recv_message(&mut stream, &mut channel).await.unwrap() {
                    Message::Offer(offer) => break offer,
                    message => panic!("unexpected pre-offer message: {message:?}"),
                }
            };
            assert_eq!(offer.supports_resume, Some(true));
            *observed_by_server.lock().unwrap() = offer.transfer_id.clone();
            loop {
                match recv_message(&mut stream, &mut channel).await.unwrap() {
                    Message::Ready => break,
                    message => panic!("unexpected pre-ready message: {message:?}"),
                }
            }
            send_message(&mut stream, &mut channel, Message::AcceptResume)
                .await
                .unwrap();
            // Receive one manifest frame, then drop the connection mid-transfer.
            let _ = recv_message(&mut stream, &mut channel).await;
        });
        let row = manager.send_paths(&peer_id, vec![file]).await.unwrap();
        wait_for(
            || transfer_row(&manager, row).is_some_and(|t| t.status == "interrupted"),
            "interrupted sender row",
        )
        .await;
        let transfer_id = {
            let state = manager.inner.state.lock().unwrap();
            assert_eq!(state.outgoing_resumes.len(), 1);
            let (key, record) = state.outgoing_resumes.iter().next().unwrap();
            assert_eq!(record.row_id, row);
            assert_eq!(&record.state.transfer_id, key);
            assert!(state.cancels.is_empty());
            key.clone()
        };
        assert_eq!(transfer_id, row.to_string());
        assert_eq!(
            observed.lock().unwrap().as_deref(),
            Some(transfer_id.as_str())
        );
        let info = transfer_row(&manager, row).unwrap();
        assert_eq!(info.status, "interrupted");
        assert!(info.can_resume);
        server.await.unwrap();
    }

    #[tokio::test]
    async fn receiver_resume_uses_discovery_and_survives_repeated_interruption() {
        let (receiver_listener, receiver_address) = lan_listener().await;
        let manager = test_manager();
        manager.update(|s| s.snapshot.receiving_enabled = true);
        let accept_task = accept_connections(manager.clone(), receiver_listener);
        let sender_id = Uuid::new_v4().to_string();
        let transfer_id = Uuid::new_v4().to_string();
        let source = tempfile::tempdir().unwrap();
        let folder = source.path().join("shared");
        std::fs::create_dir(&folder).unwrap();
        let first_data = vec![0x11; 2_048];
        let second_data = vec![0x22; 4 * 1024 * 1024];
        std::fs::write(folder.join("a.bin"), &first_data).unwrap();
        std::fs::write(folder.join("b.bin"), &second_data).unwrap();
        let manifest = build_manifest(
            std::slice::from_ref(&folder),
            sender_id.clone(),
            "Sender".into(),
        )
        .unwrap();
        assert_eq!(manifest.files.len(), 2);
        let first_entry = manifest.files[0].clone();
        let first_digest: [u8; 32] = {
            let mut hasher = Sha256::new();
            hasher.update(&first_data);
            hasher.finalize().into()
        };
        let first_hex = first_digest
            .iter()
            .map(|byte| format!("{byte:02x}"))
            .collect::<String>();
        let destination = tempfile::tempdir().unwrap();
        let initial_offer = {
            let mut offer = manifest.offer.clone();
            offer.transfer_id = Some(transfer_id.clone());
            offer.supports_resume = Some(true);
            offer
        };
        let initial_manifest = manifest.clone();
        let offered_first_data = first_data.clone();
        let sender = tokio::spawn(async move {
            let mut stream = TcpStream::connect(receiver_address).await.unwrap();
            let mut channel = handshake(&mut stream, Role::Sender).await.unwrap();
            send_message(&mut stream, &mut channel, Message::Offer(initial_offer))
                .await
                .unwrap();
            send_message(&mut stream, &mut channel, Message::Ready)
                .await
                .unwrap();
            match recv_message(&mut stream, &mut channel).await.unwrap() {
                Message::AcceptResume => {}
                message => panic!("unexpected transfer answer: {message:?}"),
            }
            for directories in initial_manifest.directories.chunks(128) {
                if !directories.is_empty() {
                    send_message(
                        &mut stream,
                        &mut channel,
                        Message::DirectoryBatch(directories.to_vec()),
                    )
                    .await
                    .unwrap();
                }
            }
            for files in initial_manifest.files.chunks(128) {
                send_message(
                    &mut stream,
                    &mut channel,
                    Message::ManifestBatch(files.to_vec()),
                )
                .await
                .unwrap();
            }
            send_message(
                &mut stream,
                &mut channel,
                Message::Chunk {
                    file_id: first_entry.id,
                    offset: 0,
                    bytes: offered_first_data.clone(),
                },
            )
            .await
            .unwrap();
            send_message(
                &mut stream,
                &mut channel,
                Message::FileComplete(FileComplete {
                    file_id: first_entry.id,
                    total_bytes: first_entry.size,
                    sha256: first_hex,
                }),
            )
            .await
            .unwrap();
            match recv_message(&mut stream, &mut channel).await.unwrap() {
                Message::FileVerified { file_id, sha256 } => {
                    assert_eq!(file_id, first_entry.id);
                    assert_eq!(sha256, first_digest);
                }
                message => panic!("unexpected file answer: {message:?}"),
            }
            // Dropping the stream leaves the second file unfinished.
        });

        let mut request_row = None;
        wait_for(
            || {
                if let Some(request) = manager
                    .snapshot()
                    .incoming
                    .iter()
                    .find(|request| request.offer.sender_id == sender_id)
                {
                    request_row = Some(request.id);
                    true
                } else {
                    false
                }
            },
            "incoming resumable offer",
        )
        .await;
        let row = request_row.unwrap();
        manager
            .accept_incoming(row, destination.path().to_path_buf(), false)
            .unwrap();
        wait_for(
            || transfer_row(&manager, row).is_some_and(|t| t.status == "interrupted"),
            "first interruption",
        )
        .await;
        sender.await.unwrap();
        let (staging_root, staging_files) = {
            let state = manager.inner.state.lock().unwrap();
            assert_eq!(state.incoming_resumes.len(), 1);
            let record = state.incoming_resumes.values().next().unwrap();
            assert_eq!(record.row_id, row);
            assert_eq!(record.state.sender_id, sender_id);
            assert_eq!(record.state.completed_count, 1);
            assert_eq!(record.state.completed_bytes, first_entry.size);
            assert!(record.state.paths.0.is_dir());
            (
                record.state.paths.0.clone(),
                record.state.paths.1.join(&first_entry.rel_path),
            )
        };
        assert_eq!(std::fs::read(staging_files).unwrap(), first_data);

        // Without discovery the receiver must refuse to resume rather than dial
        // the interrupted connection's ephemeral source port.
        let error = manager.resume_transfer(row).unwrap_err();
        assert!(error.contains("discover"), "unexpected error: {error}");
        {
            let state = manager.inner.state.lock().unwrap();
            assert_eq!(state.incoming_resumes.len(), 1);
            assert!(state.cancels.is_empty());
        }
        assert!(transfer_row(&manager, row).is_some_and(|t| t.status == "interrupted"));

        // The first Continue targets the listening endpoint from discovery,
        // not the dead ephemeral source port of the interrupted connection.
        // The UUID case must not matter when matching the sender identity.
        let (first_listener, first_address) = lan_listener().await;
        manager.update(|s| {
            s.snapshot
                .peers
                .retain(|peer| !same_identity(&peer.id, &sender_id));
            s.snapshot
                .peers
                .push(discovered_peer(&sender_id.to_uppercase(), first_address));
        });
        let first_manifest = manifest.clone();
        let first_transfer = transfer_id.clone();
        let first_sender_id = sender_id.clone();
        let receiver_id = manager.inner.identity.id.clone();
        let first_server = tokio::spawn(async move {
            let (stream, _) = first_listener.accept().await.unwrap();
            transfer::receive_incoming(
                stream,
                |_, _| async { None },
                |_| {},
                |_| unreachable!(),
                move |request| {
                    assert_eq!(request.direction, "receiver");
                    Some(ResumeMatch {
                        role: ResumeRole::Send(SendResumeState {
                            transfer_id: first_transfer,
                            manifest_hash: first_manifest.hash(),
                            peer_id: receiver_id,
                            sender_id: first_sender_id,
                            manifest: first_manifest,
                        }),
                        progress: Box::new(|_| {}),
                    })
                },
            )
            .await
        });
        manager.resume_transfer(row).unwrap();
        wait_for(
            || transfer_row(&manager, row).is_some_and(|t| t.status == "transferring"),
            "first resume streaming",
        )
        .await;
        first_server.abort();
        let _ = first_server.await;

        wait_for(
            || transfer_row(&manager, row).is_some_and(|t| t.status == "interrupted"),
            "second interruption",
        )
        .await;
        {
            let state = manager.inner.state.lock().unwrap();
            let record = state
                .incoming_resumes
                .values()
                .next()
                .expect("state retained after repeated drop");
            assert_eq!(record.row_id, row);
            assert_eq!(record.state.completed_count, 1);
            assert_eq!(record.state.completed_bytes, first_entry.size);
            assert!(record.state.paths.0.is_dir());
        }

        // The endpoint moved between attempts; the next Continue resolves it again.
        let (second_listener, second_address) = lan_listener().await;
        manager.update(|s| {
            s.snapshot
                .peers
                .retain(|peer| !same_identity(&peer.id, &sender_id));
            s.snapshot
                .peers
                .push(discovered_peer(&sender_id, second_address));
        });
        let second_manifest = manifest.clone();
        let second_transfer = transfer_id.clone();
        let second_sender_id = sender_id.clone();
        let second_receiver_id = manager.inner.identity.id.clone();
        let second_server = tokio::spawn(async move {
            let (stream, _) = second_listener.accept().await.unwrap();
            transfer::receive_incoming(
                stream,
                |_, _| async { None },
                |_| {},
                |_| unreachable!(),
                move |request| {
                    assert_eq!(request.direction, "receiver");
                    Some(ResumeMatch {
                        role: ResumeRole::Send(SendResumeState {
                            transfer_id: second_transfer,
                            manifest_hash: second_manifest.hash(),
                            peer_id: second_receiver_id,
                            sender_id: second_sender_id,
                            manifest: second_manifest,
                        }),
                        progress: Box::new(|_| {}),
                    })
                },
            )
            .await
        });
        manager.resume_transfer(row).unwrap();
        wait_for(
            || transfer_row(&manager, row).is_some_and(|t| t.status == "completed"),
            "resumed completion",
        )
        .await;
        second_server.await.unwrap().unwrap();

        assert_eq!(
            std::fs::read(destination.path().join("shared/a.bin")).unwrap(),
            first_data
        );
        assert_eq!(
            std::fs::read(destination.path().join("shared/b.bin")).unwrap(),
            second_data
        );
        assert!(!staging_root.exists());
        assert!(manager
            .inner
            .state
            .lock()
            .unwrap()
            .incoming_resumes
            .is_empty());
        accept_task.abort();
    }

    #[tokio::test]
    async fn cancelling_remote_receive_resume_cleans_staging() {
        let (listener, address) = lan_listener().await;
        let manager = test_manager();
        let sender_id = Uuid::new_v4().to_string();
        let transfer_id = Uuid::new_v4().to_string();
        let destination = tempfile::tempdir().unwrap();
        let state = receive_resume_fixture(destination.path(), &sender_id, &transfer_id);
        let staging_root = state.paths.0.clone();
        let manifest_hash = state.manifest_hash.clone();
        let completed_bytes = state.completed_bytes;
        let total_bytes = state.offer.total_bytes;
        let row = Uuid::new_v4();
        manager.update(|s| {
            s.snapshot.transfers.push(LanTransferInfo {
                id: row,
                peer_id: sender_id.clone(),
                direction: "incoming".into(),
                status: "interrupted".into(),
                sas: None,
                bytes_transferred: completed_bytes,
                total_bytes,
                current_file: String::new(),
                error: Some("connection lost".into()),
                can_resume: true,
                phase: None,
            });
            s.incoming_resumes.insert(
                transfer_id.clone(),
                IncomingResumeRecord { row_id: row, state },
            );
        });
        let accept_task = accept_connections(manager.clone(), listener);
        let client = tokio::spawn(async move {
            let mut stream = TcpStream::connect(address).await.unwrap();
            let mut channel = handshake(&mut stream, Role::Sender).await.unwrap();
            send_message(
                &mut stream,
                &mut channel,
                Message::ResumeRequest(ResumeRequest {
                    direction: "sender".into(),
                    transfer_id,
                    manifest_hash,
                    sender_id,
                    completed_count: None,
                }),
            )
            .await
            .unwrap();
            match recv_message(&mut stream, &mut channel).await.unwrap() {
                Message::ResumeState(state) => assert!(state.accepted),
                message => panic!("unexpected resume answer: {message:?}"),
            }
            std::future::pending::<()>().await;
        });
        wait_for(
            || {
                manager
                    .inner
                    .state
                    .lock()
                    .unwrap()
                    .resume_operation_rows
                    .values()
                    .any(|mapped| *mapped == row)
            },
            "remote receive resume operation",
        )
        .await;
        manager.cancel_transfer(row);
        wait_for(
            || transfer_row(&manager, row).is_some_and(|t| t.status == "cancelled"),
            "cancelled remote receive resume",
        )
        .await;
        wait_for(|| !staging_root.exists(), "staging cleanup").await;
        {
            let state = manager.inner.state.lock().unwrap();
            assert!(state.incoming_resumes.is_empty());
            assert!(state.cancels.is_empty());
            assert!(state.resume_operation_rows.is_empty());
        }
        // A second cancel must not double-own or panic on the consumed sender.
        manager.cancel_transfer(row);
        client.abort();
        let _ = client.await;
        accept_task.abort();
    }

    #[tokio::test]
    async fn cancelling_remote_send_resume_stops_the_sender_task() {
        let (listener, address) = lan_listener().await;
        let manager = test_manager();
        let receiver_id = Uuid::new_v4().to_string();
        let sender_id = manager.inner.identity.id.clone();
        let transfer_id = Uuid::new_v4().to_string();
        let source = tempfile::tempdir().unwrap();
        let file = source.path().join("payload.bin");
        std::fs::write(&file, vec![0x33; 16 * 1024 * 1024]).unwrap();
        let manifest = build_manifest(
            std::slice::from_ref(&file),
            sender_id.clone(),
            "Sender".into(),
        )
        .unwrap();
        let manifest_hash = manifest.hash();
        let total_bytes = manifest.offer.total_bytes;
        let row = Uuid::new_v4();
        manager.update(|s| {
            s.snapshot.transfers.push(LanTransferInfo {
                id: row,
                peer_id: receiver_id.clone(),
                direction: "outgoing".into(),
                status: "interrupted".into(),
                sas: None,
                bytes_transferred: 0,
                total_bytes,
                current_file: String::new(),
                error: Some("connection lost".into()),
                can_resume: true,
                phase: None,
            });
            s.outgoing_resumes.insert(
                transfer_id.clone(),
                OutgoingResumeRecord {
                    row_id: row,
                    address,
                    state: SendResumeState {
                        transfer_id: transfer_id.clone(),
                        manifest_hash: manifest_hash.clone(),
                        peer_id: receiver_id.clone(),
                        sender_id: sender_id.clone(),
                        manifest,
                    },
                },
            );
        });
        let accept_task = accept_connections(manager.clone(), listener);
        let client = tokio::spawn(async move {
            let mut stream = TcpStream::connect(address).await.unwrap();
            let mut channel = handshake(&mut stream, Role::Sender).await.unwrap();
            send_message(
                &mut stream,
                &mut channel,
                Message::ResumeRequest(ResumeRequest {
                    direction: "receiver".into(),
                    transfer_id,
                    manifest_hash,
                    sender_id,
                    completed_count: Some(0),
                }),
            )
            .await
            .unwrap();
            match recv_message(&mut stream, &mut channel).await.unwrap() {
                Message::ResumeState(state) => assert!(state.accepted),
                message => panic!("unexpected resume answer: {message:?}"),
            }
            // Stop reading so the sender task is still running when cancelled.
            std::future::pending::<()>().await;
        });
        wait_for(
            || transfer_row(&manager, row).is_some_and(|t| t.status == "transferring"),
            "remote send resume streaming",
        )
        .await;
        manager.cancel_transfer(row);
        wait_for(
            || transfer_row(&manager, row).is_some_and(|t| t.status == "cancelled"),
            "cancelled remote send resume",
        )
        .await;
        {
            let state = manager.inner.state.lock().unwrap();
            assert!(state.outgoing_resumes.is_empty());
            assert!(state.cancels.is_empty());
            assert!(state.resume_operation_rows.is_empty());
        }
        manager.cancel_transfer(row);
        client.abort();
        let _ = client.await;
        accept_task.abort();
    }

    #[tokio::test]
    async fn zip_preparation_is_single_owner_and_blocks_normal_send() {
        let manager = test_manager();
        let (listener, address) = lan_listener().await;
        let peer_id = Uuid::new_v4().to_string();
        manager.update(|s| {
            s.snapshot.peers.push(discovered_peer(&peer_id, address));
        });
        let preparation = manager.begin_outgoing_preparation(&peer_id).unwrap();
        let row = preparation.id();
        let error = manager.begin_outgoing_preparation(&peer_id).err().unwrap();
        assert!(error.contains("already running"), "{error}");
        let source = tempfile::tempdir().unwrap();
        let file = source.path().join("payload.bin");
        std::fs::write(&file, b"payload").unwrap();
        assert!(manager.send_paths(&peer_id, vec![file]).await.is_err());
        manager.cancel_transfer(row);
        assert!(preparation.is_cancelled());
        preparation.cancel();
        wait_for(
            || transfer_row(&manager, row).is_some_and(|t| t.status == "cancelled"),
            "preparation cancelled",
        )
        .await;
        assert!(manager.inner.state.lock().unwrap().preparations.is_empty());
        drop(listener);
    }

    #[tokio::test]
    async fn cancel_before_handoff_never_starts_send_and_removes_owned_temp() {
        let manager = test_manager();
        let (listener, address) = lan_listener().await;
        let peer_id = Uuid::new_v4().to_string();
        manager.update(|s| {
            s.snapshot.peers.push(discovered_peer(&peer_id, address));
        });
        let preparation = manager.begin_outgoing_preparation(&peer_id).unwrap();
        let row = preparation.id();
        let owned = tempfile::tempdir().unwrap();
        let root = owned.path().to_owned();
        let archive = root.join("payload.zip");
        std::fs::write(&archive, vec![1u8; 4096]).unwrap();
        manager.cancel_transfer(row);
        assert!(preparation.handoff(archive.clone(), owned).is_err());
        wait_for(
            || transfer_row(&manager, row).is_some_and(|t| t.status == "cancelled"),
            "cancelled handoff row",
        )
        .await;
        assert!(!root.exists());
        let state = manager.inner.state.lock().unwrap();
        assert!(state.owned_dirs.is_empty());
        assert!(state.outgoing.is_empty());
        assert!(state.cancels.is_empty());
        drop(state);
        drop(listener);
    }

    #[tokio::test]
    async fn failed_send_removes_owned_handoff_archive() {
        let manager = test_manager();
        let (listener, address) = lan_listener().await;
        drop(listener);
        let peer_id = Uuid::new_v4().to_string();
        manager.update(|s| {
            s.snapshot.peers.push(discovered_peer(&peer_id, address));
        });
        let preparation = manager.begin_outgoing_preparation(&peer_id).unwrap();
        let row = preparation.id();
        let owned = tempfile::tempdir().unwrap();
        let root = owned.path().to_owned();
        let archive = root.join("payload.zip");
        std::fs::write(&archive, vec![2u8; 64 * 1024]).unwrap();
        preparation.handoff(archive, owned).unwrap();
        wait_for(
            || transfer_row(&manager, row).is_some_and(|t| t.status == "failed"),
            "failed zip send",
        )
        .await;
        assert!(!root.exists());
        assert!(manager.inner.state.lock().unwrap().owned_dirs.is_empty());
    }

    #[tokio::test]
    async fn successful_handoff_sends_archive_then_removes_owned_temp() {
        let sender = test_manager();
        let receiver = test_manager();
        let (listener, address) = lan_listener().await;
        receiver.update(|s| s.snapshot.receiving_enabled = true);
        let accept_task = accept_connections(receiver.clone(), listener);
        let peer_id = receiver.inner.identity.id.clone();
        sender.update(|s| {
            s.snapshot.peers.push(discovered_peer(&peer_id, address));
        });
        let destination = tempfile::tempdir().unwrap();
        let preparation = sender.begin_outgoing_preparation(&peer_id).unwrap();
        let row = preparation.id();
        let owned = tempfile::tempdir().unwrap();
        let root = owned.path().to_owned();
        let archive = root.join("payload.zip");
        let contents = vec![0x7a; 128 * 1024];
        std::fs::write(&archive, &contents).unwrap();
        preparation.handoff(archive, owned).unwrap();

        let mut request_row = None;
        wait_for(
            || {
                if let Some(request) = receiver.snapshot().incoming.first() {
                    request_row = Some(request.id);
                    true
                } else {
                    false
                }
            },
            "zip incoming request",
        )
        .await;
        receiver
            .accept_incoming(
                request_row.unwrap(),
                destination.path().to_path_buf(),
                false,
            )
            .unwrap();
        wait_for(
            || transfer_row(&sender, row).is_some_and(|t| t.status == "completed"),
            "zip send completion",
        )
        .await;
        assert!(!root.exists());
        assert_eq!(
            std::fs::read(destination.path().join("payload.zip")).unwrap(),
            contents
        );
        assert!(sender.inner.state.lock().unwrap().owned_dirs.is_empty());
        accept_task.abort();
    }

    #[tokio::test]
    async fn interrupted_zip_send_keeps_owned_archive_until_cancel() {
        let manager = test_manager();
        let (listener, address) = lan_listener().await;
        let peer_id = Uuid::new_v4().to_string();
        manager.update(|s| {
            s.snapshot.peers.push(discovered_peer(&peer_id, address));
        });
        let server = tokio::spawn(async move {
            let (mut stream, _) = listener.accept().await.unwrap();
            let mut channel = handshake(&mut stream, Role::Receiver).await.unwrap();
            loop {
                match recv_message(&mut stream, &mut channel).await.unwrap() {
                    Message::Offer(_) => break,
                    message => panic!("unexpected pre-offer message: {message:?}"),
                }
            }
            loop {
                match recv_message(&mut stream, &mut channel).await.unwrap() {
                    Message::Ready => break,
                    message => panic!("unexpected pre-ready message: {message:?}"),
                }
            }
            send_message(&mut stream, &mut channel, Message::AcceptResume)
                .await
                .unwrap();
            let _ = recv_message(&mut stream, &mut channel).await;
        });
        let preparation = manager.begin_outgoing_preparation(&peer_id).unwrap();
        let row = preparation.id();
        let owned = tempfile::tempdir().unwrap();
        let root = owned.path().to_owned();
        let archive = root.join("payload.zip");
        std::fs::write(&archive, vec![3u8; 512 * 1024]).unwrap();
        preparation.handoff(archive, owned).unwrap();
        wait_for(
            || transfer_row(&manager, row).is_some_and(|t| t.status == "interrupted"),
            "interrupted zip send",
        )
        .await;
        assert!(root.exists());
        assert_eq!(manager.inner.state.lock().unwrap().owned_dirs.len(), 1);
        manager.cancel_transfer(row);
        wait_for(
            || transfer_row(&manager, row).is_some_and(|t| t.status == "cancelled"),
            "cancelled resumed zip",
        )
        .await;
        assert!(!root.exists());
        assert!(manager.inner.state.lock().unwrap().owned_dirs.is_empty());
        server.await.unwrap();
    }

    #[tokio::test]
    async fn cancel_preparations_signals_worker_without_touching_normal_transfers() {
        let manager = test_manager();
        let (listener, address) = lan_listener().await;
        let peer_id = Uuid::new_v4().to_string();
        manager.update(|s| {
            s.snapshot.peers.push(discovered_peer(&peer_id, address));
        });
        let preparation = manager.begin_outgoing_preparation(&peer_id).unwrap();
        let row = preparation.id();
        assert_eq!(manager.cancel_preparations(), 1);
        assert!(preparation.is_cancelled());
        let owned = tempfile::tempdir().unwrap();
        let root = owned.path().to_owned();
        drop(owned);
        preparation.cancel();
        wait_for(
            || transfer_row(&manager, row).is_some_and(|t| t.status == "cancelled"),
            "cancelled by leaving share",
        )
        .await;
        assert!(!root.exists());
        drop(listener);
    }

    #[tokio::test]
    async fn shutdown_waits_for_active_resume_reader_before_removing_zip() {
        let manager = test_manager();
        let (listener, address) = lan_listener().await;
        let peer_id = Uuid::new_v4().to_string();
        manager.update(|s| {
            s.snapshot.peers.push(discovered_peer(&peer_id, address));
        });
        let chunk_read = Arc::new(tokio::sync::Notify::new());
        let chunk_signal = Arc::clone(&chunk_read);
        let server = tokio::spawn(async move {
            let (mut stream, _) = listener.accept().await.unwrap();
            let mut channel = handshake(&mut stream, Role::Receiver).await.unwrap();
            loop {
                match recv_message(&mut stream, &mut channel).await.unwrap() {
                    Message::Offer(_) => break,
                    message => panic!("unexpected pre-offer message: {message:?}"),
                }
            }
            loop {
                match recv_message(&mut stream, &mut channel).await.unwrap() {
                    Message::Ready => break,
                    message => panic!("unexpected pre-ready message: {message:?}"),
                }
            }
            send_message(&mut stream, &mut channel, Message::AcceptResume)
                .await
                .unwrap();
            let _ = recv_message(&mut stream, &mut channel).await;
            drop(stream);
            drop(channel);

            let (mut stream, _) = listener.accept().await.unwrap();
            let mut channel = handshake(&mut stream, Role::Receiver).await.unwrap();
            match recv_message(&mut stream, &mut channel).await.unwrap() {
                Message::ResumeRequest(request) => assert_eq!(request.direction, "sender"),
                message => panic!("unexpected resume request: {message:?}"),
            }
            send_message(
                &mut stream,
                &mut channel,
                Message::ResumeState(wire::ResumeState {
                    accepted: true,
                    completed_count: 0,
                    completed_bytes: 0,
                    reason: None,
                }),
            )
            .await
            .unwrap();
            // Receiving one chunk proves the sender opened the retained ZIP.
            let _ = recv_message(&mut stream, &mut channel).await;
            chunk_signal.notify_one();
            std::future::pending::<()>().await;
        });
        let preparation = manager.begin_outgoing_preparation(&peer_id).unwrap();
        let row = preparation.id();
        let owned = tempfile::tempdir().unwrap();
        let root = owned.path().to_owned();
        let archive = root.join("payload.zip");
        std::fs::write(&archive, vec![5u8; 1024 * 1024]).unwrap();
        preparation.handoff(archive, owned).unwrap();
        wait_for(
            || transfer_row(&manager, row).is_some_and(|t| t.status == "interrupted"),
            "zip interruption before resume",
        )
        .await;
        assert!(root.exists());
        manager.resume_transfer(row).unwrap();
        wait_for(
            || transfer_row(&manager, row).is_some_and(|t| t.status == "transferring"),
            "resumed zip reader",
        )
        .await;
        tokio::time::timeout(Duration::from_secs(5), chunk_read.notified())
            .await
            .unwrap();
        manager.shutdown_and_wait().await;
        assert!(!root.exists());
        assert!(transfer_row(&manager, row).is_some_and(|t| t.status == "cancelled"));
        server.abort();
        let _ = server.await;
    }

    #[tokio::test]
    async fn shutdown_waits_for_preparation_cleanup() {
        let manager = test_manager();
        let (listener, address) = lan_listener().await;
        let peer_id = Uuid::new_v4().to_string();
        manager.update(|s| {
            s.snapshot.peers.push(discovered_peer(&peer_id, address));
        });
        let preparation = manager.begin_outgoing_preparation(&peer_id).unwrap();
        let row = preparation.id();
        let owned = tempfile::tempdir().unwrap();
        let root = owned.path().to_owned();
        let (ready_tx, ready_rx) = std::sync::mpsc::channel();
        let worker = std::thread::spawn(move || {
            ready_tx.send(()).unwrap();
            while !preparation.is_cancelled() {
                std::thread::yield_now();
            }
            drop(owned);
            preparation.cancel();
        });
        ready_rx.recv_timeout(Duration::from_secs(2)).unwrap();
        let started = Instant::now();
        manager.shutdown_and_wait().await;
        assert!(started.elapsed() < Duration::from_secs(5));
        worker.join().unwrap();
        assert!(!root.exists());
        assert!(transfer_row(&manager, row).is_some_and(|t| t.status == "cancelled"));
        drop(listener);
    }

    #[tokio::test]
    async fn shutdown_waits_for_remote_resume_reader_before_removing_zip() {
        let manager = test_manager();
        let (listener, address) = lan_listener().await;
        let receiver_id = Uuid::new_v4().to_string();
        let sender_id = manager.inner.identity.id.clone();
        let transfer_id = Uuid::new_v4().to_string();
        let owned = tempfile::tempdir().unwrap();
        let root = owned.path().to_owned();
        let archive = root.join("payload.zip");
        std::fs::write(&archive, vec![6u8; 1024 * 1024]).unwrap();
        let manifest = build_manifest(
            std::slice::from_ref(&archive),
            sender_id.clone(),
            "Sender".into(),
        )
        .unwrap();
        let manifest_hash = manifest.hash();
        let row = Uuid::new_v4();
        let sender_id_for_request = sender_id.clone();
        manager.update(|s| {
            s.snapshot.transfers.push(LanTransferInfo {
                id: row,
                peer_id: receiver_id.clone(),
                direction: "outgoing".into(),
                status: "interrupted".into(),
                sas: None,
                bytes_transferred: 0,
                total_bytes: manifest.offer.total_bytes,
                current_file: String::new(),
                error: Some("connection lost".into()),
                can_resume: true,
                phase: None,
            });
            s.outgoing_resumes.insert(
                transfer_id.clone(),
                OutgoingResumeRecord {
                    row_id: row,
                    address,
                    state: SendResumeState {
                        transfer_id: transfer_id.clone(),
                        manifest_hash: manifest_hash.clone(),
                        peer_id: receiver_id.clone(),
                        sender_id: sender_id.clone(),
                        manifest,
                    },
                },
            );
            s.owned_dirs.insert(row, vec![owned]);
        });
        let accept_task = accept_connections(manager.clone(), listener);
        let chunk_read = Arc::new(tokio::sync::Notify::new());
        let chunk_signal = Arc::clone(&chunk_read);
        let client = tokio::spawn(async move {
            let mut stream = TcpStream::connect(address).await.unwrap();
            let mut channel = handshake(&mut stream, Role::Sender).await.unwrap();
            send_message(
                &mut stream,
                &mut channel,
                Message::ResumeRequest(ResumeRequest {
                    direction: "receiver".into(),
                    transfer_id,
                    manifest_hash,
                    sender_id: sender_id_for_request,
                    completed_count: Some(0),
                }),
            )
            .await
            .unwrap();
            match recv_message(&mut stream, &mut channel).await.unwrap() {
                Message::ResumeState(state) => assert!(state.accepted),
                message => panic!("unexpected resume answer: {message:?}"),
            }
            let _ = recv_message(&mut stream, &mut channel).await;
            chunk_signal.notify_one();
            std::future::pending::<()>().await;
        });
        wait_for(
            || transfer_row(&manager, row).is_some_and(|t| t.status == "transferring"),
            "remote resumed zip reader",
        )
        .await;
        tokio::time::timeout(Duration::from_secs(5), chunk_read.notified())
            .await
            .unwrap();
        manager.shutdown_and_wait().await;
        assert!(!root.exists());
        assert!(transfer_row(&manager, row).is_some_and(|t| t.status == "cancelled"));
        client.abort();
        let _ = client.await;
        accept_task.abort();
    }

    #[tokio::test]
    async fn leaving_share_rejects_late_zip_and_keeps_active_lan_send() {
        let manager = test_manager();
        let (listener, address) = lan_listener().await;
        let peer_id = Uuid::new_v4().to_string();
        manager.update(|s| {
            s.snapshot.peers.push(discovered_peer(&peer_id, address));
        });
        let server = tokio::spawn(async move {
            let (mut stream, _) = listener.accept().await.unwrap();
            let _ = handshake(&mut stream, Role::Receiver).await.unwrap();
            std::future::pending::<()>().await;
        });
        let source = tempfile::tempdir().unwrap();
        let file = source.path().join("payload.bin");
        std::fs::write(&file, b"payload").unwrap();
        let row = manager.send_paths(&peer_id, vec![file]).await.unwrap();
        wait_for(
            || transfer_row(&manager, row).is_some_and(|t| t.status == "waitingForReceiver"),
            "active LAN send",
        )
        .await;

        manager.set_zip_preparation_allowed(false);
        assert!(transfer_row(&manager, row).is_some_and(|t| t.status == "waitingForReceiver"));
        assert!(manager
            .inner
            .state
            .lock()
            .unwrap()
            .outgoing
            .contains_key(&row));
        manager.cancel_transfer(row);
        wait_for(
            || transfer_row(&manager, row).is_some_and(|t| t.status == "cancelled"),
            "normal LAN cancel",
        )
        .await;

        manager.set_zip_preparation_allowed(true);
        let preparation = manager.begin_outgoing_preparation(&peer_id).unwrap();
        let late_row = preparation.id();
        manager.set_zip_preparation_allowed(false);
        assert!(preparation.is_cancelled());
        preparation.cancel();
        wait_for(
            || transfer_row(&manager, late_row).is_some_and(|t| t.status == "cancelled"),
            "existing preparation cancelled on leave",
        )
        .await;
        let error = manager.begin_outgoing_preparation(&peer_id).err().unwrap();
        assert!(error.contains("workspace"), "{error}");
        assert!(manager.inner.state.lock().unwrap().preparations.is_empty());
        server.abort();
        let _ = server.await;
    }

    #[tokio::test]
    async fn cancel_and_forget_never_drop_owned_zip_while_resume_reader_is_active() {
        let manager = test_manager();
        let sender_id = Uuid::new_v4().to_string();
        let transfer_id = Uuid::new_v4().to_string();
        let destination = tempfile::tempdir().unwrap();
        let remote_state = receive_resume_fixture(destination.path(), &sender_id, &transfer_id);
        let manifest_hash = remote_state.manifest_hash.clone();
        let staging_root = remote_state.paths.0.clone();
        let row = Uuid::new_v4();
        let owned = tempfile::tempdir().unwrap();
        let owned_root = owned.path().to_owned();
        let archive = owned_root.join("payload.zip");
        std::fs::write(&archive, vec![4u8; 32 * 1024]).unwrap();
        manager.update(|s| {
            s.snapshot.transfers.push(LanTransferInfo {
                id: row,
                peer_id: sender_id.clone(),
                direction: "incoming".into(),
                status: "interrupted".into(),
                sas: None,
                bytes_transferred: 0,
                total_bytes: 0,
                current_file: String::new(),
                error: Some("connection lost".into()),
                can_resume: true,
                phase: None,
            });
            s.incoming_resumes.insert(
                transfer_id.clone(),
                IncomingResumeRecord {
                    row_id: row,
                    state: remote_state,
                },
            );
            s.owned_dirs.insert(row, vec![owned]);
        });
        let synthetic = Uuid::new_v4();
        let (cancel_tx, cancel_rx) = oneshot::channel();
        manager.update(|s| {
            s.cancels.insert(synthetic, cancel_tx);
        });
        let request = ResumeRequest {
            direction: "sender".into(),
            transfer_id,
            manifest_hash,
            sender_id: sender_id.clone(),
            completed_count: None,
        };
        assert!(manager.resolve_resume(synthetic, request).is_some());
        manager.cancel_transfer(row);
        assert!(cancel_rx.await.is_ok());
        manager.cancel_transfer(row);
        manager.forget_resume(row);
        assert!(owned_root.exists());
        assert!(staging_root.exists());
        assert!(manager
            .inner
            .state
            .lock()
            .unwrap()
            .resume_gates
            .contains(&row));

        let (released_row, done) = manager.release_connection(synthetic);
        assert!(manager
            .inner
            .state
            .lock()
            .unwrap()
            .resume_gates
            .contains(&row));
        assert_eq!(
            manager.resume_transfer(row).unwrap_err(),
            "transfer already running"
        );
        manager.finish_connection_task(released_row, done);
        manager.forget_resume(row);
        assert!(!owned_root.exists());
        assert!(!staging_root.exists());
        assert!(!manager
            .inner
            .state
            .lock()
            .unwrap()
            .resume_gates
            .contains(&row));
    }

    #[tokio::test]
    async fn deferred_cancel_after_interrupted_outcome_is_applied_before_gate_release() {
        let manager = test_manager();
        let sender_id = Uuid::new_v4().to_string();
        let transfer_id = Uuid::new_v4().to_string();
        let destination = tempfile::tempdir().unwrap();
        let remote_state = receive_resume_fixture(destination.path(), &sender_id, &transfer_id);
        let mark_state = remote_state.clone();
        let manifest_hash = remote_state.manifest_hash.clone();
        let staging_root = remote_state.paths.0.clone();
        let row = Uuid::new_v4();
        let owned = tempfile::tempdir().unwrap();
        let owned_root = owned.path().to_owned();
        std::fs::write(owned_root.join("payload.zip"), vec![4u8; 32 * 1024]).unwrap();
        manager.update(|s| {
            s.snapshot.transfers.push(LanTransferInfo {
                id: row,
                peer_id: sender_id.clone(),
                direction: "incoming".into(),
                status: "interrupted".into(),
                sas: None,
                bytes_transferred: 0,
                total_bytes: 0,
                current_file: String::new(),
                error: Some("connection lost".into()),
                can_resume: true,
                phase: None,
            });
            s.incoming_resumes.insert(
                transfer_id.clone(),
                IncomingResumeRecord {
                    row_id: row,
                    state: remote_state,
                },
            );
            s.owned_dirs.insert(row, vec![owned]);
        });
        let synthetic = Uuid::new_v4();
        let request = ResumeRequest {
            direction: "sender".into(),
            transfer_id,
            manifest_hash,
            sender_id,
            completed_count: None,
        };
        assert!(manager.resolve_resume(synthetic, request).is_some());
        let (released_row, done) = manager.release_connection(synthetic);
        manager.mark_interrupted_incoming(released_row, mark_state);
        assert!(transfer_row(&manager, row).is_some_and(|t| t.status == "interrupted"));
        manager.cancel_transfer(row);
        manager.forget_resume(row);
        assert!(owned_root.exists());
        assert!(staging_root.exists());
        assert!(manager
            .inner
            .state
            .lock()
            .unwrap()
            .resume_gates
            .contains(&row));
        manager.finish_connection_task(released_row, done);
        assert!(transfer_row(&manager, row).is_some_and(|t| t.status == "cancelled"));
        assert!(!owned_root.exists());
        assert!(!staging_root.exists());
        assert!(!manager
            .inner
            .state
            .lock()
            .unwrap()
            .resume_gates
            .contains(&row));
    }

    #[tokio::test]
    async fn initial_send_done_blocks_resume_until_stale_completion_releases_it() {
        let manager = test_manager();
        let (listener, address) = lan_listener().await;
        let peer_id = Uuid::new_v4().to_string();
        manager.update(|s| {
            s.snapshot.peers.push(discovered_peer(&peer_id, address));
        });
        let source = tempfile::tempdir().unwrap();
        let file = source.path().join("payload.bin");
        std::fs::write(&file, b"payload").unwrap();
        let manifest = build_manifest(
            std::slice::from_ref(&file),
            manager.inner.identity.id.clone(),
            "Sender".into(),
        )
        .unwrap();
        let manifest_hash = manifest.hash();
        let transfer_id = Uuid::new_v4().to_string();
        let row = Uuid::new_v4();
        let old_done = Arc::new(PreparationDone::new());
        manager.update(|s| {
            s.snapshot.transfers.push(LanTransferInfo {
                id: row,
                peer_id: peer_id.clone(),
                direction: "outgoing".into(),
                status: "interrupted".into(),
                sas: None,
                bytes_transferred: 0,
                total_bytes: manifest.offer.total_bytes,
                current_file: String::new(),
                error: Some("connection lost".into()),
                can_resume: true,
                phase: None,
            });
            s.outgoing_resumes.insert(
                transfer_id.clone(),
                OutgoingResumeRecord {
                    row_id: row,
                    address,
                    state: SendResumeState {
                        transfer_id: transfer_id.clone(),
                        manifest_hash: manifest_hash.clone(),
                        peer_id: peer_id.clone(),
                        sender_id: manager.inner.identity.id.clone(),
                        manifest,
                    },
                },
            );
            s.send_done.insert(row, Arc::clone(&old_done));
        });
        assert_eq!(
            manager.resume_transfer(row).unwrap_err(),
            "transfer already running"
        );
        assert!(manager
            .resolve_resume(
                Uuid::new_v4(),
                ResumeRequest {
                    direction: "receiver".into(),
                    transfer_id,
                    manifest_hash,
                    sender_id: manager.inner.identity.id.clone(),
                    completed_count: Some(0),
                },
            )
            .is_none());

        let server = tokio::spawn(async move {
            let (mut stream, _) = listener.accept().await.unwrap();
            let _ = handshake(&mut stream, Role::Receiver).await.unwrap();
            std::future::pending::<()>().await;
        });
        manager.complete_transfer_task(row, &old_done);
        assert!(!manager
            .inner
            .state
            .lock()
            .unwrap()
            .send_done
            .contains_key(&row));
        manager.resume_transfer(row).unwrap();
        assert!(manager
            .inner
            .state
            .lock()
            .unwrap()
            .resume_gates
            .contains(&row));
        manager.complete_transfer_task(row, &old_done);
        assert!(manager
            .inner
            .state
            .lock()
            .unwrap()
            .resume_gates
            .contains(&row));
        manager.cancel_transfer(row);
        wait_for(
            || transfer_row(&manager, row).is_some_and(|t| t.status == "cancelled"),
            "cancelled after stale completion",
        )
        .await;
        server.abort();
        let _ = server.await;
    }

    #[test]
    fn cancel_during_no_cleanup_completion_is_cleaned_by_the_late_request() {
        let manager = test_manager();
        let sender_id = Uuid::new_v4().to_string();
        let transfer_id = Uuid::new_v4().to_string();
        let destination = tempfile::tempdir().unwrap();
        let state = receive_resume_fixture(destination.path(), &sender_id, &transfer_id);
        let staging_root = state.paths.0.clone();
        let row = Uuid::new_v4();
        let owned = tempfile::tempdir().unwrap();
        let owned_root = owned.path().to_owned();
        let done = Arc::new(PreparationDone::new());
        manager.update(|s| {
            s.snapshot.transfers.push(LanTransferInfo {
                id: row,
                peer_id: sender_id,
                direction: "incoming".into(),
                status: "interrupted".into(),
                sas: None,
                bytes_transferred: 0,
                total_bytes: 0,
                current_file: String::new(),
                error: Some("connection lost".into()),
                can_resume: true,
                phase: None,
            });
            s.incoming_resumes
                .insert(transfer_id, IncomingResumeRecord { row_id: row, state });
            s.owned_dirs.insert(row, vec![owned]);
            s.send_done.insert(row, Arc::clone(&done));
        });
        manager.complete_transfer_task_with(row, &done, || manager.cancel_transfer(row));
        assert!(transfer_row(&manager, row).is_some_and(|t| t.status == "cancelled"));
        assert!(!owned_root.exists());
        assert!(!staging_root.exists());
        let state = manager.inner.state.lock().unwrap();
        assert!(!state.send_done.contains_key(&row));
        assert!(!state.resume_gates.contains(&row));
        assert!(state.owned_dirs.is_empty());
    }

    #[test]
    fn cancel_during_cleanup_completion_is_applied_before_gate_release() {
        let manager = test_manager();
        let sender_id = Uuid::new_v4().to_string();
        let transfer_id = Uuid::new_v4().to_string();
        let destination = tempfile::tempdir().unwrap();
        let state = receive_resume_fixture(destination.path(), &sender_id, &transfer_id);
        let staging_root = state.paths.0.clone();
        let row = Uuid::new_v4();
        let owned = tempfile::tempdir().unwrap();
        let owned_root = owned.path().to_owned();
        let done = Arc::new(PreparationDone::new());
        manager.update(|s| {
            s.snapshot.transfers.push(LanTransferInfo {
                id: row,
                peer_id: sender_id,
                direction: "incoming".into(),
                status: "interrupted".into(),
                sas: None,
                bytes_transferred: 0,
                total_bytes: 0,
                current_file: String::new(),
                error: Some("connection lost".into()),
                can_resume: true,
                phase: None,
            });
            s.incoming_resumes
                .insert(transfer_id, IncomingResumeRecord { row_id: row, state });
            s.owned_dirs.insert(row, vec![owned]);
            s.send_done.insert(row, Arc::clone(&done));
            s.cancel_requested.insert(row);
        });
        manager.complete_transfer_task_with(row, &done, || manager.cancel_transfer(row));
        assert!(transfer_row(&manager, row).is_some_and(|t| t.status == "cancelled"));
        assert!(!owned_root.exists());
        assert!(!staging_root.exists());
        let state = manager.inner.state.lock().unwrap();
        assert!(!state.send_done.contains_key(&row));
        assert!(!state.resume_gates.contains(&row));
        assert!(state.owned_dirs.is_empty());
    }

    #[tokio::test]
    async fn crossed_resume_attempts_are_rejected_by_per_row_gate() {
        let manager = test_manager();
        let (listener, address) = lan_listener().await;
        let peer_id = Uuid::new_v4().to_string();
        manager.update(|s| {
            s.snapshot.peers.push(discovered_peer(&peer_id, address));
        });
        let source = tempfile::tempdir().unwrap();
        let file = source.path().join("payload.bin");
        std::fs::write(&file, vec![8u8; 64 * 1024]).unwrap();
        let manifest = build_manifest(
            std::slice::from_ref(&file),
            manager.inner.identity.id.clone(),
            "Sender".into(),
        )
        .unwrap();
        let manifest_hash = manifest.hash();
        let transfer_id = Uuid::new_v4().to_string();
        let local_row = Uuid::new_v4();
        manager.update(|s| {
            s.snapshot.transfers.push(LanTransferInfo {
                id: local_row,
                peer_id: peer_id.clone(),
                direction: "outgoing".into(),
                status: "interrupted".into(),
                sas: None,
                bytes_transferred: 0,
                total_bytes: manifest.offer.total_bytes,
                current_file: String::new(),
                error: Some("connection lost".into()),
                can_resume: true,
                phase: None,
            });
            s.outgoing_resumes.insert(
                transfer_id.clone(),
                OutgoingResumeRecord {
                    row_id: local_row,
                    address,
                    state: SendResumeState {
                        transfer_id: transfer_id.clone(),
                        manifest_hash: manifest_hash.clone(),
                        peer_id: peer_id.clone(),
                        sender_id: manager.inner.identity.id.clone(),
                        manifest,
                    },
                },
            );
        });
        let server = tokio::spawn(async move {
            let (mut stream, _) = listener.accept().await.unwrap();
            let _ = handshake(&mut stream, Role::Receiver).await.unwrap();
            std::future::pending::<()>().await;
        });
        manager.resume_transfer(local_row).unwrap();
        assert!(manager
            .resolve_resume(
                Uuid::new_v4(),
                ResumeRequest {
                    direction: "receiver".into(),
                    transfer_id: transfer_id.clone(),
                    manifest_hash: manifest_hash.clone(),
                    sender_id: manager.inner.identity.id.clone(),
                    completed_count: Some(0),
                },
            )
            .is_none());
        manager.cancel_transfer(local_row);
        wait_for(
            || transfer_row(&manager, local_row).is_some_and(|t| t.status == "cancelled"),
            "local resume cancellation",
        )
        .await;
        server.abort();
        let _ = server.await;

        let sender_id = Uuid::new_v4().to_string();
        let remote_transfer_id = Uuid::new_v4().to_string();
        let destination = tempfile::tempdir().unwrap();
        let remote_state =
            receive_resume_fixture(destination.path(), &sender_id, &remote_transfer_id);
        let remote_row = Uuid::new_v4();
        manager.update(|s| {
            s.snapshot.transfers.push(LanTransferInfo {
                id: remote_row,
                peer_id: sender_id.clone(),
                direction: "incoming".into(),
                status: "interrupted".into(),
                sas: None,
                bytes_transferred: 0,
                total_bytes: 0,
                current_file: String::new(),
                error: Some("connection lost".into()),
                can_resume: true,
                phase: None,
            });
            s.incoming_resumes.insert(
                remote_transfer_id.clone(),
                IncomingResumeRecord {
                    row_id: remote_row,
                    state: remote_state,
                },
            );
        });
        let synthetic = Uuid::new_v4();
        let remote_hash = manager
            .inner
            .state
            .lock()
            .unwrap()
            .incoming_resumes
            .get(&remote_transfer_id)
            .unwrap()
            .state
            .manifest_hash
            .clone();
        let request = ResumeRequest {
            direction: "sender".into(),
            transfer_id: remote_transfer_id,
            manifest_hash: remote_hash,
            sender_id: sender_id.clone(),
            completed_count: None,
        };
        assert!(manager.resolve_resume(synthetic, request).is_some());
        assert_eq!(
            manager.resume_transfer(remote_row).unwrap_err(),
            "transfer already running"
        );
        let (row, done) = manager.release_connection(synthetic);
        manager.finish_connection_task(row, done);
        assert!(manager.resume_transfer(remote_row).unwrap_err() != "transfer already running");
        manager.forget_resume(remote_row);
        assert!(manager.inner.state.lock().unwrap().resume_gates.is_empty());
    }

    #[tokio::test]
    async fn adding_a_note_with_a_live_peer_syncs_and_persists() {
        use crate::lan::notes::LanNotesState;
        let storage = tempfile::tempdir().unwrap();
        let trust = storage.path().join("lan-trust.json");
        let sender =
            LanShareManager::with_storage(LanIdentity::new(Uuid::new_v4(), "Sender"), Some(trust))
                .unwrap();
        sender
            .inner
            .allow_loopback
            .store(true, std::sync::atomic::Ordering::Relaxed);
        let receiver = test_manager();
        let (listener, address) = lan_listener().await;
        let accept_task = accept_connections(receiver.clone(), listener);
        let receiver_id = receiver.inner.identity.id.clone();
        sender.update(|s| {
            s.snapshot.peers.push(LanPeerInfo {
                id: receiver_id,
                name: "Receiver".into(),
                os: "windows".into(),
                address,
                supports_notes: true,
                notes_revision: None,
            });
        });
        let note = sender.add_note("fixture note").unwrap();
        wait_for(
            || receiver.notes().iter().any(|remote| remote.id == note.id),
            "note sync with fixture peer",
        )
        .await;
        let persisted = LanNotesState::load(Some(&storage.path().join("lan-notes.json")));
        assert!(persisted.notes().iter().any(|saved| saved.id == note.id));
        accept_task.abort();
    }

    #[test]
    fn note_sync_without_a_runtime_context_panics_in_the_sync_caller() {
        let manager = test_manager();
        let peer_id = Uuid::new_v4().to_string();
        let address = SocketAddr::from(([127, 0, 0, 1], 9));
        manager.update(|s| {
            s.snapshot.peers.push(LanPeerInfo {
                id: peer_id,
                name: "Peer".into(),
                os: "windows".into(),
                address,
                supports_notes: true,
                notes_revision: None,
            });
        });
        let panic = std::thread::spawn(move || {
            std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                let _ = manager.add_note("sync caller note");
            }))
        })
        .join()
        .unwrap()
        .unwrap_err();
        let message = panic
            .downcast_ref::<&str>()
            .map(|message| (*message).to_owned())
            .or_else(|| panic.downcast_ref::<String>().cloned())
            .unwrap_or_default();
        assert!(
            message.contains("reactor") || message.contains("runtime"),
            "unexpected panic: {message}"
        );
    }
}
