use downdone_core::spaces::access::{
    SharedSpaceAccessAction, SharedSpaceAccessController, SharedSpaceAccessError,
};
use downdone_core::spaces::crypto::{
    verify_transfer_grant_default, InMemorySpaceKeyStore, SpaceCryptoError, SpaceDeviceIdentity,
    SpaceGrantReplayGuard,
};
use downdone_core::spaces::invite::{SharedSpaceInviteLink, SharedSpaceLinkError};
use downdone_core::spaces::limits::{SharedSpaceLimits, SPACE_LIMITS};
use downdone_core::spaces::models::{
    validate_board_lifetime_default, validate_link_url, validate_note_text, validate_relative_path,
    MembershipStatus, SharedSpace, SpaceBoardPosition, SpaceClosedTombstone, SpaceDeviceMember,
    SpaceFileAvailability, SpaceFileMetadata, SpaceInviteRecord, SpaceItem, SpaceItemKind,
    SpaceLocalFileBinding, SpaceMode, SpaceOperation, SpaceOperationAction, SpaceRole,
    SpaceSnapshotPage, SpaceState, SpaceTransferGrant, SpaceViewMode,
};
use downdone_core::spaces::sync::{
    compute_board_bounds, sort_and_filter_items, SharedSpaceClientReplica,
    SharedSpaceCreateItemPayload, SharedSpaceDeltaResponse, SharedSpaceMoveItemPayload,
    SharedSpaceOpOutcome, SharedSpaceSortOrder, SharedSpaceSyncEngine,
    SharedSpaceUpdateNotePayload,
};
use downdone_core::spaces::thumbnails::generate_stripped_thumbnail_from_path;
use downdone_core::spaces::transfer::{
    sha256_hex_of_file, SharedSpaceBindingHealth, SharedSpaceRelinkResult,
    SharedSpaceResumeCheckpoint, SharedSpaceTransferEngine, SharedSpaceTransferError,
    DEFAULT_CHUNK_SIZE,
};
use std::collections::HashMap;
use std::path::Path;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::time::Instant;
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
    for instant in [bundle.transfer_grant.issued_at_ms - 1, bundle.transfer_grant.expires_at_ms, bundle.transfer_grant.expires_at_ms + 1] {
        let expired_err = verify_transfer_grant_default(
            &bundle.transfer_grant,
            &bundle.organizer_public_key_b64,
            "space-board-002",
            2,
            "dev-win-001",
            "dev-mac-002",
            "item-file-002",
            "v1-104857600",
            instant,
        )
        .unwrap_err();
        assert_eq!(expired_err, SpaceCryptoError::ExpiredGrant);
    }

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
    let context = downdone_core::spaces::crypto::SpaceTransferContext {
        organizer_device_id: "dev-org-001",
        organizer_public_key_b64: &bundle.organizer_public_key_b64,
        space_id: "space-board-002",
        access_generation: 2,
        space_expiry: None,
        owner_device_id: "dev-win-001",
        requester_device_id: "dev-mac-002",
        item_id: "item-file-002",
        content_version: "v1-104857600",
        transfer_id: "xfer-001",
    };
    for (transfer, org, expiry) in [
        ("other", "dev-org-001", None),
        ("xfer-001", "other", None),
        ("xfer-001", "dev-org-001", Some(1_765_700_700_000)),
    ] {
        let invalid = downdone_core::spaces::crypto::SpaceTransferContext {
            transfer_id: transfer, organizer_device_id: org, space_expiry: expiry, ..context
        };
        assert_eq!(
            invalid.accept(&bundle.transfer_grant, 1_765_700_650_000, &replay_guard),
            Err(SpaceCryptoError::WrongTransferContext)
        );
    }
    context
        .accept(&bundle.transfer_grant, 1_765_700_650_000, &replay_guard)
        .expect("first redeem succeeds");
    assert_eq!(
        context
            .accept(&bundle.transfer_grant, 1_765_700_650_001, &replay_guard)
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
        canvas: None,
        compacted_through_sequence: None,
        remote_registration: None,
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

#[derive(Debug, Deserialize)]
struct InviteCasesBundle {
    link_cases: Vec<InviteLinkCase>,
    expiry_cases: Vec<ExpiryCase>,
}

#[derive(Debug, Deserialize)]
struct InviteLinkCase {
    name: String,
    url: String,
    allow_loopback: bool,
    expect_valid: bool,
    expected_space_id: Option<String>,
    expected_invite_id: Option<String>,
    expected_error: Option<String>,
}

#[derive(Debug, Deserialize)]
struct ExpiryCase {
    name: String,
    mode: SpaceMode,
    created_at_ms: i64,
    expires_at_ms: Option<i64>,
    check_at_ms: i64,
    expect_state: SpaceState,
}

fn map_link_error(err: &SharedSpaceLinkError) -> &'static str {
    match err {
        SharedSpaceLinkError::InvalidUrl => "invalid_url",
        SharedSpaceLinkError::UnsupportedScheme => "unsupported_scheme",
        SharedSpaceLinkError::InsecureOrigin => "insecure_origin",
        SharedSpaceLinkError::InvalidSpaceIdentifier => "invalid_space_identifier",
        SharedSpaceLinkError::InvalidInviteIdentifier => "invalid_invite_identifier",
        SharedSpaceLinkError::QuerySecretForbidden => "query_secret_forbidden",
        SharedSpaceLinkError::MissingOrInvalidSecret => "missing_or_invalid_secret",
    }
}

#[test]
fn invite_cases_table_and_secret_redaction() {
    let path = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../../fixtures/stage7/invite-cases.json");
    let raw = fs::read_to_string(path).expect("read invite-cases.json");
    let cases: InviteCasesBundle = serde_json::from_str(&raw).expect("decode invite-cases.json");

    for case in &cases.link_cases {
        match SharedSpaceInviteLink::parse(&case.url, case.allow_loopback) {
            Ok(parsed) => {
                assert!(case.expect_valid, "expected error for '{}'", case.name);
                assert_eq!(Some(parsed.space_id.clone()), case.expected_space_id);
                assert_eq!(Some(parsed.invite_id.clone()), case.expected_invite_id);
                assert!(!format!("{parsed}").contains(&parsed.secret_string));
                assert!(!format!("{parsed:?}").contains(&parsed.secret_string));
            }
            Err(err) => {
                assert!(!case.expect_valid, "expected valid for '{}': {err:?}", case.name);
                assert_eq!(
                    Some(map_link_error(&err).to_string()),
                    case.expected_error,
                    "wrong error on '{}'",
                    case.name
                );
            }
        }
    }
}

