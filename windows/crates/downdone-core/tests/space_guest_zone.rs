use downdone_core::spaces::{
    host,
    sync::{default_board_position, SharedSpaceSyncEngine, SpaceZoneCommand, SpaceZoneCommandKind},
    CanvasPoint, SharedSpaceAccessController, SharedSpaceStore, SpaceBoardPosition,
    SpaceCanvasZone, SpaceDeviceIdentity, SpaceItem, SpaceItemKind, SpaceMode, SpaceOperation,
    SpaceOperationAction, SpaceRole,
};
use serde_json::{json, Value};
use std::path::PathBuf;
use std::process::{Command, Stdio};

fn space_join_url() -> String {
    let manifest = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
    let path = manifest.join("../../../Server/signaling/public/assets/space-join.js");
    url::Url::from_file_path(path.canonicalize().expect("space-join.js path"))
        .expect("absolute space-join.js path")
        .to_string()
}

fn run_js_zone_builder(request: &Value) -> Value {
    let script = format!(
        r#"
import {{ buildSpaceJoin, buildSpaceZoneCommand }} from {url:?};
const input = JSON.parse(await new Promise(resolve => {{
  let s = '';
  process.stdin.setEncoding('utf8');
  process.stdin.on('data', d => s += d);
  process.stdin.on('end', () => resolve(s));
}}));
const secretB64 = Buffer.alloc(32, 0x33).toString('base64url');
const join = await buildSpaceJoin({{
  spaceId: input.spaceId,
  inviteId: 'invite-rs-test',
  secretB64,
  nonce: 'nonce-rs-test',
  displayName: input.displayName ?? 'Member',
  pin: '0429',
}});
const outputs = [];
for (const entry of input.commands) {{
  const {{ id, frame }} = await buildSpaceZoneCommand(join, 'member', entry.catalog, entry.command);
  const envelope = JSON.parse(new TextDecoder().decode(frame));
  outputs.push({{ id, frameLength: frame.byteLength, envelope }});
}}
process.stdout.write(JSON.stringify({{
  deviceId: join.deviceId,
  publicKeyB64: join.publicKeyB64,
  outputs,
}}));
"#,
        url = space_join_url()
    );
    let mut child = Command::new("node")
        .args(["--input-type=module", "-e", &script])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .expect("spawn node");
    use std::io::Write;
    child
        .stdin
        .take()
        .unwrap()
        .write_all(request.to_string().as_bytes())
        .expect("write stdin");
    let out = child.wait_with_output().expect("wait node");
    assert!(
        out.status.success(),
        "node failed: {}",
        String::from_utf8_lossy(&out.stderr)
    );
    serde_json::from_slice(&out.stdout).expect("parse node json")
}

fn admit_member(
    store: &SharedSpaceStore,
    owner: &SpaceDeviceIdentity,
    invite: &downdone_core::spaces::SharedSpaceInviteLink,
    device_id: &str,
    public_key_b64: &str,
    role: SpaceRole,
    now_ms: i64,
) {
    let access = SharedSpaceAccessController::new(store);
    access
        .submit_join_request(
            &invite.space_id,
            &invite.invite_id,
            Some(&invite.invite_secret_hash_hex()),
            device_id,
            public_key_b64,
            "Guest",
            None,
            false,
            now_ms,
        )
        .expect("submit join");
    access
        .admit_pending_member(&invite.space_id, &owner.device_id, device_id, role, now_ms)
        .expect("admit");
}

fn catalog_v2_from_doc(doc: &downdone_core::spaces::SharedSpaceDocument) -> Value {
    let zones: Vec<Value> = doc
        .canvas
        .as_ref()
        .map(|c| {
            c.zones
                .iter()
                .map(|z| {
                    json!({
                        "zone_id": z.zone_id,
                        "title": z.title,
                        "revision": z.revision.to_string(),
                        "board_x": z.board_position.x,
                        "board_y": z.board_position.y,
                        "board_width": z.board_position.width,
                        "board_height": z.board_position.height,
                        "board_z_index": z.board_position.z_index,
                    })
                })
                .collect()
        })
        .unwrap_or_default();
    let items: Vec<Value> = doc
        .items
        .iter()
        .filter(|i| !i.deleted)
        .map(|i| {
            let pos = doc.world_position(i).expect("world pos");
            json!({
                "item_id": i.item_id,
                "author_device_id": i.author_device_id,
                "kind": "note",
                "title": i.title,
                "zone_id": i.zone_id,
                "item_revision": i.revision.to_string(),
                "access_generation": doc.space.access_generation.to_string(),
                "board_x": pos.x,
                "board_y": pos.y,
                "board_width": pos.width,
                "board_height": pos.height,
                "board_z_index": pos.z_index,
            })
        })
        .collect();
    json!({
        "catalog_version": 2,
        "space_id": doc.space.space_id,
        "revision": doc.space.catalog_revision.to_string(),
        "access_generation": doc.space.access_generation.to_string(),
        "space": { "title": doc.space.title, "preferred_view": "board" },
        "zones": zones,
        "items": items,
    })
}

fn call_zone(
    store: &SharedSpaceStore,
    owner: &SpaceDeviceIdentity,
    space_id: &str,
    peer_id: &str,
    peer_key: &str,
    operation_json: &str,
    now: i64,
) -> Value {
    let raw = host::guest_zone(store, owner, space_id, peer_id, peer_key, operation_json, now)
        .expect("guest_zone ok");
    serde_json::from_str(&raw).expect("valid json reply")
}

#[test]
fn js_fixture_vectors_decode_and_apply_without_resigning() {
    let fixture: Value = serde_json::from_str(include_str!(
        "../../../../fixtures/stage7/zone-command-vectors.json"
    ))
    .unwrap();
    let catalog = &fixture["catalog"];
    let sid = catalog["space_id"].as_str().unwrap();
    let vectors = fixture["vectors"].as_array().unwrap();
    let commands: Vec<Value> = vectors
        .iter()
        .map(|v| json!({ "catalog": catalog, "command": v["command"] }))
        .collect();
    let js = run_js_zone_builder(&json!({ "spaceId": sid, "commands": commands }));
    let peer_id = js["deviceId"].as_str().unwrap();
    let peer_key = js["publicKeyB64"].as_str().unwrap();

    for (vector, out) in vectors.iter().zip(js["outputs"].as_array().unwrap()) {
        let name = vector["name"].as_str().unwrap();
        let envelope = &out["envelope"];
        assert_eq!(envelope["type"], "SPACE_ZONE_COMMAND", "{name}");
        let op_json = envelope["operation"].as_str().unwrap();
        assert!(op_json.len() <= 4096, "{name}");

        let tmp = tempfile::tempdir().unwrap();
        let store = SharedSpaceStore::open(tmp.path()).unwrap();
        let access = SharedSpaceAccessController::new(&store);
        let owner = SpaceDeviceIdentity::generate().unwrap();
        let created = access
            .create_space("Vectors", SpaceMode::Board, &owner, "Owner", None, None, None, 1)
            .unwrap();
        let orig_sid = created.document.space.space_id.clone();
        let mut doc = created.document.migrated_to_canvas().unwrap();
        doc.space.space_id = sid.to_string();
        doc.space.access_generation = 7;
        doc.space.catalog_revision = 9_007_199_254_740_993;
        doc.members[0].access_generation = 7;
        doc.canvas.as_mut().unwrap().zones = vec![
            SpaceCanvasZone {
                zone_id: "zone-alpha".into(),
                title: "Монтаж 🎞".into(),
                author_device_id: peer_id.to_string(),
                revision: 3,
                board_position: SpaceBoardPosition {
                    x: -100.25,
                    y: 40.5,
                    width: 580.0,
                    height: 290.0,
                    z_index: 1,
                },
            },
            SpaceCanvasZone {
                zone_id: "zone-beta".into(),
                title: "Color & Sound".into(),
                author_device_id: peer_id.to_string(),
                revision: 9_007_199_254_740_993,
                board_position: SpaceBoardPosition {
                    x: 600.125,
                    y: -120.75,
                    width: 420.5,
                    height: 310.25,
                    z_index: 2,
                },
            },
        ];
        doc.items = vec![
            SpaceItem {
                item_id: "note-unzoned".into(),
                space_id: sid.to_string(),
                kind: SpaceItemKind::Note,
                author_device_id: owner.device_id.clone(),
                parent_folder_id: None,
                zone_id: None,
                title: "Loose Card".into(),
                note_text: Some("Outside zones".into()),
                link_url: None,
                file: None,
                board_position: Some(SpaceBoardPosition {
                    x: 12.5,
                    y: -30.25,
                    width: 220.0,
                    height: 120.0,
                    z_index: 3,
                }),
                revision: 4,
                created_at_ms: 1,
                updated_at_ms: 1,
                deleted: false,
            },
            SpaceItem {
                item_id: "note-in-alpha".into(),
                space_id: sid.to_string(),
                kind: SpaceItemKind::Note,
                author_device_id: owner.device_id.clone(),
                parent_folder_id: None,
                zone_id: Some("zone-alpha".into()),
                title: "Grouped Card".into(),
                note_text: Some("Inside alpha".into()),
                link_url: None,
                file: None,
                board_position: Some(SpaceBoardPosition {
                    x: 120.75,
                    y: -10.25,
                    width: 200.0,
                    height: 100.0,
                    z_index: 4,
                }),
                revision: 9_007_199_254_740_995,
                created_at_ms: 1,
                updated_at_ms: 1,
                deleted: false,
            },
        ];
        // Rename file by saving under sid directly after creating matching invite record.
        let _ = orig_sid;
        doc.members.push(downdone_core::spaces::SpaceDeviceMember {
            device_id: peer_id.to_string(),
            public_key_b64: peer_key.to_string(),
            display_name: "Guest".into(),
            device_label: None,
            role: SpaceRole::Member,
            status: downdone_core::spaces::MembershipStatus::Approved,
            access_generation: 7,
            is_temporary_guest: false,
            joined_at_ms: 2,
            last_seen_at_ms: 2,
        });
        store.save_space_document(&doc).unwrap();

        let reply = call_zone(&store, &owner, sid, peer_id, peer_key, op_json, 100);
        assert_eq!(reply["type"], "SPACE_ZONE_RESULT", "{name}");
        assert_eq!(reply["id"], out["id"], "{name}");
        assert_eq!(reply["status"], "applied", "{name}: {reply}");
        assert_eq!(reply["revision"], "9007199254740994", "{name}");
    }
}

