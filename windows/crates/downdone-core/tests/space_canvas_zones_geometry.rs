use downdone_core::spaces::{
    host,
    sync::{sort_and_filter_items, SharedSpaceSortOrder},
    CanvasPoint, MembershipStatus, SharedSpace, SharedSpaceAccessController, SharedSpaceDocument,
    SharedSpaceStore, SharedSpaceStoreError, SpaceBoardPosition, SpaceCanvasError,
    SpaceCanvasLayout, SpaceCanvasZone, SpaceDeviceIdentity, SpaceDeviceMember, SpaceFileMetadata,
    SpaceItem, SpaceItemKind, SpaceMode, SpaceRole, SpaceState, SpaceViewMode, SPACE_LIMITS,
};
use serde::Deserialize;
use std::collections::HashMap;
use tempfile::TempDir;

#[derive(Debug, Deserialize)]
struct ParityFixture {
    schema_version: u32,
    space_id: String,
    organizer_device_id: String,
    initial_zones: Vec<SpaceCanvasZone>,
    initial_items: Vec<FixtureItem>,
    cases: Vec<FixtureCase>,
}

#[derive(Debug, Deserialize)]
struct FixtureItem {
    item_id: String,
    kind: SpaceItemKind,
    author_device_id: String,
    parent_folder_id: Option<String>,
    zone_id: Option<String>,
    title: String,
    note_text: Option<String>,
    revision: u64,
    deleted: bool,
    board_position: SpaceBoardPosition,
    file: Option<SpaceFileMetadata>,
}

#[derive(Debug, Deserialize)]
struct ExpectedPlacement {
    zone_id: Option<String>,
    local_position: SpaceBoardPosition,
    world_position: SpaceBoardPosition,
    item_revision: u64,
    zone_revisions: HashMap<String, u64>,
}

#[derive(Debug, Deserialize)]
struct ExpectedItemState {
    item_id: String,
    zone_id: Option<String>,
    local_position: SpaceBoardPosition,
    world_position: SpaceBoardPosition,
    item_revision: u64,
    deleted: bool,
}

#[derive(Debug, Deserialize)]
struct FixtureCase {
    name: String,
    op: String,
    item_id: Option<String>,
    zone_id: Option<String>,
    source_zone_id: Option<String>,
    target_zone_id: Option<String>,
    world_origin: Option<CanvasPoint>,
    target_world_origin: Option<CanvasPoint>,
    expected: Option<ExpectedPlacement>,
    expected_zone_position: Option<SpaceBoardPosition>,
    expected_zone_revisions: Option<HashMap<String, u64>>,
    expected_detached_active_ids: Option<Vec<String>>,
    expected_remaining_zones: Option<Vec<String>>,
    expected_items: Option<Vec<ExpectedItemState>>,
}

fn make_doc(space_id: &str, org_id: &str) -> SharedSpaceDocument {
    SharedSpaceDocument {
        space: SharedSpace {
            space_id: space_id.to_string(),
            title: "Canvas Zones Test".to_string(),
            organizer_device_id: org_id.to_string(),
            mode: SpaceMode::Board,
            preferred_view: SpaceViewMode::Board,
            state: SpaceState::Active,
            manual_approval: false,
            created_at_ms: 1_000,
            expires_at_ms: Some(100_000),
            catalog_revision: 1,
            access_generation: 1,
            last_synced_at_ms: Some(1_000),
        },
        members: vec![SpaceDeviceMember {
            device_id: org_id.to_string(),
            public_key_b64: "pub-org".to_string(),
            display_name: "Organizer".to_string(),
            device_label: None,
            role: SpaceRole::Organizer,
            status: MembershipStatus::Approved,
            is_temporary_guest: false,
            joined_at_ms: 1_000,
            last_seen_at_ms: 1_000,
            access_generation: 1,
        }],
        items: Vec::new(),
        canvas: None,
        op_log: Vec::new(),
        invites: Vec::new(),
        compacted_through_sequence: None,
        remote_registration: None,
    }
}

