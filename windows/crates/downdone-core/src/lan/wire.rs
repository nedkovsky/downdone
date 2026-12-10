use super::notes::{self, LanNotesPayload};
use serde::{Deserialize, Serialize};
use std::io::{self, ErrorKind};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};
use tokio::time::{timeout, Duration};
use uuid::Uuid;

pub const MAX_FRAME: usize = 1_048_576;
pub const MAX_CHUNK: usize = 262_144;
fn invalid() -> io::Error {
    io::Error::new(ErrorKind::InvalidData, "invalid LAN frame")
}

pub async fn read_frame<R: AsyncRead + Unpin>(r: &mut R) -> io::Result<Vec<u8>> {
    read_frame_with_timeout(r, Duration::from_secs(30)).await
}

/// Reads one frame with an explicit idle timeout. The sender's acknowledgement
/// reader uses a long timeout because a single large file may take hours and
/// produces no acknowledgements in between.
pub async fn read_frame_with_timeout<R: AsyncRead + Unpin>(
    r: &mut R,
    idle: Duration,
) -> io::Result<Vec<u8>> {
    timeout(idle, async {
        let n = r.read_u32().await? as usize;
        if !(1..=MAX_FRAME).contains(&n) {
            return Err(invalid());
        }
        let mut data = vec![0; n];
        r.read_exact(&mut data).await?;
        Ok(data)
    })
    .await
    .map_err(|_| io::Error::new(ErrorKind::TimedOut, "frame read timed out"))?
}
pub async fn send_batch<W: AsyncWrite + Unpin>(w: &mut W, frames: &[Vec<u8>]) -> io::Result<()> {
    if frames.is_empty()
        || frames.len() > 4
        || frames.iter().any(|f| f.is_empty() || f.len() > MAX_FRAME)
    {
        return Err(invalid());
    }
    let mut data = Vec::with_capacity(frames.iter().map(|f| f.len() + 4).sum());
    for f in frames {
        data.extend_from_slice(&(f.len() as u32).to_be_bytes());
        data.extend_from_slice(f);
    }
    timeout(Duration::from_secs(30), async {
        w.write_all(&data).await?;
        w.flush().await
    })
    .await
    .map_err(|_| io::Error::new(ErrorKind::TimedOut, "frame write timed out"))?
}
pub async fn write_frame<W: AsyncWrite + Unpin>(w: &mut W, frame: Vec<u8>) -> io::Result<()> {
    send_batch(w, &[frame]).await
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Offer {
    #[serde(rename = "senderID")]
    pub sender_id: String,
    pub sender_name: String,
    pub os: String,
    pub share_name: String,
    pub file_count: u32,
    pub total_bytes: u64,
    pub preview: Vec<String>,
    pub is_multi_file: bool,
    pub directory_count: u32,
    #[serde(default, skip_serializing_if = "Option::is_none", rename = "transferID")]
    pub transfer_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub supports_resume: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub device_key: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub device_proof: Option<String>,
}
impl Offer {
    pub fn validate(&self) -> io::Result<()> {
        if let Some(id) = &self.transfer_id {
            if Uuid::parse_str(id).is_err() {
                return Err(invalid());
            }
        }
        if self.supports_resume == Some(true) && self.transfer_id.is_none() {
            return Err(invalid());
        }
        if self.file_count > 50_000
            || self.directory_count > 50_000
            || self.total_bytes > i64::MAX as u64
            || (self.file_count == 0 && self.total_bytes != 0)
            || self.preview.len() != (self.file_count as usize).min(8)
            || (!self.is_multi_file
                && (self.file_count != 1
                    || self.directory_count != 0
                    || self.preview != [self.share_name.clone()]))
        {
            return Err(invalid());
        }
        Ok(())
    }
}
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ManifestEntry {
    pub id: u32,
    pub rel_path: String,
    pub size: u64,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FileComplete {
    pub file_id: u32,
    pub total_bytes: u64,
    pub sha256: String,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ResumeRequest {
    pub direction: String,
    #[serde(rename = "transferID")]
    pub transfer_id: String,
    pub manifest_hash: String,
    #[serde(rename = "senderID")]
    pub sender_id: String,
    pub completed_count: Option<usize>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ResumeState {
    pub accepted: bool,
    pub completed_count: usize,
    pub completed_bytes: u64,
    pub reason: Option<String>,
}

#[derive(Debug, Clone)]
pub enum Message {
    Offer(Offer),
    Ready,
    Accept,
    AcceptResume,
    Decline,
    ResumeRequest(ResumeRequest),
    ResumeState(ResumeState),
    DirectoryBatch(Vec<String>),
    ManifestBatch(Vec<ManifestEntry>),
    Chunk {
        file_id: u32,
        offset: u64,
        bytes: Vec<u8>,
    },
    FileComplete(FileComplete),
    FileVerified {
        file_id: u32,
        sha256: [u8; 32],
    },
    Delivered,
    DeliveryReceived,
    NotesSync(LanNotesPayload),
}
impl Message {
    pub fn encode(&self) -> io::Result<Vec<u8>> {
        let mut out = Vec::new();
        match self {
            Self::Offer(v) => {
                out.push(0x30);
                out.extend(serde_json::to_vec(v)?);
            }
            Self::Ready => out.push(0x31),
            Self::Accept => out.push(0x32),
            Self::AcceptResume => out.push(0x3A),
            Self::Decline => out.push(0x33),
            Self::ResumeRequest(v) => {
                out.push(0x3B);
                out.extend(serde_json::to_vec(v)?);
            }
            Self::ResumeState(v) => {
                out.push(0x3C);
                out.extend(serde_json::to_vec(v)?);
            }
            Self::DirectoryBatch(v) => {
                if v.is_empty() || v.len() > 128 {
                    return Err(invalid());
                }
                out.push(0x38);
                out.extend(serde_json::to_vec(v)?);
            }
            Self::ManifestBatch(v) => {
                if v.is_empty() || v.len() > 128 {
                    return Err(invalid());
                }
                out.push(0x34);
                out.extend(serde_json::to_vec(v)?);
            }
            Self::Chunk {
                file_id,
                offset,
                bytes,
            } => {
                if bytes.is_empty() || bytes.len() > MAX_CHUNK {
                    return Err(invalid());
                }
                out.push(0x23);
                out.extend(file_id.to_be_bytes());
                out.extend(offset.to_be_bytes());
                out.extend((bytes.len() as u32).to_be_bytes());
                out.extend(bytes);
            }
            Self::FileComplete(v) => {
                out.push(0x25);
                out.extend(serde_json::to_vec(v)?);
            }
            Self::FileVerified { file_id, sha256 } => {
                out.push(0x35);
                out.extend(file_id.to_be_bytes());
                out.extend(sha256);
            }
            Self::Delivered => out.push(0x36),
            Self::DeliveryReceived => out.push(0x37),
            Self::NotesSync(v) => {
                let valid = notes::validate_payload(v)?;
                out.push(0x39);
                out.extend(serde_json::to_vec(&valid)?);
                if out.len() > notes::MAX_SYNC_PAYLOAD_BYTES {
                    return Err(invalid());
                }
            }
        }
        Ok(out)
    }
    pub fn decode(data: &[u8]) -> io::Result<Self> {
        let (&tag, body) = data.split_first().ok_or_else(invalid)?;
        Ok(match tag {
            0x30 => Self::Offer(serde_json::from_slice(body)?),
            0x31 if body.is_empty() => Self::Ready,
            0x32 if body.is_empty() => Self::Accept,
            0x3A if body.is_empty() => Self::AcceptResume,
            0x33 if body.is_empty() => Self::Decline,
            0x3B => Self::ResumeRequest(serde_json::from_slice(body)?),
            0x3C => Self::ResumeState(serde_json::from_slice(body)?),
            0x38 => {
                let v: Vec<String> = serde_json::from_slice(body)?;
                if v.is_empty() || v.len() > 128 {
                    return Err(invalid());
                }
                Self::DirectoryBatch(v)
            }
            0x34 => {
                let v: Vec<ManifestEntry> = serde_json::from_slice(body)?;
                if v.is_empty() || v.len() > 128 {
                    return Err(invalid());
                }
                Self::ManifestBatch(v)
            }
            0x23 if body.len() >= 16 => {
                let file_id = u32::from_be_bytes(body[0..4].try_into().unwrap());
                let offset = u64::from_be_bytes(body[4..12].try_into().unwrap());
                let n = u32::from_be_bytes(body[12..16].try_into().unwrap()) as usize;
                if n == 0 || n > MAX_CHUNK || body.len() != 16 + n {
                    return Err(invalid());
                }
                Self::Chunk {
                    file_id,
                    offset,
                    bytes: body[16..].to_vec(),
                }
            }
            0x25 => Self::FileComplete(serde_json::from_slice(body)?),
            0x35 if body.len() == 36 => Self::FileVerified {
                file_id: u32::from_be_bytes(body[..4].try_into().unwrap()),
                sha256: body[4..].try_into().unwrap(),
            },
            0x36 if body.is_empty() => Self::Delivered,
            0x37 if body.is_empty() => Self::DeliveryReceived,
            0x39 if data.len() <= notes::MAX_SYNC_PAYLOAD_BYTES => {
                let payload: LanNotesPayload = serde_json::from_slice(body)?;
                Self::NotesSync(notes::validate_payload(&payload)?)
            }
            _ => return Err(invalid()),
        })
    }
}
