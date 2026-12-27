use downdone_core::spaces::{
    host,
    sync::{
        SharedSpaceMoveItemPayload, SharedSpaceOpOutcome, SharedSpaceSyncEngine,
        SharedSpaceSyncError, SpaceZoneCommand, SpaceZoneCommandKind,
    },
    CanvasPoint, SharedSpaceAccessController, SharedSpaceAccessError, SharedSpaceStore,
    SpaceBoardPosition, SpaceClosedTombstone, SpaceCryptoError, SpaceDeviceIdentity,
    SpaceFileAvailability, SpaceFileMetadata, SpaceItem, SpaceItemKind, SpaceLocalFileBinding,
    SpaceMode, SpaceOperation, SpaceOperationAction, SpaceRemoteRegistration,
    SpaceRemoteRegistrationState, SpaceRole,
};
use std::collections::HashSet;
use std::fs;
use std::path::PathBuf;
use tempfile::TempDir;

struct TestHarness {
    dir: TempDir,
    store: SharedSpaceStore,
    space_id: String,
    organizer: SpaceDeviceIdentity,
    member_a: SpaceDeviceIdentity,
    member_b: SpaceDeviceIdentity,
    viewer: SpaceDeviceIdentity,
    pending: SpaceDeviceIdentity,
}

impl TestHarness {
    fn new(mode: SpaceMode) -> Self {
        let dir = TempDir::new().unwrap();
        let store = SharedSpaceStore::open(dir.path()).unwrap();
        let access = SharedSpaceAccessController::new(&store);
        let organizer = SpaceDeviceIdentity::generate().unwrap();
        let member_a = SpaceDeviceIdentity::generate().unwrap();
        let member_b = SpaceDeviceIdentity::generate().unwrap();
        let viewer = SpaceDeviceIdentity::generate().unwrap();
        let pending = SpaceDeviceIdentity::generate().unwrap();

        let created = access
            .create_space(
                "Zones Sync Room",
                mode,
                &organizer,
                "Organizer",
                None,
                if mode == SpaceMode::Board {
                    Some(3_600)
                } else {
                    None
                },
                None,
                1_000,
            )
            .unwrap();
        let sid = created.document.space.space_id.clone();
        let link = &created.invite_link;

        for (id, name, role_opt) in [
            (&member_a, "Member A", Some(SpaceRole::Member)),
            (&member_b, "Member B", Some(SpaceRole::Member)),
            (&viewer, "Viewer", Some(SpaceRole::Viewer)),
            (&pending, "Pending", None),
        ] {
            access
                .submit_join_request(
                    &sid,
                    &link.invite_id,
                    Some(&link.invite_secret_hash_hex()),
                    &id.device_id,
                    &id.public_key_b64(),
                    name,
                    None,
                    false,
                    1_010,
                )
                .unwrap();
            if let Some(role) = role_opt {
                access
                    .admit_pending_member(&sid, &organizer.device_id, &id.device_id, role, 1_020)
                    .unwrap();
            }
        }

        Self {
            dir,
            store,
            space_id: sid,
            organizer,
            member_a,
            member_b,
            viewer,
            pending,
        }
    }

    fn doc(&self) -> downdone_core::spaces::SharedSpaceDocument {
        self.store
            .load_space_document(&self.space_id)
            .unwrap()
            .unwrap()
    }

    fn access_gen(&self) -> u64 {
        self.doc().space.access_generation
    }

    fn add_note(&self, item_id: &str, author_id: &str, x: f64, y: f64, z_index: i64) {
        let mut doc = self.doc();
        doc.items.push(SpaceItem {
            item_id: item_id.to_string(),
            space_id: self.space_id.clone(),
            kind: SpaceItemKind::Note,
            author_device_id: author_id.to_string(),
            parent_folder_id: Some("folder-root".to_string()),
            zone_id: None,
            title: format!("Note {item_id}"),
            note_text: Some(format!("Content {item_id}")),
            link_url: None,
            file: None,
            board_position: Some(SpaceBoardPosition {
                x,
                y,
                width: 240.0,
                height: 160.0,
                z_index,
            }),
            revision: 1,
            created_at_ms: 1_050,
            updated_at_ms: 1_050,
            deleted: false,
        });
        self.store.save_space_document(&doc).unwrap();
    }

    fn apply_cmd(
        &self,
        actor: &SpaceDeviceIdentity,
        op_id: &str,
        kind: SpaceZoneCommandKind,
        now_ms: i64,
    ) -> Result<SharedSpaceOpOutcome, SharedSpaceSyncError> {
        let access = SharedSpaceAccessController::new(&self.store);
        let sync = SharedSpaceSyncEngine::new(&self.store, &access);
        let cmd = SpaceZoneCommand {
            op_id: op_id.to_string(),
            space_id: self.space_id.clone(),
            access_generation: self.access_gen(),
            created_at_ms: now_ms,
            kind,
        };
        sync.apply_zone_command(&self.space_id, actor, &cmd, now_ms)
    }

    fn zone_rev(&self, zone_id: &str) -> u64 {
        self.doc().canvas_zone(zone_id).unwrap().revision
    }

    fn item_rev(&self, item_id: &str) -> u64 {
        self.doc()
            .items
            .iter()
            .find(|i| i.item_id == item_id)
            .unwrap()
            .revision
    }
}

fn zone_frame(x: f64, y: f64) -> SpaceBoardPosition {
    SpaceBoardPosition {
        x,
        y,
        width: 400.0,
        height: 300.0,
        z_index: 1,
    }
}

