use super::{
    manager::{attempt, LanShareManager},
    network::{local_subnet, Subnet},
    staging::{validate_component, Staging},
};
use crate::{
    downloads::DownloadManager,
    models::download_job::{DownloadEngineKind, DownloadStatus, LinkResourceType},
    platform::SecretStore,
};
use base64::{engine::general_purpose::STANDARD, Engine};
use image::{
    codecs::jpeg::{JpegDecoder, JpegEncoder},
    DynamicImage, ImageDecoder,
};
use ring::rand::{SecureRandom, SystemRandom};
use serde::Serialize;
use std::{
    collections::{HashMap, VecDeque},
    fs,
    io::{self, Cursor, ErrorKind, Read},
    net::{Ipv4Addr, SocketAddrV4},
    path::{Path, PathBuf},
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};
use tokio::{
    io::{AsyncBufRead, AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader},
    net::{TcpListener, TcpSocket, TcpStream},
    sync::oneshot,
    task::{JoinHandle, JoinSet},
    time::timeout,
};
use tokio_util::sync::CancellationToken;
use uuid::Uuid;

#[cfg(test)]
mod tests;

const PORT: u16 = 2121;
const USERNAME: &str = "downdone";
const CONTROL_IDLE: Duration = Duration::from_secs(180);
const DATA_IDLE: Duration = Duration::from_secs(60);
const DATA_CONNECT: Duration = Duration::from_secs(20);
const PASSWORD_ID: Uuid = Uuid::from_u128(0x3cb02668_a215_48b3_a5c1_945ed86c1ef3);

#[derive(Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct FtpSettings {
    session_id: Uuid,
    host: Ipv4Addr,
    port: u16,
    username: &'static str,
    password: String,
    destination: PathBuf,
}

#[derive(Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct FtpPhotoPreview {
    session_id: Uuid,
    name: String,
    data_url: String,
}

#[derive(Default)]
struct PhotoPreview {
    queue: Mutex<PhotoQueue>,
    on_change: Option<Box<dyn Fn() + Send + Sync>>,
}

#[derive(Default)]
struct PhotoQueue {
    latest: Option<FtpPhotoPreview>,
    pending: VecDeque<PathBuf>,
    working: bool,
}

impl PhotoPreview {
    fn enqueue(self: &Arc<Self>, stop: &CancellationToken, session_id: Uuid, path: PathBuf) {
        let Some(ext) = path.extension().and_then(|part| part.to_str()) else {
            return;
        };
        if !ext.eq_ignore_ascii_case("jpg") && !ext.eq_ignore_ascii_case("jpeg") {
            return;
        }
        let mut queue = self.queue.lock().unwrap();
        // Bound the backlog during camera bursts. Previews never delay FTP acknowledgements.
        if queue.pending.len() == 4 {
            queue.pending.pop_front();
        }
        queue.pending.push_back(path);
        if !queue.working {
            queue.working = true;
            let previews = Arc::clone(self);
            let stop = stop.clone();
            tokio::task::spawn_blocking(move || previews.load_queued(stop, session_id));
        }
    }

    fn load_queued(&self, stop: CancellationToken, session_id: Uuid) {
        loop {
            let path = {
                let mut queue = self.queue.lock().unwrap();
                if stop.is_cancelled() {
                    queue.pending.clear();
                }
                match queue.pending.pop_front() {
                    Some(path) => path,
                    None => {
                        queue.working = false;
                        return;
                    }
                }
            };
            if let Some(photo) = photo_thumbnail(session_id, &path) {
                if !stop.is_cancelled() {
                    self.queue.lock().unwrap().latest = Some(photo);
                    if let Some(notify) = &self.on_change {
                        notify();
                    }
                }
            }
        }
    }
}

pub struct FtpReceiver {
    secrets: Arc<dyn SecretStore>,
    running: Mutex<Option<Running>>,
}

struct Running {
    server: Arc<Server>,
    task: JoinHandle<()>,
}

struct Server {
    configuration: Mutex<Configuration>,
    stop: CancellationToken,
    lan: LanShareManager,
    downloads: Arc<DownloadManager>,
    photo: Arc<PhotoPreview>,
}

struct Configuration {
    settings: FtpSettings,
    clients: CancellationToken,
    login_attempts: HashMap<Ipv4Addr, VecDeque<Instant>>,
}

