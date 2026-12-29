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
    catalog_page_for_request(
        store,
        identity,
        space_id,
        peer_id,
        peer_key,
        CatalogRequest {
            catalog_version: None,
            access_generation: None,
            revision,
            offset,
        },
        max_bytes,
        now,
    )
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct HostCatalogCursor {
    pub catalog_revision: u64,
    pub access_generation: u64,
    pub op_sequence: u64,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HostCatalogChange {
    pub frame: String,
    pub next_cursor: Option<HostCatalogCursor>,
}

pub struct CatalogRequest<'a> {
    pub catalog_version: Option<u8>,
    pub access_generation: Option<&'a str>,
    pub revision: Option<&'a str>,
    pub offset: usize,
}

/// Version 2 counts zones first, then item slots (including tombstones). Version 1
/// keeps its item-only cursor, even when reading a document that contains zones.
#[allow(clippy::too_many_arguments)]
pub fn catalog_page_for_request(
    store: &SharedSpaceStore,
    identity: &SpaceDeviceIdentity,
    space_id: &str,
    peer_id: &str,
    peer_key: &str,
    request: CatalogRequest<'_>,
    max_bytes: usize,
    now: i64,
) -> Result<String, Error> {
    catalog_page_for_request_with_cursor(
        store, identity, space_id, peer_id, peer_key, request, max_bytes, now,
    )
    .map(|(page, _)| page)
}

#[allow(clippy::too_many_arguments)]
pub fn catalog_page_for_request_with_cursor(
    store: &SharedSpaceStore,
    identity: &SpaceDeviceIdentity,
    space_id: &str,
    peer_id: &str,
    peer_key: &str,
    request: CatalogRequest<'_>,
    max_bytes: usize,
    now: i64,
) -> Result<(String, Option<HostCatalogCursor>), Error> {
    use super::limits::SPACE_LIMITS;
    use serde_json::json;
    let doc =
        SharedSpaceAccessController::new(store).authorized_document(space_id, peer_id, now)?;
    check_channel(&doc, identity, space_id, peer_id, peer_key)?;
    let current = doc.space.catalog_revision.to_string();
    let generation = doc.space.access_generation.to_string();
    let v2 = request.catalog_version == Some(2);
    if v2
        && (request.revision.is_some() != request.access_generation.is_some()
            || (request.offset > 0 && request.revision.is_none()))
    {
        return Err(Error::Store("Incomplete catalog cursor".into()));
    }
    let start = if request.revision == Some(current.as_str())
        && (!v2 || request.access_generation == Some(generation.as_str()))
    {
        request.offset
    } else {
        0
    };
    let zones = doc
        .canvas
        .as_ref()
        .filter(|_| v2)
        .map(|canvas| canvas.zones.as_slice())
        .unwrap_or_default();
    let total = zones.len() + doc.items.len();
    if start > total
        || (v2 && start > 0 && start == total)
        || doc.items.len() > SPACE_LIMITS.max_items_per_space
        || zones.len() > SPACE_LIMITS.max_items_per_space
    {
        return Err(Error::Store("Invalid catalog cursor".into()));
    }
    let limit = max_bytes.min(65536).min(SPACE_LIMITS.max_message_bytes);
    let mut frame = json!({
        "type": "SPACE_CATALOG_SNAPSHOT",
        "space": {"title": doc.space.title, "preferred_view": doc.space.preferred_view},
        "items": [], "revision": current, "offset": start
    });
    if v2 {
        frame["catalog_version"] = json!(2);
        frame["zone_commands_version"] = json!(1);
        frame["cursor_version"] = json!(1);
        frame["drag_version"] = json!(1);
        frame["zone_drag_version"] = json!(1);
        frame["file_status_version"] = json!(1);
        frame["transfer_control_version"] = json!(1);
        frame["direct_link_version"] = json!(1);
        frame["space_id"] = json!(space_id);
        frame["access_generation"] = json!(generation);
        frame["zones"] = json!([]);
    }
    let mut used = frame.to_string().len();
    let mut rows = Vec::new();
    let mut zone_rows = Vec::new();
    let mut cursor = start;
    while cursor < total && rows.len() + zone_rows.len() < SPACE_LIMITS.snapshot_page_size {
        let (row, dest) = if let Some(zone) = zones.get(cursor) {
            let pos = &zone.board_position;
            (
                json!({
                    "zone_id": zone.zone_id, "title": zone.title, "revision": zone.revision.to_string(),
                    "board_x": pos.x, "board_y": pos.y, "board_width": pos.width,
                    "board_height": pos.height, "board_z_index": pos.z_index
                }),
                &mut zone_rows,
            )
        } else {
            let item = &doc.items[cursor - zones.len()];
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
            (row, &mut rows)
        };
        // Include separators and the cursor in the UTF-8 budget. The next cursor
        // can skip tombstones, so reserve enough digits even across powers of ten.
        let candidate = used + row.to_string().len() + usize::from(!dest.is_empty());
        let next_bytes = if cursor + 1 < total {
            r#","next":"#.len() + total.to_string().len()
        } else {
            0
        };
        if candidate + next_bytes > limit {
            if rows.is_empty() && zone_rows.is_empty() {
                return Err(Error::Store("Catalog row too large".into()));
            }
            break;
        }
        used = candidate;
        dest.push(row);
        cursor += 1;
    }
    if v2 {
        frame["zones"] = serde_json::Value::Array(zone_rows);
    }
    frame["items"] = serde_json::Value::Array(rows);
    if cursor < total {
        frame["next"] = json!(cursor);
    }
    let page = frame.to_string();
    if page.len() > limit {
        return Err(Error::Store("Catalog frame too large".into()));
    }
    let completed_cursor = if v2 && cursor >= total {
        let op_sequence = doc
            .op_log
            .last()
            .and_then(|op| op.sequence)
            .or(doc.compacted_through_sequence)
            .unwrap_or(0);
        Some(HostCatalogCursor {
            catalog_revision: doc.space.catalog_revision,
            access_generation: doc.space.access_generation,
            op_sequence,
        })
    } else {
        None
    };
    Ok((page, completed_cursor))
}

/// Build a `SPACE_CATALOG_CHANGED` notification strictly from the confirmed persisted document.
/// Emits `zone_delta` v1 only when the peer's completed v2 cursor matches the single new
/// committed `move_zone` operation and the serialized frame fits within `min(max_bytes, 65536)`.
#[allow(clippy::too_many_arguments)]
pub fn catalog_change_for_request(
    store: &SharedSpaceStore,
    identity: &SpaceDeviceIdentity,
    space_id: &str,
    peer_id: &str,
    peer_key: &str,
    base_revision: u64,
    base_generation: u64,
    base_sequence: Option<u64>,
    max_bytes: usize,
    now: i64,
) -> Result<HostCatalogChange, Error> {
    use super::limits::SPACE_LIMITS;
    use super::models::SpaceOperationAction;
    use super::sync::SharedSpaceMoveZonePayload;
    use serde_json::json;

    let doc =
        SharedSpaceAccessController::new(store).authorized_document(space_id, peer_id, now)?;
    check_channel(&doc, identity, space_id, peer_id, peer_key)?;

    let limit = max_bytes.min(65_536).min(SPACE_LIMITS.max_message_bytes);
    let plain = || HostCatalogChange {
        frame: json!({
            "type": "SPACE_CATALOG_CHANGED",
            "revision": doc.space.catalog_revision.to_string(),
        })
        .to_string(),
        next_cursor: None,
    };

    let Some(base_seq) = base_sequence else {
        return Ok(plain());
    };
    if doc.space.access_generation != base_generation
        || base_revision.checked_add(1) != Some(doc.space.catalog_revision)
    {
        return Ok(plain());
    }
    let Some(op) = doc.op_log.last() else {
        return Ok(plain());
    };
    let Some(seq) = op.sequence else {
        return Ok(plain());
    };
    if base_seq.checked_add(1) != Some(seq)
        || op.action != SpaceOperationAction::MoveZone
        || op.target_item_id.is_some()
    {
        return Ok(plain());
    }
    let Ok(payload) = serde_json::from_str::<SharedSpaceMoveZonePayload>(&op.payload_json) else {
        return Ok(plain());
    };
    let Some(zone) = doc
        .canvas
        .as_ref()
        .and_then(|c| c.zones.iter().find(|z| z.zone_id == payload.zone_id))
    else {
        return Ok(plain());
    };
    let valid_frame = |p: &super::models::SpaceBoardPosition| {
        p.x.is_finite()
            && p.y.is_finite()
            && p.width.is_finite()
            && p.width > 0.0
            && p.height.is_finite()
            && p.height > 0.0
    };
    if payload.base_zone_revision == 0
        || payload.base_zone_revision.checked_add(1) != Some(zone.revision)
        || !valid_frame(&zone.board_position)
    {
        return Ok(plain());
    }

    let mut items = Vec::new();
    for item in doc
        .items
        .iter()
        .filter(|i| !i.deleted && i.zone_id.as_deref() == Some(payload.zone_id.as_str()))
    {
        let Some(pos) = doc.world_position(item) else {
            return Ok(plain());
        };
        if !valid_frame(&pos) {
            return Ok(plain());
        }
        items.push(json!({
            "item_id": item.item_id,
            "board_x": pos.x,
            "board_y": pos.y,
        }));
    }

    let frame = json!({
        "type": "SPACE_CATALOG_CHANGED",
        "base": base_revision.to_string(),
        "revision": doc.space.catalog_revision.to_string(),
        "zone_delta": {
            "version": 1,
            "kind": "move_zone",
            "access_generation": doc.space.access_generation.to_string(),
            "zone_id": zone.zone_id,
            "base_zone_revision": payload.base_zone_revision.to_string(),
            "zone_revision": zone.revision.to_string(),
            "board_x": zone.board_position.x,
            "board_y": zone.board_position.y,
            "items": items,
        }
    })
    .to_string();

    if frame.len() > limit {
        return Ok(plain());
    }
    Ok(HostCatalogChange {
        frame,
        next_cursor: Some(HostCatalogCursor {
            catalog_revision: doc.space.catalog_revision,
            access_generation: doc.space.access_generation,
            op_sequence: seq,
        }),
    })
}

/// Capture verified names and policy once when binding a cursor channel, never per sample.
pub fn cursor_participants(
    store: &SharedSpaceStore,
    identity: &SpaceDeviceIdentity,
    space_id: &str,
    peer_id: &str,
    peer_key: &str,
    now: i64,
) -> Result<serde_json::Value, Error> {
    let doc = SharedSpaceAccessController::new(store).authorized_document(space_id, peer_id, now)?;
    check_channel(&doc, identity, space_id, peer_id, peer_key)?;
    let member = |id: &str| doc.members.iter().find(|m| m.device_id == id).ok_or(Error::UnauthorizedRole);
    let peer = member(peer_id)?;
    let owner = member(&identity.device_id)?;
    Ok(serde_json::json!({
        "generation": doc.space.access_generation.to_string(),
        "expiresAtMs": doc.space.expires_at_ms,
        "name": peer.display_name, "role": peer.role,
        "ownerId": identity.device_id, "ownerName": owner.display_name
    }))
}

fn is_canonical_u64(raw: &str) -> bool {
    if raw == "0" {
        return true;
    }
    !raw.is_empty()
        && raw.as_bytes()[0].is_ascii_digit()
        && raw.as_bytes()[0] != b'0'
        && raw.bytes().all(|b| b.is_ascii_digit())
        && raw.parse::<u64>().is_ok()
}

fn valid_canvas_frame(p: &super::models::SpaceBoardPosition) -> bool {
    p.x.is_finite()
        && p.y.is_finite()
        && p.width.is_finite()
        && p.width > 0.0
        && p.height.is_finite()
        && p.height > 0.0
}

fn validate_drag_id(raw: &str, field: &str) -> Result<(), Error> {
    super::models::validate_identifier(raw, field, 128)?;
    if raw.trim().is_empty() {
        return Err(Error::UnauthorizedRole);
    }
    Ok(())
}

pub struct DragTargetQuery<'a> {
    pub target_kind: &'a str,
    pub target_id: &'a str,
    pub revision: &'a str,
    pub zone_id: Option<&'a str>,
    pub zone_revision: Option<&'a str>,
}

fn validate_drag_target_query(query: &DragTargetQuery<'_>) -> Result<(), Error> {
    validate_drag_id(query.target_id, "target_id")?;
    if !is_canonical_u64(query.revision) {
        return Err(Error::UnauthorizedRole);
    }
    match query.target_kind {
        "zone" => {
            if query.zone_id.is_some() || query.zone_revision.is_some() || query.revision == "0" {
                return Err(Error::UnauthorizedRole);
            }
        }
        "card" => {
            if query.zone_id.is_some() != query.zone_revision.is_some() {
                return Err(Error::UnauthorizedRole);
            }
            if let (Some(zid), Some(zrev)) = (query.zone_id, query.zone_revision) {
                validate_drag_id(zid, "zone_id")?;
                if !is_canonical_u64(zrev) || zrev == "0" {
                    return Err(Error::UnauthorizedRole);
                }
            }
        }
        _ => return Err(Error::UnauthorizedRole),
    }
    Ok(())
}

fn resolve_drag_target_version(
    doc: &SharedSpaceDocument,
    space_id: &str,
    query: &DragTargetQuery<'_>,
) -> Option<String> {
    match (query.target_kind, query.zone_id, query.zone_revision) {
        ("zone", None, None) => doc
            .canvas_zone(query.target_id)
            .filter(|z| {
                z.revision > 0
                    && z.revision.to_string() == query.revision
                    && valid_canvas_frame(&z.board_position)
            })
            .map(|z| z.revision.to_string()),
        ("card", None, None) => doc
            .items
            .iter()
            .find(|item| {
                item.item_id == query.target_id
                    && item.space_id == space_id
                    && !item.deleted
                    && item.zone_id.is_none()
                    && item.revision.to_string() == query.revision
                    && doc.world_position(item).is_some_and(|p| valid_canvas_frame(&p))
            })
            .map(|item| item.revision.to_string()),
        ("card", Some(zid), Some(zrev)) => {
            let item = doc.items.iter().find(|item| {
                item.item_id == query.target_id
                    && item.space_id == space_id
                    && !item.deleted
                    && item.zone_id.as_deref() == Some(zid)
                    && item.revision.to_string() == query.revision
                    && doc.world_position(item).is_some_and(|p| valid_canvas_frame(&p))
            });
            let zone = doc.canvas_zone(zid).filter(|z| {
                z.revision > 0
                    && z.revision.to_string() == zrev
                    && valid_canvas_frame(&z.board_position)
            });
            match (item, zone) {
                (Some(i), Some(z)) => Some(format!("{}:{}", i.revision, z.revision)),
                _ => None,
            }
        }
        _ => None,
    }
}