#[test]
fn js_stateful_eight_commands_and_100_card_zone_move_without_resigning() {
    let tmp = tempfile::tempdir().unwrap();
    let store = SharedSpaceStore::open(tmp.path()).unwrap();
    let access = SharedSpaceAccessController::new(&store);
    let owner = SpaceDeviceIdentity::generate().unwrap();
    let created = access
        .create_space("Live Zone", SpaceMode::Board, &owner, "Owner", None, None, None, 1)
        .unwrap();
    let sid = created.document.space.space_id.clone();
    let mut doc = created.document.migrated_to_canvas().unwrap();
    doc.space.catalog_revision = 9_007_199_254_740_993;
    let card_pos = SpaceBoardPosition {
        x: 50.25,
        y: -10.5,
        width: 220.0,
        height: 120.0,
        z_index: 2,
    };
    doc.items.push(SpaceItem {
        item_id: "card-1".into(),
        space_id: sid.clone(),
        kind: SpaceItemKind::Note,
        author_device_id: owner.device_id.clone(),
        parent_folder_id: Some("folder-orig".into()),
        zone_id: None,
        title: "Host Card".into(),
        note_text: Some("Owned by host".into()),
        link_url: None,
        file: None,
        board_position: Some(card_pos.clone()),
        revision: 1,
        created_at_ms: 1,
        updated_at_ms: 1,
        deleted: false,
    });
    store.save_space_document(&doc).unwrap();

    // Reuse the SAME JS session across all sequential commands via one node script.
    let steps = vec![
        json!({ "action": "create_zone", "zone_id": "z-a", "title": "Alpha", "board_position": { "x": 10, "y": 20, "width": 400, "height": 300, "z_index": 0 } }),
        json!({ "action": "create_zone", "zone_id": "z-b", "title": "Beta", "board_position": { "x": 500, "y": 20, "width": 400, "height": 300, "z_index": 1 } }),
        json!({ "action": "rename_zone", "zone_id": "z-a", "title": "Alpha \"Renamed\"" }),
        json!({ "action": "move_zone", "zone_id": "z-a", "world_origin": { "x": -100.25, "y": 40.5 } }),
        json!({ "action": "put_item_in_zone", "item_id": "card-1", "target_zone_id": "z-a" }),
        json!({ "action": "move_canvas_item", "item_id": "card-1", "target_world_origin": { "x": 60.5, "y": 70.25 } }),
        json!({ "action": "transfer_item_zone", "item_id": "card-1", "source_zone_id": "z-a", "target_zone_id": "z-b" }),
        json!({ "action": "extract_item_from_zone", "item_id": "card-1", "source_zone_id": "z-b" }),
        json!({ "action": "move_canvas_item", "item_id": "card-1", "target_world_origin": { "x": 12.25, "y": -5.5 } }),
        json!({ "action": "dissolve_zone", "zone_id": "z-a" }),
    ];

    let script = format!(
        r#"
import readline from 'node:readline';
import {{ buildSpaceJoin, buildSpaceZoneCommand }} from {url:?};
const join = await buildSpaceJoin({{
  spaceId: process.argv[1], inviteId: 'inv-seq', secretB64: Buffer.alloc(32, 7).toString('base64url'),
  nonce: 'n-seq', displayName: 'SeqMember', pin: '1234',
}});
process.stdout.write(JSON.stringify({{ deviceId: join.deviceId, publicKeyB64: join.publicKeyB64 }}) + '\n');
const rl = readline.createInterface({{ input: process.stdin, crlfDelay: Infinity }});
for await (const line of rl) {{
  if (!line.trim()) continue;
  const req = JSON.parse(line);
  const {{ id, frame }} = await buildSpaceZoneCommand(join, 'member', req.catalog, req.command);
  const envelope = JSON.parse(new TextDecoder().decode(frame));
  process.stdout.write(JSON.stringify({{ id, frameLength: frame.byteLength, envelope }}) + '\n');
}}
"#,
        url = space_join_url()
    );
    use std::io::{BufRead, BufReader, Write};
    let mut child = Command::new("node")
        .args(["--input-type=module", "-e", &script, &sid])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    let mut stdin = child.stdin.take().unwrap();
    let mut stdout = BufReader::new(child.stdout.take().unwrap());
    let mut line = String::new();
    stdout.read_line(&mut line).unwrap();
    let hello: Value = serde_json::from_str(&line).unwrap();
    let gid = hello["deviceId"].as_str().unwrap();
    let gkey = hello["publicKeyB64"].as_str().unwrap();
    admit_member(&store, &owner, &created.invite_link, gid, gkey, SpaceRole::Member, 2);

    let mut expected_rev = store.load_space_document(&sid).unwrap().unwrap().space.catalog_revision;
    for step in &steps {
        let cur = store.load_space_document(&sid).unwrap().unwrap();
        let req = json!({ "catalog": catalog_v2_from_doc(&cur), "command": step });
        writeln!(stdin, "{req}").unwrap();
        stdin.flush().unwrap();
        line.clear();
        stdout.read_line(&mut line).unwrap();
        let out: Value = serde_json::from_str(&line).unwrap();
        let op_json = out["envelope"]["operation"].as_str().unwrap();
        let reply = call_zone(&store, &owner, &sid, gid, gkey, op_json, 50);
        expected_rev += 1;
        assert_eq!(reply["status"], "applied", "step {step}: {reply}");
        assert_eq!(reply["revision"], expected_rev.to_string());
    }

    let after = store.load_space_document(&sid).unwrap().unwrap();
    let card = after.items.iter().find(|i| i.item_id == "card-1").unwrap();
    assert_eq!(card.author_device_id, owner.device_id);
    assert_eq!(card.parent_folder_id.as_deref(), Some("folder-orig"));
    assert_eq!(card.zone_id, None);
    let pos = card.board_position.as_ref().unwrap();
    assert_eq!((pos.x, pos.y), (12.25, -5.5));
    assert!(after.canvas_zone("z-a").is_none());
    assert!(after.canvas_zone("z-b").is_some());

    // Add 100 cards inside z-b and move z-b with one compact JS frame.
    let mut big = store.load_space_document(&sid).unwrap().unwrap();
    for i in 0..100 {
        big.items.push(SpaceItem {
            item_id: format!("c-{i}"),
            space_id: sid.clone(),
            kind: SpaceItemKind::Note,
            author_device_id: owner.device_id.clone(),
            parent_folder_id: None,
            zone_id: Some("z-b".into()),
            title: format!("Card {i}"),
            note_text: None,
            link_url: None,
            file: None,
            board_position: Some(default_board_position(i)),
            revision: 1,
            created_at_ms: 1,
            updated_at_ms: 1,
            deleted: false,
        });
    }
    store.save_space_document(&big).unwrap();
    let op_log_before = big.op_log.len();
    let req = json!({
        "catalog": catalog_v2_from_doc(&big),
        "command": { "action": "move_zone", "zone_id": "z-b", "world_origin": { "x": -40.5, "y": 88.25 } }
    });
    writeln!(stdin, "{req}").unwrap();
    stdin.flush().unwrap();
    line.clear();
    stdout.read_line(&mut line).unwrap();
    let out: Value = serde_json::from_str(&line).unwrap();
    assert!(out["frameLength"].as_u64().unwrap() < 600);
    let op_json = out["envelope"]["operation"].as_str().unwrap();
    let reply = call_zone(&store, &owner, &sid, gid, gkey, op_json, 60);
    assert_eq!(reply["status"], "applied");
    let moved_doc = store.load_space_document(&sid).unwrap().unwrap();
    assert_eq!(moved_doc.op_log.len(), op_log_before + 1);
    assert_eq!(moved_doc.space.catalog_revision, big.space.catalog_revision + 1);
    assert_eq!(moved_doc.canvas_zone("z-b").unwrap().revision, big.canvas_zone("z-b").unwrap().revision + 1);
    for i in 0..100 {
        let item = moved_doc.items.iter().find(|x| x.item_id == format!("c-{i}")).unwrap();
        assert_eq!(item.revision, 1);
        assert_eq!(item.author_device_id, owner.device_id);
        let expected_local = default_board_position(i);
        assert_eq!(item.board_position.as_ref().unwrap().x, expected_local.x);
        let world = moved_doc.world_position(item).unwrap();
        assert_eq!((world.x, world.y), (expected_local.x - 40.5, expected_local.y + 88.25));
    }

    drop(stdin);
    assert!(child.wait().unwrap().success());
}