impl Configuration {
    fn new(settings: FtpSettings, stop: &CancellationToken) -> Self {
        Self {
            settings,
            clients: stop.child_token(),
            login_attempts: HashMap::new(),
        }
    }
}

impl FtpReceiver {
    pub fn new(secrets: Arc<dyn SecretStore>) -> Self {
        Self {
            secrets,
            running: Mutex::new(None),
        }
    }

    pub fn snapshot(&self) -> Option<FtpSettings> {
        self.running
            .lock()
            .unwrap()
            .as_ref()
            .filter(|running| !running.task.is_finished())
            .map(|running| running.server.snapshot())
    }

    pub fn latest_photo(&self) -> Option<FtpPhotoPreview> {
        self.running
            .lock()
            .unwrap()
            .as_ref()
            .filter(|running| !running.task.is_finished())
            .and_then(|running| running.server.photo.queue.lock().unwrap().latest.clone())
    }

    pub fn set_password(&self, password: String) -> io::Result<Option<FtpSettings>> {
        if !(6..=64).contains(&password.len())
            || !password.bytes().all(|byte| byte.is_ascii_graphic())
        {
            return Err(io::Error::new(
                ErrorKind::InvalidInput,
                "Use 6–64 ASCII characters without spaces.",
            ));
        }
        let running = self.running.lock().unwrap();
        self.secrets
            .save_token(&password, PASSWORD_ID)
            .map_err(io::Error::other)?;
        Ok(running
            .as_ref()
            .filter(|entry| !entry.task.is_finished())
            .map(|entry| entry.server.set_password(password)))
    }

    pub fn set_destination(&self, destination: &Path) -> io::Result<FtpSettings> {
        let running = self.running.lock().unwrap();
        let entry = running
            .as_ref()
            .filter(|entry| !entry.task.is_finished())
            .ok_or_else(|| io::Error::new(ErrorKind::NotConnected, "FTP is not running"))?;
        let destination = validated_destination(destination)?;
        let mut configuration = entry.server.configuration.lock().unwrap();
        configuration.settings.destination = destination;
        Ok(configuration.settings.clone())
    }

    fn saved_password(&self) -> io::Result<String> {
        if let Some(password) = self
            .secrets
            .read_token(PASSWORD_ID)
            .map_err(io::Error::other)?
        {
            return Ok(password);
        }
        let password = generate_pin()?;
        self.secrets
            .save_token(&password, PASSWORD_ID)
            .map_err(io::Error::other)?;
        Ok(password)
    }

    pub fn start(
        &self,
        destination: &Path,
        lan: LanShareManager,
        downloads: Arc<DownloadManager>,
        on_photo_change: impl Fn() + Send + Sync + 'static,
    ) -> io::Result<FtpSettings> {
        let mut running = self.running.lock().unwrap();
        if let Some(current) = running.as_ref().filter(|entry| !entry.task.is_finished()) {
            return Ok(current.server.snapshot());
        }
        let subnet = local_subnet()?;
        let destination = validated_destination(destination)?;
        let listener = std::net::TcpListener::bind(SocketAddrV4::new(subnet.address, PORT))?;
        listener.set_nonblocking(true)?;
        let listener = TcpListener::from_std(listener)?;
        let settings = FtpSettings {
            session_id: Uuid::new_v4(),
            host: subnet.address,
            port: PORT,
            username: USERNAME,
            password: self.saved_password()?,
            destination,
        };
        let stop = CancellationToken::new();
        let server = Arc::new(Server {
            configuration: Mutex::new(Configuration::new(settings.clone(), &stop)),
            stop: stop.clone(),
            lan,
            downloads,
            photo: Arc::new(PhotoPreview {
                on_change: Some(Box::new(on_photo_change)),
                ..PhotoPreview::default()
            }),
        });
        let task = tokio::spawn(server.clone().run(listener, subnet));
        *running = Some(Running { server, task });
        Ok(settings)
    }

    pub fn stop(&self) -> Option<JoinHandle<()>> {
        let running = self.running.lock().unwrap().take()?;
        running.server.stop.cancel();
        Some(running.task)
    }
}

impl Drop for FtpReceiver {
    fn drop(&mut self) {
        self.stop();
    }
}

