//! Native policy for the host signaling adapter. Only public identity data crosses IPC.
use super::{
    verify_signature, MembershipStatus, SharedSpaceAccessAction, SharedSpaceAccessController,
    SharedSpaceAccessError as Error, SharedSpaceInviteLink, SharedSpaceStore, SpaceDeviceIdentity,
    SpaceRole,
};
use serde::{Deserialize, Serialize};

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct HostDescriptor {
    pub space_id: String,
    pub organizer_device_id: String,
    pub organizer_public_key_b64: String,
    pub expires_at_ms: Option<i64>,
    pub manual_approval: bool,
    pub invite_url: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct VerifiedJoin {
    pub invite_id: String,
    pub request_id: String,
    pub peer_id: String,
    pub public_key_b64: String,
    pub display_name: String,
    pub membership: Option<String>,
    pub signature: Option<String>,
}

pub fn describe(
    store: &SharedSpaceStore,
    identity: &SpaceDeviceIdentity,
    link: &SharedSpaceInviteLink,
    now: i64,
) -> Result<HostDescriptor, Error> {
    let access = SharedSpaceAccessController::new(store);
    if !access.can_perform(
        SharedSpaceAccessAction::ManageInvites,
        &identity.device_id,
        None,
        &link.space_id,
        now,
    )? {
        return Err(Error::UnauthorizedRole);
    }
    let doc = store
        .load_space_document(&link.space_id)?
        .ok_or(Error::SpaceNotFound)?;
    let key = identity.public_key_b64();
    if doc.space.organizer_device_id != identity.device_id
        || !doc.members.iter().any(|m| {
            m.device_id == identity.device_id
                && m.public_key_b64 == key
                && m.role == SpaceRole::Organizer
        })
    {
        return Err(Error::UnauthorizedRole);
    }
    if !doc.invites.iter().any(|i| {
        i.invite_id == link.invite_id && !i.revoked && i.expires_at_ms.is_none_or(|t| now < t)
    }) {
        return Err(Error::InviteRevoked);
    }
    Ok(HostDescriptor {
        space_id: link.space_id.clone(),
        organizer_device_id: identity.device_id.clone(),
        organizer_public_key_b64: key,
        expires_at_ms: doc.space.expires_at_ms,
        manual_approval: doc.space.manual_approval,
        invite_url: link.shareable_url().to_string(),
    })
}

/// Called only after WebCrypto authenticated the PIN, or with a signed resume request.
pub fn admit(
    store: &SharedSpaceStore,
    identity: &SpaceDeviceIdentity,
    link: &SharedSpaceInviteLink,
    join: &VerifiedJoin,
    manual_decision: bool,
    now: i64,
) -> Result<SpaceRole, Error> {
    let host = describe(store, identity, link, now)?;
    let access = SharedSpaceAccessController::new(store);
    let id = &join.peer_id;
    if id == &identity.device_id {
        return Err(Error::UnauthorizedRole);
    }
    if let Some(purpose) = join.membership.as_deref() {
        if !matches!(purpose, "enroll" | "resume") {
            return Err(Error::UnauthorizedRole);
        }
        let message = format!(
            "dd-space-device-v1:{purpose}:{}:{}:{}:{id}:{}",
            link.space_id, join.invite_id, join.request_id, join.public_key_b64
        );
        verify_signature(
            message.as_bytes(),
            join.signature.as_deref().ok_or(Error::UnauthorizedRole)?,
            &join.public_key_b64,
        )
        .map_err(|_| Error::UnauthorizedRole)?;
        if purpose == "resume" {
            let doc = store
                .load_space_document(&link.space_id)?
                .ok_or(Error::SpaceNotFound)?;
            return doc
                .members
                .iter()
                .find(|m| {
                    join.invite_id == "resume"
                        && &m.device_id == id
                        && m.public_key_b64 == join.public_key_b64
                        && m.status == MembershipStatus::Approved
                        && m.access_generation == doc.space.access_generation
                        && !m.is_temporary_guest
                        && m.role != SpaceRole::Organizer
                })
                .map(|m| m.role)
                .ok_or(Error::NotAdmitted);
        }
    }
    if join.invite_id != link.invite_id || (host.manual_approval && !manual_decision) {
        return Err(Error::UnauthorizedRole);
    }
    access.submit_join_request(
        &link.space_id,
        &link.invite_id,
        Some(&link.invite_secret_hash_hex()),
        id,
        &join.public_key_b64,
        &join.display_name,
        None,
        join.membership.is_none(),
        now,
    )?;
    Ok(access
        .admit_pending_member(
            &link.space_id,
            &identity.device_id,
            id,
            SpaceRole::Member,
            now,
        )?
        .role)
}