#[test]
fn access_controller_admission_roles_rotation_and_expiry() {
    let path = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../../fixtures/stage7/invite-cases.json");
    let raw = fs::read_to_string(path).expect("read invite-cases.json");
    let cases: InviteCasesBundle = serde_json::from_str(&raw).expect("decode invite-cases.json");

    let temp_dir = TempDir::new().expect("temp dir");
    let store = SharedSpaceStore::open(temp_dir.path()).expect("open store");
    let ctrl = SharedSpaceAccessController::new(&store);

    let org = SpaceDeviceIdentity::generate().expect("org id");
    let m1 = SpaceDeviceIdentity::generate().expect("m1 id");
    let m2 = SpaceDeviceIdentity::generate().expect("m2 id");
    let outsider = SpaceDeviceIdentity::generate().expect("outsider id");
    let base_now = 1_765_700_000_000_i64;

    let created = ctrl
        .create_space(
            "Съёмка 14 декабря",
            SpaceMode::Board,
            &org,
            "Аня · Mac",
            None,
            Some(86_400),
            None,
            base_now,
        )
        .expect("create space");
    let space_id = created.document.space.space_id.clone();
    let inv1 = created.invite_link.clone();

    assert_eq!(
        ctrl.submit_join_request(
            &space_id,
            &inv1.invite_id,
            Some(&"0".repeat(64)),
            &outsider.device_id,
            &outsider.public_key_b64(),
            "Чужак",
            None,
            true,
            base_now + 100,
        )
        .unwrap_err(),
        SharedSpaceAccessError::InvalidInviteSecret
    );

    ctrl.submit_join_request(
        &space_id,
        &inv1.invite_id,
        Some(&inv1.invite_secret_hash_hex()),
        &m1.device_id,
        &m1.public_key_b64(),
        "Борис · ПК",
        None,
        false,
        base_now + 200,
    )
    .expect("m1 join");
    ctrl.submit_join_request(
        &space_id,
        &inv1.invite_id,
        Some(&inv1.invite_secret_hash_hex()),
        &m2.device_id,
        &m2.public_key_b64(),
        "Телефон",
        None,
        true,
        base_now + 250,
    )
    .expect("m2 join");

    assert_eq!(
        ctrl.authorized_snapshot(&space_id, &m1.device_id, 0, base_now + 300)
            .unwrap_err(),
        SharedSpaceAccessError::NotAdmitted
    );

    assert_eq!(
        ctrl.admit_pending_member(
            &space_id,
            &org.device_id,
            &m1.device_id,
            SpaceRole::Organizer,
            base_now + 310,
        )
        .unwrap_err(),
        SharedSpaceAccessError::CannotAssignOrganizerRole
    );

    ctrl.admit_pending_member(&space_id, &org.device_id, &m1.device_id, SpaceRole::Member, base_now + 320)
        .expect("admit m1");
    ctrl.admit_pending_member(&space_id, &org.device_id, &m2.device_id, SpaceRole::Viewer, base_now + 330)
        .expect("admit m2");

    assert!(ctrl
        .authorized_snapshot(&space_id, &m1.device_id, 0, base_now + 340)
        .is_ok());
    assert!(ctrl
        .authorized_snapshot(&space_id, &m2.device_id, 0, base_now + 350)
        .is_ok());

    assert!(ctrl
        .can_perform(SharedSpaceAccessAction::AddOwnItem, &m1.device_id, None, &space_id, base_now + 400)
        .unwrap());
    assert!(!ctrl
        .can_perform(
            SharedSpaceAccessAction::UnpublishOtherItem,
            &m1.device_id,
            Some(&org.device_id),
            &space_id,
            base_now + 400
        )
        .unwrap());
    assert!(!ctrl
        .can_perform(SharedSpaceAccessAction::AddOwnItem, &m2.device_id, None, &space_id, base_now + 400)
        .unwrap());
    assert!(ctrl
        .can_perform(SharedSpaceAccessAction::DownloadFile, &m2.device_id, None, &space_id, base_now + 400)
        .unwrap());
    assert!(!ctrl
        .can_perform(
            SharedSpaceAccessAction::ReplaceOtherOriginal,
            &org.device_id,
            Some(&m1.device_id),
            &space_id,
            base_now + 400
        )
        .unwrap());

    let inv2 = ctrl
        .rotate_invite(&space_id, &org.device_id, None, base_now + 500)
        .expect("rotate invite");
    assert_ne!(inv2.invite_id, inv1.invite_id);
    assert_eq!(
        ctrl.submit_join_request(
            &space_id,
            &inv1.invite_id,
            Some(&inv1.invite_secret_hash_hex()),
            &outsider.device_id,
            &outsider.public_key_b64(),
            "Опоздавший",
            None,
            true,
            base_now + 510,
        )
        .unwrap_err(),
        SharedSpaceAccessError::InviteRevoked
    );

    let snap = ctrl
        .authorized_snapshot(&space_id, &m1.device_id, 0, base_now + 520)
        .expect("approved peers stay admitted");
    assert_eq!(snap.members.len(), 3);

    let recreated = SharedSpaceAccessController::new(&store);
    let restarted_store = SharedSpaceStore::open(temp_dir.path()).unwrap();
    let restarted = SharedSpaceAccessController::new(&restarted_store);
    let join = |controller: &SharedSpaceAccessController, id: &str, key: &str| {
        controller.submit_join_request(
            &space_id, &inv2.invite_id, Some(&inv2.invite_secret_hash_hex()),
            id, key, "Guest", None, true, base_now + 530,
        )
    };
    assert_eq!(join(&restarted, &outsider.device_id, &outsider.public_key_b64()).unwrap_err(),
        SharedSpaceAccessError::InvalidInviteSecret);
    for id in [&org.device_id, &m1.device_id] {
        assert_eq!(join(&recreated, id, &outsider.public_key_b64()).unwrap_err(),
            SharedSpaceAccessError::UnauthorizedRole);
    }
    assert_eq!(join(&recreated, &outsider.device_id, &m1.public_key_b64()).unwrap_err(),
        SharedSpaceAccessError::UnauthorizedRole);
    recreated.deny_or_revoke_member(&space_id, &org.device_id, &m1.device_id, base_now + 525).unwrap();
    assert_eq!(join(&recreated, &m1.device_id, &m1.public_key_b64()).unwrap_err(),
        SharedSpaceAccessError::UnauthorizedRole);
    let refreshed = ctrl.authorized_snapshot(&space_id, &m2.device_id, 0, base_now + 540).unwrap();
    assert_eq!(refreshed.space.access_generation, snap.space.access_generation + 1);

    for ec in &cases.expiry_cases {
        let sub_dir = temp_dir.path().join(format!("exp-{}", ec.name));
        let exp_store = SharedSpaceStore::open(&sub_dir).expect("open exp store");
        let exp_ctrl = SharedSpaceAccessController::new(&exp_store);
        let ttl = ec.expires_at_ms.map(|e| (e - ec.created_at_ms) / 1000);
        let c = exp_ctrl
            .create_space(
                &format!("Test {}", ec.name),
                ec.mode,
                &org,
                "Org",
                None,
                ttl,
                None,
                ec.created_at_ms,
            )
            .expect("create exp space");

        let reopened_store = SharedSpaceStore::open(&sub_dir).expect("reopen exp store");
        let reopened_ctrl = SharedSpaceAccessController::new(&reopened_store);
        let actual = reopened_ctrl
            .evaluate_expiration(&c.document.space.space_id, ec.check_at_ms)
            .expect("evaluate expiry");
        assert_eq!(actual, ec.expect_state, "expiry mismatch for {}", ec.name);
    }
}

#[derive(Debug, Deserialize)]
struct SyncScenariosBundle {
    initial_note_text: String,
    winner_note_text: String,
    stale_note_text: String,
    initial_position: SpaceBoardPosition,
    accepted_position: SpaceBoardPosition,
    stale_position: SpaceBoardPosition,
    synthetic_files: Vec<SyntheticSyncFile>,
}

#[derive(Debug, Deserialize)]
struct SyntheticSyncFile {
    rel_path: String,
    size_bytes: usize,
}