fn make_item(
    space_id: &str,
    item_id: &str,
    author_id: &str,
    x: f64,
    y: f64,
    z_index: i64,
) -> SpaceItem {
    SpaceItem {
        item_id: item_id.to_string(),
        space_id: space_id.to_string(),
        kind: SpaceItemKind::Note,
        author_device_id: author_id.to_string(),
        parent_folder_id: Some("folder-one".to_string()),
        zone_id: None,
        title: format!("Item {item_id}"),
        note_text: Some(format!("Body {item_id}")),
        link_url: None,
        file: None,
        board_position: Some(SpaceBoardPosition {
            x,
            y,
            width: 220.0,
            height: 140.0,
            z_index,
        }),
        revision: 1,
        created_at_ms: 1_000,
        updated_at_ms: 1_000,
        deleted: false,
    }
}

fn assert_approx(actual: f64, expected: f64, eps: f64, label: &str) {
    assert!(
        (actual - expected).abs() <= eps,
        "{label}: expected {expected}, got {actual} (diff {})",
        (actual - expected).abs()
    );
}

#[test]
fn portable_json_fixture_matches_all_canvas_zone_geometry_cases() {
    let fixture: ParityFixture =
        serde_json::from_str(include_str!("fixtures/canvas-zones-geometry.json")).unwrap();
    assert_eq!(fixture.schema_version, 1);

    let mut doc = make_doc(&fixture.space_id, &fixture.organizer_device_id);
    doc.canvas = Some(SpaceCanvasLayout {
        schema_version: 1,
        zones: fixture.initial_zones,
    });
    for f_item in fixture.initial_items {
        doc.items.push(SpaceItem {
            item_id: f_item.item_id,
            space_id: fixture.space_id.clone(),
            kind: f_item.kind,
            author_device_id: f_item.author_device_id,
            parent_folder_id: f_item.parent_folder_id,
            zone_id: f_item.zone_id,
            title: f_item.title,
            note_text: f_item.note_text,
            link_url: None,
            file: f_item.file,
            board_position: Some(f_item.board_position),
            revision: f_item.revision,
            created_at_ms: 1_000,
            updated_at_ms: 1_000,
            deleted: f_item.deleted,
        });
    }
    doc.validate_canvas().unwrap();

    let original_note_meta = doc.items[0].clone();
    let original_file_meta = doc.items[1].clone();

    for case in &fixture.cases {
        let name = case.name.as_str();
        match case.op.as_str() {
            "put_item_in_zone" => {
                let placement = doc
                    .put_item_in_zone(
                        case.item_id.as_deref().unwrap(),
                        case.target_zone_id.as_deref().unwrap(),
                        case.target_world_origin,
                        Some(2_000),
                    )
                    .unwrap_or_else(|e| panic!("{name}: {e}"));
                let exp = case.expected.as_ref().unwrap();
                assert_eq!(placement.zone_id, exp.zone_id, "{name}: zone_id");
                assert_eq!(
                    placement.local_position, exp.local_position,
                    "{name}: local_position"
                );
                assert_eq!(
                    placement.world_position, exp.world_position,
                    "{name}: world_position"
                );
                assert_eq!(
                    placement.item_revision, exp.item_revision,
                    "{name}: item_revision"
                );
                for (zid, zrev) in &exp.zone_revisions {
                    assert_eq!(doc.canvas_zone(zid).unwrap().revision, *zrev, "{name}: zone {zid} rev");
                }
            }
            "move_zone" => {
                let zone_id = case.zone_id.as_deref().unwrap();
                let moved = doc
                    .move_zone(zone_id, case.world_origin.unwrap())
                    .unwrap_or_else(|e| panic!("{name}: {e}"));
                assert_eq!(
                    moved.board_position,
                    case.expected_zone_position.clone().unwrap(),
                    "{name}: zone position"
                );
                for (zid, zrev) in case.expected_zone_revisions.as_ref().unwrap() {
                    assert_eq!(doc.canvas_zone(zid).unwrap().revision, *zrev, "{name}: zone {zid} rev");
                }
            }
            "transfer_item_zone" => {
                let placement = doc
                    .transfer_item_zone(
                        case.item_id.as_deref().unwrap(),
                        case.source_zone_id.as_deref().unwrap(),
                        case.target_zone_id.as_deref().unwrap(),
                        case.target_world_origin,
                        Some(2_500),
                    )
                    .unwrap_or_else(|e| panic!("{name}: {e}"));
                let exp = case.expected.as_ref().unwrap();
                assert_eq!(placement.zone_id, exp.zone_id, "{name}: zone_id");
                assert_eq!(
                    placement.local_position, exp.local_position,
                    "{name}: local_position"
                );
                assert_eq!(
                    placement.world_position, exp.world_position,
                    "{name}: world_position"
                );
                assert_eq!(
                    placement.item_revision, exp.item_revision,
                    "{name}: item_revision"
                );
                for (zid, zrev) in &exp.zone_revisions {
                    assert_eq!(doc.canvas_zone(zid).unwrap().revision, *zrev, "{name}: zone {zid} rev");
                }
            }
            "move_canvas_item" => {
                let placement = doc
                    .move_canvas_item(
                        case.item_id.as_deref().unwrap(),
                        case.target_world_origin.unwrap(),
                        Some(2_600),
                    )
                    .unwrap_or_else(|e| panic!("{name}: {e}"));
                let exp = case.expected.as_ref().unwrap();
                assert_eq!(placement.zone_id, exp.zone_id, "{name}: zone_id");
                assert_eq!(
                    placement.local_position, exp.local_position,
                    "{name}: local_position"
                );
                assert_eq!(
                    placement.world_position, exp.world_position,
                    "{name}: world_position"
                );
                assert_eq!(
                    placement.item_revision, exp.item_revision,
                    "{name}: item_revision"
                );
                for (zid, zrev) in &exp.zone_revisions {
                    assert_eq!(doc.canvas_zone(zid).unwrap().revision, *zrev, "{name}: zone {zid} rev");
                }
            }
            "extract_item_from_zone" => {
                let placement = doc
                    .extract_item_from_zone(
                        case.item_id.as_deref().unwrap(),
                        case.source_zone_id.as_deref().unwrap(),
                        case.target_world_origin,
                        Some(2_700),
                    )
                    .unwrap_or_else(|e| panic!("{name}: {e}"));
                let exp = case.expected.as_ref().unwrap();
                assert_eq!(placement.zone_id, exp.zone_id, "{name}: zone_id");
                assert_eq!(
                    placement.local_position, exp.local_position,
                    "{name}: local_position"
                );
                assert_eq!(
                    placement.world_position, exp.world_position,
                    "{name}: world_position"
                );
                assert_eq!(
                    placement.item_revision, exp.item_revision,
                    "{name}: item_revision"
                );
                for (zid, zrev) in &exp.zone_revisions {
                    assert_eq!(doc.canvas_zone(zid).unwrap().revision, *zrev, "{name}: zone {zid} rev");
                }
            }
            "dissolve_zone" => {
                let detached = doc
                    .dissolve_zone(case.zone_id.as_deref().unwrap(), Some(3_000))
                    .unwrap_or_else(|e| panic!("{name}: {e}"));
                assert_eq!(
                    detached,
                    *case.expected_detached_active_ids.as_ref().unwrap(),
                    "{name}: detached active ids"
                );
                let remaining: Vec<String> = doc
                    .canvas
                    .as_ref()
                    .unwrap()
                    .zones
                    .iter()
                    .map(|z| z.zone_id.clone())
                    .collect();
                assert_eq!(
                    remaining,
                    *case.expected_remaining_zones.as_ref().unwrap(),
                    "{name}: remaining zones"
                );
            }
            other => panic!("unexpected fixture op: {other}"),
        }

        if let Some(expected_items) = &case.expected_items {
            for exp in expected_items {
                let item = doc.items.iter().find(|i| i.item_id == exp.item_id).unwrap();
                assert_eq!(item.zone_id, exp.zone_id, "{name}: {} zone_id", exp.item_id);
                assert_eq!(
                    item.board_position.as_ref().unwrap(),
                    &exp.local_position,
                    "{name}: {} local_position",
                    exp.item_id
                );
                assert_eq!(
                    doc.world_position(item).unwrap(),
                    exp.world_position,
                    "{name}: {} world_position",
                    exp.item_id
                );
                assert_eq!(item.revision, exp.item_revision, "{name}: {} revision", exp.item_id);
                assert_eq!(item.deleted, exp.deleted, "{name}: {} deleted", exp.item_id);
            }
        }
        doc.validate_canvas().unwrap();
    }

    // Metadata, ownership, folder hierarchy, content, and file bindings are preserved.
    let final_note = doc.items.iter().find(|i| i.item_id == "card-note").unwrap();
    assert_eq!(final_note.author_device_id, original_note_meta.author_device_id);
    assert_eq!(final_note.parent_folder_id, original_note_meta.parent_folder_id);
    assert_eq!(final_note.note_text, original_note_meta.note_text);
    assert_eq!(final_note.title, original_note_meta.title);

    let final_file = doc.items.iter().find(|i| i.item_id == "card-file").unwrap();
    assert_eq!(final_file.author_device_id, original_file_meta.author_device_id);
    assert_eq!(final_file.parent_folder_id, original_file_meta.parent_folder_id);
    assert_eq!(final_file.file, original_file_meta.file);

    // Zero dangling zone references, including deleted entries.
    assert!(doc.items.iter().all(|i| i.zone_id.is_none()));
    assert!(doc.items.iter().find(|i| i.item_id == "card-deleted").unwrap().deleted);
}

