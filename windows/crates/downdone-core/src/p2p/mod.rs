//! Internet P2P core: share link parser, strict STUN-only ICE policy,
//! safe disk manifest & chunk reader, and atomic staged receiver.

pub mod link;
pub mod manifest;
pub mod resume;

use thiserror::Error;

#[derive(Debug, Error)]
pub enum P2pError {
    #[error("invalid P2P share link: {0}")]
    InvalidLink(String),

    #[error("P2P share link is missing the #secret fragment")]
    MissingSecret,

    #[error("TURN relay server is forbidden by STUN-only policy: {0}")]
    RelayNotAllowed(String),

    #[error("invalid ICE server URL: {0}")]
    InvalidIceServer(String),

    #[error("no files selected for P2P transfer")]
    EmptySelection,

    #[error("symbolic link rejected: {0}")]
    SymlinkRejected(String),

    #[error("unsafe path: {0}")]
    UnsafePath(String),

    #[error("invalid manifest: {0}")]
    InvalidManifest(String),

    #[error("chunk size {requested} exceeds maximum {max} bytes")]
    ChunkTooLarge { requested: usize, max: usize },

    #[error("out-of-bounds read/write: {0}")]
    OutOfBounds(String),

    #[error("unknown file id: {0}")]
    UnknownFileId(u32),

    #[error("out-of-order chunk for file {file_id}: expected offset {expected_offset}, got {actual_offset}")]
    OutOfOrderChunk {
        file_id: u32,
        expected_offset: u64,
        actual_offset: u64,
    },

    #[error("incomplete transfer for file {file_id}: wrote {written} of {expected} bytes")]
    IncompleteTransfer {
        file_id: u32,
        written: u64,
        expected: u64,
    },

    #[error("SHA-256 mismatch for file {file_id}: expected {expected}, got {actual}")]
    ChecksumMismatch {
        file_id: u32,
        expected: String,
        actual: String,
    },

    #[error("file {0} has not been verified yet")]
    UnverifiedFile(u32),

    #[error("invalid receive session state: {0}")]
    InvalidState(String),

    #[error("I/O error: {0}")]
    Io(#[from] std::io::Error),
}

pub use link::{
    parse_p2p_share_link, validate_ice_servers, P2pShareLink, DEFAULT_SIGNALING_ORIGIN,
    DEFAULT_STUN_URL,
};
pub use manifest::{
    compute_file_sha256, prepare_send_manifest, read_image_for_thumbnail, read_verified_chunk,
    P2pManifest, P2pManifestFile, P2pReceiveSession, MAX_CHUNK_SIZE, MAX_THUMBNAIL_SOURCE_BYTES,
};
pub use resume::{
    compute_tail_hash, verify_sender_tail_hash, P2pResumeCheckpoint, P2pResumeStore,
    P2P_CHECKPOINT_INTERVAL_BYTES, P2P_CHECKPOINT_INTERVAL_SECS, P2P_LOCAL_RESUME_RETENTION_SECS,
    P2P_RESUME_WINDOW_SECS, P2P_TAIL_HASH_LEN,
};