#[test]
fn sync_engine_publish_conflicts_tombstone_and_10k_pagination() {
    let sync_path = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../../fixtures/stage7/sync-scenarios.json");
    let scenarios: SyncScenariosBundle =
        serde_json::from_str(&fs::read_to_string(sync_path).expect("read sync-scenarios.json"))
            .expect("decode sync-scenarios.json");

    let temp_dir = TempDir::new().expect("temp dir");
    let store = SharedSpaceStore::open(temp_dir.path()).expect("open store");
    let ctrl = SharedSpaceAccessController::new(&store);
    let sync = SharedSpaceSyncEngine::new(&store, &ctrl);

    let org = SpaceDeviceIdentity::generate().expect("org");
    let member = SpaceDeviceIdentity::generate().expect("member");
    let now_ms = 1_765_700_000_000_i64;

    let created = ctrl
        .create_space("Studio Sync", SpaceMode::Board, &org, "Org", None, Some(86_400), None, now_ms)
        .expect("create space");
    let space_id = created.document.space.space_id.clone();

    ctrl.submit_join_request(
        &space_id,
        &created.invite_link.invite_id,
        Some(&created.invite_link.invite_secret_hash_hex()),
        &member.device_id,
        &member.public_key_b64(),
        "Member",
        None,
        false,
        now_ms + 10,
    )
    .expect("join");
    ctrl.admit_pending_member(&space_id, &org.device_id, &member.device_id, SpaceRole::Member, now_ms + 20)
        .expect("admit");

    let src_root = temp_dir.path().join("publish-src");
    let outside = temp_dir.path().join("outside-secret.txt");
    fs::write(&outside, b"do-not-leak").expect("outside");
    for sf in &scenarios.synthetic_files {
        let fpath = src_root.join(&sf.rel_path);
        fs::create_dir_all(fpath.parent().unwrap()).expect("mkdir");
        fs::write(&fpath, vec![0x42u8; sf.size_bytes]).expect("write");
    }
    #[cfg(unix)]
    {
        std::os::unix::fs::symlink(&outside, src_root.join("evil-escape.txt")).expect("symlink");
    }

    let (report, ops) = sync
        .prepare_local_publish(&space_id, &org, &[src_root.as_path()], None, now_ms + 100)
        .expect("prepare publish");
    assert_eq!(report.created_bindings.len(), scenarios.synthetic_files.len());
    #[cfg(unix)]
    assert_eq!(report.skipped_paths.len(), 1);
    for op in &ops {
        sync.apply_signed_operation(&space_id, op, now_ms + 110)
            .expect("apply publish op");
    }
    let raw_catalog = fs::read_to_string(temp_dir.path().join(format!("spaces/{space_id}.json")))
        .expect("read catalog");
    assert!(!raw_catalog.contains(&src_root.to_string_lossy().to_string()));

    let doc = store.load_space_document(&space_id).unwrap().unwrap();
    let gen = doc.space.access_generation;
    let note_id = "itm-note-sync-1";
    let note_item = SpaceItem {
        zone_id: None,
        item_id: note_id.to_string(),
        space_id: space_id.clone(),
        kind: SpaceItemKind::Note,
        author_device_id: member.device_id.clone(),
        parent_folder_id: None,
        title: "Заметка".to_string(),
        note_text: Some(scenarios.initial_note_text.clone()),
        link_url: None,
        file: None,
        board_position: Some(scenarios.initial_position.clone()),
        revision: 1,
        created_at_ms: now_ms + 200,
        updated_at_ms: now_ms + 200,
        deleted: false,
    };
    let create_op = member
        .sign_operation(SpaceOperation {
            op_id: "op-create-note-1".to_string(),
            space_id: space_id.clone(),
            sequence: None,
            author_device_id: member.device_id.clone(),
            base_item_revision: 0,
            action: SpaceOperationAction::CreateItem,
            target_item_id: Some(note_id.to_string()),
            access_generation: gen,
            created_at_ms: now_ms + 200,
            payload_json: serde_json::to_string(&SharedSpaceCreateItemPayload { item: note_item }).unwrap(),
            signature_b64: String::new(),
        })
        .unwrap();
    assert!(matches!(
        sync.apply_signed_operation(&space_id, &create_op, now_ms + 205).unwrap(),
        SharedSpaceOpOutcome::Applied { .. }
    ));
    assert!(matches!(
        sync.apply_signed_operation(&space_id, &create_op, now_ms + 210).unwrap(),
        SharedSpaceOpOutcome::Duplicate { .. }
    ));

    let win_note = member
        .sign_operation(SpaceOperation {
            op_id: "op-note-win".to_string(),
            space_id: space_id.clone(),
            sequence: None,
            author_device_id: member.device_id.clone(),
            base_item_revision: 1,
            action: SpaceOperationAction::UpdateNote,
            target_item_id: Some(note_id.to_string()),
            access_generation: gen,
            created_at_ms: now_ms + 220,
            payload_json: serde_json::to_string(&SharedSpaceUpdateNotePayload {
                note_text: scenarios.winner_note_text.clone(),
            })
            .unwrap(),
            signature_b64: String::new(),
        })
        .unwrap();
    let foreign_note = org.sign_operation(SpaceOperation {
        op_id: "op-foreign-edit".into(),
        author_device_id: org.device_id.clone(),
        signature_b64: String::new(),
        ..win_note.clone()
    }).unwrap();
    assert!(matches!(
        sync.apply_signed_operation(&space_id, &foreign_note, now_ms + 222),
        Err(downdone_core::spaces::sync::SharedSpaceSyncError::Access(SharedSpaceAccessError::UnauthorizedRole))
    ));
    sync.apply_signed_operation(&space_id, &win_note, now_ms + 225).unwrap();

    let stale_note = member
        .sign_operation(SpaceOperation {
            op_id: "op-note-stale".to_string(),
            space_id: space_id.clone(),
            sequence: None,
            author_device_id: member.device_id.clone(),
            base_item_revision: 1,
            action: SpaceOperationAction::UpdateNote,
            target_item_id: Some(note_id.to_string()),
            access_generation: gen,
            created_at_ms: now_ms + 230,
            payload_json: serde_json::to_string(&SharedSpaceUpdateNotePayload {
                note_text: scenarios.stale_note_text.clone(),
            })
            .unwrap(),
            signature_b64: String::new(),
        })
        .unwrap();
    assert_eq!(
        sync.apply_signed_operation(&space_id, &stale_note, now_ms + 235).unwrap(),
        SharedSpaceOpOutcome::NoteConflict {
            item_id: note_id.to_string(),
            server_revision: 2,
            server_text: scenarios.winner_note_text.clone(),
            rejected_draft_text: scenarios.stale_note_text.clone(),
        }
    );

    let win_move = member
        .sign_operation(SpaceOperation {
            op_id: "op-move-win".to_string(),
            space_id: space_id.clone(),
            sequence: None,
            author_device_id: member.device_id.clone(),
            base_item_revision: 2,
            action: SpaceOperationAction::MoveItem,
            target_item_id: Some(note_id.to_string()),
            access_generation: gen,
            created_at_ms: now_ms + 240,
            payload_json: serde_json::to_string(&SharedSpaceMoveItemPayload {
                parent_folder_id: None,
                board_position: Some(scenarios.accepted_position.clone()),
            })
            .unwrap(),
            signature_b64: String::new(),
        })
        .unwrap();
    sync.apply_signed_operation(&space_id, &win_move, now_ms + 245).unwrap();

    let stale_move = member
        .sign_operation(SpaceOperation {
            op_id: "op-move-stale".to_string(),
            space_id: space_id.clone(),
            sequence: None,
            author_device_id: member.device_id.clone(),
            base_item_revision: 1,
            action: SpaceOperationAction::MoveItem,
            target_item_id: Some(note_id.to_string()),
            access_generation: gen,
            created_at_ms: now_ms + 250,
            payload_json: serde_json::to_string(&SharedSpaceMoveItemPayload {
                parent_folder_id: None,
                board_position: Some(scenarios.stale_position.clone()),
            })
            .unwrap(),
            signature_b64: String::new(),
        })
        .unwrap();
    assert_eq!(
        sync.apply_signed_operation(&space_id, &stale_move, now_ms + 255).unwrap(),
        SharedSpaceOpOutcome::PositionConflict {
            item_id: note_id.to_string(),
            server_revision: 3,
            accepted_position: Some(scenarios.accepted_position.clone()),
        }
    );

    let del_op = org
        .sign_operation(SpaceOperation {
            op_id: "op-del-note".to_string(),
            space_id: space_id.clone(),
            sequence: None,
            author_device_id: org.device_id.clone(),
            base_item_revision: 3,
            action: SpaceOperationAction::UnpublishItem,
            target_item_id: Some(note_id.to_string()),
            access_generation: gen,
            created_at_ms: now_ms + 260,
            payload_json: "{}".to_string(),
            signature_b64: String::new(),
        })
        .unwrap();
    sync.apply_signed_operation(&space_id, &del_op, now_ms + 265).unwrap();
    assert_eq!(
        sync.apply_signed_operation(&space_id, &stale_note, now_ms + 270).unwrap(),
        SharedSpaceOpOutcome::RejectedDeleted {
            item_id: note_id.to_string()
        }
    );

    let pages = sync
        .build_all_snapshot_pages(&space_id, &member.device_id, now_ms + 280)
        .unwrap();
    let cur_doc = store.load_space_document(&space_id).unwrap().unwrap();
    let mut replica = SharedSpaceClientReplica::new();
    replica.replace_with_snapshot_pages(&pages, cur_doc.op_log.last().and_then(|o| o.sequence).unwrap_or(0));
    replica.apply_delta_operation(&create_op);
    assert!(!replica.visible_items().iter().any(|i| i.item_id == note_id));

    let mut gap_doc = cur_doc;
    gap_doc.compacted_through_sequence = Some(100);
    store.save_space_document(&gap_doc).unwrap();
    assert!(matches!(
        sync.fetch_delta(&space_id, &member.device_id, 3, now_ms + 290).unwrap(),
        SharedSpaceDeltaResponse::SnapshotRequired { .. }
    ));

    // 10,000-card catalog pagination benchmark
    let bench = ctrl
        .create_space("Bench 10k", SpaceMode::Folder, &org, "BenchOrg", None, None, None, now_ms)
        .unwrap();
    let bench_id = bench.document.space.space_id.clone();
    let mut bench_doc = store.load_space_document(&bench_id).unwrap().unwrap();
    bench_doc.items.reserve(10_000);
    for i in 0..10_000_usize {
        bench_doc.items.push(SpaceItem {
            zone_id: None,
            item_id: format!("bench-itm-{i}"),
            space_id: bench_id.clone(),
            kind: SpaceItemKind::File,
            author_device_id: org.device_id.clone(),
            parent_folder_id: None,
            title: format!("Clip_{i}.mov"),
            note_text: None,
            link_url: None,
            file: Some(SpaceFileMetadata {
                source_device_id: org.device_id.clone(),
                display_name: format!("Clip_{i}.mov"),
                relative_path: format!("Batch/Clip_{i}.mov"),
                size_bytes: 1_048_576,
                mime_type: "video/quicktime".to_string(),
                content_version: "v1-1048576".to_string(),
                sha256_hex: None,
                availability: SpaceFileAvailability::Available,
                thumbnail_ref: None,
                thumbnail_width: None,
                thumbnail_height: None,
                thumbnail_bytes: None,
            }),
            board_position: None,
            revision: 1,
            created_at_ms: now_ms + i as i64,
            updated_at_ms: now_ms + i as i64,
            deleted: false,
        });
    }
    store.save_space_document(&bench_doc).unwrap();

    let t0 = Instant::now();
    let bench_pages = sync
        .build_all_snapshot_pages(&bench_id, &org.device_id, now_ms + 1000)
        .unwrap();
    let elapsed_ms = t0.elapsed().as_secs_f64() * 1000.0;
    let total_items: usize = bench_pages.iter().map(|p| p.items.len()).sum();
    let mut max_bytes = 0usize;
    let mut total_wire_bytes = 0usize;
    for p in &bench_pages {
        let len = serde_json::to_vec(p).unwrap().len();
        max_bytes = max_bytes.max(len);
        total_wire_bytes += len;
    }
    assert_eq!(total_items, 10_000);
    assert!(max_bytes <= SPACE_LIMITS.max_snapshot_page_bytes);
    println!(
        "RUST BENCH 10k: pages={}, maxPageBytes={}, totalWireBytes={}, elapsedMs={:.1}",
        bench_pages.len(),
        max_bytes,
        total_wire_bytes,
        elapsed_ms
    );
}

