use downdone_core::spaces::{
    host,
    sync::{
        default_board_position, SharedSpaceMoveItemPayload, SharedSpaceOpOutcome,
        SharedSpaceSyncEngine, SharedSpaceSyncError,
    },
    SharedSpaceAccessController, SharedSpaceAccessError, SharedSpaceStore, SpaceCanvasZone,
    SpaceDeviceIdentity, SpaceItem, SpaceItemKind, SpaceMode, SpaceOperation, SpaceOperationAction,
    SpaceRole,
};

#[test]
fn guest_translation_preserves_other_authors_cards_and_authenticates_retries() {
    let tmp = tempfile::tempdir().unwrap();
    let store = SharedSpaceStore::open(tmp.path()).unwrap();
    let access = SharedSpaceAccessController::new(&store);
    let sync = SharedSpaceSyncEngine::new(&store, &access);
    let owner = SpaceDeviceIdentity::generate().unwrap();
    let guest = SpaceDeviceIdentity::generate().unwrap();
    let link = access
        .create_space(
            "Demo",
            SpaceMode::Folder,
            &owner,
            "Owner",
            None,
            None,
            None,
            1,
        )
        .unwrap()
        .invite_link;
    let sid = &link.space_id;
    access
        .submit_join_request(
            sid,
            &link.invite_id,
            Some(&link.invite_secret_hash_hex()),
            &guest.device_id,
            &guest.public_key_b64(),
            "Guest",
            None,
            true,
            2,
        )
        .unwrap();
    access
        .admit_pending_member(
            sid,
            &owner.device_id,
            &guest.device_id,
            SpaceRole::Viewer,
            3,
        )
        .unwrap();
    let load = || store.load_space_document(sid).unwrap().unwrap();
    let mut doc = load().migrated_to_canvas().unwrap();
    let original = default_board_position(0);
    let mut moved = original.clone();
    moved.x = -21.0;
    moved.y = 123.25;
    let item = SpaceItem {
        item_id: "note-one".into(),
        space_id: sid.clone(),
        author_device_id: owner.device_id.clone(),
        parent_folder_id: Some("folder-one".into()),
        zone_id: None,
        title: "Reference".into(),
        note_text: Some("Keep".into()),
        kind: SpaceItemKind::Note,
        link_url: None,
        file: None,
        board_position: Some(original.clone()),
        revision: 1,
        created_at_ms: 1,
        updated_at_ms: 1,
        deleted: false,
    };
    doc.items.push(item.clone());
    doc.canvas.as_mut().unwrap().zones.push(SpaceCanvasZone {
        zone_id: "zone-one".into(),
        title: "Zone".into(),
        author_device_id: owner.device_id.clone(),
        revision: 1,
        board_position: original.clone(),
    });
    doc.items.push(SpaceItem {
        item_id: "note-zone".into(),
        zone_id: Some("zone-one".into()),
        ..item.clone()
    });
    store.save_space_document(&doc).unwrap();
    let unsigned = SpaceOperation {
        op_id: "op-move-guest".into(),
        space_id: sid.clone(),
        sequence: None,
        author_device_id: guest.device_id.clone(),
        base_item_revision: 1,
        action: SpaceOperationAction::MoveItem,
        target_item_id: Some(item.item_id.clone()),
        access_generation: doc.space.access_generation,
        created_at_ms: 10,
        payload_json: serde_json::to_string(&SharedSpaceMoveItemPayload {
            parent_folder_id: None,
            board_position: Some(moved.clone()),
        })
        .unwrap(),
        signature_b64: String::new(),
    };
    let op = guest.sign_operation(unsigned.clone()).unwrap();
    let apply = |op: &SpaceOperation| sync.apply_guest_move(sid, &guest.device_id, op, 11);
    assert!(matches!(
        apply(&op),
        Err(SharedSpaceSyncError::Access(
            SharedSpaceAccessError::UnauthorizedRole
        ))
    ));
    access
        .change_member_role(
            sid,
            &owner.device_id,
            &guest.device_id,
            SpaceRole::Member,
            5,
        )
        .unwrap();
    let before = load();
    assert!(sync.apply_signed_operation(sid, &op, 11).is_err());
    assert!(sync
        .apply_guest_move(sid, &owner.device_id, &op, 11)
        .is_err());
    for forbidden in [
        SpaceOperation {
            sequence: Some(5),
            ..unsigned.clone()
        },
        SpaceOperation {
            action: SpaceOperationAction::DeleteItem,
            ..unsigned.clone()
        },
        SpaceOperation {
            payload_json: " ".repeat(4097),
            ..unsigned.clone()
        },
    ] {
        assert!(apply(&guest.sign_operation(forbidden).unwrap()).is_err());
    }
    for inside_frame in [false, true] {
        let mut payload: serde_json::Value = serde_json::from_str(&unsigned.payload_json).unwrap();
        let target = if inside_frame {
            &mut payload["board_position"]
        } else {
            &mut payload
        };
        target["author_device_id"] = serde_json::json!(&guest.device_id);
        let forged = guest
            .sign_operation(SpaceOperation {
                payload_json: payload.to_string(),
                ..unsigned.clone()
            })
            .unwrap();
        assert!(apply(&forged).is_err());
    }
    let zone_op = guest
        .sign_operation(SpaceOperation {
            target_item_id: Some("note-zone".into()),
            ..unsigned.clone()
        })
        .unwrap();
    assert!(apply(&zone_op).is_err());
    for index in 0..5 {
        let mut payload = SharedSpaceMoveItemPayload {
            parent_folder_id: None,
            board_position: Some(moved.clone()),
        };
        match index {
            0 => payload.board_position.as_mut().unwrap().width += 1.,
            1 => payload.board_position.as_mut().unwrap().height += 1.,
            2 => payload.board_position.as_mut().unwrap().z_index += 1,
            3 => payload.parent_folder_id = Some("folder-two".into()),
            _ => payload.board_position = None,
        }
        let attack = guest
            .sign_operation(SpaceOperation {
                payload_json: serde_json::to_string(&payload).unwrap(),
                ..unsigned.clone()
            })
            .unwrap();
        assert!(apply(&attack).is_err());
    }
    assert_eq!(load(), before);

    let key = guest.public_key_b64();
    let send = |identity: &SpaceDeviceIdentity, peer_key: &str, operation: &SpaceOperation| {
        let reply = host::guest_move(
            &store,
            identity,
            sid,
            &guest.device_id,
            peer_key,
            &serde_json::to_string(operation).unwrap(),
            11,
        )
        .unwrap();
        serde_json::from_str::<serde_json::Value>(&reply).unwrap()
    };
    let page = host::catalog_page(
        &store,
        &owner,
        sid,
        &guest.device_id,
        &key,
        None,
        0,
        16384,
        11,
    )
    .unwrap();
    let page: serde_json::Value = serde_json::from_str(&page).unwrap();
    assert_eq!(page["items"][0]["item_revision"], "1");
    assert_eq!(
        page["items"][0]["access_generation"],
        doc.space.access_generation.to_string()
    );
    assert_eq!(page["items"][1]["zone_id"], "zone-one");
    assert!(host::guest_move(
        &store,
        &owner,
        sid,
        &guest.device_id,
        &key,
        &" ".repeat(4097),
        11
    )
    .is_err());
    assert_eq!(send(&guest, &key, &op)["status"], "denied");
    assert_eq!(
        send(&owner, &owner.public_key_b64(), &op)["status"],
        "denied"
    );
    assert_eq!(load(), before);
    let result = send(&owner, &key, &op);
    assert_eq!(
        result,
        serde_json::json!({"type":"SPACE_MOVE_RESULT","id":op.op_id,"revision":load().space.catalog_revision.to_string(),"status":"applied"})
    );
    assert_eq!(send(&owner, &key, &op)["status"], "duplicate");
    assert_eq!(
        send(&owner, &owner.public_key_b64(), &op)["status"],
        "denied"
    );
    let accepted = load();
    assert_eq!(
        accepted.items[0],
        SpaceItem {
            board_position: Some(moved.clone()),
            updated_at_ms: 10,
            revision: 2,
            ..item
        }
    );
    let retry = guest.sign_operation(unsigned.clone()).unwrap();
    assert_eq!(
        apply(&retry).unwrap(),
        SharedSpaceOpOutcome::Duplicate {
            existing_sequence: 1
        }
    );
    let mut invalid = retry.clone();
    invalid.signature_b64.clear();
    assert!(matches!(
        apply(&invalid),
        Err(SharedSpaceSyncError::Crypto(_))
    ));
    let collision = guest
        .sign_operation(SpaceOperation {
            created_at_ms: 20,
            ..unsigned.clone()
        })
        .unwrap();
    assert!(matches!(
        apply(&collision),
        Err(SharedSpaceSyncError::InvalidOperationPayload(_))
    ));
    let forged = owner
        .sign_operation(SpaceOperation {
            author_device_id: owner.device_id.clone(),
            ..unsigned.clone()
        })
        .unwrap();
    assert!(apply(&forged).is_err());
    let stale = guest
        .sign_operation(SpaceOperation {
            op_id: "op-stale".into(),
            ..unsigned.clone()
        })
        .unwrap();
    assert_eq!(
        apply(&stale).unwrap(),
        SharedSpaceOpOutcome::PositionConflict {
            item_id: "note-one".into(),
            server_revision: 2,
            accepted_position: Some(moved),
        }
    );
    assert_eq!(send(&owner, &key, &stale)["status"], "conflict");
    assert_eq!(load(), accepted);
    access
        .change_member_role(
            sid,
            &owner.device_id,
            &guest.device_id,
            SpaceRole::Viewer,
            25,
        )
        .unwrap();
    assert!(matches!(
        apply(&op),
        Err(SharedSpaceSyncError::Access(
            SharedSpaceAccessError::StaleAccessGeneration
        ))
    ));
    assert_eq!(send(&owner, &key, &op)["status"], "denied");
    let current = guest
        .sign_operation(SpaceOperation {
            access_generation: load().space.access_generation,
            op_id: "op-viewer".into(),
            base_item_revision: 2,
            ..unsigned
        })
        .unwrap();
    assert!(matches!(
        apply(&current),
        Err(SharedSpaceSyncError::Access(
            SharedSpaceAccessError::UnauthorizedRole
        ))
    ));
}