impl Server {
    fn snapshot(&self) -> FtpSettings {
        self.configuration.lock().unwrap().settings.clone()
    }

    fn set_password(&self, password: String) -> FtpSettings {
        let mut configuration = self.configuration.lock().unwrap();
        if configuration.settings.password != password {
            configuration.settings.password = password;
            configuration.clients.cancel();
            configuration.clients = self.stop.child_token();
            configuration.login_attempts.clear();
        }
        configuration.settings.clone()
    }

    fn authenticate(
        &self,
        user: bool,
        password: &str,
        peer: Ipv4Addr,
        session: &CancellationToken,
    ) -> Option<bool> {
        let mut configuration = self.configuration.lock().unwrap();
        if session.is_cancelled()
            || !attempt(&mut configuration.login_attempts, peer, Instant::now())
        {
            return None;
        }
        let matches = user && password_matches(password, &configuration.settings.password);
        if matches {
            configuration.login_attempts.remove(&peer);
        }
        Some(matches)
    }

    async fn run(self: Arc<Self>, listener: TcpListener, subnet: Subnet) {
        let mut sessions = JoinSet::new();
        loop {
            tokio::select! {
                _ = self.stop.cancelled() => break,
                _ = sessions.join_next(), if !sessions.is_empty() => {}
                accepted = listener.accept() => {
                    let Ok((stream, peer)) = accepted else { break };
                    if sessions.len() < 4 && subnet.contains(peer.ip()) {
                        let std::net::IpAddr::V4(address) = peer.ip() else { continue };
                        sessions.spawn({
                            let server = self.clone();
                            async move { let _ = server.session(stream, address).await; }
                        });
                    }
                }
            }
        }
        drop(listener);
        self.stop.cancel();
        while sessions.join_next().await.is_some() {}
    }