#[derive(Debug, Deserialize)]
struct TransferCasesBundle {
    files: Vec<TransferSyntheticSpec>,
    interrupt_after_bytes: u64,
    same_size_replacement_seed_byte: u8,
    large_offset_case: LargeOffsetCase,
}

#[derive(Debug, Deserialize)]
struct TransferSyntheticSpec {
    rel_path: String,
    size_bytes: usize,
    seed_byte: u8,
    stride: u8,
}

#[derive(Debug, Deserialize)]
struct LargeOffsetCase {
    virtual_size_bytes: u64,
    resume_offset: u64,
    expected_remaining_bytes: u64,
    expected_tail_window_start: u64,
    expected_tail_window_length: u64,
}

#[test]
fn transfer_engine_selective_resume_relink_revocation_toctou_and_4gb_math() {
    let tc_path = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../../fixtures/stage7/transfer-cases.json");
    let cases: TransferCasesBundle =
        serde_json::from_str(&fs::read_to_string(tc_path).expect("read transfer-cases.json"))
            .expect("decode transfer-cases.json");

    let temp_dir = TempDir::new().expect("temp dir");
    let store = SharedSpaceStore::open(temp_dir.path()).expect("open store");
    let ctrl = SharedSpaceAccessController::new(&store);
    let sync = SharedSpaceSyncEngine::new(&store, &ctrl);
    let xfer = SharedSpaceTransferEngine::new(&store);

    let org = SpaceDeviceIdentity::generate().expect("org");
    let boris = SpaceDeviceIdentity::generate().expect("boris");
    let anya = SpaceDeviceIdentity::generate().expect("anya");
    let now_ms = 1_765_700_000_000_i64;

    let created = ctrl
        .create_space("Transfer Space", SpaceMode::Folder, &org, "Org", None, None, None, now_ms)
        .expect("create space");
    let space_id = created.document.space.space_id.clone();

    for (dev, name) in [(&boris, "Boris"), (&anya, "Anya")] {
        ctrl.submit_join_request(
            &space_id,
            &created.invite_link.invite_id,
            Some(&created.invite_link.invite_secret_hash_hex()),
            &dev.device_id,
            &dev.public_key_b64(),
            name,
            None,
            false,
            now_ms + 10,
        )
        .expect("join");
        ctrl.admit_pending_member(&space_id, &org.device_id, &dev.device_id, SpaceRole::Member, now_ms + 20)
            .expect("admit");
    }

    let owner_src = temp_dir.path().join("xfer-owner-src");
    let dest_dir = temp_dir.path().join("xfer-dest");
    fs::create_dir_all(&owner_src).unwrap();
    fs::create_dir_all(&dest_dir).unwrap();

    for spec in &cases.files {
        let fpath = owner_src.join(&spec.rel_path);
        fs::create_dir_all(fpath.parent().unwrap()).unwrap();
        let bytes: Vec<u8> = (0..spec.size_bytes)
            .map(|i| spec.seed_byte.wrapping_add(((i * spec.stride as usize) & 0xff) as u8))
            .collect();
        fs::write(&fpath, &bytes).unwrap();
    }

    let project_root = owner_src.join("Проект");
    let (_, ops) = sync
        .prepare_local_publish(&space_id, &boris, &[project_root.as_path()], None, now_ms + 100)
        .unwrap();
    for op in &ops {
        sync.apply_signed_operation(&space_id, op, now_ms + 110).unwrap();
    }

    let doc = store.load_space_document(&space_id).unwrap().unwrap();
    let files: Vec<_> = doc.items.iter().filter(|i| i.kind == SpaceItemKind::File).collect();
    assert_eq!(files.len(), 3);
    for f in &files {
        xfer.cache_binding_sha256(&space_id, &f.item_id).unwrap();
    }
    let bindings: HashMap<String, _> = store
        .load_local_bindings(&space_id)
        .unwrap()
        .into_iter()
        .map(|b| (b.item_id.clone(), b))
        .collect();

    // 1. 1-of-3 selective download + interrupt + strict tail-hash resume + collision safety
    let item0 = files[0];
    let binding0 = bindings.get(&item0.item_id).unwrap().clone();
    let cp_path = temp_dir.path().join("xfer-cp-0.json");
    let grant0 = xfer
        .issue_transfer_grant(&space_id, &item0.item_id, &anya.device_id, None, &org, now_ms + 200)
        .unwrap();

    let drop_err = xfer
        .execute_direct_transfer(
            &grant0,
            &org.public_key_b64(),
            &space_id,
            doc.space.access_generation,
            Some(&anya.device_id),
            &binding0,
            None,
            item0.file.as_ref().unwrap(),
            &dest_dir,
            DEFAULT_CHUNK_SIZE,
            Some(&cp_path),
            None,
            None,
            || false,
            || now_ms + 210,
            Some(cases.interrupt_after_bytes),
            None,
        )
        .unwrap_err();
    assert!(matches!(drop_err, SharedSpaceTransferError::IoFailed(_)));
    assert!(cp_path.exists());

    let grant0_resume = xfer
        .issue_transfer_grant(&space_id, &item0.item_id, &anya.device_id, None, &org, now_ms + 300)
        .unwrap();
    let metrics = xfer
        .execute_direct_transfer(
            &grant0_resume,
            &org.public_key_b64(),
            &space_id,
            doc.space.access_generation,
            Some(&anya.device_id),
            &binding0,
            None,
            item0.file.as_ref().unwrap(),
            &dest_dir,
            DEFAULT_CHUNK_SIZE,
            Some(&cp_path),
            None,
            None,
            || false,
            || now_ms + 310,
            None,
            None,
        )
        .unwrap();
    let expected_sha0 = sha256_hex_of_file(Path::new(&binding0.local_path)).unwrap();
    assert_eq!(metrics.resumed_from_offset, cases.interrupt_after_bytes);
    assert_eq!(metrics.retransmitted_bytes, 0);
    assert_eq!(metrics.verified_sha256_hex, expected_sha0);
    assert!(!dest_dir.join(&files[1].file.as_ref().unwrap().relative_path).exists());

    let grant_dup = xfer
        .issue_transfer_grant(&space_id, &item0.item_id, &anya.device_id, None, &org, now_ms + 320)
        .unwrap();
    let dup_metrics = xfer
        .execute_direct_transfer(
            &grant_dup,
            &org.public_key_b64(),
            &space_id,
            doc.space.access_generation,
            Some(&anya.device_id),
            &binding0,
            None,
            item0.file.as_ref().unwrap(),
            &dest_dir,
            DEFAULT_CHUNK_SIZE,
            None,
            None,
            None,
            || false,
            || now_ms + 330,
            None,
            None,
        )
        .unwrap();
    assert_ne!(dup_metrics.final_path, metrics.final_path);

    // 2. Mid-transfer revocation & 120s organizer lease expiry
    let item1 = files[1];
    let binding1 = bindings.get(&item1.item_id).unwrap().clone();
    let grant_revoke = xfer
        .issue_transfer_grant(&space_id, &item1.item_id, &anya.device_id, None, &org, now_ms + 400)
        .unwrap();
    let revoke_flag = AtomicBool::new(false);
    let rev_err = xfer
        .execute_direct_transfer(
            &grant_revoke,
            &org.public_key_b64(),
            &space_id,
            doc.space.access_generation,
            Some(&anya.device_id),
            &binding1,
            None,
            item1.file.as_ref().unwrap(),
            &dest_dir,
            DEFAULT_CHUNK_SIZE,
            None,
            None,
            None,
            || {
                let cur = revoke_flag.swap(true, Ordering::SeqCst);
                cur
            },
            || now_ms + 410,
            None,
            None,
        )
        .unwrap_err();
    assert!(matches!(
        rev_err,
        SharedSpaceTransferError::RevokedDuringTransfer { .. }
    ));

    let tick_calls = AtomicUsize::new(0);
    let lease_err = xfer
        .execute_direct_transfer(
            &grant_revoke,
            &org.public_key_b64(),
            &space_id,
            doc.space.access_generation,
            Some(&anya.device_id),
            &binding1,
            None,
            item1.file.as_ref().unwrap(),
            &dest_dir,
            DEFAULT_CHUNK_SIZE,
            None,
            None,
            None,
            || false,
            || {
                if tick_calls.fetch_add(1, Ordering::SeqCst) >= 1 {
                    grant_revoke.expires_at_ms + 1
                } else {
                    now_ms + 410
                }
            },
            None,
            None,
        )
        .unwrap_err();
    assert_eq!(lease_err, SharedSpaceTransferError::LeaseExpiredPaused);

    // 3. SSD swap with same volumeName -> VolumeDisconnected
    assert_eq!(
        xfer.inspect_local_binding(&binding0, Some("different-uuid-same-label")),
        SharedSpaceBindingHealth::VolumeDisconnected
    );

    // 4. Stale version checkpoint blocks resume, same-size overwrite -> VersionChanged, move + relink
    let stale_part = PathBuf::from(format!(
        "{}.downdone-part",
        dest_dir.join(&item0.file.as_ref().unwrap().relative_path).display()
    ));
    fs::write(&stale_part, vec![0x41u8; 65_536]).unwrap();
    fs::write(
        &cp_path,
        serde_json::to_vec(&SharedSpaceResumeCheckpoint {
            space_id: space_id.clone(),
            item_id: item0.item_id.clone(),
            content_version: "v0-stale".to_string(),
            total_bytes: item0.file.as_ref().unwrap().size_bytes,
            received_bytes: 65_536,
            tail_sha256_hex: "a".repeat(64),
        })
        .unwrap(),
    )
    .unwrap();
    let restart_err = xfer
        .execute_direct_transfer(
            &grant0_resume,
            &org.public_key_b64(),
            &space_id,
            doc.space.access_generation,
            Some(&anya.device_id),
            &binding0,
            None,
            item0.file.as_ref().unwrap(),
            &dest_dir,
            DEFAULT_CHUNK_SIZE,
            Some(&cp_path),
            None,
            None,
            || false,
            || now_ms + 450,
            None,
            None,
        )
        .unwrap_err();
    assert_eq!(restart_err, SharedSpaceTransferError::CleanRestartRequired);

    let orig_bytes = fs::read(&binding0.local_path).unwrap();
    fs::write(
        &binding0.local_path,
        vec![cases.same_size_replacement_seed_byte; orig_bytes.len()],
    )
    .unwrap();
    assert_eq!(
        xfer.inspect_local_binding(&binding0, None),
        SharedSpaceBindingHealth::VersionChanged
    );
    fs::write(&binding0.local_path, &orig_bytes).unwrap();
    let moved_path = temp_dir.path().join("moved-clip.bin");
    fs::rename(&binding0.local_path, &moved_path).unwrap();
    assert_eq!(
        xfer.inspect_local_binding(&binding0, None),
        SharedSpaceBindingHealth::FileMoved
    );
    assert!(matches!(
        xfer.relink_local_file(
            &space_id,
            &item0.item_id,
            &moved_path,
            &binding0.volume_identifier,
            &binding0.volume_name,
            now_ms + 500
        )
        .unwrap(),
        SharedSpaceRelinkResult::Restored(_)
    ));
    let diff_path = temp_dir.path().join("different-clip.bin");
    fs::write(&diff_path, vec![cases.same_size_replacement_seed_byte; 1024]).unwrap();
    assert!(matches!(
        xfer.relink_local_file(
            &space_id,
            &item0.item_id,
            &diff_path,
            &binding0.volume_identifier,
            &binding0.volume_name,
            now_ms + 510
        )
        .unwrap(),
        SharedSpaceRelinkResult::DifferentContent { .. }
    ));

    // 5. Modified during read (TOCTOU) & Insufficient disk space & >4 GiB math
    let item2 = files[2];
    let binding2 = bindings.get(&item2.item_id).unwrap().clone();
    let grant_toctou = xfer
        .issue_transfer_grant(&space_id, &item2.item_id, &anya.device_id, None, &org, now_ms + 600)
        .unwrap();
    let toctou_err = xfer
        .execute_direct_transfer(
            &grant_toctou,
            &org.public_key_b64(),
            &space_id,
            doc.space.access_generation,
            Some(&anya.device_id),
            &binding2,
            None,
            item2.file.as_ref().unwrap(),
            &dest_dir,
            16_384,
            None,
            None,
            None,
            || false,
            || now_ms + 610,
            None,
            Some(16_384),
        )
        .unwrap_err();
    assert_eq!(toctou_err, SharedSpaceTransferError::ModifiedDuringRead);

    let refreshed_binding0 = store
        .load_local_bindings(&space_id)
        .unwrap()
        .into_iter()
        .find(|b| b.item_id == item0.item_id)
        .unwrap();
    let space_err = xfer
        .execute_direct_transfer(
            &grant_dup,
            &org.public_key_b64(),
            &space_id,
            doc.space.access_generation,
            Some(&anya.device_id),
            &refreshed_binding0,
            None,
            item0.file.as_ref().unwrap(),
            &dest_dir,
            DEFAULT_CHUNK_SIZE,
            None,
            None,
            Some(1024),
            || false,
            || now_ms + 335,
            None,
            None,
        )
        .unwrap_err();
    assert_eq!(space_err, SharedSpaceTransferError::InsufficientDiskSpace);

    let large = SharedSpaceTransferEngine::verify_large_offset_64bit_math(
        cases.large_offset_case.virtual_size_bytes,
        cases.large_offset_case.resume_offset,
        DEFAULT_CHUNK_SIZE,
    )
    .unwrap();
    assert_eq!(large.remaining_bytes, cases.large_offset_case.expected_remaining_bytes);
    assert_eq!(large.tail_window_start, cases.large_offset_case.expected_tail_window_start);
    assert_eq!(large.tail_window_length, cases.large_offset_case.expected_tail_window_length);

    // Session boundaries invalidate unexpired grants and suppress writes and new grants.
    let paused = ctrl.pause_space(&space_id, &org.device_id, now_ms + 700).unwrap();
    assert!(matches!(
        xfer.issue_transfer_grant(&space_id, &item0.item_id, &anya.device_id, None, &org, now_ms + 701),
        Err(SharedSpaceTransferError::Unauthorized(code)) if code == "space_paused"
    ));
    assert!(matches!(
        sync.apply_signed_operation(&space_id, &ops[0], now_ms + 701),
        Err(downdone_core::spaces::sync::SharedSpaceSyncError::Access(SharedSpaceAccessError::SpacePaused))
    ));
    let reopened = ctrl.reopen_space(&space_id, &org.device_id, now_ms + 702).unwrap();
    assert_eq!(reopened.space.access_generation, paused.space.access_generation);
    assert!(matches!(
        verify_transfer_grant_default(
            &grant0, &org.public_key_b64(), &space_id, reopened.space.access_generation,
            &boris.device_id, &anya.device_id, &item0.item_id, &grant0.content_version, now_ms + 703,
        ),
        Err(SpaceCryptoError::StaleAccessGeneration { .. })
    ));
}