#[test]
fn non_dyadic_fractional_and_negative_coordinates_preserve_world_and_folders() {
    let mut doc = make_doc("sp-frac", "dev-org");
    doc.items
        .push(make_item("sp-frac", "c1", "dev-org", -33.33, 17.77, 3));
    doc.items
        .push(make_item("sp-frac", "c2", "dev-org", 0.1, -0.2, 7));

    let members: HashMap<String, SpaceDeviceMember> = doc
        .members
        .iter()
        .map(|m| (m.device_id.clone(), m.clone()))
        .collect();
    let folder_before = sort_and_filter_items(
        &doc.items,
        &members,
        Some("folder-one"),
        "",
        SharedSpaceSortOrder::Name,
        true,
    );

    doc.create_zone(
        "z1",
        "Alpha",
        "dev-org",
        SpaceBoardPosition {
            x: -101.1,
            y: 44.3,
            width: 300.0,
            height: 200.0,
            z_index: 1,
        },
    )
    .unwrap();
    doc.create_zone(
        "z2",
        "Beta",
        "dev-org",
        SpaceBoardPosition {
            x: 205.7,
            y: -89.4,
            width: 300.0,
            height: 200.0,
            z_index: 2,
        },
    )
    .unwrap();

    let eps = 1e-12;
    let entered = doc.put_item_in_zone("c1", "z1", None, Some(2)).unwrap();
    assert_approx(entered.world_position.x, -33.33, eps, "enter x");
    assert_approx(entered.world_position.y, 17.77, eps, "enter y");

    // Rename zone only changes title and revision, not children or position.
    let renamed = doc.rename_zone("z1", "  Alpha Renamed  ").unwrap();
    assert_eq!(renamed.title, "Alpha Renamed");
    assert_eq!(renamed.revision, 3);
    assert_eq!(doc.items[0].revision, 2);

    let transferred = doc
        .transfer_item_zone("c1", "z1", "z2", None, Some(3))
        .unwrap();
    assert_approx(transferred.world_position.x, -33.33, eps, "transfer x");
    assert_approx(transferred.world_position.y, 17.77, eps, "transfer y");

    // Explicit target world point is converted once against target zone origin.
    let explicit = doc
        .transfer_item_zone(
            "c1",
            "z2",
            "z1",
            Some(CanvasPoint { x: 12.34, y: -56.78 }),
            Some(4),
        )
        .unwrap();
    assert_eq!(explicit.local_position.x, 12.34 - (-101.1));
    assert_eq!(explicit.local_position.y, -56.78 - 44.3);
    assert_approx(explicit.world_position.x, 12.34, eps, "explicit x");
    assert_approx(explicit.world_position.y, -56.78, eps, "explicit y");

    let extracted = doc
        .extract_item_from_zone("c1", "z1", None, Some(5))
        .unwrap();
    assert_approx(extracted.world_position.x, 12.34, eps, "extract x");
    assert_approx(extracted.world_position.y, -56.78, eps, "extract y");

    // Folder hierarchy and sorting are completely independent of zones.
    let folder_after = sort_and_filter_items(
        &doc.items,
        &members,
        Some("folder-one"),
        "",
        SharedSpaceSortOrder::Name,
        true,
    );
    assert_eq!(
        folder_after.iter().map(|i| &i.item_id).collect::<Vec<_>>(),
        folder_before.iter().map(|i| &i.item_id).collect::<Vec<_>>()
    );
    assert_eq!(doc.items[0].parent_folder_id.as_deref(), Some("folder-one"));
}