#[test]
fn guest_zone_security_conflicts_retries_and_lifecycle_leave_document_intact() {
    let tmp = tempfile::tempdir().unwrap();
    let store = SharedSpaceStore::open(tmp.path()).unwrap();
    let access = SharedSpaceAccessController::new(&store);
    let sync = SharedSpaceSyncEngine::new(&store, &access);
    let owner = SpaceDeviceIdentity::generate().unwrap();
    let m1 = SpaceDeviceIdentity::generate().unwrap();
    let m2 = SpaceDeviceIdentity::generate().unwrap();
    let viewer = SpaceDeviceIdentity::generate().unwrap();
    let created = access
        .create_space("Security", SpaceMode::Board, &owner, "Owner", None, Some(86_400), None, 1)
        .unwrap();
    let sid = created.document.space.space_id.clone();
    admit_member(&store, &owner, &created.invite_link, &m1.device_id, &m1.public_key_b64(), SpaceRole::Member, 2);
    admit_member(&store, &owner, &created.invite_link, &m2.device_id, &m2.public_key_b64(), SpaceRole::Member, 3);
    admit_member(&store, &owner, &created.invite_link, &viewer.device_id, &viewer.public_key_b64(), SpaceRole::Viewer, 4);

    // Organizer creates a zone owned by owner.
    let gen = store.load_space_document(&sid).unwrap().unwrap().space.access_generation;
    sync.apply_zone_command(
        &sid,
        &owner,
        &SpaceZoneCommand {
            op_id: "op-org-zone".into(),
            space_id: sid.clone(),
            access_generation: gen,
            created_at_ms: 5,
            kind: SpaceZoneCommandKind::CreateZone {
                zone_id: "org-zone".into(),
                title: "Owner Zone".into(),
                board_position: default_board_position(0),
            },
        },
        5,
    )
    .unwrap();

    let sign_zone = |actor: &SpaceDeviceIdentity, op_id: &str, kind: SpaceZoneCommandKind, access_gen: u64| {
        SharedSpaceSyncEngine::sign_zone_command(
            actor,
            &SpaceZoneCommand {
                op_id: op_id.into(),
                space_id: sid.clone(),
                access_generation: access_gen,
                created_at_ms: 10,
                kind,
            },
        )
        .unwrap()
    };
    let send = |peer: &SpaceDeviceIdentity, key: &str, op: &SpaceOperation| {
        let json_str = serde_json::to_string(op).unwrap();
        call_zone(&store, &owner, &sid, &peer.device_id, key, &json_str, 20)
    };

    let m1_key = m1.public_key_b64();
    let m2_key = m2.public_key_b64();
    let v_key = viewer.public_key_b64();
    let snap = || store.load_space_document(&sid).unwrap().unwrap();

    // 1. Foreign rename_zone / dissolve_zone denied without revision.
    let before = snap();
    for kind in [
        SpaceZoneCommandKind::RenameZone { zone_id: "org-zone".into(), base_zone_revision: 1, title: "Hijack".into() },
        SpaceZoneCommandKind::DissolveZone { zone_id: "org-zone".into(), base_zone_revision: 1 },
    ] {
        let op = sign_zone(&m1, "op-hijack", kind, gen);
        let r = send(&m1, &m1_key, &op);
        assert_eq!(r, json!({"type":"SPACE_ZONE_RESULT","id":"op-hijack","status":"denied"}));
    }
    assert_eq!(snap(), before);

    // 2. Viewer denied without revision.
    let viewer_op = sign_zone(
        &viewer,
        "op-viewer",
        SpaceZoneCommandKind::MoveZone { zone_id: "org-zone".into(), base_zone_revision: 1, world_origin: CanvasPoint { x: 1.0, y: 2.0 } },
        gen,
    );
    assert_eq!(send(&viewer, &v_key, &viewer_op), json!({"type":"SPACE_ZONE_RESULT","id":"op-viewer","status":"denied"}));
    assert_eq!(snap(), before);

    // 3. Wrong key, organizer impersonation, oversized, malformed, invalid op_id -> Err (close channel).
    let valid_move = sign_zone(
        &m1,
        "op-m1-move",
        SpaceZoneCommandKind::MoveZone { zone_id: "org-zone".into(), base_zone_revision: 1, world_origin: CanvasPoint { x: 50.0, y: 60.0 } },
        gen,
    );
    let valid_move_json = serde_json::to_string(&valid_move).unwrap();
    assert!(host::guest_zone(&store, &owner, &sid, &m1.device_id, &m2_key, &valid_move_json, 20).is_err());
    assert!(host::guest_zone(&store, &owner, &sid, &owner.device_id, &owner.public_key_b64(), &valid_move_json, 20).is_err());
    assert!(host::guest_zone(&store, &owner, &sid, &m1.device_id, &m1_key, &" ".repeat(4097), 20).is_err());
    assert!(host::guest_zone(&store, &owner, &sid, &m1.device_id, &m1_key, "{not json", 20).is_err());
    let bad_id = SpaceOperation { op_id: "bad|id".into(), ..valid_move.clone() };
    assert!(host::guest_zone(&store, &owner, &sid, &m1.device_id, &m1_key, &serde_json::to_string(&bad_id).unwrap(), 20).is_err());
    assert_eq!(snap(), before);

    // 4. Forged author, cross-space, sequence from guest, unsupported action -> denied without revision.
    let forged_author = m2.sign_operation(SpaceOperation { author_device_id: m2.device_id.clone(), ..valid_move.clone() }).unwrap();
    assert_eq!(send(&m1, &m1_key, &forged_author)["status"], "denied");
    let with_seq = m1.sign_operation(SpaceOperation { sequence: Some(9), ..valid_move.clone() }).unwrap();
    assert_eq!(send(&m1, &m1_key, &with_seq)["status"], "denied");
    let delete_op = m1.sign_operation(SpaceOperation { action: SpaceOperationAction::DeleteItem, ..valid_move.clone() }).unwrap();
    assert_eq!(send(&m1, &m1_key, &delete_op)["status"], "denied");
    let cross_space = m1.sign_operation(SpaceOperation { space_id: "other-space".into(), ..valid_move.clone() }).unwrap();
    assert_eq!(send(&m1, &m1_key, &cross_space)["status"], "denied");
    let stale_gen = sign_zone(
        &m1,
        "op-stale-gen",
        SpaceZoneCommandKind::MoveZone { zone_id: "org-zone".into(), base_zone_revision: 1, world_origin: CanvasPoint { x: 1.0, y: 2.0 } },
        gen - 1,
    );
    let stale_reply = send(&m1, &m1_key, &stale_gen);
    assert_eq!(stale_reply, json!({"type":"SPACE_ZONE_RESULT","id":"op-stale-gen","status":"denied"}));
    assert_eq!(snap(), before);

    // 5. Apply, exact replay (duplicate with revision), reused op_id different content (denied), two-member conflict.
    let applied = send(&m1, &m1_key, &valid_move);
    let cur_rev = snap().space.catalog_revision.to_string();
    assert_eq!(applied, json!({"type":"SPACE_ZONE_RESULT","id":"op-m1-move","status":"applied","revision":cur_rev}));
    let after_apply = snap();
    assert_eq!(send(&m1, &m1_key, &valid_move), json!({"type":"SPACE_ZONE_RESULT","id":"op-m1-move","status":"duplicate","revision":cur_rev}));
    let reused = sign_zone(
        &m1,
        "op-m1-move",
        SpaceZoneCommandKind::MoveZone { zone_id: "org-zone".into(), base_zone_revision: 1, world_origin: CanvasPoint { x: 99.0, y: 99.0 } },
        gen,
    );
    assert_eq!(send(&m1, &m1_key, &reused), json!({"type":"SPACE_ZONE_RESULT","id":"op-m1-move","status":"denied"}));
    let conflict = sign_zone(
        &m2,
        "op-m2-conflict",
        SpaceZoneCommandKind::MoveZone { zone_id: "org-zone".into(), base_zone_revision: 1, world_origin: CanvasPoint { x: 1.0, y: 1.0 } },
        gen,
    );
    assert_eq!(send(&m2, &m2_key, &conflict), json!({"type":"SPACE_ZONE_RESULT","id":"op-m2-conflict","status":"conflict","revision":cur_rev}));
    assert_eq!(snap(), after_apply);

    // 6. Pause, revoked member, expired, and closed -> Err (channel closes) and document unchanged.
    access.pause_space(&sid, &owner.device_id, 30).unwrap();
    let paused_snap = snap();
    assert!(host::guest_zone(&store, &owner, &sid, &m1.device_id, &m1_key, &valid_move_json, 31).is_err());
    assert_eq!(snap(), paused_snap);
    access.reopen_space(&sid, &owner.device_id, 32).unwrap();
    access.deny_or_revoke_member(&sid, &owner.device_id, &m1.device_id, 33).unwrap();
    assert!(host::guest_zone(&store, &owner, &sid, &m1.device_id, &m1_key, &valid_move_json, 34).is_err());
    let exp_ms = snap().space.expires_at_ms.unwrap();
    assert!(host::guest_zone(&store, &owner, &sid, &m2.device_id, &m2_key, &valid_move_json, exp_ms).is_err());
    access.close_space_for_all(&sid, &owner.device_id, None, exp_ms + 1).unwrap();
    assert!(host::guest_zone(&store, &owner, &sid, &m2.device_id, &m2_key, &valid_move_json, exp_ms + 2).is_err());
}

