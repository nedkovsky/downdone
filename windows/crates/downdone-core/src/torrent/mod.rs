//! BitTorrent core: pure-Rust RFC 3174 SHA-1, strict Bencode, safe path policy,
//! `.torrent` & `magnet:` parsing, streaming `.torrent` creation, and `aria2c` BitTorrent engine.

pub mod bencode;
pub mod creator;
pub mod engine;
mod network;
pub mod parser;
pub mod path_policy;
pub mod port_mapper;
pub mod sha1;

use thiserror::Error;

#[derive(Debug, Error)]
pub enum TorrentError {
    #[error("input exceeds maximum allowed size of {limit_bytes} bytes")]
    TooLarge { limit_bytes: usize },

    #[error("bencode nesting exceeds maximum depth of {max_depth}")]
    NestingTooDeep { max_depth: usize },

    #[error("invalid bencode: {0}")]
    InvalidBencode(String),

    #[error("invalid torrent metadata: {0}")]
    InvalidMetadata(String),

    #[error("invalid magnet URI: {0}")]
    InvalidMagnet(String),

    #[error("missing required field: {0}")]
    MissingField(String),

    #[error("invalid field: {0}")]
    InvalidField(String),

    #[error("unsafe path: {0}")]
    UnsafePath(String),

    #[error("torrent contains no files")]
    NoFiles,

    #[error("too many files in torrent (limit: {limit})")]
    TooManyFiles { limit: usize },

    #[error("total torrent size overflow")]
    SizeOverflow,

    #[error("empty source: {0}")]
    EmptySource(String),

    #[error("unsupported torrent feature: {0}")]
    Unsupported(String),

    #[error("torrent engine error: {0}")]
    Engine(String),

    #[error("operation timed out: {0}")]
    Timeout(String),

    #[error("I/O error: {0}")]
    Io(#[from] std::io::Error),
}

pub use bencode::{decode, decode_with_info_span, encode, BencodeValue};
pub use creator::{create_torrent_from_path, optimal_piece_length, CreatedTorrent};
pub use engine::{
    build_aria2_args, clear_metadata_cache, resolve_magnet_metadata, TorrentDownloadEngine,
    TorrentRuntimeConfig,
};
pub use parser::{
    decode_base32, is_safe_tracker_url, normalize_info_hash, parse_magnet_uri, parse_torrent_bytes,
    ParsedMagnet, TorrentFileEntry, TorrentMetadata,
};
pub use path_policy::{validate_component, validate_relative_path};
pub use sha1::{hex as sha1_hex, sha1_digest, Sha1};
