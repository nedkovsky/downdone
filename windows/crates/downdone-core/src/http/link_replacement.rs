use crate::http::policy::{is_attachment_disposition, validate_url_with_policy, HttpError};
use crate::http::resolvers::{
    classify_cloud_link_error, classify_resolved_link, is_html_content_type,
    is_html_expected_file, looks_like_html_payload, parse_content_range,
    send_following_safe_redirects_with_if_range, CloudBrowserRequiredReason,
    CloudLinkDisposition, HttpResolverClient, ResolvedLink, ResolvedLinkKind,
    DEFAULT_BROWSER_GUIDANCE,
};
use crate::models::download_job::{DownloadEngineKind, DownloadJob};
use futures_util::StreamExt;
use reqwest::header::{CONTENT_DISPOSITION, CONTENT_ENCODING, CONTENT_LENGTH, CONTENT_RANGE, CONTENT_TYPE, ETAG, LAST_MODIFIED};
use reqwest::Method;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, HashSet};
use std::ffi::OsString;
use std::future::Future;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::pin::Pin;
use std::sync::Arc;
use std::time::Duration;
use url::Url;

pub mod metadata_keys {
    pub const VERSION: &str = "identityEvidenceVersion";
    pub const PROVIDER_ID: &str = "identityProviderID";
    pub const PROVIDER_OBJECT_ID: &str = "identityProviderObjectID";
    pub const PROVIDER_REVISION: &str = "identityProviderRevision";
    pub const CONTENT_SHA256: &str = "sha256";
    pub const ORIGIN_HOST: &str = "identityOriginHost";
    pub const CANONICAL_URL: &str = "identityCanonicalURL";
    pub const STRONG_ETAG: &str = "identityStrongETag";
    pub const LAST_MODIFIED: &str = "identityLastModified";
    pub const EXPECTED_TOTAL_SIZE: &str = "identityExpectedSize";
    pub const ENGINE_KIND: &str = "identityEngineKind";
    pub const PARTIAL_FORMAT: &str = "identityPartialFormat";
    pub const LOCAL_PREFIX_LENGTH: &str = "identityLocalPrefixLength";
    pub const LOCAL_PREFIX_SHA256: &str = "identityLocalPrefixSHA256";
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum PartialFormatKind {
    None,
    ContiguousPart,
    Aria2Control,
    DirectFile,
    ArchiveStaging,
}

impl PartialFormatKind {
    pub fn as_str(&self) -> &'static str {
        match self {
            Self::None => "none",
            Self::ContiguousPart => "contiguousPart",
            Self::Aria2Control => "aria2Control",
            Self::DirectFile => "directFile",
            Self::ArchiveStaging => "archiveStaging",
        }
    }

