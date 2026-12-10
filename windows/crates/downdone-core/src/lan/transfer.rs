//! Authenticated LAN transfer state machines.
use super::{
    crypto::{handshake, Channel, Role, SendHalf},
    notes::{self, LanNotesPayload},
    staging::{validate_component, PathSet, Staging},
    wire::{self, FileComplete, ManifestEntry, Message, Offer},
};
use sha2::{Digest, Sha256};
use std::{
    collections::VecDeque,
    future::Future,
    io::{self, ErrorKind, Read, Write},
    path::{Path, PathBuf},
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc, Mutex,
    },
    time::{Duration, Instant},
};
use tokio::io::{AsyncRead, AsyncWrite};

fn invalid() -> io::Error {
    io::Error::new(ErrorKind::InvalidData, "invalid LAN transfer")
}
fn timeout_error() -> io::Error {
    io::Error::new(ErrorKind::TimedOut, "LAN decision timed out")
}
#[derive(Debug, Clone)]
pub struct Manifest {
    pub offer: Offer,
    pub directories: Vec<String>,
    pub files: Vec<ManifestEntry>,
    sources: Vec<PathBuf>,
}

impl Manifest {
    pub fn source_paths(&self) -> impl Iterator<Item = (&ManifestEntry, &Path)> {
        self.files
            .iter()
            .zip(self.sources.iter().map(PathBuf::as_path))
    }
    /// Resume fingerprint. Must stay byte-identical to the macOS implementation
    /// in `LANTransfer.manifestHash` so peers can match interrupted state.
    pub fn hash(&self) -> String {
        manifest_hash(&self.offer.share_name, self.offer.total_bytes, &self.files)
    }
}

/// SHA-256 over `shareName \0 totalSize (\0 id \0 relPath \0 size)*`.
pub fn manifest_hash(share_name: &str, total_bytes: u64, files: &[ManifestEntry]) -> String {
    let mut hasher = Sha256::new();
    hasher.update(share_name.as_bytes());
    hasher.update([0u8]);
    hasher.update(total_bytes.to_string().as_bytes());
    for file in files {
        hasher.update([0u8]);
        hasher.update(file.id.to_string().as_bytes());
        hasher.update([0u8]);
        hasher.update(file.rel_path.as_bytes());
        hasher.update([0u8]);
        hasher.update(file.size.to_string().as_bytes());
    }
    hasher
        .finalize()
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect()
}

