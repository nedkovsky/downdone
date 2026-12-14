use downdone_core::spaces::crypto::{
    verify_transfer_grant_default, InMemorySpaceKeyStore, SpaceCryptoError, SpaceDeviceIdentity,
    SpaceGrantReplayGuard,
};
use downdone_core::spaces::limits::{SharedSpaceLimits, SPACE_LIMITS};
use downdone_core::spaces::models::{
    validate_board_lifetime_default, validate_link_url, validate_note_text, validate_relative_path,
    SharedSpace, SpaceClosedTombstone, SpaceDeviceMember, SpaceInviteRecord, SpaceItem,
    SpaceLocalFileBinding, SpaceOperation, SpaceRole, SpaceSnapshotPage, SpaceTransferGrant,
};
use downdone_core::spaces::store::{
    SharedSpaceDocument, SharedSpaceStore, SharedSpaceStoreError,
};
use serde::{Deserialize, Serialize};
use std::fs;
use std::path::PathBuf;
use tempfile::TempDir;

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
struct FixtureBundle {
    limits: SharedSpaceLimits,
    organizer_public_key_b64: String,
    member_public_key_b64: String,
    space_folder: SharedSpace,
    space_board: SharedSpace,
    closed_space: SharedSpace,
    members: Vec<SpaceDeviceMember>,
    items: Vec<SpaceItem>,
    local_binding: SpaceLocalFileBinding,
    operations: Vec<SpaceOperation>,
    transfer_grant: SpaceTransferGrant,
    snapshot_page: SpaceSnapshotPage,
    tombstone: SpaceClosedTombstone,
}

fn load_golden_fixture() -> FixtureBundle {
    let path = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../../fixtures/stage7/space-fixtures.json");
    let raw = fs::read_to_string(&path).expect("read fixtures/stage7/space-fixtures.json");
    serde_json::from_str(&raw).expect("decode fixtures/stage7/space-fixtures.json")
}

#[test]
fn golden_fixture_decodes_and_round_trips() {
    let bundle = load_golden_fixture();
    assert_eq!(bundle.limits, SPACE_LIMITS);

    let reencoded = serde_json::to_string_pretty(&bundle).expect("re-encode fixture");
    let redecoded: FixtureBundle = serde_json::from_str(&reencoded).expect("re-decode fixture");
    assert_eq!(redecoded, bundle);

    let same_name: Vec<_> = bundle
        .members
        .iter()
        .filter(|m| m.display_name == "Рабочий ПК")
        .collect();
    assert_eq!(same_name.len(), 2);
    assert_ne!(same_name[0].device_id, same_name[1].device_id);

    let snapshot_json = serde_json::to_string(&bundle.snapshot_page).expect("snapshot json");
    assert!(!snapshot_json.contains(&bundle.local_binding.local_path));
    assert!(!snapshot_json.contains("volume_identifier"));
}

#[test]
fn golden_fixture_cryptokits_signatures_verify_in_rust() {
    let bundle = load_golden_fixture();

    downdone_core::spaces::verify_operation(
        &bundle.operations[0],
        &bundle.organizer_public_key_b64,
    )
    .expect("verify organizer op signature from Swift fixture");

    downdone_core::spaces::verify_operation(&bundle.operations[1], &bundle.member_public_key_b64)
        .expect("verify member op signature from Swift fixture");

    verify_transfer_grant_default(
        &bundle.transfer_grant,
        &bundle.organizer_public_key_b64,
        "space-board-002",
        2,
        "dev-win-001",
        "dev-mac-002",
        "item-file-002",
        "v1-104857600",
        1_765_700_650_000,
    )
    .expect("verify transfer grant signature from Swift fixture");
}

