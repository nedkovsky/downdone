//! DEV-only direct link commands. Never accept arbitrary bytes to sign.
use super::*;
use downdone_core::spaces::{
    crypto::verify_transfer_grant_default, models::validate_identifier, SpaceFileCatalogIndex,
    SpaceGrantReplayGuard, SpaceTransferGrant,
};
use std::collections::BTreeMap;

type Wire = BTreeMap<String, String>;
fn denied() -> CommandError {
    err("spaces", "Direct transfer denied")
}

fn decimal<T: std::str::FromStr + ToString>(s: &str) -> Result<T, CommandError> {
    let v = s.parse::<T>().map_err(|_| denied())?;
    if v.to_string() != s || s.starts_with('-') {
        return Err(denied());
    }
    Ok(v)
}

fn wire(g: &SpaceTransferGrant) -> Wire {
    [
        ("grant_id", g.grant_id.clone()),
        ("space_id", g.space_id.clone()),
        ("access_generation", g.access_generation.to_string()),
        ("organizer_device_id", g.organizer_device_id.clone()),
        ("owner_device_id", g.owner_device_id.clone()),
        ("requester_device_id", g.requester_device_id.clone()),
        ("item_id", g.item_id.clone()),
        ("content_version", g.content_version.clone()),
        ("transfer_id", g.transfer_id.clone()),
        ("issued_at_ms", g.issued_at_ms.to_string()),
        ("expires_at_ms", g.expires_at_ms.to_string()),
        ("signature_b64", g.signature_b64.clone()),
    ]
    .into_iter()
    .map(|(k, v)| (k.to_string(), v))
    .collect()
}

fn parse(w: &Wire) -> Result<SpaceTransferGrant, CommandError> {
    if w.len() != 12 {
        return Err(denied());
    }
    let field = |name: &str| -> Result<String, CommandError> {
        let v = w.get(name).ok_or_else(denied)?;
        if v.trim().is_empty()
            || v.contains(['/', '\\'])
            || validate_identifier(v, name, if name == "content_version" { 256 } else { 128 })
                .is_err()
        {
            return Err(denied());
        }
        Ok(v.clone())
    };
    Ok(SpaceTransferGrant {
        grant_id: field("grant_id")?,
        space_id: field("space_id")?,
        access_generation: decimal(&field("access_generation")?)?,
        organizer_device_id: field("organizer_device_id")?,
        owner_device_id: field("owner_device_id")?,
        requester_device_id: field("requester_device_id")?,
        item_id: field("item_id")?,
        content_version: field("content_version")?,
        transfer_id: field("transfer_id")?,
        issued_at_ms: decimal(&field("issued_at_ms")?)?,
        expires_at_ms: decimal(&field("expires_at_ms")?)?,
        signature_b64: field("signature_b64")?,
    })
}

fn active_host(
    state: &AppState,
    space: &str,
    session: &str,
) -> Result<Arc<std::sync::Mutex<host::HostFileStatusSession>>, CommandError> {
    if !state
        .shared_spaces_active_hosts
        .lock()
        .map_err(|_| denied())?
        .get(space)
        .is_some_and(|id| id == session)
    {
        return Err(denied());
    }
    get_matching_file_status_session(&state.shared_spaces_file_status_sessions, space, session)
}

fn current_document(
    state: &AppState,
    space: &str,
    now: i64,
) -> Result<SharedSpaceDocument, CommandError> {
    let doc = host::verify_organizer_document(
        &state.shared_spaces_store,
        &state.shared_spaces_identity,
        space,
    )
    .map_err(|_| denied())?;
    if doc.space.state != SpaceState::Active || doc.space.expires_at_ms.is_some_and(|t| t <= now) {
        return Err(denied());
    }
    Ok(doc)
}

#[tauri::command]
pub fn spaces_host_direct_owner(
    state: State<'_, Arc<AppState>>,
    space_id: String,
    host_session_id: String,
    item_id: String,
) -> Result<serde_json::Value, CommandError> {
    let active = active_host(&state, &space_id, &host_session_id)?;
    let host = active.lock().map_err(|_| denied())?;
    let doc = current_document(&state, &space_id, Utc::now().timestamp_millis())?;
    let file = doc
        .items
        .iter()
        .find(|i| i.item_id == item_id && i.kind == SpaceItemKind::File && !i.deleted)
        .and_then(|i| i.file.as_ref())
        .ok_or_else(denied)?;
    host.direct_peer_key(&file.source_device_id, doc.space.access_generation)
        .ok_or_else(denied)?;
    Ok(serde_json::json!({"ownerId":file.source_device_id}))
}