/// Construct a deterministic manifest. Multiple selected paths are wrapped in a directory.
pub fn build_manifest(
    paths: &[PathBuf],
    sender_id: String,
    sender_name: String,
) -> io::Result<Manifest> {
    if paths.is_empty() {
        return Err(invalid());
    }
    let one = paths.len() == 1;
    let meta = std::fs::symlink_metadata(&paths[0])?;
    if meta.file_type().is_symlink() {
        return Err(invalid());
    }
    let multi = !one || meta.is_dir();
    let name = if one {
        paths[0]
            .file_name()
            .and_then(|n| n.to_str())
            .ok_or_else(invalid)?
            .to_owned()
    } else {
        "Shared files".to_owned()
    };
    validate_component(&name)?;
    let mut m = Manifest {
        offer: Offer {
            sender_id,
            sender_name,
            os: "windows".into(),
            share_name: name.clone(),
            file_count: 0,
            total_bytes: 0,
            preview: vec![],
            is_multi_file: multi,
            directory_count: 0,
            transfer_id: None,
            supports_resume: None,
            device_key: None,
            device_proof: None,
        },
        directories: vec![],
        files: vec![],
        sources: vec![],
    };
    let mut set = PathSet::default();
    fn walk(path: &Path, rel: String, m: &mut Manifest, set: &mut PathSet) -> io::Result<()> {
        let meta = std::fs::symlink_metadata(path)?;
        if meta.file_type().is_symlink() {
            return Err(invalid());
        }
        if meta.is_dir() {
            set.add_dir(&rel)?;
            m.directories.push(rel.clone());
            let mut entries = std::fs::read_dir(path)?.collect::<Result<Vec<_>, _>>()?;
            entries.sort_by_key(|e| e.file_name());
            for entry in entries {
                let n = entry.file_name().into_string().map_err(|_| invalid())?;
                walk(&entry.path(), format!("{rel}/{n}"), m, set)?;
            }
        } else if meta.is_file() {
            set.add_file(&rel)?;
            let id = u32::try_from(m.files.len()).map_err(|_| invalid())?;
            m.offer.total_bytes = m
                .offer
                .total_bytes
                .checked_add(meta.len())
                .filter(|n| *n <= i64::MAX as u64)
                .ok_or_else(invalid)?;
            m.files.push(ManifestEntry {
                id,
                rel_path: rel,
                size: meta.len(),
            });
            m.sources.push(path.to_owned());
        } else {
            return Err(invalid());
        }
        Ok(())
    }
    if one && meta.is_dir() {
        let mut entries = std::fs::read_dir(&paths[0])?.collect::<Result<Vec<_>, _>>()?;
        entries.sort_by_key(|e| e.file_name());
        for e in entries {
            let n = e.file_name().into_string().map_err(|_| invalid())?;
            walk(&e.path(), n, &mut m, &mut set)?;
        }
    } else {
        for p in paths {
            let n = p
                .file_name()
                .and_then(|n| n.to_str())
                .ok_or_else(invalid)?
                .to_owned();
            walk(p, n, &mut m, &mut set)?;
        }
    }
    m.offer.file_count = m.files.len() as u32;
    m.offer.directory_count = m.directories.len() as u32;
    m.offer.preview = m.files.iter().take(8).map(|f| f.rel_path.clone()).collect();
    m.offer.validate()?;
    Ok(m)
}
#[derive(Debug, Clone)]
pub struct Progress {
    pub bytes_transferred: u64,
    pub total_bytes: u64,
    pub current_file: String,
}
struct Reporter<F> {
    callback: F,
    last: Option<Instant>,
    bytes: u64,
    total: u64,
}
impl<F: FnMut(Progress)> Reporter<F> {
    fn report(&mut self, n: u64, file: &str, force: bool) {
        self.bytes += n;
        if force
            || self
                .last
                .is_none_or(|t| t.elapsed() >= Duration::from_millis(100))
        {
            (self.callback)(Progress {
                bytes_transferred: self.bytes,
                total_bytes: self.total,
                current_file: file.into(),
            });
            self.last = Some(Instant::now());
        }
    }
}
async fn send<S: AsyncWrite + Unpin>(s: &mut S, c: &mut Channel, m: Message) -> io::Result<()> {
    wire::write_frame(s, c.encrypt(&m.encode()?)?).await
}
async fn recv<S: AsyncRead + Unpin>(s: &mut S, c: &mut Channel) -> io::Result<Message> {
    Message::decode(&c.decrypt(&wire::read_frame(s).await?)?)
}
/// Aborts a detached task when the transfer future is dropped or cancelled.
struct AbortOnDrop<T>(Option<tokio::task::JoinHandle<T>>);
impl<T> AbortOnDrop<T> {
    fn new(handle: tokio::task::JoinHandle<T>) -> Self {
        Self(Some(handle))
    }
    fn take(&mut self) -> tokio::task::JoinHandle<T> {
        self.0.take().expect("ack task already taken")
    }
}
impl<T> Drop for AbortOnDrop<T> {
    fn drop(&mut self) {
        if let Some(handle) = &self.0 {
            handle.abort();
        }
    }
}

async fn send_half<S: AsyncWrite + Unpin>(
    s: &mut S,
    c: &mut SendHalf,
    m: Message,
) -> io::Result<()> {
    wire::write_frame(s, c.encrypt(&m.encode()?)?).await
}

fn sender_proof_message(channel: &Channel) -> Vec<u8> {
    [
        b"DownDone-LAN-v1/sender-proof/".as_slice(),
        &channel.transcript,
    ]
    .concat()
}

fn verified_sender_key(offer: &Offer, channel: &Channel) -> Option<String> {
    use base64::{engine::general_purpose::STANDARD, Engine};
    use ring::signature::{UnparsedPublicKey, ED25519};
    let key = STANDARD.decode(offer.device_key.as_ref()?).ok()?;
    let signature = STANDARD.decode(offer.device_proof.as_ref()?).ok()?;
    UnparsedPublicKey::new(&ED25519, &key)
        .verify(&sender_proof_message(channel), &signature)
        .ok()?;
    Some(STANDARD.encode(key))
}

/// Confirm receives the locally derived SAS and returns whether the user confirmed it.
pub async fn send_transfer<S, C, CF, P>(
    stream: S,
    manifest: Manifest,
    signing_key: Option<&ring::signature::Ed25519KeyPair>,
    confirm: C,
    progress: P,
) -> io::Result<()>
where
    S: AsyncRead + AsyncWrite + Unpin + Send + 'static,
    C: FnOnce(String) -> CF,
    CF: Future<Output = bool>,
    P: FnMut(Progress),
{
    send_transfer_resumable(stream, manifest, signing_key, confirm, progress, None, |_| {})
        .await
        .map(|_| ())
}