#[test]
fn roles_ownership_spoofing_and_cross_space_checks_are_enforced() {
    let h = TestHarness::new(SpaceMode::Folder);
    h.add_note("org-card", &h.organizer.device_id, 10.0, 20.0, 2);
    h.add_note("mem-b-card", &h.member_b.device_id, 50.0, 60.0, 3);

    let access = SharedSpaceAccessController::new(&h.store);
    let sync = SharedSpaceSyncEngine::new(&h.store, &access);

    // Member A creates a zone; author is always taken from verified identity.
    assert!(matches!(
        h.apply_cmd(
            &h.member_a,
            "op-create-a",
            SpaceZoneCommandKind::CreateZone {
                zone_id: "zone-a".into(),
                title: "A Zone".into(),
                board_position: zone_frame(-40.0, 20.0),
            },
            2_000,
        )
        .unwrap(),
        SharedSpaceOpOutcome::Applied { .. }
    ));
    assert_eq!(
        h.doc().canvas_zone("zone-a").unwrap().author_device_id,
        h.member_a.device_id
    );

    // Organizer creates zone-org.
    assert!(matches!(
        h.apply_cmd(
            &h.organizer,
            "op-create-org",
            SpaceZoneCommandKind::CreateZone {
                zone_id: "zone-org".into(),
                title: "Org Zone".into(),
                board_position: zone_frame(300.0, -50.0),
            },
            2_010,
        )
        .unwrap(),
        SharedSpaceOpOutcome::Applied { .. }
    ));

    let before_viewer = h.doc();
    // Viewer is denied on every zone operation.
    for (idx, kind) in [
        SpaceZoneCommandKind::CreateZone {
            zone_id: "zone-v".into(),
            title: "V".into(),
            board_position: zone_frame(0.0, 0.0),
        },
        SpaceZoneCommandKind::RenameZone {
            zone_id: "zone-a".into(),
            base_zone_revision: 1,
            title: "No".into(),
        },
        SpaceZoneCommandKind::MoveZone {
            zone_id: "zone-a".into(),
            base_zone_revision: 1,
            world_origin: CanvasPoint { x: 1.0, y: 2.0 },
        },
        SpaceZoneCommandKind::DissolveZone {
            zone_id: "zone-a".into(),
            base_zone_revision: 1,
        },
        SpaceZoneCommandKind::PutItemInZone {
            item_id: "org-card".into(),
            base_item_revision: 1,
            target_zone_id: "zone-a".into(),
            base_target_zone_revision: 1,
            target_world_origin: None,
        },
        SpaceZoneCommandKind::MoveCanvasItem {
            item_id: "org-card".into(),
            base_item_revision: 1,
            expected_zone_id: None,
            base_zone_revision: None,
            target_world_origin: CanvasPoint { x: 1.0, y: 2.0 },
        },
        SpaceZoneCommandKind::TransferItemZone {
            item_id: "org-card".into(),
            base_item_revision: 1,
            source_zone_id: "zone-a".into(),
            base_source_zone_revision: 1,
            target_zone_id: "zone-org".into(),
            base_target_zone_revision: 1,
            target_world_origin: None,
        },
        SpaceZoneCommandKind::ExtractItemFromZone {
            item_id: "org-card".into(),
            base_item_revision: 1,
            source_zone_id: "zone-a".into(),
            base_source_zone_revision: 1,
            target_world_origin: None,
        },
    ]
    .into_iter()
    .enumerate()
    {
        assert!(matches!(
            h.apply_cmd(&h.viewer, &format!("op-v-{idx}"), kind, 2_020),
            Err(SharedSpaceSyncError::Access(
                SharedSpaceAccessError::UnauthorizedRole
            ))
        ));
    }
    assert_eq!(h.doc(), before_viewer);

    // Pending member is denied.
    assert!(matches!(
        h.apply_cmd(
            &h.pending,
            "op-pending",
            SpaceZoneCommandKind::MoveZone {
                zone_id: "zone-a".into(),
                base_zone_revision: 1,
                world_origin: CanvasPoint { x: 0.0, y: 0.0 },
            },
            2_030,
        ),
        Err(SharedSpaceSyncError::Access(
            SharedSpaceAccessError::NotAdmitted
        ))
    ));

    // Member A CAN move shared cards (Organizer's & Member B's) and move Organizer's zone.
    h.apply_cmd(
        &h.member_a,
        "op-move-org-zone",
        SpaceZoneCommandKind::MoveZone {
            zone_id: "zone-org".into(),
            base_zone_revision: 1,
            world_origin: CanvasPoint { x: 320.0, y: -40.0 },
        },
        2_040,
    )
    .unwrap();
    h.apply_cmd(
        &h.member_a,
        "op-put-org-card",
        SpaceZoneCommandKind::PutItemInZone {
            item_id: "org-card".into(),
            base_item_revision: 1,
            target_zone_id: "zone-a".into(),
            base_target_zone_revision: 1,
            target_world_origin: None,
        },
        2_050,
    )
    .unwrap();
    assert_eq!(
        h.doc().items[0].author_device_id,
        h.organizer.device_id,
        "moving shared card must not change author"
    );
    h.apply_cmd(
        &h.member_a,
        "op-transfer-org-card",
        SpaceZoneCommandKind::TransferItemZone {
            item_id: "org-card".into(),
            base_item_revision: h.item_rev("org-card"),
            source_zone_id: "zone-a".into(),
            base_source_zone_revision: h.zone_rev("zone-a"),
            target_zone_id: "zone-org".into(),
            base_target_zone_revision: h.zone_rev("zone-org"),
            target_world_origin: None,
        },
        2_060,
    )
    .unwrap();
    h.apply_cmd(
        &h.member_a,
        "op-extract-org-card",
        SpaceZoneCommandKind::ExtractItemFromZone {
            item_id: "org-card".into(),
            base_item_revision: h.item_rev("org-card"),
            source_zone_id: "zone-org".into(),
            base_source_zone_revision: h.zone_rev("zone-org"),
            target_world_origin: None,
        },
        2_070,
    )
    .unwrap();

    // Member B CANNOT rename or dissolve Member A's zone (even with stale revision!).
    let before_unauth = h.doc();
    for kind in [
        SpaceZoneCommandKind::RenameZone {
            zone_id: "zone-a".into(),
            base_zone_revision: 999,
            title: "Hijack".into(),
        },
        SpaceZoneCommandKind::DissolveZone {
            zone_id: "zone-a".into(),
            base_zone_revision: 999,
        },
    ] {
        assert!(matches!(
            h.apply_cmd(&h.member_b, "op-b-unauth", kind, 2_080),
            Err(SharedSpaceSyncError::Access(
                SharedSpaceAccessError::UnauthorizedRole
            ))
        ));
    }
    assert_eq!(h.doc(), before_unauth);

    // Member A CAN rename own zone, and Organizer CAN rename and dissolve Member A's zone.
    h.apply_cmd(
        &h.member_a,
        "op-a-rename",
        SpaceZoneCommandKind::RenameZone {
            zone_id: "zone-a".into(),
            base_zone_revision: h.zone_rev("zone-a"),
            title: "A Renamed".into(),
        },
        2_090,
    )
    .unwrap();
    h.apply_cmd(
        &h.organizer,
        "op-org-rename-a",
        SpaceZoneCommandKind::RenameZone {
            zone_id: "zone-a".into(),
            base_zone_revision: h.zone_rev("zone-a"),
            title: "Moderated".into(),
        },
        2_100,
    )
    .unwrap();
    assert_eq!(h.doc().canvas_zone("zone-a").unwrap().title, "Moderated");

    // Injected author_device_id in payload_json is rejected by deny_unknown_fields.
    let spoofed_payload = serde_json::json!({
        "zone_id": "zone-spoof",
        "title": "Spoof",
        "board_position": zone_frame(0.0, 0.0),
        "author_device_id": h.organizer.device_id,
    })
    .to_string();
    let spoofed_op = h
        .member_a
        .sign_operation(SpaceOperation {
            op_id: "op-spoof-field".into(),
            space_id: h.space_id.clone(),
            sequence: None,
            author_device_id: h.member_a.device_id.clone(),
            base_item_revision: 0,
            action: SpaceOperationAction::CreateZone,
            target_item_id: None,
            access_generation: h.access_gen(),
            created_at_ms: 2_110,
            payload_json: spoofed_payload,
            signature_b64: String::new(),
        })
        .unwrap();
    assert!(matches!(
        sync.apply_authenticated_zone_operation(
            &h.space_id,
            &h.member_a.device_id,
            &h.member_a.public_key_b64(),
            &spoofed_op,
            2_110,
        ),
        Err(SharedSpaceSyncError::InvalidOperationPayload(_))
    ));

    // Mismatched authenticated actor vs signed op author is rejected.
    let op_by_a = SharedSpaceSyncEngine::sign_zone_command(
        &h.member_a,
        &SpaceZoneCommand {
            op_id: "op-actor-mismatch".into(),
            space_id: h.space_id.clone(),
            access_generation: h.access_gen(),
            created_at_ms: 2_120,
            kind: SpaceZoneCommandKind::CreateZone {
                zone_id: "zone-mismatch".into(),
                title: "Mismatch".into(),
                board_position: zone_frame(0.0, 0.0),
            },
        },
    )
    .unwrap();
    assert!(matches!(
        sync.apply_authenticated_zone_operation(
            &h.space_id,
            &h.member_b.device_id,
            &h.member_b.public_key_b64(),
            &op_by_a,
            2_120,
        ),
        Err(SharedSpaceSyncError::Access(
            SharedSpaceAccessError::UnauthorizedRole
        ))
    ));

    // Forged keypair claiming organizer's device_id is rejected.
    let imposter = SpaceDeviceIdentity::generate().unwrap();
    let imposter_op = imposter
        .sign_operation(SpaceOperation {
            op_id: "op-imposter".into(),
            space_id: h.space_id.clone(),
            sequence: None,
            author_device_id: h.organizer.device_id.clone(),
            base_item_revision: 0,
            action: SpaceOperationAction::CreateZone,
            target_item_id: None,
            access_generation: h.access_gen(),
            created_at_ms: 2_130,
            payload_json: serde_json::json!({
                "zone_id": "zone-imp",
                "title": "Imp",
                "board_position": zone_frame(0.0, 0.0),
            })
            .to_string(),
            signature_b64: String::new(),
        })
        .unwrap();
    assert!(matches!(
        sync.apply_authenticated_zone_operation(
            &h.space_id,
            &h.organizer.device_id,
            &imposter.public_key_b64(),
            &imposter_op,
            2_130,
        ),
        Err(SharedSpaceSyncError::Access(
            SharedSpaceAccessError::UnauthorizedRole
        ))
    ));
    assert!(matches!(
        sync.apply_signed_operation(&h.space_id, &imposter_op, 2_130),
        Err(SharedSpaceSyncError::Crypto(
            SpaceCryptoError::InvalidSignature
        ))
    ));

    // Cross-space operation is rejected without mutating either space.
    let h2 = TestHarness::new(SpaceMode::Folder);
    let doc1_before = h.doc();
    let doc2_before = h2.doc();
    let wrong_space_cmd = SpaceZoneCommand {
        op_id: "op-cross-space".into(),
        space_id: h.space_id.clone(),
        access_generation: h.access_gen(),
        created_at_ms: 2_140,
        kind: SpaceZoneCommandKind::CreateZone {
            zone_id: "zone-cross".into(),
            title: "Cross".into(),
            board_position: zone_frame(0.0, 0.0),
        },
    };
    let access2 = SharedSpaceAccessController::new(&h2.store);
    let sync2 = SharedSpaceSyncEngine::new(&h2.store, &access2);
    assert!(matches!(
        sync2.apply_zone_command(&h2.space_id, &h.member_a, &wrong_space_cmd, 2_140),
        Err(SharedSpaceSyncError::Crypto(SpaceCryptoError::WrongSpace))
    ));
    assert_eq!(h.doc(), doc1_before);
    assert_eq!(h2.doc(), doc2_before);

    // Organizer dissolves Member A's zone.
    h.apply_cmd(
        &h.organizer,
        "op-org-dissolve-a",
        SpaceZoneCommandKind::DissolveZone {
            zone_id: "zone-a".into(),
            base_zone_revision: h.zone_rev("zone-a"),
        },
        2_150,
    )
    .unwrap();
    assert!(h.doc().canvas_zone("zone-a").is_none());

    // Revoking Member A invalidates old generation and blocks both retries and new ops.
    let old_op_from_a = SharedSpaceSyncEngine::sign_zone_command(
        &h.member_a,
        &SpaceZoneCommand {
            op_id: "op-a-rename".into(),
            space_id: h.space_id.clone(),
            access_generation: h.access_gen(),
            created_at_ms: 2_090,
            kind: SpaceZoneCommandKind::RenameZone {
                zone_id: "zone-a".into(),
                base_zone_revision: 1,
                title: "A Renamed".into(),
            },
        },
    )
    .unwrap();
    access
        .deny_or_revoke_member(&h.space_id, &h.organizer.device_id, &h.member_a.device_id, 2_200)
        .unwrap();
    assert!(matches!(
        sync.apply_authenticated_zone_operation(
            &h.space_id,
            &h.member_a.device_id,
            &h.member_a.public_key_b64(),
            &old_op_from_a,
            2_210,
        ),
        Err(SharedSpaceSyncError::Access(
            SharedSpaceAccessError::StaleAccessGeneration
        ))
    ));
    assert!(matches!(
        h.apply_cmd(
            &h.member_a,
            "op-a-after-revoke",
            SpaceZoneCommandKind::MoveZone {
                zone_id: "zone-org".into(),
                base_zone_revision: h.zone_rev("zone-org"),
                world_origin: CanvasPoint { x: 0.0, y: 0.0 },
            },
            2_210,
        ),
        Err(SharedSpaceSyncError::Access(
            SharedSpaceAccessError::NotAdmitted
        ))
    ));
}