#[test]
fn rust_signing_and_grant_security_checks() {
    let bundle = load_golden_fixture();

    // Reject fixture grant signed against wrong public key
    let wrong_key_err = verify_transfer_grant_default(
        &bundle.transfer_grant,
        &bundle.member_public_key_b64,
        "space-board-002",
        2,
        "dev-win-001",
        "dev-mac-002",
        "item-file-002",
        "v1-104857600",
        1_765_700_650_000,
    )
    .unwrap_err();
    assert_eq!(wrong_key_err, SpaceCryptoError::InvalidSignature);

    // Reject expired grant
    let expired_err = verify_transfer_grant_default(
        &bundle.transfer_grant,
        &bundle.organizer_public_key_b64,
        "space-board-002",
        2,
        "dev-win-001",
        "dev-mac-002",
        "item-file-002",
        "v1-104857600",
        bundle.transfer_grant.expires_at_ms + 1,
    )
    .unwrap_err();
    assert_eq!(expired_err, SpaceCryptoError::ExpiredGrant);

    // Reject wrong space & stale generation
    assert_eq!(
        verify_transfer_grant_default(
            &bundle.transfer_grant,
            &bundle.organizer_public_key_b64,
            "space-folder-001",
            2,
            "dev-win-001",
            "dev-mac-002",
            "item-file-002",
            "v1-104857600",
            1_765_700_650_000,
        )
        .unwrap_err(),
        SpaceCryptoError::WrongSpace
    );
    assert!(matches!(
        verify_transfer_grant_default(
            &bundle.transfer_grant,
            &bundle.organizer_public_key_b64,
            "space-board-002",
            3,
            "dev-win-001",
            "dev-mac-002",
            "item-file-002",
            "v1-104857600",
            1_765_700_650_000,
        )
        .unwrap_err(),
        SpaceCryptoError::StaleAccessGeneration {
            expected: 3,
            actual: 2
        }
    ));

    // Rust generates its own identity and signs grant + tests overlong lease > 120s
    let keystore = InMemorySpaceKeyStore::default();
    let org_id = SpaceDeviceIdentity::load_or_create(&keystore).expect("create identity");
    let org_id_reloaded =
        SpaceDeviceIdentity::load_or_create(&keystore).expect("reload identity");
    assert_eq!(org_id.device_id, org_id_reloaded.device_id);
    assert_eq!(org_id.public_key_b64(), org_id_reloaded.public_key_b64());

    let overlong_grant = org_id
        .sign_transfer_grant(SpaceTransferGrant {
            grant_id: "grant-overlong-rs".to_string(),
            space_id: "space-board-002".to_string(),
            access_generation: 2,
            organizer_device_id: org_id.device_id.clone(),
            requester_device_id: "dev-mac-002".to_string(),
            owner_device_id: "dev-win-001".to_string(),
            item_id: "item-file-002".to_string(),
            content_version: "v1-104857600".to_string(),
            transfer_id: "xfer-overlong-rs".to_string(),
            issued_at_ms: 1_765_700_600_000,
            expires_at_ms: 1_765_700_600_000 + 121_000,
            signature_b64: String::new(),
        })
        .expect("sign overlong grant");

    assert!(matches!(
        verify_transfer_grant_default(
            &overlong_grant,
            &org_id.public_key_b64(),
            "space-board-002",
            2,
            "dev-win-001",
            "dev-mac-002",
            "item-file-002",
            "v1-104857600",
            1_765_700_610_000,
        )
        .unwrap_err(),
        SpaceCryptoError::LeaseTooLong {
            actual_ms: 121_000,
            max_ms: 120_000
        }
    ));

    // Replay guard
    let replay_guard = SpaceGrantReplayGuard::new();
    replay_guard
        .redeem(&bundle.transfer_grant, 1_765_700_650_000)
        .expect("first redeem succeeds");
    assert_eq!(
        replay_guard
            .redeem(&bundle.transfer_grant, 1_765_700_650_001)
            .unwrap_err(),
        SpaceCryptoError::GrantReplayDetected(bundle.transfer_grant.grant_id.clone())
    );
}