/// Sends an offer advertising `transfer_id` for resume and reports whether the
/// receiver agreed to keep interrupted state.
pub async fn send_transfer_resumable<S, C, CF, P, O>(
    mut stream: S,
    mut manifest: Manifest,
    signing_key: Option<&ring::signature::Ed25519KeyPair>,
    confirm: C,
    progress: P,
    transfer_id: Option<&str>,
    mut on_resume_support: O,
) -> io::Result<bool>
where
    S: AsyncRead + AsyncWrite + Unpin + Send + 'static,
    C: FnOnce(String) -> CF,
    CF: Future<Output = bool>,
    P: FnMut(Progress),
    O: FnMut(bool),
{
    let mut c = handshake(&mut stream, Role::Sender).await?;
    if let Some(key) = signing_key {
        use base64::{engine::general_purpose::STANDARD, Engine};
        use ring::signature::KeyPair;
        manifest.offer.device_key = Some(STANDARD.encode(key.public_key()));
        manifest.offer.device_proof = Some(STANDARD.encode(key.sign(&sender_proof_message(&c))));
    }
    manifest.offer.transfer_id = transfer_id.map(str::to_owned);
    manifest.offer.supports_resume = transfer_id.map(|_| true);
    manifest.offer.validate()?;
    send(
        &mut stream,
        &mut c,
        Message::Offer(manifest.offer.clone()),
    )
    .await?;
    let decision = tokio::time::timeout(Duration::from_secs(65), confirm(c.sas.clone()));
    tokio::pin!(decision);
    // A receiver can decline while the sender is still comparing codes.
    tokio::select! { result = &mut decision => { if !result.map_err(|_| timeout_error())? { return Err(io::Error::new(ErrorKind::PermissionDenied, "SAS not confirmed")); } }, result = recv(&mut stream, &mut c) => { return match result? { Message::Decline => Err(io::Error::new(ErrorKind::PermissionDenied, "transfer declined")), _ => Err(invalid()) }; } }
    send(&mut stream, &mut c, Message::Ready).await?;
    let peer_supports_resume =
        match tokio::time::timeout(Duration::from_secs(65), recv(&mut stream, &mut c))
            .await
            .map_err(|_| timeout_error())??
        {
            Message::Accept => false,
            Message::AcceptResume if transfer_id.is_some() => true,
            Message::Decline => {
                return Err(io::Error::new(
                    ErrorKind::PermissionDenied,
                    "transfer declined",
                ))
            }
            _ => return Err(invalid()),
        };
    on_resume_support(peer_supports_resume);
    for batch in manifest.directories.chunks(128) {
        send(&mut stream, &mut c, Message::DirectoryBatch(batch.to_vec())).await?;
    }
    for batch in manifest.files.chunks(128) {
        send(&mut stream, &mut c, Message::ManifestBatch(batch.to_vec())).await?;
    }
    stream_send(stream, c, &manifest, 0, 0, progress).await?;
    Ok(peer_supports_resume)
}