    async fn session(&self, stream: TcpStream, peer: Ipv4Addr) -> io::Result<()> {
        let (host, session) = {
            let configuration = self.configuration.lock().unwrap();
            (configuration.settings.host, configuration.clients.clone())
        };
        let mut control = BufReader::new(stream);
        reply(&mut control, "220 DownDone FTP ready").await?;
        let mut user = false;
        let mut authenticated = false;
        let mut failures = 0;
        let mut data = None;
        loop {
            let line = tokio::select! {
                biased;
                _ = session.cancelled() => return Ok(()),
                line = timeout(CONTROL_IDLE, command(&mut control)) => line??,
            };
            let (verb, argument) = line.split_once(' ').unwrap_or((&line, ""));
            let verb = verb.to_ascii_uppercase();
            let response = match verb.as_str() {
                "QUIT" => return reply(&mut control, "221 Goodbye").await,
                "USER" => {
                    data = None;
                    authenticated = false;
                    user = argument.eq_ignore_ascii_case(USERNAME);
                    "331 Password required"
                }
                "PASS" => {
                    let Some(matches) = self.authenticate(user, argument, peer, &session) else {
                        return reply(
                            &mut control,
                            "421 Too many login attempts. Try again later.",
                        )
                        .await;
                    };
                    authenticated = matches;
                    if authenticated {
                        "230 Logged in"
                    } else {
                        data = None;
                        failures += 1;
                        tokio::select! {
                            _ = session.cancelled() => return Ok(()),
                            _ = tokio::time::sleep(Duration::from_secs(1)) => {}
                        }
                        if failures == 3 {
                            return reply(&mut control, "421 Too many login attempts").await;
                        }
                        "530 Login incorrect"
                    }
                }
                "SYST" => "215 UNIX Type: L8",
                "FEAT" => "211-Features\r\n EPSV\r\n EPRT\r\n UTF8\r\n211 End",
                "NOOP" => "200 OK",
                "AUTH" => "502 TLS unavailable",
                "OPTS" if argument.eq_ignore_ascii_case("UTF8 ON") => "200 UTF-8 enabled",
                _ if !authenticated => "530 Log in first",
                "PWD" | "XPWD" => "257 \"/\"",
                "CWD" | "XCWD" if matches!(argument, "/" | ".") => "250 Directory changed",
                "CDUP" | "XCUP" => "250 Directory changed",
                "TYPE" if matches!(argument.to_ascii_uppercase().as_str(), "I" | "A" | "L 8") => {
                    "200 Type accepted"
                }
                "MODE" if argument.eq_ignore_ascii_case("S") => "200 Stream mode",
                "STRU" if argument.eq_ignore_ascii_case("F") => "200 File structure",
                "CWD" | "XCWD" | "SIZE" | "MDTM" => "550 File or directory unavailable",
                "PASV" | "EPSV" => {
                    data = None;
                    if verb == "EPSV" && !matches!(argument, "" | "1") {
                        reply(&mut control, "522 Use IPv4 (1)").await?;
                        continue;
                    }
                    let Ok(listener) = TcpListener::bind(SocketAddrV4::new(host, 0)).await else {
                        reply(&mut control, "425 Could not listen for data").await?;
                        continue;
                    };
                    let port = listener.local_addr()?.port();
                    let message = if verb == "EPSV" {
                        format!("229 Entering Extended Passive Mode (|||{port}|)")
                    } else {
                        let [a, b, c, d] = host.octets();
                        format!(
                            "227 Entering Passive Mode ({a},{b},{c},{d},{},{})",
                            port / 256,
                            port % 256
                        )
                    };
                    data = Some(DataEndpoint::Passive(listener));
                    reply(&mut control, &message).await?;
                    continue;
                }
                "PORT" | "EPRT" => {
                    data = active_port(&verb, argument, peer).map(DataEndpoint::Active);
                    if data.is_some() {
                        "200 Data port accepted"
                    } else {
                        "501 Invalid data endpoint"
                    }
                }
                "ABOR" => {
                    data = None;
                    "225 No transfer in progress"
                }
                "STOR" | "LIST" | "NLST" => {
                    let name = if verb == "STOR" {
                        let name = argument.strip_prefix('/').unwrap_or(argument);
                        if validate_component(name).is_err() {
                            reply(&mut control, "553 Invalid upload name").await?;
                            continue;
                        }
                        Some(name)
                    } else {
                        None
                    };
                    let Some(endpoint) = data.take() else {
                        reply(&mut control, "425 Set a data endpoint first").await?;
                        continue;
                    };
                    reply(&mut control, "150 Opening data connection").await?;
                    let opened = tokio::select! {
                        biased;
                        _ = session.cancelled() => return Ok(()),
                        opened = timeout(DATA_CONNECT, endpoint.open(host, peer)) => opened,
                    };
                    let Ok(Ok(socket)) = opened else {
                        reply(&mut control, "425 Could not open data connection").await?;
                        continue;
                    };
                    if let Some(name) = name {
                        self.store(name, socket, &session).await
                    } else {
                        drop(socket);
                        "226 Transfer complete"
                    }
                }
                _ => "502 Command not supported",
            };
            reply(&mut control, response).await?;
        }
    }