#[test]
fn conflicts_in_both_orders_membership_invalidation_and_dedup() {
    // --- Order A: MoveZone first, then stale MoveCanvasItem conflicts ---
    let h_a = TestHarness::new(SpaceMode::Folder);
    h_a.add_note("card-1", &h_a.organizer.device_id, 50.0, 60.0, 2);
    h_a.apply_cmd(
        &h_a.organizer,
        "op-z1",
        SpaceZoneCommandKind::CreateZone {
            zone_id: "z1".into(),
            title: "Z1".into(),
            board_position: zone_frame(0.0, 0.0),
        },
        2_000,
    )
    .unwrap();
    h_a.apply_cmd(
        &h_a.organizer,
        "op-put",
        SpaceZoneCommandKind::PutItemInZone {
            item_id: "card-1".into(),
            base_item_revision: 1,
            target_zone_id: "z1".into(),
            base_target_zone_revision: 1,
            target_world_origin: None,
        },
        2_010,
    )
    .unwrap();
    let base_z = h_a.zone_rev("z1");
    let base_c = h_a.item_rev("card-1");

    let rev_before = h_a.doc().space.catalog_revision;
    let applied_zone = h_a
        .apply_cmd(
            &h_a.member_a,
            "op-move-zone",
            SpaceZoneCommandKind::MoveZone {
                zone_id: "z1".into(),
                base_zone_revision: base_z,
                world_origin: CanvasPoint { x: 100.0, y: 50.0 },
            },
            2_020,
        )
        .unwrap();
    assert!(matches!(
        applied_zone,
        SharedSpaceOpOutcome::Applied { catalog_revision, .. } if catalog_revision == rev_before + 1
    ));
    let after_zone = h_a.doc();
    assert_eq!(
        h_a.apply_cmd(
            &h_a.member_b,
            "op-move-card-stale",
            SpaceZoneCommandKind::MoveCanvasItem {
                item_id: "card-1".into(),
                base_item_revision: base_c,
                expected_zone_id: Some("z1".into()),
                base_zone_revision: Some(base_z),
                target_world_origin: CanvasPoint { x: 75.0, y: 80.0 },
            },
            2_030,
        )
        .unwrap(),
        SharedSpaceOpOutcome::ZoneConflict {
            zone_id: "z1".into(),
            server_zone_revision: Some(base_z + 1),
            item_id: Some("card-1".into()),
            server_item_revision: Some(base_c),
            server_item_zone_id: Some("z1".into()),
        }
    );
    assert_eq!(h_a.doc(), after_zone);

    // --- Order B: MoveCanvasItem first, then stale MoveZone conflicts ---
    let h_b = TestHarness::new(SpaceMode::Folder);
    h_b.add_note("card-1", &h_b.organizer.device_id, 50.0, 60.0, 2);
    h_b.apply_cmd(
        &h_b.organizer,
        "op-z1",
        SpaceZoneCommandKind::CreateZone {
            zone_id: "z1".into(),
            title: "Z1".into(),
            board_position: zone_frame(0.0, 0.0),
        },
        2_000,
    )
    .unwrap();
    h_b.apply_cmd(
        &h_b.organizer,
        "op-put",
        SpaceZoneCommandKind::PutItemInZone {
            item_id: "card-1".into(),
            base_item_revision: 1,
            target_zone_id: "z1".into(),
            base_target_zone_revision: 1,
            target_world_origin: None,
        },
        2_010,
    )
    .unwrap();
    let base_z = h_b.zone_rev("z1");
    let base_c = h_b.item_rev("card-1");

    h_b.apply_cmd(
        &h_b.member_b,
        "op-move-card",
        SpaceZoneCommandKind::MoveCanvasItem {
            item_id: "card-1".into(),
            base_item_revision: base_c,
            expected_zone_id: Some("z1".into()),
            base_zone_revision: Some(base_z),
            target_world_origin: CanvasPoint { x: 75.0, y: 80.0 },
        },
        2_020,
    )
    .unwrap();
    let after_card = h_b.doc();
    assert_eq!(
        h_b.apply_cmd(
            &h_b.member_a,
            "op-move-zone-stale",
            SpaceZoneCommandKind::MoveZone {
                zone_id: "z1".into(),
                base_zone_revision: base_z,
                world_origin: CanvasPoint { x: 100.0, y: 50.0 },
            },
            2_030,
        )
        .unwrap(),
        SharedSpaceOpOutcome::ZoneConflict {
            zone_id: "z1".into(),
            server_zone_revision: Some(base_z + 1),
            item_id: None,
            server_item_revision: None,
            server_item_zone_id: None,
        }
    );
    assert_eq!(h_b.doc(), after_card);

    // --- Transfer invalidates stale operations on BOTH source and target zones ---
    h_b.apply_cmd(
        &h_b.organizer,
        "op-z2",
        SpaceZoneCommandKind::CreateZone {
            zone_id: "z2".into(),
            title: "Z2".into(),
            board_position: zone_frame(500.0, 0.0),
        },
        2_040,
    )
    .unwrap();
    let pre_z1 = h_b.zone_rev("z1");
    let pre_z2 = h_b.zone_rev("z2");
    let pre_c = h_b.item_rev("card-1");

    h_b.apply_cmd(
        &h_b.member_a,
        "op-transfer",
        SpaceZoneCommandKind::TransferItemZone {
            item_id: "card-1".into(),
            base_item_revision: pre_c,
            source_zone_id: "z1".into(),
            base_source_zone_revision: pre_z1,
            target_zone_id: "z2".into(),
            base_target_zone_revision: pre_z2,
            target_world_origin: None,
        },
        2_050,
    )
    .unwrap();
    assert_eq!(h_b.zone_rev("z1"), pre_z1 + 1);
    assert_eq!(h_b.zone_rev("z2"), pre_z2 + 1);
    assert_eq!(h_b.item_rev("card-1"), pre_c + 1);

    let after_transfer = h_b.doc();
    assert!(matches!(
        h_b.apply_cmd(
            &h_b.organizer,
            "op-stale-rename-z1",
            SpaceZoneCommandKind::RenameZone {
                zone_id: "z1".into(),
                base_zone_revision: pre_z1,
                title: "Stale 1".into(),
            },
            2_060,
        )
        .unwrap(),
        SharedSpaceOpOutcome::ZoneConflict { zone_id, server_zone_revision: Some(r), .. }
            if zone_id == "z1" && r == pre_z1 + 1
    ));
    assert!(matches!(
        h_b.apply_cmd(
            &h_b.organizer,
            "op-stale-move-z2",
            SpaceZoneCommandKind::MoveZone {
                zone_id: "z2".into(),
                base_zone_revision: pre_z2,
                world_origin: CanvasPoint { x: 600.0, y: 10.0 },
            },
            2_070,
        )
        .unwrap(),
        SharedSpaceOpOutcome::ZoneConflict { zone_id, server_zone_revision: Some(r), .. }
            if zone_id == "z2" && r == pre_z2 + 1
    ));
    assert_eq!(h_b.doc(), after_transfer);

    // --- Retry deduplication: re-signing identical op returns Duplicate with no rev bump ---
    let dup = h_b
        .apply_cmd(
            &h_b.member_a,
            "op-transfer",
            SpaceZoneCommandKind::TransferItemZone {
                item_id: "card-1".into(),
                base_item_revision: pre_c,
                source_zone_id: "z1".into(),
                base_source_zone_revision: pre_z1,
                target_zone_id: "z2".into(),
                base_target_zone_revision: pre_z2,
                target_world_origin: None,
            },
            2_050,
        )
        .unwrap();
    assert!(matches!(dup, SharedSpaceOpOutcome::Duplicate { .. }));
    assert_eq!(h_b.doc(), after_transfer);

    // Reusing op_id with modified payload is rejected.
    assert!(matches!(
        h_b.apply_cmd(
            &h_b.member_a,
            "op-transfer",
            SpaceZoneCommandKind::RenameZone {
                zone_id: "z1".into(),
                base_zone_revision: pre_z1 + 1,
                title: "Collision".into(),
            },
            2_050,
        ),
        Err(SharedSpaceSyncError::InvalidOperationPayload(_))
    ));
    assert_eq!(h_b.doc(), after_transfer);

    // --- Dissolve invalidates concurrent MoveCanvasItem ---
    let z2_rev = h_b.zone_rev("z2");
    let c_rev = h_b.item_rev("card-1");
    h_b.apply_cmd(
        &h_b.organizer,
        "op-dissolve-z2",
        SpaceZoneCommandKind::DissolveZone {
            zone_id: "z2".into(),
            base_zone_revision: z2_rev,
        },
        2_080,
    )
    .unwrap();
    let after_dissolve = h_b.doc();
    assert_eq!(
        h_b.apply_cmd(
            &h_b.member_a,
            "op-move-after-dissolve",
            SpaceZoneCommandKind::MoveCanvasItem {
                item_id: "card-1".into(),
                base_item_revision: c_rev,
                expected_zone_id: Some("z2".into()),
                base_zone_revision: Some(z2_rev),
                target_world_origin: CanvasPoint { x: 1.0, y: 2.0 },
            },
            2_090,
        )
        .unwrap(),
        SharedSpaceOpOutcome::ZoneConflict {
            zone_id: "z2".into(),
            server_zone_revision: None,
            item_id: Some("card-1".into()),
            server_item_revision: Some(c_rev + 1),
            server_item_zone_id: None,
        }
    );
    assert_eq!(h_b.doc(), after_dissolve);
}