/// Streams manifest files from `start_index`, waiting for the receiver's
/// acknowledgements. Shared by fresh and resumed sends.
async fn stream_send<S, P>(
    stream: S,
    c: Channel,
    manifest: &Manifest,
    start_index: usize,
    base_bytes: u64,
    progress: P,
) -> io::Result<()>
where
    S: AsyncRead + AsyncWrite + Unpin + Send + 'static,
    P: FnMut(Progress),
{
    if start_index > manifest.files.len() {
        return Err(invalid());
    }
    // Split send/receive so file acknowledgements are drained while the next
    // files are already on the wire. The receiver never requires the sender to
    // stop between files.
    let (mut send_channel, recv_channel) = c.split();
    let (mut reader, mut writer) = tokio::io::split(stream);
    let expected: Arc<Mutex<VecDeque<(u32, [u8; 32])>>> = Arc::new(Mutex::new(VecDeque::new()));
    let finished = Arc::new(AtomicBool::new(false));
    let reader_expected = Arc::clone(&expected);
    let reader_finished = Arc::clone(&finished);
    let mut ack_task = AbortOnDrop::new(tokio::spawn(async move {
        let mut recv_channel = recv_channel;
        loop {
            let frame =
                wire::read_frame_with_timeout(&mut reader, Duration::from_secs(24 * 60 * 60))
                    .await?;
            match Message::decode(&recv_channel.decrypt(&frame)?)? {
                Message::FileVerified { file_id, sha256 } => {
                    let front = {
                        let mut queue = reader_expected.lock().map_err(|_| invalid())?;
                        queue.pop_front()
                    };
                    match front {
                        Some((id, digest)) if id == file_id && digest == sha256 => {}
                        _ => return Err(invalid()),
                    }
                }
                Message::Delivered => {
                    let empty = reader_expected.lock().map_err(|_| invalid())?.is_empty();
                    if !empty || !reader_finished.load(Ordering::SeqCst) {
                        return Err(invalid());
                    }
                    return Ok(());
                }
                _ => return Err(invalid()),
            }
        }
    }));

    let mut reporter = Reporter {
        callback: progress,
        last: None,
        bytes: base_bytes,
        total: manifest.offer.total_bytes,
    };
    reporter.report(0, "", true);
    let send_result: io::Result<()> = async {
        for (entry, source) in manifest
            .files
            .iter()
            .zip(&manifest.sources)
            .skip(start_index)
        {
            let meta = std::fs::symlink_metadata(source)?;
            if !meta.is_file() || meta.file_type().is_symlink() || meta.len() != entry.size {
                return Err(invalid());
            }
            let mut file = std::fs::File::open(source)?;
            let mut hash = Sha256::new();
            let mut offset = 0;
            while offset < entry.size {
                let batch_start = offset;
                let mut frames = Vec::new();
                for _ in 0..4 {
                    if offset == entry.size {
                        break;
                    }
                    let n = ((entry.size - offset) as usize).min(wire::MAX_CHUNK);
                    let mut bytes = vec![0; n];
                    file.read_exact(&mut bytes)?;
                    hash.update(&bytes);
                    let msg = Message::Chunk {
                        file_id: entry.id,
                        offset,
                        bytes,
                    };
                    offset += n as u64;
                    frames.push(send_channel.encrypt(&msg.encode()?)?);
                }
                wire::send_batch(&mut writer, &frames).await?;
                reporter.report(offset - batch_start, &entry.rel_path, false);
            }
            let digest: [u8; 32] = hash.finalize().into();
            let hex: String = digest.iter().map(|b| format!("{b:02x}")).collect();
            expected
                .lock()
                .map_err(|_| invalid())?
                .push_back((entry.id, digest));
            send_half(
                &mut writer,
                &mut send_channel,
                Message::FileComplete(FileComplete {
                    file_id: entry.id,
                    total_bytes: entry.size,
                    sha256: hex,
                }),
            )
            .await?;
        }
        Ok(())
    }
    .await;

    if let Err(error) = send_result {
        ack_task.take().abort();
        return Err(error);
    }
    finished.store(true, Ordering::SeqCst);
    match ack_task.take().await {
        Ok(Ok(())) => {}
        Ok(Err(error)) => return Err(error),
        Err(error) => {
            return Err(io::Error::new(
                ErrorKind::Other,
                format!("ack reader failed: {error}"),
            ))
        }
    }
    send_half(&mut writer, &mut send_channel, Message::DeliveryReceived).await?;
    reporter.report(0, "", true);
    Ok(())
}

/// Retained receiver state so an interrupted transfer can continue later.
#[derive(Clone)]
pub struct ReceiveResumeState {
    pub transfer_id: String,
    pub manifest_hash: String,
    pub sender_id: String,
    pub sender_name: String,
    pub offer: Offer,
    pub directories: Vec<String>,
    pub files: Vec<ManifestEntry>,
    /// `(staging root, staging files dir, destination)`.
    pub paths: (PathBuf, PathBuf, PathBuf),
    pub completed_count: usize,
    pub completed_bytes: u64,
}

impl std::fmt::Debug for ReceiveResumeState {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("ReceiveResumeState")
            .field("transfer_id", &self.transfer_id)
            .field("sender_id", &self.sender_id)
            .field("completed_count", &self.completed_count)
            .field("completed_bytes", &self.completed_bytes)
            .finish()
    }
}

/// State kept by the original sender so the remaining files can be resent.
#[derive(Debug, Clone)]
pub struct SendResumeState {
    pub transfer_id: String,
    pub manifest_hash: String,
    pub peer_id: String,
    pub sender_id: String,
    pub manifest: Manifest,
}

/// Resolver answer for an incoming resume request.
pub struct ResumeMatch {
    pub role: ResumeRole,
    pub progress: Box<dyn FnMut(Progress) + Send>,
}

pub enum ResumeRole {
    Send(SendResumeState),
    Receive(Box<ReceiveResumeState>),
}

/// Result of a receive attempt that may be continued later.
pub enum Received {
    Complete(PathBuf),
    Interrupted(Box<ReceiveResumeState>),
}