#[test]
fn legacy_document_migration_and_disk_reopen_roundtrip() {
    let dir = TempDir::new().unwrap();
    let owner = SpaceDeviceIdentity::generate().unwrap();
    let guest = SpaceDeviceIdentity::generate().unwrap();

    let (space_id, before_migration) = {
        let store = SharedSpaceStore::open(dir.path()).unwrap();
        let access = SharedSpaceAccessController::new(&store);
        let created = access
            .create_space(
                "Legacy Room",
                SpaceMode::Folder,
                &owner,
                "Owner",
                None,
                None,
                None,
                10,
            )
            .unwrap();
        let sid = created.document.space.space_id.clone();
        access
            .submit_join_request(
                &sid,
                &created.invite_link.invite_id,
                Some(&created.invite_link.invite_secret_hash_hex()),
                &guest.device_id,
                &guest.public_key_b64(),
                "Guest",
                None,
                true,
                11,
            )
            .unwrap();
        access
            .admit_pending_member(&sid, &owner.device_id, &guest.device_id, SpaceRole::Member, 12)
            .unwrap();

        let mut doc = store.load_space_document(&sid).unwrap().unwrap();
        let mut unpositioned = make_item(&sid, "legacy-1", &owner.device_id, 0.0, 0.0, 1);
        unpositioned.board_position = None;
        doc.items.push(unpositioned);
        assert!(doc.canvas.is_none());

        // Creating a zone on a legacy document keeps unpositioned items intact.
        doc.create_zone(
            "zone-legacy",
            "Inbox",
            &owner.device_id,
            SpaceBoardPosition {
                x: -50.0,
                y: 25.0,
                width: 400.0,
                height: 300.0,
                z_index: 1,
            },
        )
        .unwrap();
        assert!(doc.items[0].board_position.is_none());

        let snapshot = doc.clone();
        assert_eq!(
            doc.put_item_in_zone("legacy-1", "zone-legacy", None, Some(20)),
            Err(SpaceCanvasError::InvalidGeometry(
                "item has no valid board position"
            ))
        );
        assert_eq!(doc, snapshot);
        store.save_space_document(&doc).unwrap();
        (sid, doc)
    };

    // Reopen from disk, migrate explicitly, move card into zone, save, and reopen again.
    let saved_after_zone = {
        let store = SharedSpaceStore::open(dir.path()).unwrap();
        let loaded = store.load_space_document(&space_id).unwrap().unwrap();
        assert_eq!(loaded, before_migration);
        let mut migrated = loaded.migrated_to_canvas().unwrap();
        assert_eq!(migrated, migrated.clone().migrated_to_canvas().unwrap());
        assert!(migrated.items[0].board_position.is_some());
        migrated
            .put_item_in_zone(
                "legacy-1",
                "zone-legacy",
                Some(CanvasPoint { x: 10.5, y: 75.25 }),
                Some(30),
            )
            .unwrap();
        store.save_space_document(&migrated).unwrap();
        migrated
    };

    let store = SharedSpaceStore::open(dir.path()).unwrap();
    let reopened = store.load_space_document(&space_id).unwrap().unwrap();
    assert_eq!(reopened, saved_after_zone);
    let world = reopened.world_position(&reopened.items[0]).unwrap();
    assert_eq!((world.x, world.y), (10.5, 75.25));

    let page_json = host::catalog_page(
        &store,
        &owner,
        &space_id,
        &guest.device_id,
        &guest.public_key_b64(),
        None,
        0,
        16_384,
        35,
    )
    .unwrap();
    let page: serde_json::Value = serde_json::from_str(&page_json).unwrap();
    assert_eq!(page["items"][0]["zone_id"], "zone-legacy");
    assert_eq!(page["items"][0]["board_x"], 10.5);
    assert_eq!(page["items"][0]["board_y"], 75.25);
}

