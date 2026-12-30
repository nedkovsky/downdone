use downdone_core::spaces::availability::{
    inspect_binding_with_source, SystemSpaceLocalFileSource,
};
use downdone_core::spaces::sync::{SharedSpaceCreateItemPayload, SharedSpaceSyncEngine};
use downdone_core::spaces::transfer::SharedSpaceBindingHealth;
use downdone_core::spaces::{
    batch_drop_points, create_import_item, image_snapshot_binding, link_draft,
    prune_image_snapshots, store_image_snapshot, text_draft, SharedSpaceAccessController,
    SharedSpaceStore, SpaceBoardPosition, SpaceDeviceIdentity, SpaceFileAvailability,
    SpaceFileMetadata, SpaceImportContent, SpaceItem, SpaceItemKind, SpaceLocalFileBinding,
    SpaceMode, SpaceOperation, SpaceOperationAction, SPACE_LIMITS,
};
use std::collections::HashSet;
use std::fs;
use tempfile::TempDir;

#[test]
fn shared_canvas_fixture_and_import_helpers_match_contract() {
    let fixture: serde_json::Value = serde_json::from_slice(
        &fs::read(concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/../../../fixtures/stage7/canvas-commands.json"
        ))
        .unwrap(),
    )
    .unwrap();
    let point: downdone_core::spaces::CanvasPoint =
        serde_json::from_value(fixture["point"].clone()).unwrap();
    let actual = batch_drop_points(point, 3).unwrap();
    let expected: Vec<downdone_core::spaces::CanvasPoint> =
        serde_json::from_value(fixture["batch"].clone()).unwrap();
    assert_eq!(actual, expected);
    assert_eq!(text_draft("memo", "hello").unwrap().text, "hello");
    let link = link_draft("", "https://example.com/a").unwrap();
    assert_eq!(link.title, "example.com");

    #[derive(serde::Deserialize)]
    struct Object {
        kind: String,
        id: String,
        x: f64,
        y: f64,
        width: f64,
        height: f64,
        z_index: i64,
    }
    let dir = TempDir::new().unwrap();
    let org = SpaceDeviceIdentity::generate().unwrap();
    let store = SharedSpaceStore::open(dir.path()).unwrap();
    let created = SharedSpaceAccessController::new(&store)
        .create_space(
            "Fixture",
            SpaceMode::Folder,
            &org,
            "Org",
            None,
            None,
            None,
            1,
        )
        .unwrap();
    let mut doc = created.document;
    for object in serde_json::from_value::<Vec<Object>>(fixture["objects"].clone()).unwrap() {
        let position = SpaceBoardPosition {
            x: object.x,
            y: object.y,
            width: object.width,
            height: object.height,
            z_index: object.z_index,
        };
        if object.kind == "zone" {
            doc.create_zone(&object.id, &object.id, &org.device_id, position)
                .unwrap();
        } else {
            doc.items.push(SpaceItem {
                item_id: object.id.clone(),
                space_id: doc.space.space_id.clone(),
                kind: SpaceItemKind::Note,
                author_device_id: org.device_id.clone(),
                parent_folder_id: None,
                zone_id: None,
                title: object.id,
                note_text: Some("fixture".into()),
                link_url: None,
                file: None,
                board_position: Some(position),
                revision: 1,
                created_at_ms: 1,
                updated_at_ms: 1,
                deleted: false,
            });
        }
    }
    let bounds = doc.fit_bounds().unwrap().unwrap();
    let expected_bounds = &fixture["bounds"];
    assert_eq!(
        (bounds.x, bounds.y, bounds.width, bounds.height),
        (
            expected_bounds["x"].as_f64().unwrap(),
            expected_bounds["y"].as_f64().unwrap(),
            expected_bounds["width"].as_f64().unwrap(),
            expected_bounds["height"].as_f64().unwrap()
        )
    );
    let plan = doc.arrange_plan().unwrap();
    let actual: Vec<(String, String, f64, f64)> = plan
        .placements
        .iter()
        .map(|p| match p {
            downdone_core::spaces::CanvasArrangeTarget::Item { item_id, position } => {
                ("item".into(), item_id.clone(), position.x, position.y)
            }
            downdone_core::spaces::CanvasArrangeTarget::Zone { zone_id, position } => {
                ("zone".into(), zone_id.clone(), position.x, position.y)
            }
        })
        .collect();
    #[derive(serde::Deserialize)]
    struct Arranged {
        kind: String,
        id: String,
        x: f64,
        y: f64,
    }
    let expected: Vec<(String, String, f64, f64)> =
        serde_json::from_value::<Vec<Arranged>>(fixture["arranged"].clone())
            .unwrap()
            .into_iter()
            .map(|o| (o.kind, o.id, o.x, o.y))
            .collect();
    assert_eq!(actual, expected);
    doc.apply_arrange(&plan, Some(2)).unwrap();
    let reapplied = doc.arrange_plan().unwrap();
    assert_eq!(reapplied.placements, plan.placements);
    assert_eq!(
        reapplied.base_catalog_revision,
        plan.base_catalog_revision + 1
    );
}