/// Read-only authorization and target resolution for initiating a drag lease
/// (free card, zone, or nested card). Never mutates the document or writes to disk.
pub fn resolve_drag_target(
    store: &SharedSpaceStore,
    identity: &SpaceDeviceIdentity,
    space_id: &str,
    peer_id: &str,
    peer_key: &str,
    query: DragTargetQuery<'_>,
    now: i64,
) -> Result<serde_json::Value, Error> {
    validate_drag_target_query(&query)?;
    let doc = SharedSpaceAccessController::new(store).authorized_document(space_id, peer_id, now)?;
    check_channel(&doc, identity, space_id, peer_id, peer_key)?;
    let is_member = doc
        .members
        .iter()
        .any(|m| m.device_id == peer_id && m.role == SpaceRole::Member);
    let resolved_version = if is_member {
        resolve_drag_target_version(&doc, space_id, &query)
    } else {
        None
    };
    Ok(serde_json::json!({
        "allowed": resolved_version.is_some(),
        "generation": doc.space.access_generation.to_string(),
        "expiresAtMs": doc.space.expires_at_ms,
        "targetKind": query.target_kind,
        "targetId": query.target_id,
        "zoneId": query.zone_id,
        "version": resolved_version.unwrap_or_default(),
    }))
}

/// Read-only target resolution and local organizer verification for starting an organizer drag.
/// Never mutates the document or silently upgrades stale revisions.
pub fn resolve_organizer_drag_target(
    store: &SharedSpaceStore,
    identity: &SpaceDeviceIdentity,
    space_id: &str,
    query: DragTargetQuery<'_>,
    now: i64,
) -> Result<serde_json::Value, Error> {
    validate_drag_target_query(&query)?;
    let doc =
        SharedSpaceAccessController::new(store).authorized_document(space_id, &identity.device_id, now)?;
    if doc.space.space_id != space_id || !is_local_organizer(&doc, identity) {
        return Err(Error::UnauthorizedRole);
    }
    let resolved_version = resolve_drag_target_version(&doc, space_id, &query);
    Ok(serde_json::json!({
        "allowed": resolved_version.is_some(),
        "organizerDeviceId": identity.device_id,
        "generation": doc.space.access_generation.to_string(),
        "expiresAtMs": doc.space.expires_at_ms,
        "targetKind": query.target_kind,
        "targetId": query.target_id,
        "zoneId": query.zone_id,
        "version": resolved_version.unwrap_or_default(),
    }))
}

pub struct OrganizerDragCommitRequest<'a> {
    pub target_kind: &'a str,
    pub target_id: &'a str,
    pub expected_version: &'a str,
    pub expected_generation: &'a str,
    pub zone_id: Option<&'a str>,
    pub x: f64,
    pub y: f64,
}

/// Commits a single signed local organizer drag finish (loose card, nested card, or zone)
/// using the exact version and generation captured when the drag began.
pub fn organizer_drag_commit(
    store: &SharedSpaceStore,
    identity: &SpaceDeviceIdentity,
    space_id: &str,
    request: OrganizerDragCommitRequest<'_>,
    now: i64,
) -> Result<String, Error> {
    use super::canvas::CanvasPoint;
    use super::sync::{
        SharedSpaceOpOutcome, SharedSpaceSyncEngine, SharedSpaceSyncError, SpaceZoneCommand,
        SpaceZoneCommandKind,
    };
    use serde_json::json;

    validate_drag_id(request.target_id, "target_id")?;
    if !is_canonical_u64(request.expected_generation) {
        return Err(Error::UnauthorizedRole);
    }
    let expected_gen = request
        .expected_generation
        .parse::<u64>()
        .map_err(|_| Error::UnauthorizedRole)?;
    if !request.x.is_finite()
        || !request.y.is_finite()
        || request.x.abs() > 1e7
        || request.y.abs() > 1e7
    {
        return Ok(json!({ "status": "denied" }).to_string());
    }
    let norm = |v: f64| if v == 0.0 { 0.0 } else { v };
    let origin = CanvasPoint {
        x: norm(request.x),
        y: norm(request.y),
    };

    let access = SharedSpaceAccessController::new(store);
    let doc = access.authorized_document(space_id, &identity.device_id, now)?;
    if doc.space.space_id != space_id || !is_local_organizer(&doc, identity) {
        return Err(Error::UnauthorizedRole);
    }
    if doc.space.access_generation != expected_gen {
        return Ok(json!({ "status": "denied" }).to_string());
    }

    let kind = match (request.target_kind, request.zone_id) {
        ("zone", None) => {
            if !is_canonical_u64(request.expected_version) || request.expected_version == "0" {
                return Ok(json!({ "status": "denied" }).to_string());
            }
            let base_zone_revision = request
                .expected_version
                .parse::<u64>()
                .map_err(|_| Error::UnauthorizedRole)?;
            SpaceZoneCommandKind::MoveZone {
                zone_id: request.target_id.to_string(),
                base_zone_revision,
                world_origin: origin,
            }
        }
        ("card", None) => {
            if !is_canonical_u64(request.expected_version) {
                return Ok(json!({ "status": "denied" }).to_string());
            }
            let base_item_revision = request
                .expected_version
                .parse::<u64>()
                .map_err(|_| Error::UnauthorizedRole)?;
            SpaceZoneCommandKind::MoveCanvasItem {
                item_id: request.target_id.to_string(),
                base_item_revision,
                expected_zone_id: None,
                base_zone_revision: None,
                target_world_origin: origin,
            }
        }
        ("card", Some(zid)) => {
            validate_drag_id(zid, "zone_id")?;
            let parts: Vec<&str> = request.expected_version.split(':').collect();
            if parts.len() != 2
                || !is_canonical_u64(parts[0])
                || !is_canonical_u64(parts[1])
                || parts[1] == "0"
            {
                return Ok(json!({ "status": "denied" }).to_string());
            }
            let base_item_revision = parts[0].parse::<u64>().map_err(|_| Error::UnauthorizedRole)?;
            let base_zone_revision = parts[1].parse::<u64>().map_err(|_| Error::UnauthorizedRole)?;
            SpaceZoneCommandKind::MoveCanvasItem {
                item_id: request.target_id.to_string(),
                base_item_revision,
                expected_zone_id: Some(zid.to_string()),
                base_zone_revision: Some(base_zone_revision),
                target_world_origin: origin,
            }
        }
        _ => return Ok(json!({ "status": "denied" }).to_string()),
    };

    let cmd = SpaceZoneCommand {
        op_id: format!("op-{}", uuid::Uuid::new_v4()),
        space_id: space_id.to_string(),
        access_generation: expected_gen,
        created_at_ms: now,
        kind,
    };
    let sync = SharedSpaceSyncEngine::new(store, &access);
    let reply = match sync.apply_zone_command(space_id, identity, &cmd, now) {
        Ok(SharedSpaceOpOutcome::Applied {
            catalog_revision, ..
        }) => json!({
            "status": "applied",
            "revision": catalog_revision.to_string(),
        }),
        Ok(
            SharedSpaceOpOutcome::ZoneConflict { .. } | SharedSpaceOpOutcome::PositionConflict { .. },
        ) => {
            let current = access.authorized_document(space_id, &identity.device_id, now)?;
            if current.space.space_id != space_id || !is_local_organizer(&current, identity) {
                return Err(Error::UnauthorizedRole);
            }
            json!({
                "status": "conflict",
                "revision": current.space.catalog_revision.to_string(),
            })
        }
        Err(SharedSpaceSyncError::Access(
            e @ (Error::SpaceNotFound
            | Error::SpacePaused
            | Error::SpaceExpired
            | Error::SpaceClosed
            | Error::NotAdmitted),
        )) => return Err(e),
        _ => json!({ "status": "denied" }),
    };
    Ok(reply.to_string())
}

/// Read-only authorization check for initiating a loose-card drag lease.
/// Never mutates the document or writes to disk.
#[allow(clippy::too_many_arguments)]
pub fn drag_target(
    store: &SharedSpaceStore,
    identity: &SpaceDeviceIdentity,
    space_id: &str,
    peer_id: &str,
    peer_key: &str,
    item_id: &str,
    revision: &str,
    now: i64,
) -> Result<serde_json::Value, Error> {
    resolve_drag_target(
        store,
        identity,
        space_id,
        peer_id,
        peer_key,
        DragTargetQuery {
            target_kind: "card",
            target_id: item_id,
            revision,
            zone_id: None,
            zone_revision: None,
        },
        now,
    )
}