    async fn store(
        &self,
        name: &str,
        socket: TcpStream,
        session: &CancellationToken,
    ) -> &'static str {
        let (destination, session_id) = {
            let configuration = self.configuration.lock().unwrap();
            if session.is_cancelled() {
                return "530 Reconnect to log in";
            }
            (
                configuration.settings.destination.clone(),
                configuration.settings.session_id,
            )
        };
        let id = Uuid::new_v4();
        let Ok(cancel) = self.lan.begin_ftp_upload(id, name) else {
            return "451 Receiver unavailable";
        };
        let result = self.receive(id, name, destination, socket, cancel).await;
        let reply = match &result {
            Ok((path, bytes)) => {
                self.downloads.update_external_job(id, |job| {
                    let bytes = *bytes as i64;
                    job.persisted.name = path.file_name().unwrap().to_string_lossy().into_owned();
                    job.persisted.local_path = path.to_string_lossy().into_owned();
                    job.persisted.resource_type = LinkResourceType::File;
                    job.persisted.provider_id = "lan-share".into();
                    job.persisted.provider_label = Some("FTP".into());
                    job.persisted.engine_id = DownloadEngineKind::LanShare;
                    job.persisted.expected_size = Some(bytes);
                    job.persisted.total_bytes = Some(bytes);
                    job.persisted.bytes_downloaded = bytes;
                    job.persisted.status = DownloadStatus::Completed;
                    job.persisted.completed_at = Some(chrono::Utc::now());
                });
                "226 Transfer complete"
            }
            Err(error)
                if matches!(
                    error.kind(),
                    ErrorKind::Interrupted
                        | ErrorKind::TimedOut
                        | ErrorKind::ConnectionAborted
                        | ErrorKind::ConnectionReset
                        | ErrorKind::UnexpectedEof
                ) =>
            {
                "426 Transfer interrupted"
            }
            Err(_) => "451 Could not save upload",
        };
        let photo_path = result.as_ref().ok().map(|(path, _)| path.clone());
        self.lan
            .finish_received_file(id, result.map(|(path, _)| path));
        if let Some(path) = photo_path {
            self.photo.enqueue(&self.stop, session_id, path);
        }
        reply
    }

    async fn receive(
        &self,
        id: Uuid,
        name: &str,
        destination: PathBuf,
        mut socket: TcpStream,
        mut cancel: oneshot::Receiver<()>,
    ) -> io::Result<(PathBuf, u64)> {
        let filename = name.to_owned();
        let (staging, file) = tokio::task::spawn_blocking(move || {
            let staging = Staging::new(&destination)?;
            let file = staging.create_file(&filename)?;
            Ok::<_, io::Error>((staging, file))
        })
        .await
        .map_err(io::Error::other)??;
        let mut file = tokio::fs::File::from_std(file);
        let mut buffer = vec![0; 128 * 1024];
        let mut bytes = 0u64;
        let mut last_update = Instant::now();
        loop {
            let count = tokio::select! {
                biased;
                _ = self.stop.cancelled() => return Err(cancelled()),
                _ = &mut cancel => return Err(cancelled()),
                read = timeout(DATA_IDLE, socket.read(&mut buffer)) => read??,
            };
            if count == 0 {
                break;
            }
            bytes = bytes
                .checked_add(count as u64)
                .filter(|n| *n <= i64::MAX as u64)
                .ok_or_else(|| io::Error::other("FTP upload exceeds the maximum file size"))?;
            file.write_all(&buffer[..count]).await?;
            if last_update.elapsed() >= Duration::from_millis(150) {
                self.lan.received_file_progress(id, bytes, 0, name);
                last_update = Instant::now();
            }
        }
        drop(socket);
        file.sync_all().await?;
        drop(file);
        if self.stop.is_cancelled()
            || !matches!(cancel.try_recv(), Err(oneshot::error::TryRecvError::Empty))
        {
            return Err(cancelled());
        }
        let filename = name.to_owned();
        let path = tokio::task::spawn_blocking(move || staging.publish(&filename, false))
            .await
            .map_err(io::Error::other)??;
        self.lan.received_file_progress(id, bytes, bytes, name);
        Ok((path, bytes))
    }
}

fn photo_thumbnail(session_id: Uuid, path: &Path) -> Option<FtpPhotoPreview> {
    const MAX_FILE_BYTES: u64 = 64 * 1024 * 1024;
    const MAX_PIXELS: u64 = 70_000_000;
    let mut options = fs::OpenOptions::new();
    options.read(true);
    #[cfg(windows)]
    {
        use std::os::windows::fs::OpenOptionsExt;
        use windows_sys::Win32::Storage::FileSystem::FILE_FLAG_OPEN_REPARSE_POINT;
        options.custom_flags(FILE_FLAG_OPEN_REPARSE_POINT);
    }
    let file = options.open(path).ok()?;
    let metadata = file.metadata().ok()?;
    if !metadata.is_file() || metadata.len() > MAX_FILE_BYTES {
        return None;
    }
    let mut bytes = Vec::with_capacity(metadata.len() as usize);
    file.take(MAX_FILE_BYTES + 1).read_to_end(&mut bytes).ok()?;
    if bytes.len() as u64 != metadata.len() || !bytes.ends_with(&[0xff, 0xd9]) {
        return None;
    }
    let mut decoder = JpegDecoder::new(Cursor::new(bytes)).ok()?;
    let (width, height) = decoder.dimensions();
    if width == 0 || height == 0 || u64::from(width) * u64::from(height) > MAX_PIXELS {
        return None;
    }
    let orientation = decoder.orientation().ok()?;
    let image = DynamicImage::from_decoder(decoder).ok()?;
    let mut thumbnail = image.thumbnail(1280, 1280);
    thumbnail.apply_orientation(orientation);
    let mut jpeg = Vec::new();
    JpegEncoder::new_with_quality(&mut jpeg, 85)
        .encode_image(&thumbnail)
        .ok()?;
    Some(FtpPhotoPreview {
        session_id,
        name: path.file_name()?.to_string_lossy().into_owned(),
        data_url: format!("data:image/jpeg;base64,{}", STANDARD.encode(jpeg)),
    })
}