#[test]
fn old_move_item_and_guest_move_keep_zoned_items_protected() {
    let h = TestHarness::new(SpaceMode::Folder);
    h.add_note("card-1", &h.organizer.device_id, 20.0, 30.0, 2);
    h.apply_cmd(
        &h.organizer,
        "op-z1",
        SpaceZoneCommandKind::CreateZone {
            zone_id: "z1".into(),
            title: "Z1".into(),
            board_position: zone_frame(0.0, 0.0),
        },
        2_000,
    )
    .unwrap();
    h.apply_cmd(
        &h.organizer,
        "op-put",
        SpaceZoneCommandKind::PutItemInZone {
            item_id: "card-1".into(),
            base_item_revision: 1,
            target_zone_id: "z1".into(),
            base_target_zone_revision: 1,
            target_world_origin: None,
        },
        2_010,
    )
    .unwrap();

    let access = SharedSpaceAccessController::new(&h.store);
    let sync = SharedSpaceSyncEngine::new(&h.store, &access);
    let before = h.doc();
    let c_rev = h.item_rev("card-1");

    // Old MoveItem with board_position on a zoned card is rejected.
    let org_move = h
        .organizer
        .sign_operation(SpaceOperation {
            op_id: "op-old-move-pos".into(),
            space_id: h.space_id.clone(),
            sequence: None,
            author_device_id: h.organizer.device_id.clone(),
            base_item_revision: c_rev,
            action: SpaceOperationAction::MoveItem,
            target_item_id: Some("card-1".into()),
            access_generation: h.access_gen(),
            created_at_ms: 2_020,
            payload_json: serde_json::to_string(&SharedSpaceMoveItemPayload {
                parent_folder_id: None,
                board_position: Some(SpaceBoardPosition {
                    x: 99.0,
                    y: 99.0,
                    width: 240.0,
                    height: 160.0,
                    z_index: 2,
                }),
            })
            .unwrap(),
            signature_b64: String::new(),
        })
        .unwrap();
    assert!(matches!(
        sync.apply_signed_operation(&h.space_id, &org_move, 2_020),
        Err(SharedSpaceSyncError::InvalidOperationPayload(_))
    ));

    // Guest MoveItem on a zoned card is denied.
    let guest_move = h
        .member_a
        .sign_operation(SpaceOperation {
            op_id: "op-guest-zoned".into(),
            space_id: h.space_id.clone(),
            sequence: None,
            author_device_id: h.member_a.device_id.clone(),
            base_item_revision: c_rev,
            action: SpaceOperationAction::MoveItem,
            target_item_id: Some("card-1".into()),
            access_generation: h.access_gen(),
            created_at_ms: 2_025,
            payload_json: serde_json::to_string(&SharedSpaceMoveItemPayload {
                parent_folder_id: None,
                board_position: Some(SpaceBoardPosition {
                    x: 99.0,
                    y: 99.0,
                    width: 240.0,
                    height: 160.0,
                    z_index: 2,
                }),
            })
            .unwrap(),
            signature_b64: String::new(),
        })
        .unwrap();
    assert!(matches!(
        sync.apply_guest_move(&h.space_id, &h.member_a.device_id, &guest_move, 2_025),
        Err(SharedSpaceSyncError::Access(
            SharedSpaceAccessError::UnauthorizedRole
        ))
    ));
    let reply = host::guest_move(
        &h.store,
        &h.organizer,
        &h.space_id,
        &h.member_a.device_id,
        &h.member_a.public_key_b64(),
        &serde_json::to_string(&guest_move).unwrap(),
        2_025,
    )
    .unwrap();
    assert_eq!(
        serde_json::from_str::<serde_json::Value>(&reply).unwrap()["status"],
        "denied"
    );

    // Guest channel also rejects signed zone actions.
    let signed_zone = SharedSpaceSyncEngine::sign_zone_command(
        &h.member_a,
        &SpaceZoneCommand {
            op_id: "op-guest-zone-cmd".into(),
            space_id: h.space_id.clone(),
            access_generation: h.access_gen(),
            created_at_ms: 2_030,
            kind: SpaceZoneCommandKind::MoveZone {
                zone_id: "z1".into(),
                base_zone_revision: h.zone_rev("z1"),
                world_origin: CanvasPoint { x: 10.0, y: 10.0 },
            },
        },
    )
    .unwrap();
    let z_reply = host::guest_move(
        &h.store,
        &h.organizer,
        &h.space_id,
        &h.member_a.device_id,
        &h.member_a.public_key_b64(),
        &serde_json::to_string(&signed_zone).unwrap(),
        2_030,
    )
    .unwrap();
    assert_eq!(
        serde_json::from_str::<serde_json::Value>(&z_reply).unwrap()["status"],
        "denied"
    );
    assert_eq!(h.doc(), before);

    // Folder-only MoveItem still works without changing zone_id or local position.
    let folder_move = h
        .organizer
        .sign_operation(SpaceOperation {
            op_id: "op-old-folder-only".into(),
            space_id: h.space_id.clone(),
            sequence: None,
            author_device_id: h.organizer.device_id.clone(),
            base_item_revision: c_rev,
            action: SpaceOperationAction::MoveItem,
            target_item_id: Some("card-1".into()),
            access_generation: h.access_gen(),
            created_at_ms: 2_040,
            payload_json: serde_json::to_string(&SharedSpaceMoveItemPayload {
                parent_folder_id: Some("folder-moved".into()),
                board_position: None,
            })
            .unwrap(),
            signature_b64: String::new(),
        })
        .unwrap();
    assert!(matches!(
        sync.apply_signed_operation(&h.space_id, &folder_move, 2_040)
            .unwrap(),
        SharedSpaceOpOutcome::Applied { .. }
    ));
    let updated = h.doc();
    assert_eq!(updated.items[0].parent_folder_id.as_deref(), Some("folder-moved"));
    assert_eq!(updated.items[0].zone_id.as_deref(), Some("z1"));
    assert_eq!(updated.items[0].board_position, before.items[0].board_position);
}