#[test]
fn host_catalog_change_emits_zone_delta_v1_and_falls_back_safely() {
    let dir = tempfile::tempdir().unwrap();
    let store = SharedSpaceStore::open(dir.path()).unwrap();
    let access = SharedSpaceAccessController::new(&store);
    let owner = SpaceDeviceIdentity::generate().unwrap();
    let m1 = SpaceDeviceIdentity::generate().unwrap();
    let m1_key = m1.public_key_b64();
    let created = access
        .create_space("Delta Host", SpaceMode::Board, &owner, "Owner", None, Some(86_400), None, 10)
        .unwrap();
    let sid = created.document.space.space_id.clone();
    let invite = created.invite_link;
    access
        .submit_join_request(
            &sid, &invite.invite_id, Some(&invite.invite_secret_hash_hex()),
            &m1.device_id, &m1_key, "M1", None, false, 11,
        )
        .unwrap();
    access.admit_pending_member(&sid, &owner.device_id, &m1.device_id, SpaceRole::Member, 12).unwrap();

    let mut doc = store.load_space_document(&sid).unwrap().unwrap().migrated_to_canvas().unwrap();
    let gen = doc.space.access_generation;
    doc.canvas.as_mut().unwrap().zones.push(SpaceCanvasZone {
        zone_id: "z-100".into(),
        title: "Zone".into(),
        author_device_id: m1.device_id.clone(),
        revision: 1,
        board_position: SpaceBoardPosition { x: 10.0, y: 20.0, width: 800.0, height: 600.0, z_index: 1 },
    });
    for i in 0..100 {
        doc.items.push(SpaceItem {
            item_id: format!("c-{i}"),
            space_id: sid.clone(),
            kind: SpaceItemKind::Note,
            author_device_id: owner.device_id.clone(),
            parent_folder_id: None,
            zone_id: Some("z-100".into()),
            title: format!("Card {i}"),
            note_text: None,
            link_url: None,
            file: None,
            board_position: Some(SpaceBoardPosition {
                x: 15.0 + (i as f64) * 5.0,
                y: 25.0 + (i as f64) * 2.0,
                width: 100.0,
                height: 80.0,
                z_index: i as i64,
            }),
            revision: 1,
            created_at_ms: 12,
            updated_at_ms: 12,
            deleted: false,
        });
    }
    store.save_space_document(&doc).unwrap();

    let sync_cursor = |offset: usize, rev: Option<&str>, g: Option<&str>| {
        host::catalog_page_for_request_with_cursor(
            &store, &owner, &sid, &m1.device_id, &m1_key,
            host::CatalogRequest { catalog_version: Some(2), access_generation: g, revision: rev, offset },
            65_536, 20,
        )
        .unwrap()
    };
    let (p0, c0) = sync_cursor(0, None, None);
    let p0_json: Value = serde_json::from_str(&p0).unwrap();
    let mut cur_cursor = c0;
    let mut next_opt = p0_json["next"].as_u64().map(|v| v as usize);
    let rev_str = p0_json["revision"].as_str().unwrap().to_string();
    let gen_str = p0_json["access_generation"].as_str().unwrap().to_string();
    while let Some(off) = next_opt {
        let (pn, cn) = sync_cursor(off, Some(&rev_str), Some(&gen_str));
        let pn_json: Value = serde_json::from_str(&pn).unwrap();
        cur_cursor = cn;
        next_opt = pn_json["next"].as_u64().map(|v| v as usize);
    }
    let cursor = cur_cursor.expect("final v2 page returns cursor");

    // Helper to sign & apply a zone command.
    let apply = |id: &str, kind: SpaceZoneCommandKind, now: i64| -> u64 {
        let op = SharedSpaceSyncEngine::sign_zone_command(
            &m1,
            &SpaceZoneCommand {
                op_id: id.into(),
                space_id: sid.clone(),
                access_generation: gen,
                created_at_ms: now,
                kind,
            },
        )
        .unwrap();
        let raw = serde_json::to_string(&op).unwrap();
        let reply: Value = serde_json::from_str(&host::guest_zone(&store, &owner, &sid, &m1.device_id, &m1_key, &raw, now).unwrap()).unwrap();
        assert_eq!(reply["status"], "applied", "{id}: {reply}");
        reply["revision"].as_str().unwrap().parse().unwrap()
    };

    // 1. Valid 100-card move_zone emits compact zone_delta v1 matching world coordinates.
    let r1 = apply(
        "op-mv-1",
        SpaceZoneCommandKind::MoveZone { zone_id: "z-100".into(), base_zone_revision: 1, world_origin: CanvasPoint { x: -40.5, y: 88.25 } },
        21,
    );
    let ch1 = host::catalog_change_for_request(
        &store, &owner, &sid, &m1.device_id, &m1_key,
        cursor.catalog_revision, cursor.access_generation, Some(cursor.op_sequence), 65_536, 22,
    )
    .unwrap();
    let f1: Value = serde_json::from_str(&ch1.frame).unwrap();
    assert_eq!(f1["type"], "SPACE_CATALOG_CHANGED");
    assert_eq!(f1["base"], cursor.catalog_revision.to_string());
    assert_eq!(f1["revision"], r1.to_string());
    assert_eq!(f1["zone_delta"]["version"], 1);
    assert_eq!(f1["zone_delta"]["kind"], "move_zone");
    assert_eq!(f1["zone_delta"]["zone_id"], "z-100");
    assert_eq!(f1["zone_delta"]["board_x"], -40.5);
    assert_eq!(f1["zone_delta"]["board_y"], 88.25);
    assert_eq!(f1["zone_delta"]["items"].as_array().unwrap().len(), 100);
    assert!(ch1.frame.len() < 16_384);
    let c1 = ch1.next_cursor.expect("delta advances cursor");

    // 2. Overflowing max_bytes falls back to plain SPACE_CATALOG_CHANGED with next_cursor: None.
    let ch_over = host::catalog_change_for_request(
        &store, &owner, &sid, &m1.device_id, &m1_key,
        cursor.catalog_revision, cursor.access_generation, Some(cursor.op_sequence), 200, 22,
    )
    .unwrap();
    let f_over: Value = serde_json::from_str(&ch_over.frame).unwrap();
    assert!(f_over.get("zone_delta").is_none());
    assert_eq!(f_over["revision"], r1.to_string());
    assert!(ch_over.next_cursor.is_none());

    // 3. Sequential second move_zone emits another zone_delta v1.
    let r2 = apply(
        "op-mv-2",
        SpaceZoneCommandKind::MoveZone { zone_id: "z-100".into(), base_zone_revision: 2, world_origin: CanvasPoint { x: 10.0, y: 20.0 } },
        23,
    );
    let ch2 = host::catalog_change_for_request(
        &store, &owner, &sid, &m1.device_id, &m1_key,
        c1.catalog_revision, c1.access_generation, Some(c1.op_sequence), 65_536, 24,
    )
    .unwrap();
    let f2: Value = serde_json::from_str(&ch2.frame).unwrap();
    assert_eq!(f2["base"], r1.to_string());
    assert_eq!(f2["revision"], r2.to_string());
    assert_eq!(f2["zone_delta"]["board_x"], 10.0);
    assert_eq!(f2["zone_delta"]["board_y"], 20.0);
    let c2 = ch2.next_cursor.unwrap();

    // 4. Non-move_zone (rename_zone) falls back to plain notification.
    let r3 = apply(
        "op-ren-1",
        SpaceZoneCommandKind::RenameZone { zone_id: "z-100".into(), base_zone_revision: 3, title: "Renamed".into() },
        25,
    );
    let ch3 = host::catalog_change_for_request(
        &store, &owner, &sid, &m1.device_id, &m1_key,
        c2.catalog_revision, c2.access_generation, Some(c2.op_sequence), 65_536, 26,
    )
    .unwrap();
    let f3: Value = serde_json::from_str(&ch3.frame).unwrap();
    assert!(f3.get("zone_delta").is_none());
    assert_eq!(f3["revision"], r3.to_string());
    assert!(ch3.next_cursor.is_none());

    // 5. Revoked peer fails closed with Err.
    access.deny_or_revoke_member(&sid, &owner.device_id, &m1.device_id, 27).unwrap();
    assert!(host::catalog_change_for_request(
        &store, &owner, &sid, &m1.device_id, &m1_key,
        c2.catalog_revision, c2.access_generation, Some(c2.op_sequence), 65_536, 28,
    )
    .is_err());
}