#[test]
fn image_snapshot_has_no_source_path_and_prunes_only_unreferenced_managed_files() {
    let dir = TempDir::new().unwrap();
    let image = image::DynamicImage::new_rgb8(3, 2);
    let mut bytes = std::io::Cursor::new(Vec::new());
    image.write_to(&mut bytes, image::ImageFormat::Png).unwrap();
    let snapshot = store_image_snapshot(dir.path(), bytes.get_ref()).unwrap();
    assert_eq!(snapshot.mime_type, "image/png");
    assert_eq!((snapshot.width, snapshot.height), (3, 2));
    assert!(
        !snapshot.relative_path.contains('/'.to_string().as_str())
            || snapshot.relative_path.starts_with("managed-media/")
    );
    assert!(dir.path().join(&snapshot.relative_path).is_file());
    let mut forged = snapshot.clone();
    forged.relative_path = dir
        .path()
        .join(&snapshot.relative_path)
        .to_string_lossy()
        .into_owned();
    assert!(
        image_snapshot_binding(dir.path(), "space", "item", &forged, "volume", "name").is_err()
    );
    let unrelated = dir.path().join("managed-media/user.snapshot");
    fs::write(&unrelated, b"original").unwrap();
    let live = HashSet::from([snapshot.relative_path.clone()]);
    assert_eq!(prune_image_snapshots(dir.path(), &live).unwrap(), 0);
    assert_eq!(fs::read(unrelated).unwrap(), b"original");
    assert_eq!(
        prune_image_snapshots(dir.path(), &HashSet::new()).unwrap(),
        1
    );
}

