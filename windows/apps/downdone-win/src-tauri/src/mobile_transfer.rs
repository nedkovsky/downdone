//! One local phone session serving an offline page and streaming HTTP transfers.
mod archive;
mod download;
mod upload;
mod websocket;

use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine};
use downdone_core::{
    downloads::DownloadManager,
    lan::{
        manager::{sanitize_device_name, LanShareManager},
        network,
        notes::{normalize_note_id, LanNote},
    },
};
use http_body_util::{combinators::UnsyncBoxBody, BodyExt, Full, Limited};
use hyper::{
    body::{Bytes, Incoming},
    header,
    server::conn::http1,
    service::service_fn,
    Method, Request, StatusCode,
};
use hyper_util::rt::{TokioIo, TokioTimer};
use ring::rand::{SecureRandom, SystemRandom};
use serde::{Deserialize, Serialize};
use std::{
    convert::Infallible,
    io::{self, ErrorKind},
    net::{IpAddr, SocketAddr, SocketAddrV4},
    path::PathBuf,
    sync::{
        atomic::{AtomicBool, AtomicUsize, Ordering},
        Arc, Mutex, Weak,
    },
    time::{Duration, Instant},
};
use tokio::{
    net::{TcpListener, TcpStream},
    sync::{watch, Semaphore},
    time::timeout,
};
use tokio_util::sync::CancellationToken;
use uuid::Uuid;

const PAGE: &[u8] = include_bytes!("../../../../../MobileTransfer/index.html");
const SCRIPT: &[u8] = include_bytes!("../../../../../MobileTransfer/app.js");
const STYLE: &[u8] = include_bytes!("../../../../../MobileTransfer/style.css");
const LOGO: &[u8] = include_bytes!("../../../../../DownDone/Resources/AppLogoUI.png");
const PAIR_WINDOW: Duration = Duration::from_secs(120);
const RECONNECT_WINDOW: Duration = Duration::from_secs(90);
const TRANSFER_TIMEOUT: Duration = Duration::from_secs(30);
const MAX_DOWNLOADS: usize = 16;
const MAX_CONNECTIONS: usize = 24;

type Body = UnsyncBoxBody<Bytes, io::Error>;
type Response = hyper::Response<Body>;

#[derive(Clone, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct MobileSnapshot {
    pub qr_url: Option<String>,
    pub peer_name: Option<String>,
    pub error: Option<String>,
}

#[derive(Clone)]
pub struct MobileTransfer {
    inner: Arc<Controller>,
}

struct Controller {
    bridge: Mutex<Option<Arc<Bridge>>>,
    events: watch::Sender<MobileSnapshot>,
    lan: LanShareManager,
    downloads: Arc<DownloadManager>,
    temporary: PathBuf,
}

#[derive(Clone, Default, Serialize)]
struct BrowserState {
    downloads: Vec<DownloadInfo>,
    upload: Option<UploadInfo>,
    notes: Vec<LanNote>,
}

#[derive(Deserialize)]
struct NoteBody {
    text: String,
}

#[derive(Clone, Serialize)]
struct DownloadInfo {
    id: Uuid,
    name: String,
    size: u64,
    image: bool,
    preview: bool,
}

#[derive(Clone, Serialize)]
struct UploadInfo {
    id: Uuid,
    name: String,
    size: u64,
    state: &'static str,
}

#[derive(Deserialize)]
struct PairRequest {
    name: String,
}

#[derive(Deserialize)]
struct FileOffer {
    name: String,
    size: u64,
}

struct Session {
    key: String,
    address: IpAddr,
    peer_name: String,
    downloads: Vec<(Uuid, Arc<archive::SharedFile>)>,
    upload: Option<Upload>,
    trusted_destination: Option<PathBuf>,
    last_activity: Instant,
}

struct Upload {
    info: UploadInfo,
    allowed_path: Option<PathBuf>,
    cancellation: CancellationToken,
    started: CancellationToken,
}

enum Pairing {
    Available { key: String, expires: Instant },
    Connected(Session),
}