    pub fn from_str_loose(s: &str) -> Self {
        match s.trim() {
            "contiguousPart" => Self::ContiguousPart,
            "aria2Control" => Self::Aria2Control,
            "directFile" => Self::DirectFile,
            "archiveStaging" => Self::ArchiveStaging,
            _ => Self::None,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DownloadIdentityEvidence {
    pub version: u32,
    pub provider_id: Option<String>,
    pub provider_object_id: Option<String>,
    pub provider_revision: Option<String>,
    pub content_sha256: Option<String>,
    pub origin_host: Option<String>,
    pub canonical_url: Option<String>,
    pub strong_etag: Option<String>,
    pub last_modified: Option<String>,
    pub expected_total_size: Option<u64>,
    pub engine_kind: Option<DownloadEngineKind>,
    pub partial_format: PartialFormatKind,
    pub local_prefix_length: u64,
    pub local_prefix_sha256: Option<String>,
}

impl Default for DownloadIdentityEvidence {
    fn default() -> Self {
        Self {
            version: 1,
            provider_id: None,
            provider_object_id: None,
            provider_revision: None,
            content_sha256: None,
            origin_host: None,
            canonical_url: None,
            strong_etag: None,
            last_modified: None,
            expected_total_size: None,
            engine_kind: None,
            partial_format: PartialFormatKind::None,
            local_prefix_length: 0,
            local_prefix_sha256: None,
        }
    }
}

impl DownloadIdentityEvidence {
    pub fn is_legacy_without_proof(&self) -> bool {
        self.provider_object_id.is_none()
            && self.content_sha256.is_none()
            && self.strong_etag.is_none()
            && self.local_prefix_sha256.is_none()
    }

    pub fn if_range_validator(&self) -> Option<&str> {
        if let Some(etag) = self.strong_etag.as_deref().and_then(strong_etag) {
            // Return reference into self.strong_etag cleanly
            let _ = etag;
            return self.strong_etag.as_deref();
        }
        self.last_modified
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
    }

    pub fn apply_to_metadata(&self, metadata: &mut BTreeMap<String, String>) {
        metadata.insert(metadata_keys::VERSION.to_string(), self.version.to_string());
        if let Some(ref pid) = self.provider_id.as_deref().and_then(cleaned_non_empty) {
            metadata.insert(metadata_keys::PROVIDER_ID.to_string(), pid.clone());
        }
        if let Some(obj) = self.provider_object_id.as_deref().and_then(cleaned_non_empty) {
            metadata.insert(metadata_keys::PROVIDER_OBJECT_ID.to_string(), obj);
        }
        if let Some(rev) = self.provider_revision.as_deref().and_then(cleaned_non_empty) {
            metadata.insert(metadata_keys::PROVIDER_REVISION.to_string(), rev);
        }
        if let Some(sha) = self.content_sha256.as_deref().and_then(normalized_sha256) {
            metadata.insert(metadata_keys::CONTENT_SHA256.to_string(), sha);
        }
        if let Some(host) = self.origin_host.as_deref().and_then(cleaned_non_empty) {
            metadata.insert(metadata_keys::ORIGIN_HOST.to_string(), host.to_lowercase());
        }
        if let Some(canon) = self.canonical_url.as_deref().and_then(cleaned_non_empty) {
            metadata.insert(metadata_keys::CANONICAL_URL.to_string(), canon);
        }
        if let Some(etag) = self.strong_etag.as_deref().and_then(strong_etag) {
            metadata.insert(metadata_keys::STRONG_ETAG.to_string(), etag);
        }
        if let Some(lm) = self.last_modified.as_deref().and_then(cleaned_non_empty) {
            metadata.insert(metadata_keys::LAST_MODIFIED.to_string(), lm);
        }
        if let Some(total) = self.expected_total_size {
            metadata.insert(metadata_keys::EXPECTED_TOTAL_SIZE.to_string(), total.to_string());
        }
        if let Some(engine) = self.engine_kind {
            if let Ok(json_val) = serde_json::to_string(&engine) {
                let raw = json_val.trim_matches('"').to_string();
                metadata.insert(metadata_keys::ENGINE_KIND.to_string(), raw);
            }
        }
        metadata.insert(
            metadata_keys::PARTIAL_FORMAT.to_string(),
            self.partial_format.as_str().to_string(),
        );
        metadata.insert(
            metadata_keys::LOCAL_PREFIX_LENGTH.to_string(),
            self.local_prefix_length.to_string(),
        );
        if let Some(prefix_sha) = self.local_prefix_sha256.as_deref().and_then(normalized_sha256) {
            metadata.insert(metadata_keys::LOCAL_PREFIX_SHA256.to_string(), prefix_sha);
        }
    }

    pub fn from_metadata(metadata: &BTreeMap<String, String>, job: Option<&DownloadJob>) -> Self {
        let provider_id = metadata
            .get(metadata_keys::PROVIDER_ID)
            .and_then(|s| cleaned_non_empty(s))
            .or_else(|| job.map(|j| j.persisted.provider_id.clone()));

        let engine_kind = metadata
            .get(metadata_keys::ENGINE_KIND)
            .and_then(|s| serde_json::from_str::<DownloadEngineKind>(&format!("\"{s}\"")).ok())
            .or_else(|| job.map(|j| j.persisted.engine_id));

        let expected_total_size = metadata
            .get(metadata_keys::EXPECTED_TOTAL_SIZE)
            .and_then(|s| s.trim().parse::<u64>().ok())
            .or_else(|| {
                job.and_then(|j| {
                    j.persisted
                        .expected_size
                        .or(j.persisted.total_bytes)
                        .and_then(|v| u64::try_from(v).ok())
                })
            });

        let canonical_url = metadata
            .get(metadata_keys::CANONICAL_URL)
            .and_then(|s| cleaned_non_empty(s))
            .or_else(|| {
                let raw = metadata
                    .get("sourcePage")
                    .and_then(|s| cleaned_non_empty(s))
                    .or_else(|| job.and_then(|j| cleaned_non_empty(&j.persisted.source_path)));
                raw.and_then(|r| Url::parse(&r).ok().map(|u| sanitize_identity_url(&u)))
            });

        let origin_host = metadata
            .get(metadata_keys::ORIGIN_HOST)
            .and_then(|s| cleaned_non_empty(s))
            .map(|h| h.to_lowercase())
            .or_else(|| {
                canonical_url
                    .as_deref()
                    .and_then(|c| Url::parse(c).ok())
                    .and_then(|u| u.host_str().map(|h| h.to_lowercase()))
            });

        Self {
            version: metadata
                .get(metadata_keys::VERSION)
                .and_then(|s| s.trim().parse::<u32>().ok())
                .unwrap_or(1),
            provider_id,
            provider_object_id: metadata
                .get(metadata_keys::PROVIDER_OBJECT_ID)
                .and_then(|s| cleaned_non_empty(s)),
            provider_revision: metadata
                .get(metadata_keys::PROVIDER_REVISION)
                .and_then(|s| cleaned_non_empty(s)),
            content_sha256: metadata
                .get(metadata_keys::CONTENT_SHA256)
                .and_then(|s| normalized_sha256(s)),
            origin_host,
            canonical_url,
            strong_etag: metadata
                .get(metadata_keys::STRONG_ETAG)
                .and_then(|s| strong_etag(s)),
            last_modified: metadata
                .get(metadata_keys::LAST_MODIFIED)
                .and_then(|s| cleaned_non_empty(s)),
            expected_total_size,
            engine_kind,
            partial_format: metadata
                .get(metadata_keys::PARTIAL_FORMAT)
                .map(|s| PartialFormatKind::from_str_loose(s))
                .unwrap_or(PartialFormatKind::None),
            local_prefix_length: metadata
                .get(metadata_keys::LOCAL_PREFIX_LENGTH)
                .and_then(|s| s.trim().parse::<u64>().ok())
                .unwrap_or(0),
            local_prefix_sha256: metadata
                .get(metadata_keys::LOCAL_PREFIX_SHA256)
                .and_then(|s| normalized_sha256(s)),
        }
    }
}

pub fn sanitize_identity_url(url: &Url) -> String {
    let mut sanitized = url.clone();
    let _ = sanitized.set_username("");
    let _ = sanitized.set_password(None);
    sanitized.set_fragment(None);

    let safe_keys: HashSet<&'static str> = ["id", "resourcekey", "rlkey"].into_iter().collect();
    let kept: Vec<(String, String)> = sanitized
        .query_pairs()
        .filter(|(k, _)| safe_keys.contains(k.to_ascii_lowercase().as_str()))
        .map(|(k, v)| (k.into_owned(), v.into_owned()))
        .collect();
    if kept.is_empty() {
        sanitized.set_query(None);
    } else {
        let mut ser = url::form_urlencoded::Serializer::new(String::new());
        for (k, v) in kept {
            ser.append_pair(&k, &v);
        }
        let q = ser.finish();
        sanitized.set_query(Some(&q));
    }
    sanitized.to_string()
}

pub fn strong_etag(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() || trimmed.starts_with("W/") || trimmed.starts_with("w/") {
        return None;
    }
    Some(trimmed.to_string())
}

pub fn normalized_sha256(raw: &str) -> Option<String> {
    let cleaned = raw.trim().to_ascii_lowercase();
    if cleaned.len() == 64 && cleaned.chars().all(|c| matches!(c, '0'..='9' | 'a'..='f')) {
        Some(cleaned)
    } else {
        None
    }
}

pub fn cleaned_non_empty(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        None
    } else {
        Some(trimmed.to_string())
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Aria2ControlStateSummary {
    pub version: u16,
    pub piece_length: u32,
    pub total_length: u64,
    pub upload_length: u64,
    pub bitfield: Vec<u8>,
    pub num_in_flight_pieces: u32,
    pub has_sparse_holes: bool,
    pub contiguous_completed_pieces: usize,
    pub contiguous_byte_length: u64,
}

impl Aria2ControlStateSummary {
    pub fn parse(data: &[u8]) -> Option<Self> {
        if data.len() < 34 {
            return None;
        }
        let mut offset = 0usize;

        let read_u16 = |off: &mut usize| -> Option<u16> {
            let end = off.checked_add(2)?;
            if end > data.len() {
                return None;
            }
            let val = u16::from_be_bytes([data[*off], data[*off + 1]]);
            *off = end;
            Some(val)
        };
        let read_u32 = |off: &mut usize| -> Option<u32> {
            let end = off.checked_add(4)?;
            if end > data.len() {
                return None;
            }
            let val = u32::from_be_bytes([data[*off], data[*off + 1], data[*off + 2], data[*off + 3]]);
            *off = end;
            Some(val)
        };
        let read_u64 = |off: &mut usize| -> Option<u64> {
            let end = off.checked_add(8)?;
            if end > data.len() {
                return None;
            }
            let val = u64::from_be_bytes(data[*off..end].try_into().ok()?);
            *off = end;
            Some(val)
        };

        let version = read_u16(&mut offset)?;
        if version != 1 {
            return None;
        }
        let _ext = read_u32(&mut offset)?;
        let info_hash_len = read_u32(&mut offset)? as usize;
        if info_hash_len > 4096 || offset.checked_add(info_hash_len)? > data.len() {
            return None;
        }
        offset += info_hash_len;

        let piece_length = read_u32(&mut offset)?;
        if piece_length == 0 {
            return None;
        }
        let total_length = read_u64(&mut offset)?;
        let upload_length = read_u64(&mut offset)?;
        let bitfield_len = read_u32(&mut offset)? as usize;
        if bitfield_len > 16 * 1024 * 1024 || offset.checked_add(bitfield_len)? > data.len() {
            return None;
        }
        let bitfield = data[offset..offset + bitfield_len].to_vec();
        offset += bitfield_len;

        let num_in_flight_pieces = read_u32(&mut offset)?;

        let total_pieces_u64 = if total_length == 0 {
            0
        } else {
            total_length.div_ceil(u64::from(piece_length))
        };
        if total_pieces_u64 > (bitfield.len() as u64).saturating_mul(8) {
            return None;
        }
        let total_pieces = usize::try_from(total_pieces_u64).ok()?;
        let mut contiguous = 0usize;
        let mut saw_zero = false;
        let mut has_sparse_holes = false;

        for piece_idx in 0..total_pieces {
            let byte_idx = piece_idx / 8;
            let bit_mask = 0x80u8 >> (piece_idx % 8);
            let is_set = (bitfield[byte_idx] & bit_mask) != 0;
            if is_set {
                if saw_zero {
                    has_sparse_holes = true;
                } else {
                    contiguous += 1;
                }
            } else {
                saw_zero = true;
            }
        }

        let raw_contiguous = (contiguous as u64).saturating_mul(u64::from(piece_length));
        let contiguous_byte_length = raw_contiguous.min(total_length);

        Some(Self {
            version,
            piece_length,
            total_length,
            upload_length,
            bitfield,
            num_in_flight_pieces,
            has_sparse_holes,
            contiguous_completed_pieces: contiguous,
            contiguous_byte_length,
        })
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LocalPartialInspection {
    pub partial_path: Option<PathBuf>,
    pub sidecar_path: Option<PathBuf>,
    pub aria2_state_path: Option<PathBuf>,
    pub format: PartialFormatKind,
    pub confirmed_prefix_length: u64,
    pub prefix_sha256: Option<String>,
    pub sidecar_identity_matches: bool,
    pub sidecar_etag: Option<String>,
    pub sidecar_last_modified: Option<String>,
    pub incompatible_reason: Option<String>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct HttpSidecarDisk {
    identity: String,
    #[serde(default)]
    etag: Option<String>,
    #[serde(default)]
    strong_etag: Option<String>,
    #[serde(default, alias = "last_modified")]
    last_modified: Option<String>,
}

impl LocalPartialInspection {
    pub fn inspect(job: &DownloadJob, compute_prefix_hash: bool) -> Result<Self, String> {
        let dest = PathBuf::from(&job.persisted.local_path);
        let dest_exists = dest.is_file();
        let aria2_state = aria2_state_path(&dest);
        let aria2_exists = aria2_state.is_file();
        let http_sidecar = aria2_http_sidecar_path(&dest);

        let public_primary = prefixed_sidecar_base(&dest, ".downdone.part");
        let public_alt = prefixed_sidecar_base(&dest, ".downdone-part");
        let chosen_public_part = if public_primary.is_file() {
            Some(public_primary)
        } else if public_alt.is_file() {
            Some(public_alt)
        } else {
            None
        };

        if aria2_exists && chosen_public_part.is_some() {
            return Ok(Self {
                partial_path: Some(dest),
                sidecar_path: Some(http_sidecar),
                aria2_state_path: Some(aria2_state),
                format: PartialFormatKind::Aria2Control,
                confirmed_prefix_length: 0,
                prefix_sha256: None,
                sidecar_identity_matches: false,
                sidecar_etag: None,
                sidecar_last_modified: None,
                incompatible_reason: Some(
                    "Found conflicting partial files from multiple engines; restart cleanly."
                        .to_string(),
                ),
            });
        }

        if aria2_exists {
            if !dest_exists {
                return Ok(Self {
                    partial_path: None,
                    sidecar_path: Some(http_sidecar),
                    aria2_state_path: Some(aria2_state),
                    format: PartialFormatKind::Aria2Control,
                    confirmed_prefix_length: 0,
                    prefix_sha256: None,
                    sidecar_identity_matches: false,
                    sidecar_etag: None,
                    sidecar_last_modified: None,
                    incompatible_reason: Some(
                        "Found orphaned .aria2 control state without local partial data."
                            .to_string(),
                    ),
                });
            }

            let control_bytes = std::fs::read(&aria2_state)
                .map_err(|e| format!("failed to read .aria2 control state: {e}"))?;
            let Some(summary) = Aria2ControlStateSummary::parse(&control_bytes) else {
                return Ok(Self {
                    partial_path: Some(dest),
                    sidecar_path: Some(http_sidecar),
                    aria2_state_path: Some(aria2_state),
                    format: PartialFormatKind::Aria2Control,
                    confirmed_prefix_length: 0,
                    prefix_sha256: None,
                    sidecar_identity_matches: false,
                    sidecar_etag: None,
                    sidecar_last_modified: None,
                    incompatible_reason: Some(
                        "Unsupported or corrupted .aria2 control file.".to_string(),
                    ),
                });
            };

            if summary.has_sparse_holes {
                return Ok(Self {
                    partial_path: Some(dest),
                    sidecar_path: Some(http_sidecar),
                    aria2_state_path: Some(aria2_state),
                    format: PartialFormatKind::Aria2Control,
                    confirmed_prefix_length: 0,
                    prefix_sha256: None,
                    sidecar_identity_matches: false,
                    sidecar_etag: None,
                    sidecar_last_modified: None,
                    incompatible_reason: Some(
                        "Segmented partial download has non-contiguous pieces and cannot be verified sequentially."
                            .to_string(),
                    ),
                });
            }

            if summary.num_in_flight_pieces > 0 {
                return Ok(Self {
                    partial_path: Some(dest),
                    sidecar_path: Some(http_sidecar),
                    aria2_state_path: Some(aria2_state),
                    format: PartialFormatKind::Aria2Control,
                    confirmed_prefix_length: 0,
                    prefix_sha256: None,
                    sidecar_identity_matches: false,
                    sidecar_etag: None,
                    sidecar_last_modified: None,
                    incompatible_reason: Some(
                        "Incomplete in-flight pieces remain in .aria2 state; restart with a clean staging file."
                            .to_string(),
                    ),
                });
            }

            if let Some(expected_size) = job.persisted.expected_size.and_then(|v| u64::try_from(v).ok()) {
                if expected_size > 0 && summary.total_length != expected_size {
                    return Ok(Self {
                        partial_path: Some(dest),
                        sidecar_path: Some(http_sidecar),
                        aria2_state_path: Some(aria2_state),
                        format: PartialFormatKind::Aria2Control,
                        confirmed_prefix_length: 0,
                        prefix_sha256: None,
                        sidecar_identity_matches: false,
                        sidecar_etag: None,
                        sidecar_last_modified: None,
                        incompatible_reason: Some(
                            "Local .aria2 total size does not match the job.".to_string(),
                        ),
                    });
                }
            }

            let actual_size = std::fs::metadata(&dest).map(|m| m.len()).unwrap_or(0);
            if actual_size < summary.contiguous_byte_length {
                return Ok(Self {
                    partial_path: Some(dest),
                    sidecar_path: Some(http_sidecar),
                    aria2_state_path: Some(aria2_state),
                    format: PartialFormatKind::Aria2Control,
                    confirmed_prefix_length: 0,
                    prefix_sha256: None,
                    sidecar_identity_matches: false,
                    sidecar_etag: None,
                    sidecar_last_modified: None,
                    incompatible_reason: Some(
                        "Local partial file is shorter than recorded .aria2 contiguous prefix."
                            .to_string(),
                    ),
                });
            }

            let mut identity_matches = true;
            let mut sidecar_etag = None;
            let mut sidecar_lm = None;
            if http_sidecar.is_file() {
                if let Ok(raw) = std::fs::read(&http_sidecar) {
                    if let Ok(decoded) = serde_json::from_slice::<HttpSidecarDisk>(&raw) {
                        let expected_id = aria2_partial_identity_for_job(job);
                        identity_matches = decoded.identity == expected_id;
                        sidecar_etag = decoded.strong_etag.or(decoded.etag);
                        sidecar_lm = decoded.last_modified;
                        if !identity_matches {
                            return Ok(Self {
                                partial_path: Some(dest),
                                sidecar_path: Some(http_sidecar),
                                aria2_state_path: Some(aria2_state),
                                format: PartialFormatKind::Aria2Control,
                                confirmed_prefix_length: 0,
                                prefix_sha256: None,
                                sidecar_identity_matches: false,
                                sidecar_etag: None,
                                sidecar_last_modified: None,
                                incompatible_reason: Some(
                                    "Local partial sidecar belongs to a different download identity."
                                        .to_string(),
                                ),
                            });
                        }
                    }
                }
            }

            let confirmed = summary.contiguous_byte_length.min(actual_size);
            if confirmed == 0 && actual_size > 0 {
                return Ok(Self {
                    partial_path: Some(dest),
                    sidecar_path: http_sidecar.is_file().then_some(http_sidecar),
                    aria2_state_path: Some(aria2_state),
                    format: PartialFormatKind::Aria2Control,
                    confirmed_prefix_length: 0,
                    prefix_sha256: None,
                    sidecar_identity_matches: identity_matches,
                    sidecar_etag,
                    sidecar_last_modified: sidecar_lm,
                    incompatible_reason: Some(
                        "Local .aria2 partial file has no completed contiguous piece.".to_string(),
                    ),
                });
            }

            let prefix_sha256 = if compute_prefix_hash && confirmed > 0 {
                Some(streaming_sha256(&dest, confirmed)?)
            } else {
                None
            };

            return Ok(Self {
                partial_path: Some(dest),
                sidecar_path: http_sidecar.is_file().then_some(http_sidecar),
                aria2_state_path: Some(aria2_state),
                format: PartialFormatKind::Aria2Control,
                confirmed_prefix_length: confirmed,
                prefix_sha256,
                sidecar_identity_matches: identity_matches,
                sidecar_etag,
                sidecar_last_modified: sidecar_lm,
                incompatible_reason: None,
            });
        }

        if let Some(part_path) = chosen_public_part {
            let sidecar_path = sidecar_json_path(&part_path);
            let actual_size = std::fs::metadata(&part_path).map(|m| m.len()).unwrap_or(0);
            if actual_size > 0 && !sidecar_path.is_file() {
                return Ok(Self {
                    partial_path: Some(part_path),
                    sidecar_path: Some(sidecar_path),
                    aria2_state_path: None,
                    format: PartialFormatKind::ContiguousPart,
                    confirmed_prefix_length: 0,
                    prefix_sha256: None,
                    sidecar_identity_matches: false,
                    sidecar_etag: None,
                    sidecar_last_modified: None,
                    incompatible_reason: Some(
                        "Partial file sidecar metadata is missing; cannot verify origin.".to_string(),
                    ),
                });
            }

            let mut etag = None;
            let mut lm = None;
            if sidecar_path.is_file() {
                if let Ok(raw) = std::fs::read(&sidecar_path) {
                    if let Ok(decoded) = serde_json::from_slice::<HttpSidecarDisk>(&raw) {
                        etag = decoded.strong_etag.or(decoded.etag);
                        lm = decoded.last_modified;
                    }
                }
            }

            if let Some(exp) = job.persisted.expected_size.and_then(|v| u64::try_from(v).ok()) {
                if actual_size > exp {
                    return Ok(Self {
                        partial_path: Some(part_path),
                        sidecar_path: Some(sidecar_path),
                        aria2_state_path: None,
                        format: PartialFormatKind::ContiguousPart,
                        confirmed_prefix_length: 0,
                        prefix_sha256: None,
                        sidecar_identity_matches: false,
                        sidecar_etag: etag,
                        sidecar_last_modified: lm,
                        incompatible_reason: Some(
                            "Local partial file exceeds expected download size.".to_string(),
                        ),
                    });
                }
            }

            let prefix_sha256 = if compute_prefix_hash && actual_size > 0 {
                Some(streaming_sha256(&part_path, actual_size)?)
            } else {
                None
            };

            return Ok(Self {
                partial_path: Some(part_path),
                sidecar_path: sidecar_path.is_file().then_some(sidecar_path),
                aria2_state_path: None,
                format: PartialFormatKind::ContiguousPart,
                confirmed_prefix_length: actual_size,
                prefix_sha256,
                sidecar_identity_matches: true,
                sidecar_etag: etag,
                sidecar_last_modified: lm,
                incompatible_reason: None,
            });
        }

        Ok(Self {
            partial_path: None,
            sidecar_path: None,
            aria2_state_path: None,
            format: PartialFormatKind::None,
            confirmed_prefix_length: 0,
            prefix_sha256: None,
            sidecar_identity_matches: true,
            sidecar_etag: None,
            sidecar_last_modified: None,
            incompatible_reason: None,
        })
    }
}

pub fn streaming_sha256(path: &Path, byte_count: u64) -> Result<String, String> {
    let mut file =
        std::fs::File::open(path).map_err(|e| format!("failed opening partial file: {e}"))?;
    let mut hasher = Sha256::new();
    let mut remaining = byte_count;
    let mut buf = vec![0u8; 256 * 1024];
    while remaining > 0 {
        let to_read = (buf.len() as u64).min(remaining) as usize;
        let n = file
            .read(&mut buf[..to_read])
            .map_err(|e| format!("failed reading partial file for SHA-256: {e}"))?;
        if n == 0 {
            return Err("unexpected EOF while computing local prefix SHA-256".to_string());
        }
        hasher.update(&buf[..n]);
        remaining -= n as u64;
    }
    Ok(hex_lower(&hasher.finalize()))
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum StrictResumeValidationError {
    UnexpectedHttp200OnResume,
    InvalidContentRange(String),
    UnsupportedContentEncoding(String),
    ValidatorChangedBetweenVerifyAndResume { expected: String, actual: Option<String> },
    TruncatedOrOversizedBody,
    RangeNotSatisfiable,
    HtmlResponse(u16),
    HttpStatus(u16),
}

impl std::fmt::Display for StrictResumeValidationError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::UnexpectedHttp200OnResume => write!(
                f,
                "The server returned HTTP 200 instead of 206 Partial Content; resuming in place was aborted to prevent corrupting local data."
            ),
            Self::InvalidContentRange(d) => write!(f, "Invalid HTTP Content-Range response: {d}"),
            Self::UnsupportedContentEncoding(enc) => write!(
                f,
                "Server returned compressed Content-Encoding ({enc}), which is incompatible with byte-range resume."
            ),
            Self::ValidatorChangedBetweenVerifyAndResume { .. } => {
                write!(f, "The remote file version changed between verification and resume.")
            }
            Self::TruncatedOrOversizedBody => {
                write!(f, "The remote server returned fewer or more bytes than declared.")
            }
            Self::RangeNotSatisfiable => {
                write!(f, "The server rejected the byte range (HTTP 416).")
            }
            Self::HtmlResponse(_) => {
                write!(f, "The server returned an HTML web page instead of the file.")
            }
            Self::HttpStatus(code) => write!(f, "Unexpected HTTP status {code}."),
        }
    }
}

impl std::error::Error for StrictResumeValidationError {}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HTTPRangeProbeResponse {
    pub status_code: u16,
    pub final_url: Url,
    pub content_type: Option<String>,
    pub content_disposition_attachment: bool,
    pub content_encoding: Option<String>,
    pub content_range_start: Option<u64>,
    pub content_range_end: Option<u64>,
    pub content_range_total: Option<u64>,
    pub content_length: Option<u64>,
    pub raw_etag: Option<String>,
    pub last_modified: Option<String>,
    pub wire_bytes_received: u64,
    pub sha256_digest: Option<String>,
    pub html_sniffed: bool,
    pub body_too_short_or_long: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum LinkReplacementVerificationOutcome {
    VerifiedDirectResume {
        evidence: DownloadIdentityEvidence,
        resolved_url: String,
        resume_offset: u64,
        verification_wire_bytes: u64,
        if_range_validator: Option<String>,
    },
    RequiresPrefixVerification {
        prefix_length: u64,
        candidate_evidence: DownloadIdentityEvidence,
        resolved_url: String,
        verification_wire_bytes: u64,
    },
    Mismatch(String),
    RangeUnsupported(String),
    IncompatiblePartialState(String),
    BrowserRequired {
        reason: CloudBrowserRequiredReason,
        page_url: Option<String>,
        message: String,
    },
    PolicyBlocked(String),
    NetworkUnavailable(String),
}

pub type ResolveFn = Arc<
    dyn Fn(String) -> Pin<Box<dyn Future<Output = Result<ResolvedLink, HttpError>> + Send>>
        + Send
        + Sync,
>;

pub type RangeFetchFn = Arc<
    dyn Fn(
            Url,
            u64,
            u64,
            Option<String>,
            bool,
        ) -> Pin<Box<dyn Future<Output = Result<HTTPRangeProbeResponse, String>> + Send>>
        + Send
        + Sync,
>;

#[derive(Clone)]
pub struct DownloadLinkReplacementVerifier {
    allow_private_for_tests: bool,
    resolver: ResolveFn,
    range_fetcher: RangeFetchFn,
}

impl Default for DownloadLinkReplacementVerifier {
    fn default() -> Self {
        Self::new(false)
    }
}

impl DownloadLinkReplacementVerifier {
    pub fn new(allow_private_for_tests: bool) -> Self {
        let resolver: ResolveFn = Arc::new(move |raw_url| {
            Box::pin(async move {
                HttpResolverClient::with_test_policy(allow_private_for_tests, None)
                    .resolve_link(&raw_url)
                    .await
            })
        });
        let range_fetcher: RangeFetchFn = Arc::new(move |url, start, end, if_range, hash| {
            Box::pin(async move {
                perform_default_range_fetch(&url, start, end, if_range.as_deref(), hash, allow_private_for_tests)
                    .await
            })
        });
        Self {
            allow_private_for_tests,
            resolver,
            range_fetcher,
        }
    }

    pub fn with_custom_transport(
        allow_private_for_tests: bool,
        resolver: ResolveFn,
        range_fetcher: RangeFetchFn,
    ) -> Self {
        Self {
            allow_private_for_tests,
            resolver,
            range_fetcher,
        }
    }

    pub fn validate_content_encoding(raw: Option<&str>) -> Result<(), StrictResumeValidationError> {
        let Some(trimmed) = raw.and_then(cleaned_non_empty) else {
            return Ok(());
        };
        if trimmed.eq_ignore_ascii_case("identity") {
            return Ok(());
        }
        Err(StrictResumeValidationError::UnsupportedContentEncoding(trimmed))
    }

    #[allow(clippy::too_many_arguments)]
    pub fn validate_resume_http_response(
        status_code: u16,
        current_offset: u64,
        content_range_header: Option<&str>,
        content_length: Option<u64>,
        content_encoding: Option<&str>,
        response_raw_etag: Option<&str>,
        response_last_modified: Option<&str>,
        pinned_validator: Option<&str>,
        expected_total: Option<u64>,
        strict_206_only: bool,
    ) -> Result<Option<u64>, StrictResumeValidationError> {
        Self::validate_content_encoding(content_encoding)?;

        if status_code == 416 {
            return Err(StrictResumeValidationError::RangeNotSatisfiable);
        }
        if status_code == 200 {
            if strict_206_only && current_offset > 0 {
                return Err(StrictResumeValidationError::UnexpectedHttp200OnResume);
            }
            return Ok(content_length);
        }
        if status_code != 206 {
            return Err(StrictResumeValidationError::HttpStatus(status_code));
        }

        let header = content_range_header.ok_or_else(|| {
            StrictResumeValidationError::InvalidContentRange("<missing>".to_string())
        })?;
        let parsed = parse_content_range(header)
            .ok_or_else(|| StrictResumeValidationError::InvalidContentRange(header.to_string()))?;
        if parsed.start != current_offset {
            return Err(StrictResumeValidationError::InvalidContentRange(
                header.to_string(),
            ));
        }

        if let Some(pinned) = pinned_validator.and_then(cleaned_non_empty) {
            let actual = response_raw_etag
                .and_then(strong_etag)
                .or_else(|| response_last_modified.and_then(cleaned_non_empty));
            if let Some(ref actual_val) = actual {
                if actual_val != &pinned {
                    return Err(
                        StrictResumeValidationError::ValidatorChangedBetweenVerifyAndResume {
                            expected: pinned,
                            actual,
                        },
                    );
                }
            }
        }

        let resolved_total = parsed
            .total
            .or_else(|| content_length.map(|cl| current_offset.saturating_add(cl)))
            .or(Some(parsed.end.saturating_add(1)));

        if let (Some(exp), Some(res_tot)) = (expected_total, resolved_total) {
            if exp != res_tot {
                return Err(StrictResumeValidationError::InvalidContentRange(format!(
                    "Total {res_tot} does not match expected {exp}"
                )));
            }
        }
        if let Some(res_tot) = resolved_total {
            if parsed.end >= res_tot {
                return Err(StrictResumeValidationError::InvalidContentRange(
                    header.to_string(),
                ));
            }
        }

        Ok(resolved_total)
    }

    pub async fn verify(
        &self,
        job: &DownloadJob,
        candidate_url_str: &str,
        pre_resolved: Option<ResolvedLink>,
        extra_candidate_metadata: Option<&BTreeMap<String, String>>,
        allow_full_prefix_read: bool,
    ) -> LinkReplacementVerificationOutcome {
        let trimmed = candidate_url_str.trim();
        let candidate_url = match validate_url_with_policy(trimmed, self.allow_private_for_tests) {
            Ok(u) => u,
            Err(err) => {
                let disp = classify_cloud_link_error(
                    &err,
                    Some(trimmed),
                    None,
                    None,
                    false,
                    false,
                    self.allow_private_for_tests,
                );
                return match disp {
                    CloudLinkDisposition::PolicyBlocked { message } => {
                        LinkReplacementVerificationOutcome::PolicyBlocked(message)
                    }
                    _ => LinkReplacementVerificationOutcome::PolicyBlocked(err.to_string()),
                };
            }
        };

        let inspection = match LocalPartialInspection::inspect(job, true) {
            Ok(i) => i,
            Err(e) => return LinkReplacementVerificationOutcome::IncompatiblePartialState(e),
        };
        if let Some(reason) = inspection.incompatible_reason {
            return LinkReplacementVerificationOutcome::IncompatiblePartialState(reason);
        }

        let mut old_evidence = DownloadIdentityEvidence::from_metadata(&job.persisted.metadata, Some(job));
        if inspection.confirmed_prefix_length > 0 {
            old_evidence.local_prefix_length = inspection.confirmed_prefix_length;
            old_evidence.local_prefix_sha256 = inspection.prefix_sha256.clone();
            old_evidence.partial_format = inspection.format;
            if old_evidence.strong_etag.is_none() {
                old_evidence.strong_etag = inspection.sidecar_etag.as_deref().and_then(strong_etag);
            }
            if old_evidence.last_modified.is_none() {
                old_evidence.last_modified = inspection.sidecar_last_modified.clone();
            }
        }

        let resolved = match pre_resolved {
            Some(r) => r,
            None => match (self.resolver)(trimmed.to_string()).await {
                Ok(r) => r,
                Err(err) => {
                    let disp = classify_cloud_link_error(
                        &err,
                        Some(trimmed),
                        None,
                        None,
                        false,
                        false,
                        self.allow_private_for_tests,
                    );
                    return match disp {
                        CloudLinkDisposition::BrowserRequired {
                            reason,
                            page_url,
                            message,
                        } => LinkReplacementVerificationOutcome::BrowserRequired {
                            reason,
                            page_url: Some(page_url),
                            message,
                        },
                        CloudLinkDisposition::PolicyBlocked { message } => {
                            LinkReplacementVerificationOutcome::PolicyBlocked(message)
                        }
                        CloudLinkDisposition::NetworkUnavailable { message } => {
                            LinkReplacementVerificationOutcome::NetworkUnavailable(message)
                        }
                        CloudLinkDisposition::AccessDeniedOrRemoved { reason, .. } => {
                            LinkReplacementVerificationOutcome::NetworkUnavailable(reason)
                        }
                        _ => LinkReplacementVerificationOutcome::NetworkUnavailable(err.to_string()),
                    };
                }
            },
        };

        if matches!(resolved.kind, ResolvedLinkKind::HtmlPage { .. }) {
            let disp = classify_resolved_link(&resolved, false);
            return match disp {
                CloudLinkDisposition::BrowserRequired {
                    reason,
                    page_url,
                    message,
                } => LinkReplacementVerificationOutcome::BrowserRequired {
                    reason,
                    page_url: Some(page_url),
                    message,
                },
                CloudLinkDisposition::PolicyBlocked { message } => {
                    LinkReplacementVerificationOutcome::PolicyBlocked(message)
                }
                _ => LinkReplacementVerificationOutcome::BrowserRequired {
                    reason: CloudBrowserRequiredReason::WebPage,
                    page_url: Some(resolved.original_url),
                    message: DEFAULT_BROWSER_GUIDANCE.to_string(),
                },
            };
        }

        let fetch_url_str = resolved
            .direct_url
            .clone()
            .unwrap_or_else(|| resolved.original_url.clone());
        let target_fetch_url = match validate_url_with_policy(&fetch_url_str, self.allow_private_for_tests) {
            Ok(u) => u,
            Err(e) => return LinkReplacementVerificationOutcome::PolicyBlocked(e.to_string()),
        };

        let mut total_wire_bytes = 0u64;
        let probe = match (self.range_fetcher)(target_fetch_url.clone(), 0, 0, None, false).await {
            Ok(p) => {
                total_wire_bytes = total_wire_bytes.saturating_add(p.wire_bytes_received);
                p
            }
            Err(e) => return LinkReplacementVerificationOutcome::NetworkUnavailable(e),
        };

        if let Err(enc_err) = Self::validate_content_encoding(probe.content_encoding.as_deref()) {
            return LinkReplacementVerificationOutcome::RangeUnsupported(enc_err.to_string());
        }

        if (200..=299).contains(&probe.status_code)
            && (probe.html_sniffed || is_html_content_type(probe.content_type.as_deref()))
            && !probe.content_disposition_attachment
            && !is_html_expected_file(&job.persisted.name)
        {
            return LinkReplacementVerificationOutcome::BrowserRequired {
                reason: CloudBrowserRequiredReason::HtmlInsteadOfFile,
                page_url: Some(candidate_url.to_string()),
                message: DEFAULT_BROWSER_GUIDANCE.to_string(),
            };
        }

        if matches!(probe.status_code, 401 | 403 | 410) {
            return LinkReplacementVerificationOutcome::BrowserRequired {
                reason: CloudBrowserRequiredReason::AuthorizationRequired,
                page_url: Some(candidate_url.to_string()),
                message: DEFAULT_BROWSER_GUIDANCE.to_string(),
            };
        }

        if probe.status_code == 200 {
            if inspection.confirmed_prefix_length > 0 {
                return LinkReplacementVerificationOutcome::RangeUnsupported(
                    StrictResumeValidationError::UnexpectedHttp200OnResume.to_string(),
                );
            }
            let fresh_total = probe.content_length.or(resolved.size_bytes);
            if let (Some(old_t), Some(new_t)) = (old_evidence.expected_total_size, fresh_total) {
                if old_t != new_t {
                    return LinkReplacementVerificationOutcome::Mismatch(format!(
                        "Remote file size ({new_t}) does not match recorded size ({old_t})."
                    ));
                }
            }
            let ev = build_candidate_evidence(
                job,
                &candidate_url,
                &resolved,
                &probe,
                fresh_total,
                extra_candidate_metadata,
                0,
                None,
            );
            let validator = ev.if_range_validator().map(str::to_string);
            return LinkReplacementVerificationOutcome::VerifiedDirectResume {
                evidence: ev,
                resolved_url: target_fetch_url.to_string(),
                resume_offset: 0,
                verification_wire_bytes: total_wire_bytes,
                if_range_validator: validator,
            };
        }

        if probe.status_code != 206 {
            if probe.status_code == 416 {
                return LinkReplacementVerificationOutcome::RangeUnsupported(
                    StrictResumeValidationError::RangeNotSatisfiable.to_string(),
                );
            }
            return LinkReplacementVerificationOutcome::NetworkUnavailable(
                StrictResumeValidationError::HttpStatus(probe.status_code).to_string(),
            );
        }

        if probe.content_range_start != Some(0) || probe.content_range_end.is_none() {
            return LinkReplacementVerificationOutcome::RangeUnsupported(
                StrictResumeValidationError::InvalidContentRange("Expected bytes 0-0/*".to_string())
                    .to_string(),
            );
        }

        let Some(remote_total) = probe.content_range_total.or(resolved.size_bytes) else {
            return LinkReplacementVerificationOutcome::RangeUnsupported(
                "The remote server did not report an exact total size in Content-Range."
                    .to_string(),
            );
        };

        if let Some(old_t) = old_evidence.expected_total_size {
            if old_t != remote_total {
                return LinkReplacementVerificationOutcome::Mismatch(format!(
                    "Remote file size ({remote_total} bytes) differs from recorded size ({old_t} bytes)."
                ));
            }
        }

        if inspection.confirmed_prefix_length > remote_total {
            return LinkReplacementVerificationOutcome::Mismatch(format!(
                "Local partial prefix ({} bytes) is larger than remote file ({remote_total} bytes).",
                inspection.confirmed_prefix_length
            ));
        }

        let mut candidate_evidence = build_candidate_evidence(
            job,
            &candidate_url,
            &resolved,
            &probe,
            Some(remote_total),
            extra_candidate_metadata,
            inspection.confirmed_prefix_length,
            inspection.prefix_sha256.clone(),
        );

        // Hard contradictions
        if let (Some(old_obj), Some(new_obj)) = (
            old_evidence.provider_object_id.as_deref(),
            candidate_evidence.provider_object_id.as_deref(),
        ) {
            if old_obj != new_obj {
                return LinkReplacementVerificationOutcome::Mismatch(
                    "The replacement link points to a different cloud item.".to_string(),
                );
            }
        }
        if let (Some(old_rev), Some(new_rev)) = (
            old_evidence.provider_revision.as_deref(),
            candidate_evidence.provider_revision.as_deref(),
        ) {
            if old_rev != new_rev {
                return LinkReplacementVerificationOutcome::Mismatch(
                    "The cloud file revision changed since the download started.".to_string(),
                );
            }
        }
        if let (Some(old_sha), Some(new_sha)) = (
            old_evidence.content_sha256.as_deref(),
            candidate_evidence.content_sha256.as_deref(),
        ) {
            if old_sha != new_sha {
                return LinkReplacementVerificationOutcome::Mismatch(
                    "Remote SHA-256 hash does not match the recorded file.".to_string(),
                );
            }
        }
        if let (Some(old_host), Some(new_host), Some(old_canon), Some(new_canon), Some(old_etag), Some(new_etag)) = (
            old_evidence.origin_host.as_deref(),
            candidate_evidence.origin_host.as_deref(),
            old_evidence.canonical_url.as_deref(),
            candidate_evidence.canonical_url.as_deref(),
            old_evidence.strong_etag.as_deref(),
            candidate_evidence.strong_etag.as_deref(),
        ) {
            if old_host == new_host && old_canon == new_canon && old_etag != new_etag {
                return LinkReplacementVerificationOutcome::Mismatch(
                    "The server ETag changed on the same origin; the file may have been replaced."
                        .to_string(),
                );
            }
        }

        if inspection.confirmed_prefix_length == 0 {
            let validator = candidate_evidence.if_range_validator().map(str::to_string);
            return LinkReplacementVerificationOutcome::VerifiedDirectResume {
                evidence: candidate_evidence,
                resolved_url: target_fetch_url.to_string(),
                resume_offset: 0,
                verification_wire_bytes: total_wire_bytes,
                if_range_validator: validator,
            };
        }

        // Tier 1 strong proofs
        if let (Some(old_sha), Some(new_sha)) = (
            old_evidence.content_sha256.as_deref(),
            candidate_evidence.content_sha256.as_deref(),
        ) {
            if old_sha == new_sha {
                let validator = candidate_evidence.if_range_validator().map(str::to_string);
                return LinkReplacementVerificationOutcome::VerifiedDirectResume {
                    evidence: candidate_evidence,
                    resolved_url: target_fetch_url.to_string(),
                    resume_offset: inspection.confirmed_prefix_length,
                    verification_wire_bytes: total_wire_bytes,
                    if_range_validator: validator,
                };
            }
        }

        if let (Some(old_prov), Some(old_obj), Some(new_obj), Some(old_rev), Some(new_rev)) = (
            old_evidence.provider_id.as_deref(),
            old_evidence.provider_object_id.as_deref(),
            candidate_evidence.provider_object_id.as_deref(),
            old_evidence.provider_revision.as_deref(),
            candidate_evidence.provider_revision.as_deref(),
        ) {
            if old_prov == resolved.provider_id
                && old_prov != "http"
                && old_prov != "browser"
                && old_obj == new_obj
                && old_rev == new_rev
            {
                let validator = candidate_evidence.if_range_validator().map(str::to_string);
                return LinkReplacementVerificationOutcome::VerifiedDirectResume {
                    evidence: candidate_evidence,
                    resolved_url: target_fetch_url.to_string(),
                    resume_offset: inspection.confirmed_prefix_length,
                    verification_wire_bytes: total_wire_bytes,
                    if_range_validator: validator,
                };
            }
        }

        // Same-origin strong ETag match ONLY (never cross-origin!)
        if let (Some(old_host), Some(new_host), Some(old_canon), Some(new_canon), Some(old_etag), Some(new_etag)) = (
            old_evidence.origin_host.as_deref(),
            candidate_evidence.origin_host.as_deref(),
            old_evidence.canonical_url.as_deref(),
            candidate_evidence.canonical_url.as_deref(),
            old_evidence.strong_etag.as_deref(),
            candidate_evidence.strong_etag.as_deref(),
        ) {
            if old_host == new_host && old_canon == new_canon && old_etag == new_etag {
                let validator = candidate_evidence.if_range_validator().map(str::to_string);
                return LinkReplacementVerificationOutcome::VerifiedDirectResume {
                    evidence: candidate_evidence,
                    resolved_url: target_fetch_url.to_string(),
                    resume_offset: inspection.confirmed_prefix_length,
                    verification_wire_bytes: total_wire_bytes,
                    if_range_validator: validator,
                };
            }
        }

        // Tier 2: Full-prefix cryptographic check pinning server version
        let Some(pinned_validator) = candidate_evidence.if_range_validator().map(str::to_string) else {
            return LinkReplacementVerificationOutcome::RangeUnsupported(
                "The new link did not provide a strong ETag or Last-Modified validator to lock version during prefix verification."
                    .to_string(),
            );
        };

        let Some(local_prefix_sha) = inspection.prefix_sha256.clone() else {
            return LinkReplacementVerificationOutcome::IncompatiblePartialState(
                "Could not compute SHA-256 of the local partial prefix.".to_string(),
            );
        };

        if !allow_full_prefix_read {
            return LinkReplacementVerificationOutcome::RequiresPrefixVerification {
                prefix_length: inspection.confirmed_prefix_length,
                candidate_evidence,
                resolved_url: target_fetch_url.to_string(),
                verification_wire_bytes: total_wire_bytes,
            };
        }

        let prefix_fetch = match (self.range_fetcher)(
            target_fetch_url.clone(),
            0,
            inspection.confirmed_prefix_length - 1,
            Some(pinned_validator.clone()),
            true,
        )
        .await
        {
            Ok(p) => {
                total_wire_bytes = total_wire_bytes.saturating_add(p.wire_bytes_received);
                p
            }
            Err(e) => return LinkReplacementVerificationOutcome::NetworkUnavailable(e),
        };

        if let Err(enc_err) = Self::validate_content_encoding(prefix_fetch.content_encoding.as_deref()) {
            return LinkReplacementVerificationOutcome::RangeUnsupported(enc_err.to_string());
        }

        if prefix_fetch.status_code != 206 {
            return if prefix_fetch.status_code == 200 {
                LinkReplacementVerificationOutcome::RangeUnsupported(
                    StrictResumeValidationError::UnexpectedHttp200OnResume.to_string(),
                )
            } else if prefix_fetch.status_code == 416 {
                LinkReplacementVerificationOutcome::RangeUnsupported(
                    StrictResumeValidationError::RangeNotSatisfiable.to_string(),
                )
            } else {
                LinkReplacementVerificationOutcome::NetworkUnavailable(
                    StrictResumeValidationError::HttpStatus(prefix_fetch.status_code).to_string(),
                )
            };
        }

        if prefix_fetch.body_too_short_or_long
            || prefix_fetch.content_range_start != Some(0)
            || prefix_fetch.content_range_end != Some(inspection.confirmed_prefix_length - 1)
            || prefix_fetch.content_range_total != Some(remote_total)
        {
            return LinkReplacementVerificationOutcome::RangeUnsupported(
                StrictResumeValidationError::TruncatedOrOversizedBody.to_string(),
            );
        }

        let actual_validator = prefix_fetch
            .raw_etag
            .as_deref()
            .and_then(strong_etag)
            .or_else(|| prefix_fetch.last_modified.as_deref().and_then(cleaned_non_empty));
        if let Some(ref actual_val) = actual_validator {
            if actual_val != &pinned_validator {
                return LinkReplacementVerificationOutcome::Mismatch(
                    StrictResumeValidationError::ValidatorChangedBetweenVerifyAndResume {
                        expected: pinned_validator,
                        actual: actual_validator,
                    }
                    .to_string(),
                );
            }
        }

        if prefix_fetch.sha256_digest.as_deref() != Some(local_prefix_sha.as_str()) {
            return LinkReplacementVerificationOutcome::Mismatch(
                "The remote prefix bytes do not match the saved local partial file.".to_string(),
            );
        }

        candidate_evidence.local_prefix_length = inspection.confirmed_prefix_length;
        candidate_evidence.local_prefix_sha256 = Some(local_prefix_sha);

        LinkReplacementVerificationOutcome::VerifiedDirectResume {
            evidence: candidate_evidence,
            resolved_url: target_fetch_url.to_string(),
            resume_offset: inspection.confirmed_prefix_length,
            verification_wire_bytes: total_wire_bytes,
            if_range_validator: Some(pinned_validator),
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn build_candidate_evidence(
    job: &DownloadJob,
    candidate_url: &Url,
    resolved: &ResolvedLink,
    probe: &HTTPRangeProbeResponse,
    resolved_total: Option<u64>,
    extra_meta: Option<&BTreeMap<String, String>>,
    prefix_len: u64,
    prefix_sha256: Option<String>,
) -> DownloadIdentityEvidence {
    let host = probe
        .final_url
        .host_str()
        .or_else(|| candidate_url.host_str())
        .map(|h| h.to_lowercase());
    let canonical = sanitize_identity_url(candidate_url);
    let obj_id = extra_meta
        .and_then(|m| m.get(metadata_keys::PROVIDER_OBJECT_ID))
        .and_then(|s| cleaned_non_empty(s));
    let rev = extra_meta
        .and_then(|m| m.get(metadata_keys::PROVIDER_REVISION))
        .and_then(|s| cleaned_non_empty(s));
    let sha = resolved
        .sha256
        .as_deref()
        .and_then(normalized_sha256)
        .or_else(|| {
            extra_meta
                .and_then(|m| m.get(metadata_keys::CONTENT_SHA256))
                .and_then(|s| normalized_sha256(s))
        });

    let engine = match resolved.kind {
        ResolvedLinkKind::DirectHttp => Some(DownloadEngineKind::Aria2),
        ResolvedLinkKind::YandexPublicFile | ResolvedLinkKind::YandexPublicFolder => {
            Some(DownloadEngineKind::PublicHttp)
        }
        ResolvedLinkKind::GoogleDrivePublic
        | ResolvedLinkKind::DropboxPublic
        | ResolvedLinkKind::OneDrivePublic => Some(DownloadEngineKind::CloudPublic),
        ResolvedLinkKind::HtmlPage { .. } => Some(DownloadEngineKind::Aria2),
    };

    DownloadIdentityEvidence {
        version: 1,
        provider_id: Some(resolved.provider_id.clone()),
        provider_object_id: obj_id,
        provider_revision: rev,
        content_sha256: sha,
        origin_host: host,
        canonical_url: Some(canonical),
        strong_etag: probe.raw_etag.as_deref().and_then(strong_etag),
        last_modified: probe.last_modified.as_deref().and_then(cleaned_non_empty),
        expected_total_size: resolved_total
            .or_else(|| job.persisted.expected_size.and_then(|v| u64::try_from(v).ok())),
        engine_kind: engine,
        partial_format: if prefix_len > 0 {
            PartialFormatKind::ContiguousPart
        } else {
            PartialFormatKind::None
        },
        local_prefix_length: prefix_len,
        local_prefix_sha256: prefix_sha256,
    }
}

async fn perform_default_range_fetch(
    url: &Url,
    start_offset: u64,
    end_offset_inclusive: u64,
    if_range_validator: Option<&str>,
    compute_sha256: bool,
    allow_private_for_tests: bool,
) -> Result<HTTPRangeProbeResponse, String> {
    let range_hdr = format!("bytes={start_offset}-{end_offset_inclusive}");
    let expected_len = end_offset_inclusive.saturating_sub(start_offset).saturating_add(1);
    let (final_url, resp) = send_following_safe_redirects_with_if_range(
        url,
        Method::GET,
        Some(&range_hdr),
        if_range_validator,
        allow_private_for_tests,
        Duration::from_secs(30),
    )
    .await
    .map_err(|e| e.to_string())?;

    let status_code = resp.status().as_u16();
    let content_type = resp
        .headers()
        .get(CONTENT_TYPE)
        .and_then(|v| v.to_str().ok())
        .map(str::to_string);
    let content_disposition_attachment = resp
        .headers()
        .get(CONTENT_DISPOSITION)
        .and_then(|v| v.to_str().ok())
        .is_some_and(is_attachment_disposition);
    let content_encoding = resp
        .headers()
        .get(CONTENT_ENCODING)
        .and_then(|v| v.to_str().ok())
        .map(str::to_string);
    let content_range_hdr = resp
        .headers()
        .get(CONTENT_RANGE)
        .and_then(|v| v.to_str().ok())
        .map(str::to_string);
    let parsed_range = content_range_hdr.as_deref().and_then(parse_content_range);
    let content_length = resp
        .headers()
        .get(CONTENT_LENGTH)
        .and_then(|v| v.to_str().ok())
        .and_then(|s| s.trim().parse::<u64>().ok());
    let raw_etag = resp
        .headers()
        .get(ETAG)
        .and_then(|v| v.to_str().ok())
        .map(str::to_string);
    let last_modified = resp
        .headers()
        .get(LAST_MODIFIED)
        .and_then(|v| v.to_str().ok())
        .map(str::to_string);

    let mut wire_bytes = 0u64;
    let mut html_sniffed = false;
    let mut body_too_short_or_long = false;
    let mut hasher = compute_sha256.then(Sha256::new);

    if status_code == 206 || status_code == 200 {
        let cap = if status_code == 206 {
            expected_len.saturating_add(64)
        } else {
            4096
        };
        let mut stream = resp.bytes_stream();
        while let Some(chunk_res) = stream.next().await {
            let chunk = chunk_res.map_err(|e| e.to_string())?;
            if wire_bytes == 0 && !chunk.is_empty() {
                html_sniffed = looks_like_html_payload(&chunk);
            }
            wire_bytes = wire_bytes.saturating_add(chunk.len() as u64);
            if status_code == 200 && wire_bytes >= 512 {
                break;
            }
            if wire_bytes > cap {
                body_too_short_or_long = true;
                break;
            }
            if let Some(ref mut h) = hasher {
                h.update(&chunk);
            }
        }
        if status_code == 206 && wire_bytes != expected_len {
            body_too_short_or_long = true;
        }
    }

    let sha256_digest = hasher.map(|h| hex_lower(&h.finalize()));

    Ok(HTTPRangeProbeResponse {
        status_code,
        final_url,
        content_type,
        content_disposition_attachment,
        content_encoding,
        content_range_start: parsed_range.as_ref().map(|r| r.start),
        content_range_end: parsed_range.as_ref().map(|r| r.end),
        content_range_total: parsed_range.as_ref().and_then(|r| r.total),
        content_length,
        raw_etag,
        last_modified,
        wire_bytes_received: wire_bytes,
        sha256_digest,
        html_sniffed,
        body_too_short_or_long,
    })
}

fn aria2_state_path(dest: &Path) -> PathBuf {
    let mut os = OsString::from(dest.as_os_str());
    os.push(".aria2");
    PathBuf::from(os)
}

fn aria2_http_sidecar_path(dest: &Path) -> PathBuf {
    prefixed_sidecar_base(dest, ".downdone-http.json")
}

fn prefixed_sidecar_base(dest: &Path, suffix: &str) -> PathBuf {
    let parent = dest.parent().unwrap_or_else(|| Path::new(""));
    match dest.file_name() {
        Some(name) => {
            let mut os = OsString::from(".");
            os.push(name);
            os.push(suffix);
            parent.join(os)
        }
        None => {
            let mut os = OsString::from(dest.as_os_str());
            os.push(suffix);
            PathBuf::from(os)
        }
    }
}

fn sidecar_json_path(part_path: &Path) -> PathBuf {
    let mut os = OsString::from(part_path.as_os_str());
    os.push(".json");
    PathBuf::from(os)
}

fn aria2_partial_identity_for_job(job: &DownloadJob) -> String {
    let size = job
        .persisted
        .expected_size
        .map(|s| s.to_string())
        .unwrap_or_else(|| "unknown".to_string());
    let raw = format!("{}|{size}", job.persisted.source_path);
    hex_lower(&Sha256::digest(raw.as_bytes()))
}

fn hex_lower(bytes: &[u8]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(bytes.len() * 2);
    for &b in bytes {
        out.push(HEX[(b >> 4) as usize] as char);
        out.push(HEX[(b & 0x0F) as usize] as char);
    }
    out
}
