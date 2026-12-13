use crate::preview::PreviewError;
use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};

pub const INITIAL_TAIL_READ_BYTES: usize = 65_557;
pub const MAX_CONCURRENT_RANGE_REQUESTS: usize = 3;
pub const MAX_CATALOG_MEMORY_BYTES: u64 = 64 * 1024 * 1024;
pub const STREAM_BUFFER_BYTES: usize = 4 * 1024 * 1024;
pub const MAX_INDEX_CACHE_BYTES: u64 = 100 * 1024 * 1024;
pub const MAX_ENTRIES_COUNT: usize = 500_000;
pub const MAX_CD_CHUNK_READ_BYTES: usize = 8 * 1024 * 1024;
pub const MAX_SINGLE_ENTRY_EXTRACT_BYTES: u64 = 32 * 1024 * 1024 * 1024;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ArchiveFormat {
    Zip,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub enum ArchiveFilenameEncoding {
    #[default]
    Auto,
    Utf8,
    Cp866,
    Cp1251,
    Cp437,
    ShiftJis,
    Latin1,
}

impl ArchiveFilenameEncoding {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Auto => "auto",
            Self::Utf8 => "utf8",
            Self::Cp866 => "cp866",
            Self::Cp1251 => "cp1251",
            Self::Cp437 => "cp437",
            Self::ShiftJis => "shiftJIS",
            Self::Latin1 => "latin1",
        }
    }

    pub fn from_wire(raw: &str) -> Self {
        match raw.trim().to_ascii_lowercase().as_str() {
            "utf8" | "utf-8" => Self::Utf8,
            "cp866" => Self::Cp866,
            "cp1251" | "windows-1251" => Self::Cp1251,
            "cp437" => Self::Cp437,
            "shiftjis" | "shift-jis" => Self::ShiftJis,
            "latin1" | "iso-8859-1" => Self::Latin1,
            _ => Self::Auto,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ArchiveCompressionMethod {
    Store,
    Deflate,
    Unsupported(u16),
}

impl ArchiveCompressionMethod {
    pub fn from_code(code: u16) -> Self {
        match code {
            0 => Self::Store,
            8 => Self::Deflate,
            other => Self::Unsupported(other),
        }
    }

    pub fn code(self) -> u16 {
        match self {
            Self::Store => 0,
            Self::Deflate => 8,
            Self::Unsupported(c) => c,
        }
    }

    pub fn is_supported(self) -> bool {
        matches!(self, Self::Store | Self::Deflate)
    }

    pub fn display_name(self) -> String {
        match self {
            Self::Store => "STORE".into(),
            Self::Deflate => "DEFLATE".into(),
            Self::Unsupported(code) => match code {
                9 => "Deflate64".into(),
                12 => "BZIP2".into(),
                14 => "LZMA".into(),
                93 => "Zstandard".into(),
                95 => "XZ".into(),
                99 => "AES".into(),
                other => format!("Method {other}"),
            },
        }
    }
}

#[derive(Debug, thiserror::Error)]
pub enum ArchiveError {
    #[error("This storage does not support selective archive reads: {reason}")]
    UnsupportedSource {
        size: Option<u64>,
        reason: String,
    },
    #[error("The selected file is not a valid ZIP archive.")]
    NotAZipArchive,
    #[error("Archive structure is corrupted: {0}")]
    CorruptedArchive(String),
    #[error("Multi-volume (split) ZIP archives are not supported.")]
    MultiVolumeUnsupported,
    #[error("Entry \"{0}\" is password-protected or encrypted.")]
    EncryptedArchive(String),
    #[error("Compression method {method} for \"{entry_name}\" is not supported.")]
    UnsupportedCompression { method: u16, entry_name: String },
    #[error("Archive catalog size ({bytes} bytes) exceeds {limit} byte limit.")]
    CatalogTooLarge { bytes: u64, limit: u64 },
    #[error("Archive contains {count} entries, exceeding the {limit} entry limit.")]
    TooManyEntries { count: usize, limit: usize },
    #[error("The archive changed in cloud storage. Refresh its contents and retry the download.")]
    VersionMismatch { expected: String, actual: String },
    #[error("Unsafe archive entry path blocked: {0}")]
    UnsafePath(String),
    #[error("Symbolic link inside archive is blocked for security: {0}")]
    SymlinkUnsupported(String),
    #[error("Decompressed data exceeded declared entry size (declared={declared}, actual={actual}).")]
    ZipBombDetected { declared: u64, actual: u64 },
    #[error("CRC32 checksum mismatch for \"{entry}\" (expected {expected:#010x}, actual {actual:#010x}).")]
    CrcMismatch {
        entry: String,
        expected: u32,
        actual: u32,
    },
    #[error("Decompressed size mismatch for \"{entry}\" (expected {expected}, actual {actual}).")]
    SizeMismatch {
        entry: String,
        expected: u64,
        actual: u64,
    },
    #[error("Not enough free disk space (required {required}, available {available}).")]
    InsufficientDiskSpace { required: u64, available: u64 },
    #[error("Authorization required: {0}")]
    AuthorizationRequired(String),
    #[error("Archive source unavailable: {0}")]
    OfflineOrUnavailable(String),
    #[error("Archive operation cancelled.")]
    Cancelled,
}

impl ArchiveError {
    pub fn from_preview_error(err: PreviewError) -> Self {
        match err {
            PreviewError::VersionMismatch { expected, actual } => {
                Self::VersionMismatch { expected, actual }
            }
            PreviewError::AuthorizationRequired(msg) => Self::AuthorizationRequired(msg),
            PreviewError::Cancelled => Self::Cancelled,
            PreviewError::EvictedPlaceholder { size } => Self::UnsupportedSource {
                size,
                reason: "This iCloud Drive file is stored only in the cloud and requires download first.".into(),
            },
            PreviewError::RangeIgnoredFullResponse
            | PreviewError::RangeUnsupported(_)
            | PreviewError::InvalidContentRange(_)
            | PreviewError::TruncatedResponse { .. } => Self::UnsupportedSource {
                size: None,
                reason: err.to_string(),
            },
            other => Self::OfflineOrUnavailable(other.to_string()),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ArchiveEntry {
    pub id: String,
    pub entry_index: i64,
    pub raw_name_bytes: Vec<u8>,
    pub raw_decoded_path: String,
    pub path: String,
    pub name: String,
    pub parent_path: String,
    pub is_directory: bool,
    pub compression_method: u16,
    pub compressed_size: u64,
    pub uncompressed_size: u64,
    pub crc32: u32,
    pub modified: Option<DateTime<Utc>>,
    pub local_header_offset: u64,
    pub general_purpose_flags: u16,
    pub external_attributes: u32,
    pub disk_number_start: u32,
    pub is_encrypted: bool,
    pub has_data_descriptor: bool,
    pub is_utf8_flagged: bool,
    pub has_unicode_path_extra: bool,
    pub unicode_extra_name: Option<String>,
    pub is_symlink: bool,
    pub data_offset: Option<u64>,
}

impl ArchiveEntry {
    pub fn method(&self) -> ArchiveCompressionMethod {
        ArchiveCompressionMethod::from_code(self.compression_method)
    }

    pub fn is_method_supported(&self) -> bool {
        self.method().is_supported()
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ArchiveSelectionSummary {
    pub selected_file_count: usize,
    pub total_file_count: usize,
    pub compressed_bytes: u64,
    pub uncompressed_bytes: u64,
    pub selected_folder_count: usize,
}