enum DataEndpoint {
    Passive(TcpListener),
    Active(u16),
}

impl DataEndpoint {
    async fn open(self, local: Ipv4Addr, peer: Ipv4Addr) -> io::Result<TcpStream> {
        match self {
            Self::Passive(listener) => loop {
                let (stream, address) = listener.accept().await?;
                if address.ip() == peer {
                    return Ok(stream);
                }
            },
            Self::Active(port) => {
                let socket = TcpSocket::new_v4()?;
                socket.bind(SocketAddrV4::new(local, 0).into())?;
                socket.connect(SocketAddrV4::new(peer, port).into()).await
            }
        }
    }
}

fn active_port(verb: &str, argument: &str, peer: Ipv4Addr) -> Option<u16> {
    let (address, port) = if verb == "PORT" {
        let parts: Vec<u8> = argument
            .split(',')
            .map(str::parse)
            .collect::<Result<_, _>>()
            .ok()?;
        let [a, b, c, d, hi, lo]: [u8; 6] = parts.try_into().ok()?;
        (Ipv4Addr::new(a, b, c, d), u16::from_be_bytes([hi, lo]))
    } else {
        let delimiter = argument.chars().next().filter(|c| c.is_ascii_graphic())?;
        let mut fields = argument.split(delimiter);
        match (
            fields.next(),
            fields.next(),
            fields.next(),
            fields.next(),
            fields.next(),
            fields.next(),
        ) {
            (Some(""), Some("1"), Some(address), Some(port), Some(""), None) => {
                (address.parse().ok()?, port.parse().ok()?)
            }
            _ => return None,
        }
    };
    (address == peer && port >= 1024).then_some(port)
}

fn password_matches(argument: &str, password: &str) -> bool {
    argument.len() == password.len()
        && argument
            .bytes()
            .zip(password.bytes())
            .fold(0, |difference, (left, right)| difference | (left ^ right))
            == 0
}

fn validated_destination(destination: &Path) -> io::Result<PathBuf> {
    let destination = dunce::canonicalize(destination)?;
    drop(Staging::new(&destination)?);
    Ok(destination)
}

fn generate_pin() -> io::Result<String> {
    const COUNT: u32 = 900_000;
    let random = SystemRandom::new();
    loop {
        let mut bytes = [0; 4];
        random
            .fill(&mut bytes)
            .map_err(|_| io::Error::other("Random generator unavailable"))?;
        let value = u32::from_ne_bytes(bytes);
        if value < u32::MAX - u32::MAX % COUNT {
            return Ok((100_000 + value % COUNT).to_string());
        }
    }
}

async fn command(reader: &mut (impl AsyncBufRead + Unpin)) -> io::Result<String> {
    let mut line = Vec::new();
    loop {
        let buffer = reader.fill_buf().await?;
        if buffer.is_empty() {
            return Err(io::Error::new(
                ErrorKind::UnexpectedEof,
                "FTP control connection closed",
            ));
        }
        let newline = buffer.iter().position(|byte| *byte == b'\n');
        let count = newline.map_or(buffer.len(), |index| index + 1);
        if line.len() + count > 1024 {
            return Err(io::Error::new(
                ErrorKind::InvalidData,
                "FTP command too long",
            ));
        }
        line.extend_from_slice(&buffer[..count]);
        reader.consume(count);
        if newline.is_some() {
            let line = line.strip_suffix(b"\r\n").ok_or_else(|| {
                io::Error::new(ErrorKind::InvalidData, "FTP command requires CRLF")
            })?;
            return std::str::from_utf8(line)
                .map(str::to_owned)
                .map_err(io::Error::other);
        }
    }
}

async fn reply(control: &mut BufReader<TcpStream>, message: &str) -> io::Result<()> {
    timeout(
        DATA_CONNECT,
        control
            .get_mut()
            .write_all(format!("{message}\r\n").as_bytes()),
    )
    .await?
}

fn cancelled() -> io::Error {
    io::Error::new(ErrorKind::Interrupted, "FTP upload cancelled")
}