#[test]
fn created_space_keeps_imported_items_and_canvas_layout_after_close_and_reopen() {
    let dir = TempDir::new().unwrap();
    let org = SpaceDeviceIdentity::generate().unwrap();
    let store = SharedSpaceStore::open(dir.path()).unwrap();
    let access = SharedSpaceAccessController::new(&store);
    let created = access
        .create_space(
            "S5",
            SpaceMode::Folder,
            &org,
            "Organizer",
            None,
            None,
            None,
            1000,
        )
        .unwrap();
    let space_id = created.document.space.space_id.clone();
    let sync = SharedSpaceSyncEngine::new(&store, &access);
    let original_file = dir.path().join("source-original.txt");
    fs::write(&original_file, b"untouched").unwrap();
    let image = image::DynamicImage::new_rgb8(2, 2);
    let mut image_bytes = std::io::Cursor::new(Vec::new());
    image
        .write_to(&mut image_bytes, image::ImageFormat::Png)
        .unwrap();
    let image_snapshot = store_image_snapshot(dir.path(), image_bytes.get_ref()).unwrap();

    let file_metadata = SpaceFileMetadata {
        source_device_id: org.device_id.clone(),
        display_name: "original.txt".into(),
        relative_path: "documents/original.txt".into(),
        size_bytes: 7,
        mime_type: "text/plain".into(),
        content_version: "v1".into(),
        sha256_hex: None,
        availability: SpaceFileAvailability::Available,
        thumbnail_ref: None,
        thumbnail_width: None,
        thumbnail_height: None,
        thumbnail_bytes: None,
    };
    let items = vec![
        create_import_item(
            &space_id,
            "s5-note",
            &org.device_id,
            SpaceImportContent::Text {
                title: "Pasted text".into(),
                text: "from clipboard after explicit action".into(),
            },
            pos(0.0, 0.0, 220.0, 120.0, 2),
            1010,
        )
        .unwrap(),
        create_import_item(
            &space_id,
            "s5-url",
            &org.device_id,
            SpaceImportContent::Url {
                title: "".into(),
                url: "https://example.com/path".into(),
            },
            pos(0.0, 0.0, 220.0, 120.0, 1),
            1010,
        )
        .unwrap(),
        create_import_item(
            &space_id,
            "s5-file",
            &org.device_id,
            SpaceImportContent::File(file_metadata),
            pos(0.0, 0.0, 220.0, 120.0, 3),
            1010,
        )
        .unwrap(),
        create_import_item(
            &space_id,
            "s5-image",
            &org.device_id,
            SpaceImportContent::ImageSnapshot(image_snapshot.clone()),
            pos(0.0, 0.0, 220.0, 120.0, 4),
            1010,
        )
        .unwrap(),
    ];
    for item in items {
        let payload_json =
            serde_json::to_string(&SharedSpaceCreateItemPayload { item: item.clone() }).unwrap();
        let op = org
            .sign_operation(SpaceOperation {
                op_id: format!("op-{}", item.item_id),
                space_id: space_id.clone(),
                sequence: None,
                author_device_id: org.device_id.clone(),
                base_item_revision: 0,
                action: SpaceOperationAction::CreateItem,
                target_item_id: Some(item.item_id),
                access_generation: created.document.space.access_generation,
                created_at_ms: 1010,
                payload_json,
                signature_b64: String::new(),
            })
            .unwrap();
        sync.apply_signed_operation(&space_id, &op, 1010).unwrap();
    }

    let mut doc = store.load_space_document(&space_id).unwrap().unwrap();
    let plan = doc.arrange_plan().unwrap();
    doc.apply_arrange(&plan, Some(1020)).unwrap();
    store.save_space_document(&doc).unwrap();
    store
        .save_local_bindings(
            &space_id,
            &[
                SpaceLocalFileBinding {
                    item_id: "s5-file".into(),
                    space_id: space_id.clone(),
                    local_path: original_file.to_string_lossy().into_owned(),
                    volume_identifier: "test-volume".into(),
                    volume_name: "Test volume".into(),
                    expected_size_bytes: 9,
                    expected_modified_at_ms: 1020,
                    verified_content_version: "v1".into(),
                    verified_sha256_hex: None,
                    bookmark_b64: None,
                    readable: true,
                    last_checked_at_ms: 1020,
                },
                image_snapshot_binding(
                    dir.path(),
                    &space_id,
                    "s5-image",
                    &image_snapshot,
                    "test-volume",
                    "Test volume",
                )
                .unwrap(),
            ],
        )
        .unwrap();
    drop(sync);
    drop(access);
    drop(store);

    let reopened = SharedSpaceStore::open(dir.path()).unwrap();
    let restored = reopened.load_space_document(&space_id).unwrap().unwrap();
    assert_eq!(restored.items.len(), 4);
    assert!(restored.items.iter().any(|i| i.item_id == "s5-note"
        && i.note_text.as_deref() == Some("from clipboard after explicit action")));
    assert!(restored.items.iter().any(
        |i| i.item_id == "s5-url" && i.link_url.as_deref() == Some("https://example.com/path")
    ));
    assert!(restored.items.iter().any(|i| i.item_id == "s5-file"
        && i.file
            .as_ref()
            .is_some_and(|f| f.relative_path == "documents/original.txt")));
    assert!(restored.items.iter().any(|i| {
        i.item_id == "s5-image"
            && i.file.as_ref().is_some_and(|f| {
                f.relative_path == format!("snapshot-{}", image_snapshot.sha256_hex)
            })
    }));
    let bindings = reopened.load_local_bindings(&space_id).unwrap();
    assert_eq!(bindings.len(), 2);
    assert!(bindings
        .iter()
        .any(|b| b.item_id == "s5-file" && b.local_path == original_file.to_string_lossy()));
    assert!(bindings.iter().any(|b| b.item_id == "s5-image"
        && b.local_path
            == dir
                .path()
                .join(&image_snapshot.relative_path)
                .to_string_lossy()));
    let image_binding = bindings.iter().find(|b| b.item_id == "s5-image").unwrap();
    let verified = inspect_binding_with_source(
        image_binding,
        Some(&space_id),
        Some("s5-image"),
        Some(&image_snapshot.sha256_hex),
        Some(image_snapshot.size_bytes),
        Some(&image_snapshot.sha256_hex),
        Some("test-volume"),
        &SystemSpaceLocalFileSource,
    );
    assert_eq!(verified.health, SharedSpaceBindingHealth::Available);
    let mut invalid_binding = image_binding.clone();
    invalid_binding.local_path = dir
        .path()
        .join("missing.snapshot")
        .to_string_lossy()
        .into_owned();
    let invalid = inspect_binding_with_source(
        &invalid_binding,
        Some(&space_id),
        Some("s5-image"),
        Some(&image_snapshot.sha256_hex),
        Some(image_snapshot.size_bytes),
        Some(&image_snapshot.sha256_hex),
        Some("test-volume"),
        &SystemSpaceLocalFileSource,
    );
    assert_ne!(invalid.health, SharedSpaceBindingHealth::Available);
    assert!(!serde_json::to_string(&restored)
        .unwrap()
        .contains(&image_snapshot.relative_path));
    assert_eq!(fs::read(&original_file).unwrap(), b"untouched");
    assert_eq!(restored.space.catalog_revision, doc.space.catalog_revision);
    assert!(restored.items.iter().all(|i| i
        .board_position
        .as_ref()
        .is_some_and(|p| p.x >= 40.0 && p.y >= 40.0)));
    assert!(SPACE_LIMITS.max_items_per_space >= 4);
}

fn pos(x: f64, y: f64, width: f64, height: f64, z_index: i64) -> SpaceBoardPosition {
    SpaceBoardPosition {
        x,
        y,
        width,
        height,
        z_index,
    }
}