#[derive(Debug)]
pub enum IncomingResult {
    File(PathBuf),
    NotesSynced,
    Sent,
    Interrupted(Box<ReceiveResumeState>),
}

/// Receive failure: either a retained resume state or a terminal error.
enum ReceiveError {
    Interrupted(Box<ReceiveResumeState>),
    Fatal(io::Error),
}

impl From<io::Error> for ReceiveError {
    fn from(error: io::Error) -> Self {
        Self::Fatal(error)
    }
}

/// Exchange shared LAN notes bidirectionally over an encrypted LAN channel.
pub async fn sync_notes<S: AsyncRead + AsyncWrite + Unpin>(
    mut stream: S,
    local: LanNotesPayload,
) -> io::Result<LanNotesPayload> {
    let local = notes::validate_payload(&local)?;
    let mut c = handshake(&mut stream, Role::Sender).await?;
    send(&mut stream, &mut c, Message::NotesSync(local)).await?;
    let reply = tokio::time::timeout(Duration::from_secs(10), recv(&mut stream, &mut c))
        .await
        .map_err(|_| timeout_error())??;
    match reply {
        Message::NotesSync(remote) => notes::validate_payload(&remote),
        _ => Err(invalid()),
    }
}

/// Approval receives the offer and SAS; returning None declines the transfer.
pub async fn receive_transfer<S, A, AF, P>(
    mut stream: S,
    approve: A,
    progress: P,
) -> io::Result<PathBuf>
where
    S: AsyncRead + AsyncWrite + Unpin + Send + 'static,
    A: FnOnce(Offer, String) -> AF,
    AF: Future<Output = Option<PathBuf>>,
    P: FnMut(Progress),
{
    let mut c = handshake(&mut stream, Role::Receiver).await?;
    let offer = match recv(&mut stream, &mut c).await? {
        Message::Offer(o) => o,
        _ => return Err(invalid()),
    };
    match receive_offer(stream, c, offer, approve, progress, false).await? {
        Received::Complete(path) => Ok(path),
        Received::Interrupted(_) => Err(io::Error::new(
            ErrorKind::ConnectionAborted,
            "transfer interrupted",
        )),
    }
}

/// Handle a file offer, a notes sync, or a resume request on the LAN listener.
pub async fn receive_incoming<S, A, AF, P, N, R>(
    mut stream: S,
    approve: A,
    progress: P,
    on_notes_sync: N,
    resolve_resume: R,
) -> io::Result<IncomingResult>
where
    S: AsyncRead + AsyncWrite + Unpin + Send + 'static,
    A: FnOnce(Offer, String) -> AF,
    AF: Future<Output = Option<PathBuf>>,
    P: FnMut(Progress),
    N: FnOnce(LanNotesPayload) -> LanNotesPayload,
    R: FnOnce(wire::ResumeRequest) -> Option<ResumeMatch>,
{
    let mut c = handshake(&mut stream, Role::Receiver).await?;
    let first = tokio::time::timeout(Duration::from_secs(15), recv(&mut stream, &mut c))
        .await
        .map_err(|_| timeout_error())??;
    match first {
        Message::NotesSync(remote) => {
            let reply = on_notes_sync(remote);
            send(&mut stream, &mut c, Message::NotesSync(reply)).await?;
            Ok(IncomingResult::NotesSynced)
        }
        Message::Offer(offer) => Ok(match receive_offer(stream, c, offer, approve, progress, true).await? {
            Received::Complete(path) => IncomingResult::File(path),
            Received::Interrupted(state) => IncomingResult::Interrupted(state),
        }),
        Message::ResumeRequest(request) => {
            let Some(session) = resolve_resume(request.clone()) else {
                let _ = send(
                    &mut stream,
                    &mut c,
                    Message::ResumeState(wire::ResumeState {
                        accepted: false,
                        completed_count: 0,
                        completed_bytes: 0,
                        reason: Some("interrupted transfer is no longer available".into()),
                    }),
                )
                .await;
                return Err(io::Error::new(
                    ErrorKind::NotFound,
                    "resume state unavailable",
                ));
            };
            let ResumeMatch { role, mut progress } = session;
            match role {
                ResumeRole::Send(state) => {
                    let Some(count) = request.completed_count else {
                        return Err(invalid());
                    };
                    if request.direction != "receiver" || count > state.manifest.files.len() {
                        return Err(invalid());
                    }
                    let base = state.manifest.files[..count]
                        .iter()
                        .map(|f| f.size)
                        .sum::<u64>();
                    send(
                        &mut stream,
                        &mut c,
                        Message::ResumeState(wire::ResumeState {
                            accepted: true,
                            completed_count: count,
                            completed_bytes: base,
                            reason: None,
                        }),
                    )
                    .await?;
                    stream_send(stream, c, &state.manifest, count, base, move |p| progress(p))
                        .await?;
                    Ok(IncomingResult::Sent)
                }
                ResumeRole::Receive(state) => {
                    if request.direction != "sender" {
                        return Err(invalid());
                    }
                    send(
                        &mut stream,
                        &mut c,
                        Message::ResumeState(wire::ResumeState {
                            accepted: true,
                            completed_count: state.completed_count,
                            completed_bytes: state.completed_bytes,
                            reason: None,
                        }),
                    )
                    .await?;
                    match continue_receive(stream, c, &state, move |p| progress(p)).await {
                        Ok(Received::Complete(path)) => Ok(IncomingResult::File(path)),
                        Ok(Received::Interrupted(state)) => Ok(IncomingResult::Interrupted(state)),
                        Err(ReceiveError::Interrupted(state)) => Ok(IncomingResult::Interrupted(state)),
                        Err(ReceiveError::Fatal(error)) => Err(error),
                    }
                }
            }
        }
        _ => Err(invalid()),
    }
}

