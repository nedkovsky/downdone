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

/// Check current membership and pinned key on every request, including continuation pages.
/// Serialize only the guest projection. Never forward raw documents, bindings or grants.
#[allow(clippy::too_many_arguments)]
pub fn catalog_page(
    store: &SharedSpaceStore,
    identity: &SpaceDeviceIdentity,
    space_id: &str,
    peer_id: &str,
    peer_key: &str,
    revision: Option<&str>,
    offset: usize,
    max_bytes: usize,
    now: i64,
) -> Result<String, Error> {
    use super::limits::SPACE_LIMITS;
    use serde_json::json;
    let doc =
        SharedSpaceAccessController::new(store).authorized_document(space_id, peer_id, now)?;
    check_channel(&doc, identity, space_id, peer_id, peer_key)?;
    let current = doc.space.catalog_revision.to_string();
    let start = if revision == Some(current.as_str()) {
        offset
    } else {
        0
    };
    if start > doc.items.len() || doc.items.len() > SPACE_LIMITS.max_items_per_space {
        return Err(Error::Store("Invalid catalog cursor".into()));
    }
    let limit = max_bytes.min(65536).min(SPACE_LIMITS.max_message_bytes);
    let mut frame = json!({
        "type": "SPACE_CATALOG_SNAPSHOT",
        "space": {"title": doc.space.title, "preferred_view": doc.space.preferred_view},
        "items": [], "revision": current, "offset": start, "next": doc.items.len()
    });
    let mut used = frame.to_string().len();
    let mut rows = Vec::new();
    let mut cursor = start;
    while cursor < doc.items.len() && rows.len() < SPACE_LIMITS.snapshot_page_size {
        let item = &doc.items[cursor];
        if item.deleted {
            cursor += 1;
            continue;
        }
        if item.space_id != space_id {
            return Err(Error::Store("Cross-space item".into()));
        }
        let mut row = json!({
            "item_id": item.item_id, "kind": item.kind, "author_device_id": item.author_device_id,
            "title": item.title, "item_revision": item.revision.to_string(),
            "access_generation": doc.space.access_generation.to_string()
        });
        if let Some(zone) = &item.zone_id {
            row["zone_id"] = json!(zone);
        }
        if let Some(owner) = doc
            .members
            .iter()
            .find(|m| m.device_id == item.author_device_id)
        {
            row["owner_display_name"] = json!(owner.display_name);
        }
        if let Some(note) = &item.note_text {
            row["note_text"] = json!(note);
        }
        if let Some(url) = &item.link_url {
            row["link_url"] = json!(url);
        }
        if let Some(file) = &item.file {
            row["file_size_bytes"] = json!(file.size_bytes);
            row["availability"] = json!("offline");
        }
        if let Some(pos) = doc.world_position(item) {
            row["board_x"] = json!(pos.x);
            row["board_y"] = json!(pos.y);
            row["board_width"] = json!(pos.width);
            row["board_height"] = json!(pos.height);
            row["board_z_index"] = json!(pos.z_index);
        }
        used += row.to_string().len() + usize::from(!rows.is_empty());
        if used > limit {
            if rows.is_empty() {
                return Err(Error::Store("Catalog item too large".into()));
            }
            break;
        }
        rows.push(row);
        cursor += 1;
    }
    frame["items"] = serde_json::Value::Array(rows);
    if cursor < doc.items.len() {
        frame["next"] = json!(cursor);
    } else if let Some(fields) = frame.as_object_mut() {
        fields.remove("next");
    }
    let page = frame.to_string();
    if page.len() > limit {
        return Err(Error::Store("Catalog frame too large".into()));
    }
    Ok(page)
}

pub(super) fn check_channel(
    doc: &super::SharedSpaceDocument,
    identity: &SpaceDeviceIdentity,
    space_id: &str,
    peer_id: &str,
    peer_key: &str,
) -> Result<(), Error> {
    if doc.space.space_id != space_id
        || doc.space.organizer_device_id != identity.device_id
        || peer_id == identity.device_id
        || !doc.members.iter().any(|m| {
            m.device_id == identity.device_id
                && m.public_key_b64 == identity.public_key_b64()
                && m.role == SpaceRole::Organizer
                && m.status == MembershipStatus::Approved
                && m.access_generation == doc.space.access_generation
        })
        || !doc.members.iter().any(|m| {
            m.device_id == peer_id
                && m.public_key_b64 == peer_key
                && m.role != SpaceRole::Organizer
                && m.status == MembershipStatus::Approved
                && m.access_generation == doc.space.access_generation
        })
    {
        return Err(Error::UnauthorizedRole);
    }
    Ok(())
}

/// Decode from the original JSON string so signed UInt64 values are never rounded by JS.
pub fn guest_move(
    store: &SharedSpaceStore,
    identity: &SpaceDeviceIdentity,
    space_id: &str,
    peer_id: &str,
    peer_key: &str,
    operation_json: &str,
    now: i64,
) -> Result<String, Error> {
    use super::sync::{SharedSpaceOpOutcome, SharedSpaceSyncEngine};
    use serde_json::json;
    if operation_json.len() > 4096 {
        return Err(Error::UnauthorizedRole);
    }
    let op: super::SpaceOperation =
        serde_json::from_str(operation_json).map_err(|_| Error::UnauthorizedRole)?;
    super::models::validate_identifier(&op.op_id, "op_id", 128)?;
    let access = SharedSpaceAccessController::new(store);
    let sync = SharedSpaceSyncEngine::new(store, &access);
    let result = sync.apply_channel_move(space_id, identity, peer_id, peer_key, &op, now);
    let mut reply = json!({"type":"SPACE_MOVE_RESULT","id":op.op_id});
    reply["status"] = match result {
        Ok(SharedSpaceOpOutcome::Applied {
            catalog_revision, ..
        }) => {
            reply["revision"] = json!(catalog_revision.to_string());
            json!("applied")
        }
        Ok(SharedSpaceOpOutcome::Duplicate { .. }) => json!("duplicate"),
        Ok(SharedSpaceOpOutcome::PositionConflict { .. }) => json!("conflict"),
        _ => json!("denied"),
    };
    Ok(reply.to_string())
}
