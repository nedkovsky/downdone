use super::models::{
    MembershipStatus, SharedSpace, SpaceDeviceMember, SpaceFileAvailability, SpaceItem,
    SpaceItemKind, SpaceLocalFileBinding, SpaceRole, SpaceState,
};
use super::store::SharedSpaceDocument;
use super::transfer::SharedSpaceBindingHealth;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::{HashMap, HashSet};
use std::fs::{self, File};
use std::io::{self, Read};
use std::path::Path;
use std::sync::Mutex;
use std::time::UNIX_EPOCH;

pub const HASH_CHUNK_SIZE: usize = 262_144;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SpaceFileVerificationState {
    NotApplicable,
    Pending,
    Verified,
    Failed,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SpaceFileAvailabilityReason {
    NotFileItem,
    SpaceClosed,
    SpaceExpired,
    SpacePaused,
    RequesterAccessDenied,
    ItemDeleted,
    MissingFileMetadata,
    Unpublished,
    OwnerAccessDenied,
    StoredUnavailable,
    OrganizerOffline,
    OwnerOffline,
    VerificationPending,
    VerificationFailed,
    Available,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SpaceFileAvailabilityResolution {
    pub effective_availability: Option<SpaceFileAvailability>,
    pub verification_state: SpaceFileVerificationState,
    pub failed_health: Option<SharedSpaceBindingHealth>,
    pub reason: SpaceFileAvailabilityReason,
    pub can_request_download: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SpaceOwnerConnectionSession {
    pub owner_device_id: String,
    pub connection_id: String,
    pub access_generation: u64,
    pub connected_at_ms: i64,
}

/// Privacy-safe verification result prepared for S4.2 wire delivery.
/// Contains NO local path, volume identifier, volume name, or bookmark.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SpaceFileVerificationReport {
    pub space_id: String,
    pub item_id: String,
    pub owner_device_id: String,
    pub content_version: String,
    pub connection_id: String,
    pub access_generation: u64,
    pub check_sequence: u64,
    pub health: SharedSpaceBindingHealth,
    pub checked_at_ms: i64,
    pub binding_fingerprint: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SpaceVerificationRejectionReason {
    SpaceInactive,
    SpaceMismatch,
    ItemNotFound,
    NotFileItem,
    ItemDeleted,
    MissingFileMetadata,
    Unpublished,
    SenderNotOwner,
    OwnerMismatch,
    OwnerNotAuthorized,
    StaleAccessGeneration,
    StaleConnection,
    VersionMismatch,
    BindingMismatch,
    StaleSequence,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SpaceVerificationApplyOutcome {
    Accepted(SpaceFileVerificationReport),
    Rejected(SpaceVerificationRejectionReason),
}

/// Immutable O(1)-lookup catalog index built once from a single `SharedSpaceDocument` load.
pub struct SpaceFileCatalogIndex {
    pub space: SharedSpace,
    pub space_closed: bool,
    pub members_by_id: HashMap<String, SpaceDeviceMember>,
    pub items_by_id: HashMap<String, SpaceItem>,
    pub file_item_ids_by_owner: HashMap<String, Vec<String>>,
    pub file_item_ids: Vec<String>,
    pub non_file_item_count: usize,
}

impl SpaceFileCatalogIndex {
    pub fn from_document(document: &SharedSpaceDocument, space_closed: bool) -> Self {
        let mut members_by_id = HashMap::with_capacity(document.members.len());
        for member in &document.members {
            members_by_id.insert(member.device_id.clone(), member.clone());
        }

        let mut items_by_id = HashMap::with_capacity(document.items.len());
        let mut file_item_ids_by_owner: HashMap<String, Vec<String>> = HashMap::new();
        let mut file_item_ids = Vec::new();
        let mut non_file_item_count = 0usize;

        for item in &document.items {
            items_by_id.insert(item.item_id.clone(), item.clone());
            if item.kind == SpaceItemKind::File {
                file_item_ids.push(item.item_id.clone());
                if let Some(file) = item.file.as_ref() {
                    if !file.source_device_id.is_empty() {
                        file_item_ids_by_owner
                            .entry(file.source_device_id.clone())
                            .or_default()
                            .push(item.item_id.clone());
                    }
                }
            } else {
                non_file_item_count += 1;
            }
        }

        Self {
            space: document.space.clone(),
            space_closed,
            members_by_id,
            items_by_id,
            file_item_ids_by_owner,
            file_item_ids,
            non_file_item_count,
        }
    }
}

struct TrackerState {
    organizer_online: bool,
    active_owner_sessions: HashMap<String, SpaceOwnerConnectionSession>,
    retired_connection_ids: HashSet<String>,
    reports_by_item_id: HashMap<String, SpaceFileVerificationReport>,
    sequences_by_owner: HashMap<String, HashMap<String, u64>>,
}

/// In-memory session availability state for one space.
/// Never writes to `SharedSpaceDocument`, revisions, or the op log.
pub struct SpaceFileAvailabilityTracker {
    state: Mutex<TrackerState>,
}

impl Default for SpaceFileAvailabilityTracker {
    fn default() -> Self {
        Self::new(false)
    }
}

impl SpaceFileAvailabilityTracker {
    pub fn new(organizer_online: bool) -> Self {
        Self {
            state: Mutex::new(TrackerState {
                organizer_online,
                active_owner_sessions: HashMap::new(),
                retired_connection_ids: HashSet::new(),
                reports_by_item_id: HashMap::new(),
                sequences_by_owner: HashMap::new(),
            }),
        }
    }

    pub fn is_organizer_online(&self) -> bool {
        self.state.lock().expect("availability lock").organizer_online
    }

    pub fn set_organizer_online(&self, online: bool) {
        self.state.lock().expect("availability lock").organizer_online = online;
    }

    pub fn mark_owner_connected(
        &self,
        owner_device_id: &str,
        connection_id: &str,
        access_generation: u64,
        now_ms: i64,
    ) -> bool {
        if owner_device_id.trim().is_empty() || connection_id.trim().is_empty() {
            return false;
        }
        let mut st = self.state.lock().expect("availability lock");
        if st.retired_connection_ids.contains(connection_id) {
            return false;
        }
        if let Some(existing) = st.active_owner_sessions.get(owner_device_id) {
            if existing.connection_id == connection_id {
                return false;
            }
            let old_conn = existing.connection_id.clone();
            st.retired_connection_ids.insert(old_conn);
        }
        clear_owner_reports(&mut st, owner_device_id);
        st.active_owner_sessions.insert(
            owner_device_id.to_string(),
            SpaceOwnerConnectionSession {
                owner_device_id: owner_device_id.to_string(),
                connection_id: connection_id.to_string(),
                access_generation,
                connected_at_ms: now_ms,
            },
        );
        true
    }

    pub fn mark_owner_disconnected(
        &self,
        owner_device_id: &str,
        connection_id: Option<&str>,
    ) -> bool {
        let mut st = self.state.lock().expect("availability lock");
        let Some(existing) = st.active_owner_sessions.get(owner_device_id) else {
            return false;
        };
        if let Some(expected_conn) = connection_id {
            if existing.connection_id != expected_conn {
                return false;
            }
        }
        let removed = st.active_owner_sessions.remove(owner_device_id).unwrap();
        st.retired_connection_ids.insert(removed.connection_id);
        clear_owner_reports(&mut st, owner_device_id);
        true
    }

    pub fn invalidate_binding(&self, owner_device_id: &str, item_id: &str) {
        self.invalidate_binding_with_min_sequence(owner_device_id, item_id, None);
    }

    pub fn invalidate_binding_with_min_sequence(
        &self,
        owner_device_id: &str,
        item_id: &str,
        min_next_sequence: Option<u64>,
    ) {
        let mut st = self.state.lock().expect("availability lock");
        // Keep the sequence floor until this connection retires.
        if st
            .reports_by_item_id
            .get(item_id)
            .is_some_and(|r| r.owner_device_id == owner_device_id)
        {
            st.reports_by_item_id.remove(item_id);
        }
        if let Some(min_next) = min_next_sequence {
            if min_next > 1 {
                let floor = min_next - 1;
                let sequences = st
                    .sequences_by_owner
                    .entry(owner_device_id.to_string())
                    .or_default();
                let entry = sequences.entry(item_id.to_string()).or_insert(0);
                if floor > *entry {
                    *entry = floor;
                }
            }
        }
    }

    pub fn active_owner_session(&self, owner_device_id: &str) -> Option<SpaceOwnerConnectionSession> {
        self.state
            .lock()
            .expect("availability lock")
            .active_owner_sessions
            .get(owner_device_id)
            .cloned()
    }

    pub fn record_verification_result(
        &self,
        report: SpaceFileVerificationReport,
        authenticated_sender_device_id: &str,
        index: &SpaceFileCatalogIndex,
        expected_binding_id: Option<&str>,
        now_ms: i64,
    ) -> SpaceVerificationApplyOutcome {
        if index.space_closed || space_inactive_reason(&index.space, now_ms).is_some() {
            return SpaceVerificationApplyOutcome::Rejected(
                SpaceVerificationRejectionReason::SpaceInactive,
            );
        }
        if report.space_id != index.space.space_id {
            return SpaceVerificationApplyOutcome::Rejected(
                SpaceVerificationRejectionReason::SpaceMismatch,
            );
        }
        let Some(item) = index.items_by_id.get(&report.item_id) else {
            return SpaceVerificationApplyOutcome::Rejected(
                SpaceVerificationRejectionReason::ItemNotFound,
            );
        };
        if item.kind != SpaceItemKind::File {
            return SpaceVerificationApplyOutcome::Rejected(
                SpaceVerificationRejectionReason::NotFileItem,
            );
        }
        if item.deleted || item.space_id != index.space.space_id {
            return SpaceVerificationApplyOutcome::Rejected(
                SpaceVerificationRejectionReason::ItemDeleted,
            );
        }
        let Some(file) = item.file.as_ref() else {
            return SpaceVerificationApplyOutcome::Rejected(
                SpaceVerificationRejectionReason::MissingFileMetadata,
            );
        };
        if file.source_device_id.is_empty() || file.content_version.is_empty() {
            return SpaceVerificationApplyOutcome::Rejected(
                SpaceVerificationRejectionReason::MissingFileMetadata,
            );
        }
        if file.availability == SpaceFileAvailability::Unpublished {
            return SpaceVerificationApplyOutcome::Rejected(
                SpaceVerificationRejectionReason::Unpublished,
            );
        }
        if authenticated_sender_device_id != file.source_device_id {
            return SpaceVerificationApplyOutcome::Rejected(
                SpaceVerificationRejectionReason::SenderNotOwner,
            );
        }
        if report.owner_device_id != file.source_device_id
            || item.author_device_id != file.source_device_id
        {
            return SpaceVerificationApplyOutcome::Rejected(
                SpaceVerificationRejectionReason::OwnerMismatch,
            );
        }
        if report.access_generation != index.space.access_generation {
            return SpaceVerificationApplyOutcome::Rejected(
                SpaceVerificationRejectionReason::StaleAccessGeneration,
            );
        }
        if !is_member_authorized(&file.source_device_id, &index.members_by_id, &index.space) {
            return SpaceVerificationApplyOutcome::Rejected(
                SpaceVerificationRejectionReason::OwnerNotAuthorized,
            );
        }
        if report.content_version != file.content_version {
            return SpaceVerificationApplyOutcome::Rejected(
                SpaceVerificationRejectionReason::VersionMismatch,
            );
        }
        if let Some(expected_bind) = expected_binding_id {
            if report.binding_fingerprint.as_deref() != Some(expected_bind) {
                return SpaceVerificationApplyOutcome::Rejected(
                    SpaceVerificationRejectionReason::BindingMismatch,
                );
            }
        }

        let mut st = self.state.lock().expect("availability lock");
        let Some(session) = st.active_owner_sessions.get(&file.source_device_id) else {
            return SpaceVerificationApplyOutcome::Rejected(
                SpaceVerificationRejectionReason::StaleConnection,
            );
        };
        if session.connection_id != report.connection_id
            || session.access_generation != index.space.access_generation
        {
            return SpaceVerificationApplyOutcome::Rejected(
                SpaceVerificationRejectionReason::StaleConnection,
            );
        }

        let sequences = st.sequences_by_owner.entry(file.source_device_id.clone()).or_default();
        if sequences.get(&report.item_id).is_some_and(|&last| report.check_sequence <= last) {
            return SpaceVerificationApplyOutcome::Rejected(
                SpaceVerificationRejectionReason::StaleSequence,
            );
        }
        sequences.insert(report.item_id.clone(), report.check_sequence);
        st.reports_by_item_id.insert(report.item_id.clone(), report.clone());
        SpaceVerificationApplyOutcome::Accepted(report)
    }

    pub fn record_verification_result_in_document(
        &self,
        report: SpaceFileVerificationReport,
        authenticated_sender_device_id: &str,
        document: &SharedSpaceDocument,
        space_closed: bool,
        expected_binding_id: Option<&str>,
        now_ms: i64,
    ) -> SpaceVerificationApplyOutcome {
        let index = SpaceFileCatalogIndex::from_document(document, space_closed);
        self.record_verification_result(
            report,
            authenticated_sender_device_id,
            &index,
            expected_binding_id,
            now_ms,
        )
    }

    pub fn evaluate(
        &self,
        item_id: &str,
        index: &SpaceFileCatalogIndex,
        requester_device_id: &str,
        organizer_online: Option<bool>,
        expected_binding_id: Option<&str>,
        now_ms: i64,
    ) -> SpaceFileAvailabilityResolution {
        let Some(item) = index.items_by_id.get(item_id) else {
            return SpaceFileAvailabilityResolution {
                effective_availability: Some(SpaceFileAvailability::Unpublished),
                verification_state: SpaceFileVerificationState::NotApplicable,
                failed_health: None,
                reason: SpaceFileAvailabilityReason::ItemDeleted,
                can_request_download: false,
            };
        };
        let st = self.state.lock().expect("availability lock");
        evaluate_locked(
            &st,
            item,
            &index.space,
            &index.members_by_id,
            index.space_closed,
            requester_device_id,
            st.organizer_online && organizer_online != Some(false),
            expected_binding_id,
            now_ms,
        )
    }

    #[allow(clippy::too_many_arguments)]
    pub fn evaluate_in_document(
        &self,
        item: &SpaceItem,
        document: &SharedSpaceDocument,
        requester_device_id: &str,
        space_closed: bool,
        organizer_online: Option<bool>,
        expected_binding_id: Option<&str>,
        now_ms: i64,
    ) -> SpaceFileAvailabilityResolution {
        let index = SpaceFileCatalogIndex::from_document(document, space_closed);
        self.evaluate(
            &item.item_id,
            &index,
            requester_device_id,
            organizer_online,
            expected_binding_id,
            now_ms,
        )
    }

    pub fn evaluate_all_files(
        &self,
        index: &SpaceFileCatalogIndex,
        requester_device_id: &str,
        organizer_online: Option<bool>,
        expected_binding_ids: Option<&HashMap<String, String>>,
        now_ms: i64,
    ) -> HashMap<String, SpaceFileAvailabilityResolution> {
        let st = self.state.lock().expect("availability lock");
        let org_online = st.organizer_online && organizer_online != Some(false);
        let mut out = HashMap::with_capacity(index.file_item_ids.len());
        for item_id in &index.file_item_ids {
            let Some(item) = index.items_by_id.get(item_id) else {
                continue;
            };
            let expected_bind = expected_binding_ids
                .and_then(|m| m.get(item_id))
                .map(|s| s.as_str());
            out.insert(
                item_id.clone(),
                evaluate_locked(
                    &st,
                    item,
                    &index.space,
                    &index.members_by_id,
                    index.space_closed,
                    requester_device_id,
                    org_online,
                    expected_bind,
                    now_ms,
                ),
            );
        }
        out
    }

    pub fn evaluate_owned_files(
        &self,
        owner_device_id: &str,
        index: &SpaceFileCatalogIndex,
        requester_device_id: &str,
        organizer_online: Option<bool>,
        expected_binding_ids: Option<&HashMap<String, String>>,
        now_ms: i64,
    ) -> HashMap<String, SpaceFileAvailabilityResolution> {
        let Some(item_ids) = index.file_item_ids_by_owner.get(owner_device_id) else {
            return HashMap::new();
        };
        let st = self.state.lock().expect("availability lock");
        let org_online = st.organizer_online && organizer_online != Some(false);
        let mut out = HashMap::with_capacity(item_ids.len());
        for item_id in item_ids {
            let Some(item) = index.items_by_id.get(item_id) else {
                continue;
            };
            let expected_bind = expected_binding_ids
                .and_then(|m| m.get(item_id))
                .map(|s| s.as_str());
            out.insert(
                item_id.clone(),
                evaluate_locked(
                    &st,
                    item,
                    &index.space,
                    &index.members_by_id,
                    index.space_closed,
                    requester_device_id,
                    org_online,
                    expected_bind,
                    now_ms,
                ),
            );
        }
        out
    }
}

fn clear_owner_reports(st: &mut TrackerState, owner_device_id: &str) {
    if let Some(sequences) = st.sequences_by_owner.remove(owner_device_id) {
        for item_id in sequences.keys() {
            if st.reports_by_item_id.get(item_id).is_some_and(|r| r.owner_device_id == owner_device_id) {
                st.reports_by_item_id.remove(item_id);
            }
        }
    }
}

fn space_inactive_reason(space: &SharedSpace, now_ms: i64) -> Option<SpaceFileAvailabilityReason> {
    if space.state == SpaceState::Closed {
        return Some(SpaceFileAvailabilityReason::SpaceClosed);
    }
    if space.state == SpaceState::Expired || space.expires_at_ms.is_some_and(|exp| now_ms >= exp) {
        return Some(SpaceFileAvailabilityReason::SpaceExpired);
    }
    if space.state == SpaceState::Paused {
        return Some(SpaceFileAvailabilityReason::SpacePaused);
    }
    None
}

fn is_member_authorized(
    device_id: &str,
    members_by_id: &HashMap<String, SpaceDeviceMember>,
    space: &SharedSpace,
) -> bool {
    let Some(member) = members_by_id.get(device_id) else {
        return false;
    };
    if member.status != MembershipStatus::Approved
        || member.access_generation != space.access_generation
    {
        return false;
    }
    if member.role == SpaceRole::Organizer && member.device_id != space.organizer_device_id {
        return false;
    }
    true
}

#[allow(clippy::too_many_arguments)]
fn evaluate_locked(
    st: &TrackerState,
    item: &SpaceItem,
    space: &SharedSpace,
    members_by_id: &HashMap<String, SpaceDeviceMember>,
    space_closed: bool,
    requester_device_id: &str,
    organizer_online: bool,
    expected_binding_id: Option<&str>,
    now_ms: i64,
) -> SpaceFileAvailabilityResolution {
    // Priority 1: Non-file items are untouched by file availability rules.
    if item.kind != SpaceItemKind::File {
        return SpaceFileAvailabilityResolution {
            effective_availability: None,
            verification_state: SpaceFileVerificationState::NotApplicable,
            failed_health: None,
            reason: SpaceFileAvailabilityReason::NotFileItem,
            can_request_download: false,
        };
    }
    // Priority 2: Space closed.
    if space_closed || space.state == SpaceState::Closed {
        return SpaceFileAvailabilityResolution {
            effective_availability: Some(SpaceFileAvailability::AccessDenied),
            verification_state: SpaceFileVerificationState::NotApplicable,
            failed_health: None,
            reason: SpaceFileAvailabilityReason::SpaceClosed,
            can_request_download: false,
        };
    }
    // Priority 3: Space expired.
    if space.state == SpaceState::Expired || space.expires_at_ms.is_some_and(|exp| now_ms >= exp) {
        return SpaceFileAvailabilityResolution {
            effective_availability: Some(SpaceFileAvailability::AccessDenied),
            verification_state: SpaceFileVerificationState::NotApplicable,
            failed_health: None,
            reason: SpaceFileAvailabilityReason::SpaceExpired,
            can_request_download: false,
        };
    }
    // Priority 4: Space paused.
    if space.state == SpaceState::Paused {
        return SpaceFileAvailabilityResolution {
            effective_availability: Some(SpaceFileAvailability::AccessDenied),
            verification_state: SpaceFileVerificationState::NotApplicable,
            failed_health: None,
            reason: SpaceFileAvailabilityReason::SpacePaused,
            can_request_download: false,
        };
    }
    // Priority 5: Requester access denied (never masked by offline).
    if !is_member_authorized(requester_device_id, members_by_id, space) {
        return SpaceFileAvailabilityResolution {
            effective_availability: Some(SpaceFileAvailability::AccessDenied),
            verification_state: SpaceFileVerificationState::NotApplicable,
            failed_health: None,
            reason: SpaceFileAvailabilityReason::RequesterAccessDenied,
            can_request_download: false,
        };
    }
    // Priority 6: Deleted or cross-space item.
    if item.deleted || item.space_id != space.space_id {
        return SpaceFileAvailabilityResolution {
            effective_availability: Some(SpaceFileAvailability::Unpublished),
            verification_state: SpaceFileVerificationState::NotApplicable,
            failed_health: None,
            reason: SpaceFileAvailabilityReason::ItemDeleted,
            can_request_download: false,
        };
    }
    // Priority 7: Missing/invalid file metadata.
    let Some(file) = item.file.as_ref() else {
        return SpaceFileAvailabilityResolution {
            effective_availability: Some(SpaceFileAvailability::Unpublished),
            verification_state: SpaceFileVerificationState::NotApplicable,
            failed_health: None,
            reason: SpaceFileAvailabilityReason::MissingFileMetadata,
            can_request_download: false,
        };
    };
    if file.source_device_id.is_empty() || file.content_version.is_empty() {
        return SpaceFileAvailabilityResolution {
            effective_availability: Some(SpaceFileAvailability::Unpublished),
            verification_state: SpaceFileVerificationState::NotApplicable,
            failed_health: None,
            reason: SpaceFileAvailabilityReason::MissingFileMetadata,
            can_request_download: false,
        };
    }
    // Priority 8: Stored publication unpublished (never masked by offline).
    if file.availability == SpaceFileAvailability::Unpublished {
        return SpaceFileAvailabilityResolution {
            effective_availability: Some(SpaceFileAvailability::Unpublished),
            verification_state: SpaceFileVerificationState::NotApplicable,
            failed_health: None,
            reason: SpaceFileAvailabilityReason::Unpublished,
            can_request_download: false,
        };
    }
    // Priority 9: Owner access denied or source/author mismatch (never masked by offline).
    if file.source_device_id != item.author_device_id
        || !is_member_authorized(&file.source_device_id, members_by_id, space)
    {
        return SpaceFileAvailabilityResolution {
            effective_availability: Some(SpaceFileAvailability::AccessDenied),
            verification_state: SpaceFileVerificationState::NotApplicable,
            failed_health: None,
            reason: SpaceFileAvailabilityReason::OwnerAccessDenied,
            can_request_download: false,
        };
    }
    // Priority 10: Stored publication unavailable.
    if file.availability != SpaceFileAvailability::Available {
        return SpaceFileAvailabilityResolution {
            effective_availability: Some(file.availability),
            verification_state: SpaceFileVerificationState::NotApplicable,
            failed_health: None,
            reason: SpaceFileAvailabilityReason::StoredUnavailable,
            can_request_download: false,
        };
    }
    // Priority 11: Organizer offline.
    if !organizer_online {
        return SpaceFileAvailabilityResolution {
            effective_availability: Some(SpaceFileAvailability::OrganizerOffline),
            verification_state: SpaceFileVerificationState::NotApplicable,
            failed_health: None,
            reason: SpaceFileAvailabilityReason::OrganizerOffline,
            can_request_download: false,
        };
    }
    // Priority 12: Owner offline (or active session from stale generation).
    let Some(session) = st.active_owner_sessions.get(&file.source_device_id) else {
        return SpaceFileAvailabilityResolution {
            effective_availability: Some(SpaceFileAvailability::OwnerOffline),
            verification_state: SpaceFileVerificationState::NotApplicable,
            failed_health: None,
            reason: SpaceFileAvailabilityReason::OwnerOffline,
            can_request_download: false,
        };
    };
    if session.access_generation != space.access_generation {
        return SpaceFileAvailabilityResolution {
            effective_availability: Some(SpaceFileAvailability::OwnerOffline),
            verification_state: SpaceFileVerificationState::NotApplicable,
            failed_health: None,
            reason: SpaceFileAvailabilityReason::OwnerOffline,
            can_request_download: false,
        };
    }
    // Priority 13: Verification pending.
    let report_matches = st.reports_by_item_id.get(&item.item_id).filter(|r| {
        r.space_id == space.space_id
            && r.item_id == item.item_id
            && r.owner_device_id == file.source_device_id
            && r.content_version == file.content_version
            && r.connection_id == session.connection_id
            && r.access_generation == space.access_generation
            && expected_binding_id.is_none_or(|b| r.binding_fingerprint.as_deref() == Some(b))
    });
    let Some(report) = report_matches else {
        return SpaceFileAvailabilityResolution {
            effective_availability: Some(SpaceFileAvailability::OwnerOffline),
            verification_state: SpaceFileVerificationState::Pending,
            failed_health: None,
            reason: SpaceFileAvailabilityReason::VerificationPending,
            can_request_download: false,
        };
    };
    // Priority 14: Verification failed.
    if report.health != SharedSpaceBindingHealth::Available {
        return SpaceFileAvailabilityResolution {
            effective_availability: Some(report.health.as_file_availability()),
            verification_state: SpaceFileVerificationState::Failed,
            failed_health: Some(report.health),
            reason: SpaceFileAvailabilityReason::VerificationFailed,
            can_request_download: false,
        };
    }
    // Priority 15: Verified available.
    SpaceFileAvailabilityResolution {
        effective_availability: Some(SpaceFileAvailability::Available),
        verification_state: SpaceFileVerificationState::Verified,
        failed_health: None,
        reason: SpaceFileAvailabilityReason::Available,
        can_request_download: true,
    }
}

/// Deterministic privacy-safe binding fingerprint matching Swift `SpaceLocalFileBinding.bindingFingerprint`.
pub fn binding_fingerprint(binding: &SpaceLocalFileBinding) -> String {
    let sha = binding
        .verified_sha256_hex
        .as_deref()
        .map(|s| s.to_ascii_lowercase())
        .unwrap_or_default();
    let canonical = format!(
        "dd-binding-v1|{}|{}|{}|{}|{}|{}|{}|{}",
        binding.space_id,
        binding.item_id,
        binding.volume_identifier,
        binding.local_path,
        binding.expected_size_bytes,
        binding.expected_modified_at_ms,
        binding.verified_content_version,
        sha
    );
    let digest = Sha256::digest(canonical.as_bytes());
    let mut out = String::with_capacity(64);
    for b in digest {
        out.push_str(&format!("{b:02x}"));
    }
    out
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SpaceFileSourceError {
    NotFound,
    PermissionDenied,
    NotRegularFile,
    IoError(String),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SpaceFileIdentity {
    pub device_id: u64,
    pub inode: u64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SpaceFileStat {
    pub is_regular_file: bool,
    pub size_bytes: u64,
    pub modified_at_ms: i64,
    pub identity: Option<SpaceFileIdentity>,
}

pub trait SpaceFileReadStream: Send {
    fn stat_handle(&self) -> Result<SpaceFileStat, SpaceFileSourceError>;
    fn read_chunk(&mut self, max_bytes: usize) -> Result<Vec<u8>, SpaceFileSourceError>;
}

pub trait SpaceLocalFileSource: Send + Sync {
    fn volume_mount_exists(&self, local_path: &str) -> bool;
    fn stat(&self, path: &str) -> Result<SpaceFileStat, SpaceFileSourceError>;
    fn open_for_reading(
        &self,
        path: &str,
    ) -> Result<Box<dyn SpaceFileReadStream>, SpaceFileSourceError>;
}

#[derive(Debug, Default, Clone, Copy)]
pub struct SystemSpaceLocalFileSource;

struct StdFileReadStream {
    file: File,
}

impl SpaceFileReadStream for StdFileReadStream {
    fn stat_handle(&self) -> Result<SpaceFileStat, SpaceFileSourceError> {
        let meta = self.file.metadata().map_err(map_io_error)?;
        Ok(file_stat_from_metadata(&meta))
    }

    fn read_chunk(&mut self, max_bytes: usize) -> Result<Vec<u8>, SpaceFileSourceError> {
        if max_bytes == 0 {
            return Ok(Vec::new());
        }
        let mut buf = vec![0u8; max_bytes];
        let n = self.file.read(&mut buf).map_err(map_io_error)?;
        buf.truncate(n);
        Ok(buf)
    }
}

impl SpaceLocalFileSource for SystemSpaceLocalFileSource {
    fn volume_mount_exists(&self, local_path: &str) -> bool {
        #[cfg(unix)]
        {
            if let Some(rest) = local_path.strip_prefix("/Volumes/") {
                if let Some(vol_name) = rest.split('/').find(|s| !s.is_empty()) {
                    return Path::new(&format!("/Volumes/{vol_name}")).exists();
                }
            }
            true
        }
        #[cfg(windows)]
        {
            let bytes = local_path.as_bytes();
            if bytes.len() >= 3 && bytes[1] == b':' && bytes[0].is_ascii_alphabetic() {
                let root = format!("{}:\\", bytes[0] as char);
                return Path::new(&root).exists();
            }
            if let Some(rest) = local_path.strip_prefix("\\\\") {
                let mut parts = rest.split('\\').filter(|s| !s.is_empty());
                if let (Some(server), Some(share)) = (parts.next(), parts.next()) {
                    return Path::new(&format!("\\\\{server}\\{share}\\")).exists();
                }
            }
            true
        }
    }

    fn stat(&self, path: &str) -> Result<SpaceFileStat, SpaceFileSourceError> {
        let meta = fs::metadata(path).map_err(map_io_error)?;
        Ok(file_stat_from_metadata(&meta))
    }

    fn open_for_reading(
        &self,
        path: &str,
    ) -> Result<Box<dyn SpaceFileReadStream>, SpaceFileSourceError> {
        let file = File::open(path).map_err(map_io_error)?;
        Ok(Box::new(StdFileReadStream { file }))
    }
}

fn file_stat_from_metadata(meta: &fs::Metadata) -> SpaceFileStat {
    let modified_at_ms = meta
        .modified()
        .ok()
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0);
    #[cfg(unix)]
    let identity = {
        use std::os::unix::fs::MetadataExt;
        Some(SpaceFileIdentity {
            device_id: meta.dev(),
            inode: meta.ino(),
        })
    };
    #[cfg(not(unix))]
    let identity = None;

    SpaceFileStat {
        is_regular_file: meta.is_file(),
        size_bytes: meta.len(),
        modified_at_ms,
        identity,
    }
}

fn map_io_error(err: io::Error) -> SpaceFileSourceError {
    match err.kind() {
        io::ErrorKind::NotFound => SpaceFileSourceError::NotFound,
        io::ErrorKind::PermissionDenied => SpaceFileSourceError::PermissionDenied,
        io::ErrorKind::IsADirectory => SpaceFileSourceError::NotRegularFile,
        _ => SpaceFileSourceError::IoError(err.to_string()),
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SpaceOwnerOriginalVerificationDetail {
    pub health: SharedSpaceBindingHealth,
    pub verified_sha256: Option<String>,
    pub modified_during_check: bool,
    pub failure_detail: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SpaceOwnerOriginalCheckOutcome {
    Checked {
        report: SpaceFileVerificationReport,
        detail: SpaceOwnerOriginalVerificationDetail,
    },
    ForeignOwnerNotInspected,
    InvalidItem(SpaceVerificationRejectionReason),
}

fn is_valid_sha256_hex(raw: &str) -> bool {
    raw.len() == 64 && raw.bytes().all(|b| b.is_ascii_hexdigit())
}

fn failed_detail(
    health: SharedSpaceBindingHealth,
    detail: &str,
    modified_during_check: bool,
) -> SpaceOwnerOriginalVerificationDetail {
    SpaceOwnerOriginalVerificationDetail {
        health,
        verified_sha256: None,
        modified_during_check,
        failure_detail: Some(detail.to_string()),
    }
}

fn map_source_error(err: SpaceFileSourceError) -> SpaceOwnerOriginalVerificationDetail {
    match err {
        SpaceFileSourceError::NotFound => {
            failed_detail(SharedSpaceBindingHealth::FileMoved, "not_found", false)
        }
        SpaceFileSourceError::PermissionDenied => failed_detail(
            SharedSpaceBindingHealth::AccessDenied,
            "permission_denied",
            false,
        ),
        SpaceFileSourceError::NotRegularFile => failed_detail(
            SharedSpaceBindingHealth::VersionChanged,
            "not_regular_file",
            false,
        ),
        SpaceFileSourceError::IoError(msg) => {
            failed_detail(SharedSpaceBindingHealth::AccessDenied, &msg, false)
        }
    }
}

/// Strictly inspects an owner's local binding without loading the whole file into memory.
/// Fails closed on ANY stat, open, or read error — never returns `Available` on read failure.
#[allow(clippy::too_many_arguments)]
pub fn inspect_binding_with_source(
    binding: &SpaceLocalFileBinding,
    expected_space_id: Option<&str>,
    expected_item_id: Option<&str>,
    expected_content_version: Option<&str>,
    expected_size_bytes: Option<u64>,
    metadata_sha256_hex: Option<&str>,
    current_volume_id: Option<&str>,
    file_source: &dyn SpaceLocalFileSource,
) -> SpaceOwnerOriginalVerificationDetail {
    if let Some(exp) = expected_space_id {
        if binding.space_id != exp {
            return failed_detail(
                SharedSpaceBindingHealth::VersionChanged,
                "space_id_mismatch",
                false,
            );
        }
    }
    if let Some(exp) = expected_item_id {
        if binding.item_id != exp {
            return failed_detail(
                SharedSpaceBindingHealth::VersionChanged,
                "item_id_mismatch",
                false,
            );
        }
    }
    if let Some(exp) = expected_content_version {
        if binding.verified_content_version != exp {
            return failed_detail(
                SharedSpaceBindingHealth::VersionChanged,
                "content_version_mismatch",
                false,
            );
        }
    }
    if let Some(exp) = expected_size_bytes {
        if binding.expected_size_bytes != exp {
            return failed_detail(
                SharedSpaceBindingHealth::VersionChanged,
                "expected_size_mismatch",
                false,
            );
        }
    }

    let normalized_meta_sha = match metadata_sha256_hex {
        Some(raw) => {
            if !is_valid_sha256_hex(raw) {
                return failed_detail(
                    SharedSpaceBindingHealth::VersionChanged,
                    "invalid_metadata_sha256",
                    false,
                );
            }
            Some(raw.to_ascii_lowercase())
        }
        None => None,
    };
    let normalized_bind_sha = match binding.verified_sha256_hex.as_deref() {
        Some(raw) => {
            if !is_valid_sha256_hex(raw) {
                return failed_detail(
                    SharedSpaceBindingHealth::VersionChanged,
                    "invalid_binding_sha256",
                    false,
                );
            }
            Some(raw.to_ascii_lowercase())
        }
        None => None,
    };
    if let (Some(meta_sha), Some(bind_sha)) =
        (normalized_meta_sha.as_deref(), normalized_bind_sha.as_deref())
    {
        if meta_sha != bind_sha {
            return failed_detail(
                SharedSpaceBindingHealth::VersionChanged,
                "metadata_binding_sha_mismatch",
                false,
            );
        }
    }
    let expected_sha = normalized_meta_sha.or(normalized_bind_sha);

    if binding.volume_identifier.trim().is_empty() {
        return failed_detail(
            SharedSpaceBindingHealth::VolumeDisconnected,
            "missing_volume_identifier",
            false,
        );
    }
    if let Some(vid) = current_volume_id {
        if vid != binding.volume_identifier {
            return failed_detail(
                SharedSpaceBindingHealth::VolumeDisconnected,
                "volume_identifier_mismatch",
                false,
            );
        }
    }
    if !file_source.volume_mount_exists(&binding.local_path) {
        return failed_detail(
            SharedSpaceBindingHealth::VolumeDisconnected,
            "volume_unmounted",
            false,
        );
    }

    let stat1 = match file_source.stat(&binding.local_path) {
        Ok(s) => s,
        Err(e) => return map_source_error(e),
    };
    if !stat1.is_regular_file {
        return failed_detail(
            SharedSpaceBindingHealth::VersionChanged,
            "not_regular_file",
            false,
        );
    }
    if stat1.size_bytes != binding.expected_size_bytes
        || stat1.modified_at_ms != binding.expected_modified_at_ms
    {
        return failed_detail(
            SharedSpaceBindingHealth::VersionChanged,
            "metadata_drift",
            false,
        );
    }

    let mut stream = match file_source.open_for_reading(&binding.local_path) {
        Ok(s) => s,
        Err(e) => return map_source_error(e),
    };
    let fd_stat1 = match stream.stat_handle() {
        Ok(s) => s,
        Err(e) => return map_source_error(e),
    };
    if !fd_stat1.is_regular_file {
        return failed_detail(
            SharedSpaceBindingHealth::VersionChanged,
            "not_regular_file",
            false,
        );
    }
    if let (Some(id1), Some(fd_id1)) = (stat1.identity, fd_stat1.identity) {
        if id1 != fd_id1 {
            return failed_detail(
                SharedSpaceBindingHealth::VersionChanged,
                "modified_during_check",
                true,
            );
        }
    }
    if fd_stat1.size_bytes != binding.expected_size_bytes
        || fd_stat1.modified_at_ms != binding.expected_modified_at_ms
    {
        return failed_detail(
            SharedSpaceBindingHealth::VersionChanged,
            "modified_during_check",
            true,
        );
    }

    let computed_sha = if let Some(exp_sha) = expected_sha.as_deref() {
        let mut hasher = Sha256::new();
        let mut total_read: u64 = 0;
        loop {
            let chunk = match stream.read_chunk(HASH_CHUNK_SIZE) {
                Ok(c) => c,
                Err(e) => return map_source_error(e),
            };
            if chunk.is_empty() {
                break;
            }
            let Some(next_total) = total_read.checked_add(chunk.len() as u64) else {
                return failed_detail(
                    SharedSpaceBindingHealth::VersionChanged,
                    "modified_during_check",
                    true,
                );
            };
            if next_total > binding.expected_size_bytes {
                return failed_detail(
                    SharedSpaceBindingHealth::VersionChanged,
                    "modified_during_check",
                    true,
                );
            }
            total_read = next_total;
            hasher.update(&chunk);
        }
        if total_read != binding.expected_size_bytes {
            return failed_detail(
                SharedSpaceBindingHealth::VersionChanged,
                "modified_during_check",
                true,
            );
        }
        let digest = hasher.finalize();
        let mut actual_sha = String::with_capacity(64);
        for b in digest {
            actual_sha.push_str(&format!("{b:02x}"));
        }
        if actual_sha != exp_sha {
            return failed_detail(
                SharedSpaceBindingHealth::VersionChanged,
                "sha256_mismatch",
                false,
            );
        }
        Some(actual_sha)
    } else {
        let probe = match stream.read_chunk(1) {
            Ok(c) => c,
            Err(e) => return map_source_error(e),
        };
        if binding.expected_size_bytes > 0 && probe.is_empty() {
            return failed_detail(
                SharedSpaceBindingHealth::VersionChanged,
                "modified_during_check",
                true,
            );
        }
        if binding.expected_size_bytes == 0 && !probe.is_empty() {
            return failed_detail(
                SharedSpaceBindingHealth::VersionChanged,
                "modified_during_check",
                true,
            );
        }
        None
    };

    let stat2 = match file_source.stat(&binding.local_path) {
        Ok(s) => s,
        Err(e) => return map_source_error(e),
    };
    let fd_stat2 = match stream.stat_handle() {
        Ok(s) => s,
        Err(e) => return map_source_error(e),
    };

    if !stat2.is_regular_file
        || !fd_stat2.is_regular_file
        || stat2.size_bytes != binding.expected_size_bytes
        || fd_stat2.size_bytes != binding.expected_size_bytes
        || stat2.modified_at_ms != binding.expected_modified_at_ms
        || fd_stat2.modified_at_ms != binding.expected_modified_at_ms
    {
        return failed_detail(
            SharedSpaceBindingHealth::VersionChanged,
            "modified_during_check",
            true,
        );
    }
    if let Some(id1) = stat1.identity {
        if stat2.identity.is_some_and(|id2| id2 != id1)
            || fd_stat2.identity.is_some_and(|id2| id2 != id1)
        {
            return failed_detail(
                SharedSpaceBindingHealth::VersionChanged,
                "modified_during_check",
                true,
            );
        }
    }

    SpaceOwnerOriginalVerificationDetail {
        health: SharedSpaceBindingHealth::Available,
        verified_sha256: computed_sha,
        modified_during_check: false,
        failure_detail: None,
    }
}

/// Inspects a file ONLY when `local_device_id` is its authoritative owner.
/// A host without the original returns `ForeignOwnerNotInspected` without touching the filesystem.
#[allow(clippy::too_many_arguments)]
pub fn verify_owned_original(
    space_id: &str,
    item: &SpaceItem,
    local_device_id: &str,
    binding: &SpaceLocalFileBinding,
    connection_id: &str,
    access_generation: u64,
    check_sequence: u64,
    current_volume_id: Option<&str>,
    now_ms: i64,
    file_source: &dyn SpaceLocalFileSource,
) -> SpaceOwnerOriginalCheckOutcome {
    if item.kind != SpaceItemKind::File {
        return SpaceOwnerOriginalCheckOutcome::InvalidItem(
            SpaceVerificationRejectionReason::NotFileItem,
        );
    }
    if item.deleted {
        return SpaceOwnerOriginalCheckOutcome::InvalidItem(
            SpaceVerificationRejectionReason::ItemDeleted,
        );
    }
    let Some(file) = item.file.as_ref() else {
        return SpaceOwnerOriginalCheckOutcome::InvalidItem(
            SpaceVerificationRejectionReason::MissingFileMetadata,
        );
    };
    if file.source_device_id.is_empty() || file.content_version.is_empty() {
        return SpaceOwnerOriginalCheckOutcome::InvalidItem(
            SpaceVerificationRejectionReason::MissingFileMetadata,
        );
    }
    if file.availability == SpaceFileAvailability::Unpublished {
        return SpaceOwnerOriginalCheckOutcome::InvalidItem(
            SpaceVerificationRejectionReason::Unpublished,
        );
    }
    if file.source_device_id != local_device_id || item.author_device_id != local_device_id {
        return SpaceOwnerOriginalCheckOutcome::ForeignOwnerNotInspected;
    }
    if item.space_id != space_id {
        return SpaceOwnerOriginalCheckOutcome::InvalidItem(
            SpaceVerificationRejectionReason::SpaceMismatch,
        );
    }

    let detail = inspect_binding_with_source(
        binding,
        Some(space_id),
        Some(&item.item_id),
        Some(&file.content_version),
        Some(file.size_bytes),
        file.sha256_hex.as_deref(),
        current_volume_id,
        file_source,
    );
    let report = SpaceFileVerificationReport {
        space_id: space_id.to_string(),
        item_id: item.item_id.clone(),
        owner_device_id: local_device_id.to_string(),
        content_version: file.content_version.clone(),
        connection_id: connection_id.to_string(),
        access_generation,
        check_sequence,
        health: detail.health,
        checked_at_ms: now_ms,
        binding_fingerprint: Some(binding_fingerprint(binding)),
    };
    SpaceOwnerOriginalCheckOutcome::Checked { report, detail }
}

#[allow(clippy::too_many_arguments)]
pub async fn verify_owned_original_async(
    space_id: String,
    item: SpaceItem,
    local_device_id: String,
    binding: SpaceLocalFileBinding,
    connection_id: String,
    access_generation: u64,
    check_sequence: u64,
    current_volume_id: Option<String>,
    now_ms: i64,
    file_source: std::sync::Arc<dyn SpaceLocalFileSource>,
) -> Result<SpaceOwnerOriginalCheckOutcome, tokio::task::JoinError> {
    tokio::task::spawn_blocking(move || {
        verify_owned_original(
            &space_id,
            &item,
            &local_device_id,
            &binding,
            &connection_id,
            access_generation,
            check_sequence,
            current_volume_id.as_deref(),
            now_ms,
            file_source.as_ref(),
        )
    })
    .await
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicBool, Ordering};
    use std::sync::Arc;

    struct FailingReadStream {
        stat: SpaceFileStat,
    }

    impl SpaceFileReadStream for FailingReadStream {
        fn stat_handle(&self) -> Result<SpaceFileStat, SpaceFileSourceError> {
            Ok(self.stat)
        }

        fn read_chunk(&mut self, _max_bytes: usize) -> Result<Vec<u8>, SpaceFileSourceError> {
            Err(SpaceFileSourceError::IoError("simulated_read_error".into()))
        }
    }

    struct FailingReadSource {
        stat: SpaceFileStat,
    }

    impl SpaceLocalFileSource for FailingReadSource {
        fn volume_mount_exists(&self, _local_path: &str) -> bool {
            true
        }

        fn stat(&self, _path: &str) -> Result<SpaceFileStat, SpaceFileSourceError> {
            Ok(self.stat)
        }

        fn open_for_reading(
            &self,
            _path: &str,
        ) -> Result<Box<dyn SpaceFileReadStream>, SpaceFileSourceError> {
            Ok(Box::new(FailingReadStream { stat: self.stat }))
        }
    }

    #[test]
    fn read_error_during_sha256_fails_closed() {
        let stat = SpaceFileStat {
            is_regular_file: true,
            size_bytes: 128,
            modified_at_ms: 1_000,
            identity: Some(SpaceFileIdentity {
                device_id: 1,
                inode: 42,
            }),
        };
        let binding = SpaceLocalFileBinding {
            item_id: "itm-1".into(),
            space_id: "sp-1".into(),
            local_path: "/tmp/file.bin".into(),
            volume_identifier: "vol-1".into(),
            volume_name: "Vol".into(),
            expected_size_bytes: 128,
            expected_modified_at_ms: 1_000,
            verified_content_version: "v1".into(),
            verified_sha256_hex: Some("a".repeat(64)),
            bookmark_b64: None,
            readable: true,
            last_checked_at_ms: 1_000,
        };
        let src = FailingReadSource { stat };
        let detail = inspect_binding_with_source(
            &binding,
            Some("sp-1"),
            Some("itm-1"),
            Some("v1"),
            Some(128),
            None,
            Some("vol-1"),
            &src,
        );
        assert_eq!(detail.health, SharedSpaceBindingHealth::AccessDenied);
        assert_ne!(detail.health, SharedSpaceBindingHealth::Available);
    }

    #[test]
    fn binding_fingerprint_is_deterministic_and_excludes_raw_path() {
        let b = SpaceLocalFileBinding {
            item_id: "itm-1".into(),
            space_id: "sp-1".into(),
            local_path: "/secret/owner/path/movie.mov".into(),
            volume_identifier: "vol-uuid-99".into(),
            volume_name: "PrivateSSD".into(),
            expected_size_bytes: 10,
            expected_modified_at_ms: 20,
            verified_content_version: "v1".into(),
            verified_sha256_hex: Some("AB".repeat(32)),
            bookmark_b64: Some("bookmark-secret".into()),
            readable: true,
            last_checked_at_ms: 30,
        };
        let fp = binding_fingerprint(&b);
        assert_eq!(fp.len(), 64);
        assert!(!fp.contains("secret"));
        assert!(!fp.contains("PrivateSSD"));
        assert_eq!(fp, binding_fingerprint(&b));
    }

    #[test]
    fn tracker_disconnect_clears_only_target_owner() {
        let tracker = SpaceFileAvailabilityTracker::new(true);
        assert!(tracker.mark_owner_connected("owner-a", "c-a1", 1, 100));
        assert!(tracker.mark_owner_connected("owner-b", "c-b1", 1, 100));
        assert!(tracker.mark_owner_disconnected("owner-a", Some("c-a1")));
        assert!(tracker.active_owner_session("owner-a").is_none());
        assert!(tracker.active_owner_session("owner-b").is_some());
        assert!(!tracker.mark_owner_connected("owner-a", "c-a1", 1, 101));
        assert!(tracker.mark_owner_connected("owner-a", "c-a2", 1, 102));
        let ran = Arc::new(AtomicBool::new(false));
        ran.store(true, Ordering::SeqCst);
        assert!(ran.load(Ordering::SeqCst));
    }
}