async fn receive_offer<S, A, AF, P>(
    mut stream: S,
    mut c: Channel,
    mut offer: Offer,
    approve: A,
    progress: P,
    resumable: bool,
) -> io::Result<Received>
where
    S: AsyncRead + AsyncWrite + Unpin + Send + 'static,
    A: FnOnce(Offer, String) -> AF,
    AF: Future<Output = Option<PathBuf>>,
    P: FnMut(Progress),
{
    offer.validate()?;
    // The approval callback only sees the sender key after proof of possession.
    offer.device_key = verified_sender_key(&offer, &c);
    offer.device_proof = None;
    validate_component(&offer.share_name)?;
    let approval = tokio::time::timeout(
        Duration::from_secs(60),
        approve(offer.clone(), c.sas.clone()),
    )
    .await
    .map_err(|_| timeout_error())?;
    let dest = match approval {
        Some(p) => p,
        None => {
            send(&mut stream, &mut c, Message::Decline).await?;
            return Err(io::Error::new(
                ErrorKind::PermissionDenied,
                "transfer declined",
            ));
        }
    };
    match tokio::time::timeout(Duration::from_secs(65), recv(&mut stream, &mut c))
        .await
        .map_err(|_| timeout_error())??
    {
        Message::Ready => (),
        _ => return Err(invalid()),
    }
    let keep_state = resumable && offer.supports_resume == Some(true) && offer.transfer_id.is_some();
    let staging = Staging::new(&dest)?;
    send(
        &mut stream,
        &mut c,
        if keep_state {
            Message::AcceptResume
        } else {
            Message::Accept
        },
    )
    .await?;
    let mut set = PathSet::default();
    let mut dirs = Vec::new();
    while dirs.len() < offer.directory_count as usize {
        match recv(&mut stream, &mut c).await? {
            Message::DirectoryBatch(v)
                if dirs.len() + v.len() <= offer.directory_count as usize =>
            {
                for d in v {
                    set.add_dir(&d)?;
                    dirs.push(d);
                }
            }
            _ => return Err(invalid()),
        }
    }
    let mut files = Vec::new();
    let mut total = 0u64;
    while files.len() < offer.file_count as usize {
        match recv(&mut stream, &mut c).await? {
            Message::ManifestBatch(v) if files.len() + v.len() <= offer.file_count as usize => {
                for f in v {
                    if f.id as usize != files.len() {
                        return Err(invalid());
                    }
                    set.add_file(&f.rel_path)?;
                    total = total.checked_add(f.size).ok_or_else(invalid)?;
                    files.push(f);
                }
            }
            _ => return Err(invalid()),
        }
    }
    if total != offer.total_bytes
        || files
            .iter()
            .take(8)
            .map(|f| &f.rel_path)
            .ne(offer.preview.iter())
        || (!offer.is_multi_file && files[0].rel_path != offer.share_name)
    {
        return Err(invalid());
    }
    for d in &dirs {
        staging.create_dir(d)?;
    }
    match receive_files(
        stream,
        c,
        &offer,
        &dirs,
        files,
        staging,
        0,
        0,
        progress,
        keep_state,
    )
    .await
    {
        Ok(path) => Ok(Received::Complete(path)),
        Err(ReceiveError::Interrupted(state)) => Ok(Received::Interrupted(state)),
        Err(ReceiveError::Fatal(error)) => Err(error),
    }
}