#[test]
fn zone_drag_target_operation_targets_and_signed_finish_preserve_store_until_commit() {
    let dir = tempfile::tempdir().unwrap();
    let store = SharedSpaceStore::open(dir.path()).unwrap();
    let access = SharedSpaceAccessController::new(&store);
    let owner = SpaceDeviceIdentity::generate().unwrap();
    let member = SpaceDeviceIdentity::generate().unwrap();
    let viewer = SpaceDeviceIdentity::generate().unwrap();
    let m_key = member.public_key_b64();
    let v_key = viewer.public_key_b64();
    let created = access
        .create_space("ZoneDrag", SpaceMode::Board, &owner, "Owner", None, Some(86_400), None, 10)
        .unwrap();
    let sid = created.document.space.space_id.clone();
    let invite = created.invite_link;
    admit_member(&store, &owner, &invite, &member.device_id, &m_key, SpaceRole::Member, 11);
    admit_member(&store, &owner, &invite, &viewer.device_id, &v_key, SpaceRole::Viewer, 12);

    let hi_zone_rev: u64 = 9_007_199_254_740_993;
    let hi_item_rev: u64 = 9_007_199_254_740_995;
    let mut doc = store.load_space_document(&sid).unwrap().unwrap().migrated_to_canvas().unwrap();
    let gen = doc.space.access_generation;
    doc.canvas.as_mut().unwrap().zones = vec![
        SpaceCanvasZone {
            zone_id: "shared-zone".into(),
            title: "Shared".into(),
            author_device_id: member.device_id.clone(),
            revision: hi_zone_rev,
            board_position: SpaceBoardPosition { x: 100.0, y: 120.0, width: 500.0, height: 350.0, z_index: 1 },
        },
        SpaceCanvasZone {
            zone_id: "same-id".into(),
            title: "SameIdZone".into(),
            author_device_id: owner.device_id.clone(),
            revision: 2,
            board_position: SpaceBoardPosition { x: 700.0, y: 50.0, width: 300.0, height: 220.0, z_index: 2 },
        },
    ];
    doc.items = vec![
        SpaceItem {
            item_id: "child-1".into(),
            space_id: sid.clone(),
            kind: SpaceItemKind::Note,
            author_device_id: owner.device_id.clone(),
            parent_folder_id: None,
            zone_id: Some("shared-zone".into()),
            title: "Child1".into(),
            note_text: Some("body".into()),
            link_url: None,
            file: None,
            board_position: Some(SpaceBoardPosition { x: 20.0, y: 30.0, width: 180.0, height: 90.0, z_index: 3 }),
            revision: hi_item_rev,
            created_at_ms: 12,
            updated_at_ms: 12,
            deleted: false,
        },
        SpaceItem {
            item_id: "same-id".into(),
            space_id: sid.clone(),
            kind: SpaceItemKind::Note,
            author_device_id: owner.device_id.clone(),
            parent_folder_id: None,
            zone_id: None,
            title: "SameIdCard".into(),
            note_text: Some("loose".into()),
            link_url: None,
            file: None,
            board_position: Some(SpaceBoardPosition { x: 10.0, y: 10.0, width: 180.0, height: 90.0, z_index: 4 }),
            revision: 7,
            created_at_ms: 12,
            updated_at_ms: 12,
            deleted: false,
        },
        SpaceItem {
            item_id: "gone-1".into(),
            space_id: sid.clone(),
            kind: SpaceItemKind::Note,
            author_device_id: owner.device_id.clone(),
            parent_folder_id: None,
            zone_id: Some("shared-zone".into()),
            title: "Deleted".into(),
            note_text: None,
            link_url: None,
            file: None,
            board_position: Some(SpaceBoardPosition { x: 0.0, y: 0.0, width: 100.0, height: 80.0, z_index: 1 }),
            revision: 1,
            created_at_ms: 12,
            updated_at_ms: 12,
            deleted: true,
        },
    ];
    store.save_space_document(&doc).unwrap();
    let before = store.load_space_document(&sid).unwrap().unwrap();

    // 1. Multi-page v2 snapshot advertises zone_drag_version: 1 on EVERY page within exact byte limit; v1 omits it.
    // Preserve the original payload budget with both transfer capabilities present.
    let page_budget = 700 + r#","transfer_control_version":1,"direct_link_version":1"#.len();
    let (p0_raw, _) = host::catalog_page_for_request_with_cursor(
        &store, &owner, &sid, &member.device_id, &m_key,
        host::CatalogRequest { catalog_version: Some(2), access_generation: None, revision: None, offset: 0 },
        page_budget, 20,
    ).unwrap();
    assert!(p0_raw.len() <= page_budget);
    let p0: Value = serde_json::from_str(&p0_raw).unwrap();
    assert_eq!(p0["zone_drag_version"], 1);
    assert_eq!(p0["drag_version"], 1);
    assert_eq!(p0["cursor_version"], 1);
    assert_eq!(p0["zone_commands_version"], 1);
    let next_off = p0["next"].as_u64().expect("must paginate") as usize;
    let rev_s = p0["revision"].as_str().unwrap();
    let gen_s = p0["access_generation"].as_str().unwrap();
    let (p1_raw, _) = host::catalog_page_for_request_with_cursor(
        &store, &owner, &sid, &member.device_id, &m_key,
        host::CatalogRequest { catalog_version: Some(2), access_generation: Some(gen_s), revision: Some(rev_s), offset: next_off },
        page_budget, 20,
    ).unwrap();
    assert!(p1_raw.len() <= page_budget);
    let p1: Value = serde_json::from_str(&p1_raw).unwrap();
    assert_eq!(p1["zone_drag_version"], 1);
    let v1: Value = serde_json::from_str(&host::catalog_page_for_request(
        &store, &owner, &sid, &member.device_id, &m_key,
        host::CatalogRequest { catalog_version: Some(1), access_generation: None, revision: None, offset: 0 },
        65_536, 20,
    ).unwrap()).unwrap();
    assert!(v1.get("zone_drag_version").is_none());

    // 2. resolve_drag_target checks zone, nested card, free card, same-id namespaces, high UInt64 revisions, and auth.
    let hi_z_s = hi_zone_rev.to_string();
    let hi_i_s = hi_item_rev.to_string();
    let z_ok = host::resolve_drag_target(
        &store, &owner, &sid, &member.device_id, &m_key,
        host::DragTargetQuery { target_kind: "zone", target_id: "shared-zone", revision: &hi_z_s, zone_id: None, zone_revision: None },
        20,
    ).unwrap();
    assert_eq!(z_ok["allowed"], true);
    assert_eq!(z_ok["version"], hi_z_s);
    assert_eq!(z_ok["targetKind"], "zone");
    assert_eq!(z_ok["targetId"], "shared-zone");

    let c_ok = host::resolve_drag_target(
        &store, &owner, &sid, &member.device_id, &m_key,
        host::DragTargetQuery { target_kind: "card", target_id: "child-1", revision: &hi_i_s, zone_id: Some("shared-zone"), zone_revision: Some(&hi_z_s) },
        20,
    ).unwrap();
    assert_eq!(c_ok["allowed"], true);
    assert_eq!(c_ok["version"], format!("{hi_i_s}:{hi_z_s}"));
    assert_eq!(c_ok["zoneId"], "shared-zone");

    let same_zone = host::resolve_drag_target(
        &store, &owner, &sid, &member.device_id, &m_key,
        host::DragTargetQuery { target_kind: "zone", target_id: "same-id", revision: "2", zone_id: None, zone_revision: None },
        20,
    ).unwrap();
    let same_card = host::resolve_drag_target(
        &store, &owner, &sid, &member.device_id, &m_key,
        host::DragTargetQuery { target_kind: "card", target_id: "same-id", revision: "7", zone_id: None, zone_revision: None },
        20,
    ).unwrap();
    assert_eq!(same_zone["allowed"], true);
    assert_eq!(same_zone["version"], "2");
    assert_eq!(same_card["allowed"], true);
    assert_eq!(same_card["version"], "7");

    // Denied cases: viewer, stale zone/item/parent revisions, wrong parent, deleted, nested without parent.
    for q in [
        (&viewer.device_id, v_key.as_str(), host::DragTargetQuery { target_kind: "zone", target_id: "shared-zone", revision: &hi_z_s, zone_id: None, zone_revision: None }),
        (&member.device_id, m_key.as_str(), host::DragTargetQuery { target_kind: "zone", target_id: "shared-zone", revision: "9007199254740992", zone_id: None, zone_revision: None }),
        (&member.device_id, m_key.as_str(), host::DragTargetQuery { target_kind: "card", target_id: "child-1", revision: &hi_i_s, zone_id: Some("shared-zone"), zone_revision: Some("9007199254740992") }),
        (&member.device_id, m_key.as_str(), host::DragTargetQuery { target_kind: "card", target_id: "child-1", revision: "9007199254740994", zone_id: Some("shared-zone"), zone_revision: Some(&hi_z_s) }),
        (&member.device_id, m_key.as_str(), host::DragTargetQuery { target_kind: "card", target_id: "child-1", revision: &hi_i_s, zone_id: Some("same-id"), zone_revision: Some("2") }),
        (&member.device_id, m_key.as_str(), host::DragTargetQuery { target_kind: "card", target_id: "child-1", revision: &hi_i_s, zone_id: None, zone_revision: None }),
        (&member.device_id, m_key.as_str(), host::DragTargetQuery { target_kind: "card", target_id: "gone-1", revision: "1", zone_id: Some("shared-zone"), zone_revision: Some(&hi_z_s) }),
    ] {
        let res = host::resolve_drag_target(&store, &owner, &sid, q.0, q.1, q.2, 20).unwrap();
        assert_eq!(res["allowed"], false);
    }

    // Invalid inputs / wrong key -> Err.
    assert!(host::resolve_drag_target(
        &store, &owner, &sid, &member.device_id, &v_key,
        host::DragTargetQuery { target_kind: "zone", target_id: "shared-zone", revision: &hi_z_s, zone_id: None, zone_revision: None }, 20
    ).is_err());
    for bad in [
        host::DragTargetQuery { target_kind: "folder", target_id: "shared-zone", revision: "1", zone_id: None, zone_revision: None },
        host::DragTargetQuery { target_kind: "zone", target_id: "shared-zone", revision: "0", zone_id: None, zone_revision: None },
        host::DragTargetQuery { target_kind: "zone", target_id: "   ", revision: "1", zone_id: None, zone_revision: None },
        host::DragTargetQuery { target_kind: "zone", target_id: "a|b", revision: "1", zone_id: None, zone_revision: None },
        host::DragTargetQuery { target_kind: "zone", target_id: "shared-zone", revision: "1", zone_id: Some("x"), zone_revision: None },
        host::DragTargetQuery { target_kind: "card", target_id: "child-1", revision: "1", zone_id: Some("shared-zone"), zone_revision: None },
        host::DragTargetQuery { target_kind: "card", target_id: "child-1", revision: "01", zone_id: None, zone_revision: None },
    ] {
        assert!(host::resolve_drag_target(&store, &owner, &sid, &member.device_id, &m_key, bad, 20).is_err());
    }

    // 3. drag_operation_targets resolves real parents for all zone actions + SpaceOperationAction::MoveItem.
    let mv_child_op = SpaceOperation {
        op_id: "op-target-mv".into(),
        space_id: sid.clone(),
        sequence: None,
        author_device_id: member.device_id.clone(),
        base_item_revision: hi_item_rev,
        action: SpaceOperationAction::MoveItem,
        target_item_id: Some("child-1".into()),
        access_generation: gen,
        created_at_ms: 20,
        payload_json: "{}".into(),
        signature_b64: String::new(),
    };
    let targets = host::drag_operation_targets(
        &store, &owner, &sid, &member.device_id, &m_key, &serde_json::to_string(&mv_child_op).unwrap(), 20
    ).unwrap();
    assert_eq!(targets["targets"], json!([{ "kind": "card", "id": "child-1", "parent": "shared-zone" }]));

    let dissolve_op = SharedSpaceSyncEngine::sign_zone_command(
        &member,
        &SpaceZoneCommand {
            op_id: "op-target-dis".into(),
            space_id: sid.clone(),
            access_generation: gen,
            created_at_ms: 20,
            kind: SpaceZoneCommandKind::DissolveZone { zone_id: "shared-zone".into(), base_zone_revision: hi_zone_rev },
        },
    ).unwrap();
    let d_targets = host::drag_operation_targets(
        &store, &owner, &sid, &member.device_id, &m_key, &serde_json::to_string(&dissolve_op).unwrap(), 20
    ).unwrap();
    assert_eq!(d_targets["targets"], json!([{ "kind": "zone", "id": "shared-zone", "parent": "" }]));

    let xfer_op = SharedSpaceSyncEngine::sign_zone_command(
        &member,
        &SpaceZoneCommand {
            op_id: "op-target-xfer".into(),
            space_id: sid.clone(),
            access_generation: gen,
            created_at_ms: 20,
            kind: SpaceZoneCommandKind::TransferItemZone {
                item_id: "child-1".into(),
                base_item_revision: hi_item_rev,
                source_zone_id: "shared-zone".into(),
                base_source_zone_revision: hi_zone_rev,
                target_zone_id: "same-id".into(),
                base_target_zone_revision: 2,
                target_world_origin: None,
            },
        },
    ).unwrap();
    let x_targets = host::drag_operation_targets(
        &store, &owner, &sid, &member.device_id, &m_key, &serde_json::to_string(&xfer_op).unwrap(), 20
    ).unwrap();
    assert_eq!(x_targets["targets"], json!([
        { "kind": "card", "id": "child-1", "parent": "shared-zone" },
        { "kind": "zone", "id": "shared-zone", "parent": "" },
        { "kind": "zone", "id": "same-id", "parent": "" },
    ]));

    // Document and op_log are strictly untouched after all read-only drag checks.
    assert_eq!(store.load_space_document(&sid).unwrap().unwrap(), before);

    // 4. Signed final move_canvas_item & move_zone with UInt64 > 2^53 commit exactly once.
    let mv_nested = SharedSpaceSyncEngine::sign_zone_command(
        &member,
        &SpaceZoneCommand {
            op_id: "op-commit-nested".into(),
            space_id: sid.clone(),
            access_generation: gen,
            created_at_ms: 21,
            kind: SpaceZoneCommandKind::MoveCanvasItem {
                item_id: "child-1".into(),
                base_item_revision: hi_item_rev,
                expected_zone_id: Some("shared-zone".into()),
                base_zone_revision: Some(hi_zone_rev),
                target_world_origin: CanvasPoint { x: 145.5, y: 160.25 },
            },
        },
    ).unwrap();
    let mv_nested_json = serde_json::to_string(&mv_nested).unwrap();
    assert_eq!(call_zone(&store, &owner, &sid, &member.device_id, &m_key, &mv_nested_json, 21)["status"], "applied");
    assert_eq!(call_zone(&store, &owner, &sid, &member.device_id, &m_key, &mv_nested_json, 21)["status"], "duplicate");

    let after_nested = store.load_space_document(&sid).unwrap().unwrap();
    assert_eq!(after_nested.canvas_zone("shared-zone").unwrap().revision, hi_zone_rev + 1);
    assert_eq!(after_nested.items.iter().find(|i| i.item_id == "child-1").unwrap().revision, hi_item_rev + 1);
    assert_eq!(after_nested.op_log.len(), before.op_log.len() + 1);

    // Paused and revoked states reject both resolve_drag_target and drag_operation_targets.
    access.pause_space(&sid, &owner.device_id, 30).unwrap();
    assert!(host::resolve_drag_target(
        &store, &owner, &sid, &member.device_id, &m_key,
        host::DragTargetQuery { target_kind: "zone", target_id: "same-id", revision: "2", zone_id: None, zone_revision: None }, 31
    ).is_err());
    assert!(host::drag_operation_targets(&store, &owner, &sid, &member.device_id, &m_key, &mv_nested_json, 31).is_err());
    access.reopen_space(&sid, &owner.device_id, 32).unwrap();
    access.deny_or_revoke_member(&sid, &owner.device_id, &member.device_id, 33).unwrap();
    assert!(host::resolve_drag_target(
        &store, &owner, &sid, &member.device_id, &m_key,
        host::DragTargetQuery { target_kind: "zone", target_id: "same-id", revision: "2", zone_id: None, zone_revision: None }, 34
    ).is_err());
    assert!(host::drag_operation_targets(&store, &owner, &sid, &member.device_id, &m_key, &mv_nested_json, 34).is_err());
}