#[derive(Debug, Deserialize)]
struct UISortingCasesBundle {
    members: Vec<SpaceDeviceMember>,
    items: Vec<SpaceItem>,
    expected_name_asc_ids: Vec<String>,
    expected_size_desc_ids: Vec<String>,
    all_availabilities: Vec<SpaceFileAvailability>,
}

#[test]
fn ui_sorting_fixture_matches_rust_and_hides_private_paths() {
    let ui_path = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../../fixtures/stage7/ui-sorting-cases.json");
    let bundle: UISortingCasesBundle =
        serde_json::from_str(&fs::read_to_string(ui_path).expect("read ui-sorting-cases.json"))
            .expect("decode ui-sorting-cases.json");

    let members_map: HashMap<String, SpaceDeviceMember> = bundle
        .members
        .iter()
        .map(|m| (m.device_id.clone(), m.clone()))
        .collect();

    let by_name = sort_and_filter_items(
        &bundle.items,
        &members_map,
        None,
        "",
        SharedSpaceSortOrder::Name,
        true,
    );
    let actual_name_ids: Vec<_> = by_name.iter().map(|i| i.item_id.clone()).collect();
    assert_eq!(actual_name_ids, bundle.expected_name_asc_ids);

    let by_size_desc = sort_and_filter_items(
        &bundle.items,
        &members_map,
        None,
        "",
        SharedSpaceSortOrder::Size,
        false,
    );
    let actual_size_ids: Vec<_> = by_size_desc.iter().map(|i| i.item_id.clone()).collect();
    assert_eq!(actual_size_ids, bundle.expected_size_desc_ids);
    assert_eq!(bundle.all_availabilities.len(), 8);

    // Search filters by duplicate display name without collapsing distinct device IDs
    let boris_hits = sort_and_filter_items(
        &bundle.items,
        &members_map,
        None,
        "Борис",
        SharedSpaceSortOrder::Name,
        true,
    );
    let unique_authors: std::collections::HashSet<_> =
        boris_hits.iter().map(|i| i.author_device_id.clone()).collect();
    assert_eq!(unique_authors.len(), 2);
}