/// Resumes a receive that the local side initiated over a fresh connection.
pub async fn resume_receive<S, P>(
    mut stream: S,
    state: ReceiveResumeState,
    progress: P,
) -> io::Result<Received>
where
    S: AsyncRead + AsyncWrite + Unpin + Send + 'static,
    P: FnMut(Progress),
{
    let mut c = handshake(&mut stream, Role::Sender).await?;
    send(
        &mut stream,
        &mut c,
        Message::ResumeRequest(wire::ResumeRequest {
            direction: "receiver".into(),
            transfer_id: state.transfer_id.clone(),
            manifest_hash: state.manifest_hash.clone(),
            sender_id: state.sender_id.clone(),
            completed_count: Some(state.completed_count),
        }),
    )
    .await?;
    let reply = tokio::time::timeout(Duration::from_secs(30), recv(&mut stream, &mut c))
        .await
        .map_err(|_| timeout_error())??;
    match reply {
        Message::ResumeState(reply)
            if reply.accepted && reply.completed_count == state.completed_count => {}
        _ => return Err(invalid()),
    }
    match continue_receive(stream, c, &state, progress).await {
        Ok(received) => Ok(received),
        Err(ReceiveError::Interrupted(state)) => Ok(Received::Interrupted(state)),
        Err(ReceiveError::Fatal(error)) => Err(error),
    }
}

/// Resumes sending the remaining files to a receiver that kept its staging.
pub async fn resume_send<S, P>(
    mut stream: S,
    state: SendResumeState,
    progress: P,
) -> io::Result<()>
where
    S: AsyncRead + AsyncWrite + Unpin + Send + 'static,
    P: FnMut(Progress),
{
    let mut c = handshake(&mut stream, Role::Sender).await?;
    send(
        &mut stream,
        &mut c,
        Message::ResumeRequest(wire::ResumeRequest {
            direction: "sender".into(),
            transfer_id: state.transfer_id.clone(),
            manifest_hash: state.manifest_hash.clone(),
            sender_id: state.sender_id.clone(),
            completed_count: None,
        }),
    )
    .await?;
    let reply = tokio::time::timeout(Duration::from_secs(30), recv(&mut stream, &mut c))
        .await
        .map_err(|_| timeout_error())??;
    let count = match reply {
        Message::ResumeState(reply)
            if reply.accepted && reply.completed_count <= state.manifest.files.len() =>
        {
            reply.completed_count
        }
        _ => return Err(invalid()),
    };
    let base = state.manifest.files[..count]
        .iter()
        .map(|f| f.size)
        .sum::<u64>();
    stream_send(stream, c, &state.manifest, count, base, progress).await
}

async fn continue_receive<S, P>(
    stream: S,
    c: Channel,
    state: &ReceiveResumeState,
    progress: P,
) -> Result<Received, ReceiveError>
where
    S: AsyncRead + AsyncWrite + Unpin,
    P: FnMut(Progress),
{
    let (root, files, destination) = state.paths.clone();
    let staging = Staging::adopt(root, files, destination)?;
    for d in &state.directories {
        staging.create_dir(d)?;
    }
    match receive_files(
        stream,
        c,
        &state.offer,
        &state.directories,
        state.files.clone(),
        staging,
        state.completed_count,
        state.completed_bytes,
        progress,
        true,
    )
    .await
    {
        Ok(path) => Ok(Received::Complete(path)),
        Err(error) => Err(error),
    }
}

async fn receive_files<S, P>(
    mut stream: S,
    mut c: Channel,
    offer: &Offer,
    directories: &[String],
    files: Vec<ManifestEntry>,
    staging: Staging,
    start_index: usize,
    base_bytes: u64,
    progress: P,
    resumable: bool,
) -> Result<PathBuf, ReceiveError>
where
    S: AsyncRead + AsyncWrite + Unpin,
    P: FnMut(Progress),
{
    if start_index > files.len() {
        return Err(ReceiveError::Fatal(invalid()));
    }
    let hash = manifest_hash(&offer.share_name, offer.total_bytes, &files);
    match receive_files_inner(
        &mut stream,
        &mut c,
        &files,
        &staging,
        start_index,
        base_bytes,
        progress,
    )
    .await
    {
        Ok(()) => {}
        Err((completed_count, completed_bytes, error)) => {
            // A protocol violation is not retryable; a dropped connection is.
            if resumable && error.kind() != ErrorKind::InvalidData {
                let (root, files_dir, destination) = staging.into_paths();
                return Err(ReceiveError::Interrupted(Box::new(ReceiveResumeState {
                    transfer_id: offer.transfer_id.clone().unwrap_or_default(),
                    manifest_hash: hash,
                    sender_id: offer.sender_id.clone(),
                    sender_name: offer.sender_name.clone(),
                    offer: offer.clone(),
                    directories: directories.to_vec(),
                    files,
                    paths: (root, files_dir, destination),
                    completed_count,
                    completed_bytes,
                })));
            }
            return Err(ReceiveError::Fatal(error));
        }
    }
    let published = staging.publish(&offer.share_name, offer.is_multi_file)?;
    send(&mut stream, &mut c, Message::Delivered).await?;
    let _ = tokio::time::timeout(Duration::from_secs(3), recv(&mut stream, &mut c)).await;
    Ok(published)
}