struct Bridge {
    controller: Weak<Controller>,
    local: network::Subnet,
    host: String,
    origin: String,
    state: Mutex<Pairing>,
    events: watch::Sender<BrowserState>,
    shutdown: CancellationToken,
    tray_pairing: AtomicBool,
    active: AtomicUsize,
    sockets: Arc<Semaphore>,
    archive_slot: Semaphore,
}

fn token() -> io::Result<String> {
    let mut key = [0u8; 16];
    SystemRandom::new()
        .fill(&mut key)
        .map_err(|_| io::Error::other("Random generator unavailable"))?;
    Ok(URL_SAFE_NO_PAD.encode(key))
}

impl MobileTransfer {
    pub fn new(
        lan: LanShareManager,
        downloads: Arc<DownloadManager>,
        temporary: PathBuf,
    ) -> Self {
        Self {
            inner: Arc::new(Controller {
                bridge: Mutex::new(None),
                events: watch::channel(MobileSnapshot::default()).0,
                lan,
                downloads,
                temporary,
            }),
        }
    }

    pub fn remember_upload(&self, id: Uuid, destination: PathBuf) -> Result<bool, String> {
        let bridge = self.inner.bridge.lock().unwrap();
        let Some(bridge) = bridge.as_ref() else { return Ok(false) };
        let mut state = bridge.state.lock().unwrap();
        let Pairing::Connected(session) = &mut *state else { return Ok(false) };
        let Some(upload) = session.upload.as_ref().filter(|upload| upload.info.id == id) else {
            return Ok(false);
        };
        if upload.info.state != "waiting" || upload.cancellation.is_cancelled() {
            return Err("request expired".into());
        }
        self.inner.lan.accept_incoming(id, destination.clone(), false)?;
        session.trusted_destination = Some(destination);
        Ok(true)
    }

    pub fn subscribe(&self) -> watch::Receiver<MobileSnapshot> {
        self.inner.events.subscribe()
    }

    pub fn snapshot(&self) -> MobileSnapshot {
        self.inner.events.borrow().clone()
    }

    pub fn start(&self) -> io::Result<MobileSnapshot> {
        self.start_pairing(false)
    }

    pub fn start_from_tray(&self) -> MobileSnapshot {
        match self.start_pairing(true) {
            Ok(snapshot) => snapshot,
            Err(error) => {
                let snapshot = MobileSnapshot {
                    error: Some(error.to_string()),
                    ..MobileSnapshot::default()
                };
                if self.inner.bridge.lock().unwrap().is_none() {
                    self.inner.events.send_replace(snapshot.clone());
                }
                snapshot
            }
        }
    }

    fn start_pairing(&self, from_tray: bool) -> io::Result<MobileSnapshot> {
        let mut current = self.inner.bridge.lock().unwrap();
        if let Some(bridge) = current.as_ref() {
            if from_tray {
                bridge.tray_pairing.store(true, Ordering::Relaxed);
            }
            return Ok(self.snapshot());
        }
        let local = network::local_subnet()?;
        let listener = std::net::TcpListener::bind(SocketAddrV4::new(local.address, 0))?;
        listener.set_nonblocking(true)?;
        let listener = TcpListener::from_std(listener)?;
        let (bridge, snapshot) = Bridge::new(&self.inner, local, listener.local_addr()?)?;
        bridge.tray_pairing.store(from_tray, Ordering::Relaxed);
        *current = Some(bridge.clone());
        self.inner.events.send_replace(snapshot.clone());
        tokio::spawn(bridge.run(listener));
        Ok(snapshot)
    }

    pub fn stop(&self) {
        let mut current = self.inner.bridge.lock().unwrap();
        if let Some(bridge) = current.take() {
            bridge.shutdown.cancel();
        }
        self.inner.events.send_replace(MobileSnapshot::default());
    }

    pub fn stop_pairing(&self) {
        let mut current = self.inner.bridge.lock().unwrap();
        let Some(bridge) = current.as_ref() else {
            return;
        };
        if bridge.tray_pairing.load(Ordering::Relaxed) {
            return;
        }
        {
            let state = bridge.state.lock().unwrap();
            if matches!(*state, Pairing::Connected(_)) {
                return;
            }
            bridge.shutdown.cancel();
        }
        current.take();
        self.inner.events.send_replace(MobileSnapshot::default());
    }