#[derive(Debug, Deserialize)]
struct BoardCardCase {
    item_id: String,
    kind: SpaceItemKind,
    title: String,
    note_text: Option<String>,
    link_url: Option<String>,
    author_device_id: String,
    board_x: f64,
    board_y: f64,
    board_width: f64,
    board_height: f64,
    board_z_index: i64,
}

#[derive(Debug, Deserialize)]
struct BoardCasesBundle {
    space_id: String,
    board_cards: Vec<BoardCardCase>,
    expected_bounds: downdone_core::spaces::sync::SpaceBoardBounds,
    safe_links: Vec<String>,
    unsafe_links: Vec<String>,
    oversized_note_chars: usize,
}

#[test]
fn board_bounds_safe_links_and_stripped_thumbnails_match_stage7_6() {
    let fixture_path = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../../fixtures/stage7/board-and-web-cases.json");
    let bundle: BoardCasesBundle = serde_json::from_str(
        &fs::read_to_string(fixture_path).expect("read board-and-web-cases.json"),
    )
    .expect("decode board-and-web-cases.json");

    let items: Vec<SpaceItem> = bundle
        .board_cards
        .iter()
        .map(|c| SpaceItem {
            zone_id: None,
            item_id: c.item_id.clone(),
            space_id: bundle.space_id.clone(),
            kind: c.kind,
            author_device_id: c.author_device_id.clone(),
            parent_folder_id: None,
            title: c.title.clone(),
            note_text: c.note_text.clone(),
            link_url: c.link_url.clone(),
            file: None,
            board_position: Some(SpaceBoardPosition {
                x: c.board_x,
                y: c.board_y,
                width: c.board_width,
                height: c.board_height,
                z_index: c.board_z_index,
            }),
            revision: 1,
            created_at_ms: 1_700_000_000_000,
            updated_at_ms: 1_700_000_000_000,
            deleted: false,
        })
        .collect();

    let bounds = compute_board_bounds(&items).expect("board bounds");
    assert_eq!(bounds, bundle.expected_bounds);

    for safe in &bundle.safe_links {
        assert!(validate_link_url(safe, &SPACE_LIMITS).is_ok(), "safe link {safe}");
    }
    for bad in &bundle.unsafe_links {
        assert!(validate_link_url(bad, &SPACE_LIMITS).is_err(), "unsafe link {bad}");
    }
    let oversized_note = "я".repeat(bundle.oversized_note_chars);
    assert!(validate_note_text(&oversized_note, &SPACE_LIMITS).is_err());

    // Build a 900x600 JPEG and inject a synthetic APP1 Exif/GPS segment to verify stripping
    let dir = TempDir::new().expect("temp dir");
    let src_path = dir.path().join("with-exif-gps.jpg");
    let img = image::RgbImage::from_fn(900, 600, |x, y| {
        image::Rgb([(x % 251) as u8, (y % 251) as u8, ((x + y) % 251) as u8])
    });
    let mut raw_jpeg = Vec::new();
    let mut enc = image::codecs::jpeg::JpegEncoder::new_with_quality(&mut raw_jpeg, 90);
    enc.encode(&img, 900, 600, image::ExtendedColorType::Rgb8)
        .expect("encode src jpeg");
    let app1_payload = b"Exif\0\0FakeCameraMakerGPS55N37E";
    let seg_len = (app1_payload.len() + 2) as u16;
    let mut tainted = Vec::with_capacity(raw_jpeg.len() + app1_payload.len() + 4);
    tainted.extend_from_slice(&raw_jpeg[..2]);
    tainted.extend_from_slice(&[0xFF, 0xE1]);
    tainted.extend_from_slice(&seg_len.to_be_bytes());
    tainted.extend_from_slice(app1_payload);
    tainted.extend_from_slice(&raw_jpeg[2..]);
    fs::write(&src_path, tainted).expect("write tainted jpeg");

    let thumb = generate_stripped_thumbnail_from_path(
        &src_path,
        SPACE_LIMITS.max_thumbnail_side_px,
        SPACE_LIMITS.max_thumbnail_bytes,
    )
    .expect("generate stripped thumbnail");
    assert!(thumb.width.max(thumb.height) <= SPACE_LIMITS.max_thumbnail_side_px);
    assert!(thumb.jpeg_bytes.len() <= SPACE_LIMITS.max_thumbnail_bytes);
    assert!(!thumb.jpeg_bytes.windows(4).any(|w| w == b"Exif"));
    assert!(!thumb.jpeg_bytes.windows(3).any(|w| w == b"GPS"));
    assert!(image::load_from_memory(&thumb.jpeg_bytes).is_ok());
}

#[derive(Debug, Deserialize)]
struct LifecycleRoleRow {
    role: SpaceRole,
    status: MembershipStatus,
    is_own_item: bool,
    actions: HashMap<String, bool>,
}

#[derive(Debug, Deserialize)]
struct SaveSpaceScenarioCase {
    initial_mode: SpaceMode,
    initial_access_generation: u64,
    organizer_device_id: String,
    permanent_member_device_id: String,
    temporary_guest_device_id: String,
    pending_guest_device_id: String,
    expected_mode: SpaceMode,
    expected_expires_at_ms: Option<i64>,
    expected_access_generation: u64,
    expected_permanent_member_status: MembershipStatus,
    expected_temporary_guest_status: MembershipStatus,
    expected_pending_guest_status: MembershipStatus,
}

#[derive(Debug, Deserialize)]
struct CloseSpaceScenarioCase {
    space_id: String,
    reason: String,
    preserve_original_bytes_utf8: String,
}

#[derive(Debug, Deserialize)]
struct LifecycleCasesBundle {
    role_matrix: Vec<LifecycleRoleRow>,
    save_space_scenario: SaveSpaceScenarioCase,
    close_space_scenario: CloseSpaceScenarioCase,
}