#[test]
fn preserves_registration_invites_owners_and_blocks_paused_expired_closed_rooms() {
    let h = TestHarness::new(SpaceMode::Board);
    let reg = SpaceRemoteRegistration {
        origin: "https://dd.denbych.com".to_string(),
        organizer_device_id: h.organizer.device_id.clone(),
        state: SpaceRemoteRegistrationState::Registered,
    };
    h.store
        .set_remote_registration(&h.space_id, reg.clone())
        .unwrap();

    // Add a file item and local binding to confirm they are untouched by zone operations.
    let mut doc = h.doc();
    doc.items.push(SpaceItem {
        item_id: "file-1".into(),
        space_id: h.space_id.clone(),
        kind: SpaceItemKind::File,
        author_device_id: h.member_b.device_id.clone(),
        parent_folder_id: Some("folder-files".into()),
        zone_id: None,
        title: "shot.png".into(),
        note_text: None,
        link_url: None,
        file: Some(SpaceFileMetadata {
            source_device_id: h.member_b.device_id.clone(),
            display_name: "shot.png".into(),
            relative_path: "shots/shot.png".into(),
            size_bytes: 1234,
            mime_type: "image/png".into(),
            content_version: "v1-1234-1".into(),
            sha256_hex: None,
            availability: SpaceFileAvailability::Available,
            thumbnail_ref: None,
            thumbnail_width: None,
            thumbnail_height: None,
            thumbnail_bytes: None,
        }),
        board_position: Some(SpaceBoardPosition {
            x: 15.0,
            y: 25.0,
            width: 240.0,
            height: 160.0,
            z_index: 3,
        }),
        revision: 1,
        created_at_ms: 1_100,
        updated_at_ms: 1_100,
        deleted: false,
    });
    h.store.save_space_document(&doc).unwrap();
    let binding = SpaceLocalFileBinding {
        item_id: "file-1".into(),
        space_id: h.space_id.clone(),
        local_path: "/tmp/shot.png".into(),
        volume_identifier: "vol".into(),
        volume_name: "Main".into(),
        expected_size_bytes: 1234,
        expected_modified_at_ms: 1,
        verified_content_version: "v1-1234-1".into(),
        verified_sha256_hex: None,
        bookmark_b64: None,
        readable: true,
        last_checked_at_ms: 1_100,
    };
    h.store
        .save_local_bindings(&h.space_id, &[binding.clone()])
        .unwrap();

    let invites_before = h.doc().invites;
    h.apply_cmd(
        &h.organizer,
        "op-create",
        SpaceZoneCommandKind::CreateZone {
            zone_id: "z1".into(),
            title: "Media".into(),
            board_position: zone_frame(-10.0, 20.0),
        },
        2_000,
    )
    .unwrap();
    h.apply_cmd(
        &h.member_a,
        "op-put-file",
        SpaceZoneCommandKind::PutItemInZone {
            item_id: "file-1".into(),
            base_item_revision: 1,
            target_zone_id: "z1".into(),
            base_target_zone_revision: 1,
            target_world_origin: None,
        },
        2_010,
    )
    .unwrap();

    // Reopen store from disk and verify remote_registration, invites, owners, and bindings survived.
    let reopened_store = SharedSpaceStore::open(h.dir.path()).unwrap();
    let reopened_doc = reopened_store
        .load_space_document(&h.space_id)
        .unwrap()
        .unwrap();
    assert_eq!(reopened_doc.remote_registration, Some(reg));
    assert_eq!(reopened_doc.invites, invites_before);
    assert_eq!(reopened_doc.items[0].author_device_id, h.member_b.device_id);
    assert_eq!(
        reopened_store.load_local_bindings(&h.space_id).unwrap(),
        vec![binding]
    );

    // Paused room rejects zone ops.
    let access = SharedSpaceAccessController::new(&h.store);
    access
        .pause_space(&h.space_id, &h.organizer.device_id, 2_050)
        .unwrap();
    assert!(matches!(
        h.apply_cmd(
            &h.organizer,
            "op-paused",
            SpaceZoneCommandKind::MoveZone {
                zone_id: "z1".into(),
                base_zone_revision: h.zone_rev("z1"),
                world_origin: CanvasPoint { x: 0.0, y: 0.0 },
            },
            2_060,
        ),
        Err(SharedSpaceSyncError::Access(
            SharedSpaceAccessError::SpacePaused
        ))
    ));

    // Reopen and expire via now_ms >= expires_at_ms.
    access
        .reopen_space(&h.space_id, &h.organizer.device_id, 2_070)
        .unwrap();
    let exp = h.doc().space.expires_at_ms.unwrap();
    assert!(matches!(
        h.apply_cmd(
            &h.organizer,
            "op-expired",
            SpaceZoneCommandKind::MoveZone {
                zone_id: "z1".into(),
                base_zone_revision: h.zone_rev("z1"),
                world_origin: CanvasPoint { x: 0.0, y: 0.0 },
            },
            exp,
        ),
        Err(SharedSpaceSyncError::Access(
            SharedSpaceAccessError::SpaceExpired
        ))
    ));

    // Closed room (tombstone) rejects zone ops.
    h.store
        .record_tombstone(&SpaceClosedTombstone {
            space_id: h.space_id.clone(),
            closed_at_ms: exp + 1,
            access_generation: h.access_gen() + 1,
            reason: "closed".into(),
        })
        .unwrap();
    assert!(matches!(
        h.apply_cmd(
            &h.organizer,
            "op-closed",
            SpaceZoneCommandKind::MoveZone {
                zone_id: "z1".into(),
                base_zone_revision: 1,
                world_origin: CanvasPoint { x: 0.0, y: 0.0 },
            },
            exp + 2,
        ),
        Err(SharedSpaceSyncError::Access(
            SharedSpaceAccessError::SpaceClosed
        ))
    ));
}