    pub async fn send(&self, paths: Vec<PathBuf>) -> io::Result<()> {
        let bridge = self
            .inner
            .bridge
            .lock()
            .unwrap()
            .clone()
            .ok_or_else(|| io::Error::new(ErrorKind::NotConnected, "No phone connected"))?;
        let _preparing = bridge
            .archive_slot
            .try_acquire()
            .map_err(|_| io::Error::other("Another phone share is being prepared"))?;
        {
            let state = bridge.state.lock().unwrap();
            let Pairing::Connected(session) = &*state else {
                return Err(io::Error::new(
                    ErrorKind::NotConnected,
                    "No phone connected",
                ));
            };
            if session.downloads.len() >= MAX_DOWNLOADS {
                return Err(io::Error::other(
                    "This phone session has reached its share limit",
                ));
            }
        }
        let _activity = bridge.activity();
        let temporary = self.inner.temporary.clone();
        let shutdown = bridge.shutdown.clone();
        let shared =
            tokio::task::spawn_blocking(move || archive::prepare(&paths, &temporary, &shutdown))
                .await
                .map_err(io::Error::other)??;
        let mut state = bridge.state.lock().unwrap();
        let Pairing::Connected(session) = &mut *state else {
            return Err(io::Error::new(
                ErrorKind::NotConnected,
                "No phone connected",
            ));
        };
        if bridge.shutdown.is_cancelled() {
            return Err(io::Error::new(ErrorKind::Interrupted, "Phone disconnected"));
        }
        session.downloads.push((Uuid::new_v4(), Arc::new(shared)));
        bridge.publish(session);
        Ok(())
    }
}

struct Activity(Arc<Bridge>);

impl Drop for Activity {
    fn drop(&mut self) {
        self.0.touch();
        self.0.active.fetch_sub(1, Ordering::Relaxed);
    }
}

impl Bridge {
    fn new(
        controller: &Arc<Controller>,
        local: network::Subnet,
        address: SocketAddr,
    ) -> io::Result<(Arc<Self>, MobileSnapshot)> {
        let host = address.to_string();
        let origin = format!("http://{host}");
        let key = token()?;
        let snapshot = MobileSnapshot {
            qr_url: Some(format!("{origin}/m/{key}")),
            peer_name: None,
            error: None,
        };
        let bridge = Arc::new(Self {
            controller: Arc::downgrade(controller),
            local,
            host,
            origin,
            state: Mutex::new(Pairing::Available {
                key,
                expires: Instant::now() + PAIR_WINDOW,
            }),
            events: watch::channel(BrowserState::default()).0,
            shutdown: CancellationToken::new(),
            tray_pairing: AtomicBool::new(false),
            active: AtomicUsize::new(0),
            sockets: Arc::new(Semaphore::new(2)),
            archive_slot: Semaphore::new(1),
        });
        Ok((bridge, snapshot))
    }
    fn activity(self: &Arc<Self>) -> Activity {
        self.active.fetch_add(1, Ordering::Relaxed);
        Activity(self.clone())
    }

    fn touch(&self) {
        if let Pairing::Connected(session) = &mut *self.state.lock().unwrap() {
            session.last_activity = Instant::now();
        }
    }

    fn expire(&self) -> bool {
        let state = self.state.lock().unwrap();
        match &*state {
            Pairing::Available { expires, .. } if Instant::now() >= *expires => {
                self.shutdown.cancel();
                true
            }
            Pairing::Connected(session)
                if self.active.load(Ordering::Relaxed) == 0
                    && session.last_activity.elapsed() >= RECONNECT_WINDOW =>
            {
                self.shutdown.cancel();
                true
            }
            _ => false,
        }
    }

