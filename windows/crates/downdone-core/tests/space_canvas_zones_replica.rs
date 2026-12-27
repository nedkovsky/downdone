use downdone_core::spaces::sync::{
    SharedSpaceClientReplica, SharedSpaceSyncEngine, SharedSpaceSyncError,
};
use downdone_core::spaces::{
    SharedSpace, SharedSpaceAccessController, SharedSpaceReplicaError, SharedSpaceStore,
    SpaceBoardPosition, SpaceCanvasLayout, SpaceCanvasZone, SpaceDeviceIdentity,
    SpaceFileAvailability, SpaceFileMetadata, SpaceItem, SpaceItemKind, SpaceLocalFileBinding,
    SpaceMode, SpaceRole, SpaceSnapshotPage, SPACE_LIMITS,
};
use std::fs;
use std::path::PathBuf;
use tempfile::TempDir;

#[test]
fn snapshot_includes_zones_uses_real_sequence_and_isolates_private_data() {
    let dir = TempDir::new().unwrap();
    let store = SharedSpaceStore::open(dir.path()).unwrap();
    let access = SharedSpaceAccessController::new(&store);
    let sync = SharedSpaceSyncEngine::new(&store, &access);
    let org = SpaceDeviceIdentity::generate().unwrap();
    let member = SpaceDeviceIdentity::generate().unwrap();

    let created = access
        .create_space("Snap Room", SpaceMode::Folder, &org, "Org", None, None, None, 1_000)
        .unwrap();
    let space_id = created.document.space.space_id.clone();
    access
        .submit_join_request(
            &space_id,
            &created.invite_link.invite_id,
            Some(&created.invite_link.invite_secret_hash_hex()),
            &member.device_id,
            &member.public_key_b64(),
            "Member",
            None,
            false,
            1_010,
        )
        .unwrap();
    access
        .admit_pending_member(&space_id, &org.device_id, &member.device_id, SpaceRole::Member, 1_020)
        .unwrap();

    // Real sequence is 0 even though catalog_revision starts at 1.
    let initial = sync
        .build_all_snapshot_pages(&space_id, &org.device_id, 1_030)
        .unwrap();
    assert_eq!(initial.len(), 1);
    assert_eq!(initial[0].snapshot_sequence, Some(0));
    assert_eq!(initial[0].space.catalog_revision, 1);
    assert!(initial[0].canvas.is_none());

    let auth_snap = access
        .authorized_snapshot(&space_id, &org.device_id, 0, 1_030)
        .unwrap();
    assert_eq!(auth_snap.snapshot_sequence, Some(0));
    assert!(auth_snap.canvas.is_none());

    // Empty canvas preserved across JSON round-trip and replica restore.
    let mut d0 = store.load_space_document(&space_id).unwrap().unwrap();
    d0.canvas = Some(SpaceCanvasLayout {
        schema_version: 1,
        zones: Vec::new(),
    });
    store.save_space_document(&d0).unwrap();
    let empty_canvas_pages = sync
        .build_all_snapshot_pages(&space_id, &member.device_id, 1_040)
        .unwrap();
    let roundtrip_empty: Vec<SpaceSnapshotPage> =
        serde_json::from_str(&serde_json::to_string(&empty_canvas_pages).unwrap()).unwrap();
    let mut empty_replica = SharedSpaceClientReplica::new();
    empty_replica.apply_snapshot_pages(&roundtrip_empty).unwrap();
    assert_eq!(
        empty_replica.canvas,
        Some(SpaceCanvasLayout {
            schema_version: 1,
            zones: Vec::new(),
        })
    );
    assert_eq!(empty_replica.last_sequence, 0);
    assert!(empty_replica.is_synchronized());

    // Seed zones (including empty zone), zoned note, file item, and private binding.
    let mut doc = store.load_space_document(&space_id).unwrap().unwrap();
    doc.items.push(SpaceItem {
        item_id: "snap-note-1".into(),
        space_id: space_id.clone(),
        kind: SpaceItemKind::Note,
        author_device_id: org.device_id.clone(),
        parent_folder_id: Some("folder-a".into()),
        zone_id: Some("zone-a".into()),
        title: "Note 1".into(),
        note_text: Some("Body 1".into()),
        link_url: None,
        file: None,
        board_position: Some(SpaceBoardPosition {
            x: 15.5,
            y: -25.25,
            width: 240.0,
            height: 160.0,
            z_index: 2,
        }),
        revision: 2,
        created_at_ms: 1_100,
        updated_at_ms: 1_100,
        deleted: false,
    });
    doc.items.push(SpaceItem {
        item_id: "snap-file-1".into(),
        space_id: space_id.clone(),
        kind: SpaceItemKind::File,
        author_device_id: member.device_id.clone(),
        parent_folder_id: None,
        zone_id: None,
        title: "clip.mov".into(),
        note_text: None,
        link_url: None,
        file: Some(SpaceFileMetadata {
            source_device_id: member.device_id.clone(),
            display_name: "clip.mov".into(),
            relative_path: "media/clip.mov".into(),
            size_bytes: 1024,
            mime_type: "video/quicktime".into(),
            content_version: "v1-1024-1".into(),
            sha256_hex: None,
            availability: SpaceFileAvailability::Available,
            thumbnail_ref: None,
            thumbnail_width: None,
            thumbnail_height: None,
            thumbnail_bytes: None,
        }),
        board_position: Some(SpaceBoardPosition {
            x: -10.0,
            y: 20.0,
            width: 260.0,
            height: 180.0,
            z_index: 3,
        }),
        revision: 1,
        created_at_ms: 1_110,
        updated_at_ms: 1_110,
        deleted: false,
    });
    doc.canvas = Some(SpaceCanvasLayout {
        schema_version: 1,
        zones: vec![
            SpaceCanvasZone {
                zone_id: "zone-empty".into(),
                title: "Empty Zone".into(),
                author_device_id: org.device_id.clone(),
                revision: 1,
                board_position: SpaceBoardPosition {
                    x: 500.0,
                    y: -120.5,
                    width: 320.0,
                    height: 220.0,
                    z_index: 1,
                },
            },
            SpaceCanvasZone {
                zone_id: "zone-a".into(),
                title: "Zone A".into(),
                author_device_id: member.device_id.clone(),
                revision: 4,
                board_position: SpaceBoardPosition {
                    x: -100.25,
                    y: 40.5,
                    width: 400.0,
                    height: 300.0,
                    z_index: 2,
                },
            },
        ],
    });
    doc.compacted_through_sequence = Some(12);
    doc.space.catalog_revision = 20;
    store.save_space_document(&doc).unwrap();
    let private_path = "/Users/private/secret/clip.mov";
    store
        .save_local_bindings(
            &space_id,
            &[SpaceLocalFileBinding {
                item_id: "snap-file-1".into(),
                space_id: space_id.clone(),
                local_path: private_path.into(),
                volume_identifier: "vol-secret".into(),
                volume_name: "SecretVol".into(),
                expected_size_bytes: 1024,
                expected_modified_at_ms: 1,
                verified_content_version: "v1-1024-1".into(),
                verified_sha256_hex: None,
                bookmark_b64: None,
                readable: true,
                last_checked_at_ms: 1_110,
            }],
        )
        .unwrap();

    // Small snapshot_page_size = 1 forces 4 pages: 2 zones + 2 items.
    let mut small_limits = SPACE_LIMITS;
    small_limits.snapshot_page_size = 1;
    let small_sync = SharedSpaceSyncEngine::with_limits(&store, &access, small_limits.clone());
    let pages = small_sync
        .build_all_snapshot_pages(&space_id, &member.device_id, 1_200)
        .unwrap();
    assert_eq!(pages.len(), 4);
    let raw = serde_json::to_string(&pages).unwrap();
    assert!(!raw.contains(private_path));
    assert!(!raw.contains("vol-secret"));
    assert!(!raw.contains("invite_id"));
    let emitted_zones: Vec<_> = pages
        .iter()
        .filter_map(|p| p.canvas.as_ref())
        .flat_map(|c| c.zones.iter().map(|z| z.zone_id.as_str()))
        .collect();
    assert_eq!(emitted_zones, vec!["zone-empty", "zone-a"]);
    assert!(pages
        .iter()
        .all(|p| p.snapshot_sequence == Some(12) && p.space.catalog_revision == 20));

    let mut replica = SharedSpaceClientReplica::with_limits(small_limits.clone());
    replica.apply_snapshot_pages(&pages).unwrap();
    assert!(replica.is_synchronized());
    assert_eq!(replica.last_sequence, 12);
    assert!(replica.canvas_zone("zone-empty").is_some());
    assert_eq!(replica.canvas_zone("zone-a").unwrap().revision, 4);
    let note = replica.items_by_id.get("snap-note-1").unwrap();
    let world = replica.world_position(note).unwrap();
    assert_eq!(note.board_position.as_ref().unwrap().x, 15.5);
    assert_eq!(note.board_position.as_ref().unwrap().y, -25.25);
    assert_eq!(world.x, -84.75);
    assert_eq!(world.y, 15.25);

    // Oversized page returns explicit PageTooLarge.
    let mut tiny_limits = SPACE_LIMITS;
    tiny_limits.max_snapshot_page_bytes = 256;
    let tiny_sync = SharedSpaceSyncEngine::with_limits(&store, &access, tiny_limits);
    assert!(matches!(
        tiny_sync.build_all_snapshot_pages(&space_id, &member.device_id, 1_210),
        Err(SharedSpaceSyncError::PageTooLarge)
    ));

    // Invalid snapshots leave previous intact state completely untouched.
    let assert_rejected = |rep: &mut SharedSpaceClientReplica, bad: &[SpaceSnapshotPage], label: &str| {
        let prev_space = rep.space.clone();
        let prev_canvas = rep.canvas.clone();
        let prev_items = rep.items_by_id.clone();
        let prev_seq = rep.last_sequence;
        let prev_req = rep.requires_snapshot;
        assert!(rep.apply_snapshot_pages(bad).is_err(), "{label}");
        assert_eq!(rep.space, prev_space, "{label}: space mutated");
        assert_eq!(rep.canvas, prev_canvas, "{label}: canvas mutated");
        assert_eq!(rep.items_by_id, prev_items, "{label}: items mutated");
        assert_eq!(rep.last_sequence, prev_seq, "{label}: sequence mutated");
        assert_eq!(rep.requires_snapshot, prev_req, "{label}: requires_snapshot mutated");
    };

    assert_rejected(&mut replica, &[], "empty snapshot");
    assert_rejected(&mut replica, &pages[..3], "missing page");
    assert_rejected(
        &mut replica,
        &[pages[0].clone(), pages[0].clone(), pages[2].clone(), pages[3].clone()],
        "duplicate page index",
    );

    let mut out_of_range = pages[0].clone();
    out_of_range.page_index = 4;
    assert_rejected(
        &mut replica,
        &[out_of_range, pages[1].clone(), pages[2].clone(), pages[3].clone()],
        "out-of-range page index",
    );

    let mut dup_zone = pages[1].clone();
    dup_zone.canvas = pages[0].canvas.clone();
    assert_rejected(
        &mut replica,
        &[pages[0].clone(), dup_zone, pages[2].clone(), pages[3].clone()],
        "duplicate zone across pages",
    );

    let mut dup_item = pages[3].clone();
    dup_item.items = pages[2].items.clone();
    assert_rejected(
        &mut replica,
        &[pages[0].clone(), pages[1].clone(), pages[2].clone(), dup_item],
        "duplicate item across pages",
    );

    let mut mixed_space = pages[1].clone();
    mixed_space.space = SharedSpace {
        space_id: "sp-other".into(),
        ..mixed_space.space
    };
    assert_rejected(
        &mut replica,
        &[pages[0].clone(), mixed_space, pages[2].clone(), pages[3].clone()],
        "mixed space_id across pages",
    );

    let mut mixed_seq = pages[1].clone();
    mixed_seq.snapshot_sequence = Some(13);
    assert_rejected(
        &mut replica,
        &[pages[0].clone(), mixed_seq, pages[2].clone(), pages[3].clone()],
        "mixed snapshot_sequence across pages",
    );

    let rollback_rev: Vec<_> = pages
        .iter()
        .cloned()
        .map(|mut p| {
            p.space.catalog_revision = 19;
            p
        })
        .collect();
    assert_rejected(&mut replica, &rollback_rev, "catalog_revision rollback");

    let rollback_seq: Vec<_> = pages
        .iter()
        .cloned()
        .map(|mut p| {
            p.snapshot_sequence = Some(11);
            p
        })
        .collect();
    assert_rejected(&mut replica, &rollback_seq, "snapshot_sequence rollback");

    let mut dangling = pages.clone();
    dangling[1].canvas = None;
    assert_rejected(&mut replica, &dangling, "dangling zone reference");

    let mut bad_geom = pages.clone();
    bad_geom[2].items[0].board_position = Some(SpaceBoardPosition {
        x: 0.0,
        y: 0.0,
        width: 0.0,
        height: 100.0,
        z_index: 1,
    });
    assert_rejected(&mut replica, &bad_geom, "invalid zero-width geometry");

    // Spoofed at_sequence rejected by legacy wrapper.
    let mut spoof = SharedSpaceClientReplica::with_limits(small_limits);
    spoof.replace_with_snapshot_pages(&pages, 999);
    assert!(spoof.space.is_none());
    assert_eq!(spoof.last_sequence, 0);

    // Recovery at same revision and sequence succeeds.
    replica.apply_snapshot_pages(&pages).unwrap();
    assert!(replica.is_synchronized());
    assert_eq!(replica.last_sequence, 12);

    // Legacy snapshot without canvas/sequence from golden fixture.
    let fixture_path = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../../fixtures/stage7/space-fixtures.json");
    let raw_fixture: serde_json::Value =
        serde_json::from_str(&fs::read_to_string(fixture_path).unwrap()).unwrap();
    let golden_page: SpaceSnapshotPage =
        serde_json::from_value(raw_fixture["snapshot_page"].clone()).unwrap();
    let mut legacy_rep = SharedSpaceClientReplica::new();
    legacy_rep.apply_snapshot_pages(&[golden_page.clone()]).unwrap();
    assert!(legacy_rep.canvas.is_none());
    assert_eq!(legacy_rep.last_sequence, 0);
    assert_eq!(legacy_rep.space.as_ref().unwrap().catalog_revision, 7);
    assert!(legacy_rep.is_synchronized());

    let mut bad_legacy = golden_page;
    bad_legacy.items[0].zone_id = Some("missing-zone".into());
    let mut bad_rep = SharedSpaceClientReplica::new();
    assert!(matches!(
        bad_rep.apply_snapshot_pages(&[bad_legacy]),
        Err(SharedSpaceReplicaError::InvalidCanvas(_))
    ));
}