#[test]
fn invalid_operations_and_limits_leave_document_unchanged() {
    let mut doc = make_doc("sp-guard", "dev-org");
    doc.create_zone(
        "z1",
        "One",
        "dev-org",
        SpaceBoardPosition {
            x: 10.0,
            y: 20.0,
            width: 300.0,
            height: 200.0,
            z_index: 1,
        },
    )
    .unwrap();
    doc.create_zone(
        "z2",
        "Two",
        "dev-org",
        SpaceBoardPosition {
            x: 400.0,
            y: 20.0,
            width: 300.0,
            height: 200.0,
            z_index: 2,
        },
    )
    .unwrap();
    doc.items
        .push(make_item("sp-guard", "free", "dev-org", 15.0, 25.0, 3));
    let mut in_z1 = make_item("sp-guard", "in-z1", "dev-org", 5.0, 5.0, 4);
    in_z1.zone_id = Some("z1".to_string());
    doc.items.push(in_z1);
    let mut deleted = make_item("sp-guard", "del", "dev-org", 5.0, 5.0, 5);
    deleted.deleted = true;
    doc.items.push(deleted);
    let mut del_in_z1 = make_item("sp-guard", "del-z1", "dev-org", f64::MAX / 2.0, 0.0, 6);
    del_in_z1.zone_id = Some("z1".to_string());
    del_in_z1.deleted = true;
    doc.items.push(del_in_z1);

    let snapshot = doc.clone();

    // Invalid titles, IDs, duplicate zones, invalid geometry.
    assert!(doc
        .create_zone(
            "z1",
            "Dup",
            "dev-org",
            SpaceBoardPosition {
                x: 0.0,
                y: 0.0,
                width: 10.0,
                height: 10.0,
                z_index: 1,
            },
        )
        .is_err());
    assert!(doc
        .create_zone(
            "bad|id",
            "Title",
            "dev-org",
            SpaceBoardPosition {
                x: 0.0,
                y: 0.0,
                width: 10.0,
                height: 10.0,
                z_index: 1,
            },
        )
        .is_err());
    assert!(doc
        .create_zone(
            " ",
            "Title",
            "dev-org",
            SpaceBoardPosition {
                x: 0.0,
                y: 0.0,
                width: 10.0,
                height: 10.0,
                z_index: 1,
            },
        )
        .is_err());
    let long_title = "a".repeat(SPACE_LIMITS.max_title_bytes + 1);
    assert!(doc.rename_zone("z1", &long_title).is_err());
    assert!(doc.rename_zone("z1", "   ").is_err());
    assert!(doc.rename_zone("missing", "Ok").is_err());

    for bad_frame in [
        SpaceBoardPosition {
            x: f64::NAN,
            y: 0.0,
            width: 10.0,
            height: 10.0,
            z_index: 1,
        },
        SpaceBoardPosition {
            x: 0.0,
            y: f64::INFINITY,
            width: 10.0,
            height: 10.0,
            z_index: 1,
        },
        SpaceBoardPosition {
            x: 0.0,
            y: 0.0,
            width: 0.0,
            height: 10.0,
            z_index: 1,
        },
        SpaceBoardPosition {
            x: 0.0,
            y: 0.0,
            width: 10.0,
            height: -5.0,
            z_index: 1,
        },
    ] {
        assert!(doc
            .create_zone("z-bad", "Bad", "dev-org", bad_frame)
            .is_err());
    }

    // Overflow on move_zone because of a deleted child in z1.
    assert!(matches!(
        doc.move_zone(
            "z1",
            CanvasPoint {
                x: f64::MAX,
                y: 0.0
            },
        ),
        Err(SpaceCanvasError::InvalidGeometry(_))
    ));
    // Overflow on put_item_in_zone subtraction.
    assert!(matches!(
        doc.put_item_in_zone(
            "free",
            "z1",
            Some(CanvasPoint {
                x: f64::NEG_INFINITY,
                y: 0.0
            }),
            Some(2),
        ),
        Err(SpaceCanvasError::InvalidGeometry(_))
    ));
    assert!(doc
        .move_canvas_item(
            "free",
            CanvasPoint {
                x: f64::NAN,
                y: 1.0
            },
            Some(2),
        )
        .is_err());
    assert!(doc
        .extract_item_from_zone("in-z1", "z1", Some(CanvasPoint { x: f64::INFINITY, y: 0.0 }), Some(2))
        .is_err());

    // Membership, missing ID, and deleted item checks.
    assert_eq!(
        doc.put_item_in_zone("in-z1", "z2", None, Some(2)),
        Err(SpaceCanvasError::ItemAlreadyInZone("z1".to_string()))
    );
    assert_eq!(
        doc.transfer_item_zone("in-z1", "z1", "z1", None, Some(2)),
        Err(SpaceCanvasError::SameZoneTransfer("z1".to_string()))
    );
    assert_eq!(
        doc.transfer_item_zone("in-z1", "z2", "z1", None, Some(2)),
        Err(SpaceCanvasError::ZoneMembershipMismatch {
            expected: "z2".to_string(),
            actual: "z1".to_string(),
        })
    );
    assert_eq!(
        doc.extract_item_from_zone("free", "z1", None, Some(2)),
        Err(SpaceCanvasError::ItemNotInZone("free".to_string()))
    );
    assert_eq!(
        doc.extract_item_from_zone("in-z1", "z2", None, Some(2)),
        Err(SpaceCanvasError::ZoneMembershipMismatch {
            expected: "z2".to_string(),
            actual: "z1".to_string(),
        })
    );
    assert_eq!(
        doc.put_item_in_zone("del", "z1", None, Some(2)),
        Err(SpaceCanvasError::ItemDeleted("del".to_string()))
    );
    assert_eq!(
        doc.transfer_item_zone("del-z1", "z1", "z2", None, Some(2)),
        Err(SpaceCanvasError::ItemDeleted("del-z1".to_string()))
    );
    assert_eq!(
        doc.extract_item_from_zone("del-z1", "z1", None, Some(2)),
        Err(SpaceCanvasError::ItemDeleted("del-z1".to_string()))
    );
    assert_eq!(
        doc.move_canvas_item("del-z1", CanvasPoint { x: 0.0, y: 0.0 }, Some(2)),
        Err(SpaceCanvasError::ItemDeleted("del-z1".to_string()))
    );
    assert_eq!(
        doc.put_item_in_zone("missing", "z1", None, Some(2)),
        Err(SpaceCanvasError::ItemNotFound("missing".to_string()))
    );
    assert_eq!(
        doc.dissolve_zone("missing", Some(2)),
        Err(SpaceCanvasError::ZoneNotFound("missing".to_string()))
    );

    assert_eq!(doc, snapshot);

    // Subtraction overflow with finite values.
    let mut extreme = make_doc("sp-extreme", "dev-org");
    extreme
        .create_zone(
            "z-ext",
            "Extreme",
            "dev-org",
            SpaceBoardPosition {
                x: -f64::MAX,
                y: 0.0,
                width: 100.0,
                height: 100.0,
                z_index: 1,
            },
        )
        .unwrap();
    extreme
        .items
        .push(make_item("sp-extreme", "it-ext", "dev-org", f64::MAX, 0.0, 2));
    let extreme_snapshot = extreme.clone();
    assert!(matches!(
        extreme.put_item_in_zone("it-ext", "z-ext", None, Some(2)),
        Err(SpaceCanvasError::InvalidGeometry(_))
    ));
    assert_eq!(extreme, extreme_snapshot);

    // Future canvas schema version is rejected without mutation.
    let mut future = doc.clone();
    future.canvas.as_mut().unwrap().schema_version = 2;
    let future_snapshot = future.clone();
    assert_eq!(
        future.rename_zone("z1", "Nope"),
        Err(SpaceCanvasError::UnsupportedCanvasVersion(2))
    );
    assert_eq!(future, future_snapshot);

    // Revision overflow on zone and item.
    let mut max_rev = make_doc("sp-rev", "dev-org");
    max_rev
        .create_zone(
            "z-max",
            "Max",
            "dev-org",
            SpaceBoardPosition {
                x: 0.0,
                y: 0.0,
                width: 100.0,
                height: 100.0,
                z_index: 1,
            },
        )
        .unwrap();
    max_rev.canvas.as_mut().unwrap().zones[0].revision = u64::MAX;
    max_rev
        .items
        .push(make_item("sp-rev", "it-max", "dev-org", 10.0, 10.0, 2));
    let max_snapshot = max_rev.clone();
    assert_eq!(
        max_rev.rename_zone("z-max", "Next"),
        Err(SpaceCanvasError::RevisionOverflow)
    );
    assert_eq!(
        max_rev.move_zone("z-max", CanvasPoint { x: 1.0, y: 1.0 }),
        Err(SpaceCanvasError::RevisionOverflow)
    );
    assert_eq!(
        max_rev.put_item_in_zone("it-max", "z-max", None, Some(2)),
        Err(SpaceCanvasError::RevisionOverflow)
    );
    assert_eq!(max_rev, max_snapshot);

    // Zone limit enforcement.
    let mut limited = make_doc("sp-limit", "dev-org");
    limited.canvas = Some(SpaceCanvasLayout {
        schema_version: 1,
        zones: (0..SPACE_LIMITS.max_items_per_space)
            .map(|i| SpaceCanvasZone {
                zone_id: format!("z-{i}"),
                title: "Z".to_string(),
                author_device_id: "dev-org".to_string(),
                revision: 1,
                board_position: SpaceBoardPosition {
                    x: 0.0,
                    y: 0.0,
                    width: 10.0,
                    height: 10.0,
                    z_index: 1,
                },
            })
            .collect(),
    });
    assert_eq!(
        limited.create_zone(
            "z-overflow",
            "Too many",
            "dev-org",
            SpaceBoardPosition {
                x: 0.0,
                y: 0.0,
                width: 10.0,
                height: 10.0,
                z_index: 1,
            },
        ),
        Err(SpaceCanvasError::ZoneLimitExceeded)
    );
    assert_eq!(
        limited.canvas.as_ref().unwrap().zones.len(),
        SPACE_LIMITS.max_items_per_space
    );

    // Store rejects saving an invalid zone identifier.
    let dir = TempDir::new().unwrap();
    let store = SharedSpaceStore::open(dir.path()).unwrap();
    let mut bad_store_doc = make_doc("sp-store", "dev-org");
    bad_store_doc.canvas = Some(SpaceCanvasLayout {
        schema_version: 1,
        zones: vec![SpaceCanvasZone {
            zone_id: "bad|zone".to_string(),
            title: "Ok".to_string(),
            author_device_id: "dev-org".to_string(),
            revision: 1,
            board_position: SpaceBoardPosition {
                x: 0.0,
                y: 0.0,
                width: 10.0,
                height: 10.0,
                z_index: 1,
            },
        }],
    });
    assert!(matches!(
        store.save_space_document(&bad_store_doc),
        Err(SharedSpaceStoreError::InvalidCanvas(_))
    ));
}