    async fn run(self: Arc<Self>, listener: TcpListener) {
        let mut clock = tokio::time::interval(Duration::from_secs(2));
        let connection_slots = Arc::new(Semaphore::new(MAX_CONNECTIONS));
        let error = loop {
            tokio::select! {
                accepted = listener.accept() => match accepted {
                    Ok((socket, peer)) if self.local.contains(peer.ip()) => {
                        if let Ok(permit) = connection_slots.clone().try_acquire_owned() {
                            let bridge = self.clone();
                            tokio::spawn(async move {
                                let _permit = permit;
                                bridge.serve(socket, peer).await;
                            });
                        }
                    }
                    Ok(_) => {}
                    Err(_) => break Some("The local phone connection stopped unexpectedly."),
                },
                _ = clock.tick() => if self.expire() { break None },
                _ = self.shutdown.cancelled() => break None,
            }
        };
        drop(listener);
        self.shutdown.cancel();
        if let Some(controller) = self.controller.upgrade() {
            let mut current = controller.bridge.lock().unwrap();
            if current
                .as_ref()
                .is_some_and(|bridge| Arc::ptr_eq(bridge, &self))
            {
                let unpaired = matches!(*self.state.lock().unwrap(), Pairing::Available { .. });
                let error = error.or(if unpaired {
                    Some("The QR code expired. Open a new one to connect.")
                } else {
                    None
                });
                *current = None;
                controller.events.send_replace(MobileSnapshot {
                    error: error.map(str::to_owned),
                    ..MobileSnapshot::default()
                });
            }
        }
    }

    async fn serve(self: Arc<Self>, socket: TcpStream, peer: SocketAddr) {
        let _ = socket.set_nodelay(true);
        let bridge = self.clone();
        let service = service_fn(move |request| {
            let bridge = bridge.clone();
            async move { Ok::<_, Infallible>(bridge.route(request, peer.ip()).await) }
        });
        let mut builder = http1::Builder::new();
        builder
            .keep_alive(false)
            .timer(TokioTimer::new())
            .header_read_timeout(Duration::from_secs(6))
            .max_headers(40)
            .max_buf_size(16 * 1024);
        let connection = builder
            .serve_connection(TokioIo::new(socket), service)
            .with_upgrades();
        tokio::select! {
            _ = connection => {},
            _ = self.shutdown.cancelled() => {},
        }
    }

    fn publish(&self, session: &Session) {
        let notes = self
            .controller
            .upgrade()
            .map(|c| c.lan.notes())
            .unwrap_or_default();
        self.events.send_replace(BrowserState {
            downloads: session
                .downloads
                .iter()
                .map(|(id, file)| DownloadInfo {
                    id: *id,
                    name: file.name.clone(),
                    size: file.size,
                    image: file.image_type.is_some(),
                    preview: file.image_type.is_some() && file.size <= archive::MAX_PREVIEW_BYTES,
                })
                .collect(),
            upload: session.upload.as_ref().map(|upload| upload.info.clone()),
            notes,
        });
    }

    fn publish_current(&self) {
        let state = self.state.lock().unwrap();
        if let Pairing::Connected(session) = &*state {
            self.publish(session);
        }
    }

    pub(super) fn lan_subscribe(&self) -> Option<watch::Receiver<downdone_core::lan::manager::LanSnapshot>> {
        self.controller.upgrade().map(|c| c.lan.subscribe())
    }

    fn authorize(&self, key: &str, peer: IpAddr) -> bool {
        if self.shutdown.is_cancelled() {
            return false;
        }
        let mut state = self.state.lock().unwrap();
        let Pairing::Connected(session) = &mut *state else {
            return false;
        };
        if key != session.key || peer != session.address {
            return false;
        }
        session.last_activity = Instant::now();
        true
    }