#[test]
fn move_zone_with_100_cards_shifts_catalog_in_one_op_without_bumping_card_revisions() {
    let h = TestHarness::new(SpaceMode::Folder);
    let mut doc = h.doc().migrated_to_canvas().unwrap();
    doc.create_zone("z-bulk", "Bulk 100", &h.organizer.device_id, zone_frame(-50.0, 25.0))
        .unwrap();

    for i in 0..100usize {
        doc.items.push(SpaceItem {
            item_id: format!("bulk-{i:03}"),
            space_id: h.space_id.clone(),
            kind: SpaceItemKind::Note,
            author_device_id: if i % 2 == 0 {
                h.organizer.device_id.clone()
            } else {
                h.member_b.device_id.clone()
            },
            parent_folder_id: Some("folder-bulk".into()),
            zone_id: Some("z-bulk".into()),
            title: format!("Card {i:03}"),
            note_text: Some(format!("Note body {i}")),
            link_url: None,
            file: None,
            board_position: Some(SpaceBoardPosition {
                x: (i as f64) * 1.5 - 20.0,
                y: (i as f64) * 0.75 + 10.0,
                width: 240.0,
                height: 160.0,
                z_index: i as i64 + 1,
            }),
            revision: 3,
            created_at_ms: 1_500 + i as i64,
            updated_at_ms: 1_500 + i as i64,
            deleted: false,
        });
    }
    h.store.save_space_document(&doc).unwrap();

    let rev_before = doc.space.catalog_revision;
    let op_count_before = doc.op_log.len();
    let local_before: Vec<_> = doc
        .items
        .iter()
        .map(|i| (i.item_id.clone(), i.board_position.clone(), i.revision))
        .collect();

    let dx = 175.5;
    let dy = -60.25;
    let outcome = h
        .apply_cmd(
            &h.member_a,
            "op-move-bulk-100",
            SpaceZoneCommandKind::MoveZone {
                zone_id: "z-bulk".into(),
                base_zone_revision: 1,
                world_origin: CanvasPoint {
                    x: -50.0 + dx,
                    y: 25.0 + dy,
                },
            },
            3_000,
        )
        .unwrap();
    assert!(matches!(
        outcome,
        SharedSpaceOpOutcome::Applied { catalog_revision, .. } if catalog_revision == rev_before + 1
    ));

    // Reopen from disk and check single revision bump + untouched card local positions & versions.
    let reopened = SharedSpaceStore::open(h.dir.path()).unwrap();
    let after = reopened
        .load_space_document(&h.space_id)
        .unwrap()
        .unwrap();
    assert_eq!(after.space.catalog_revision, rev_before + 1);
    assert_eq!(after.op_log.len(), op_count_before + 1);
    assert_eq!(after.canvas_zone("z-bulk").unwrap().revision, 2);
    for (idx, (id, orig_pos, orig_rev)) in local_before.iter().enumerate() {
        let item = &after.items[idx];
        assert_eq!(&item.item_id, id);
        assert_eq!(&item.board_position, orig_pos);
        assert_eq!(item.revision, *orig_rev);
    }

    // Paginate host::catalog_page and confirm all 100 cards shifted by (dx, dy).
    let expected_rev = after.space.catalog_revision.to_string();
    let mut seen = HashSet::new();
    let mut offset = 0usize;
    loop {
        let page_str = host::catalog_page(
            &reopened,
            &h.organizer,
            &h.space_id,
            &h.member_a.device_id,
            &h.member_a.public_key_b64(),
            if offset == 0 {
                None
            } else {
                Some(expected_rev.as_str())
            },
            offset,
            16_384,
            3_010,
        )
        .unwrap();
        let page: serde_json::Value = serde_json::from_str(&page_str).unwrap();
        assert_eq!(page["revision"], expected_rev);
        for row in page["items"].as_array().unwrap() {
            let id = row["item_id"].as_str().unwrap().to_string();
            let idx: usize = id.strip_prefix("bulk-").unwrap().parse().unwrap();
            let exp_x = -50.0 + dx + (idx as f64) * 1.5 - 20.0;
            let exp_y = 25.0 + dy + (idx as f64) * 0.75 + 10.0;
            assert_eq!(row["zone_id"], "z-bulk");
            assert_eq!(row["item_revision"], "3");
            assert_eq!(row["board_x"].as_f64().unwrap(), exp_x);
            assert_eq!(row["board_y"].as_f64().unwrap(), exp_y);
            assert!(seen.insert(id));
        }
        match page.get("next").and_then(|v| v.as_u64()) {
            Some(next) => offset = next as usize,
            None => break,
        }
    }
    assert_eq!(seen.len(), 100);
}