#[tauri::command]
#[allow(clippy::too_many_arguments)]
pub fn spaces_host_issue_direct_grant(
    state: State<'_, Arc<AppState>>,
    space_id: String,
    host_session_id: String,
    requester_id: String,
    owner_id: String,
    requester_key: String,
    owner_key: String,
    item_id: String,
    content_version: String,
    transfer_id: String,
    access_generation: String,
) -> Result<Wire, CommandError> {
    let generation = decimal::<u64>(&access_generation)?;
    let active = active_host(&state, &space_id, &host_session_id)?;
    let host = active.lock().map_err(|_| denied())?;
    if requester_id == owner_id
        || host.direct_peer_key(&requester_id, generation) != Some(&requester_key)
        || host.direct_peer_key(&owner_id, generation) != Some(&owner_key)
        || transfer_id.trim().is_empty()
        || transfer_id.contains(['/', '\\'])
        || validate_identifier(&transfer_id, "transfer_id", 128).is_err()
    {
        return Err(denied());
    }
    let now = Utc::now().timestamp_millis();
    let g = SharedSpaceTransferEngine::new(&state.shared_spaces_store)
        .issue_verified_grant_for_peers(
            &space_id,
            &item_id,
            &requester_id,
            host.tracker(),
            Some(true),
            None,
            Some(&transfer_id),
            &state.shared_spaces_identity,
            now,
            &[(&owner_id, &owner_key), (&requester_id, &requester_key)],
        )
        .map_err(|_| denied())?;
    if g.owner_device_id != owner_id
        || g.content_version != content_version
        || g.access_generation != generation
    {
        return Err(denied());
    }
    Ok(wire(&g))
}

fn check_signature(
    g: &SpaceTransferGrant,
    space: &str,
    organizer: &str,
    key: &str,
    generation: u64,
    now: i64,
) -> Result<(), CommandError> {
    if g.organizer_device_id != organizer || g.owner_device_id == g.requester_device_id {
        return Err(denied());
    }
    verify_transfer_grant_default(
        g,
        key,
        space,
        generation,
        &g.owner_device_id,
        &g.requester_device_id,
        &g.item_id,
        &g.content_version,
        now,
    )
    .map_err(|_| denied())
}

fn authorize(
    state: &AppState,
    space: &str,
    host_session: Option<&str>,
    guest_session: Option<&str>,
    g: &SpaceTransferGrant,
    now: i64,
) -> Result<(), CommandError> {
    let me = &state.shared_spaces_identity;
    let owner = me.device_id == g.owner_device_id;
    if !owner && me.device_id != g.requester_device_id {
        return Err(denied());
    }
    match (host_session, guest_session) {
        (Some(session), None) => {
            let active = active_host(state, space, session)?;
            let host = active.lock().map_err(|_| denied())?;
            let doc = current_document(state, space, now)?;
            check_signature(
                g,
                space,
                &me.device_id,
                &me.public_key_b64(),
                doc.space.access_generation,
                now,
            )?;
            let index = SpaceFileCatalogIndex::from_document(&doc, false);
            for peer in [&g.owner_device_id, &g.requester_device_id] {
                let key = host
                    .direct_peer_key(peer, g.access_generation)
                    .ok_or_else(denied)?;
                if !index
                    .members_by_id
                    .get(peer)
                    .is_some_and(|m| m.public_key_b64 == key)
                {
                    return Err(denied());
                }
            }
            if !index
                .items_by_id
                .get(&g.item_id)
                .and_then(|i| i.file.as_ref())
                .is_some_and(|f| {
                    f.source_device_id == g.owner_device_id
                        && f.content_version == g.content_version
                })
                || !host
                    .tracker()
                    .evaluate(
                        &g.item_id,
                        &index,
                        &g.requester_device_id,
                        Some(true),
                        None,
                        now,
                    )
                    .can_request_download
            {
                return Err(denied());
            }
        }
        (None, Some(session)) => {
            let store = &state.shared_spaces_store;
            let auth = state
                .shared_spaces_guest_sessions
                .authorize_file_status(store, me, session, space, None)
                .map_err(|_| denied())?;
            if !auth.answer_signed
                || (owner && auth.role != SpaceRole::Member)
                || store.is_closed_space(space).map_err(|_| denied())?
            {
                return Err(denied());
            }
            check_signature(
                g,
                space,
                &auth.organizer_device_id,
                &auth.organizer_public_key_b64,
                auth.access_generation.ok_or_else(denied)?,
                now,
            )?;
            if owner
                && !store
                    .load_local_bindings(space)
                    .map_err(|_| denied())?
                    .iter()
                    .any(|b| {
                        b.space_id == space
                            && b.item_id == g.item_id
                            && b.verified_content_version == g.content_version
                    })
            {
                return Err(denied());
            }
        }
        _ => return Err(denied()),
    }
    Ok(())
}