    async fn route(self: Arc<Self>, request: Request<Incoming>, peer: IpAddr) -> Response {
        if !header_is(&request, "host", &self.host)
            || request.uri().authority().is_some()
            || request.uri().query().is_some()
            || self.shutdown.is_cancelled()
        {
            return empty(StatusCode::NOT_FOUND);
        }
        let path = request.uri().path().to_owned();
        let parts: Vec<_> = path.trim_start_matches('/').split('/').take(6).collect();
        let method = request.method().clone();
        let same_origin = request
            .headers()
            .get(header::ORIGIN)
            .is_some_and(|origin| origin.as_bytes() == self.origin.as_bytes());
        match (&method, parts.as_slice()) {
            (&Method::GET, ["mobile", "app.js"]) => asset(SCRIPT, "text/javascript; charset=utf-8"),
            (&Method::GET, ["mobile", "style.css"]) => asset(STYLE, "text/css; charset=utf-8"),
            (&Method::GET, ["mobile", "logo.png"]) => asset(LOGO, "image/png"),
            (&Method::GET, ["phone"]) => self.page(),
            (&Method::GET, ["m", key]) => {
                let state = self.state.lock().unwrap();
                if matches!(&*state, Pairing::Available { key: expected, expires } if key == expected && Instant::now() < *expires)
                {
                    self.page()
                } else {
                    empty(StatusCode::NOT_FOUND)
                }
            }
            (&Method::POST, ["m", key]) if same_origin => self.pair(key, peer, request).await,
            (_, ["s", key, action, rest @ ..]) if self.authorize(key, peer) => {
                match (&method, *action, rest) {
                    (&Method::GET, "events", []) if same_origin => {
                        websocket::upgrade(request, self)
                    }
                    (&Method::GET | &Method::HEAD, "download" | "preview", [id]) => {
                        self.download(request, id, *action == "preview").await
                    }
                    (&Method::POST, "offer", []) if same_origin => self.offer(request).await,
                    (&Method::PUT, "upload", [id]) if same_origin => self.upload(request, id).await,
                    (&Method::DELETE, "upload", [id]) if same_origin => self.cancel_upload(id),
                    (&Method::POST, "notes", []) if same_origin => self.add_note(request).await,
                    (&Method::DELETE, "notes", [id]) if same_origin => self.delete_note(id),
                    (&Method::POST, "disconnect", []) if same_origin => {
                        // Let the acknowledgement leave the connection before stopping the listener.
                        let shutdown = self.shutdown.clone();
                        tokio::spawn(async move {
                            tokio::time::sleep(Duration::from_millis(100)).await;
                            shutdown.cancel();
                        });
                        empty(StatusCode::NO_CONTENT)
                    }
                    _ => empty(StatusCode::NOT_FOUND),
                }
            }
            _ => empty(StatusCode::NOT_FOUND),
        }
    }

    fn page(&self) -> Response {
        let mut response = asset(PAGE, "text/html; charset=utf-8");
        let csp = format!("default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self'; connect-src 'self' ws://{}; base-uri 'none'; frame-ancestors 'none'; form-action 'none'", self.host);
        response
            .headers_mut()
            .insert(header::CONTENT_SECURITY_POLICY, csp.parse().unwrap());
        response
    }

    async fn pair(&self, key: &str, peer: IpAddr, request: Request<Incoming>) -> Response {
        let Some(payload) = read_json::<PairRequest>(request).await else {
            return empty(StatusCode::BAD_REQUEST);
        };
        let Ok(session) = token() else {
            return empty(StatusCode::INTERNAL_SERVER_ERROR);
        };
        let peer_name = sanitize_device_name(&payload.name);
        let Some(controller) = self.controller.upgrade() else {
            return empty(StatusCode::SERVICE_UNAVAILABLE);
        };
        {
            let current = controller.bridge.lock().unwrap();
            if !current
                .as_ref()
                .is_some_and(|bridge| std::ptr::eq::<Bridge>(&**bridge, self))
            {
                return empty(StatusCode::NOT_FOUND);
            }
            let mut state = self.state.lock().unwrap();
            if self.shutdown.is_cancelled()
                || !matches!(&*state, Pairing::Available { key: expected, expires }
                if key == expected && Instant::now() < *expires)
            {
                return empty(StatusCode::NOT_FOUND);
            }
            *state = Pairing::Connected(Session {
                key: session.clone(),
                address: peer,
                peer_name: peer_name.clone(),
                downloads: Vec::new(),
                upload: None,
                trusted_destination: None,
                last_activity: Instant::now(),
            });
            if let Pairing::Connected(connected) = &*state {
                self.publish(connected);
            }
            controller.events.send_replace(MobileSnapshot {
                qr_url: None,
                peer_name: Some(peer_name),
                error: None,
            });
        }
        json(&serde_json::json!({ "session": session }))
    }