#[test]
fn organizer_drag_target_and_commit_cover_loose_nested_zone_and_bulk_100_children() {
    use downdone_core::spaces::host::{self, DragTargetQuery, OrganizerDragCommitRequest};
    use downdone_core::spaces::{SpaceBoardPosition, SpaceItem, SpaceItemKind};

    let dir = tempfile::tempdir().unwrap();
    let store = SharedSpaceStore::open(dir.path()).unwrap();
    let owner = SpaceDeviceIdentity::generate().unwrap();
    let access = SharedSpaceAccessController::new(&store);
    let created = access
        .create_space("OrgDrag", SpaceMode::Board, &owner, "Owner", None, Some(86_400), None, 10)
        .unwrap();
    let sid = created.document.space.space_id.clone();
    let invite = created.invite_link;
    let member = SpaceDeviceIdentity::generate().unwrap();
    admit_member(&store, &owner, &invite, &member.device_id, &member.public_key_b64(), SpaceRole::Member, 11);
    let gen = store.load_space_document(&sid).unwrap().unwrap().space.access_generation;
    let hi_item_rev: u64 = 9_007_199_254_740_995;
    let hi_zone_rev: u64 = 9_007_199_254_740_997;

    // Seed guest-authored loose card, nested child, zone, same-id pair, and 100-child bulk zone.
    let mut doc = store.load_space_document(&sid).unwrap().unwrap().migrated_to_canvas().unwrap();
    doc.canvas.as_mut().unwrap().zones = vec![
        downdone_core::spaces::SpaceCanvasZone {
            zone_id: "shared-zone".into(),
            title: "Shared".into(),
            author_device_id: owner.device_id.clone(),
            revision: hi_zone_rev,
            board_position: SpaceBoardPosition { x: 100.0, y: 100.0, width: 400.0, height: 260.0, z_index: 1 },
        },
        downdone_core::spaces::SpaceCanvasZone {
            zone_id: "same-id".into(),
            title: "SameZone".into(),
            author_device_id: owner.device_id.clone(),
            revision: 2,
            board_position: SpaceBoardPosition { x: 700.0, y: 100.0, width: 220.0, height: 160.0, z_index: 2 },
        },
        downdone_core::spaces::SpaceCanvasZone {
            zone_id: "bulk-zone".into(),
            title: "Bulk".into(),
            author_device_id: owner.device_id.clone(),
            revision: 1,
            board_position: SpaceBoardPosition { x: 0.0, y: 700.0, width: 1600.0, height: 1200.0, z_index: 3 },
        },
    ];
    doc.items.push(SpaceItem {
        item_id: "guest-loose".into(),
        space_id: sid.clone(),
        kind: SpaceItemKind::Note,
        author_device_id: member.device_id.clone(),
        parent_folder_id: None,
        zone_id: None,
        title: "GuestLoose".into(),
        note_text: Some("From member".into()),
        link_url: None,
        file: None,
        board_position: Some(SpaceBoardPosition { x: 500.0, y: 200.0, width: 210.0, height: 110.0, z_index: 9 }),
        revision: 3,
        created_at_ms: 10,
        updated_at_ms: 10,
        deleted: false,
    });
    doc.items.push(SpaceItem {
        item_id: "child-1".into(),
        space_id: sid.clone(),
        kind: SpaceItemKind::Note,
        author_device_id: owner.device_id.clone(),
        parent_folder_id: None,
        zone_id: Some("shared-zone".into()),
        title: "Child1".into(),
        note_text: Some("Child".into()),
        link_url: None,
        file: None,
        board_position: Some(SpaceBoardPosition { x: 20.5, y: 30.25, width: 160.0, height: 80.0, z_index: 4 }),
        revision: hi_item_rev,
        created_at_ms: 10,
        updated_at_ms: 10,
        deleted: false,
    });
    doc.items.push(SpaceItem {
        item_id: "same-id".into(),
        space_id: sid.clone(),
        kind: SpaceItemKind::Note,
        author_device_id: owner.device_id.clone(),
        parent_folder_id: None,
        zone_id: None,
        title: "SameCard".into(),
        note_text: None,
        link_url: None,
        file: None,
        board_position: Some(SpaceBoardPosition { x: 700.0, y: 320.0, width: 150.0, height: 80.0, z_index: 5 }),
        revision: 4,
        created_at_ms: 10,
        updated_at_ms: 10,
        deleted: false,
    });
    for i in 0..100 {
        doc.items.push(SpaceItem {
            item_id: format!("bulk-c{i}"),
            space_id: sid.clone(),
            kind: SpaceItemKind::Note,
            author_device_id: owner.device_id.clone(),
            parent_folder_id: None,
            zone_id: Some("bulk-zone".into()),
            title: format!("Bulk {i}"),
            note_text: Some(format!("B{i}")),
            link_url: None,
            file: None,
            board_position: Some(SpaceBoardPosition {
                x: 16.0 + (i % 10) as f64 * 140.0,
                y: 24.0 + (i / 10) as f64 * 100.0,
                width: 120.0,
                height: 80.0,
                z_index: 10 + i,
            }),
            revision: 1,
            created_at_ms: 10,
            updated_at_ms: 10,
            deleted: false,
        });
    }
    store.save_space_document(&doc).unwrap();
    let before = store.load_space_document(&sid).unwrap().unwrap();

    // Non-organizer identity cannot invoke organizer drag target or commit.
    assert!(host::resolve_organizer_drag_target(
        &store, &member, &sid,
        DragTargetQuery { target_kind: "zone", target_id: "same-id", revision: "2", zone_id: None, zone_revision: None },
        20,
    ).is_err());
    assert!(host::organizer_drag_commit(
        &store, &member, &sid,
        OrganizerDragCommitRequest {
            target_kind: "zone", target_id: "same-id", expected_version: "2",
            expected_generation: &gen.to_string(), zone_id: None, x: 1.0, y: 2.0,
        },
        20,
    ).is_err());

    // Read-only target checks (including UInt64 > 2^53 and stale revision denial).
    let z_ok = host::resolve_organizer_drag_target(
        &store, &owner, &sid,
        DragTargetQuery { target_kind: "zone", target_id: "same-id", revision: "2", zone_id: None, zone_revision: None },
        20,
    ).unwrap();
    assert_eq!(z_ok["allowed"], true);
    assert_eq!(z_ok["organizerDeviceId"], owner.device_id);
    assert_eq!(z_ok["version"], "2");

    let stale = host::resolve_organizer_drag_target(
        &store, &owner, &sid,
        DragTargetQuery { target_kind: "zone", target_id: "same-id", revision: "1", zone_id: None, zone_revision: None },
        20,
    ).unwrap();
    assert_eq!(stale["allowed"], false);

    let nested_ok = host::resolve_organizer_drag_target(
        &store, &owner, &sid,
        DragTargetQuery {
            target_kind: "card", target_id: "child-1", revision: &hi_item_rev.to_string(),
            zone_id: Some("shared-zone"), zone_revision: Some(&hi_zone_rev.to_string()),
        },
        20,
    ).unwrap();
    assert_eq!(nested_ok["allowed"], true);
    assert_eq!(nested_ok["version"], format!("{hi_item_rev}:{hi_zone_rev}"));

    // Store untouched before commits.
    assert_eq!(store.load_space_document(&sid).unwrap().unwrap(), before);

    // Wrong generation and stale version denied / conflict without mutation.
    let wrong_gen: serde_json::Value = serde_json::from_str(&host::organizer_drag_commit(
        &store, &owner, &sid,
        OrganizerDragCommitRequest {
            target_kind: "card", target_id: "guest-loose", expected_version: "3",
            expected_generation: &(gen + 1).to_string(), zone_id: None, x: 1.0, y: 2.0,
        },
        21,
    ).unwrap()).unwrap();
    assert_eq!(wrong_gen["status"], "denied");

    let stale_commit: serde_json::Value = serde_json::from_str(&host::organizer_drag_commit(
        &store, &owner, &sid,
        OrganizerDragCommitRequest {
            target_kind: "zone", target_id: "same-id", expected_version: "1",
            expected_generation: &gen.to_string(), zone_id: None, x: 1.0, y: 2.0,
        },
        21,
    ).unwrap()).unwrap();
    assert_eq!(stale_commit["status"], "conflict");
    assert_eq!(store.load_space_document(&sid).unwrap().unwrap(), before);

    // Commit guest-authored loose card -> preserves author, size, z_index.
    let loose_res: serde_json::Value = serde_json::from_str(&host::organizer_drag_commit(
        &store, &owner, &sid,
        OrganizerDragCommitRequest {
            target_kind: "card", target_id: "guest-loose", expected_version: "3",
            expected_generation: &gen.to_string(), zone_id: None, x: 615.5, y: -42.25,
        },
        22,
    ).unwrap()).unwrap();
    assert_eq!(loose_res["status"], "applied");
    let after_loose = store.load_space_document(&sid).unwrap().unwrap();
    let moved_loose = after_loose.items.iter().find(|i| i.item_id == "guest-loose").unwrap();
    assert_eq!(moved_loose.author_device_id, member.device_id);
    assert_eq!(moved_loose.board_position.as_ref().unwrap().x, 615.5);
    assert_eq!(moved_loose.board_position.as_ref().unwrap().y, -42.25);
    assert_eq!(moved_loose.board_position.as_ref().unwrap().width, 210.0);
    assert_eq!(moved_loose.board_position.as_ref().unwrap().height, 110.0);
    assert_eq!(moved_loose.board_position.as_ref().unwrap().z_index, 9);

    // Commit nested child with UInt64 > 2^53.
    let child_res: serde_json::Value = serde_json::from_str(&host::organizer_drag_commit(
        &store, &owner, &sid,
        OrganizerDragCommitRequest {
            target_kind: "card", target_id: "child-1",
            expected_version: &format!("{hi_item_rev}:{hi_zone_rev}"),
            expected_generation: &gen.to_string(), zone_id: Some("shared-zone"),
            x: 135.25, y: 145.5,
        },
        23,
    ).unwrap()).unwrap();
    assert_eq!(child_res["status"], "applied");

    // Commit 100-child bulk-zone move -> 1 opLog entry, 1 zone_delta, child revisions untouched.
    let pre_bulk = store.load_space_document(&sid).unwrap().unwrap();
    let base_seq = pre_bulk.op_log.last().and_then(|o| o.sequence);
    let base_rev = pre_bulk.space.catalog_revision;
    let bulk_res: serde_json::Value = serde_json::from_str(&host::organizer_drag_commit(
        &store, &owner, &sid,
        OrganizerDragCommitRequest {
            target_kind: "zone", target_id: "bulk-zone", expected_version: "1",
            expected_generation: &gen.to_string(), zone_id: None, x: -30.5, y: 725.25,
        },
        24,
    ).unwrap()).unwrap();
    assert_eq!(bulk_res["status"], "applied");
    let post_bulk = store.load_space_document(&sid).unwrap().unwrap();
    assert_eq!(post_bulk.op_log.len(), pre_bulk.op_log.len() + 1);
    for i in 0..100 {
        let c = post_bulk.items.iter().find(|it| it.item_id == format!("bulk-c{i}")).unwrap();
        assert_eq!(c.revision, 1);
    }
    let delta_change = host::catalog_change_for_request(
        &store, &owner, &sid, &member.device_id, &member.public_key_b64(),
        base_rev, gen, base_seq, 65_536, 25,
    ).unwrap();
    let delta_json: serde_json::Value = serde_json::from_str(&delta_change.frame).unwrap();
    assert_eq!(delta_json["zone_delta"]["kind"], "move_zone");
    assert_eq!(delta_json["zone_delta"]["items"].as_array().unwrap().len(), 100);

    // Paused and closed spaces reject organizer drag target and commit.
    let access = SharedSpaceAccessController::new(&store);
    access.pause_space(&sid, &owner.device_id, 30).unwrap();
    assert!(host::organizer_drag_commit(
        &store, &owner, &sid,
        OrganizerDragCommitRequest {
            target_kind: "zone", target_id: "same-id", expected_version: "2",
            expected_generation: &gen.to_string(), zone_id: None, x: 5.0, y: 6.0,
        },
        31,
    ).is_err());
}