fn signed_message(
    g: &SpaceTransferGrant,
    me: &str,
    kind: &str,
    payload: &str,
    mid: &str,
) -> Result<Vec<u8>, CommandError> {
    if payload.len() > 30_720
        || payload.contains('\0')
        || payload
            .split_whitespace()
            .any(|part| part.eq_ignore_ascii_case("relay"))
    {
        return Err(denied());
    }
    let uuid = |v: &str| v.len() == 36 && Uuid::parse_str(v).is_ok();
    let sdp = || {
        mid.is_empty()
            && payload.starts_with("v=0")
            && payload
                .lines()
                .any(|line| line.starts_with("a=fingerprint:sha-256 "))
    };
    let valid = match kind {
        "offer" => me == g.requester_device_id && sdp(),
        "answer" => me == g.owner_device_id && sdp(),
        "ice" => {
            payload.starts_with("candidate:")
                && payload.len() <= 2048
                && !payload.contains(['\n', '\r'])
                && (mid.is_empty() || validate_identifier(mid, "mid", 64).is_ok())
        }
        "proof" => uuid(payload) && uuid(mid) && payload != mid,
        _ => false,
    };
    if !valid {
        return Err(denied());
    }
    serde_json::to_vec(&[
        "dd-space-direct-v1",
        &g.signature_b64,
        me,
        kind,
        payload,
        mid,
    ])
    .map_err(|_| denied())
}

#[tauri::command]
#[allow(clippy::too_many_arguments)]
pub fn spaces_direct_sign(
    state: State<'_, Arc<AppState>>,
    space_id: String,
    host_session_id: Option<String>,
    guest_session_id: Option<String>,
    grant: Wire,
    kind: String,
    payload: String,
    mid: Option<String>,
) -> Result<String, CommandError> {
    let g = parse(&grant)?;
    let me = &state.shared_spaces_identity;
    let bytes = signed_message(
        &g,
        &me.device_id,
        &kind,
        &payload,
        mid.as_deref().unwrap_or(""),
    )?;
    authorize(
        &state,
        &space_id,
        host_session_id.as_deref(),
        guest_session_id.as_deref(),
        &g,
        Utc::now().timestamp_millis(),
    )?;
    me.sign(&bytes).map_err(|_| denied())
}

fn redeem(
    replay: &SpaceGrantReplayGuard,
    g: &SpaceTransferGrant,
    me: &str,
    peer: &str,
    now: i64,
) -> Result<(), CommandError> {
    if g.owner_device_id != me || g.requester_device_id != peer {
        return Err(denied());
    }
    replay.redeem(g, now).map_err(|_| denied())
}

