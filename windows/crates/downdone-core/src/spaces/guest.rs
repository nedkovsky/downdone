//! Trusted persistent guest identity, organizer pinning, and narrow purpose-bound signing.
//!
//! Private keys never leave Rust. There is intentionally no generic "sign arbitrary bytes"
//! operation. Every signature binds to an active, phase-checked guest session, space,
//! organizer key, role, and protocol domain.

use super::canvas::CanvasPoint;
use super::crypto::SpaceDeviceIdentity;
use super::models::{
    validate_identifier, validate_title, SpaceBoardPosition, SpaceOperation, SpaceOperationAction,
    SpaceRole,
};
use super::store::SharedSpaceStore;
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use base64::Engine as _;
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::sync::Mutex;
use url::Url;
use uuid::Uuid;

pub const MAX_GUEST_SESSIONS: usize = 32;
pub const MAX_DRAG_TOKEN: u64 = 9_007_199_254_740_991;
pub const MAX_SDP_BYTES: usize = 12_288;
pub const MAX_FRAME_BYTES: usize = 4_096;
pub const MAX_ZONE_TITLE_BYTES: usize = 256;
pub const MAX_DRAG_COORD: f64 = 1e7;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SpaceGuestTrustRecord {
    pub space_id: String,
    pub origin: String,
    pub organizer_device_id: String,
    pub organizer_public_key_b64: String,
    pub local_device_id: String,
    pub local_public_key_b64: String,
    pub enrolled_at_ms: i64,
    pub last_verified_at_ms: i64,
    #[serde(default)]
    pub revoked: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum GuestSessionError {
    #[error("invalid origin")]
    InvalidOrigin,
    #[error("invalid parameter: {0}")]
    InvalidParameter(&'static str),
    #[error("invalid public key")]
    InvalidPublicKey,
    #[error("invalid mode")]
    InvalidMode,
    #[error("space is not trusted for resume")]
    UntrustedSpace,
    #[error("trust record revoked")]
    TrustRevoked,
    #[error("organizer mismatch")]
    OrganizerMismatch,
    #[error("too many active guest sessions")]
    TooManySessions,
    #[error("guest session not found")]
    SessionNotFound,
    #[error("invalid session phase")]
    InvalidPhase,
    #[error("space mismatch")]
    SpaceMismatch,
    #[error("invite mismatch")]
    InviteMismatch,
    #[error("unauthorized role")]
    UnauthorizedRole,
    #[error("file status session mismatch")]
    FileStatusSessionMismatch,
    #[error("frame too large")]
    FrameTooLarge,
    #[error("store error: {0}")]
    Store(String),
    #[error("crypto error: {0}")]
    Crypto(String),
}

impl GuestSessionError {
    pub fn code(&self) -> &'static str {
        match self {
            Self::InvalidOrigin => "INVALID_ORIGIN",
            Self::InvalidParameter(_) => "INVALID_PARAMETER",
            Self::InvalidPublicKey => "INVALID_PUBLIC_KEY",
            Self::InvalidMode => "INVALID_MODE",
            Self::UntrustedSpace => "UNTRUSTED_SPACE",
            Self::TrustRevoked => "TRUST_REVOKED",
            Self::OrganizerMismatch => "ORGANIZER_MISMATCH",
            Self::TooManySessions => "TOO_MANY_SESSIONS",
            Self::SessionNotFound => "SESSION_NOT_FOUND",
            Self::InvalidPhase => "INVALID_PHASE",
            Self::SpaceMismatch => "SPACE_MISMATCH",
            Self::InviteMismatch => "INVITE_MISMATCH",
            Self::UnauthorizedRole => "UNAUTHORIZED_ROLE",
            Self::FileStatusSessionMismatch => "FILE_STATUS_SESSION_MISMATCH",
            Self::FrameTooLarge => "FRAME_TOO_LARGE",
            Self::Store(_) => "STORE_ERROR",
            Self::Crypto(_) => "CRYPTO_ERROR",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct GuestSessionBeginRequest {
    pub space_id: String,
    pub origin: String,
    pub mode: String,
    #[serde(default)]
    pub invite_id: Option<String>,
    #[serde(default)]
    pub expected_organizer_device_id: Option<String>,
    #[serde(default)]
    pub expected_organizer_public_key_b64: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct GuestSessionBeginResponse {
    pub route: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub guest_session_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub device_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub public_key_b64: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub organizer_device_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub organizer_public_key_b64: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct GuestSignJoinRequest {
    pub guest_session_id: String,
    pub space_id: String,
    pub invite_id: String,
    pub nonce: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct GuestSignatureResponse {
    pub signature: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct GuestConfirmAdmissionRequest {
    pub guest_session_id: String,
    pub space_id: String,
    pub role: String,
    pub organizer_device_id: String,
    pub organizer_public_key_b64: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct GuestSignAnswerRequest {
    pub guest_session_id: String,
    pub space_id: String,
    pub sdp: String,
}

#[derive(Debug, Clone, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct GuestSignMoveRequest {
    pub guest_session_id: String,
    pub space_id: String,
    pub item_id: String,
    pub base_item_revision: String,
    pub access_generation: String,
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
    pub z_index: i64,
    #[serde(default)]
    pub drag_token: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct GuestSignedFrameResponse {
    pub id: String,
    pub frame_json: String,
}

#[derive(Debug, Clone, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct GuestSignZoneCommandRequest {
    pub guest_session_id: String,
    pub space_id: String,
    pub access_generation: String,
    pub action: String,
    #[serde(default)]
    pub target_item_id: Option<String>,
    pub base_item_revision: String,
    #[serde(default)]
    pub zone_id: Option<String>,
    #[serde(default)]
    pub title: Option<String>,
    #[serde(default)]
    pub board_position: Option<SpaceBoardPosition>,
    #[serde(default)]
    pub base_zone_revision: Option<String>,
    #[serde(default)]
    pub world_origin: Option<CanvasPoint>,
    #[serde(default)]
    pub source_zone_id: Option<String>,
    #[serde(default)]
    pub base_source_zone_revision: Option<String>,
    #[serde(default)]
    pub target_zone_id: Option<String>,
    #[serde(default)]
    pub base_target_zone_revision: Option<String>,
    #[serde(default)]
    pub target_world_origin: Option<CanvasPoint>,
    #[serde(default)]
    pub expected_zone_id: Option<String>,
    #[serde(default)]
    pub drag_token: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct GuestSignedZoneResponse {
    pub id: String,
    pub frame_json: String,
    pub space_id: String,
    pub device_id: String,
    pub public_key_b64: String,
    pub access_generation: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct GuestBindFileStatusRequest {
    pub guest_session_id: String,
    pub space_id: String,
    pub access_generation: String,
    pub check_session_id: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct GuestBindFileStatusResponse {
    pub epoch: u64,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct GuestAuthorizedFileStatus {
    pub role: SpaceRole,
    pub answer_signed: bool,
    pub access_generation: Option<u64>,
    pub epoch: u64,
    pub organizer_device_id: String,
    pub organizer_public_key_b64: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct PinnedOrganizer {
    device_id: String,
    public_key_b64: String,
}

#[derive(Debug, Clone)]
enum GuestJoinPurpose {
    Enroll { invite_id: String },
    Resume,
}

#[derive(Debug, Clone)]
enum GuestSessionPhase {
    Initialized,
    JoinSigned {
        nonce: String,
    },
    Admitted {
        nonce: String,
        role: SpaceRole,
        organizer: PinnedOrganizer,
        answer_signed: bool,
        file_status: Option<(u64, String)>,
        epoch: u64,
    },
}

#[derive(Debug, Clone)]
struct GuestSession {
    space_id: String,
    origin: String,
    local_device_id: String,
    local_public_key_b64: String,
    purpose: GuestJoinPurpose,
    pinned_organizer: Option<PinnedOrganizer>,
    phase: GuestSessionPhase,
}

pub fn validate_p256_public_key_b64(raw: &str) -> Result<(), GuestSessionError> {
    if raw.is_empty() || raw.len() > 128 {
        return Err(GuestSessionError::InvalidPublicKey);
    }
    let bytes = URL_SAFE_NO_PAD
        .decode(raw)
        .map_err(|_| GuestSessionError::InvalidPublicKey)?;
    if bytes.len() != 65 || bytes[0] != 0x04 || URL_SAFE_NO_PAD.encode(&bytes) != raw {
        return Err(GuestSessionError::InvalidPublicKey);
    }
    p256::PublicKey::from_sec1_bytes(&bytes).map_err(|_| GuestSessionError::InvalidPublicKey)?;
    Ok(())
}

pub fn validate_guest_origin(raw: &str, allow_loopback: bool) -> Result<String, GuestSessionError> {
    let url = Url::parse(raw.trim()).map_err(|_| GuestSessionError::InvalidOrigin)?;
    if !url.username().is_empty()
        || url.password().is_some()
        || url.query().is_some()
        || url.fragment().is_some()
        || (url.path() != "" && url.path() != "/")
    {
        return Err(GuestSessionError::InvalidOrigin);
    }
    let scheme = url.scheme().to_ascii_lowercase();
    let host = url
        .host_str()
        .map(|h| h.to_ascii_lowercase())
        .filter(|h| !h.is_empty())
        .ok_or(GuestSessionError::InvalidOrigin)?;
    let port = url.port();
    let allowed_prod = scheme == "https"
        && matches!(port, None | Some(443))
        && matches!(host.as_str(), "dd.denbych.com" | "downdone.denbych.com");
    let allowed_local = allow_loopback
        && scheme == "http"
        && port.is_some()
        && matches!(host.as_str(), "127.0.0.1" | "localhost");
    if !allowed_prod && !allowed_local {
        return Err(GuestSessionError::InvalidOrigin);
    }
    let canonical = match (scheme.as_str(), port) {
        ("https", None) | ("https", Some(443)) => format!("https://{host}"),
        (_, Some(p)) => format!("{scheme}://{host}:{p}"),
        _ => return Err(GuestSessionError::InvalidOrigin),
    };
    Ok(canonical)
}

pub fn is_valid_nonce(raw: &str) -> bool {
    raw.len() == 64
        && raw
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

pub fn is_valid_drag_token(raw: &str) -> bool {
    if raw.is_empty() || raw.len() > 16 || !raw.bytes().all(|b| b.is_ascii_digit()) {
        return false;
    }
    if raw.as_bytes()[0] == b'0' {
        return false;
    }
    raw.parse::<u64>()
        .is_ok_and(|n| (1..=MAX_DRAG_TOKEN).contains(&n))
}

fn parse_canonical_u64(raw: &str) -> Option<u64> {
    if raw == "0" {
        return Some(0);
    }
    if raw.is_empty()
        || raw.len() > 20
        || raw.as_bytes()[0] == b'0'
        || !raw.bytes().all(|b| b.is_ascii_digit())
    {
        return None;
    }
    raw.parse::<u64>().ok()
}

fn validate_non_blank_id(raw: &str, field: &'static str) -> Result<(), GuestSessionError> {
    validate_identifier(raw, field, 128).map_err(|_| GuestSessionError::InvalidParameter(field))?;
    if raw.trim().is_empty() {
        return Err(GuestSessionError::InvalidParameter(field));
    }
    Ok(())
}

fn normalize_zero(n: f64) -> f64 {
    if n == 0.0 {
        0.0
    } else {
        n
    }
}

fn validate_point(pt: &CanvasPoint, field: &'static str) -> Result<CanvasPoint, GuestSessionError> {
    if !pt.x.is_finite() || !pt.y.is_finite() {
        return Err(GuestSessionError::InvalidParameter(field));
    }
    Ok(CanvasPoint {
        x: normalize_zero(pt.x),
        y: normalize_zero(pt.y),
    })
}

fn validate_board_position(
    pos: &SpaceBoardPosition,
    field: &'static str,
) -> Result<SpaceBoardPosition, GuestSessionError> {
    if !pos.x.is_finite()
        || !pos.y.is_finite()
        || !pos.width.is_finite()
        || pos.width <= 0.0
        || !pos.height.is_finite()
        || pos.height <= 0.0
    {
        return Err(GuestSessionError::InvalidParameter(field));
    }
    Ok(SpaceBoardPosition {
        x: normalize_zero(pos.x),
        y: normalize_zero(pos.y),
        width: pos.width,
        height: pos.height,
        z_index: pos.z_index,
    })
}

fn validate_zone_title(raw: &str) -> Result<String, GuestSessionError> {
    let trimmed = raw.trim();
    if trimmed.is_empty()
        || trimmed.len() > MAX_ZONE_TITLE_BYTES
        || trimmed
            .chars()
            .any(|c| (c as u32) <= 0x08 || ((c as u32) >= 0x0a && (c as u32) <= 0x1f))
    {
        return Err(GuestSessionError::InvalidParameter("title"));
    }
    let _ = validate_title(trimmed, &super::limits::SPACE_LIMITS)
        .map_err(|_| GuestSessionError::InvalidParameter("title"))?;
    Ok(trimmed.to_string())
}

fn has_relay_candidate(sdp: &str) -> bool {
    let lower = sdp.to_ascii_lowercase();
    let bytes = lower.as_bytes();
    let mut i = 0;
    while let Some(pos) = lower[i..].find("typ") {
        let start = i + pos;
        let before_ok =
            start == 0 || !bytes[start - 1].is_ascii_alphanumeric() && bytes[start - 1] != b'_';
        let after_typ = start + 3;
        if before_ok && after_typ < bytes.len() && bytes[after_typ].is_ascii_whitespace() {
            let mut j = after_typ;
            while j < bytes.len() && bytes[j].is_ascii_whitespace() {
                j += 1;
            }
            if lower[j..].starts_with("relay") {
                let end = j + 5;
                let after_ok =
                    end == bytes.len() || !bytes[end].is_ascii_alphanumeric() && bytes[end] != b'_';
                if after_ok {
                    return true;
                }
            }
        }
        i = after_typ;
    }
    false
}

/// Wire serialization struct matching Swift/TS `SpaceOperation` (omits `sequence`,
/// preserves exact decimal `u64` JSON numbers without JS float rounding).
#[derive(Serialize)]
struct WireSpaceOperation<'a> {
    op_id: &'a str,
    space_id: &'a str,
    author_device_id: &'a str,
    action: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    target_item_id: Option<&'a str>,
    created_at_ms: i64,
    payload_json: &'a str,
    signature_b64: &'a str,
    base_item_revision: u64,
    access_generation: u64,
}

fn serialize_wire_operation(op: &SpaceOperation) -> Result<String, GuestSessionError> {
    let wire = WireSpaceOperation {
        op_id: &op.op_id,
        space_id: &op.space_id,
        author_device_id: &op.author_device_id,
        action: op.action.as_str(),
        target_item_id: op.target_item_id.as_deref(),
        created_at_ms: op.created_at_ms,
        payload_json: &op.payload_json,
        signature_b64: &op.signature_b64,
        base_item_revision: op.base_item_revision,
        access_generation: op.access_generation,
    };
    serde_json::to_string(&wire).map_err(|e| GuestSessionError::Crypto(e.to_string()))
}

fn serialize_envelope(
    frame_type: &'static str,
    operation: String,
    drag_token: Option<&str>,
) -> Result<String, GuestSessionError> {
    let frame = match drag_token {
        Some(token) => serde_json::json!({
            "type": frame_type,
            "operation": operation,
            "drag_token": token,
        }),
        None => serde_json::json!({
            "type": frame_type,
            "operation": operation,
        }),
    };
    let json =
        serde_json::to_string(&frame).map_err(|e| GuestSessionError::Crypto(e.to_string()))?;
    if json.len() > MAX_FRAME_BYTES {
        return Err(GuestSessionError::FrameTooLarge);
    }
    Ok(json)
}

fn is_valid_trust_for_identity(
    record: &SpaceGuestTrustRecord,
    identity: &SpaceDeviceIdentity,
    space_id: &str,
    origin: &str,
) -> bool {
    !record.revoked
        && record.space_id == space_id
        && record.origin == origin
        && record.local_device_id == identity.device_id
        && record.local_public_key_b64 == identity.public_key_b64()
        && record.organizer_device_id != identity.device_id
        && validate_non_blank_id(&record.organizer_device_id, "organizer_device_id").is_ok()
        && validate_p256_public_key_b64(&record.organizer_public_key_b64).is_ok()
}

fn parse_expected_organizer(
    device_id_opt: Option<&str>,
    public_key_opt: Option<&str>,
    local_device_id: &str,
) -> Result<Option<PinnedOrganizer>, GuestSessionError> {
    match (device_id_opt, public_key_opt) {
        (None, None) => Ok(None),
        (Some(dev_id), Some(pub_key)) => {
            validate_non_blank_id(dev_id, "expected_organizer_device_id")?;
            if dev_id == local_device_id {
                return Err(GuestSessionError::OrganizerMismatch);
            }
            validate_p256_public_key_b64(pub_key)?;
            Ok(Some(PinnedOrganizer {
                device_id: dev_id.to_string(),
                public_key_b64: pub_key.to_string(),
            }))
        }
        _ => Err(GuestSessionError::InvalidParameter("expected_organizer")),
    }
}

#[derive(Default)]
pub struct GuestSessionManager {
    sessions: Mutex<HashMap<String, GuestSession>>,
}

impl GuestSessionManager {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn begin_session(
        &self,
        store: &SharedSpaceStore,
        identity: &SpaceDeviceIdentity,
        req: GuestSessionBeginRequest,
        allow_loopback: bool,
    ) -> Result<GuestSessionBeginResponse, GuestSessionError> {
        validate_non_blank_id(&req.space_id, "space_id")?;
        let origin = validate_guest_origin(&req.origin, allow_loopback)?;
        let expected_org = parse_expected_organizer(
            req.expected_organizer_device_id.as_deref(),
            req.expected_organizer_public_key_b64.as_deref(),
            &identity.device_id,
        )?;
        let existing_record = store
            .find_guest_trust_record(&req.space_id, &origin)
            .map_err(|e| GuestSessionError::Store(e.to_string()))?;
        let valid_trust = existing_record
            .as_ref()
            .filter(|r| is_valid_trust_for_identity(r, identity, &req.space_id, &origin));

        let local_pub = identity.public_key_b64();

        match req.mode.as_str() {
            "auto" => {
                let Some(trust) = valid_trust else {
                    // Never disclose persistent identity automatically without a trusted binding.
                    return Ok(GuestSessionBeginResponse {
                        route: "temporary_guest".into(),
                        guest_session_id: None,
                        device_id: None,
                        public_key_b64: None,
                        organizer_device_id: None,
                        organizer_public_key_b64: None,
                    });
                };
                if let Some(ref exp) = expected_org {
                    if trust.organizer_device_id != exp.device_id
                        || trust.organizer_public_key_b64 != exp.public_key_b64
                    {
                        return Err(GuestSessionError::OrganizerMismatch);
                    }
                }
                let pinned = PinnedOrganizer {
                    device_id: trust.organizer_device_id.clone(),
                    public_key_b64: trust.organizer_public_key_b64.clone(),
                };
                let sid = self.insert_session(GuestSession {
                    space_id: req.space_id,
                    origin,
                    local_device_id: identity.device_id.clone(),
                    local_public_key_b64: local_pub.clone(),
                    purpose: GuestJoinPurpose::Resume,
                    pinned_organizer: Some(pinned.clone()),
                    phase: GuestSessionPhase::Initialized,
                })?;
                Ok(GuestSessionBeginResponse {
                    route: "trusted_resume".into(),
                    guest_session_id: Some(sid),
                    device_id: Some(identity.device_id.clone()),
                    public_key_b64: Some(local_pub),
                    organizer_device_id: Some(pinned.device_id),
                    organizer_public_key_b64: Some(pinned.public_key_b64),
                })
            }
            "resume" => {
                if let Some(ref rec) = existing_record {
                    if rec.revoked {
                        return Err(GuestSessionError::TrustRevoked);
                    }
                }
                let trust = valid_trust.ok_or(GuestSessionError::UntrustedSpace)?;
                if let Some(ref exp) = expected_org {
                    if trust.organizer_device_id != exp.device_id
                        || trust.organizer_public_key_b64 != exp.public_key_b64
                    {
                        return Err(GuestSessionError::OrganizerMismatch);
                    }
                }
                let pinned = PinnedOrganizer {
                    device_id: trust.organizer_device_id.clone(),
                    public_key_b64: trust.organizer_public_key_b64.clone(),
                };
                let sid = self.insert_session(GuestSession {
                    space_id: req.space_id,
                    origin,
                    local_device_id: identity.device_id.clone(),
                    local_public_key_b64: local_pub.clone(),
                    purpose: GuestJoinPurpose::Resume,
                    pinned_organizer: Some(pinned.clone()),
                    phase: GuestSessionPhase::Initialized,
                })?;
                Ok(GuestSessionBeginResponse {
                    route: "trusted_resume".into(),
                    guest_session_id: Some(sid),
                    device_id: Some(identity.device_id.clone()),
                    public_key_b64: Some(local_pub),
                    organizer_device_id: Some(pinned.device_id),
                    organizer_public_key_b64: Some(pinned.public_key_b64),
                })
            }
            "enroll" => {
                let invite_id = req
                    .invite_id
                    .as_deref()
                    .ok_or(GuestSessionError::InvalidParameter("invite_id"))?;
                validate_non_blank_id(invite_id, "invite_id")?;
                if invite_id == "resume" {
                    return Err(GuestSessionError::InviteMismatch);
                }
                let pinned = match (valid_trust, expected_org) {
                    (Some(trust), Some(exp)) => {
                        if trust.organizer_device_id != exp.device_id
                            || trust.organizer_public_key_b64 != exp.public_key_b64
                        {
                            return Err(GuestSessionError::OrganizerMismatch);
                        }
                        Some(exp)
                    }
                    (Some(trust), None) => Some(PinnedOrganizer {
                        device_id: trust.organizer_device_id.clone(),
                        public_key_b64: trust.organizer_public_key_b64.clone(),
                    }),
                    (None, Some(exp)) => Some(exp),
                    (None, None) => None,
                };
                let sid = self.insert_session(GuestSession {
                    space_id: req.space_id,
                    origin,
                    local_device_id: identity.device_id.clone(),
                    local_public_key_b64: local_pub.clone(),
                    purpose: GuestJoinPurpose::Enroll {
                        invite_id: invite_id.to_string(),
                    },
                    pinned_organizer: pinned.clone(),
                    phase: GuestSessionPhase::Initialized,
                })?;
                Ok(GuestSessionBeginResponse {
                    route: "trusted_enroll".into(),
                    guest_session_id: Some(sid),
                    device_id: Some(identity.device_id.clone()),
                    public_key_b64: Some(local_pub),
                    organizer_device_id: pinned.as_ref().map(|o| o.device_id.clone()),
                    organizer_public_key_b64: pinned.as_ref().map(|o| o.public_key_b64.clone()),
                })
            }
            _ => Err(GuestSessionError::InvalidMode),
        }
    }

    fn insert_session(&self, session: GuestSession) -> Result<String, GuestSessionError> {
        let mut map = self.sessions.lock().unwrap_or_else(|e| e.into_inner());
        if map.len() >= MAX_GUEST_SESSIONS {
            return Err(GuestSessionError::TooManySessions);
        }
        let id = format!("gs-{}", Uuid::new_v4());
        map.insert(id.clone(), session);
        Ok(id)
    }

    pub fn sign_join(
        &self,
        identity: &SpaceDeviceIdentity,
        req: GuestSignJoinRequest,
    ) -> Result<GuestSignatureResponse, GuestSessionError> {
        if !is_valid_nonce(&req.nonce) {
            return Err(GuestSessionError::InvalidParameter("nonce"));
        }
        let mut map = self.sessions.lock().unwrap_or_else(|e| e.into_inner());
        let session = map
            .get_mut(&req.guest_session_id)
            .ok_or(GuestSessionError::SessionNotFound)?;
        if session.space_id != req.space_id {
            return Err(GuestSessionError::SpaceMismatch);
        }
        if session.local_device_id != identity.device_id
            || session.local_public_key_b64 != identity.public_key_b64()
        {
            return Err(GuestSessionError::UnauthorizedRole);
        }
        if !matches!(session.phase, GuestSessionPhase::Initialized) {
            return Err(GuestSessionError::InvalidPhase);
        }
        let purpose_str = match &session.purpose {
            GuestJoinPurpose::Enroll { invite_id } => {
                if invite_id != &req.invite_id {
                    return Err(GuestSessionError::InviteMismatch);
                }
                "enroll"
            }
            GuestJoinPurpose::Resume => {
                if req.invite_id != "resume" {
                    return Err(GuestSessionError::InviteMismatch);
                }
                "resume"
            }
        };
        let message = format!(
            "dd-space-device-v1:{purpose_str}:{}:{}:{}:{}:{}",
            session.space_id,
            req.invite_id,
            req.nonce,
            session.local_device_id,
            session.local_public_key_b64
        );
        let signature = identity
            .sign(message.as_bytes())
            .map_err(|e| GuestSessionError::Crypto(e.to_string()))?;
        session.phase = GuestSessionPhase::JoinSigned { nonce: req.nonce };
        Ok(GuestSignatureResponse { signature })
    }

    pub fn confirm_admission(
        &self,
        store: &SharedSpaceStore,
        identity: &SpaceDeviceIdentity,
        req: GuestConfirmAdmissionRequest,
        now_ms: i64,
    ) -> Result<(), GuestSessionError> {
        let role = match req.role.as_str() {
            "member" => SpaceRole::Member,
            "viewer" => SpaceRole::Viewer,
            _ => return Err(GuestSessionError::UnauthorizedRole),
        };
        validate_non_blank_id(&req.organizer_device_id, "organizer_device_id")?;
        if req.organizer_device_id == identity.device_id {
            return Err(GuestSessionError::OrganizerMismatch);
        }
        validate_p256_public_key_b64(&req.organizer_public_key_b64)?;

        // Serialize pin persistence with end_session and competing admissions.
        let mut map = self.sessions.lock().unwrap_or_else(|e| e.into_inner());
        let (space_id, origin, enrolled_at_ms) = {
            let session = map
                .get(&req.guest_session_id)
                .ok_or(GuestSessionError::SessionNotFound)?;
            if session.space_id != req.space_id {
                return Err(GuestSessionError::SpaceMismatch);
            }
            if session.local_device_id != identity.device_id
                || session.local_public_key_b64 != identity.public_key_b64()
            {
                return Err(GuestSessionError::UnauthorizedRole);
            }
            if !matches!(session.phase, GuestSessionPhase::JoinSigned { .. }) {
                return Err(GuestSessionError::InvalidPhase);
            }
            if let Some(ref pinned) = session.pinned_organizer {
                if pinned.device_id != req.organizer_device_id
                    || pinned.public_key_b64 != req.organizer_public_key_b64
                {
                    map.remove(&req.guest_session_id);
                    return Err(GuestSessionError::OrganizerMismatch);
                }
            }
            let space_id = session.space_id.clone();
            let origin = session.origin.clone();
            let existing = store
                .find_guest_trust_record(&space_id, &origin)
                .map_err(|e| GuestSessionError::Store(e.to_string()))?;
            if matches!(session.purpose, GuestJoinPurpose::Resume)
                && !existing
                    .as_ref()
                    .is_some_and(|r| is_valid_trust_for_identity(r, identity, &space_id, &origin))
            {
                return Err(GuestSessionError::UntrustedSpace);
            }
            if existing.as_ref().is_some_and(|r| {
                !r.revoked
                    && (r.organizer_device_id != req.organizer_device_id
                        || r.organizer_public_key_b64 != req.organizer_public_key_b64)
            }) {
                return Err(GuestSessionError::OrganizerMismatch);
            }
            let enrolled_at_ms = existing
                .as_ref()
                .filter(|r| {
                    !r.revoked
                        && r.organizer_device_id == req.organizer_device_id
                        && r.organizer_public_key_b64 == req.organizer_public_key_b64
                        && r.local_device_id == identity.device_id
                        && r.local_public_key_b64 == session.local_public_key_b64
                })
                .map(|r| r.enrolled_at_ms)
                .unwrap_or(now_ms);
            (space_id, origin, enrolled_at_ms)
        };

        let record = SpaceGuestTrustRecord {
            space_id: space_id.clone(),
            origin,
            organizer_device_id: req.organizer_device_id.clone(),
            organizer_public_key_b64: req.organizer_public_key_b64.clone(),
            local_device_id: identity.device_id.clone(),
            local_public_key_b64: identity.public_key_b64(),
            enrolled_at_ms,
            last_verified_at_ms: now_ms,
            revoked: false,
        };
        store
            .save_guest_trust_record(&record)
            .map_err(|e| GuestSessionError::Store(e.to_string()))?;

        let session = map
            .get_mut(&req.guest_session_id)
            .ok_or(GuestSessionError::SessionNotFound)?;
        let nonce = match &session.phase {
            GuestSessionPhase::JoinSigned { nonce } => nonce.clone(),
            _ => return Err(GuestSessionError::InvalidPhase),
        };
        session.pinned_organizer = Some(PinnedOrganizer {
            device_id: req.organizer_device_id.clone(),
            public_key_b64: req.organizer_public_key_b64.clone(),
        });
        session.phase = GuestSessionPhase::Admitted {
            nonce,
            role,
            organizer: PinnedOrganizer {
                device_id: req.organizer_device_id,
                public_key_b64: req.organizer_public_key_b64,
            },
            answer_signed: false,
            file_status: None,
            epoch: 1,
        };
        Ok(())
    }

    pub fn sign_answer(
        &self,
        identity: &SpaceDeviceIdentity,
        req: GuestSignAnswerRequest,
    ) -> Result<GuestSignatureResponse, GuestSessionError> {
        if req.sdp.is_empty()
            || req.sdp.len() > MAX_SDP_BYTES
            || req.sdp.contains('\0')
            || has_relay_candidate(&req.sdp)
        {
            return Err(GuestSessionError::InvalidParameter("sdp"));
        }
        let mut map = self.sessions.lock().unwrap_or_else(|e| e.into_inner());
        let session = map
            .get_mut(&req.guest_session_id)
            .ok_or(GuestSessionError::SessionNotFound)?;
        if session.space_id != req.space_id {
            return Err(GuestSessionError::SpaceMismatch);
        }
        if session.local_device_id != identity.device_id
            || session.local_public_key_b64 != identity.public_key_b64()
        {
            return Err(GuestSessionError::UnauthorizedRole);
        }
        let (nonce, answer_signed) = match &mut session.phase {
            GuestSessionPhase::Admitted {
                nonce,
                answer_signed,
                ..
            } => (nonce.clone(), answer_signed),
            _ => return Err(GuestSessionError::InvalidPhase),
        };
        if *answer_signed {
            return Err(GuestSessionError::InvalidPhase);
        }
        let message = format!(
            "dd-space-answer-v1:{}:{nonce}:{}:{}",
            session.space_id, session.local_device_id, req.sdp
        );
        let signature = identity
            .sign(message.as_bytes())
            .map_err(|e| GuestSessionError::Crypto(e.to_string()))?;
        *answer_signed = true;
        Ok(GuestSignatureResponse { signature })
    }

    pub fn sign_move(
        &self,
        identity: &SpaceDeviceIdentity,
        req: GuestSignMoveRequest,
        now_ms: i64,
    ) -> Result<GuestSignedFrameResponse, GuestSessionError> {
        validate_non_blank_id(&req.item_id, "item_id")?;
        let base_item_revision = parse_canonical_u64(&req.base_item_revision)
            .ok_or(GuestSessionError::InvalidParameter("base_item_revision"))?;
        let access_generation = parse_canonical_u64(&req.access_generation)
            .ok_or(GuestSessionError::InvalidParameter("access_generation"))?;
        let pos = validate_board_position(
            &SpaceBoardPosition {
                x: req.x,
                y: req.y,
                width: req.width,
                height: req.height,
                z_index: req.z_index,
            },
            "board_position",
        )?;
        if let Some(ref tok) = req.drag_token {
            if !is_valid_drag_token(tok)
                || pos.x.abs() > MAX_DRAG_COORD
                || pos.y.abs() > MAX_DRAG_COORD
            {
                return Err(GuestSessionError::InvalidParameter("drag_token"));
            }
        }

        let (space_id, device_id) = {
            let map = self.sessions.lock().unwrap_or_else(|e| e.into_inner());
            let session = map
                .get(&req.guest_session_id)
                .ok_or(GuestSessionError::SessionNotFound)?;
            if session.space_id != req.space_id {
                return Err(GuestSessionError::SpaceMismatch);
            }
            if session.local_device_id != identity.device_id
                || session.local_public_key_b64 != identity.public_key_b64()
            {
                return Err(GuestSessionError::UnauthorizedRole);
            }
            match &session.phase {
                GuestSessionPhase::Admitted { role, .. } if *role == SpaceRole::Member => {}
                GuestSessionPhase::Admitted { .. } => {
                    return Err(GuestSessionError::UnauthorizedRole)
                }
                _ => return Err(GuestSessionError::InvalidPhase),
            }
            (session.space_id.clone(), session.local_device_id.clone())
        };

        let payload_json = serde_json::json!({
            "board_position": {
                "x": pos.x,
                "y": pos.y,
                "width": pos.width,
                "height": pos.height,
                "z_index": pos.z_index,
            }
        })
        .to_string();
        let op_id = format!("op-{}", Uuid::new_v4());
        let signed = identity
            .sign_operation(SpaceOperation {
                op_id: op_id.clone(),
                space_id,
                sequence: None,
                author_device_id: device_id,
                base_item_revision,
                action: SpaceOperationAction::MoveItem,
                target_item_id: Some(req.item_id),
                access_generation,
                created_at_ms: now_ms,
                payload_json,
                signature_b64: String::new(),
            })
            .map_err(|e| GuestSessionError::Crypto(e.to_string()))?;
        let op_json = serialize_wire_operation(&signed)?;
        let frame_json = serialize_envelope("SPACE_MOVE", op_json, req.drag_token.as_deref())?;
        Ok(GuestSignedFrameResponse {
            id: op_id,
            frame_json,
        })
    }

    pub fn sign_zone_command(
        &self,
        identity: &SpaceDeviceIdentity,
        req: GuestSignZoneCommandRequest,
        now_ms: i64,
    ) -> Result<GuestSignedZoneResponse, GuestSessionError> {
        let access_generation = parse_canonical_u64(&req.access_generation)
            .ok_or(GuestSessionError::InvalidParameter("access_generation"))?;
        let base_item_revision = parse_canonical_u64(&req.base_item_revision)
            .ok_or(GuestSessionError::InvalidParameter("base_item_revision"))?;

        let (space_id, device_id, pub_key) = {
            let map = self.sessions.lock().unwrap_or_else(|e| e.into_inner());
            let session = map
                .get(&req.guest_session_id)
                .ok_or(GuestSessionError::SessionNotFound)?;
            if session.space_id != req.space_id {
                return Err(GuestSessionError::SpaceMismatch);
            }
            if session.local_device_id != identity.device_id
                || session.local_public_key_b64 != identity.public_key_b64()
            {
                return Err(GuestSessionError::UnauthorizedRole);
            }
            match &session.phase {
                GuestSessionPhase::Admitted { role, .. } if *role == SpaceRole::Member => {}
                GuestSessionPhase::Admitted { .. } => {
                    return Err(GuestSessionError::UnauthorizedRole)
                }
                _ => return Err(GuestSessionError::InvalidPhase),
            }
            (
                session.space_id.clone(),
                session.local_device_id.clone(),
                session.local_public_key_b64.clone(),
            )
        };

        if let Some(ref tok) = req.drag_token {
            if !is_valid_drag_token(tok) {
                return Err(GuestSessionError::InvalidParameter("drag_token"));
            }
            if req.action != "move_zone" && req.action != "move_canvas_item" {
                return Err(GuestSessionError::InvalidParameter("drag_token"));
            }
        }

        let (action_enum, target_item_id, expected_base_item_rev, payload_json) =
            match req.action.as_str() {
                "create_zone" => {
                    let zone_id = req
                        .zone_id
                        .as_deref()
                        .ok_or(GuestSessionError::InvalidParameter("zone_id"))?;
                    validate_non_blank_id(zone_id, "zone_id")?;
                    let title = validate_zone_title(
                        req.title
                            .as_deref()
                            .ok_or(GuestSessionError::InvalidParameter("title"))?,
                    )?;
                    let board_position = validate_board_position(
                        req.board_position
                            .as_ref()
                            .ok_or(GuestSessionError::InvalidParameter("board_position"))?,
                        "board_position",
                    )?;
                    if req.target_item_id.is_some() {
                        return Err(GuestSessionError::InvalidParameter("target_item_id"));
                    }
                    let payload = serde_json::json!({
                        "zone_id": zone_id,
                        "title": title,
                        "board_position": board_position,
                    })
                    .to_string();
                    (SpaceOperationAction::CreateZone, None, 0u64, payload)
                }
                "rename_zone" => {
                    let zone_id = req
                        .zone_id
                        .as_deref()
                        .ok_or(GuestSessionError::InvalidParameter("zone_id"))?;
                    validate_non_blank_id(zone_id, "zone_id")?;
                    let base_zone_rev = req
                        .base_zone_revision
                        .as_deref()
                        .and_then(parse_canonical_u64)
                        .filter(|&r| r > 0)
                        .ok_or(GuestSessionError::InvalidParameter("base_zone_revision"))?;
                    let title = validate_zone_title(
                        req.title
                            .as_deref()
                            .ok_or(GuestSessionError::InvalidParameter("title"))?,
                    )?;
                    let payload = serde_json::json!({
                        "zone_id": zone_id,
                        "base_zone_revision": base_zone_rev,
                        "title": title,
                    })
                    .to_string();
                    (
                        SpaceOperationAction::RenameZone,
                        None,
                        base_zone_rev,
                        payload,
                    )
                }
                "move_zone" => {
                    let zone_id = req
                        .zone_id
                        .as_deref()
                        .ok_or(GuestSessionError::InvalidParameter("zone_id"))?;
                    validate_non_blank_id(zone_id, "zone_id")?;
                    let base_zone_rev = req
                        .base_zone_revision
                        .as_deref()
                        .and_then(parse_canonical_u64)
                        .filter(|&r| r > 0)
                        .ok_or(GuestSessionError::InvalidParameter("base_zone_revision"))?;
                    let world_origin = validate_point(
                        req.world_origin
                            .as_ref()
                            .ok_or(GuestSessionError::InvalidParameter("world_origin"))?,
                        "world_origin",
                    )?;
                    if req.drag_token.is_some()
                        && (world_origin.x.abs() > MAX_DRAG_COORD
                            || world_origin.y.abs() > MAX_DRAG_COORD)
                    {
                        return Err(GuestSessionError::InvalidParameter("world_origin"));
                    }
                    let payload = serde_json::json!({
                        "zone_id": zone_id,
                        "base_zone_revision": base_zone_rev,
                        "world_origin": world_origin,
                    })
                    .to_string();
                    (SpaceOperationAction::MoveZone, None, base_zone_rev, payload)
                }
                "dissolve_zone" => {
                    let zone_id = req
                        .zone_id
                        .as_deref()
                        .ok_or(GuestSessionError::InvalidParameter("zone_id"))?;
                    validate_non_blank_id(zone_id, "zone_id")?;
                    let base_zone_rev = req
                        .base_zone_revision
                        .as_deref()
                        .and_then(parse_canonical_u64)
                        .filter(|&r| r > 0)
                        .ok_or(GuestSessionError::InvalidParameter("base_zone_revision"))?;
                    let payload = serde_json::json!({
                        "zone_id": zone_id,
                        "base_zone_revision": base_zone_rev,
                    })
                    .to_string();
                    (
                        SpaceOperationAction::DissolveZone,
                        None,
                        base_zone_rev,
                        payload,
                    )
                }
                "put_item_in_zone" => {
                    let item_id = req
                        .target_item_id
                        .as_deref()
                        .ok_or(GuestSessionError::InvalidParameter("target_item_id"))?;
                    validate_non_blank_id(item_id, "target_item_id")?;
                    let target_zone_id = req
                        .target_zone_id
                        .as_deref()
                        .ok_or(GuestSessionError::InvalidParameter("target_zone_id"))?;
                    validate_non_blank_id(target_zone_id, "target_zone_id")?;
                    let base_target_zone_rev = req
                        .base_target_zone_revision
                        .as_deref()
                        .and_then(parse_canonical_u64)
                        .filter(|&r| r > 0)
                        .ok_or(GuestSessionError::InvalidParameter(
                            "base_target_zone_revision",
                        ))?;
                    let mut map = serde_json::Map::new();
                    map.insert("target_zone_id".into(), serde_json::json!(target_zone_id));
                    map.insert(
                        "base_target_zone_revision".into(),
                        serde_json::json!(base_target_zone_rev),
                    );
                    if let Some(ref origin) = req.target_world_origin {
                        map.insert(
                            "target_world_origin".into(),
                            serde_json::json!(validate_point(origin, "target_world_origin")?),
                        );
                    }
                    (
                        SpaceOperationAction::PutItemInZone,
                        Some(item_id.to_string()),
                        base_item_revision,
                        serde_json::Value::Object(map).to_string(),
                    )
                }
                "transfer_item_zone" => {
                    let item_id = req
                        .target_item_id
                        .as_deref()
                        .ok_or(GuestSessionError::InvalidParameter("target_item_id"))?;
                    validate_non_blank_id(item_id, "target_item_id")?;
                    let source_zone_id = req
                        .source_zone_id
                        .as_deref()
                        .ok_or(GuestSessionError::InvalidParameter("source_zone_id"))?;
                    validate_non_blank_id(source_zone_id, "source_zone_id")?;
                    let target_zone_id = req
                        .target_zone_id
                        .as_deref()
                        .ok_or(GuestSessionError::InvalidParameter("target_zone_id"))?;
                    validate_non_blank_id(target_zone_id, "target_zone_id")?;
                    if source_zone_id == target_zone_id {
                        return Err(GuestSessionError::InvalidParameter("target_zone_id"));
                    }
                    let base_source_zone_rev = req
                        .base_source_zone_revision
                        .as_deref()
                        .and_then(parse_canonical_u64)
                        .filter(|&r| r > 0)
                        .ok_or(GuestSessionError::InvalidParameter(
                            "base_source_zone_revision",
                        ))?;
                    let base_target_zone_rev = req
                        .base_target_zone_revision
                        .as_deref()
                        .and_then(parse_canonical_u64)
                        .filter(|&r| r > 0)
                        .ok_or(GuestSessionError::InvalidParameter(
                            "base_target_zone_revision",
                        ))?;
                    let mut map = serde_json::Map::new();
                    map.insert("source_zone_id".into(), serde_json::json!(source_zone_id));
                    map.insert(
                        "base_source_zone_revision".into(),
                        serde_json::json!(base_source_zone_rev),
                    );
                    map.insert("target_zone_id".into(), serde_json::json!(target_zone_id));
                    map.insert(
                        "base_target_zone_revision".into(),
                        serde_json::json!(base_target_zone_rev),
                    );
                    if let Some(ref origin) = req.target_world_origin {
                        map.insert(
                            "target_world_origin".into(),
                            serde_json::json!(validate_point(origin, "target_world_origin")?),
                        );
                    }
                    (
                        SpaceOperationAction::TransferItemZone,
                        Some(item_id.to_string()),
                        base_item_revision,
                        serde_json::Value::Object(map).to_string(),
                    )
                }
                "extract_item_from_zone" => {
                    let item_id = req
                        .target_item_id
                        .as_deref()
                        .ok_or(GuestSessionError::InvalidParameter("target_item_id"))?;
                    validate_non_blank_id(item_id, "target_item_id")?;
                    let source_zone_id = req
                        .source_zone_id
                        .as_deref()
                        .ok_or(GuestSessionError::InvalidParameter("source_zone_id"))?;
                    validate_non_blank_id(source_zone_id, "source_zone_id")?;
                    let base_source_zone_rev = req
                        .base_source_zone_revision
                        .as_deref()
                        .and_then(parse_canonical_u64)
                        .filter(|&r| r > 0)
                        .ok_or(GuestSessionError::InvalidParameter(
                            "base_source_zone_revision",
                        ))?;
                    let mut map = serde_json::Map::new();
                    map.insert("source_zone_id".into(), serde_json::json!(source_zone_id));
                    map.insert(
                        "base_source_zone_revision".into(),
                        serde_json::json!(base_source_zone_rev),
                    );
                    if let Some(ref origin) = req.target_world_origin {
                        map.insert(
                            "target_world_origin".into(),
                            serde_json::json!(validate_point(origin, "target_world_origin")?),
                        );
                    }
                    (
                        SpaceOperationAction::ExtractItemFromZone,
                        Some(item_id.to_string()),
                        base_item_revision,
                        serde_json::Value::Object(map).to_string(),
                    )
                }
                "move_canvas_item" => {
                    let item_id = req
                        .target_item_id
                        .as_deref()
                        .ok_or(GuestSessionError::InvalidParameter("target_item_id"))?;
                    validate_non_blank_id(item_id, "target_item_id")?;
                    let target_world_origin = validate_point(
                        req.target_world_origin
                            .as_ref()
                            .ok_or(GuestSessionError::InvalidParameter("target_world_origin"))?,
                        "target_world_origin",
                    )?;
                    if req.drag_token.is_some()
                        && (target_world_origin.x.abs() > MAX_DRAG_COORD
                            || target_world_origin.y.abs() > MAX_DRAG_COORD)
                    {
                        return Err(GuestSessionError::InvalidParameter("target_world_origin"));
                    }
                    let mut map = serde_json::Map::new();
                    match (
                        req.expected_zone_id.as_deref(),
                        req.base_zone_revision.as_deref(),
                    ) {
                        (Some(zid), Some(zrev_raw)) => {
                            validate_non_blank_id(zid, "expected_zone_id")?;
                            let zrev = parse_canonical_u64(zrev_raw)
                                .filter(|&r| r > 0)
                                .ok_or(GuestSessionError::InvalidParameter("base_zone_revision"))?;
                            map.insert("expected_zone_id".into(), serde_json::json!(zid));
                            map.insert("base_zone_revision".into(), serde_json::json!(zrev));
                        }
                        (None, None) => {}
                        _ => return Err(GuestSessionError::InvalidParameter("expected_zone_id")),
                    }
                    map.insert(
                        "target_world_origin".into(),
                        serde_json::json!(target_world_origin),
                    );
                    (
                        SpaceOperationAction::MoveCanvasItem,
                        Some(item_id.to_string()),
                        base_item_revision,
                        serde_json::Value::Object(map).to_string(),
                    )
                }
                _ => return Err(GuestSessionError::InvalidParameter("action")),
            };

        if expected_base_item_rev != base_item_revision {
            return Err(GuestSessionError::InvalidParameter("base_item_revision"));
        }

        let op_id = format!("op-{}", Uuid::new_v4());
        let signed = identity
            .sign_operation(SpaceOperation {
                op_id: op_id.clone(),
                space_id: space_id.clone(),
                sequence: None,
                author_device_id: device_id.clone(),
                base_item_revision: expected_base_item_rev,
                action: action_enum,
                target_item_id,
                access_generation,
                created_at_ms: now_ms,
                payload_json,
                signature_b64: String::new(),
            })
            .map_err(|e| GuestSessionError::Crypto(e.to_string()))?;
        let op_json = serialize_wire_operation(&signed)?;
        let frame_json =
            serialize_envelope("SPACE_ZONE_COMMAND", op_json, req.drag_token.as_deref())?;
        Ok(GuestSignedZoneResponse {
            id: op_id,
            frame_json,
            space_id,
            device_id,
            public_key_b64: pub_key,
            access_generation: access_generation.to_string(),
        })
    }

    pub fn bind_file_status_session(
        &self,
        store: &SharedSpaceStore,
        identity: &SpaceDeviceIdentity,
        req: GuestBindFileStatusRequest,
    ) -> Result<GuestBindFileStatusResponse, GuestSessionError> {
        let gen = parse_canonical_u64(&req.access_generation)
            .ok_or(GuestSessionError::InvalidParameter("access_generation"))?;
        validate_non_blank_id(&req.check_session_id, "check_session_id")?;

        let (origin, organizer) = {
            let map = self.sessions.lock().unwrap_or_else(|e| e.into_inner());
            let session = map
                .get(&req.guest_session_id)
                .ok_or(GuestSessionError::SessionNotFound)?;
            if session.space_id != req.space_id {
                return Err(GuestSessionError::SpaceMismatch);
            }
            if session.local_device_id != identity.device_id
                || session.local_public_key_b64 != identity.public_key_b64()
            {
                return Err(GuestSessionError::UnauthorizedRole);
            }
            let organizer = match &session.phase {
                GuestSessionPhase::Admitted { organizer, .. } => organizer.clone(),
                _ => return Err(GuestSessionError::InvalidPhase),
            };
            (session.origin.clone(), organizer)
        };

        self.verify_active_trust(store, identity, &req.space_id, &origin, &organizer)?;

        let mut map = self.sessions.lock().unwrap_or_else(|e| e.into_inner());
        let session = map
            .get_mut(&req.guest_session_id)
            .ok_or(GuestSessionError::SessionNotFound)?;
        let (file_status, epoch) = match &mut session.phase {
            GuestSessionPhase::Admitted {
                file_status, epoch, ..
            } => (file_status, epoch),
            _ => return Err(GuestSessionError::InvalidPhase),
        };
        let next = (gen, req.check_session_id);
        if file_status.as_ref() != Some(&next) {
            *file_status = Some(next);
            *epoch = epoch.saturating_add(1);
        }
        Ok(GuestBindFileStatusResponse { epoch: *epoch })
    }

    pub fn authorize_file_status(
        &self,
        store: &SharedSpaceStore,
        identity: &SpaceDeviceIdentity,
        guest_session_id: &str,
        space_id: &str,
        expected_file_status: Option<(u64, &str)>,
    ) -> Result<GuestAuthorizedFileStatus, GuestSessionError> {
        let (origin, organizer, epoch, current_fs, role, answer_signed) = {
            let map = self.sessions.lock().unwrap_or_else(|e| e.into_inner());
            let session = map
                .get(guest_session_id)
                .ok_or(GuestSessionError::SessionNotFound)?;
            if session.space_id != space_id {
                return Err(GuestSessionError::SpaceMismatch);
            }
            if session.local_device_id != identity.device_id
                || session.local_public_key_b64 != identity.public_key_b64()
            {
                return Err(GuestSessionError::UnauthorizedRole);
            }
            match &session.phase {
                GuestSessionPhase::Admitted {
                    organizer,
                    epoch,
                    file_status,
                    role,
                    answer_signed,
                    ..
                } => (
                    session.origin.clone(),
                    organizer.clone(),
                    *epoch,
                    file_status.clone(),
                    *role,
                    *answer_signed,
                ),
                _ => return Err(GuestSessionError::InvalidPhase),
            }
        };

        self.verify_active_trust(store, identity, space_id, &origin, &organizer)?;

        let access_generation = current_fs.as_ref().map(|(generation, _)| *generation);
        if let Some((exp_gen, exp_sess)) = expected_file_status {
            match current_fs {
                Some((cur_gen, cur_sess)) if cur_gen == exp_gen && cur_sess == exp_sess => {}
                _ => return Err(GuestSessionError::FileStatusSessionMismatch),
            }
        }

        Ok(GuestAuthorizedFileStatus {
            role,
            answer_signed,
            access_generation,
            epoch,
            organizer_device_id: organizer.device_id,
            organizer_public_key_b64: organizer.public_key_b64,
        })
    }

    pub fn verify_file_status_still_current(
        &self,
        store: &SharedSpaceStore,
        identity: &SpaceDeviceIdentity,
        guest_session_id: &str,
        space_id: &str,
        expected_epoch: u64,
        expected_file_status: (u64, &str),
    ) -> Result<(), GuestSessionError> {
        let auth = self.authorize_file_status(
            store,
            identity,
            guest_session_id,
            space_id,
            Some(expected_file_status),
        )?;
        if auth.epoch != expected_epoch {
            return Err(GuestSessionError::FileStatusSessionMismatch);
        }
        Ok(())
    }

    pub fn end_session(
        &self,
        store: &SharedSpaceStore,
        guest_session_id: &str,
        reason: Option<&str>,
        now_ms: i64,
    ) {
        let mut map = self.sessions.lock().unwrap_or_else(|e| e.into_inner());
        let removed = map.remove(guest_session_id);
        let Some(session) = removed else {
            return;
        };
        if reason == Some("SPACE_ACCESS_DENIED") {
            let should_revoke = matches!(session.phase, GuestSessionPhase::Admitted { .. })
                || matches!(session.purpose, GuestJoinPurpose::Resume);
            if should_revoke {
                map.retain(|_, other| {
                    other.space_id != session.space_id || other.origin != session.origin
                });
                let _ = store.revoke_guest_trust_record(&session.space_id, &session.origin, now_ms);
            }
        }
    }

    fn verify_active_trust(
        &self,
        store: &SharedSpaceStore,
        identity: &SpaceDeviceIdentity,
        space_id: &str,
        origin: &str,
        organizer: &PinnedOrganizer,
    ) -> Result<(), GuestSessionError> {
        let record = store
            .find_guest_trust_record(space_id, origin)
            .map_err(|e| GuestSessionError::Store(e.to_string()))?;
        let Some(rec) = record else {
            return Err(GuestSessionError::UntrustedSpace);
        };
        if rec.revoked {
            return Err(GuestSessionError::TrustRevoked);
        }
        if !is_valid_trust_for_identity(&rec, identity, space_id, origin) {
            return Err(GuestSessionError::UntrustedSpace);
        }
        if rec.organizer_device_id != organizer.device_id
            || rec.organizer_public_key_b64 != organizer.public_key_b64
        {
            return Err(GuestSessionError::OrganizerMismatch);
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::spaces::models::SpaceItemKind;
    use tempfile::TempDir;

    fn make_store() -> (
        TempDir,
        SharedSpaceStore,
        SpaceDeviceIdentity,
        SpaceDeviceIdentity,
    ) {
        let dir = TempDir::new().unwrap();
        let store = SharedSpaceStore::open(dir.path()).unwrap();
        let guest = SpaceDeviceIdentity::generate().unwrap();
        let organizer = SpaceDeviceIdentity::generate().unwrap();
        (dir, store, guest, organizer)
    }

    #[test]
    fn auto_route_never_discloses_identity_without_trust_record() {
        let (_dir, store, guest, _org) = make_store();
        let mgr = GuestSessionManager::new();
        // Even with local bindings present for space_id, auto MUST stay temporary_guest.
        store
            .save_local_bindings(
                "space-untrusted-1",
                &[crate::spaces::SpaceLocalFileBinding {
                    item_id: "f1".into(),
                    space_id: "space-untrusted-1".into(),
                    local_path: "/tmp/nope".into(),
                    volume_identifier: "v".into(),
                    volume_name: "V".into(),
                    expected_size_bytes: 1,
                    expected_modified_at_ms: 1,
                    verified_content_version: "v1".into(),
                    verified_sha256_hex: None,
                    bookmark_b64: None,
                    readable: true,
                    last_checked_at_ms: 1,
                }],
            )
            .unwrap();
        let res = mgr
            .begin_session(
                &store,
                &guest,
                GuestSessionBeginRequest {
                    space_id: "space-untrusted-1".into(),
                    origin: "https://dd.denbych.com".into(),
                    mode: "auto".into(),
                    invite_id: Some("inv-1".into()),
                    expected_organizer_device_id: None,
                    expected_organizer_public_key_b64: None,
                },
                false,
            )
            .unwrap();
        assert_eq!(res.route, "temporary_guest");
        assert!(res.guest_session_id.is_none());
        assert!(res.device_id.is_none());
        assert!(res.public_key_b64.is_none());
        assert!(mgr
            .begin_session(
                &store,
                &guest,
                GuestSessionBeginRequest {
                    space_id: "space-untrusted-1".into(),
                    origin: "https://dd.denbych.com".into(),
                    mode: "resume".into(),
                    invite_id: None,
                    expected_organizer_device_id: None,
                    expected_organizer_public_key_b64: None,
                },
                false,
            )
            .is_err());
    }

    #[test]
    fn enroll_pins_organizer_resume_rejects_spoof_and_revocation_clears_auto_resume() {
        let (_dir, store, guest, org) = make_store();
        let rogue = SpaceDeviceIdentity::generate().unwrap();
        let mgr = GuestSessionManager::new();
        let nonce = "a".repeat(64);
        let begin = mgr
            .begin_session(
                &store,
                &guest,
                GuestSessionBeginRequest {
                    space_id: "space-trust-1".into(),
                    origin: "https://dd.denbych.com".into(),
                    mode: "enroll".into(),
                    invite_id: Some("inv-1".into()),
                    expected_organizer_device_id: None,
                    expected_organizer_public_key_b64: None,
                },
                false,
            )
            .unwrap();
        let sid = begin.guest_session_id.unwrap();
        assert_eq!(begin.route, "trusted_enroll");
        assert_eq!(begin.device_id.as_deref(), Some(guest.device_id.as_str()));

        let join_sig = mgr
            .sign_join(
                &guest,
                GuestSignJoinRequest {
                    guest_session_id: sid.clone(),
                    space_id: "space-trust-1".into(),
                    invite_id: "inv-1".into(),
                    nonce: nonce.clone(),
                },
            )
            .unwrap();
        assert!(join_sig.signature.len() == 86);
        // Single-use sign_join
        assert!(mgr
            .sign_join(
                &guest,
                GuestSignJoinRequest {
                    guest_session_id: sid.clone(),
                    space_id: "space-trust-1".into(),
                    invite_id: "inv-1".into(),
                    nonce: nonce.clone(),
                },
            )
            .is_err());

        mgr.confirm_admission(
            &store,
            &guest,
            GuestConfirmAdmissionRequest {
                guest_session_id: sid.clone(),
                space_id: "space-trust-1".into(),
                role: "member".into(),
                organizer_device_id: org.device_id.clone(),
                organizer_public_key_b64: org.public_key_b64(),
            },
            1_000,
        )
        .unwrap();

        // Single-use sign_answer + relay rejection
        assert!(mgr
            .sign_answer(
                &guest,
                GuestSignAnswerRequest {
                    guest_session_id: sid.clone(),
                    space_id: "space-trust-1".into(),
                    sdp: "a=candidate:1 1 UDP 1 1.2.3.4 5 typ relay".into(),
                },
            )
            .is_err());
        let ans = mgr
            .sign_answer(
                &guest,
                GuestSignAnswerRequest {
                    guest_session_id: sid.clone(),
                    space_id: "space-trust-1".into(),
                    sdp: "v=0".into(),
                },
            )
            .unwrap();
        assert_eq!(ans.signature.len(), 86);
        assert!(mgr
            .sign_answer(
                &guest,
                GuestSignAnswerRequest {
                    guest_session_id: sid.clone(),
                    space_id: "space-trust-1".into(),
                    sdp: "v=0".into(),
                },
            )
            .is_err());

        mgr.end_session(&store, &sid, Some("CANCELLED"), 1_100);

        // Repeat entry via auto picks trusted_resume
        let res2 = mgr
            .begin_session(
                &store,
                &guest,
                GuestSessionBeginRequest {
                    space_id: "space-trust-1".into(),
                    origin: "https://dd.denbych.com".into(),
                    mode: "auto".into(),
                    invite_id: Some("inv-2".into()),
                    expected_organizer_device_id: None,
                    expected_organizer_public_key_b64: None,
                },
                false,
            )
            .unwrap();
        assert_eq!(res2.route, "trusted_resume");
        let sid2 = res2.guest_session_id.unwrap();
        mgr.sign_join(
            &guest,
            GuestSignJoinRequest {
                guest_session_id: sid2.clone(),
                space_id: "space-trust-1".into(),
                invite_id: "resume".into(),
                nonce: "b".repeat(64),
            },
        )
        .unwrap();
        // Spoofed organizer key with same ID rejected & session dropped
        let err = mgr
            .confirm_admission(
                &store,
                &guest,
                GuestConfirmAdmissionRequest {
                    guest_session_id: sid2.clone(),
                    space_id: "space-trust-1".into(),
                    role: "member".into(),
                    organizer_device_id: org.device_id.clone(),
                    organizer_public_key_b64: rogue.public_key_b64(),
                },
                1_200,
            )
            .unwrap_err();
        assert_eq!(err, GuestSessionError::OrganizerMismatch);

        // Revocation marks trust record revoked and blocks resume
        let pending = mgr
            .begin_session(
                &store,
                &guest,
                GuestSessionBeginRequest {
                    space_id: "space-trust-1".into(),
                    origin: "https://dd.denbych.com".into(),
                    mode: "resume".into(),
                    invite_id: None,
                    expected_organizer_device_id: None,
                    expected_organizer_public_key_b64: None,
                },
                false,
            )
            .unwrap();
        let pending_id = pending.guest_session_id.unwrap();
        mgr.sign_join(
            &guest,
            GuestSignJoinRequest {
                guest_session_id: pending_id.clone(),
                space_id: "space-trust-1".into(),
                invite_id: "resume".into(),
                nonce: "c".repeat(64),
            },
        )
        .unwrap();
        let res3 = mgr
            .begin_session(
                &store,
                &guest,
                GuestSessionBeginRequest {
                    space_id: "space-trust-1".into(),
                    origin: "https://dd.denbych.com".into(),
                    mode: "resume".into(),
                    invite_id: None,
                    expected_organizer_device_id: None,
                    expected_organizer_public_key_b64: None,
                },
                false,
            )
            .unwrap();
        let sid3 = res3.guest_session_id.unwrap();
        mgr.end_session(&store, &sid3, Some("SPACE_ACCESS_DENIED"), 1_300);
        assert!(mgr
            .confirm_admission(
                &store,
                &guest,
                GuestConfirmAdmissionRequest {
                    guest_session_id: pending_id,
                    space_id: "space-trust-1".into(),
                    role: "member".into(),
                    organizer_device_id: org.device_id.clone(),
                    organizer_public_key_b64: org.public_key_b64(),
                },
                1_301
            )
            .is_err());
        assert_eq!(
            mgr.begin_session(
                &store,
                &guest,
                GuestSessionBeginRequest {
                    space_id: "space-trust-1".into(),
                    origin: "https://dd.denbych.com".into(),
                    mode: "auto".into(),
                    invite_id: Some("inv-3".into()),
                    expected_organizer_device_id: None,
                    expected_organizer_public_key_b64: None,
                },
                false,
            )
            .unwrap()
            .route,
            "temporary_guest"
        );
        let _ = SpaceItemKind::File;
    }

    #[test]
    fn move_and_zone_commands_preserve_uint64_and_enforce_viewer_role() {
        let (_dir, store, guest, org) = make_store();
        let mgr = GuestSessionManager::new();
        let b = mgr
            .begin_session(
                &store,
                &guest,
                GuestSessionBeginRequest {
                    space_id: "space-sign-1".into(),
                    origin: "https://dd.denbych.com".into(),
                    mode: "enroll".into(),
                    invite_id: Some("inv-1".into()),
                    expected_organizer_device_id: None,
                    expected_organizer_public_key_b64: None,
                },
                false,
            )
            .unwrap();
        let sid = b.guest_session_id.unwrap();
        mgr.sign_join(
            &guest,
            GuestSignJoinRequest {
                guest_session_id: sid.clone(),
                space_id: "space-sign-1".into(),
                invite_id: "inv-1".into(),
                nonce: "c".repeat(64),
            },
        )
        .unwrap();
        mgr.confirm_admission(
            &store,
            &guest,
            GuestConfirmAdmissionRequest {
                guest_session_id: sid.clone(),
                space_id: "space-sign-1".into(),
                role: "member".into(),
                organizer_device_id: org.device_id.clone(),
                organizer_public_key_b64: org.public_key_b64(),
            },
            1_000,
        )
        .unwrap();

        let mv = mgr
            .sign_move(
                &guest,
                GuestSignMoveRequest {
                    guest_session_id: sid.clone(),
                    space_id: "space-sign-1".into(),
                    item_id: "loose-1".into(),
                    base_item_revision: "9007199254740993".into(),
                    access_generation: "18446744073709551615".into(),
                    x: -0.0,
                    y: 42.5,
                    width: 240.0,
                    height: 120.0,
                    z_index: 3,
                    drag_token: Some("42".into()),
                },
                1_100,
            )
            .unwrap();
        let mv_env: serde_json::Value = serde_json::from_str(&mv.frame_json).unwrap();
        assert_eq!(mv_env["type"], "SPACE_MOVE");
        assert_eq!(mv_env["drag_token"], "42");
        let op_str = mv_env["operation"].as_str().unwrap();
        assert!(op_str.contains("\"base_item_revision\":9007199254740993"));
        assert!(op_str.contains("\"access_generation\":18446744073709551615"));
        assert!(!op_str.contains("\"sequence\""));
        let parsed_op: SpaceOperation = serde_json::from_str(op_str).unwrap();
        crate::spaces::crypto::verify_operation(&parsed_op, &guest.public_key_b64()).unwrap();

        let zn = mgr
            .sign_zone_command(
                &guest,
                GuestSignZoneCommandRequest {
                    guest_session_id: sid.clone(),
                    space_id: "space-sign-1".into(),
                    access_generation: "18446744073709551615".into(),
                    action: "move_zone".into(),
                    target_item_id: None,
                    base_item_revision: "9007199254740995".into(),
                    zone_id: Some("zone-a".into()),
                    title: None,
                    board_position: None,
                    base_zone_revision: Some("9007199254740995".into()),
                    world_origin: Some(CanvasPoint { x: -0.0, y: 12.25 }),
                    source_zone_id: None,
                    base_source_zone_revision: None,
                    target_zone_id: None,
                    base_target_zone_revision: None,
                    target_world_origin: None,
                    expected_zone_id: None,
                    drag_token: Some("7".into()),
                },
                1_200,
            )
            .unwrap();
        let zn_env: serde_json::Value = serde_json::from_str(&zn.frame_json).unwrap();
        assert_eq!(zn_env["type"], "SPACE_ZONE_COMMAND");
        assert_eq!(zn_env["drag_token"], "7");
        let zn_op_str = zn_env["operation"].as_str().unwrap();
        assert!(zn_op_str.contains("\"base_item_revision\":9007199254740995"));
        assert!(!zn_op_str.contains("\"sequence\""));
        assert!(!zn_op_str.contains("\"target_item_id\""));
        let zn_op: SpaceOperation = serde_json::from_str(zn_op_str).unwrap();
        crate::spaces::crypto::verify_operation(&zn_op, &guest.public_key_b64()).unwrap();

        // Viewer cannot sign move or zone commands
        let vb = mgr
            .begin_session(
                &store,
                &guest,
                GuestSessionBeginRequest {
                    space_id: "space-viewer-1".into(),
                    origin: "https://dd.denbych.com".into(),
                    mode: "enroll".into(),
                    invite_id: Some("inv-v".into()),
                    expected_organizer_device_id: None,
                    expected_organizer_public_key_b64: None,
                },
                false,
            )
            .unwrap();
        let vsid = vb.guest_session_id.unwrap();
        mgr.sign_join(
            &guest,
            GuestSignJoinRequest {
                guest_session_id: vsid.clone(),
                space_id: "space-viewer-1".into(),
                invite_id: "inv-v".into(),
                nonce: "d".repeat(64),
            },
        )
        .unwrap();
        mgr.confirm_admission(
            &store,
            &guest,
            GuestConfirmAdmissionRequest {
                guest_session_id: vsid.clone(),
                space_id: "space-viewer-1".into(),
                role: "viewer".into(),
                organizer_device_id: org.device_id.clone(),
                organizer_public_key_b64: org.public_key_b64(),
            },
            1_300,
        )
        .unwrap();
        assert_eq!(
            mgr.sign_move(
                &guest,
                GuestSignMoveRequest {
                    guest_session_id: vsid.clone(),
                    space_id: "space-viewer-1".into(),
                    item_id: "loose-1".into(),
                    base_item_revision: "1".into(),
                    access_generation: "1".into(),
                    x: 1.0,
                    y: 2.0,
                    width: 100.0,
                    height: 100.0,
                    z_index: 1,
                    drag_token: None,
                },
                1_300,
            )
            .unwrap_err(),
            GuestSessionError::UnauthorizedRole
        );
    }
}