    async fn add_note(&self, request: Request<Incoming>) -> Response {
        let Some(payload) = read_json_limited::<NoteBody>(request, 24_576).await else {
            return empty(StatusCode::BAD_REQUEST);
        };
        let Some(controller) = self.controller.upgrade() else {
            return empty(StatusCode::SERVICE_UNAVAILABLE);
        };
        let peer_name = {
            let state = self.state.lock().unwrap();
            match &*state {
                Pairing::Connected(session) => session.peer_name.clone(),
                _ => return empty(StatusCode::FORBIDDEN),
            }
        };
        match controller.lan.add_mobile_note(&payload.text, &peer_name) {
            Ok(note) => {
                self.publish_current();
                let body = serde_json::to_value(note).unwrap_or_default();
                let mut res = json(&body);
                *res.status_mut() = StatusCode::CREATED;
                res
            }
            Err(error) if error.contains("Maximum") => empty(StatusCode::CONFLICT),
            Err(_) => empty(StatusCode::BAD_REQUEST),
        }
    }

    fn delete_note(&self, raw_id: &str) -> Response {
        let Some(note_id) = normalize_note_id(raw_id) else {
            return empty(StatusCode::BAD_REQUEST);
        };
        let Some(controller) = self.controller.upgrade() else {
            return empty(StatusCode::SERVICE_UNAVAILABLE);
        };
        let _ = controller.lan.delete_mobile_note(&note_id);
        self.publish_current();
        empty(StatusCode::NO_CONTENT)
    }
}

fn id_matches(expected: Uuid, raw: &str) -> bool {
    Uuid::parse_str(raw).is_ok_and(|actual| actual == expected)
}

fn header_is(request: &Request<Incoming>, name: &'static str, expected: &str) -> bool {
    let mut all = request.headers().get_all(name).iter();
    all.next()
        .is_some_and(|value| value.as_bytes().eq_ignore_ascii_case(expected.as_bytes()))
        && all.next().is_none()
}

async fn read_json<T: serde::de::DeserializeOwned>(request: Request<Incoming>) -> Option<T> {
    read_json_limited(request, 2048).await
}

async fn read_json_limited<T: serde::de::DeserializeOwned>(
    request: Request<Incoming>,
    limit: usize,
) -> Option<T> {
    if !header_is(&request, "content-type", "application/json") {
        return None;
    }
    let data = timeout(
        Duration::from_secs(5),
        Limited::new(request.into_body(), limit).collect(),
    )
    .await
    .ok()?
    .ok()?
    .to_bytes();
    serde_json::from_slice(&data).ok()
}

fn response(status: StatusCode, body: Body) -> Response {
    hyper::Response::builder()
        .status(status)
        .header(header::CACHE_CONTROL, "no-store")
        .header(header::REFERRER_POLICY, "strict-origin")
        .header(header::X_CONTENT_TYPE_OPTIONS, "nosniff")
        .header(header::X_FRAME_OPTIONS, "DENY")
        .header("cross-origin-resource-policy", "same-origin")
        .body(body)
        .unwrap()
}

fn full(bytes: Bytes) -> Body {
    Full::new(bytes)
        .map_err(|error| match error {})
        .boxed_unsync()
}
fn empty(status: StatusCode) -> Response {
    response(status, full(Bytes::new()))
}
fn asset(contents: &'static [u8], mime: &'static str) -> Response {
    let mut response = response(StatusCode::OK, full(Bytes::from_static(contents)));
    response
        .headers_mut()
        .insert(header::CONTENT_TYPE, mime.parse().unwrap());
    response
}
fn json(contents: &serde_json::Value) -> Response {
    let mut response = response(StatusCode::OK, full(Bytes::from(contents.to_string())));
    response
        .headers_mut()
        .insert(header::CONTENT_TYPE, "application/json".parse().unwrap());
    response
}

#[cfg(test)]
mod tests;