/// Receives files from `start_index`, returning the completed prefix on failure.
async fn receive_files_inner<S, P>(
    stream: &mut S,
    c: &mut Channel,
    files: &[ManifestEntry],
    staging: &Staging,
    start_index: usize,
    base_bytes: u64,
    progress: P,
) -> Result<(), (usize, u64, io::Error)>
where
    S: AsyncRead + AsyncWrite + Unpin,
    P: FnMut(Progress),
{
    let total = files.iter().map(|f| f.size).sum::<u64>();
    let mut reporter = Reporter {
        callback: progress,
        last: None,
        bytes: base_bytes,
        total,
    };
    reporter.report(0, "", true);
    let mut pending_syncs: VecDeque<tokio::task::JoinHandle<io::Result<()>>> = VecDeque::new();
    let mut completed = start_index;
    let mut completed_bytes = base_bytes;
    for (index, entry) in files.iter().enumerate().skip(start_index) {
        let partial = match staging.file_path(&entry.rel_path) {
            Ok(path) => path,
            Err(error) => return Err((completed, completed_bytes, error)),
        };
        // A file that was only partially received is resent from the start.
        let _ = std::fs::remove_file(&partial);
        let outcome: io::Result<()> = async {
            let mut file = staging.create_file(&entry.rel_path)?;
            let mut hash = Sha256::new();
            let mut offset = 0;
            loop {
                match recv(stream, c).await? {
                    Message::Chunk {
                        file_id,
                        offset: at,
                        bytes,
                    } if file_id == entry.id
                        && at == offset
                        && (bytes.len() as u64) <= entry.size - offset =>
                    {
                        file.write_all(&bytes)?;
                        hash.update(&bytes);
                        offset += bytes.len() as u64;
                        reporter.report(bytes.len() as u64, &entry.rel_path, false);
                    }
                    Message::FileComplete(done)
                        if done.file_id == entry.id
                            && done.total_bytes == entry.size
                            && offset == entry.size =>
                    {
                        let digest: [u8; 32] = hash.finalize().into();
                        let hex: String = digest.iter().map(|b| format!("{b:02x}")).collect();
                        if done.sha256 != hex {
                            return Err(invalid());
                        }
                        file.flush()?;
                        // Acknowledge as soon as the content hash matches; the fsync
                        // runs in the background and is awaited before publication.
                        send(
                            stream,
                            c,
                            Message::FileVerified {
                                file_id: entry.id,
                                sha256: digest,
                            },
                        )
                        .await?;
                        if pending_syncs.len() >= 8 {
                            if let Some(oldest) = pending_syncs.pop_front() {
                                oldest
                                    .await
                                    .map_err(|_| {
                                        io::Error::new(ErrorKind::Other, "fsync failed")
                                    })??;
                            }
                        }
                        pending_syncs.push_back(tokio::task::spawn_blocking(move || file.sync_all()));
                        return Ok(());
                    }
                    _ => return Err(invalid()),
                }
            }
        }
        .await;
        if let Err(error) = outcome {
            let _ = std::fs::remove_file(&partial);
            while let Some(sync) = pending_syncs.pop_front() {
                let _ = sync.await;
            }
            return Err((completed, completed_bytes, error));
        }
        completed = index + 1;
        completed_bytes += entry.size;
    }
    while let Some(sync) = pending_syncs.pop_front() {
        match sync.await {
            Ok(Ok(())) => {}
            Ok(Err(error)) => return Err((completed, completed_bytes, error)),
            Err(_) => {
                return Err((
                    completed,
                    completed_bytes,
                    io::Error::new(ErrorKind::Other, "fsync failed"),
                ))
            }
        }
    }
    reporter.report(0, "", true);
    Ok(())
}