#[test]
fn role_matrix_save_space_leave_and_close_for_all_match_stage7_7() {
    let fixture_path = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../../fixtures/stage7/lifecycle-cases.json");
    let bundle: LifecycleCasesBundle = serde_json::from_str(
        &fs::read_to_string(fixture_path).expect("read lifecycle-cases.json"),
    )
    .expect("decode lifecycle-cases.json");

    let dir = TempDir::new().expect("temp dir");
    let store = SharedSpaceStore::open(dir.path().join("store")).expect("open store");
    let access = SharedSpaceAccessController::new(&store);
    let org_id_rec = SpaceDeviceIdentity::load_or_create(&InMemorySpaceKeyStore::new(None))
        .expect("org identity");
    let now = 1_700_000_000_000i64;

    for (idx, row) in bundle.role_matrix.iter().enumerate() {
        let sp_id = format!("spc-rust-matrix-{idx}");
        let actor_id = format!("dev-actor-{idx}");
        let org_id = if row.role == SpaceRole::Organizer {
            actor_id.clone()
        } else {
            "dev-org-rust".to_string()
        };
        let target_author = if row.is_own_item {
            actor_id.as_str()
        } else {
            "dev-someone-else"
        };
        let mut members = vec![SpaceDeviceMember {
            device_id: actor_id.clone(),
            public_key_b64: org_id_rec.public_key_b64().to_string(),
            display_name: format!("Actor {idx}"),
            device_label: Some("Windows".into()),
            role: row.role,
            status: row.status,
            is_temporary_guest: false,
            joined_at_ms: now,
            last_seen_at_ms: now,
            access_generation: 1,
        }];
        if org_id != actor_id {
            members.push(SpaceDeviceMember {
                device_id: org_id.clone(),
                public_key_b64: org_id_rec.public_key_b64().to_string(),
                display_name: "Org".into(),
                device_label: Some("Windows".into()),
                role: SpaceRole::Organizer,
                status: MembershipStatus::Approved,
                is_temporary_guest: false,
                joined_at_ms: now,
                last_seen_at_ms: now,
                access_generation: 1,
            });
        }
        store
            .save_space_document(&SharedSpaceDocument {
                space: SharedSpace {
                    space_id: sp_id.clone(),
                    title: format!("Matrix {idx}"),
                    organizer_device_id: org_id,
                    mode: SpaceMode::Folder,
                    preferred_view: SpaceViewMode::List,
                    state: SpaceState::Active,
                    manual_approval: false,
                    created_at_ms: now,
                    expires_at_ms: None,
                    access_generation: 1,
                    catalog_revision: 1,
                    last_synced_at_ms: None,
                },
                members,
                items: Vec::new(),
                op_log: Vec::new(),
                invites: Vec::new(),
                canvas: None,
                compacted_through_sequence: None,
                remote_registration: None,
            })
            .expect("save matrix doc");

        let checks = [
            ("read_catalog", SharedSpaceAccessAction::ReadCatalog),
            ("download_file", SharedSpaceAccessAction::DownloadFile),
            ("add_own_item", SharedSpaceAccessAction::AddOwnItem),
            ("edit_own_item", SharedSpaceAccessAction::EditOwnItem),
            ("unpublish_own_item", SharedSpaceAccessAction::UnpublishOwnItem),
            (
                "unpublish_other_item",
                SharedSpaceAccessAction::UnpublishOtherItem,
            ),
            ("change_roles", SharedSpaceAccessAction::ChangeRoles),
            ("remove_member", SharedSpaceAccessAction::RemoveMember),
            ("save_space", SharedSpaceAccessAction::SaveSpace),
            ("close_space", SharedSpaceAccessAction::CloseSpace),
            (
                "replace_other_original",
                SharedSpaceAccessAction::ReplaceOtherOriginal,
            ),
        ];
        for (key, act) in checks {
            let expected = row.actions[key];
            let actual = access
                .can_perform(act, &actor_id, Some(target_author), &sp_id, now + 5)
                .expect("can_perform");
            assert_eq!(actual, expected, "row {idx} action {key}");
        }
    }

    // Save Space, change_member_role, leave_space, close_space_for_all
    let sc = &bundle.save_space_scenario;
    let board_id = "spc-save-rust-77";
    store
        .save_space_document(&SharedSpaceDocument {
            space: SharedSpace {
                space_id: board_id.into(),
                title: "Temp Board".into(),
                organizer_device_id: sc.organizer_device_id.clone(),
                mode: sc.initial_mode,
                preferred_view: SpaceViewMode::Board,
                state: SpaceState::Active,
                manual_approval: false,
                created_at_ms: now,
                expires_at_ms: Some(now + 86_400_000),
                access_generation: sc.initial_access_generation,
                catalog_revision: 1,
                last_synced_at_ms: None,
            },
            members: vec![
                SpaceDeviceMember {
                    device_id: sc.organizer_device_id.clone(),
                    public_key_b64: org_id_rec.public_key_b64().to_string(),
                    display_name: "Org".into(),
                    device_label: None,
                    role: SpaceRole::Organizer,
                    status: MembershipStatus::Approved,
                    is_temporary_guest: false,
                    joined_at_ms: now,
                    last_seen_at_ms: now,
                    access_generation: 1,
                },
                SpaceDeviceMember {
                    device_id: sc.permanent_member_device_id.clone(),
                    public_key_b64: org_id_rec.public_key_b64().to_string(),
                    display_name: "Permanent Peer".into(),
                    device_label: None,
                    role: SpaceRole::Viewer,
                    status: MembershipStatus::Approved,
                    is_temporary_guest: false,
                    joined_at_ms: now,
                    last_seen_at_ms: now,
                    access_generation: 1,
                },
                SpaceDeviceMember {
                    device_id: sc.temporary_guest_device_id.clone(),
                    public_key_b64: org_id_rec.public_key_b64().to_string(),
                    display_name: "Temp Guest".into(),
                    device_label: None,
                    role: SpaceRole::Viewer,
                    status: MembershipStatus::Approved,
                    is_temporary_guest: true,
                    joined_at_ms: now,
                    last_seen_at_ms: now,
                    access_generation: 1,
                },
                SpaceDeviceMember {
                    device_id: sc.pending_guest_device_id.clone(),
                    public_key_b64: org_id_rec.public_key_b64().to_string(),
                    display_name: "Pending Guest".into(),
                    device_label: None,
                    role: SpaceRole::Viewer,
                    status: MembershipStatus::Pending,
                    is_temporary_guest: true,
                    joined_at_ms: now,
                    last_seen_at_ms: now,
                    access_generation: 1,
                },
            ],
            items: Vec::new(),
            op_log: Vec::new(),
            invites: vec![SpaceInviteRecord {
                invite_id: "inv-rust-77".into(),
                space_id: board_id.into(),
                default_role: SpaceRole::Viewer,
                created_at_ms: now,
                expires_at_ms: Some(now + 86_400_000),
                revoked: false,
            }],
            canvas: None,
            compacted_through_sequence: None,
            remote_registration: None,
        })
        .expect("save board doc");

    let promoted = access
        .change_member_role(
            board_id,
            &sc.organizer_device_id,
            &sc.permanent_member_device_id,
            SpaceRole::Member,
            now + 10,
        )
        .expect("change role");
    assert_eq!(promoted.role, SpaceRole::Member);

    let saved = access
        .save_space(board_id, &sc.organizer_device_id, &[], now + 20)
        .expect("save_space");
    assert_eq!(saved.space.mode, sc.expected_mode);
    assert_eq!(saved.space.expires_at_ms, sc.expected_expires_at_ms);
    assert_eq!(saved.space.access_generation, sc.expected_access_generation);
    assert!(saved.invites.iter().all(|i| i.revoked));
    assert_eq!(
        saved
            .members
            .iter()
            .find(|m| m.device_id == sc.permanent_member_device_id)
            .unwrap()
            .status,
        sc.expected_permanent_member_status
    );
    assert_eq!(
        saved
            .members
            .iter()
            .find(|m| m.device_id == sc.temporary_guest_device_id)
            .unwrap()
            .status,
        sc.expected_temporary_guest_status
    );
    assert_eq!(
        saved
            .members
            .iter()
            .find(|m| m.device_id == sc.pending_guest_device_id)
            .unwrap()
            .status,
        sc.expected_pending_guest_status
    );

    access
        .leave_space(board_id, &sc.permanent_member_device_id, now + 30)
        .expect("leave_space");
    let left_doc = store.load_space_document(board_id).unwrap().unwrap();
    assert_eq!(
        left_doc
            .members
            .iter()
            .find(|m| m.device_id == sc.permanent_member_device_id)
            .unwrap()
            .status,
        MembershipStatus::Left
    );

    let orig_file = dir.path().join("user-original-stem.wav");
    fs::write(
        &orig_file,
        bundle.close_space_scenario.preserve_original_bytes_utf8.as_bytes(),
    )
    .expect("write original");
    let tomb = access
        .close_space_for_all(
            board_id,
            &sc.organizer_device_id,
            Some(bundle.close_space_scenario.reason.clone()),
            now + 40,
        )
        .expect("close_space_for_all");
    assert_eq!(tomb.space_id, board_id);
    assert!(store.is_closed_space(board_id).unwrap());
    assert!(store.load_space_document(board_id).unwrap().is_none());
    assert_eq!(
        fs::read_to_string(&orig_file).unwrap(),
        bundle.close_space_scenario.preserve_original_bytes_utf8
    );
}

fn canvas_fixture() -> SharedSpaceDocument {
    serde_json::from_str(include_str!("../../../../fixtures/stage7/canvas-v1.json")).unwrap()
}

#[test]
fn canvas_migration_preserves_closed_space_history_hierarchy_and_positions() {
    let bundle = load_golden_fixture();
    let mut legacy = SharedSpaceDocument {
        space: bundle.space_board,
        members: bundle.members,
        items: bundle.items,
        op_log: bundle.operations,
        invites: vec![],
        compacted_through_sequence: Some(7),
        canvas: None,
        remote_registration: None,
    };
    legacy.space.state = SpaceState::Closed;
    legacy.items[1].board_position = None;
    let raw = serde_json::to_value(&legacy).unwrap();
    assert!(raw.get("canvas").is_none());
    assert!(raw["items"][1].get("zone_id").is_none());
    let upgraded = legacy.clone().migrated_to_canvas().unwrap();
    assert_eq!(upgraded, upgraded.clone().migrated_to_canvas().unwrap());
    assert_eq!(upgraded.canvas.as_ref().unwrap().zones.len(), 0);
    legacy.canvas = upgraded.canvas.clone();
    legacy.items[1].board_position = Some(SpaceBoardPosition {
        x: 300.0,
        y: 40.0,
        width: 240.0,
        height: 160.0,
        z_index: 2,
    });
    assert_eq!(upgraded, legacy);
}