#[test]
fn drag_version_and_drag_target_check_rights_revision_and_never_mutate_document() {
    let tmp = tempfile::tempdir().unwrap();
    let store = SharedSpaceStore::open(tmp.path()).unwrap();
    let access = SharedSpaceAccessController::new(&store);
    let owner = SpaceDeviceIdentity::generate().unwrap();
    let member = SpaceDeviceIdentity::generate().unwrap();
    let viewer = SpaceDeviceIdentity::generate().unwrap();
    let link = access
        .create_space("DragHost", SpaceMode::Board, &owner, "Owner", None, Some(86_400), None, 10)
        .unwrap()
        .invite_link;
    let sid = &link.space_id;
    for (peer, role) in [(&member, SpaceRole::Member), (&viewer, SpaceRole::Viewer)] {
        access
            .submit_join_request(
                sid,
                &link.invite_id,
                Some(&link.invite_secret_hash_hex()),
                &peer.device_id,
                &peer.public_key_b64(),
                "Peer",
                None,
                true,
                11,
            )
            .unwrap();
        access
            .admit_pending_member(sid, &owner.device_id, &peer.device_id, role, 12)
            .unwrap();
    }
    let mut doc = store.load_space_document(sid).unwrap().unwrap().migrated_to_canvas().unwrap();
    let pos = default_board_position(0);
    doc.canvas.as_mut().unwrap().zones.push(SpaceCanvasZone {
        zone_id: "z-1".into(),
        title: "Zone".into(),
        author_device_id: owner.device_id.clone(),
        revision: 1,
        board_position: pos.clone(),
    });
    let loose = SpaceItem {
        item_id: "loose-1".into(),
        space_id: sid.clone(),
        author_device_id: owner.device_id.clone(),
        parent_folder_id: None,
        zone_id: None,
        title: "Loose".into(),
        note_text: Some("Text".into()),
        kind: SpaceItemKind::Note,
        link_url: None,
        file: None,
        board_position: Some(pos.clone()),
        revision: 3,
        created_at_ms: 12,
        updated_at_ms: 12,
        deleted: false,
    };
    let child = SpaceItem {
        item_id: "child-1".into(),
        zone_id: Some("z-1".into()),
        ..loose.clone()
    };
    let deleted = SpaceItem {
        item_id: "gone-1".into(),
        deleted: true,
        ..loose.clone()
    };
    doc.items = vec![loose.clone(), child, deleted];
    store.save_space_document(&doc).unwrap();
    let before = store.load_space_document(sid).unwrap().unwrap();
    let m_key = member.public_key_b64();
    let v_key = viewer.public_key_b64();

    // v2 snapshot includes cursor_version: 1 and drag_version: 1 within exact byte budget; v1 omits both.
    let v2: serde_json::Value = serde_json::from_str(
        &host::catalog_page_for_request(
            &store,
            &owner,
            sid,
            &member.device_id,
            &m_key,
            host::CatalogRequest {
                catalog_version: Some(2),
                access_generation: None,
                revision: None,
                offset: 0,
            },
            65_536,
            20,
        )
        .unwrap(),
    )
    .unwrap();
    assert_eq!(v2["cursor_version"], 1);
    assert_eq!(v2["drag_version"], 1);
    assert_eq!(v2["zone_drag_version"], 1);
    let exact_len = v2.to_string().len();
    assert!(host::catalog_page_for_request(
        &store,
        &owner,
        sid,
        &member.device_id,
        &m_key,
        host::CatalogRequest {
            catalog_version: Some(2),
            access_generation: None,
            revision: None,
            offset: 0,
        },
        exact_len,
        20,
    )
    .is_ok());
    let v1: serde_json::Value = serde_json::from_str(
        &host::catalog_page_for_request(
            &store,
            &owner,
            sid,
            &member.device_id,
            &m_key,
            host::CatalogRequest {
                catalog_version: Some(1),
                access_generation: None,
                revision: None,
                offset: 0,
            },
            65_536,
            20,
        )
        .unwrap(),
    )
    .unwrap();
    assert!(v1.get("cursor_version").is_none());
    assert!(v1.get("drag_version").is_none());
    assert!(v1.get("zone_drag_version").is_none());

    // drag_target allows member on exact loose card revision, denies viewer/nested/deleted/stale/missing.
    let ok = host::drag_target(&store, &owner, sid, &member.device_id, &m_key, "loose-1", "3", 20).unwrap();
    assert_eq!(ok["allowed"], true);
    assert_eq!(ok["generation"], before.space.access_generation.to_string());
    assert_eq!(ok["version"], "3");
    for (peer_id, peer_key, item_id, rev) in [
        (viewer.device_id.as_str(), v_key.as_str(), "loose-1", "3"),
        (member.device_id.as_str(), m_key.as_str(), "child-1", "3"),
        (member.device_id.as_str(), m_key.as_str(), "gone-1", "3"),
        (member.device_id.as_str(), m_key.as_str(), "loose-1", "2"),
        (member.device_id.as_str(), m_key.as_str(), "missing", "3"),
    ] {
        let res = host::drag_target(&store, &owner, sid, peer_id, peer_key, item_id, rev, 20).unwrap();
        assert_eq!(res["allowed"], false, "expected denied for {item_id} rev={rev}");
    }
    assert!(host::drag_target(&store, &owner, sid, &member.device_id, &v_key, "loose-1", "3", 20).is_err());
    assert!(host::drag_target(&store, &owner, sid, &member.device_id, &m_key, "bad|id", "3", 20).is_err());
    assert_eq!(store.load_space_document(sid).unwrap().unwrap(), before);

    // Paused room and revoked member are rejected.
    access.pause_space(sid, &owner.device_id, 21).unwrap();
    assert!(host::drag_target(&store, &owner, sid, &member.device_id, &m_key, "loose-1", "3", 22).is_err());
    access.reopen_space(sid, &owner.device_id, 23).unwrap();
    access.deny_or_revoke_member(sid, &owner.device_id, &member.device_id, 24).unwrap();
    assert!(host::drag_target(&store, &owner, sid, &member.device_id, &m_key, "loose-1", "3", 25).is_err());
}