#[tauri::command]
pub fn spaces_direct_redeem(
    state: State<'_, Arc<AppState>>,
    space_id: String,
    host_session_id: Option<String>,
    guest_session_id: Option<String>,
    grant: Wire,
    peer_device_id: String,
) -> Result<(), CommandError> {
    let g = parse(&grant)?;
    let now = Utc::now().timestamp_millis();
    authorize(
        &state,
        &space_id,
        host_session_id.as_deref(),
        guest_session_id.as_deref(),
        &g,
        now,
    )?;
    redeem(
        &state.shared_spaces_direct_replay,
        &g,
        &state.shared_spaces_identity.device_id,
        &peer_device_id,
        now,
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    fn signed(org: &SpaceDeviceIdentity) -> SpaceTransferGrant {
        org.sign_transfer_grant(SpaceTransferGrant {
            grant_id: "g-test".into(),
            space_id: "space".into(),
            access_generation: u64::MAX,
            organizer_device_id: org.device_id.clone(),
            owner_device_id: "owner".into(),
            requester_device_id: "requester".into(),
            item_id: "file".into(),
            content_version: "v-1".into(),
            transfer_id: "transfer".into(),
            issued_at_ms: 100,
            expires_at_ms: 200,
            signature_b64: String::new(),
        })
        .unwrap()
    }

    #[test]
    fn direct_wire_grant_requires_pinned_identity_generation_and_live_lease() {
        let org = SpaceDeviceIdentity::generate().unwrap();
        let grant = signed(&org);
        let mut dto = wire(&grant);
        let parsed = parse(&dto).unwrap();
        assert_eq!(grant, parsed);
        let verify = |g: &SpaceTransferGrant, key: &str, generation, now| {
            check_signature(g, "space", &org.device_id, key, generation, now)
        };
        let key = org.public_key_b64();
        assert!(verify(&parsed, &key, u64::MAX, 100).is_ok());
        assert!(verify(&parsed, &key, u64::MAX, 99).is_err());
        assert!(verify(&parsed, &key, u64::MAX, 200).is_err());
        assert!(verify(&parsed, &key, 0, 100).is_err());
        assert!(verify(
            &parsed,
            &SpaceDeviceIdentity::generate().unwrap().public_key_b64(),
            u64::MAX,
            100
        )
        .is_err());
        dto.insert("transfer_id".into(), "other".into());
        assert!(verify(&parse(&dto).unwrap(), &key, u64::MAX, 100).is_err());
        dto.insert("issued_at_ms".into(), "0100".into());
        assert!(parse(&dto).is_err());
        let mut extra = wire(&grant);
        extra.insert("local_path".into(), "x".into());
        assert!(parse(&extra).is_err());
    }

    #[test]
    fn direct_signing_domain_direction_stun_and_single_owner_redemption() {
        let org = SpaceDeviceIdentity::generate().unwrap();
        let g = signed(&org);
        let sdp = "v=0\r\na=fingerprint:sha-256 AA:BB\r\n";
        let msg =
            |who: &str, kind: &str, text: &str, mid: &str| signed_message(&g, who, kind, text, mid);
        assert!(msg("requester", "offer", sdp, "").is_ok());
        assert!(msg("owner", "offer", sdp, "").is_err());
        assert!(msg("requester", "answer", sdp, "").is_err());
        assert!(msg("owner", "answer", sdp, "").is_ok());
        assert!(msg(
            "owner",
            "answer",
            &format!("{sdp}a=candidate:1 1 udp 1 localhost 9 typ RELAY"),
            ""
        )
        .is_err());
        assert!(msg("owner", "ice", "candidate:a typ relay", "0").is_err());
        assert!(msg("owner", "ice", "candidate:a\nb", "0").is_err());
        assert!(msg("owner", "arbitrary", sdp, "").is_err());
        let a = Uuid::new_v4().to_string();
        let b = Uuid::new_v4().to_string();
        assert!(msg("owner", "proof", &a, &a).is_err());
        assert_eq!(
            String::from_utf8(msg("owner", "proof", &a, &b).unwrap()).unwrap(),
            format!(
                r#"["dd-space-direct-v1","{}","owner","proof","{}","{}"]"#,
                g.signature_b64, a, b
            )
        );
        let replay = SpaceGrantReplayGuard::new();
        assert!(redeem(&replay, &g, "requester", "owner", 120).is_err());
        assert!(redeem(&replay, &g, "owner", "other", 120).is_err());
        assert!(redeem(&replay, &g, "owner", "requester", 120).is_ok());
        assert!(redeem(&replay, &g, "owner", "requester", 121).is_err());
    }
}

fn read_bound_chunk(
    b: &downdone_core::spaces::models::SpaceLocalFileBinding,
    offset: u64,
) -> Result<serde_json::Value, CommandError> {
    use base64::Engine;
    use sha2::{Digest, Sha256};
    use std::io::{Read, Seek, SeekFrom};
    if !b.readable
        || offset > b.expected_size_bytes
        || !std::fs::symlink_metadata(&b.local_path).is_ok_and(|m| m.is_file())
    {
        return Err(denied());
    }
    let mut file = std::fs::File::open(&b.local_path).map_err(|_| denied())?;
    let check = |f: &std::fs::File| -> Result<(), CommandError> {
        let m = f.metadata().map_err(|_| denied())?;
        let time = m
            .modified()
            .ok()
            .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
            .ok_or_else(denied)?;
        if !m.is_file()
            || m.len() != b.expected_size_bytes
            || time.as_millis() as i64 != b.expected_modified_at_ms
        {
            return Err(denied());
        }
        Ok(())
    };
    check(&file)?;
    let mut buf = [0u8; 12288];
    let value = if offset < b.expected_size_bytes {
        file.seek(SeekFrom::Start(offset)).map_err(|_| denied())?;
        let n = (b.expected_size_bytes - offset).min(buf.len() as u64) as usize;
        file.read_exact(&mut buf[..n]).map_err(|_| denied())?;
        serde_json::json!({"data":base64::engine::general_purpose::STANDARD.encode(&buf[..n])})
    } else {
        let mut hash = Sha256::new();
        let mut remaining = offset;
        while remaining > 0 {
            let n = remaining.min(buf.len() as u64) as usize;
            file.read_exact(&mut buf[..n]).map_err(|_| denied())?;
            hash.update(&buf[..n]);
            remaining -= n as u64;
        }
        let digest = format!("{:x}", hash.finalize());
        if b.verified_sha256_hex
            .as_ref()
            .is_some_and(|v| !v.eq_ignore_ascii_case(&digest))
        {
            return Err(denied());
        }
        serde_json::json!({"sha256":digest})
    };
    check(&file)?;
    Ok(value)
}

#[tauri::command]
pub async fn spaces_direct_read_chunk(
    state: State<'_, Arc<AppState>>,
    space_id: String,
    host_session_id: Option<String>,
    guest_session_id: Option<String>,
    grant: Wire,
    peer_device_id: String,
    offset: u64,
) -> Result<serde_json::Value, CommandError> {
    let state = state.inner().clone();
    tokio::task::spawn_blocking(move || {
        let g = parse(&grant)?;
        let validate = || {
            let now = Utc::now().timestamp_millis();
            if g.owner_device_id != state.shared_spaces_identity.device_id
                || g.requester_device_id != peer_device_id
                || !state.shared_spaces_direct_replay.is_redeemed(&g, now)
            {
                return Err(denied());
            }
            authorize(
                &state,
                &space_id,
                host_session_id.as_deref(),
                guest_session_id.as_deref(),
                &g,
                now,
            )?;
            state
                .shared_spaces_store
                .load_local_bindings(&space_id)
                .map_err(|_| denied())?
                .into_iter()
                .find(|b| {
                    b.space_id == space_id
                        && b.item_id == g.item_id
                        && b.verified_content_version == g.content_version
                })
                .ok_or_else(denied)
        };
        let b = validate()?;
        let response = read_bound_chunk(&b, offset)?;
        if validate()? != b {
            return Err(denied());
        }
        Ok(response)
    })
    .await
    .map_err(|_| denied())?
}

#[test]
fn chunk_bounds_and_hash() {
    use std::time::UNIX_EPOCH;
    let d = tempfile::tempdir().unwrap();
    let path = d.path().join("source");
    std::fs::write(&path, b"abc").unwrap();
    let mut b = downdone_core::spaces::models::SpaceLocalFileBinding {
        local_path: path.to_str().unwrap().into(),
        item_id: "item".into(),
        space_id: "room".into(),
        readable: true,
        volume_identifier: String::new(),
        volume_name: String::new(),
        expected_size_bytes: 3,
        expected_modified_at_ms: path
            .metadata()
            .unwrap()
            .modified()
            .unwrap()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_millis() as i64,
        verified_content_version: "v".into(),
        verified_sha256_hex: None,
        bookmark_b64: None,
        last_checked_at_ms: 0,
    };
    assert_eq!(read_bound_chunk(&b, 1).unwrap()["data"], "YmM=");
    assert_eq!(
        read_bound_chunk(&b, 3).unwrap()["sha256"],
        "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    );
    assert!(read_bound_chunk(&b, 4).is_err());
    b.verified_sha256_hex = Some("0".repeat(64));
    assert!(read_bound_chunk(&b, 3).is_err());
    std::fs::write(path, b"abcd").unwrap();
    assert!(read_bound_chunk(&b, 0).is_err());
}
