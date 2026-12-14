use super::crypto::SpaceDeviceIdentity;
use super::invite::{SharedSpaceInviteLink, SharedSpaceLinkError};
use super::limits::{SharedSpaceLimits, SPACE_LIMITS};
use super::models::{
    validate_board_lifetime, validate_device_name, validate_identifier, validate_title,
    MembershipStatus, SharedSpace, SharedSpaceValidationError, SpaceClosedTombstone,
    SpaceDeviceMember, SpaceInviteRecord, SpaceMode, SpaceRole, SpaceSnapshotPage, SpaceState,
    SpaceViewMode,
};
use super::store::{SharedSpaceDocument, SharedSpaceStore, SharedSpaceStoreError};
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use base64::Engine as _;
use rand_core::{OsRng, RngCore};
use std::collections::HashMap;
use std::sync::Mutex;

#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum SharedSpaceAccessError {
    #[error("space not found")]
    SpaceNotFound,
    #[error("space expired")]
    SpaceExpired,
    #[error("space closed")]
    SpaceClosed,
    #[error("invite not found")]
    InviteNotFound,
    #[error("invite revoked")]
    InviteRevoked,
    #[error("invite expired")]
    InviteExpired,
    #[error("invalid invite secret")]
    InvalidInviteSecret,
    #[error("participant limit reached")]
    ParticipantLimitReached,
    #[error("unauthorized role")]
    UnauthorizedRole,
    #[error("peer not admitted")]
    NotAdmitted,
    #[error("stale access generation")]
    StaleAccessGeneration,
    #[error("cannot assign organizer role")]
    CannotAssignOrganizerRole,
    #[error("member not found")]
    MemberNotFound,
    #[error("validation failed: {0}")]
    Validation(#[from] SharedSpaceValidationError),
    #[error("link error: {0}")]
    Link(#[from] SharedSpaceLinkError),
    #[error("store error: {0}")]
    Store(String),
}

impl From<SharedSpaceStoreError> for SharedSpaceAccessError {
    fn from(value: SharedSpaceStoreError) -> Self {
        Self::Store(value.to_string())
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SharedSpaceAccessAction {
    ReadCatalog,
    DownloadFile,
    AddOwnItem,
    EditOwnItem,
    UnpublishOwnItem,
    UnpublishOtherItem,
    ReplaceOtherOriginal,
    ManageInvites,
    ChangeRoles,
    RemoveMember,
    SaveSpace,
    CloseSpace,
}

pub struct CreatedSharedSpaceResult {
    pub document: SharedSpaceDocument,
    pub invite_link: SharedSpaceInviteLink,
}

pub struct SharedSpaceAccessController<'a> {
    store: &'a SharedSpaceStore,
    limits: SharedSpaceLimits,
    lock: Mutex<()>,
    invite_secret_hashes: Mutex<HashMap<String, String>>,
}

impl<'a> SharedSpaceAccessController<'a> {
    pub fn new(store: &'a SharedSpaceStore) -> Self {
        Self {
            store,
            limits: SPACE_LIMITS,
            lock: Mutex::new(()),
            invite_secret_hashes: Mutex::new(HashMap::new()),
        }
    }

    #[allow(clippy::too_many_arguments)]
    pub fn create_space(
        &self,
        title: &str,
        mode: SpaceMode,
        organizer_identity: &SpaceDeviceIdentity,
        organizer_display_name: &str,
        device_label: Option<&str>,
        lifetime_seconds: Option<i64>,
        origin_url: Option<&str>,
        now_ms: i64,
    ) -> Result<CreatedSharedSpaceResult, SharedSpaceAccessError> {
        let _guard = self.lock.lock().expect("access controller lock");

        let clean_title = validate_title(title, &self.limits)?;
        let clean_name = validate_device_name(organizer_display_name, &self.limits)?;

        let expires_at_ms = match mode {
            SpaceMode::Folder => None,
            SpaceMode::Board => {
                let ttl = lifetime_seconds.unwrap_or(self.limits.default_board_lifetime_seconds);
                validate_board_lifetime(ttl, &self.limits)?;
                Some(now_ms + ttl * 1000)
            }
        };

        let space_id = format!("sp-{}", random_b64url(12));
        let invite_id = format!("inv-{}", random_b64url(9));
        let invite_link = SharedSpaceInviteLink::generate(&space_id, &invite_id, origin_url, true)?;

        let space = SharedSpace {
            space_id: space_id.clone(),
            title: clean_title,
            organizer_device_id: organizer_identity.device_id.clone(),
            mode,
            preferred_view: if mode == SpaceMode::Board {
                SpaceViewMode::Board
            } else {
                SpaceViewMode::List
            },
            state: SpaceState::Active,
            created_at_ms: now_ms,
            expires_at_ms,
            catalog_revision: 1,
            access_generation: 1,
            last_synced_at_ms: Some(now_ms),
        };

        let org_member = SpaceDeviceMember {
            device_id: organizer_identity.device_id.clone(),
            public_key_b64: organizer_identity.public_key_b64(),
            display_name: clean_name,
            device_label: device_label.map(|s| s.to_string()),
            role: SpaceRole::Organizer,
            status: MembershipStatus::Approved,
            is_temporary_guest: false,
            joined_at_ms: now_ms,
            last_seen_at_ms: now_ms,
            access_generation: 1,
        };

        let invite_record = SpaceInviteRecord {
            invite_id: invite_id.clone(),
            space_id: space_id.clone(),
            default_role: SpaceRole::Viewer,
            created_at_ms: now_ms,
            expires_at_ms,
            revoked: false,
        };

        let doc = SharedSpaceDocument {
            space,
            members: vec![org_member],
            items: Vec::new(),
            op_log: Vec::new(),
            invites: vec![invite_record],
            compacted_through_sequence: None,
        };

        self.store.save_space_document(&doc)?;
        self.invite_secret_hashes
            .lock()
            .expect("secret map")
            .insert(
                invite_key(&space_id, &invite_id),
                invite_link.invite_secret_hash_hex(),
            );

        Ok(CreatedSharedSpaceResult {
            document: doc,
            invite_link,
        })
    }

    pub fn rotate_invite(
        &self,
        space_id: &str,
        actor_device_id: &str,
        origin_url: Option<&str>,
        now_ms: i64,
    ) -> Result<SharedSpaceInviteLink, SharedSpaceAccessError> {
        let _guard = self.lock.lock().expect("access controller lock");
        let mut doc = self.load_active_document_locked(space_id, now_ms)?;
        require_organizer(&doc, actor_device_id)?;

        {
            let mut hashes = self.invite_secret_hashes.lock().expect("secret map");
            for inv in &mut doc.invites {
                if !inv.revoked {
                    inv.revoked = true;
                    hashes.remove(&invite_key(space_id, &inv.invite_id));
                }
            }
        }

        let new_invite_id = format!("inv-{}", random_b64url(9));
        let new_link =
            SharedSpaceInviteLink::generate(space_id, &new_invite_id, origin_url, true)?;
        doc.invites.push(SpaceInviteRecord {
            invite_id: new_invite_id.clone(),
            space_id: space_id.to_string(),
            default_role: SpaceRole::Viewer,
            created_at_ms: now_ms,
            expires_at_ms: doc.space.expires_at_ms,
            revoked: false,
        });
        self.store.save_space_document(&doc)?;
        self.invite_secret_hashes
            .lock()
            .expect("secret map")
            .insert(
                invite_key(space_id, &new_invite_id),
                new_link.invite_secret_hash_hex(),
            );
        Ok(new_link)
    }

    pub fn revoke_invite(
        &self,
        space_id: &str,
        invite_id: &str,
        actor_device_id: &str,
        now_ms: i64,
    ) -> Result<(), SharedSpaceAccessError> {
        let _guard = self.lock.lock().expect("access controller lock");
        let mut doc = self.load_active_document_locked(space_id, now_ms)?;
        require_organizer(&doc, actor_device_id)?;
        let inv = doc
            .invites
            .iter_mut()
            .find(|i| i.invite_id == invite_id)
            .ok_or(SharedSpaceAccessError::InviteNotFound)?;
        inv.revoked = true;
        self.invite_secret_hashes
            .lock()
            .expect("secret map")
            .remove(&invite_key(space_id, invite_id));
        self.store.save_space_document(&doc)?;
        Ok(())
    }

    #[allow(clippy::too_many_arguments)]
    pub fn submit_join_request(
        &self,
        space_id: &str,
        invite_id: &str,
        provided_secret_hash_hex: Option<&str>,
        device_id: &str,
        public_key_b64: &str,
        display_name: &str,
        device_label: Option<&str>,
        is_temporary_guest: bool,
        now_ms: i64,
    ) -> Result<SpaceDeviceMember, SharedSpaceAccessError> {
        let _guard = self.lock.lock().expect("access controller lock");
        let mut doc = self.load_active_document_locked(space_id, now_ms)?;
        validate_identifier(device_id, "device_id", 128)?;
        let clean_name = validate_device_name(display_name, &self.limits)?;

        let invite = doc
            .invites
            .iter()
            .find(|i| i.invite_id == invite_id)
            .ok_or(SharedSpaceAccessError::InviteNotFound)?;
        if invite.revoked {
            return Err(SharedSpaceAccessError::InviteRevoked);
        }
        if let Some(inv_exp) = invite.expires_at_ms {
            if now_ms >= inv_exp {
                return Err(SharedSpaceAccessError::InviteExpired);
            }
        }
        if let Some(expected_hash) = self
            .invite_secret_hashes
            .lock()
            .expect("secret map")
            .get(&invite_key(space_id, invite_id))
            .cloned()
        {
            let provided = provided_secret_hash_hex.ok_or(SharedSpaceAccessError::InvalidInviteSecret)?;
            if !constant_time_eq_hex(&expected_hash, provided) {
                return Err(SharedSpaceAccessError::InvalidInviteSecret);
            }
        }

        let active_count = doc
            .members
            .iter()
            .filter(|m| {
                m.status == MembershipStatus::Approved || m.status == MembershipStatus::Pending
            })
            .count();
        if !doc.members.iter().any(|m| m.device_id == device_id)
            && active_count >= self.limits.max_participants
        {
            return Err(SharedSpaceAccessError::ParticipantLimitReached);
        }

        let member = SpaceDeviceMember {
            device_id: device_id.to_string(),
            public_key_b64: public_key_b64.to_string(),
            display_name: clean_name,
            device_label: device_label.map(|s| s.to_string()),
            role: SpaceRole::Viewer,
            status: MembershipStatus::Pending,
            is_temporary_guest,
            joined_at_ms: now_ms,
            last_seen_at_ms: now_ms,
            access_generation: doc.space.access_generation,
        };
        if let Some(existing) = doc.members.iter_mut().find(|m| m.device_id == device_id) {
            *existing = member.clone();
        } else {
            doc.members.push(member.clone());
        }
        self.store.save_space_document(&doc)?;
        Ok(member)
    }

    pub fn admit_pending_member(
        &self,
        space_id: &str,
        actor_device_id: &str,
        target_device_id: &str,
        assigned_role: SpaceRole,
        now_ms: i64,
    ) -> Result<SpaceDeviceMember, SharedSpaceAccessError> {
        let _guard = self.lock.lock().expect("access controller lock");
        if assigned_role == SpaceRole::Organizer {
            return Err(SharedSpaceAccessError::CannotAssignOrganizerRole);
        }
        let mut doc = self.load_active_document_locked(space_id, now_ms)?;
        require_organizer(&doc, actor_device_id)?;
        let gen = doc.space.access_generation;
        let idx = doc
            .members
            .iter()
            .position(|m| m.device_id == target_device_id)
            .ok_or(SharedSpaceAccessError::MemberNotFound)?;
        doc.members[idx].status = MembershipStatus::Approved;
        doc.members[idx].role = assigned_role;
        doc.members[idx].last_seen_at_ms = now_ms;
        doc.members[idx].access_generation = gen;
        let admitted = doc.members[idx].clone();
        self.store.save_space_document(&doc)?;
        Ok(admitted)
    }

    pub fn deny_or_revoke_member(
        &self,
        space_id: &str,
        actor_device_id: &str,
        target_device_id: &str,
        now_ms: i64,
    ) -> Result<(), SharedSpaceAccessError> {
        let _guard = self.lock.lock().expect("access controller lock");
        let mut doc = self.load_active_document_locked(space_id, now_ms)?;
        require_organizer(&doc, actor_device_id)?;
        if target_device_id == doc.space.organizer_device_id {
            return Err(SharedSpaceAccessError::UnauthorizedRole);
        }
        let member = doc
            .members
            .iter_mut()
            .find(|m| m.device_id == target_device_id)
            .ok_or(SharedSpaceAccessError::MemberNotFound)?;
        member.status = MembershipStatus::Revoked;
        member.last_seen_at_ms = now_ms;
        self.store.save_space_document(&doc)?;
        Ok(())
    }

    pub fn change_member_role(
        &self,
        space_id: &str,
        actor_device_id: &str,
        target_device_id: &str,
        new_role: SpaceRole,
        now_ms: i64,
    ) -> Result<SpaceDeviceMember, SharedSpaceAccessError> {
        let _guard = self.lock.lock().expect("access controller lock");
        if new_role == SpaceRole::Organizer {
            return Err(SharedSpaceAccessError::CannotAssignOrganizerRole);
        }
        let mut doc = self.load_active_document_locked(space_id, now_ms)?;
        require_organizer(&doc, actor_device_id)?;
        if target_device_id == doc.space.organizer_device_id {
            return Err(SharedSpaceAccessError::UnauthorizedRole);
        }
        let member = doc
            .members
            .iter_mut()
            .find(|m| m.device_id == target_device_id)
            .ok_or(SharedSpaceAccessError::MemberNotFound)?;
        member.role = new_role;
        member.last_seen_at_ms = now_ms;
        let updated = member.clone();
        self.store.save_space_document(&doc)?;
        Ok(updated)
    }

    pub fn leave_space(
        &self,
        space_id: &str,
        actor_device_id: &str,
        now_ms: i64,
    ) -> Result<(), SharedSpaceAccessError> {
        let _guard = self.lock.lock().expect("access controller lock");
        let mut doc = self.load_active_document_locked(space_id, now_ms)?;
        if actor_device_id == doc.space.organizer_device_id {
            return Err(SharedSpaceAccessError::UnauthorizedRole);
        }
        let member = doc
            .members
            .iter_mut()
            .find(|m| m.device_id == actor_device_id)
            .ok_or(SharedSpaceAccessError::MemberNotFound)?;
        member.status = MembershipStatus::Left;
        member.last_seen_at_ms = now_ms;
        self.store.save_space_document(&doc)?;
        self.store.save_local_bindings(space_id, &[])?;
        Ok(())
    }

    pub fn save_space(
        &self,
        space_id: &str,
        actor_device_id: &str,
        keep_device_ids: &[String],
        now_ms: i64,
    ) -> Result<SharedSpaceDocument, SharedSpaceAccessError> {
        let _guard = self.lock.lock().expect("access controller lock");
        let mut doc = self.load_active_document_locked(space_id, now_ms)?;
        require_organizer(&doc, actor_device_id)?;

        let next_gen = doc.space.access_generation + 1;
        doc.space.mode = SpaceMode::Folder;
        doc.space.expires_at_ms = None;
        doc.space.access_generation = next_gen;

        {
            let mut secrets = self.invite_secret_hashes.lock().expect("secret map");
            for inv in &mut doc.invites {
                inv.revoked = true;
                secrets.remove(&invite_key(space_id, &inv.invite_id));
            }
        }

        let org_id = doc.space.organizer_device_id.clone();
        for member in &mut doc.members {
            if member.device_id == org_id {
                member.access_generation = next_gen;
                member.last_seen_at_ms = now_ms;
            } else if member.status == MembershipStatus::Approved
                && (!member.is_temporary_guest || keep_device_ids.contains(&member.device_id))
            {
                member.access_generation = next_gen;
                member.last_seen_at_ms = now_ms;
            } else if matches!(
                member.status,
                MembershipStatus::Approved | MembershipStatus::Pending
            ) {
                member.status = MembershipStatus::Revoked;
                member.last_seen_at_ms = now_ms;
            }
        }

        self.store.save_space_document(&doc)?;
        Ok(doc)
    }

    pub fn close_space_for_all(
        &self,
        space_id: &str,
        actor_device_id: &str,
        reason: Option<String>,
        now_ms: i64,
    ) -> Result<SpaceClosedTombstone, SharedSpaceAccessError> {
        let _guard = self.lock.lock().expect("access controller lock");
        let doc = self.load_active_document_locked(space_id, now_ms)?;
        require_organizer(&doc, actor_device_id)?;

        {
            let mut secrets = self.invite_secret_hashes.lock().expect("secret map");
            for inv in &doc.invites {
                secrets.remove(&invite_key(space_id, &inv.invite_id));
            }
        }

        let tombstone = SpaceClosedTombstone {
            space_id: space_id.to_string(),
            closed_at_ms: now_ms,
            access_generation: doc.space.access_generation + 1,
            reason: reason.unwrap_or_else(|| "Organizer closed space".to_string()),
        };
        self.store.record_tombstone(&tombstone)?;
        self.store.delete_space_document(space_id)?;
        Ok(tombstone)
    }

    pub fn evaluate_expiration(
        &self,
        space_id: &str,
        now_ms: i64,
    ) -> Result<SpaceState, SharedSpaceAccessError> {
        let _guard = self.lock.lock().expect("access controller lock");
        if self.store.is_closed_space(space_id)? {
            return Ok(SpaceState::Closed);
        }
        let mut doc = self
            .store
            .load_space_document(space_id)?
            .ok_or(SharedSpaceAccessError::SpaceNotFound)?;
        match doc.space.state {
            SpaceState::Closed => Ok(SpaceState::Closed),
            SpaceState::Expired => Ok(SpaceState::Expired),
            SpaceState::Active => {
                if let Some(exp) = doc.space.expires_at_ms {
                    if now_ms >= exp {
                        doc.space.state = SpaceState::Expired;
                        self.store.save_space_document(&doc)?;
                        return Ok(SpaceState::Expired);
                    }
                }
                Ok(SpaceState::Active)
            }
        }
    }

    pub fn can_perform(
        &self,
        action: SharedSpaceAccessAction,
        actor_device_id: &str,
        target_item_author_id: Option<&str>,
        space_id: &str,
        now_ms: i64,
    ) -> Result<bool, SharedSpaceAccessError> {
        let _guard = self.lock.lock().expect("access controller lock");
        let doc = self.load_active_document_locked(space_id, now_ms)?;
        let Some(member) = doc.members.iter().find(|m| m.device_id == actor_device_id) else {
            return Ok(false);
        };
        if member.status != MembershipStatus::Approved
            || member.access_generation != doc.space.access_generation
        {
            return Ok(false);
        }

        Ok(match action {
            SharedSpaceAccessAction::ReadCatalog | SharedSpaceAccessAction::DownloadFile => true,
            SharedSpaceAccessAction::AddOwnItem => {
                matches!(member.role, SpaceRole::Organizer | SpaceRole::Member)
            }
            SharedSpaceAccessAction::EditOwnItem | SharedSpaceAccessAction::UnpublishOwnItem => {
                matches!(member.role, SpaceRole::Organizer | SpaceRole::Member)
                    && target_item_author_id == Some(actor_device_id)
            }
            SharedSpaceAccessAction::UnpublishOtherItem
            | SharedSpaceAccessAction::ManageInvites
            | SharedSpaceAccessAction::ChangeRoles
            | SharedSpaceAccessAction::RemoveMember
            | SharedSpaceAccessAction::SaveSpace
            | SharedSpaceAccessAction::CloseSpace => member.role == SpaceRole::Organizer,
            SharedSpaceAccessAction::ReplaceOtherOriginal => {
                member.role != SpaceRole::Viewer && target_item_author_id == Some(actor_device_id)
            }
        })
    }

    pub fn authorized_snapshot(
        &self,
        space_id: &str,
        requester_device_id: &str,
        page_index: usize,
        now_ms: i64,
    ) -> Result<SpaceSnapshotPage, SharedSpaceAccessError> {
        let _guard = self.lock.lock().expect("access controller lock");
        let doc = self.load_active_document_locked(space_id, now_ms)?;
        let member = doc
            .members
            .iter()
            .find(|m| m.device_id == requester_device_id)
            .filter(|m| m.status == MembershipStatus::Approved)
            .ok_or(SharedSpaceAccessError::NotAdmitted)?;
        if member.access_generation != doc.space.access_generation {
            return Err(SharedSpaceAccessError::StaleAccessGeneration);
        }

        let page_size = self.limits.snapshot_page_size.max(1);
        let total_pages = doc.items.len().div_ceil(page_size).max(1);
        let safe_page = page_index.min(total_pages - 1);
        let start = safe_page * page_size;
        let end = (start + page_size).min(doc.items.len());
        let slice = if start < end {
            doc.items[start..end].to_vec()
        } else {
            Vec::new()
        };

        Ok(SpaceSnapshotPage {
            protocol_version: self.limits.protocol_version,
            space: doc.space,
            members: doc.members,
            page_index: safe_page,
            total_pages,
            items: slice,
        })
    }

    fn load_active_document_locked(
        &self,
        space_id: &str,
        now_ms: i64,
    ) -> Result<SharedSpaceDocument, SharedSpaceAccessError> {
        if self.store.is_closed_space(space_id)? {
            return Err(SharedSpaceAccessError::SpaceClosed);
        }
        let mut doc = self
            .store
            .load_space_document(space_id)?
            .ok_or(SharedSpaceAccessError::SpaceNotFound)?;
        match doc.space.state {
            SpaceState::Closed => return Err(SharedSpaceAccessError::SpaceClosed),
            SpaceState::Expired => return Err(SharedSpaceAccessError::SpaceExpired),
            SpaceState::Active => {
                if let Some(exp) = doc.space.expires_at_ms {
                    if now_ms >= exp {
                        doc.space.state = SpaceState::Expired;
                        self.store.save_space_document(&doc)?;
                        return Err(SharedSpaceAccessError::SpaceExpired);
                    }
                }
            }
        }
        Ok(doc)
    }
}

fn require_organizer(
    doc: &SharedSpaceDocument,
    actor_device_id: &str,
) -> Result<(), SharedSpaceAccessError> {
    if actor_device_id != doc.space.organizer_device_id {
        return Err(SharedSpaceAccessError::UnauthorizedRole);
    }
    let actor = doc
        .members
        .iter()
        .find(|m| m.device_id == actor_device_id)
        .ok_or(SharedSpaceAccessError::UnauthorizedRole)?;
    if actor.status != MembershipStatus::Approved || actor.role != SpaceRole::Organizer {
        return Err(SharedSpaceAccessError::UnauthorizedRole);
    }
    Ok(())
}

fn invite_key(space_id: &str, invite_id: &str) -> String {
    format!("{space_id}:{invite_id}")
}

fn random_b64url(byte_len: usize) -> String {
    let mut buf = vec![0u8; byte_len];
    OsRng.fill_bytes(&mut buf);
    URL_SAFE_NO_PAD.encode(buf)
}

fn constant_time_eq_hex(a: &str, b: &str) -> bool {
    let a_bytes = a.to_ascii_lowercase().into_bytes();
    let b_bytes = b.to_ascii_lowercase().into_bytes();
    if a_bytes.len() != b_bytes.len() {
        return false;
    }
    let mut diff = 0u8;
    for (x, y) in a_bytes.iter().zip(b_bytes.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}