#[cfg(unix)]
#[test]
fn write_failure_leaves_persisted_document_unchanged_and_no_tmp_files() {
    use std::os::unix::fs::PermissionsExt;

    struct DirPermGuard {
        path: PathBuf,
        original_mode: u32,
    }
    impl Drop for DirPermGuard {
        fn drop(&mut self) {
            let _ = fs::set_permissions(&self.path, fs::Permissions::from_mode(self.original_mode));
        }
    }

    let h = TestHarness::new(SpaceMode::Folder);
    h.apply_cmd(
        &h.organizer,
        "op-create",
        SpaceZoneCommandKind::CreateZone {
            zone_id: "z1".into(),
            title: "Original".into(),
            board_position: zone_frame(0.0, 0.0),
        },
        2_000,
    )
    .unwrap();
    let before = h.doc();
    let spaces_dir = h.dir.path().join("spaces");
    let orig_mode = fs::metadata(&spaces_dir).unwrap().permissions().mode();
    let guard = DirPermGuard {
        path: spaces_dir.clone(),
        original_mode: orig_mode,
    };
    fs::set_permissions(&spaces_dir, fs::Permissions::from_mode(0o500)).unwrap();

    let err = h.apply_cmd(
        &h.organizer,
        "op-write-fail",
        SpaceZoneCommandKind::RenameZone {
            zone_id: "z1".into(),
            base_zone_revision: 1,
            title: "Should Fail".into(),
        },
        2_010,
    );
    drop(guard);

    assert!(
        matches!(err, Err(SharedSpaceSyncError::Store(_))),
        "expected store write error, got {err:?}"
    );
    let reopened = SharedSpaceStore::open(h.dir.path()).unwrap();
    assert_eq!(
        reopened.load_space_document(&h.space_id).unwrap().unwrap(),
        before
    );
    let entries: Vec<_> = fs::read_dir(&spaces_dir)
        .unwrap()
        .flatten()
        .map(|e| e.file_name().to_string_lossy().to_string())
        .collect();
    assert!(entries.iter().all(|n| !n.contains(".tmp")));
}
