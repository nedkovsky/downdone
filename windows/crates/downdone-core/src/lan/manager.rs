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
    collections::{HashMap, VecDeque},
    io,
    net::{IpAddr, SocketAddr},
    path::{Path, PathBuf},
    sync::{Arc, Mutex},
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
/// Receiver-side state kept while a transfer waits for Continue.
#[derive(Clone)]
struct IncomingResumeRecord {
    row_id: Uuid,
    address: SocketAddr,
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
fn initial_snapshot(identity: &LanIdentity) -> LanSnapshot {
    LanSnapshot {
        device_id: identity.id.clone(),
        device_name: identity.name.clone(),
        receiving_enabled: false,
        browsing_enabled: false,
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
            (self.inner.identity.id.clone(), s.snapshot.device_name.clone())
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
                let work = async {
                    if !network::same_subnet(peer.address.ip()).unwrap_or(false) {
                        return Err(io::Error::new(
                            io::ErrorKind::PermissionDenied,
                            "peer is not on the local subnet",
                        ));
                    }
                    let stream = tokio::time::timeout(
                        Duration::from_secs(8),
                        TcpStream::connect(peer.address),
                    )
                    .await
                    .map_err(|_| io::Error::new(io::ErrorKind::TimedOut, "timed out"))??;
                    stream.set_nodelay(true)?;
                    transfer::sync_notes(stream, payload).await
                };
                if let Ok(remote) = work.await {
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
                    return;
                };
                let Some(address) = best_address(info.get_addresses(), info.get_port()) else {
                    return;
                };
                self.update(|s| {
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
        if !network::same_subnet(addr.ip()).unwrap_or(false) || stream.set_nodelay(true).is_err() {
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
            s.incoming_ips.insert(id, addr.ip());
            s.cancels.insert(id, cancel);
            true
        });
        if !admitted {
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
                    manager.update(|s| {
                        s.incoming_ips.remove(&id);
                        s.cancels.remove(&id);
                    });
                }
                // A resume connection is synthetic; the real row is the
                // interrupted transfer recorded by the resolver.
                Ok(transfer::IncomingResult::File(path)) => {
                    let row = manager.release_connection(id);
                    manager.finish(row, Ok(Some(path)));
                }
                Ok(transfer::IncomingResult::Sent) => {
                    let row = manager.release_connection(id);
                    manager.finish(row, Ok(None));
                }
                Ok(transfer::IncomingResult::Interrupted(state)) => {
                    let row = manager.release_connection(id);
                    manager.mark_interrupted_incoming(row, addr, state);
                }
                Err(error) => {
                    let row = manager.release_connection(id);
                    manager.fail_connection(row, error);
                }
            }
        });
    }
    pub async fn send_paths(&self, peer_id: &str, paths: Vec<PathBuf>) -> Result<Uuid, String> {
        let id = Uuid::new_v4();
        let (cancel, cancelled) = oneshot::channel();
        let peer = self.update(|s| {
            if s.stopped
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
            });
            Ok(peer)
        })?;
        let manager = self.clone();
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
                if !network::same_subnet(peer.address.ip())? {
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
                peer_supports_resume = transfer::send_transfer_resumable(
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
                    |_| {},
                )
                .await?;
                Ok::<(), std::io::Error>(())
            };
            let result = tokio::select! { r = work => r, _ = cancelled => Err(std::io::Error::new(std::io::ErrorKind::Interrupted, "cancelled")) };
            match result {
                Ok(()) => manager.finish(id, Ok(None)),
                Err(error) => match (peer_supports_resume && is_resumable(&error), manifest_state.take()) {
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
        });
        Ok(id)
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
    fn release_connection(&self, id: Uuid) -> Uuid {
        self.update(|s| {
            s.incoming_ips.remove(&id);
            s.cancels.remove(&id);
            s.resume_operation_rows.remove(&id).unwrap_or(id)
        })
    }

    fn mark_interrupted_incoming(
        &self,
        row_id: Uuid,
        address: SocketAddr,
        state: Box<transfer::ReceiveResumeState>,
    ) {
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
            s.incoming_names
                .insert(row_id, sender_name.clone());
            s.incoming_resumes.insert(
                transfer_id,
                IncomingResumeRecord {
                    row_id,
                    address,
                    state,
                },
            );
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
        let found = self.update(|s| -> Option<(Uuid, transfer::ResumeRole)> {
            if request.direction == "sender" {
                let record = s.incoming_resumes.get(&request.transfer_id).cloned()?;
                if record.state.manifest_hash != request.manifest_hash
                    || !same_identity(&record.state.sender_id, &request.sender_id)
                {
                    return None;
                }
                let row_id = record.row_id;
                if s.resume_operation_rows.values().any(|r| *r == row_id) {
                    return None;
                }
                s.resume_operation_rows.insert(id, row_id);
                s.incoming_names.insert(row_id, record.state.sender_name.clone());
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
                if s.resume_operation_rows.values().any(|r| *r == row_id) {
                    return None;
                }
                s.resume_operation_rows.insert(id, row_id);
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
        let plan = self.update(|s| -> Result<ResumePlan, String> {
            if s.stopped {
                return Err("local sharing is stopped".into());
            }
            if s.cancels.contains_key(&row_id) {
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
                let plan = ResumePlan::Receive(record.address, record.state.clone());
                s.cancels.insert(row_id, cancel);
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
                                manager.mark_interrupted_incoming(row_id, address, state);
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
    pub fn forget_resume(&self, row_id: Uuid) {
        self.update(|s| {
            s.cancels.remove(&row_id);
            s.outgoing_resumes.retain(|_, r| r.row_id != row_id);
            let key = s
                .incoming_resumes
                .iter()
                .find(|(_, r)| r.row_id == row_id)
                .map(|(key, _)| key.clone());
            if let Some(key) = key {
                if let Some(record) = s.incoming_resumes.remove(&key) {
                    let _ = std::fs::remove_dir_all(&record.state.paths.0);
                }
            }
            if let Some(t) = s.snapshot.transfers.iter_mut().find(|t| t.id == row_id) {
                t.status = "cancelled".into();
                t.error = None;
                t.can_resume = false;
            }
        });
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
            s.outgoing_resumes.retain(|_, r| r.row_id != id);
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
        let interrupted = self.update(|s| {
            s.snapshot
                .transfers
                .iter()
                .any(|t| t.id == id && t.status == "interrupted")
        });
        if interrupted {
            self.forget_resume(id);
            return;
        }
        self.update(|s| {
            if let Some(tx) = s.cancels.remove(&id) {
                let _ = tx.send(());
            }
        });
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
    pub(super) fn begin_ftp_upload(&self, id: Uuid, name: &str) -> io::Result<oneshot::Receiver<()>> {
        let (cancel, cancellation) = oneshot::channel();
        self.update(|state| {
            if state.stopped {
                return Err(io::Error::new(std::io::ErrorKind::Interrupted, "DownDone closed"));
            }
            let transfers = &mut state.snapshot.transfers;
            let terminal_ftp = |transfer: &LanTransferInfo| {
                transfer.peer_id == "ftp"
                    && matches!(transfer.status.as_str(), "completed" | "cancelled" | "failed")
            };
            if transfers.iter().filter(|transfer| terminal_ftp(transfer)).count() >= 48 {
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
    pub fn shutdown(&self) {
        let (listener, browser, service_name, was_browsing, note_tasks) = self.update(|s| {
            s.stopped = true;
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
    }
}
fn best_address(addresses: &std::collections::HashSet<IpAddr>, port: u16) -> Option<SocketAddr> {
    let interfaces = if_addrs::get_if_addrs().ok()?;
    addresses
        .iter()
        .filter(|ip| network::same_subnet(**ip).unwrap_or(false))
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
}

#[cfg(test)]
mod tests {
    use super::*;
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
}