/// Read-only resolver of all drag targets touched by an untokenized operation,
/// using the authorized document for real card-to-zone parentage. Never mutates storage.
pub fn drag_operation_targets(
    store: &SharedSpaceStore,
    identity: &SpaceDeviceIdentity,
    space_id: &str,
    peer_id: &str,
    peer_key: &str,
    operation_json: &str,
    now: i64,
) -> Result<serde_json::Value, Error> {
    use super::models::SpaceOperationAction;
    use super::sync::{
        SharedSpaceCreateZonePayload, SharedSpaceDissolveZonePayload,
        SharedSpaceExtractItemFromZonePayload, SharedSpaceMoveCanvasItemPayload,
        SharedSpaceMoveZonePayload, SharedSpacePutItemInZonePayload, SharedSpaceRenameZonePayload,
        SharedSpaceTransferItemZonePayload,
    };
    use serde_json::json;

    if operation_json.len() > 4096 {
        return Err(Error::UnauthorizedRole);
    }
    let op: super::SpaceOperation =
        serde_json::from_str(operation_json).map_err(|_| Error::UnauthorizedRole)?;
    if op.op_id.trim().is_empty() {
        return Err(Error::UnauthorizedRole);
    }
    super::models::validate_identifier(&op.op_id, "op_id", 128)?;

    let doc = SharedSpaceAccessController::new(store).authorized_document(space_id, peer_id, now)?;
    check_channel(&doc, identity, space_id, peer_id, peer_key)?;

    let actual_parent = |item_id: &str| -> String {
        doc.items
            .iter()
            .find(|i| i.item_id == item_id && i.space_id == space_id && !i.deleted)
            .and_then(|i| i.zone_id.as_deref())
            .unwrap_or("")
            .to_string()
    };

    let mut targets: Vec<serde_json::Value> = Vec::new();
    let push_zone = |targets: &mut Vec<serde_json::Value>, zid: &str| {
        if !zid.is_empty() {
            targets.push(json!({ "kind": "zone", "id": zid, "parent": "" }));
        }
    };
    let push_card = |targets: &mut Vec<serde_json::Value>, id: &str, parent: &str| {
        if !id.is_empty() {
            targets.push(json!({ "kind": "card", "id": id, "parent": parent }));
        }
    };

    match op.action {
        SpaceOperationAction::CreateZone => {
            if let Ok(p) = serde_json::from_str::<SharedSpaceCreateZonePayload>(&op.payload_json) {
                push_zone(&mut targets, &p.zone_id);
            }
        }
        SpaceOperationAction::RenameZone => {
            if let Ok(p) = serde_json::from_str::<SharedSpaceRenameZonePayload>(&op.payload_json) {
                push_zone(&mut targets, &p.zone_id);
            }
        }
        SpaceOperationAction::MoveZone => {
            if let Ok(p) = serde_json::from_str::<SharedSpaceMoveZonePayload>(&op.payload_json) {
                push_zone(&mut targets, &p.zone_id);
            }
        }
        SpaceOperationAction::DissolveZone => {
            if let Ok(p) = serde_json::from_str::<SharedSpaceDissolveZonePayload>(&op.payload_json)
            {
                push_zone(&mut targets, &p.zone_id);
            }
        }
        SpaceOperationAction::PutItemInZone => {
            if let Some(ref item_id) = op.target_item_id {
                let parent = actual_parent(item_id);
                push_card(&mut targets, item_id, &parent);
            }
            if let Ok(p) = serde_json::from_str::<SharedSpacePutItemInZonePayload>(&op.payload_json)
            {
                push_zone(&mut targets, &p.target_zone_id);
            }
        }
        SpaceOperationAction::TransferItemZone => {
            if let Some(ref item_id) = op.target_item_id {
                let parent = actual_parent(item_id);
                push_card(&mut targets, item_id, &parent);
            }
            if let Ok(p) =
                serde_json::from_str::<SharedSpaceTransferItemZonePayload>(&op.payload_json)
            {
                push_zone(&mut targets, &p.source_zone_id);
                push_zone(&mut targets, &p.target_zone_id);
            }
        }
        SpaceOperationAction::ExtractItemFromZone => {
            if let Some(ref item_id) = op.target_item_id {
                let parent = actual_parent(item_id);
                push_card(&mut targets, item_id, &parent);
            }
            if let Ok(p) =
                serde_json::from_str::<SharedSpaceExtractItemFromZonePayload>(&op.payload_json)
            {
                push_zone(&mut targets, &p.source_zone_id);
            }
        }
        SpaceOperationAction::MoveCanvasItem => {
            if let Some(ref item_id) = op.target_item_id {
                let parent = actual_parent(item_id);
                push_card(&mut targets, item_id, &parent);
                if let Ok(p) =
                    serde_json::from_str::<SharedSpaceMoveCanvasItemPayload>(&op.payload_json)
                {
                    let expected = p.expected_zone_id.as_deref().unwrap_or("");
                    if expected != parent {
                        push_card(&mut targets, item_id, expected);
                    }
                }
            }
        }
        _ => {
            if let Some(ref item_id) = op.target_item_id {
                let parent = actual_parent(item_id);
                push_card(&mut targets, item_id, &parent);
            }
        }
    }

    Ok(json!({
        "generation": doc.space.access_generation.to_string(),
        "expiresAtMs": doc.space.expires_at_ms,
        "targets": targets,
    }))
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

/// Decode from the original JSON string so signed UInt64 values are never rounded by JS.
/// Returns `Err` when the channel itself is invalid/revoked/inactive or the frame/op_id is malformed.
pub fn guest_zone(
    store: &SharedSpaceStore,
    identity: &SpaceDeviceIdentity,
    space_id: &str,
    peer_id: &str,
    peer_key: &str,
    operation_json: &str,
    now: i64,
) -> Result<String, Error> {
    use super::sync::{SharedSpaceOpOutcome, SharedSpaceSyncEngine, SharedSpaceSyncError};
    use serde_json::json;
    if operation_json.len() > 4096 {
        return Err(Error::UnauthorizedRole);
    }
    let op: super::SpaceOperation =
        serde_json::from_str(operation_json).map_err(|_| Error::UnauthorizedRole)?;
    if op.op_id.trim().is_empty() {
        return Err(Error::UnauthorizedRole);
    }
    super::models::validate_identifier(&op.op_id, "op_id", 128)?;
    let access = SharedSpaceAccessController::new(store);
    let current_doc = access.authorized_document(space_id, peer_id, now)?;
    check_channel(&current_doc, identity, space_id, peer_id, peer_key)?;
    if !current_doc
        .members
        .iter()
        .any(|m| m.device_id == peer_id && m.role == SpaceRole::Member)
    {
        return Ok(json!({"type":"SPACE_ZONE_RESULT","id":op.op_id,"status":"denied"}).to_string());
    }
    let sync = SharedSpaceSyncEngine::new(store, &access);
    let result = sync.apply_authenticated_zone_operation(space_id, peer_id, peer_key, &op, now);
    let active_revision = || -> Result<String, Error> {
        let doc = access.authorized_document(space_id, peer_id, now)?;
        check_channel(&doc, identity, space_id, peer_id, peer_key)?;
        Ok(doc.space.catalog_revision.to_string())
    };
    let reply = match result {
        Ok(SharedSpaceOpOutcome::Applied {
            catalog_revision, ..
        }) => json!({
            "type": "SPACE_ZONE_RESULT",
            "id": op.op_id,
            "status": "applied",
            "revision": catalog_revision.to_string(),
        }),
        Ok(SharedSpaceOpOutcome::Duplicate { .. }) => json!({
            "type": "SPACE_ZONE_RESULT",
            "id": op.op_id,
            "status": "duplicate",
            "revision": active_revision()?,
        }),
        Ok(SharedSpaceOpOutcome::ZoneConflict { .. } | SharedSpaceOpOutcome::PositionConflict { .. }) => {
            json!({
                "type": "SPACE_ZONE_RESULT",
                "id": op.op_id,
                "status": "conflict",
                "revision": active_revision()?,
            })
        }
        Err(SharedSpaceSyncError::Access(
            e @ (Error::SpaceNotFound
            | Error::SpacePaused
            | Error::SpaceExpired
            | Error::SpaceClosed
            | Error::NotAdmitted),
        )) => return Err(e),
        Err(SharedSpaceSyncError::Access(Error::StaleAccessGeneration)) => {
            let _ = active_revision()?;
            json!({
                "type": "SPACE_ZONE_RESULT",
                "id": op.op_id,
                "status": "denied",
            })
        }
        _ => json!({
            "type": "SPACE_ZONE_RESULT",
            "id": op.op_id,
            "status": "denied",
        }),
    };
    Ok(reply.to_string())
}

// --- Host credential persistence, proof, and verified HTTP control ---

use super::crypto::{
    normalize_verified_origin, validate_host_token, SpaceCryptoError, SpaceHostCredential,
    SpaceKeyStore,
};
use super::models::SpaceState;
use super::store::{SharedSpaceDocument, SpaceRemoteRegistration, SpaceRemoteRegistrationState};
use futures_util::StreamExt;
use reqwest::header::{AUTHORIZATION, CONTENT_TYPE};
use std::time::Duration;

pub const HOST_HTTP_TIMEOUT: Duration = Duration::from_secs(15);
pub const HOST_HTTP_CONNECT_TIMEOUT: Duration = Duration::from_secs(10);
pub const HOST_MAX_RESPONSE_BYTES: usize = 16 * 1024;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SpaceControlAction {
    Pause,
    Reopen,
    Save,
    Delete,
}

impl SpaceControlAction {
    pub fn as_str(&self) -> &'static str {
        match self {
            Self::Pause => "pause",
            Self::Reopen => "reopen",
            Self::Save => "save",
            Self::Delete => "delete",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HostCredentialStatus {
    Available,
    Missing,
    UnmanagedRemote,
    RegistrationUncertain,
    StoreUnavailable,
    OwnerMismatch,
    OriginMismatch,
    Invalid,
}

impl HostCredentialStatus {
    pub fn as_str(&self) -> &'static str {
        match self {
            Self::Available => "available",
            Self::Missing => "missing",
            Self::UnmanagedRemote => "unmanaged_remote",
            Self::RegistrationUncertain => "registration_uncertain",
            Self::StoreUnavailable => "store_unavailable",
            Self::OwnerMismatch => "owner_mismatch",
            Self::OriginMismatch => "origin_mismatch",
            Self::Invalid => "invalid",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HostRegistrationOutcome {
    Created,
    ExistingWithCredential,
    ExistingWithoutCredential,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ServerSpaceState {
    pub state: SpaceState,
    pub expires_at_ms: Option<i64>,
}

#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum HostControlError {
    #[error("unauthorized host action")]
    Unauthorized,
    #[error("credential owner mismatch")]
    OwnerMismatch,
    #[error("origin mismatch")]
    OriginMismatch,
    #[error("host credential missing")]
    CredentialMissing,
    #[error("remote registration state is uncertain; reconcile before managing")]
    RegistrationUncertain,
    #[error("invalid host credential")]
    InvalidCredential,
    #[error("secret store unavailable")]
    SecretStoreUnavailable,
    #[error("invalid host challenge")]
    InvalidChallenge,
    #[error("invite invalid")]
    InviteInvalid,
    #[error("space not found")]
    SpaceNotFound,
    #[error("space paused")]
    SpacePaused,
    #[error("space expired")]
    SpaceExpired,
    #[error("space closed")]
    SpaceClosed,
    #[error("room not found on server")]
    RoomNotFound,
    #[error("redirect blocked")]
    RedirectBlocked,
    #[error("rate limited")]
    RateLimited,
    #[error("network error")]
    NetworkError,
    #[error("invalid server response")]
    InvalidResponse,
    #[error("space registration failed")]
    RegistrationFailed,
    #[error("server error ({0})")]
    ServerError(u16),
    #[error("local state persistence failed")]
    LocalPersistFailed,
    #[error("local space store failed")]
    StoreError,
    #[error("transition already in progress")]
    TransitionInProgress,
}

impl HostControlError {
    pub fn code(&self) -> &'static str {
        match self {
            Self::Unauthorized => "UNAUTHORIZED",
            Self::OwnerMismatch => "OWNER_MISMATCH",
            Self::OriginMismatch => "ORIGIN_MISMATCH",
            Self::CredentialMissing => "HOST_CREDENTIAL_MISSING",
            Self::RegistrationUncertain => "REGISTRATION_UNCERTAIN",
            Self::InvalidCredential => "INVALID_CREDENTIAL",
            Self::SecretStoreUnavailable => "SECRET_STORE_UNAVAILABLE",
            Self::InvalidChallenge => "INVALID_CHALLENGE",
            Self::InviteInvalid => "INVITE_INVALID",
            Self::SpaceNotFound => "SPACE_NOT_FOUND",
            Self::SpacePaused => "SPACE_PAUSED",
            Self::SpaceExpired => "SPACE_EXPIRED",
            Self::SpaceClosed => "SPACE_CLOSED",
            Self::RoomNotFound => "ROOM_NOT_FOUND",
            Self::RedirectBlocked => "REDIRECT_BLOCKED",
            Self::RateLimited => "RATE_LIMITED",
            Self::NetworkError => "NETWORK_ERROR",
            Self::InvalidResponse => "INVALID_RESPONSE",
            Self::RegistrationFailed => "REGISTRATION_FAILED",
            Self::ServerError(_) => "SERVER_ERROR",
            Self::LocalPersistFailed => "LOCAL_PERSIST_FAILED",
            Self::StoreError => "STORE_FAILED",
            Self::TransitionInProgress => "TRANSITION_IN_PROGRESS",
        }
    }
}

fn map_access_error(err: Error) -> HostControlError {
    match err {
        Error::UnauthorizedRole | Error::NotAdmitted | Error::CannotAssignOrganizerRole => {
            HostControlError::Unauthorized
        }
        Error::InviteRevoked | Error::InviteExpired | Error::InviteNotFound => {
            HostControlError::InviteInvalid
        }
        Error::SpaceNotFound => HostControlError::SpaceNotFound,
        Error::SpacePaused => HostControlError::SpacePaused,
        Error::SpaceExpired => HostControlError::SpaceExpired,
        Error::SpaceClosed => HostControlError::SpaceClosed,
        _ => HostControlError::StoreError,
    }
}

fn map_crypto_error(err: SpaceCryptoError) -> HostControlError {
    match err {
        SpaceCryptoError::KeyStoreUnavailable(_) | SpaceCryptoError::KeyStoreFailed(_) => {
            HostControlError::SecretStoreUnavailable
        }
        SpaceCryptoError::WrongOwner => HostControlError::OwnerMismatch,
        SpaceCryptoError::WrongOrigin => HostControlError::OriginMismatch,
        SpaceCryptoError::WrongSpace
        | SpaceCryptoError::InvalidHostToken
        | SpaceCryptoError::InvalidHostCredential => HostControlError::InvalidCredential,
        SpaceCryptoError::InvalidChallenge => HostControlError::InvalidChallenge,
        _ => HostControlError::InvalidCredential,
    }
}

fn validate_space_id_format(space_id: &str) -> Result<(), HostControlError> {
    if !(8..=128).contains(&space_id.len())
        || !space_id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
    {
        return Err(HostControlError::SpaceNotFound);
    }
    Ok(())
}

pub fn host_http_client() -> Result<reqwest::Client, HostControlError> {
    reqwest::Client::builder()
        .redirect(reqwest::redirect::Policy::none())
        .timeout(HOST_HTTP_TIMEOUT)
        .connect_timeout(HOST_HTTP_CONNECT_TIMEOUT)
        .build()
        .map_err(|_| HostControlError::NetworkError)
}

pub fn is_local_organizer(doc: &SharedSpaceDocument, identity: &SpaceDeviceIdentity) -> bool {
    let key = identity.public_key_b64();
    doc.space.organizer_device_id == identity.device_id
        && doc.members.iter().any(|m| {
            m.device_id == identity.device_id
                && m.public_key_b64 == key
                && m.status == MembershipStatus::Approved
                && m.role == SpaceRole::Organizer
                && m.access_generation == doc.space.access_generation
        })
}

pub fn verify_organizer_document(
    store: &SharedSpaceStore,
    identity: &SpaceDeviceIdentity,
    space_id: &str,
) -> Result<SharedSpaceDocument, HostControlError> {
    if store
        .is_closed_space(space_id)
        .map_err(|_| HostControlError::StoreError)?
    {
        return Err(HostControlError::SpaceClosed);
    }
    let doc = store
        .load_space_document(space_id)
        .map_err(|_| HostControlError::StoreError)?
        .ok_or(HostControlError::SpaceNotFound)?;
    if doc.space.space_id != space_id || !is_local_organizer(&doc, identity) {
        return Err(HostControlError::Unauthorized);
    }
    Ok(doc)
}

fn verify_organizer_document_for_delete(
    store: &SharedSpaceStore,
    identity: &SpaceDeviceIdentity,
    space_id: &str,
) -> Result<SharedSpaceDocument, HostControlError> {
    let doc = store
        .load_space_document(space_id)
        .map_err(|_| HostControlError::StoreError)?;
    let Some(doc) = doc else {
        if store
            .is_closed_space(space_id)
            .map_err(|_| HostControlError::StoreError)?
        {
            return Err(HostControlError::SpaceClosed);
        }
        return Err(HostControlError::SpaceNotFound);
    };
    if doc.space.space_id != space_id || !is_local_organizer(&doc, identity) {
        return Err(HostControlError::Unauthorized);
    }
    Ok(doc)
}

fn check_registration_binding(
    reg: &SpaceRemoteRegistration,
    expected_origin: &str,
    expected_organizer_device_id: &str,
) -> Result<(), HostControlError> {
    if reg.organizer_device_id != expected_organizer_device_id {
        return Err(HostControlError::OwnerMismatch);
    }
    normalize_verified_origin(&reg.origin, expected_origin).map_err(map_crypto_error)?;
    Ok(())
}

pub fn inspect_host_credential(
    store: &SharedSpaceStore,
    identity: &SpaceDeviceIdentity,
    key_store: &dyn SpaceKeyStore,
    space_id: &str,
    allowed_origin: &str,
) -> HostCredentialStatus {
    let Ok(doc_opt) = store.load_space_document(space_id) else {
        return HostCredentialStatus::Invalid;
    };
    let Some(doc) = doc_opt else {
        return HostCredentialStatus::Missing;
    };
    if !is_local_organizer(&doc, identity) {
        return HostCredentialStatus::OwnerMismatch;
    }
    if let Some(reg) = doc.remote_registration.as_ref() {
        match check_registration_binding(reg, allowed_origin, &identity.device_id) {
            Ok(()) => {}
            Err(HostControlError::OwnerMismatch) => return HostCredentialStatus::OwnerMismatch,
            Err(HostControlError::OriginMismatch) => return HostCredentialStatus::OriginMismatch,
            Err(_) => return HostCredentialStatus::Invalid,
        }
    }
    match key_store.load_host_credential(space_id) {
        Ok(Some(cred)) => match cred.validate(allowed_origin, space_id, &identity.device_id) {
            Ok(()) => HostCredentialStatus::Available,
            Err(SpaceCryptoError::WrongOwner) => HostCredentialStatus::OwnerMismatch,
            Err(SpaceCryptoError::WrongOrigin) => HostCredentialStatus::OriginMismatch,
            Err(_) => HostCredentialStatus::Invalid,
        },
        Ok(None) => match doc.remote_registration.as_ref().map(|r| r.state) {
            None => HostCredentialStatus::Missing,
            Some(SpaceRemoteRegistrationState::Registered) => HostCredentialStatus::UnmanagedRemote,
            Some(SpaceRemoteRegistrationState::PendingOrUncertain) => {
                HostCredentialStatus::RegistrationUncertain
            }
        },
        Err(SpaceCryptoError::InvalidHostCredential) => HostCredentialStatus::Invalid,
        Err(_) => HostCredentialStatus::StoreUnavailable,
    }
}

pub fn compute_host_auth_proof(
    store: &SharedSpaceStore,
    identity: &SpaceDeviceIdentity,
    key_store: &dyn SpaceKeyStore,
    link: &SharedSpaceInviteLink,
    allowed_origin: &str,
    nonce: &str,
    now_ms: i64,
) -> Result<String, HostControlError> {
    let descriptor = describe(store, identity, link, now_ms).map_err(map_access_error)?;
    let origin = normalize_verified_origin(link.origin_url.as_str(), allowed_origin)
        .map_err(map_crypto_error)?;
    let credential = key_store
        .load_host_credential(&link.space_id)
        .map_err(map_crypto_error)?
        .ok_or(HostControlError::CredentialMissing)?;
    credential
        .validate(&origin, &link.space_id, &descriptor.organizer_device_id)
        .map_err(map_crypto_error)?;
    credential.host_auth_proof(nonce).map_err(map_crypto_error)
}

async fn read_bounded_json(response: reqwest::Response) -> Result<serde_json::Value, HostControlError> {
    let mut stream = response.bytes_stream();
    let mut buf = Vec::new();
    while let Some(chunk) = stream.next().await {
        let bytes = chunk.map_err(|_| HostControlError::NetworkError)?;
        if buf.len().saturating_add(bytes.len()) > HOST_MAX_RESPONSE_BYTES {
            return Err(HostControlError::InvalidResponse);
        }
        buf.extend_from_slice(&bytes);
    }
    serde_json::from_slice(&buf).map_err(|_| HostControlError::InvalidResponse)
}

pub(crate) async fn register_space_document(
    client: &reqwest::Client,
    store: &SharedSpaceStore,
    doc: &SharedSpaceDocument,
    identity: &SpaceDeviceIdentity,
    key_store: &dyn SpaceKeyStore,
    allowed_origin: &str,
) -> Result<HostRegistrationOutcome, HostControlError> {
    if !is_local_organizer(doc, identity) {
        return Err(HostControlError::Unauthorized);
    }
    let space_id = doc.space.space_id.as_str();
    validate_space_id_format(space_id)?;
    let origin =
        normalize_verified_origin(allowed_origin, allowed_origin).map_err(map_crypto_error)?;

    // Reject conflicting existing registration binding before sending anything.
    let registered_record = SpaceRemoteRegistration {
        origin: origin.clone(),
        organizer_device_id: identity.device_id.clone(),
        state: SpaceRemoteRegistrationState::Registered,
    };
    let already_registered = doc.remote_registration.as_ref() == Some(&registered_record);
    if let Some(existing) = doc.remote_registration.as_ref() {
        check_registration_binding(existing, &origin, &identity.device_id)?;
    }
    if !already_registered {
        // Persist non-secret uncertain marker BEFORE the HTTP request so a crash,
        // lost response, or SecretStore failure can never revert to "purely local".
        let pending_record = SpaceRemoteRegistration {
            origin: origin.clone(),
            organizer_device_id: identity.device_id.clone(),
            state: SpaceRemoteRegistrationState::PendingOrUncertain,
        };
        store
            .set_remote_registration(space_id, pending_record)
            .map_err(|_| HostControlError::StoreError)?;
    }

    let url = format!("{origin}/api/v1/spaces");
    let payload = serde_json::json!({
        "spaceId": space_id,
        "organizerDeviceId": identity.device_id,
        "organizerPublicKeyB64": identity.public_key_b64(),
        "expiresAtMs": doc.space.expires_at_ms,
    });
    let response = client
        .post(&url)
        .header(CONTENT_TYPE, "application/json")
        .json(&payload)
        .send()
        .await
        .map_err(|_| HostControlError::NetworkError)?;

    let status = response.status();
    if status.is_redirection() {
        return Err(HostControlError::RedirectBlocked);
    }
    if response.url().as_str() != url {
        return Err(HostControlError::OriginMismatch);
    }
    if status == reqwest::StatusCode::TOO_MANY_REQUESTS {
        return Err(HostControlError::RateLimited);
    }

    let body = read_bounded_json(response).await?;
    if status == reqwest::StatusCode::CREATED {
        if body.get("spaceId").and_then(|v| v.as_str()) != Some(space_id) {
            return Err(HostControlError::InvalidResponse);
        }
        let token = body
            .get("hostToken")
            .and_then(|v| v.as_str())
            .ok_or(HostControlError::InvalidResponse)?;
        validate_host_token(token).map_err(|_| HostControlError::InvalidResponse)?;
        let credential = SpaceHostCredential {
            origin,
            space_id: space_id.to_string(),
            organizer_device_id: identity.device_id.clone(),
            token: token.to_string(),
        };
        // Persist token in secure store first; if unavailable, PendingOrUncertain stays on disk.
        key_store
            .save_host_credential(&credential)
            .map_err(map_crypto_error)?;
        store
            .set_remote_registration(space_id, registered_record)
            .map_err(|_| HostControlError::LocalPersistFailed)?;
        return Ok(HostRegistrationOutcome::Created);
    }

    if status == reqwest::StatusCode::CONFLICT {
        return match body.get("error").and_then(|v| v.as_str()) {
            Some("SPACE_CLOSED") => Err(HostControlError::SpaceClosed),
            Some("SPACE_EXISTS") => {
                if !already_registered {
                    store
                        .set_remote_registration(space_id, registered_record)
                        .map_err(|_| HostControlError::LocalPersistFailed)?;
                }
                match key_store
                    .load_host_credential(space_id)
                    .map_err(map_crypto_error)?
                {
                    None => Ok(HostRegistrationOutcome::ExistingWithoutCredential),
                    Some(cred) => {
                        cred.validate(&origin, space_id, &identity.device_id)
                            .map_err(map_crypto_error)?;
                        Ok(HostRegistrationOutcome::ExistingWithCredential)
                    }
                }
            }
            _ => Err(HostControlError::RegistrationFailed),
        };
    }

    Err(HostControlError::RegistrationFailed)
}

#[allow(clippy::too_many_arguments)]
pub async fn register_space(
    client: &reqwest::Client,
    store: &SharedSpaceStore,
    identity: &SpaceDeviceIdentity,
    key_store: &dyn SpaceKeyStore,
    link: &SharedSpaceInviteLink,
    allowed_origin: &str,
    now_ms: i64,
) -> Result<HostRegistrationOutcome, HostControlError> {
    let _descriptor = describe(store, identity, link, now_ms).map_err(map_access_error)?;
    let origin = normalize_verified_origin(link.origin_url.as_str(), allowed_origin)
        .map_err(map_crypto_error)?;
    let doc = verify_organizer_document(store, identity, &link.space_id)?;
    register_space_document(client, store, &doc, identity, key_store, &origin).await
}

pub async fn control_space_remote(
    client: &reqwest::Client,
    credential: &SpaceHostCredential,
    allowed_origin: &str,
    action: SpaceControlAction,
) -> Result<ServerSpaceState, HostControlError> {
    validate_space_id_format(&credential.space_id)?;
    let origin = normalize_verified_origin(&credential.origin, allowed_origin)
        .map_err(map_crypto_error)?;
    validate_host_token(&credential.token).map_err(map_crypto_error)?;

    let url = if action == SpaceControlAction::Delete {
        format!("{origin}/api/v1/spaces/{}", credential.space_id)
    } else {
        format!(
            "{origin}/api/v1/spaces/{}/{}",
            credential.space_id,
            action.as_str()
        )
    };

    let mut auth_header = format!("Bearer {}", credential.token);
    let builder = if action == SpaceControlAction::Delete {
        client.delete(&url)
    } else {
        client.post(&url)
    }
    .header(AUTHORIZATION, auth_header.as_str());
    // Clear temporary Bearer header string immediately after building request.
    unsafe {
        for b in auth_header.as_bytes_mut() {
            std::ptr::write_volatile(b, 0);
        }
    }
    std::sync::atomic::compiler_fence(std::sync::atomic::Ordering::SeqCst);
    auth_header.clear();

    let response = builder
        .send()
        .await
        .map_err(|_| HostControlError::NetworkError)?;

    let status = response.status();
    if status.is_redirection() {
        return Err(HostControlError::RedirectBlocked);
    }
    if response.url().as_str() != url {
        return Err(HostControlError::OriginMismatch);
    }
    if status == reqwest::StatusCode::TOO_MANY_REQUESTS {
        return Err(HostControlError::RateLimited);
    }

    let body = read_bounded_json(response).await?;
    match status {
        reqwest::StatusCode::UNAUTHORIZED => Err(HostControlError::Unauthorized),
        reqwest::StatusCode::NOT_FOUND => {
            if body.get("error").and_then(|v| v.as_str()) == Some("SPACE_NOT_FOUND") {
                Err(HostControlError::RoomNotFound)
            } else {
                Err(HostControlError::InvalidResponse)
            }
        }
        reqwest::StatusCode::GONE => match body.get("error").and_then(|v| v.as_str()) {
            Some("SPACE_CLOSED") => Err(HostControlError::SpaceClosed),
            Some("SPACE_EXPIRED") => Err(HostControlError::SpaceExpired),
            _ => Err(HostControlError::ServerError(status.as_u16())),
        },
        reqwest::StatusCode::OK => {
            if action == SpaceControlAction::Delete {
                if body.get("ok").and_then(|v| v.as_bool()) != Some(true) {
                    return Err(HostControlError::InvalidResponse);
                }
                if let Some(st) = body.get("state").and_then(|v| v.as_str()) {
                    if st != "closed" {
                        return Err(HostControlError::InvalidResponse);
                    }
                }
                return Ok(ServerSpaceState {
                    state: SpaceState::Closed,
                    expires_at_ms: None,
                });
            }
            let state = match body.get("state").and_then(|v| v.as_str()) {
                Some("active") => SpaceState::Active,
                Some("paused") => SpaceState::Paused,
                _ => return Err(HostControlError::InvalidResponse),
            };
            let expires_at_ms = match body.get("expiresAtMs") {
                None | Some(serde_json::Value::Null) => None,
                Some(v) => v.as_i64().ok_or(HostControlError::InvalidResponse).map(Some)?,
            };
            if action == SpaceControlAction::Pause && state != SpaceState::Paused {
                return Err(HostControlError::InvalidResponse);
            }
            if action == SpaceControlAction::Reopen && state != SpaceState::Active {
                return Err(HostControlError::InvalidResponse);
            }
            if action == SpaceControlAction::Save
                && body.get("expiresAtMs") != Some(&serde_json::Value::Null)
            {
                return Err(HostControlError::InvalidResponse);
            }
            Ok(ServerSpaceState {
                state,
                expires_at_ms,
            })
        }
        other => Err(HostControlError::ServerError(other.as_u16())),
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LifecycleExecutionScope {
    Remote,
    Local,
}

impl LifecycleExecutionScope {
    pub fn as_str(&self) -> &'static str {
        match self {
            Self::Remote => "remote",
            Self::Local => "local",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LifecycleExecutionResult {
    pub scope: LifecycleExecutionScope,
    pub server_confirmed: bool,
    pub state: SpaceState,
    pub catalog_revision: Option<u64>,
    pub converted_from_board: bool,
}

fn map_local_persist_error(err: Error, is_remote: bool) -> HostControlError {
    if is_remote {
        return HostControlError::LocalPersistFailed;
    }
    map_access_error(err)
}

#[allow(clippy::too_many_arguments)]
pub async fn execute_lifecycle_action(
    client: &reqwest::Client,
    store: &SharedSpaceStore,
    identity: &SpaceDeviceIdentity,
    key_store: &dyn SpaceKeyStore,
    space_id: &str,
    allowed_origin: &str,
    action: SpaceControlAction,
    keep_device_ids: &[String],
    reason: Option<String>,
    now_ms: i64,
) -> Result<LifecycleExecutionResult, HostControlError> {
    let doc = if action == SpaceControlAction::Delete {
        verify_organizer_document_for_delete(store, identity, space_id)?
    } else {
        verify_organizer_document(store, identity, space_id)?
    };
    let access = SharedSpaceAccessController::new(store);
    if action != SpaceControlAction::Delete {
        let local_state = access
            .evaluate_expiration(space_id, now_ms)
            .map_err(map_access_error)?;
        if local_state == SpaceState::Closed {
            return Err(HostControlError::SpaceClosed);
        }
        if local_state == SpaceState::Expired {
            return Err(HostControlError::SpaceExpired);
        }
    }

    if let Some(reg) = doc.remote_registration.as_ref() {
        check_registration_binding(reg, allowed_origin, &identity.device_id)?;
    }

    let credential = match key_store.load_host_credential(space_id) {
        Ok(Some(cred)) => Some(cred),
        Ok(None) => None,
        Err(SpaceCryptoError::InvalidHostCredential) => {
            return Err(HostControlError::InvalidCredential);
        }
        Err(_) => {
            return Err(HostControlError::SecretStoreUnavailable);
        }
    };

    if action == SpaceControlAction::Save && doc.space.mode == super::models::SpaceMode::Folder {
        if credential.is_none() {
            if let Some(reg) = doc.remote_registration.as_ref() {
                return Err(match reg.state {
                    SpaceRemoteRegistrationState::PendingOrUncertain => {
                        HostControlError::RegistrationUncertain
                    }
                    SpaceRemoteRegistrationState::Registered => HostControlError::CredentialMissing,
                });
            }
        }
        return Ok(LifecycleExecutionResult {
            scope: LifecycleExecutionScope::Local,
            server_confirmed: false,
            state: doc.space.state,
            catalog_revision: Some(doc.space.catalog_revision),
            converted_from_board: false,
        });
    }

    let (scope, server_confirmed, confirmed_state) = match credential {
        None => {
            if let Some(reg) = doc.remote_registration.as_ref() {
                return Err(match reg.state {
                    SpaceRemoteRegistrationState::PendingOrUncertain => {
                        HostControlError::RegistrationUncertain
                    }
                    SpaceRemoteRegistrationState::Registered => HostControlError::CredentialMissing,
                });
            }
            (LifecycleExecutionScope::Local, false, doc.space.state)
        }
        Some(cred) => {
            cred.validate(allowed_origin, space_id, &identity.device_id)
                .map_err(map_crypto_error)?;
            let remote_state = match control_space_remote(client, &cred, allowed_origin, action).await {
                Ok(state) => state,
                Err(HostControlError::RoomNotFound) if action == SpaceControlAction::Reopen => {
                    // Match macOS: only explicit Reopen may republish a vanished ephemeral room,
                    // preserving its original expiry and never resurrecting closed/expired spaces.
                    let local_state = access
                        .evaluate_expiration(space_id, now_ms)
                        .map_err(map_access_error)?;
                    if local_state == SpaceState::Closed {
                        return Err(HostControlError::SpaceClosed);
                    }
                    if local_state == SpaceState::Expired {
                        return Err(HostControlError::SpaceExpired);
                    }
                    let origin = normalize_verified_origin(&cred.origin, allowed_origin)
                        .map_err(map_crypto_error)?;
                    register_space_document(client, store, &doc, identity, key_store, &origin).await?;
                    ServerSpaceState {
                        state: SpaceState::Active,
                        expires_at_ms: doc.space.expires_at_ms,
                    }
                }
                Err(err) => return Err(err),
            };
            (LifecycleExecutionScope::Remote, true, remote_state.state)
        }
    };

    let is_remote = scope == LifecycleExecutionScope::Remote;
    let result = match action {
        SpaceControlAction::Pause => {
            let updated = access
                .pause_space(space_id, &identity.device_id, now_ms)
                .map_err(|e| map_local_persist_error(e, is_remote))?;
            LifecycleExecutionResult {
                scope,
                server_confirmed,
                state: updated.space.state,
                catalog_revision: Some(updated.space.catalog_revision),
                converted_from_board: false,
            }
        }
        SpaceControlAction::Reopen => {
            let updated = access
                .reopen_space(space_id, &identity.device_id, now_ms)
                .map_err(|e| map_local_persist_error(e, is_remote))?;
            LifecycleExecutionResult {
                scope,
                server_confirmed,
                state: updated.space.state,
                catalog_revision: Some(updated.space.catalog_revision),
                converted_from_board: false,
            }
        }
        SpaceControlAction::Save => {
            let confirmed = is_remote.then_some(confirmed_state);
            let updated = access
                .save_space_with_state(space_id, &identity.device_id, keep_device_ids, confirmed, now_ms)
                .map_err(|e| map_local_persist_error(e, is_remote))?;
            LifecycleExecutionResult {
                scope,
                server_confirmed,
                state: updated.space.state,
                catalog_revision: Some(updated.space.catalog_revision),
                converted_from_board: doc.space.mode == super::models::SpaceMode::Board,
            }
        }
        SpaceControlAction::Delete => {
            access
                .close_space_for_all(space_id, &identity.device_id, reason, now_ms)
                .map_err(|e| map_local_persist_error(e, is_remote))?;
            if is_remote {
                // Only clean up the credential AFTER the local tombstone and doc deletion succeed.
                let _ = key_store.delete_host_credential(space_id);
            }
            LifecycleExecutionResult {
                scope,
                server_confirmed,
                state: SpaceState::Closed,
                catalog_revision: None,
                converted_from_board: false,
            }
        }
    };

    Ok(result)
}

// ===========================================================================
// Live File Availability Sync Engine (S4.2b)
// ===========================================================================

pub const MAX_CONCURRENT_OWNER_VERIFICATIONS: usize = 4;
// Bound disk work across overlapping IPC batches and organizer checks.
static OWNER_VERIFICATION_SLOTS: tokio::sync::Semaphore =
    tokio::sync::Semaphore::const_new(MAX_CONCURRENT_OWNER_VERIFICATIONS);
pub const MAX_FILE_STATUS_TIMESTAMP_MS: i64 = 9_007_199_254_740_991;

/// Public, privacy-safe wire entry matching Swift `SpaceFileStatus.PublicEntry`.
/// Contains zero local paths, volumes, bookmarks, fingerprints, owner IDs, or session IDs.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct HostFileStatusPublicEntry {
    pub item_id: String,
    pub content_version: String,
    pub effective_availability: super::models::SpaceFileAvailability,
    pub verification_state: super::availability::SpaceFileVerificationState,
    pub reason: super::availability::SpaceFileAvailabilityReason,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub failed_health: Option<super::transfer::SharedSpaceBindingHealth>,
}

impl HostFileStatusPublicEntry {
    pub fn from_item_resolution(
        item: &super::models::SpaceItem,
        resolution: &super::availability::SpaceFileAvailabilityResolution,
    ) -> Option<Self> {
        use super::availability::{SpaceFileAvailabilityReason, SpaceFileVerificationState};
        use super::models::SpaceItemKind;
        use super::transfer::SharedSpaceBindingHealth;

        if item.kind != SpaceItemKind::File
            || resolution.reason == SpaceFileAvailabilityReason::NotFileItem
        {
            return None;
        }
        let eff = resolution.effective_availability?;
        let cv = item
            .file
            .as_ref()
            .map(|f| f.content_version.clone())
            .unwrap_or_default();
        let failed_health = if resolution.verification_state == SpaceFileVerificationState::Failed {
            resolution.failed_health
        } else {
            None
        };
        if resolution.verification_state == SpaceFileVerificationState::Failed
            && matches!(failed_health, None | Some(SharedSpaceBindingHealth::Available))
        {
            return None;
        }
        Some(Self {
            item_id: item.item_id.clone(),
            content_version: cv,
            effective_availability: eff,
            verification_state: resolution.verification_state,
            reason: resolution.reason,
            failed_health,
        })
    }
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HostFileStatusMetrics {
    pub document_loads: usize,
    pub document_writes: usize,
    pub accepted_reports: usize,
    pub rejected_reports: usize,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct HostFileStatusPeerReportInput {
    pub item_id: String,
    pub content_version: String,
    pub check_sequence: String,
    pub health: super::transfer::SharedSpaceBindingHealth,
    pub checked_at_ms: i64,
    #[serde(default)]
    pub binding_fingerprint: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct HostFileStatusInvalidateInput {
    pub item_id: String,
    pub min_check_sequence: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HostFileStatusSyncResult {
    pub access_generation: String,
    pub generation_changed: bool,
    pub changed_entries: Vec<HostFileStatusPublicEntry>,
    pub removed_item_ids: Vec<String>,
    pub snapshot_entries: Vec<HostFileStatusPublicEntry>,
    pub new_organizer_item_ids: Vec<String>,
    pub metrics: HostFileStatusMetrics,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HostFileStatusSubscribeResult {
    pub access_generation: String,
    pub check_session_id: String,
    pub is_new_owner_session: bool,
    pub owner_changed_entries: Vec<HostFileStatusPublicEntry>,
    pub snapshot_entries: Vec<HostFileStatusPublicEntry>,
    pub metrics: HostFileStatusMetrics,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HostFileStatusDeltaResult {
    pub access_generation: String,
    pub changed_entries: Vec<HostFileStatusPublicEntry>,
    pub removed_item_ids: Vec<String>,
    pub metrics: HostFileStatusMetrics,
}

#[derive(Debug, Clone)]
pub struct HostOrganizerVerifyJob {
    pub item: super::models::SpaceItem,
    pub check_sequence: u64,
    pub epoch: u64,
}

#[derive(Debug, Clone)]
pub struct HostOrganizerReverifyBatch {
    pub space_id: String,
    pub host_session_id: String,
    pub organizer_device_id: String,
    pub check_session_id: String,
    pub access_generation: u64,
    pub jobs: Vec<HostOrganizerVerifyJob>,
    pub invalidated_entries: Vec<HostFileStatusPublicEntry>,
}

#[derive(Debug, Clone)]
pub struct HostOrganizerVerifyOutcome {
    pub item_id: String,
    pub epoch: u64,
    pub report: super::availability::SpaceFileVerificationReport,
    pub expected_binding_fingerprint: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct GuestOwnedVerifyItemInput {
    pub item_id: String,
    pub content_version: String,
    pub size_bytes: u64,
    pub check_sequence: String,
    #[serde(default)]
    pub item_revision: Option<String>,
}

/// Privacy-safe verification report returned to Windows guest JS.
/// Contains NO local path, volume identifier, volume name, or bookmark.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct GuestOwnedVerificationReport {
    pub item_id: String,
    pub content_version: String,
    pub check_sequence: String,
    pub health: super::transfer::SharedSpaceBindingHealth,
    pub checked_at_ms: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub binding_fingerprint: Option<String>,
}

#[derive(Debug, Clone)]
struct PeerFileStatusBinding {
    connection_binding: String,
    peer_key: String,
    check_session_id: String,
    access_generation: u64,
}

fn check_channel_indexed(
    index: &super::availability::SpaceFileCatalogIndex,
    identity: &SpaceDeviceIdentity,
    space_id: &str,
    peer_id: &str,
    peer_key: &str,
) -> Result<(), Error> {
    if index.space.space_id != space_id
        || index.space.organizer_device_id != identity.device_id
        || peer_id == identity.device_id
    {
        return Err(Error::UnauthorizedRole);
    }
    let Some(org) = index.members_by_id.get(&identity.device_id) else {
        return Err(Error::UnauthorizedRole);
    };
    if org.public_key_b64 != identity.public_key_b64()
        || org.role != SpaceRole::Organizer
        || org.status != MembershipStatus::Approved
        || org.access_generation != index.space.access_generation
    {
        return Err(Error::UnauthorizedRole);
    }
    let Some(peer) = index.members_by_id.get(peer_id) else {
        return Err(Error::UnauthorizedRole);
    };
    if peer.public_key_b64 != peer_key
        || peer.role == SpaceRole::Organizer
        || peer.status != MembershipStatus::Approved
        || peer.access_generation != index.space.access_generation
    {
        return Err(Error::UnauthorizedRole);
    }
    Ok(())
}

fn is_valid_sha256_lower(raw: &str) -> bool {
    raw.len() == 64
        && raw
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

fn parse_canonical_u64_min(raw: &str, min: u64) -> Option<u64> {
    if !is_canonical_u64(raw) {
        return None;
    }
    let value = raw.parse::<u64>().ok()?;
    (value >= min).then_some(value)
}

/// In-memory per-room file status session owned by a Windows host instance.
/// Uses a single `SpaceFileAvailabilityTracker` and caches `SpaceFileCatalogIndex`
/// so evaluation across 10,000+ cards never writes to the document or op log.
pub struct HostFileStatusSession {
    space_id: String,
    host_session_id: String,
    organizer_device_id: String,
    stopped: bool,
    tracker: super::availability::SpaceFileAvailabilityTracker,
    cached_index: Option<std::sync::Arc<super::availability::SpaceFileCatalogIndex>>,
    cached_generation: Option<u64>,
    last_public_entries: std::collections::HashMap<String, HostFileStatusPublicEntry>,
    peers: std::collections::HashMap<String, PeerFileStatusBinding>,
    organizer_check_session_id: Option<String>,
    organizer_verify_generation: Option<u64>,
    organizer_item_epoch: std::collections::HashMap<String, u64>,
    organizer_item_seq: std::collections::HashMap<String, u64>,
    used_check_session_ids: std::collections::HashSet<String>,
    metrics: HostFileStatusMetrics,
}

impl HostFileStatusSession {
    pub fn new(
        space_id: impl Into<String>,
        host_session_id: impl Into<String>,
        organizer_device_id: impl Into<String>,
    ) -> Self {
        Self {
            space_id: space_id.into(),
            host_session_id: host_session_id.into(),
            organizer_device_id: organizer_device_id.into(),
            stopped: false,
            tracker: super::availability::SpaceFileAvailabilityTracker::new(true),
            cached_index: None,
            cached_generation: None,
            last_public_entries: std::collections::HashMap::new(),
            peers: std::collections::HashMap::new(),
            organizer_check_session_id: None,
            organizer_verify_generation: None,
            organizer_item_epoch: std::collections::HashMap::new(),
            organizer_item_seq: std::collections::HashMap::new(),
            used_check_session_ids: std::collections::HashSet::new(),
            metrics: HostFileStatusMetrics::default(),
        }
    }

    /// Returns the authenticated, currently connected peer's key for this generation.
    pub fn direct_peer_key(&self, peer_id: &str, generation: u64) -> Option<&str> {
        if self.stopped || self.cached_generation != Some(generation) {
            return None;
        }
        if peer_id == self.organizer_device_id {
            return self.cached_index.as_ref()?.members_by_id.get(peer_id)
                .map(|member| member.public_key_b64.as_str());
        }
        self.peers.get(peer_id)
            .filter(|binding| binding.access_generation == generation)
            .map(|binding| binding.peer_key.as_str())
    }

    pub fn host_session_id(&self) -> &str {
        &self.host_session_id
    }

    pub fn space_id(&self) -> &str {
        &self.space_id
    }

    pub fn is_stopped(&self) -> bool {
        self.stopped
    }

    pub fn metrics(&self) -> HostFileStatusMetrics {
        self.metrics.clone()
    }

    pub fn organizer_check_session_id(&self) -> Option<&str> {
        self.organizer_check_session_id.as_deref()
    }

    pub fn tracker(&self) -> &super::availability::SpaceFileAvailabilityTracker {
        &self.tracker
    }

    pub fn all_public_entries(&self) -> Vec<HostFileStatusPublicEntry> {
        if self.stopped || !self.tracker.is_organizer_online() {
            return Vec::new();
        }
        let mut keys: Vec<&String> = self.last_public_entries.keys().collect();
        keys.sort();
        keys.into_iter()
            .filter_map(|k| self.last_public_entries.get(k).cloned())
            .collect()
    }

    pub fn public_entry(&self, item_id: &str) -> Option<HostFileStatusPublicEntry> {
        if self.stopped || !self.tracker.is_organizer_online() {
            return None;
        }
        self.last_public_entries.get(item_id).cloned()
    }

    fn allocate_check_session_id(&mut self, prefix: &str, avoid_binding: Option<&str>) -> String {
        loop {
            let candidate = format!("{prefix}-{}", uuid::Uuid::new_v4());
            if Some(candidate.as_str()) != avoid_binding
                && candidate != self.host_session_id
                && self.used_check_session_ids.insert(candidate.clone())
            {
                return candidate;
            }
        }
    }

    fn ensure_organizer_check_session(&mut self, generation: u64, now_ms: i64) -> String {
        if let Some(existing) = self.organizer_check_session_id.clone() {
            if self.organizer_verify_generation == Some(generation) {
                return existing;
            }
            self.tracker
                .mark_owner_disconnected(&self.organizer_device_id, Some(&existing));
        }
        let session_id = self.allocate_check_session_id("org-fchk", None);
        self.organizer_check_session_id = Some(session_id.clone());
        self.organizer_verify_generation = Some(generation);
        self.organizer_item_epoch.clear();
        self.organizer_item_seq.clear();
        self.tracker.mark_owner_connected(
            &self.organizer_device_id,
            &session_id,
            generation,
            now_ms,
        );
        session_id
    }

    fn load_index(
        &mut self,
        store: &SharedSpaceStore,
        identity: &SpaceDeviceIdentity,
        now_ms: i64,
    ) -> Result<std::sync::Arc<super::availability::SpaceFileCatalogIndex>, Error> {
        use super::availability::SpaceFileCatalogIndex;
        if self.stopped {
            return Err(Error::SpaceClosed);
        }
        if identity.device_id != self.organizer_device_id {
            return Err(Error::UnauthorizedRole);
        }
        self.metrics.document_loads += 1;
        let doc = SharedSpaceAccessController::new(store).authorized_document(
            &self.space_id,
            &identity.device_id,
            now_ms,
        )?;
        if doc.space.organizer_device_id != identity.device_id {
            return Err(Error::UnauthorizedRole);
        }
        let index = std::sync::Arc::new(SpaceFileCatalogIndex::from_document(
            &doc,
            doc.space.state == super::models::SpaceState::Closed,
        ));
        Ok(index)
    }

    fn ensure_index(
        &mut self,
        store: &SharedSpaceStore,
        identity: &SpaceDeviceIdentity,
        now_ms: i64,
    ) -> Result<std::sync::Arc<super::availability::SpaceFileCatalogIndex>, Error> {
        if let Some(ref index) = self.cached_index {
            let expired = index.space.expires_at_ms.is_some_and(|exp| now_ms >= exp);
            if !expired {
                return Ok(std::sync::Arc::clone(index));
            }
        }
        let index = self.load_index(store, identity, now_ms)?;
        self.cached_generation = Some(index.space.access_generation);
        self.cached_index = Some(std::sync::Arc::clone(&index));
        Ok(index)
    }

    fn rebuild_all_public_entries(&mut self, index: &super::availability::SpaceFileCatalogIndex, now_ms: i64) {
        let mut next = std::collections::HashMap::with_capacity(index.file_item_ids.len());
        let evaluated = self.tracker.evaluate_all_files(
            index,
            &self.organizer_device_id,
            None,
            None,
            now_ms,
        );
        for item_id in &index.file_item_ids {
            let Some(item) = index.items_by_id.get(item_id) else {
                continue;
            };
            let Some(res) = evaluated.get(item_id) else {
                continue;
            };
            if let Some(entry) = HostFileStatusPublicEntry::from_item_resolution(item, res) {
                next.insert(item_id.clone(), entry);
            }
        }
        self.last_public_entries = next;
    }

    fn evaluate_and_diff_items(
        &mut self,
        index: &super::availability::SpaceFileCatalogIndex,
        item_ids: &[String],
        now_ms: i64,
    ) -> (Vec<HostFileStatusPublicEntry>, Vec<String>) {
        let mut changed = Vec::new();
        let mut removed = Vec::new();
        let mut seen = std::collections::HashSet::new();
        for item_id in item_ids {
            if !seen.insert(item_id.as_str()) {
                continue;
            }
            let Some(item) = index.items_by_id.get(item_id) else {
                if self.last_public_entries.remove(item_id).is_some() {
                    removed.push(item_id.clone());
                }
                continue;
            };
            if item.kind != super::models::SpaceItemKind::File {
                if self.last_public_entries.remove(item_id).is_some() {
                    removed.push(item_id.clone());
                }
                continue;
            }
            let res = self.tracker.evaluate(
                item_id,
                index,
                &self.organizer_device_id,
                None,
                None,
                now_ms,
            );
            let Some(entry) = HostFileStatusPublicEntry::from_item_resolution(item, &res) else {
                if self.last_public_entries.remove(item_id).is_some() {
                    removed.push(item_id.clone());
                }
                continue;
            };
            if self.last_public_entries.get(item_id) != Some(&entry) {
                self.last_public_entries.insert(item_id.clone(), entry.clone());
                changed.push(entry);
            }
        }
        (changed, removed)
    }

    pub fn sync_catalog(
        &mut self,
        store: &SharedSpaceStore,
        identity: &SpaceDeviceIdentity,
        force_generation_reset: bool,
        now_ms: i64,
    ) -> Result<HostFileStatusSyncResult, Error> {
        let prev_gen = self.cached_generation;
        let index = self.load_index(store, identity, now_ms)?;
        let new_gen = index.space.access_generation;
        let generation_changed =
            force_generation_reset || prev_gen.is_some_and(|g| g != new_gen);
        self.cached_generation = Some(new_gen);
        self.cached_index = Some(std::sync::Arc::clone(&index));

        if generation_changed || prev_gen.is_none() || self.organizer_check_session_id.is_none() {
            if generation_changed {
                let old_peers: Vec<(String, String)> = self
                    .peers
                    .drain()
                    .map(|(pid, b)| (pid, b.check_session_id))
                    .collect();
                for (pid, conn_id) in old_peers {
                    self.tracker.mark_owner_disconnected(&pid, Some(&conn_id));
                }
            }
            self.ensure_organizer_check_session(new_gen, now_ms);
            self.rebuild_all_public_entries(&index, now_ms);
            let new_org_ids = index
                .file_item_ids_by_owner
                .get(&self.organizer_device_id)
                .cloned()
                .unwrap_or_default();
            return Ok(HostFileStatusSyncResult {
                access_generation: new_gen.to_string(),
                generation_changed: generation_changed || prev_gen.is_none(),
                changed_entries: Vec::new(),
                removed_item_ids: Vec::new(),
                snapshot_entries: self.all_public_entries(),
                new_organizer_item_ids: new_org_ids,
                metrics: self.metrics(),
            });
        }

        // Same generation: compute diff strictly for files that changed or were removed.
        let curr_ids: std::collections::HashSet<&String> = index.file_item_ids.iter().collect();
        let mut removed: Vec<String> = self
            .last_public_entries
            .keys()
            .filter(|id| !curr_ids.contains(*id))
            .cloned()
            .collect();
        removed.sort();
        for id in &removed {
            self.last_public_entries.remove(id);
        }

        let mut changed = Vec::new();
        let mut new_org_ids = Vec::new();
        let evaluated = self.tracker.evaluate_all_files(
            &index,
            &self.organizer_device_id,
            None,
            None,
            now_ms,
        );
        for item_id in &index.file_item_ids {
            let Some(item) = index.items_by_id.get(item_id) else {
                continue;
            };
            let Some(res) = evaluated.get(item_id) else {
                continue;
            };
            let Some(entry) = HostFileStatusPublicEntry::from_item_resolution(item, res) else {
                continue;
            };
            if self.last_public_entries.get(item_id) != Some(&entry) {
                self.last_public_entries.insert(item_id.clone(), entry.clone());
                changed.push(entry);
                if item.author_device_id == self.organizer_device_id
                    && item
                        .file
                        .as_ref()
                        .is_some_and(|f| {
                            f.source_device_id == self.organizer_device_id
                                && f.availability == super::models::SpaceFileAvailability::Available
                        })
                    && res.verification_state
                        == super::availability::SpaceFileVerificationState::Pending
                {
                    new_org_ids.push(item_id.clone());
                }
            }
        }

        Ok(HostFileStatusSyncResult {
            access_generation: new_gen.to_string(),
            generation_changed: false,
            changed_entries: changed,
            removed_item_ids: removed,
            snapshot_entries: Vec::new(),
            new_organizer_item_ids: new_org_ids,
            metrics: self.metrics(),
        })
    }

    #[allow(clippy::too_many_arguments)]
    pub fn subscribe_peer(
        &mut self,
        store: &SharedSpaceStore,
        identity: &SpaceDeviceIdentity,
        peer_id: &str,
        peer_key: &str,
        connection_binding: &str,
        requested_generation: &str,
        now_ms: i64,
    ) -> Result<HostFileStatusSubscribeResult, Error> {
        let req_gen = parse_canonical_u64_min(requested_generation, 0)
            .ok_or(Error::UnauthorizedRole)?;
        let mut index = self.ensure_index(store, identity, now_ms)?;
        if check_channel_indexed(&index, identity, &self.space_id, peer_id, peer_key).is_err()
            || req_gen != index.space.access_generation
        {
            let _ = self.sync_catalog(store, identity, false, now_ms)?;
            index = self.ensure_index(store, identity, now_ms)?;
        }
        check_channel_indexed(&index, identity, &self.space_id, peer_id, peer_key)?;
        if req_gen != index.space.access_generation {
            return Err(Error::UnauthorizedRole);
        }

        let reuse = self.peers.get(peer_id).and_then(|b| {
            (b.connection_binding == connection_binding
                && b.peer_key == peer_key
                && b.access_generation == index.space.access_generation)
                .then(|| b.check_session_id.clone())
        });

        let (check_session_id, is_new_owner_session) = if let Some(existing) = reuse {
            (existing, false)
        } else {
            if let Some(old) = self.peers.remove(peer_id) {
                self.tracker
                    .mark_owner_disconnected(peer_id, Some(&old.check_session_id));
            }
            let session_id = self.allocate_check_session_id("fchk", Some(connection_binding));
            self.peers.insert(
                peer_id.to_string(),
                PeerFileStatusBinding {
                    connection_binding: connection_binding.to_string(),
                    peer_key: peer_key.to_string(),
                    check_session_id: session_id.clone(),
                    access_generation: index.space.access_generation,
                },
            );
            self.tracker.mark_owner_connected(
                peer_id,
                &session_id,
                index.space.access_generation,
                now_ms,
            );
            (session_id, true)
        };

        let owner_changed_entries = if is_new_owner_session {
            let owned = index
                .file_item_ids_by_owner
                .get(peer_id)
                .cloned()
                .unwrap_or_default();
            if owned.is_empty() {
                Vec::new()
            } else {
                let (changed, _) = self.evaluate_and_diff_items(&index, &owned, now_ms);
                changed
            }
        } else {
            Vec::new()
        };

        Ok(HostFileStatusSubscribeResult {
            access_generation: index.space.access_generation.to_string(),
            check_session_id,
            is_new_owner_session,
            owner_changed_entries,
            snapshot_entries: self.all_public_entries(),
            metrics: self.metrics(),
        })
    }

    pub fn disconnect_peer(
        &mut self,
        peer_id: &str,
        connection_binding: &str,
        now_ms: i64,
    ) -> HostFileStatusDeltaResult {
        let generation = self.cached_generation.unwrap_or(0);
        let Some(existing) = self.peers.get(peer_id) else {
            return HostFileStatusDeltaResult {
                access_generation: generation.to_string(),
                changed_entries: Vec::new(),
                removed_item_ids: Vec::new(),
                metrics: self.metrics(),
            };
        };
        if existing.connection_binding != connection_binding {
            return HostFileStatusDeltaResult {
                access_generation: generation.to_string(),
                changed_entries: Vec::new(),
                removed_item_ids: Vec::new(),
                metrics: self.metrics(),
            };
        }
        let removed = self.peers.remove(peer_id).unwrap();
        self.tracker
            .mark_owner_disconnected(peer_id, Some(&removed.check_session_id));

        let Some(index) = self.cached_index.clone() else {
            return HostFileStatusDeltaResult {
                access_generation: generation.to_string(),
                changed_entries: Vec::new(),
                removed_item_ids: Vec::new(),
                metrics: self.metrics(),
            };
        };
        let owned = index
            .file_item_ids_by_owner
            .get(peer_id)
            .cloned()
            .unwrap_or_default();
        let (changed, removed_ids) = if owned.is_empty() {
            (Vec::new(), Vec::new())
        } else {
            self.evaluate_and_diff_items(&index, &owned, now_ms)
        };
        HostFileStatusDeltaResult {
            access_generation: index.space.access_generation.to_string(),
            changed_entries: changed,
            removed_item_ids: removed_ids,
            metrics: self.metrics(),
        }
    }

    #[allow(clippy::too_many_arguments)]
    pub fn apply_peer_reports(
        &mut self,
        store: &SharedSpaceStore,
        identity: &SpaceDeviceIdentity,
        peer_id: &str,
        peer_key: &str,
        connection_binding: &str,
        check_session_id: &str,
        access_generation: &str,
        reports: &[HostFileStatusPeerReportInput],
        now_ms: i64,
    ) -> HostFileStatusDeltaResult {
        use super::availability::{SpaceFileVerificationReport, SpaceVerificationApplyOutcome};

        let gen = match parse_canonical_u64_min(access_generation, 0) {
            Some(g) => g,
            None => {
                self.metrics.rejected_reports += 1;
                return HostFileStatusDeltaResult {
                    access_generation: self.cached_generation.unwrap_or(0).to_string(),
                    changed_entries: Vec::new(),
                    removed_item_ids: Vec::new(),
                    metrics: self.metrics(),
                };
            }
        };
        if reports.is_empty() || reports.len() > 128 {
            self.metrics.rejected_reports += 1;
            return HostFileStatusDeltaResult {
                access_generation: gen.to_string(),
                changed_entries: Vec::new(),
                removed_item_ids: Vec::new(),
                metrics: self.metrics(),
            };
        }
        let Ok(index) = self.ensure_index(store, identity, now_ms) else {
            self.metrics.rejected_reports += 1;
            return HostFileStatusDeltaResult {
                access_generation: gen.to_string(),
                changed_entries: Vec::new(),
                removed_item_ids: Vec::new(),
                metrics: self.metrics(),
            };
        };
        let valid_peer = check_channel_indexed(&index, identity, &self.space_id, peer_id, peer_key)
            .is_ok()
            && index.space.access_generation == gen
            && self.peers.get(peer_id).is_some_and(|b| {
                b.connection_binding == connection_binding
                    && b.peer_key == peer_key
                    && b.check_session_id == check_session_id
                    && b.access_generation == gen
            });
        if !valid_peer {
            self.metrics.rejected_reports += 1;
            return HostFileStatusDeltaResult {
                access_generation: index.space.access_generation.to_string(),
                changed_entries: Vec::new(),
                removed_item_ids: Vec::new(),
                metrics: self.metrics(),
            };
        }

        let mut accepted_ids = Vec::new();
        for item in reports {
            let Some(seq) = parse_canonical_u64_min(&item.check_sequence, 1) else {
                self.metrics.rejected_reports += 1;
                continue;
            };
            if item.checked_at_ms < 0 || item.checked_at_ms > MAX_FILE_STATUS_TIMESTAMP_MS {
                self.metrics.rejected_reports += 1;
                continue;
            }
            if let Some(ref fp) = item.binding_fingerprint {
                if !is_valid_sha256_lower(fp) {
                    self.metrics.rejected_reports += 1;
                    continue;
                }
            }
            let report = SpaceFileVerificationReport {
                space_id: index.space.space_id.clone(),
                item_id: item.item_id.clone(),
                owner_device_id: peer_id.to_string(),
                content_version: item.content_version.clone(),
                connection_id: check_session_id.to_string(),
                access_generation: gen,
                check_sequence: seq,
                health: item.health,
                checked_at_ms: item.checked_at_ms,
                binding_fingerprint: item.binding_fingerprint.clone(),
            };
            match self
                .tracker
                .record_verification_result(report, peer_id, &index, None, now_ms)
            {
                SpaceVerificationApplyOutcome::Accepted(_) => {
                    self.metrics.accepted_reports += 1;
                    accepted_ids.push(item.item_id.clone());
                }
                SpaceVerificationApplyOutcome::Rejected(_) => {
                    self.metrics.rejected_reports += 1;
                }
            }
        }

        let (changed, removed) = if accepted_ids.is_empty() {
            (Vec::new(), Vec::new())
        } else {
            self.evaluate_and_diff_items(&index, &accepted_ids, now_ms)
        };
        HostFileStatusDeltaResult {
            access_generation: index.space.access_generation.to_string(),
            changed_entries: changed,
            removed_item_ids: removed,
            metrics: self.metrics(),
        }
    }

    #[allow(clippy::too_many_arguments)]
    pub fn apply_peer_invalidations(
        &mut self,
        store: &SharedSpaceStore,
        identity: &SpaceDeviceIdentity,
        peer_id: &str,
        peer_key: &str,
        connection_binding: &str,
        check_session_id: &str,
        access_generation: &str,
        items: &[HostFileStatusInvalidateInput],
        now_ms: i64,
    ) -> HostFileStatusDeltaResult {
        let gen = match parse_canonical_u64_min(access_generation, 0) {
            Some(g) => g,
            None => {
                self.metrics.rejected_reports += 1;
                return HostFileStatusDeltaResult {
                    access_generation: self.cached_generation.unwrap_or(0).to_string(),
                    changed_entries: Vec::new(),
                    removed_item_ids: Vec::new(),
                    metrics: self.metrics(),
                };
            }
        };
        if items.is_empty() || items.len() > 128 {
            self.metrics.rejected_reports += 1;
            return HostFileStatusDeltaResult {
                access_generation: gen.to_string(),
                changed_entries: Vec::new(),
                removed_item_ids: Vec::new(),
                metrics: self.metrics(),
            };
        }
        let Ok(index) = self.ensure_index(store, identity, now_ms) else {
            self.metrics.rejected_reports += 1;
            return HostFileStatusDeltaResult {
                access_generation: gen.to_string(),
                changed_entries: Vec::new(),
                removed_item_ids: Vec::new(),
                metrics: self.metrics(),
            };
        };
        let valid_peer = check_channel_indexed(&index, identity, &self.space_id, peer_id, peer_key)
            .is_ok()
            && index.space.access_generation == gen
            && self.peers.get(peer_id).is_some_and(|b| {
                b.connection_binding == connection_binding
                    && b.peer_key == peer_key
                    && b.check_session_id == check_session_id
                    && b.access_generation == gen
            });
        if !valid_peer {
            self.metrics.rejected_reports += 1;
            return HostFileStatusDeltaResult {
                access_generation: index.space.access_generation.to_string(),
                changed_entries: Vec::new(),
                removed_item_ids: Vec::new(),
                metrics: self.metrics(),
            };
        }

        let mut seen = std::collections::HashSet::new();
        let mut invalidated_ids = Vec::new();
        for inv in items {
            if !seen.insert(inv.item_id.as_str()) {
                self.metrics.rejected_reports += 1;
                continue;
            }
            let Some(min_seq) = parse_canonical_u64_min(&inv.min_check_sequence, 1) else {
                self.metrics.rejected_reports += 1;
                continue;
            };
            let is_owned = index.items_by_id.get(&inv.item_id).is_some_and(|item| {
                item.kind == super::models::SpaceItemKind::File
                    && !item.deleted
                    && item.author_device_id == peer_id
                    && item
                        .file
                        .as_ref()
                        .is_some_and(|f| f.source_device_id == peer_id)
            });
            if !is_owned {
                self.metrics.rejected_reports += 1;
                continue;
            }
            self.tracker
                .invalidate_binding_with_min_sequence(peer_id, &inv.item_id, Some(min_seq));
            invalidated_ids.push(inv.item_id.clone());
        }

        let (changed, removed) = if invalidated_ids.is_empty() {
            (Vec::new(), Vec::new())
        } else {
            self.evaluate_and_diff_items(&index, &invalidated_ids, now_ms)
        };
        HostFileStatusDeltaResult {
            access_generation: index.space.access_generation.to_string(),
            changed_entries: changed,
            removed_item_ids: removed,
            metrics: self.metrics(),
        }
    }

    pub fn invalidate_organizer_binding(
        &mut self,
        store: &SharedSpaceStore,
        identity: &SpaceDeviceIdentity,
        item_id: &str,
        now_ms: i64,
    ) -> HostFileStatusDeltaResult {
        if self.stopped {
            return HostFileStatusDeltaResult {
                access_generation: self.cached_generation.unwrap_or(0).to_string(),
                changed_entries: Vec::new(),
                removed_item_ids: Vec::new(),
                metrics: self.metrics(),
            };
        }
        let Ok(index) = self.ensure_index(store, identity, now_ms) else {
            return HostFileStatusDeltaResult {
                access_generation: self.cached_generation.unwrap_or(0).to_string(),
                changed_entries: Vec::new(),
                removed_item_ids: Vec::new(),
                metrics: self.metrics(),
            };
        };
        let is_org_file = index.items_by_id.get(item_id).is_some_and(|item| {
            item.kind == super::models::SpaceItemKind::File
                && !item.deleted
                && item.author_device_id == self.organizer_device_id
                && item
                    .file
                    .as_ref()
                    .is_some_and(|f| f.source_device_id == self.organizer_device_id)
        });
        if !is_org_file {
            return HostFileStatusDeltaResult {
                access_generation: index.space.access_generation.to_string(),
                changed_entries: Vec::new(),
                removed_item_ids: Vec::new(),
                metrics: self.metrics(),
            };
        }
        let next_seq = self
            .organizer_item_seq
            .get(item_id)
            .copied()
            .unwrap_or(0)
            .saturating_add(1);
        self.organizer_item_seq.insert(item_id.to_string(), next_seq);
        let next_epoch = self
            .organizer_item_epoch
            .get(item_id)
            .copied()
            .unwrap_or(0)
            .saturating_add(1);
        self.organizer_item_epoch
            .insert(item_id.to_string(), next_epoch);
        self.tracker.invalidate_binding_with_min_sequence(
            &self.organizer_device_id,
            item_id,
            Some(next_seq),
        );
        let (changed, removed) = self.evaluate_and_diff_items(&index, &[item_id.to_string()], now_ms);
        HostFileStatusDeltaResult {
            access_generation: index.space.access_generation.to_string(),
            changed_entries: changed,
            removed_item_ids: removed,
            metrics: self.metrics(),
        }
    }

    pub fn begin_organizer_reverify(
        &mut self,
        store: &SharedSpaceStore,
        identity: &SpaceDeviceIdentity,
        item_ids: Option<&[String]>,
        now_ms: i64,
    ) -> Result<HostOrganizerReverifyBatch, Error> {
        if self.stopped || !self.tracker.is_organizer_online() {
            return Err(Error::SpaceClosed);
        }
        let index = self.ensure_index(store, identity, now_ms)?;
        let generation = index.space.access_generation;
        let session_id = self.ensure_organizer_check_session(generation, now_ms);

        let target_ids: Vec<String> = match item_ids {
            Some(list) => list.to_vec(),
            None => index
                .file_item_ids_by_owner
                .get(&self.organizer_device_id)
                .cloned()
                .unwrap_or_default(),
        };

        let mut jobs = Vec::new();
        let mut invalidated_ids = Vec::new();
        let mut seen = std::collections::HashSet::new();
        for item_id in target_ids {
            if !seen.insert(item_id.clone()) {
                continue;
            }
            let Some(item) = index.items_by_id.get(&item_id) else {
                continue;
            };
            let Some(file) = item.file.as_ref() else {
                continue;
            };
            if item.kind != super::models::SpaceItemKind::File
                || item.deleted
                || item.author_device_id != self.organizer_device_id
                || file.source_device_id != self.organizer_device_id
                || file.availability != super::models::SpaceFileAvailability::Available
                || file.content_version.is_empty()
            {
                continue;
            }
            let next_seq = self
                .organizer_item_seq
                .get(&item_id)
                .copied()
                .unwrap_or(0)
                .saturating_add(1);
            self.organizer_item_seq.insert(item_id.clone(), next_seq);
            let next_epoch = self
                .organizer_item_epoch
                .get(&item_id)
                .copied()
                .unwrap_or(0)
                .saturating_add(1);
            self.organizer_item_epoch
                .insert(item_id.clone(), next_epoch);
            self.tracker.invalidate_binding_with_min_sequence(
                &self.organizer_device_id,
                &item_id,
                Some(next_seq),
            );
            invalidated_ids.push(item_id.clone());
            jobs.push(HostOrganizerVerifyJob {
                item: item.clone(),
                check_sequence: next_seq,
                epoch: next_epoch,
            });
        }

        let (invalidated_entries, _) = if invalidated_ids.is_empty() {
            (Vec::new(), Vec::new())
        } else {
            self.evaluate_and_diff_items(&index, &invalidated_ids, now_ms)
        };

        Ok(HostOrganizerReverifyBatch {
            space_id: self.space_id.clone(),
            host_session_id: self.host_session_id.clone(),
            organizer_device_id: self.organizer_device_id.clone(),
            check_session_id: session_id,
            access_generation: generation,
            jobs,
            invalidated_entries,
        })
    }

    pub fn commit_organizer_reverify(
        &mut self,
        batch: &HostOrganizerReverifyBatch,
        outcomes: &[HostOrganizerVerifyOutcome],
        now_ms: i64,
    ) -> HostFileStatusDeltaResult {
        use super::availability::SpaceVerificationApplyOutcome;

        if self.stopped
            || !self.tracker.is_organizer_online()
            || batch.host_session_id != self.host_session_id
            || batch.space_id != self.space_id
            || self.organizer_check_session_id.as_deref() != Some(batch.check_session_id.as_str())
        {
            return HostFileStatusDeltaResult {
                access_generation: self.cached_generation.unwrap_or(0).to_string(),
                changed_entries: Vec::new(),
                removed_item_ids: Vec::new(),
                metrics: self.metrics(),
            };
        }
        let Some(index) = self.cached_index.clone() else {
            return HostFileStatusDeltaResult {
                access_generation: self.cached_generation.unwrap_or(0).to_string(),
                changed_entries: Vec::new(),
                removed_item_ids: Vec::new(),
                metrics: self.metrics(),
            };
        };
        if index.space.access_generation != batch.access_generation {
            return HostFileStatusDeltaResult {
                access_generation: index.space.access_generation.to_string(),
                changed_entries: Vec::new(),
                removed_item_ids: Vec::new(),
                metrics: self.metrics(),
            };
        }

        let mut accepted_ids = Vec::new();
        for outcome in outcomes {
            if self.organizer_item_epoch.get(&outcome.item_id).copied() != Some(outcome.epoch) {
                continue;
            }
            let Some(live_item) = index.items_by_id.get(&outcome.item_id) else {
                continue;
            };
            let Some(live_file) = live_item.file.as_ref() else {
                continue;
            };
            if live_item.deleted
                || live_item.author_device_id != self.organizer_device_id
                || live_file.source_device_id != self.organizer_device_id
                || live_file.content_version != outcome.report.content_version
                || live_file.availability != super::models::SpaceFileAvailability::Available
            {
                continue;
            }
            match self.tracker.record_verification_result(
                outcome.report.clone(),
                &self.organizer_device_id,
                &index,
                outcome.expected_binding_fingerprint.as_deref(),
                now_ms,
            ) {
                SpaceVerificationApplyOutcome::Accepted(_) => {
                    self.metrics.accepted_reports += 1;
                    accepted_ids.push(outcome.item_id.clone());
                }
                SpaceVerificationApplyOutcome::Rejected(_) => {
                    self.metrics.rejected_reports += 1;
                }
            }
        }

        let (changed, removed) = if accepted_ids.is_empty() {
            (Vec::new(), Vec::new())
        } else {
            self.evaluate_and_diff_items(&index, &accepted_ids, now_ms)
        };
        HostFileStatusDeltaResult {
            access_generation: index.space.access_generation.to_string(),
            changed_entries: changed,
            removed_item_ids: removed,
            metrics: self.metrics(),
        }
    }

    pub fn close(&mut self) {
        self.stopped = true;
        self.tracker.set_organizer_online(false);
        if let Some(org_session) = self.organizer_check_session_id.take() {
            self.tracker
                .mark_owner_disconnected(&self.organizer_device_id, Some(&org_session));
        }
        let peers: Vec<(String, String)> = self
            .peers
            .drain()
            .map(|(pid, b)| (pid, b.check_session_id))
            .collect();
        for (pid, conn_id) in peers {
            self.tracker.mark_owner_disconnected(&pid, Some(&conn_id));
        }
        self.organizer_verify_generation = None;
        self.organizer_item_epoch.clear();
        self.organizer_item_seq.clear();
        self.last_public_entries.clear();
    }

    /// Read-only download readiness evaluation for future S4.3 integration.
    /// Fails closed if stopped or organizer offline even if `organizer_online == Some(true)`.
    pub fn prepare_file_download(
        &self,
        item_id: &str,
        requester_device_id: &str,
        organizer_online: Option<bool>,
        expected_binding_id: Option<&str>,
        now_ms: i64,
    ) -> super::availability::SpaceFileAvailabilityResolution {
        use super::availability::{
            SpaceFileAvailabilityReason, SpaceFileAvailabilityResolution,
            SpaceFileVerificationState,
        };
        if self.stopped || !self.tracker.is_organizer_online() || organizer_online == Some(false) {
            return SpaceFileAvailabilityResolution {
                effective_availability: Some(super::models::SpaceFileAvailability::OrganizerOffline),
                verification_state: SpaceFileVerificationState::NotApplicable,
                failed_health: None,
                reason: SpaceFileAvailabilityReason::OrganizerOffline,
                can_request_download: false,
            };
        }
        let Some(ref index) = self.cached_index else {
            return SpaceFileAvailabilityResolution {
                effective_availability: Some(super::models::SpaceFileAvailability::OrganizerOffline),
                verification_state: SpaceFileVerificationState::NotApplicable,
                failed_health: None,
                reason: SpaceFileAvailabilityReason::OrganizerOffline,
                can_request_download: false,
            };
        };
        self.tracker.evaluate(
            item_id,
            index,
            requester_device_id,
            Some(self.tracker.is_organizer_online() && organizer_online != Some(false)),
            expected_binding_id,
            now_ms,
        )
    }

    /// Preserved S4.3 hook for issuing a verified transfer grant via `SharedSpaceTransferEngine`.
    /// Not exposed over the wire in S4.2b.
    #[allow(clippy::too_many_arguments)]
    pub fn issue_verified_transfer_grant(
        &self,
        store: &SharedSpaceStore,
        organizer_identity: &SpaceDeviceIdentity,
        item_id: &str,
        requester_device_id: &str,
        organizer_online: Option<bool>,
        expected_binding_id: Option<&str>,
        transfer_id: Option<&str>,
        now_ms: i64,
    ) -> Result<super::models::SpaceTransferGrant, super::transfer::SharedSpaceTransferError> {
        use super::transfer::{SharedSpaceTransferEngine, SharedSpaceTransferError};
        if self.stopped || !self.tracker.is_organizer_online() || organizer_online == Some(false) {
            return Err(SharedSpaceTransferError::ItemUnavailable(
                super::models::SpaceFileAvailability::OrganizerOffline,
            ));
        }
        if organizer_identity.device_id != self.organizer_device_id {
            return Err(SharedSpaceTransferError::Unauthorized("not_organizer".into()));
        }
        let engine = SharedSpaceTransferEngine::new(store);
        engine.issue_verified_transfer_grant(
            &self.space_id,
            item_id,
            requester_device_id,
            &self.tracker,
            Some(self.tracker.is_organizer_online() && organizer_online != Some(false)),
            expected_binding_id,
            transfer_id,
            organizer_identity,
            now_ms,
        )
    }
}

/// Runs organizer verification off the main thread with at most 4 concurrent streaming SHA-256 checks.
/// Loads local bindings ONCE per batch and never touches the filesystem for foreign-owned files.
pub async fn run_organizer_reverify_async(
    store: &SharedSpaceStore,
    file_source: std::sync::Arc<dyn super::availability::SpaceLocalFileSource>,
    batch: &HostOrganizerReverifyBatch,
    now_ms: i64,
) -> Vec<HostOrganizerVerifyOutcome> {
    use super::availability::{
        binding_fingerprint, verify_owned_original_async, SpaceFileVerificationReport,
        SpaceOwnerOriginalCheckOutcome,
    };
    use super::transfer::SharedSpaceBindingHealth;

    if batch.jobs.is_empty() {
        return Vec::new();
    }
    let bindings_list = store.load_local_bindings(&batch.space_id).unwrap_or_default();
    let mut bindings_map: std::collections::HashMap<String, super::models::SpaceLocalFileBinding> =
        std::collections::HashMap::with_capacity(bindings_list.len());
    for b in bindings_list {
        if b.space_id == batch.space_id {
            bindings_map.insert(b.item_id.clone(), b);
        }
    }
    let bindings_arc = std::sync::Arc::new(bindings_map);

    let mut handles = Vec::with_capacity(batch.jobs.len());
    for job in &batch.jobs {
        let src = std::sync::Arc::clone(&file_source);
        let bmap = std::sync::Arc::clone(&bindings_arc);
        let space_id = batch.space_id.clone();
        let org_id = batch.organizer_device_id.clone();
        let session_id = batch.check_session_id.clone();
        let gen = batch.access_generation;
        let item = job.item.clone();
        let check_seq = job.check_sequence;
        let epoch = job.epoch;

        handles.push(tokio::spawn(async move {
            let _permit = OWNER_VERIFICATION_SLOTS.acquire().await.ok()?;
            let content_version = item
                .file
                .as_ref()
                .map(|f| f.content_version.clone())
                .unwrap_or_default();
            let Some(binding) = bmap.get(&item.item_id).cloned() else {
                return Some(HostOrganizerVerifyOutcome {
                    item_id: item.item_id.clone(),
                    epoch,
                    report: SpaceFileVerificationReport {
                        space_id,
                        item_id: item.item_id,
                        owner_device_id: org_id,
                        content_version,
                        connection_id: session_id,
                        access_generation: gen,
                        check_sequence: check_seq,
                        health: SharedSpaceBindingHealth::FileMoved,
                        checked_at_ms: now_ms,
                        binding_fingerprint: None,
                    },
                    expected_binding_fingerprint: None,
                });
            };
            let expected_fp = binding_fingerprint(&binding);
            let res = verify_owned_original_async(
                space_id.clone(),
                item.clone(),
                org_id.clone(),
                binding,
                session_id.clone(),
                gen,
                check_seq,
                None,
                now_ms,
                src,
            )
            .await;
            let report = match res {
                Ok(SpaceOwnerOriginalCheckOutcome::Checked { report, .. }) => report,
                _ => SpaceFileVerificationReport {
                    space_id,
                    item_id: item.item_id.clone(),
                    owner_device_id: org_id,
                    content_version,
                    connection_id: session_id,
                    access_generation: gen,
                    check_sequence: check_seq,
                    health: SharedSpaceBindingHealth::FileMoved,
                    checked_at_ms: now_ms,
                    binding_fingerprint: Some(expected_fp.clone()),
                },
            };
            Some(HostOrganizerVerifyOutcome {
                item_id: item.item_id,
                epoch,
                report,
                expected_binding_fingerprint: Some(expected_fp),
            })
        }));
    }

    let mut outcomes = Vec::with_capacity(handles.len());
    for handle in handles {
        if let Ok(Some(outcome)) = handle.await {
            outcomes.push(outcome);
        }
    }
    outcomes
}

/// Returns privacy-safe `item_id -> binding_fingerprint` for trusted local bindings.
/// Propagates store read/parse errors and enforces batch size <= 128 when `item_ids` is set.
/// Never exposes local paths, volume identifiers, volume names, or bookmarks.
pub fn try_local_binding_fingerprints(
    store: &SharedSpaceStore,
    space_id: &str,
    item_ids: Option<&[String]>,
) -> Result<std::collections::HashMap<String, String>, Error> {
    if let Some(list) = item_ids {
        if list.len() > 128 {
            return Err(Error::Store("Too many fingerprint items requested".into()));
        }
    }
    let bindings = store
        .load_local_bindings(space_id)
        .map_err(|e| Error::Store(e.to_string()))?;
    let filter: Option<std::collections::HashSet<&str>> =
        item_ids.map(|list| list.iter().map(|s| s.as_str()).collect());
    let mut out = std::collections::HashMap::new();
    for binding in bindings {
        if binding.space_id != space_id {
            continue;
        }
        if let Some(ref set) = filter {
            if !set.contains(binding.item_id.as_str()) {
                continue;
            }
        }
        out.insert(
            binding.item_id.clone(),
            super::availability::binding_fingerprint(&binding),
        );
    }
    Ok(out)
}

/// Returns privacy-safe `item_id -> binding_fingerprint` for trusted local bindings.
/// Never exposes local paths, volume identifiers, volume names, or bookmarks.
pub fn local_binding_fingerprints(
    store: &SharedSpaceStore,
    space_id: &str,
    item_ids: Option<&[String]>,
) -> std::collections::HashMap<String, String> {
    try_local_binding_fingerprints(store, space_id, item_ids).unwrap_or_default()
}

/// Verifies guest-owned files using trusted local identity and bindings from Rust.
/// Never accepts filesystem paths from RTC or JS. Capped at 4 concurrent streaming SHA-256 checks
/// and batch size <= 128. Propagates store errors and verifies binding fingerprints after `await`.
#[allow(clippy::too_many_arguments)]
pub async fn verify_guest_owned_files_async(
    store: &SharedSpaceStore,
    identity: &SpaceDeviceIdentity,
    file_source: std::sync::Arc<dyn super::availability::SpaceLocalFileSource>,
    space_id: &str,
    access_generation: &str,
    check_session_id: &str,
    items: &[GuestOwnedVerifyItemInput],
    now_ms: i64,
) -> Result<Vec<GuestOwnedVerificationReport>, Error> {
    use super::availability::{
        binding_fingerprint, verify_owned_original_async, SpaceOwnerOriginalCheckOutcome,
    };
    use super::models::{
        validate_identifier, MembershipStatus, SpaceFileAvailability, SpaceFileMetadata,
        SpaceItem, SpaceItemKind, SpaceState,
    };
    use super::transfer::SharedSpaceBindingHealth;

    let gen = parse_canonical_u64_min(access_generation, 0).ok_or(Error::UnauthorizedRole)?;
    if validate_identifier(check_session_id, "check_session_id", 128).is_err()
        || check_session_id.trim().is_empty()
    {
        return Err(Error::Store("Invalid check_session_id".into()));
    }
    if items.is_empty() {
        return Ok(Vec::new());
    }
    if items.len() > 128 {
        return Err(Error::Store("Too many items to verify (max 128)".into()));
    }

    let mut seen_ids = std::collections::HashSet::with_capacity(items.len());
    for input in items {
        if validate_identifier(&input.item_id, "item_id", 128).is_err()
            || input.item_id.trim().is_empty()
        {
            return Err(Error::Store("Invalid item_id".into()));
        }
        if !seen_ids.insert(input.item_id.as_str()) {
            return Err(Error::Store("Duplicate item_id in batch".into()));
        }
    }

    let bindings_list = store
        .load_local_bindings(space_id)
        .map_err(|e| Error::Store(e.to_string()))?;
    let mut bindings_map: std::collections::HashMap<String, super::models::SpaceLocalFileBinding> =
        std::collections::HashMap::with_capacity(bindings_list.len());
    for b in bindings_list {
        if b.space_id == space_id {
            bindings_map.insert(b.item_id.clone(), b);
        }
    }
    let bindings_arc = std::sync::Arc::new(bindings_map);

    // Load optional trusted local space document ONCE per batch.
    let doc_opt = store
        .load_space_document(space_id)
        .map_err(|e| Error::Store(e.to_string()))?;
    let mut trusted_doc_items: Option<std::collections::HashMap<String, super::models::SpaceItem>> =
        None;
    if let Some(doc) = doc_opt {
        if doc.space.space_id != space_id
            || doc.space.state != SpaceState::Active
            || doc.space.expires_at_ms.is_some_and(|exp| now_ms >= exp)
        {
            return Err(Error::UnauthorizedRole);
        }
        let local_pub = identity.public_key_b64();
        let authorized = doc.members.iter().any(|m| {
            m.device_id == identity.device_id
                && m.public_key_b64 == local_pub
                && m.status == MembershipStatus::Approved
                && m.access_generation == gen
                && doc.space.access_generation == gen
        });
        if !authorized {
            return Err(Error::UnauthorizedRole);
        }
        let mut by_id = std::collections::HashMap::with_capacity(doc.items.len());
        for item in doc.items {
            by_id.insert(item.item_id.clone(), item);
        }
        trusted_doc_items = Some(by_id);
    }

    let safe_now = now_ms.clamp(0, MAX_FILE_STATUS_TIMESTAMP_MS);
    let mut initial_fps: std::collections::HashMap<String, String> =
        std::collections::HashMap::with_capacity(items.len());
    let mut requested_ids = Vec::with_capacity(items.len());
    let mut handles = Vec::with_capacity(items.len());
    let mut immediate_reports: Vec<GuestOwnedVerificationReport> = Vec::new();

    for input in items {
        let Some(check_seq) = parse_canonical_u64_min(&input.check_sequence, 1) else {
            continue;
        };
        if input.content_version.trim().is_empty() {
            continue;
        }
        requested_ids.push(input.item_id.clone());

        let mut doc_sha256: Option<String> = None;
        if let Some(ref by_id) = trusted_doc_items {
            if let Some(doc_item) = by_id.get(&input.item_id) {
                let valid_owner = doc_item.kind == SpaceItemKind::File
                    && !doc_item.deleted
                    && doc_item.space_id == space_id
                    && doc_item.author_device_id == identity.device_id
                    && doc_item.file.as_ref().is_some_and(|f| {
                        f.source_device_id == identity.device_id
                            && f.availability == SpaceFileAvailability::Available
                    });
                if !valid_owner {
                    immediate_reports.push(GuestOwnedVerificationReport {
                        item_id: input.item_id.clone(),
                        content_version: input.content_version.clone(),
                        check_sequence: check_seq.to_string(),
                        health: SharedSpaceBindingHealth::AccessDenied,
                        checked_at_ms: safe_now,
                        binding_fingerprint: None,
                    });
                    continue;
                }
                let file_meta = doc_item.file.as_ref().unwrap();
                if file_meta.content_version != input.content_version
                    || file_meta.size_bytes != input.size_bytes
                {
                    immediate_reports.push(GuestOwnedVerificationReport {
                        item_id: input.item_id.clone(),
                        content_version: input.content_version.clone(),
                        check_sequence: check_seq.to_string(),
                        health: SharedSpaceBindingHealth::VersionChanged,
                        checked_at_ms: safe_now,
                        binding_fingerprint: bindings_arc
                            .get(&input.item_id)
                            .map(binding_fingerprint),
                    });
                    continue;
                }
                doc_sha256 = file_meta.sha256_hex.clone();
            }
        }

        if let Some(b) = bindings_arc.get(&input.item_id) {
            initial_fps.insert(input.item_id.clone(), binding_fingerprint(b));
        }

        let src = std::sync::Arc::clone(&file_source);
        let bmap = std::sync::Arc::clone(&bindings_arc);
        let sp_id = space_id.to_string();
        let dev_id = identity.device_id.clone();
        let session_id = check_session_id.to_string();
        let item_id = input.item_id.clone();
        let cv = input.content_version.clone();
        let sz = input.size_bytes;
        let rev = input
            .item_revision
            .as_deref()
            .and_then(|r| parse_canonical_u64_min(r, 0))
            .unwrap_or(0);

        handles.push(tokio::spawn(async move {
            let _permit = OWNER_VERIFICATION_SLOTS.acquire().await.ok()?;
            let Some(binding) = bmap.get(&item_id).cloned() else {
                return Some(GuestOwnedVerificationReport {
                    item_id,
                    content_version: cv,
                    check_sequence: check_seq.to_string(),
                    health: SharedSpaceBindingHealth::FileMoved,
                    checked_at_ms: safe_now,
                    binding_fingerprint: None,
                });
            };
            if binding.verified_content_version.trim().is_empty() {
                return Some(GuestOwnedVerificationReport {
                    item_id,
                    content_version: cv,
                    check_sequence: check_seq.to_string(),
                    health: SharedSpaceBindingHealth::VersionChanged,
                    checked_at_ms: safe_now,
                    binding_fingerprint: Some(binding_fingerprint(&binding)),
                });
            }
            let item_obj = SpaceItem {
                item_id: item_id.clone(),
                space_id: sp_id.clone(),
                kind: SpaceItemKind::File,
                author_device_id: dev_id.clone(),
                parent_folder_id: None,
                zone_id: None,
                title: item_id.clone(),
                note_text: None,
                link_url: None,
                file: Some(SpaceFileMetadata {
                    source_device_id: dev_id.clone(),
                    display_name: item_id.clone(),
                    relative_path: item_id.clone(),
                    size_bytes: sz,
                    mime_type: "application/octet-stream".into(),
                    content_version: cv.clone(),
                    sha256_hex: doc_sha256,
                    availability: SpaceFileAvailability::Available,
                    thumbnail_ref: None,
                    thumbnail_width: None,
                    thumbnail_height: None,
                    thumbnail_bytes: None,
                }),
                board_position: None,
                revision: rev,
                created_at_ms: safe_now,
                updated_at_ms: safe_now,
                deleted: false,
            };
            let res = verify_owned_original_async(
                sp_id,
                item_obj,
                dev_id,
                binding,
                session_id,
                gen,
                check_seq,
                None,
                safe_now,
                src,
            )
            .await;
            let (health, fp) = match res {
                Ok(SpaceOwnerOriginalCheckOutcome::Checked { report, .. }) => {
                    (report.health, report.binding_fingerprint)
                }
                _ => (SharedSpaceBindingHealth::FileMoved, None),
            };
            Some(GuestOwnedVerificationReport {
                item_id,
                content_version: cv,
                check_sequence: check_seq.to_string(),
                health,
                checked_at_ms: safe_now,
                binding_fingerprint: fp,
            })
        }));
    }

    let mut reports = Vec::with_capacity(immediate_reports.len() + handles.len());
    reports.extend(immediate_reports);
    for handle in handles {
        if let Ok(Some(report)) = handle.await {
            reports.push(report);
        }
    }

    // Re-read fingerprints AFTER await and fail closed on store read error or fingerprint drift.
    let current_fps = try_local_binding_fingerprints(store, space_id, Some(&requested_ids))?;
    reports.retain(|report| {
        if report.health != SharedSpaceBindingHealth::Available {
            return true;
        }
        let Some(initial_fp) = initial_fps.get(&report.item_id) else {
            return false;
        };
        let Some(current_fp) = current_fps.get(&report.item_id) else {
            return false;
        };
        current_fp == initial_fp && report.binding_fingerprint.as_deref() == Some(current_fp.as_str())
    });

    Ok(reports)
}