#[test]
fn canvas_zone_roundtrip_rejects_malformed_writes_and_future_versions() {
    let dir = TempDir::new().unwrap();
    let store = SharedSpaceStore::open(dir.path()).unwrap();
    let doc = canvas_fixture();
    let id = &doc.space.space_id;
    let world = doc.world_position(&doc.items[0]).unwrap();
    assert_eq!((world.x, world.y), (-100.0, 160.0));
    store.save_space_document(&doc).unwrap();
    let path = dir.path().join("spaces").join(format!("{id}.json"));
    let original = fs::read(&path).unwrap();
    let mutations: &[fn(&mut SharedSpaceDocument)] = &[
        |d| d.canvas = None,
        |d| d.items[0].zone_id = Some("missing".into()),
        |d| d.items[0].board_position = None,
        |d| d.items[0].board_position.as_mut().unwrap().width = 0.0,
        |d| d.canvas.as_mut().unwrap().zones[0].board_position.x = f64::NAN,
        |d| d.canvas.as_mut().unwrap().zones[0].revision = 0,
        |d| d.canvas.as_mut().unwrap().zones[0].title = " ".into(),
        |d| {
            let zones = &mut d.canvas.as_mut().unwrap().zones;
            zones.push(zones[0].clone());
        },
        |d| {
            d.items[0].board_position.as_mut().unwrap().x = f64::MAX;
            d.canvas.as_mut().unwrap().zones[0].board_position.x = f64::MAX;
        },
    ];
    for mutate in mutations {
        let mut invalid = doc.clone();
        mutate(&mut invalid);
        assert!(matches!(
            store.save_space_document(&invalid),
            Err(SharedSpaceStoreError::InvalidCanvas(_))
        ));
    }
    assert_eq!(fs::read(&path).unwrap(), original);
    assert_eq!(store.load_space_document(id).unwrap().unwrap(), doc);
    let mut future = doc.clone();
    future.canvas.as_mut().unwrap().schema_version = 2;
    let bytes = serde_json::to_vec(&future).unwrap();
    fs::write(&path, &bytes).unwrap();
    assert!(matches!(
        store.load_space_document(id),
        Err(SharedSpaceStoreError::UnsupportedCanvasVersion(2))
    ));
    assert!(store.list_space_documents().unwrap().is_empty());
    assert_eq!(fs::read(&path).unwrap(), bytes);
}

#[test]
fn pause_preserves_trusted_members_and_canvas_across_restart_without_reusing_invites() {
    let root = TempDir::new().unwrap();
    let doc = canvas_fixture();
    assert!(!doc.space.manual_approval);
    let id = &doc.space.space_id;
    let org = &doc.space.organizer_device_id;
    let now = doc.space.created_at_ms + 1_000;
    let trusted = &doc.members[1].device_id;
    let pending = &doc.members[3].device_id;
    let guest = SpaceDeviceIdentity::generate().unwrap();

    let paused = {
        let store = SharedSpaceStore::open(root.path()).unwrap();
        store.save_space_document(&doc).unwrap();
        let ctrl = SharedSpaceAccessController::new(&store);
        let link = ctrl.rotate_invite(id, org, None, now).unwrap();
        ctrl.submit_join_request(
            id, &link.invite_id, Some(&link.invite_secret_hash_hex()), &guest.device_id,
            &guest.public_key_b64(), "Web", None, true, now,
        ).unwrap();
        ctrl.admit_pending_member(id, org, &guest.device_id, SpaceRole::Member, now).unwrap();
        assert_eq!(ctrl.set_manual_approval(id, trusted, true, now).unwrap_err(),
                   SharedSpaceAccessError::UnauthorizedRole);
        ctrl.set_manual_approval(id, org, true, now).unwrap();
        assert_eq!(ctrl.pause_space(id, trusted, now).unwrap_err(),
                   SharedSpaceAccessError::UnauthorizedRole);
        let paused = ctrl.pause_space(id, org, now).unwrap();
        assert_eq!(ctrl.pause_space(id, org, now).unwrap(), paused);
        assert_eq!(paused.space.state, SpaceState::Paused);
        assert_eq!(serde_json::to_value(&paused.space).unwrap()["state"], "paused");
        assert_eq!(paused.space.access_generation, doc.space.access_generation + 1);
        assert_eq!(paused.space.expires_at_ms, doc.space.expires_at_ms);
        assert!(paused.invites.iter().all(|i| i.revoked));
        assert_eq!(paused.canvas, doc.canvas);
        assert_eq!(paused.items, doc.items);
        assert!(!store.is_closed_space(id).unwrap());
        assert_eq!(ctrl.authorized_snapshot(id, trusted, 0, now).unwrap_err(),
                   SharedSpaceAccessError::SpacePaused);
        assert_eq!(ctrl.rotate_invite(id, org, None, now).unwrap_err(),
                   SharedSpaceAccessError::SpacePaused);
        paused
    };

    let store = SharedSpaceStore::open(root.path()).unwrap();
    let ctrl = SharedSpaceAccessController::new(&store);
    assert_eq!(ctrl.evaluate_expiration(id, now).unwrap(), SpaceState::Paused);
    assert_eq!(ctrl.reopen_space(id, trusted, now).unwrap_err(),
               SharedSpaceAccessError::UnauthorizedRole);
    let reopened = ctrl.reopen_space(id, org, now).unwrap();
    assert_eq!(reopened.space.space_id, *id);
    assert_eq!(reopened.space.state, SpaceState::Active);
    assert!(reopened.space.manual_approval);
    assert_eq!(reopened.space.access_generation, paused.space.access_generation);
    assert_eq!(reopened.members, paused.members);
    assert_eq!(reopened.invites, paused.invites);
    ctrl.authorized_snapshot(id, trusted, 0, now).unwrap();
    for device in [pending, &guest.device_id] {
        assert_eq!(ctrl.authorized_snapshot(id, device, 0, now).unwrap_err(),
                   SharedSpaceAccessError::NotAdmitted);
    }
}

#[test]
fn paused_board_expires_on_schedule_unless_saved_and_delete_cannot_be_reopened() {
    let dir = TempDir::new().unwrap();
    let store = SharedSpaceStore::open(dir.path()).unwrap();
    let ctrl = SharedSpaceAccessController::new(&store);
    let org = SpaceDeviceIdentity::generate().unwrap();
    let now = 1_765_700_000_000;
    let expiry = now + 86_400_000;
    let make_board = || {
        let created = ctrl.create_space("Session", SpaceMode::Board, &org, "Host",
                                        None, None, None, now).unwrap();
        assert_eq!(created.document.space.expires_at_ms, Some(expiry));
        let id = created.document.space.space_id;
        ctrl.pause_space(&id, &org.device_id, now + 1).unwrap();
        id
    };
    let expired = make_board();
    assert_eq!(ctrl.reopen_space(&expired, &org.device_id, expiry).unwrap_err(),
               SharedSpaceAccessError::SpaceExpired);
    assert_eq!(ctrl.evaluate_expiration(&expired, expiry).unwrap(), SpaceState::Expired);
    assert_eq!(ctrl.save_space(&expired, &org.device_id, &[], expiry).unwrap_err(),
               SharedSpaceAccessError::SpaceExpired);

    let saved = make_board();
    let permanent = ctrl.save_space(&saved, &org.device_id, &[], expiry - 1).unwrap();
    assert_eq!(permanent.space.mode, SpaceMode::Folder);
    assert_eq!(permanent.space.expires_at_ms, None);
    assert_eq!(permanent.space.state, SpaceState::Paused);
    assert_eq!(ctrl.save_space(&saved, &org.device_id, &[], expiry).unwrap(), permanent);
    ctrl.reopen_space(&saved, &org.device_id, expiry).unwrap();
    ctrl.rotate_invite(&saved, &org.device_id, None, expiry).unwrap();
    let saved_again = ctrl.save_space(&saved, &org.device_id, &[], expiry).unwrap();
    assert!(!saved_again.invites.last().unwrap().revoked);
    ctrl.pause_space(&saved, &org.device_id, expiry).unwrap();
    ctrl.close_space_for_all(&saved, &org.device_id, None, expiry).unwrap();
    assert!(store.is_closed_space(&saved).unwrap());
    assert!(store.load_space_document(&saved).unwrap().is_none());
    assert_eq!(ctrl.reopen_space(&saved, &org.device_id, expiry).unwrap_err(),
               SharedSpaceAccessError::SpaceClosed);
}