#[test]
fn validation_helpers_enforce_limits_and_paths() {
    assert!(validate_link_url("https://example.test/refs?v=1", &SPACE_LIMITS).is_ok());
    assert!(validate_link_url("javascript:alert(1)", &SPACE_LIMITS).is_err());
    assert!(validate_link_url("file:///etc/passwd", &SPACE_LIMITS).is_err());
    assert!(validate_relative_path("Съёмка/14 декабря/clip.mov").is_ok());
    assert!(validate_relative_path("../escape.mov").is_err());
    assert!(validate_relative_path("/abs/clip.mov").is_err());
    assert!(validate_relative_path("C:clip.mov").is_err());
    assert!(validate_note_text(&"a".repeat(32_769), &SPACE_LIMITS).is_err());
    assert!(validate_board_lifetime_default(3_599).is_err());
    assert!(validate_board_lifetime_default(86_400).is_ok());
}

#[test]
fn store_persists_isolates_bindings_recovers_tmp_and_checks_schema() {
    let bundle = load_golden_fixture();
    let temp_dir = TempDir::new().expect("temp dir");
    let store = SharedSpaceStore::open(temp_dir.path()).expect("open store");

    let doc = SharedSpaceDocument {
        space: bundle.space_board.clone(),
        members: bundle.members.clone(),
        items: bundle.items.clone(),
        op_log: bundle.operations.clone(),
        invites: vec![SpaceInviteRecord {
            invite_id: "inv-001".to_string(),
            space_id: bundle.space_board.space_id.clone(),
            default_role: SpaceRole::Viewer,
            created_at_ms: 1_765_700_100_000,
            expires_at_ms: Some(1_765_786_500_000),
            revoked: false,
        }],
    };

    store.save_space_document(&doc).expect("save doc");
    store
        .save_local_bindings(&bundle.space_board.space_id, &[bundle.local_binding.clone()])
        .expect("save bindings");
    store
        .record_tombstone(&bundle.tombstone)
        .expect("record tombstone");

    let stale_space_tmp = temp_dir.path().join("spaces/crash.json.tmp.abc");
    let stale_binding_tmp = temp_dir.path().join("bindings/crash.json.tmp.xyz");
    fs::write(&stale_space_tmp, b"partial").expect("write stale tmp");
    fs::write(&stale_binding_tmp, b"partial").expect("write stale binding tmp");

    let reopened = SharedSpaceStore::open(temp_dir.path()).expect("reopen store");
    assert!(!stale_space_tmp.exists());
    assert!(!stale_binding_tmp.exists());

    let loaded_doc = reopened
        .load_space_document(&bundle.space_board.space_id)
        .expect("load doc")
        .expect("doc exists");
    assert_eq!(loaded_doc, doc);

    let loaded_bindings = reopened
        .load_local_bindings(&bundle.space_board.space_id)
        .expect("load bindings");
    assert_eq!(loaded_bindings, vec![bundle.local_binding.clone()]);

    let saved_doc_raw = fs::read_to_string(
        temp_dir
            .path()
            .join(format!("spaces/{}.json", bundle.space_board.space_id)),
    )
    .expect("read saved doc raw");
    assert!(!saved_doc_raw.contains(&bundle.local_binding.local_path));

    assert!(reopened
        .is_closed_space(&bundle.closed_space.space_id)
        .expect("check closed"));
    assert_eq!(reopened.schema_version().expect("schema version"), 1);

    // Unsupported future schema version
    fs::write(
        temp_dir.path().join("store-meta.json"),
        br#"{"schema_version":99,"updated_at_ms":1}"#,
    )
    .expect("write future meta");
    let err = SharedSpaceStore::open(temp_dir.path())
        .err()
        .expect("must fail");
    assert!(matches!(
        err,
        SharedSpaceStoreError::UnsupportedSchemaVersion(99)
    ));
}
