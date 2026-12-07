//! Authenticated LAN transfer state machines.
use super::{
    crypto::{handshake, Channel, Role},
    notes::{self, LanNotesPayload},
    staging::{validate_component, PathSet, Staging},
    wire::{self, FileComplete, ManifestEntry, Message, Offer},
};
use sha2::{Digest, Sha256};
use std::{
    future::Future,
    io::{self, ErrorKind, Read, Write},
    path::{Path, PathBuf},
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
    mut stream: S,
    mut manifest: Manifest,
    signing_key: Option<&ring::signature::Ed25519KeyPair>,
    confirm: C,
    progress: P,
) -> io::Result<()>
where
    S: AsyncRead + AsyncWrite + Unpin,
    C: FnOnce(String) -> CF,
    CF: Future<Output = bool>,
    P: FnMut(Progress),
{
    let mut c = handshake(&mut stream, Role::Sender).await?;
    if let Some(key) = signing_key {
        use base64::{engine::general_purpose::STANDARD, Engine};
        use ring::signature::KeyPair;
        manifest.offer.device_key = Some(STANDARD.encode(key.public_key()));
        manifest.offer.device_proof = Some(STANDARD.encode(key.sign(&sender_proof_message(&c))));
    }
    send(&mut stream, &mut c, Message::Offer(manifest.offer.clone())).await?;
    let decision = tokio::time::timeout(Duration::from_secs(65), confirm(c.sas.clone()));
    tokio::pin!(decision);
    // A receiver can decline while the sender is still comparing codes.
    tokio::select! { result = &mut decision => { if !result.map_err(|_| timeout_error())? { return Err(io::Error::new(ErrorKind::PermissionDenied, "SAS not confirmed")); } }, result = recv(&mut stream, &mut c) => { return match result? { Message::Decline => Err(io::Error::new(ErrorKind::PermissionDenied, "transfer declined")), _ => Err(invalid()) }; } }
    send(&mut stream, &mut c, Message::Ready).await?;
    match tokio::time::timeout(Duration::from_secs(65), recv(&mut stream, &mut c))
        .await
        .map_err(|_| timeout_error())??
    {
        Message::Accept => (),
        Message::Decline => {
            return Err(io::Error::new(
                ErrorKind::PermissionDenied,
                "transfer declined",
            ))
        }
        _ => return Err(invalid()),
    }
    for batch in manifest.directories.chunks(128) {
        send(&mut stream, &mut c, Message::DirectoryBatch(batch.to_vec())).await?;
    }
    for batch in manifest.files.chunks(128) {
        send(&mut stream, &mut c, Message::ManifestBatch(batch.to_vec())).await?;
    }
    let mut reporter = Reporter {
        callback: progress,
        last: None,
        bytes: 0,
        total: manifest.offer.total_bytes,
    };
    for (entry, source) in manifest.files.iter().zip(&manifest.sources) {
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
                frames.push(c.encrypt(&msg.encode()?)?);
            }
            wire::send_batch(&mut stream, &frames).await?;
            reporter.report(offset - batch_start, &entry.rel_path, false);
        }
        let digest: [u8; 32] = hash.finalize().into();
        let hex: String = digest.iter().map(|b| format!("{b:02x}")).collect();
        send(
            &mut stream,
            &mut c,
            Message::FileComplete(FileComplete {
                file_id: entry.id,
                total_bytes: entry.size,
                sha256: hex,
            }),
        )
        .await?;
        match recv(&mut stream, &mut c).await? {
            Message::FileVerified { file_id, sha256 }
                if file_id == entry.id && sha256 == digest => {}
            _ => return Err(invalid()),
        }
    }
    match recv(&mut stream, &mut c).await? {
        Message::Delivered => (),
        _ => return Err(invalid()),
    }
    send(&mut stream, &mut c, Message::DeliveryReceived).await?;
    reporter.report(0, "", true);
    Ok(())
}

#[derive(Debug, Clone)]
pub enum IncomingResult {
    File(PathBuf),
    NotesSynced,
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
    S: AsyncRead + AsyncWrite + Unpin,
    A: FnOnce(Offer, String) -> AF,
    AF: Future<Output = Option<PathBuf>>,
    P: FnMut(Progress),
{
    let mut c = handshake(&mut stream, Role::Receiver).await?;
    let offer = match recv(&mut stream, &mut c).await? {
        Message::Offer(o) => o,
        _ => return Err(invalid()),
    };
    receive_offer(stream, c, offer, approve, progress).await
}

/// Handle either an incoming file offer or a bidirectional notes sync on the same LAN listener.
pub async fn receive_incoming<S, A, AF, P, N>(
    mut stream: S,
    approve: A,
    progress: P,
    on_notes_sync: N,
) -> io::Result<IncomingResult>
where
    S: AsyncRead + AsyncWrite + Unpin,
    A: FnOnce(Offer, String) -> AF,
    AF: Future<Output = Option<PathBuf>>,
    P: FnMut(Progress),
    N: FnOnce(LanNotesPayload) -> LanNotesPayload,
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
        Message::Offer(offer) => Ok(IncomingResult::File(
            receive_offer(stream, c, offer, approve, progress).await?,
        )),
        _ => Err(invalid()),
    }
}

async fn receive_offer<S, A, AF, P>(
    mut stream: S,
    mut c: Channel,
    mut offer: Offer,
    approve: A,
    progress: P,
) -> io::Result<PathBuf>
where
    S: AsyncRead + AsyncWrite + Unpin,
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
    let staging = Staging::new(&dest)?;
    send(&mut stream, &mut c, Message::Accept).await?;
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
    for d in dirs {
        staging.create_dir(&d)?;
    }
    let mut reporter = Reporter {
        callback: progress,
        last: None,
        bytes: 0,
        total,
    };
    for entry in files {
        let mut file = staging.create_file(&entry.rel_path)?;
        let mut hash = Sha256::new();
        let mut offset = 0;
        loop {
            match recv(&mut stream, &mut c).await? {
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
                    file.sync_all()?;
                    drop(file);
                    send(
                        &mut stream,
                        &mut c,
                        Message::FileVerified {
                            file_id: entry.id,
                            sha256: digest,
                        },
                    )
                    .await?;
                    break;
                }
                _ => return Err(invalid()),
            }
        }
    }
    let published = staging.publish(&offer.share_name, offer.is_multi_file)?;
    send(&mut stream, &mut c, Message::Delivered).await?;
    let _ = tokio::time::timeout(Duration::from_secs(3), recv(&mut stream, &mut c)).await;
    reporter.report(0, "", true);
    Ok(published)
}
