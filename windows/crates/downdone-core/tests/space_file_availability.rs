use downdone_core::spaces::availability::{
    inspect_binding_with_source, SpaceFileAvailabilityReason, SpaceFileAvailabilityTracker,
    SpaceFileCatalogIndex, SpaceFileIdentity, SpaceFileReadStream, SpaceFileSourceError,
    SpaceFileStat, SpaceFileVerificationReport, SpaceFileVerificationState, SpaceLocalFileSource,
    SpaceOwnerOriginalCheckOutcome, SpaceVerificationApplyOutcome,
};
use downdone_core::spaces::crypto::{InMemorySpaceKeyStore, SpaceDeviceIdentity};
use downdone_core::spaces::models::{
    MembershipStatus, SharedSpace, SpaceDeviceMember, SpaceFileAvailability, SpaceFileMetadata,
    SpaceItem, SpaceItemKind, SpaceLocalFileBinding, SpaceMode, SpaceRole, SpaceState,
    SpaceViewMode,
};
use downdone_core::spaces::store::{SharedSpaceDocument, SharedSpaceStore};
use downdone_core::spaces::sync::SharedSpaceSyncEngine;
use downdone_core::spaces::transfer::{
    SharedSpaceBindingHealth, SharedSpaceTransferEngine, SharedSpaceTransferError,
};
use downdone_core::spaces::SharedSpaceAccessController;
use serde::Deserialize;
use sha2::{Digest, Sha256};
use std::fs;
use std::path::PathBuf;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Instant, SystemTime, UNIX_EPOCH};
use tempfile::TempDir;

#[derive(Deserialize)]
struct FixtureFile {
    version: u32,
    now_ms: i64,
    base_space: SharedSpace,
    base_members: Vec<SpaceDeviceMember>,
    base_file_item: SpaceItem,
    static_vectors: Vec<StaticVector>,
    session_scenarios: Vec<SessionScenario>,
}

#[derive(Deserialize)]
struct SpaceOverride {
    state: Option<SpaceState>,
    expires_at_ms: Option<i64>,
}

#[derive(Deserialize)]
struct MemberOverride {
    device_id: String,
    status: Option<MembershipStatus>,
    role: Option<SpaceRole>,
    access_generation: Option<u64>,
}

#[derive(Deserialize)]
struct ExpectedResolution {
    effective_availability: Option<SpaceFileAvailability>,
    verification_state: SpaceFileVerificationState,
    failed_health: Option<SharedSpaceBindingHealth>,
    reason: SpaceFileAvailabilityReason,
    can_request_download: bool,
}

#[derive(Deserialize)]
struct StaticVector {
    id: String,
    space_closed: bool,
    space_override: Option<SpaceOverride>,
    member_overrides: Option<Vec<MemberOverride>>,
    item_override: Option<serde_json::Value>,
    requester_device_id: String,
    organizer_online: bool,
    owner_session: Option<downdone_core::spaces::availability::SpaceOwnerConnectionSession>,
    verification_report: Option<SpaceFileVerificationReport>,
    expected: ExpectedResolution,
}

#[derive(Deserialize)]
struct ScenarioItem {
    item_id: String,
    kind: SpaceItemKind,
    owner_device_id: String,
    content_version: Option<String>,
}

#[derive(Deserialize)]
struct ScenarioStep {
    op: String,
    online: Option<bool>,
    owner_device_id: Option<String>,
    device_id: Option<String>,
    connection_id: Option<String>,
    access_generation: Option<u64>,
    expected_ok: Option<bool>,
    sender_device_id: Option<String>,
    item_id: Option<String>,
    content_version: Option<String>,
    check_sequence: Option<u64>,
    health: Option<SharedSpaceBindingHealth>,
    binding_fingerprint: Option<String>,
    expected_binding_id: Option<String>,
    expected_outcome: Option<String>,
    requester_device_id: Option<String>,
    expected_availability: Option<SpaceFileAvailability>,
    expected_state: Option<SpaceFileVerificationState>,
    expected_reason: Option<SpaceFileAvailabilityReason>,
    expected_can_download: Option<bool>,
}

#[derive(Deserialize)]
struct SessionScenario {
    id: String,
    access_generation: u64,
    items: Vec<ScenarioItem>,
    steps: Vec<ScenarioStep>,
}

fn fixture_path() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../../fixtures/stage7/space-file-availability-vectors.json")
}

fn make_item(
    base: &SpaceItem,
    id: &str,
    kind: SpaceItemKind,
    owner_id: &str,
    content_version: Option<&str>,
) -> SpaceItem {
    let file = if kind == SpaceItemKind::File {
        let mut fm = base.file.clone().unwrap();
        fm.source_device_id = owner_id.to_string();
        fm.display_name = format!("{id}.bin");
        fm.relative_path = format!("{id}.bin");
        fm.content_version = content_version.unwrap_or("v1").to_string();
        fm.availability = SpaceFileAvailability::Available;
        fm.sha256_hex = None;
        Some(fm)
    } else {
        None
    };
    SpaceItem {
        item_id: id.to_string(),
        space_id: base.space_id.clone(),
        kind,
        author_device_id: owner_id.to_string(),
        parent_folder_id: None,
        zone_id: None,
        title: id.to_string(),
        note_text: (kind == SpaceItemKind::Note).then(|| "note text".to_string()),
        link_url: (kind == SpaceItemKind::Link).then(|| "https://example.com".to_string()),
        file,
        board_position: None,
        revision: 1,
        created_at_ms: base.created_at_ms,
        updated_at_ms: base.updated_at_ms,
        deleted: false,
    }
}

fn sha256_hex(bytes: &[u8]) -> String {
    let digest = Sha256::digest(bytes);
    let mut out = String::with_capacity(64);
    for b in digest {
        out.push_str(&format!("{b:02x}"));
    }
    out
}

fn rejection_str(r: downdone_core::spaces::availability::SpaceVerificationRejectionReason) -> String {
    serde_json::to_value(r)
        .unwrap()
        .as_str()
        .unwrap()
        .to_string()
}

struct ControlledStream {
    data: Vec<u8>,
    offset: usize,
    handle_stats: Vec<SpaceFileStat>,
    handle_idx: usize,
    fail_on_read: Option<SpaceFileSourceError>,
    max_chunk: Arc<AtomicUsize>,
}

impl SpaceFileReadStream for ControlledStream {
    fn stat_handle(&self) -> Result<SpaceFileStat, SpaceFileSourceError> {
        let _ = self.handle_idx;
        let idx = self.handle_idx.min(self.handle_stats.len() - 1);
        Ok(self.handle_stats[idx])
    }

    fn read_chunk(&mut self, max_bytes: usize) -> Result<Vec<u8>, SpaceFileSourceError> {
        self.max_chunk.fetch_max(max_bytes, Ordering::SeqCst);
        if let Some(err) = self.fail_on_read.clone() {
            return Err(err);
        }
        if self.offset >= self.data.len() {
            return Ok(Vec::new());
        }
        let end = (self.offset + max_bytes).min(self.data.len());
        let slice = self.data[self.offset..end].to_vec();
        self.offset = end;
        Ok(slice)
    }
}

struct ControlledSource {
    data: Vec<u8>,
    path_stats: Vec<SpaceFileStat>,
    path_idx: Mutex<usize>,
    handle_stats: Vec<SpaceFileStat>,
    fail_on_read: Option<SpaceFileSourceError>,
    total_calls: AtomicUsize,
    max_chunk: Arc<AtomicUsize>,
}

impl ControlledSource {
    fn new(
        data: Vec<u8>,
        path_stats: Vec<SpaceFileStat>,
        handle_stats: Option<Vec<SpaceFileStat>>,
        fail_on_read: Option<SpaceFileSourceError>,
    ) -> Self {
        let hs = handle_stats.unwrap_or_else(|| path_stats.clone());
        Self {
            data,
            path_stats,
            path_idx: Mutex::new(0),
            handle_stats: hs,
            fail_on_read,
            total_calls: AtomicUsize::new(0),
            max_chunk: Arc::new(AtomicUsize::new(0)),
        }
    }
}

impl SpaceLocalFileSource for ControlledSource {
    fn volume_mount_exists(&self, _local_path: &str) -> bool {
        self.total_calls.fetch_add(1, Ordering::SeqCst);
        true
    }

    fn stat(&self, _path: &str) -> Result<SpaceFileStat, SpaceFileSourceError> {
        self.total_calls.fetch_add(1, Ordering::SeqCst);
        let mut idx = self.path_idx.lock().unwrap();
        let cur = (*idx).min(self.path_stats.len() - 1);
        *idx += 1;
        Ok(self.path_stats[cur])
    }

    fn open_for_reading(
        &self,
        _path: &str,
    ) -> Result<Box<dyn SpaceFileReadStream>, SpaceFileSourceError> {
        self.total_calls.fetch_add(1, Ordering::SeqCst);
        Ok(Box::new(ControlledStream {
            data: self.data.clone(),
            offset: 0,
            handle_stats: self.handle_stats.clone(),
            handle_idx: 0,
            fail_on_read: self.fail_on_read.clone(),
            max_chunk: self.max_chunk.clone(),
        }))
    }
}

fn disk_stat(path: &std::path::Path) -> (u64, i64, SystemTime) {
    let meta = fs::metadata(path).unwrap();
    let mod_time = meta.modified().unwrap();
    let mod_ms = mod_time
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_millis() as i64;
    (meta.len(), mod_ms, mod_time)
}

#[test]
fn shared_fixture_static_and_session_vectors_pass() {
    let raw = fs::read_to_string(fixture_path()).expect("read shared fixture");
    let fixture: FixtureFile = serde_json::from_str(&raw).expect("parse fixture");
    assert_eq!(fixture.version, 1);

    for vec in fixture.static_vectors {
        let mut space = fixture.base_space.clone();
        if let Some(ov) = vec.space_override {
            if let Some(s) = ov.state {
                space.state = s;
            }
            if let Some(e) = ov.expires_at_ms {
                space.expires_at_ms = Some(e);
            }
        }
        let mut members = fixture.base_members.clone();
        if let Some(movs) = vec.member_overrides {
            for mov in movs {
                if let Some(m) = members.iter_mut().find(|m| m.device_id == mov.device_id) {
                    if let Some(s) = mov.status {
                        m.status = s;
                    }
                    if let Some(r) = mov.role {
                        m.role = r;
                    }
                    if let Some(g) = mov.access_generation {
                        m.access_generation = g;
                    }
                }
            }
        }
        let mut item = fixture.base_file_item.clone();
        if let Some(iov) = vec.item_override {
            let obj = iov.as_object().unwrap();
            if let Some(v) = obj.get("item_id").and_then(|v| v.as_str()) {
                item.item_id = v.to_string();
            }
            if let Some(v) = obj.get("space_id").and_then(|v| v.as_str()) {
                item.space_id = v.to_string();
            }
            if let Some(v) = obj.get("kind") {
                item.kind = serde_json::from_value(v.clone()).unwrap();
            }
            if let Some(v) = obj.get("author_device_id").and_then(|v| v.as_str()) {
                item.author_device_id = v.to_string();
            }
            if let Some(v) = obj.get("note_text").and_then(|v| v.as_str()) {
                item.note_text = Some(v.to_string());
            }
            if let Some(v) = obj.get("link_url").and_then(|v| v.as_str()) {
                item.link_url = Some(v.to_string());
            }
            if let Some(v) = obj.get("deleted").and_then(|v| v.as_bool()) {
                item.deleted = v;
            }
            if obj.get("file").is_some_and(|v| v.is_null()) {
                item.file = None;
            } else if let Some(fm) = item.file.as_mut() {
                if let Some(v) = obj.get("file_availability") {
                    fm.availability = serde_json::from_value(v.clone()).unwrap();
                }
                if let Some(v) = obj.get("file_source_device_id").and_then(|v| v.as_str()) {
                    fm.source_device_id = v.to_string();
                }
                if let Some(v) = obj.get("file_content_version").and_then(|v| v.as_str()) {
                    fm.content_version = v.to_string();
                }
            }
        }
        let doc = SharedSpaceDocument {
            space,
            members,
            items: vec![item.clone()],
            canvas: None,
            op_log: Vec::new(),
            invites: Vec::new(),
            compacted_through_sequence: None,
            remote_registration: None,
        };
        let index = SpaceFileCatalogIndex::from_document(&doc, vec.space_closed);
        let tracker = SpaceFileAvailabilityTracker::new(vec.organizer_online);
        if let Some(sess) = vec.owner_session {
            tracker.mark_owner_connected(
                &sess.owner_device_id,
                &sess.connection_id,
                sess.access_generation,
                sess.connected_at_ms,
            );
        }
        if let Some(rep) = vec.verification_report {
            let sender = rep.owner_device_id.clone();
            tracker.record_verification_result(rep, &sender, &index, None, fixture.now_ms);
        }
        let actual = tracker.evaluate(
            &item.item_id,
            &index,
            &vec.requester_device_id,
            Some(vec.organizer_online),
            None,
            fixture.now_ms,
        );
        if actual.can_request_download {
            let mut removed = doc;
            removed.items.clear();
            assert!(!tracker.evaluate_in_document(
                &item, &removed, &vec.requester_device_id, false, None, None, fixture.now_ms,
            ).can_request_download);
            tracker.invalidate_binding("unrelated-owner", &item.item_id);
            assert!(tracker.evaluate(
                &item.item_id, &index, &vec.requester_device_id, None, None, fixture.now_ms,
            ).can_request_download);
            tracker.set_organizer_online(false);
            assert!(!tracker.evaluate(
                &item.item_id, &index, &vec.requester_device_id, Some(true), None, fixture.now_ms,
            ).can_request_download);
        }
        assert_eq!(
            actual.effective_availability, vec.expected.effective_availability,
            "vector {}: effective_availability",
            vec.id
        );
        assert_eq!(
            actual.verification_state, vec.expected.verification_state,
            "vector {}: verification_state",
            vec.id
        );
        assert_eq!(
            actual.failed_health, vec.expected.failed_health,
            "vector {}: failed_health",
            vec.id
        );
        assert_eq!(actual.reason, vec.expected.reason, "vector {}: reason", vec.id);
        assert_eq!(
            actual.can_request_download, vec.expected.can_request_download,
            "vector {}: can_request_download",
            vec.id
        );
    }

    for sc in fixture.session_scenarios {
        let mut space = fixture.base_space.clone();
        space.access_generation = sc.access_generation;
        let mut members = fixture.base_members.clone();
        for m in &mut members {
            m.access_generation = sc.access_generation;
        }
        let mut items: Vec<SpaceItem> = sc
            .items
            .iter()
            .map(|it| {
                make_item(
                    &fixture.base_file_item,
                    &it.item_id,
                    it.kind,
                    &it.owner_device_id,
                    it.content_version.as_deref(),
                )
            })
            .collect();
        let tracker = SpaceFileAvailabilityTracker::new(false);

        for (step_idx, step) in sc.steps.iter().enumerate() {
            let doc = SharedSpaceDocument {
                space: space.clone(),
                members: members.clone(),
                items: items.clone(),
                canvas: None,
                op_log: Vec::new(),
                invites: Vec::new(),
                compacted_through_sequence: None,
                remote_registration: None,
            };
            let index = SpaceFileCatalogIndex::from_document(&doc, false);
            match step.op.as_str() {
                "set_organizer_online" => {
                    tracker.set_organizer_online(step.online.unwrap());
                }
                "connect" => {
                    let ok = tracker.mark_owner_connected(
                        step.owner_device_id.as_deref().unwrap(),
                        step.connection_id.as_deref().unwrap(),
                        step.access_generation.unwrap(),
                        fixture.now_ms,
                    );
                    assert_eq!(Some(ok), step.expected_ok, "scenario {} step {step_idx}", sc.id);
                }
                "disconnect" => {
                    let ok = tracker.mark_owner_disconnected(
                        step.owner_device_id.as_deref().unwrap(),
                        step.connection_id.as_deref(),
                    );
                    assert_eq!(Some(ok), step.expected_ok, "scenario {} step {step_idx}", sc.id);
                }
                "report" => {
                    let rep = SpaceFileVerificationReport {
                        space_id: space.space_id.clone(),
                        item_id: step.item_id.clone().unwrap(),
                        owner_device_id: step.owner_device_id.clone().unwrap(),
                        content_version: step.content_version.clone().unwrap(),
                        connection_id: step.connection_id.clone().unwrap(),
                        access_generation: step.access_generation.unwrap(),
                        check_sequence: step.check_sequence.unwrap(),
                        health: step.health.unwrap(),
                        checked_at_ms: fixture.now_ms,
                        binding_fingerprint: step.binding_fingerprint.clone(),
                    };
                    let outcome = tracker.record_verification_result(
                        rep,
                        step.sender_device_id.as_deref().unwrap(),
                        &index,
                        step.expected_binding_id.as_deref(),
                        fixture.now_ms,
                    );
                    let got = match outcome {
                        SpaceVerificationApplyOutcome::Accepted(_) => "accepted".to_string(),
                        SpaceVerificationApplyOutcome::Rejected(r) => rejection_str(r),
                    };
                    assert_eq!(
                        Some(got.as_str()),
                        step.expected_outcome.as_deref(),
                        "scenario {} step {step_idx}",
                        sc.id
                    );
                }
                "evaluate" => {
                    let res = tracker.evaluate(
                        step.item_id.as_deref().unwrap(),
                        &index,
                        step.requester_device_id.as_deref().unwrap(),
                        None,
                        step.expected_binding_id.as_deref(),
                        fixture.now_ms,
                    );
                    assert_eq!(
                        res.effective_availability, step.expected_availability,
                        "scenario {} step {step_idx}",
                        sc.id
                    );
                    assert_eq!(
                        Some(res.verification_state),
                        step.expected_state,
                        "scenario {} step {step_idx}",
                        sc.id
                    );
                    assert_eq!(
                        Some(res.reason),
                        step.expected_reason,
                        "scenario {} step {step_idx}",
                        sc.id
                    );
                    assert_eq!(
                        Some(res.can_request_download),
                        step.expected_can_download,
                        "scenario {} step {step_idx}",
                        sc.id
                    );
                }
                "bump_item_version" => {
                    if let Some(item) = items
                        .iter_mut()
                        .find(|i| i.item_id == step.item_id.as_deref().unwrap())
                    {
                        item.file.as_mut().unwrap().content_version =
                            step.content_version.clone().unwrap();
                    }
                }
                "bump_access_generation" => {
                    space.access_generation = step.access_generation.unwrap();
                    for m in &mut members {
                        if m.status == MembershipStatus::Approved {
                            m.access_generation = space.access_generation;
                        }
                    }
                }
                "revoke_member" => {
                    if let Some(m) = members
                        .iter_mut()
                        .find(|m| m.device_id == step.device_id.as_deref().unwrap())
                    {
                        m.status = MembershipStatus::Revoked;
                    }
                }
                other => panic!("unknown step op {other}"),
            }
        }
    }
}

#[tokio::test]
async fn disk_engine_regression_streaming_and_async_checks() {
    let tmp = TempDir::new().unwrap();
    let store_dir = tmp.path().join("store");
    let src_dir = tmp.path().join("src");
    let dst_dir = tmp.path().join("dst");
    fs::create_dir_all(&src_dir).unwrap();
    fs::create_dir_all(&dst_dir).unwrap();

    let store = SharedSpaceStore::open(&store_dir).unwrap();
    let access = SharedSpaceAccessController::new(&store);
    let sync = SharedSpaceSyncEngine::new(&store, &access);
    let transfer = SharedSpaceTransferEngine::new(&store);

    let org_ks = InMemorySpaceKeyStore::new(None);
    let owner_ks = InMemorySpaceKeyStore::new(None);
    let viewer_ks = InMemorySpaceKeyStore::new(None);
    let org = SpaceDeviceIdentity::load_or_create(&org_ks).unwrap();
    let owner = SpaceDeviceIdentity::load_or_create(&owner_ks).unwrap();
    let viewer = SpaceDeviceIdentity::load_or_create(&viewer_ks).unwrap();

    let now_ms = 1_700_000_000_000i64;
    let created = access
        .create_space("S41 Rust", SpaceMode::Folder, &org, "Org", None, None, None, now_ms)
        .unwrap();
    let space_id = created.document.space.space_id.clone();
    let inv = created.invite_link;
    let inv_hash = inv.invite_secret_hash_hex();
    access
        .submit_join_request(
            &space_id,
            &inv.invite_id,
            Some(&inv_hash),
            &owner.device_id,
            &owner.public_key_b64(),
            "Owner",
            None,
            false,
            now_ms + 1,
        )
        .unwrap();
    access
        .admit_pending_member(&space_id, &org.device_id, &owner.device_id, SpaceRole::Member, now_ms + 2)
        .unwrap();
    access
        .submit_join_request(
            &space_id,
            &inv.invite_id,
            Some(&inv_hash),
            &viewer.device_id,
            &viewer.public_key_b64(),
            "Viewer",
            None,
            false,
            now_ms + 3,
        )
        .unwrap();
    access
        .admit_pending_member(&space_id, &org.device_id, &viewer.device_id, SpaceRole::Viewer, now_ms + 4)
        .unwrap();

    let file_path = src_dir.join("alpha.bin");
    let orig_bytes: Vec<u8> = (0..8192).map(|i| ((i * 13 + 7) & 0xff) as u8).collect();
    fs::write(&file_path, &orig_bytes).unwrap();
    let orig_sha = sha256_hex(&orig_bytes);

    let (pub_report, ops) = sync
        .prepare_local_publish(&space_id, &owner, &[file_path.as_path()], None, now_ms + 10)
        .unwrap();
    for op in &ops {
        sync.apply_signed_operation(&space_id, op, now_ms + 11)
            .unwrap();
    }
    let binding = transfer
        .cache_binding_sha256(&space_id, &pub_report.created_bindings[0].item_id)
        .unwrap();

    let doc_path = store_dir.join("spaces").join(format!("{space_id}.json"));
    let doc_bytes_before = fs::read(&doc_path).unwrap();
    let doc = store.load_space_document(&space_id).unwrap().unwrap();
    let file_item = doc
        .items
        .iter()
        .find(|i| i.item_id == binding.item_id)
        .unwrap()
        .clone();
    let index = SpaceFileCatalogIndex::from_document(&doc, false);

    let tracker = SpaceFileAvailabilityTracker::new(true);
    assert!(tracker.mark_owner_connected(
        &owner.device_id,
        "conn-1",
        doc.space.access_generation,
        now_ms + 20
    ));

    // Pending blocks download & grant
    let prep = transfer
        .prepare_download(
            &space_id,
            &file_item.item_id,
            &viewer.device_id,
            &tracker,
            None,
            None,
            now_ms + 21,
        )
        .unwrap();
    assert_eq!(prep.reason, SpaceFileAvailabilityReason::VerificationPending);
    assert!(!prep.can_request_download);
    assert_eq!(
        transfer.issue_verified_transfer_grant(
            &space_id,
            &file_item.item_id,
            &viewer.device_id,
            &tracker,
            None,
            None,
            None,
            &org,
            now_ms + 22
        ),
        Err(SharedSpaceTransferError::VerificationPending)
    );

    // Owner verifies original on real disk
    let fp = downdone_core::spaces::availability::binding_fingerprint(&binding);
    let sys_src = downdone_core::spaces::availability::SystemSpaceLocalFileSource;
    let out = transfer.verify_and_report_local_original(
        &space_id,
        &file_item,
        &owner.device_id,
        &binding,
        "conn-1",
        doc.space.access_generation,
        1,
        Some(&binding.volume_identifier),
        now_ms + 23,
        &sys_src,
    );
    let SpaceOwnerOriginalCheckOutcome::Checked { report, detail } = out else {
        panic!("expected Checked");
    };
    assert_eq!(detail.health, SharedSpaceBindingHealth::Available);
    assert_eq!(detail.verified_sha256.as_deref(), Some(orig_sha.as_str()));

    let rep_json = serde_json::to_string(&report).unwrap();
    assert!(!rep_json.contains(&binding.local_path));
    assert!(!rep_json.contains(&binding.volume_identifier));
    assert!(!rep_json.contains("local_path"));
    assert!(!rep_json.contains("bookmark_b64"));

    assert!(matches!(
        tracker.record_verification_result(report, &owner.device_id, &index, Some(&fp), now_ms + 24),
        SpaceVerificationApplyOutcome::Accepted(_)
    ));
    assert_eq!(
        tracker.record_verification_result(
            SpaceFileVerificationReport {
                space_id: space_id.clone(),
                item_id: file_item.item_id.clone(),
                owner_device_id: owner.device_id.clone(),
                content_version: file_item.file.as_ref().unwrap().content_version.clone(),
                connection_id: "conn-1".into(),
                access_generation: doc.space.access_generation,
                check_sequence: 1,
                health: SharedSpaceBindingHealth::Available,
                checked_at_ms: now_ms + 24,
                binding_fingerprint: Some(fp.clone()),
            },
            &owner.device_id,
            &index,
            Some(&fp),
            now_ms + 24
        ),
        SpaceVerificationApplyOutcome::Rejected(
            downdone_core::spaces::availability::SpaceVerificationRejectionReason::StaleSequence
        )
    );

    let grant = transfer
        .issue_verified_transfer_grant(
            &space_id,
            &file_item.item_id,
            &viewer.device_id,
            &tracker,
            None,
            Some(&fp),
            None,
            &org,
            now_ms + 25,
        )
        .unwrap();
    let mut denied = file_item.file.clone().unwrap();
    denied.availability = SpaceFileAvailability::AccessDenied;
    assert!(matches!(
        transfer.execute_direct_transfer(
            &grant, &org.public_key_b64(), &space_id, doc.space.access_generation,
            Some(&viewer.device_id), &binding, None, &denied, &dst_dir, 65_536,
            None, None, None, || false, || now_ms + 26, None, None,
        ),
        Err(SharedSpaceTransferError::ItemUnavailable(SpaceFileAvailability::AccessDenied))
    ));
    let metrics = transfer
        .execute_direct_transfer(
            &grant,
            &org.public_key_b64(),
            &space_id,
            doc.space.access_generation,
            Some(&viewer.device_id),
            &binding,
            None,
            file_item.file.as_ref().unwrap(),
            &dst_dir,
            65_536,
            None,
            None,
            None,
            || false,
            || now_ms + 26,
            None,
            None,
        )
        .unwrap();
    assert_eq!(metrics.verified_sha256_hex, orig_sha);

    assert!(tracker.mark_owner_disconnected(&owner.device_id, Some("conn-1")));
    assert_eq!(fs::read(&doc_path).unwrap(), doc_bytes_before);

    // Same-size + SAME-MTIME overwrite detected via SHA-256
    let (orig_size, orig_mod_ms, orig_time) = disk_stat(&file_path);
    let mut tampered = orig_bytes.clone();
    tampered[0] ^= 0xff;
    {
        let mut f = fs::OpenOptions::new().write(true).open(&file_path).unwrap();
        use std::io::Write;
        f.write_all(&tampered).unwrap();
        f.set_modified(orig_time).unwrap();
    }
    let (t_size, t_mod_ms, _) = disk_stat(&file_path);
    assert_eq!(t_size, orig_size);
    assert_eq!(t_mod_ms, orig_mod_ms);
    assert_eq!(
        transfer.inspect_local_binding(&binding, None),
        SharedSpaceBindingHealth::VersionChanged
    );
    assert_eq!(
        transfer
            .execute_direct_transfer(
                &grant,
                &org.public_key_b64(),
                &space_id,
                doc.space.access_generation,
                Some(&viewer.device_id),
                &binding,
                None,
                file_item.file.as_ref().unwrap(),
                &dst_dir,
                65_536,
                None,
                None,
                None,
                || false,
                || now_ms + 27,
                None,
                None,
            )
            .unwrap_err(),
        SharedSpaceTransferError::ItemUnavailable(SpaceFileAvailability::VersionChanged)
    );

    // Limit without reference SHA-256
    let mut no_sha = binding.clone();
    no_sha.verified_sha256_hex = None;
    assert_eq!(
        transfer.inspect_local_binding(&no_sha, None),
        SharedSpaceBindingHealth::Available
    );

    // Restore file
    {
        let mut f = fs::OpenOptions::new().write(true).open(&file_path).unwrap();
        use std::io::Write;
        f.write_all(&orig_bytes).unwrap();
        f.set_modified(orig_time).unwrap();
    }

    // Metadata vs binding SHA mismatch
    let bad_meta = inspect_binding_with_source(
        &binding,
        Some(&space_id),
        Some(&file_item.item_id),
        Some(&file_item.file.as_ref().unwrap().content_version),
        Some(file_item.file.as_ref().unwrap().size_bytes),
        Some(&"0".repeat(64)),
        None,
        &sys_src,
    );
    assert_eq!(bad_meta.health, SharedSpaceBindingHealth::VersionChanged);

    // Directory replacing file
    let dir_path = tmp.path().join("dir-not-file");
    fs::create_dir_all(&dir_path).unwrap();
    let (ds, dm, _) = disk_stat(&dir_path);
    let mut dir_binding = binding.clone();
    dir_binding.local_path = dir_path.to_string_lossy().to_string();
    dir_binding.expected_size_bytes = ds;
    dir_binding.expected_modified_at_ms = dm;
    assert_eq!(
        transfer.inspect_local_binding(&dir_binding, None),
        SharedSpaceBindingHealth::VersionChanged
    );

    // Volume mismatch
    assert_eq!(
        transfer.inspect_local_binding(&binding, Some("other-vol")),
        SharedSpaceBindingHealth::VolumeDisconnected
    );

    // Moved file (no auto-relink)
    let moved_path = src_dir.join("moved.bin");
    fs::rename(&file_path, &moved_path).unwrap();
    assert_eq!(
        transfer.inspect_local_binding(&binding, None),
        SharedSpaceBindingHealth::FileMoved
    );

    // Foreign host does zero filesystem calls
    let base_stat = SpaceFileStat {
        is_regular_file: true,
        size_bytes: 128,
        modified_at_ms: 1_000,
        identity: Some(SpaceFileIdentity {
            device_id: 1,
            inode: 7,
        }),
    };
    let spy = ControlledSource::new(Vec::new(), vec![base_stat], None, None);
    let foreign = transfer.verify_and_report_local_original(
        &space_id,
        &file_item,
        &org.device_id,
        &binding,
        "conn-org",
        doc.space.access_generation,
        1,
        None,
        now_ms,
        &spy,
    );
    assert_eq!(foreign, SpaceOwnerOriginalCheckOutcome::ForeignOwnerNotInspected);
    assert_eq!(spy.total_calls.load(Ordering::SeqCst), 0);

    // Mid-check modification detected
    let changed_stat = SpaceFileStat {
        is_regular_file: true,
        size_bytes: 128,
        modified_at_ms: 2_000,
        identity: Some(SpaceFileIdentity {
            device_id: 1,
            inode: 7,
        }),
    };
    let synth_binding = SpaceLocalFileBinding {
        item_id: file_item.item_id.clone(),
        space_id: space_id.clone(),
        local_path: "/virtual/a.bin".into(),
        volume_identifier: "vol-v".into(),
        volume_name: "Virtual".into(),
        expected_size_bytes: 128,
        expected_modified_at_ms: 1_000,
        verified_content_version: file_item.file.as_ref().unwrap().content_version.clone(),
        verified_sha256_hex: Some(sha256_hex(&vec![1u8; 128])),
        bookmark_b64: None,
        readable: true,
        last_checked_at_ms: 1_000,
    };
    let race_src = ControlledSource::new(
        vec![1u8; 128],
        vec![base_stat, changed_stat],
        Some(vec![base_stat, base_stat]),
        None,
    );
    let race = inspect_binding_with_source(
        &synth_binding,
        None,
        None,
        None,
        None,
        None,
        Some("vol-v"),
        &race_src,
    );
    assert_eq!(race.health, SharedSpaceBindingHealth::VersionChanged);
    assert!(race.modified_during_check);

    // Streaming check on 1 MiB file uses <= 256 KiB chunks
    let one_mib: Vec<u8> = (0..(1024 * 1024)).map(|i| (i & 0xff) as u8).collect();
    let one_mib_stat = SpaceFileStat {
        is_regular_file: true,
        size_bytes: one_mib.len() as u64,
        modified_at_ms: 5_000,
        identity: Some(SpaceFileIdentity {
            device_id: 1,
            inode: 42,
        }),
    };
    let one_mib_binding = SpaceLocalFileBinding {
        item_id: file_item.item_id.clone(),
        space_id: space_id.clone(),
        local_path: "/virtual/1m.bin".into(),
        volume_identifier: "vol-v".into(),
        volume_name: "Virtual".into(),
        expected_size_bytes: one_mib.len() as u64,
        expected_modified_at_ms: 5_000,
        verified_content_version: file_item.file.as_ref().unwrap().content_version.clone(),
        verified_sha256_hex: Some(sha256_hex(&one_mib)),
        bookmark_b64: None,
        readable: true,
        last_checked_at_ms: 5_000,
    };
    let stream_src = ControlledSource::new(one_mib, vec![one_mib_stat], None, None);
    let stream_det = inspect_binding_with_source(
        &one_mib_binding,
        None,
        None,
        None,
        None,
        None,
        Some("vol-v"),
        &stream_src,
    );
    assert_eq!(stream_det.health, SharedSpaceBindingHealth::Available);
    let max_c = stream_src.max_chunk.load(Ordering::SeqCst);
    assert!(max_c > 0 && max_c <= downdone_core::spaces::availability::HASH_CHUNK_SIZE);

    // Async owner verification runs on blocking pool
    let async_data = vec![2u8; file_item.file.as_ref().unwrap().size_bytes as usize];
    let async_stat = SpaceFileStat {
        is_regular_file: true,
        size_bytes: async_data.len() as u64,
        modified_at_ms: 1_000,
        identity: Some(SpaceFileIdentity {
            device_id: 1,
            inode: 55,
        }),
    };
    let async_binding = SpaceLocalFileBinding {
        item_id: file_item.item_id.clone(),
        space_id: space_id.clone(),
        local_path: "/virtual/async.bin".into(),
        volume_identifier: "vol-v".into(),
        volume_name: "Virtual".into(),
        expected_size_bytes: async_data.len() as u64,
        expected_modified_at_ms: 1_000,
        verified_content_version: file_item.file.as_ref().unwrap().content_version.clone(),
        verified_sha256_hex: Some(sha256_hex(&async_data)),
        bookmark_b64: None,
        readable: true,
        last_checked_at_ms: 1_000,
    };
    let async_src: Arc<dyn SpaceLocalFileSource> =
        Arc::new(ControlledSource::new(async_data, vec![async_stat], None, None));
    let async_out = transfer
        .verify_and_report_local_original_async(
            space_id.clone(),
            file_item,
            owner.device_id.clone(),
            async_binding,
            "conn-1".into(),
            doc.space.access_generation,
            2,
            Some("vol-v".into()),
            now_ms,
            async_src,
        )
        .await
        .unwrap();
    assert!(matches!(
        async_out,
        SpaceOwnerOriginalCheckOutcome::Checked { detail, .. }
            if detail.health == SharedSpaceBindingHealth::Available
    ));
}

#[test]
fn benchmark_10000_cards_single_load_zero_writes() {
    let tmp = TempDir::new().unwrap();
    let store = SharedSpaceStore::open(tmp.path()).unwrap();
    let now_ms = 1_700_000_000_000i64;
    let space = SharedSpace {
        space_id: "sp-bench-10k".into(),
        title: "Bench 10k".into(),
        organizer_device_id: "dev-org".into(),
        mode: SpaceMode::Folder,
        preferred_view: SpaceViewMode::List,
        state: SpaceState::Active,
        manual_approval: false,
        created_at_ms: now_ms,
        expires_at_ms: None,
        catalog_revision: 1,
        access_generation: 1,
        last_synced_at_ms: Some(now_ms),
    };
    let members = vec![
        SpaceDeviceMember {
            device_id: "dev-org".into(),
            public_key_b64: "org".into(),
            display_name: "Org".into(),
            device_label: None,
            role: SpaceRole::Organizer,
            status: MembershipStatus::Approved,
            is_temporary_guest: false,
            joined_at_ms: now_ms,
            last_seen_at_ms: now_ms,
            access_generation: 1,
        },
        SpaceDeviceMember {
            device_id: "dev-a".into(),
            public_key_b64: "a".into(),
            display_name: "A".into(),
            device_label: None,
            role: SpaceRole::Member,
            status: MembershipStatus::Approved,
            is_temporary_guest: false,
            joined_at_ms: now_ms,
            last_seen_at_ms: now_ms,
            access_generation: 1,
        },
        SpaceDeviceMember {
            device_id: "dev-b".into(),
            public_key_b64: "b".into(),
            display_name: "B".into(),
            device_label: None,
            role: SpaceRole::Member,
            status: MembershipStatus::Approved,
            is_temporary_guest: false,
            joined_at_ms: now_ms,
            last_seen_at_ms: now_ms,
            access_generation: 1,
        },
        SpaceDeviceMember {
            device_id: "dev-v".into(),
            public_key_b64: "v".into(),
            display_name: "V".into(),
            device_label: None,
            role: SpaceRole::Viewer,
            status: MembershipStatus::Approved,
            is_temporary_guest: false,
            joined_at_ms: now_ms,
            last_seen_at_ms: now_ms,
            access_generation: 1,
        },
    ];
    let base_item = SpaceItem {
        item_id: "base".into(),
        space_id: space.space_id.clone(),
        kind: SpaceItemKind::File,
        author_device_id: "dev-a".into(),
        parent_folder_id: None,
        zone_id: None,
        title: "base".into(),
        note_text: None,
        link_url: None,
        file: Some(SpaceFileMetadata {
            source_device_id: "dev-a".into(),
            display_name: "base.bin".into(),
            relative_path: "base.bin".into(),
            size_bytes: 1024,
            mime_type: "application/octet-stream".into(),
            content_version: "v1".into(),
            sha256_hex: None,
            availability: SpaceFileAvailability::Available,
            thumbnail_ref: None,
            thumbnail_width: None,
            thumbnail_height: None,
            thumbnail_bytes: None,
        }),
        board_position: None,
        revision: 1,
        created_at_ms: now_ms,
        updated_at_ms: now_ms,
        deleted: false,
    };
    let mut items = Vec::with_capacity(10_000);
    for i in 0..5_000 {
        items.push(make_item(&base_item, &format!("a-{i}"), SpaceItemKind::File, "dev-a", Some("v1")));
    }
    for i in 0..3_000 {
        items.push(make_item(&base_item, &format!("b-{i}"), SpaceItemKind::File, "dev-b", Some("v1")));
    }
    for i in 0..2_000 {
        let kind = if i % 2 == 0 {
            SpaceItemKind::Note
        } else {
            SpaceItemKind::Link
        };
        items.push(make_item(&base_item, &format!("n-{i}"), kind, "dev-a", None));
    }

    store
        .save_space_document(&SharedSpaceDocument {
            space: space.clone(),
            members,
            items,
            canvas: None,
            op_log: Vec::new(),
            invites: Vec::new(),
            compacted_through_sequence: None,
            remote_registration: None,
        })
        .unwrap();
    let doc_path = tmp.path().join("spaces").join(format!("{}.json", space.space_id));
    let doc_before = fs::read(&doc_path).unwrap();

    let t_load = Instant::now();
    let loaded = store.load_space_document(&space.space_id).unwrap().unwrap();
    let index = SpaceFileCatalogIndex::from_document(&loaded, false);
    let load_index_ms = t_load.elapsed().as_secs_f64() * 1000.0;

    let tracker = SpaceFileAvailabilityTracker::new(true);
    tracker.mark_owner_connected("dev-a", "conn-a1", 1, now_ms);
    tracker.mark_owner_connected("dev-b", "conn-b1", 1, now_ms);
    for i in 0..5_000 {
        tracker.record_verification_result(
            SpaceFileVerificationReport {
                space_id: space.space_id.clone(),
                item_id: format!("a-{i}"),
                owner_device_id: "dev-a".into(),
                content_version: "v1".into(),
                connection_id: "conn-a1".into(),
                access_generation: 1,
                check_sequence: 1,
                health: SharedSpaceBindingHealth::Available,
                checked_at_ms: now_ms,
                binding_fingerprint: None,
            },
            "dev-a",
            &index,
            None,
            now_ms,
        );
    }
    for i in 0..3_000 {
        tracker.record_verification_result(
            SpaceFileVerificationReport {
                space_id: space.space_id.clone(),
                item_id: format!("b-{i}"),
                owner_device_id: "dev-b".into(),
                content_version: "v1".into(),
                connection_id: "conn-b1".into(),
                access_generation: 1,
                check_sequence: 1,
                health: SharedSpaceBindingHealth::Available,
                checked_at_ms: now_ms,
                binding_fingerprint: None,
            },
            "dev-b",
            &index,
            None,
            now_ms,
        );
    }

    let t_disc = Instant::now();
    tracker.mark_owner_disconnected("dev-a", Some("conn-a1"));
    let disc_op_ms = t_disc.elapsed().as_secs_f64() * 1000.0;
    let after_disc = tracker.evaluate_all_files(&index, "dev-v", None, None, now_ms);
    let disc_eval_ms = t_disc.elapsed().as_secs_f64() * 1000.0;
    assert_eq!(
        after_disc
            .iter()
            .filter(|(k, v)| k.starts_with("a-")
                && v.effective_availability == Some(SpaceFileAvailability::OwnerOffline)
                && !v.can_request_download)
            .count(),
        5_000
    );
    assert_eq!(
        after_disc
            .iter()
            .filter(|(k, v)| k.starts_with("b-")
                && v.effective_availability == Some(SpaceFileAvailability::Available)
                && v.can_request_download)
            .count(),
        3_000
    );
    assert_eq!(index.non_file_item_count, 2_000);

    let t_reconn = Instant::now();
    tracker.mark_owner_connected("dev-a", "conn-a2", 1, now_ms + 10);
    let after_reconn = tracker.evaluate_all_files(&index, "dev-v", None, None, now_ms + 10);
    let reconn_eval_ms = t_reconn.elapsed().as_secs_f64() * 1000.0;
    assert_eq!(
        after_reconn
            .iter()
            .filter(|(k, v)| k.starts_with("a-")
                && v.verification_state == SpaceFileVerificationState::Pending
                && !v.can_request_download)
            .count(),
        5_000
    );

    let t_recov = Instant::now();
    for i in 0..5_000 {
        tracker.record_verification_result(
            SpaceFileVerificationReport {
                space_id: space.space_id.clone(),
                item_id: format!("a-{i}"),
                owner_device_id: "dev-a".into(),
                content_version: "v1".into(),
                connection_id: "conn-a2".into(),
                access_generation: 1,
                check_sequence: 1,
                health: SharedSpaceBindingHealth::Available,
                checked_at_ms: now_ms + 20,
                binding_fingerprint: None,
            },
            "dev-a",
            &index,
            None,
            now_ms + 20,
        );
    }
    let after_recov = tracker.evaluate_all_files(&index, "dev-v", None, None, now_ms + 20);
    let recov_total_ms = t_recov.elapsed().as_secs_f64() * 1000.0;
    assert_eq!(
        after_recov
            .iter()
            .filter(|(k, v)| k.starts_with("a-")
                && v.effective_availability == Some(SpaceFileAvailability::Available)
                && v.can_request_download)
            .count(),
        5_000
    );

    assert_eq!(fs::read(&doc_path).unwrap(), doc_before);
    println!(
        "BENCH-RUST 10000 cards: docLoads=1 docWrites=0 load+index={load_index_ms:.2}ms disconnectOp={disc_op_ms:.2}ms disconnect+eval={disc_eval_ms:.2}ms reconnectPending+eval={reconn_eval_ms:.2}ms recovery(5000)+eval={recov_total_ms:.2}ms"
    );
}

#[test]
fn invalidate_binding_with_min_sequence_enforces_floor() {
    let dir = TempDir::new().unwrap();
    let store = SharedSpaceStore::open(dir.path()).unwrap();
    let access = SharedSpaceAccessController::new(&store);
    let org = SpaceDeviceIdentity::generate().unwrap();
    let owner = SpaceDeviceIdentity::generate().unwrap();
    let now_ms = 1_735_400_000_000;

    let created = access
        .create_space("Floor", SpaceMode::Folder, &org, "Org", None, None, None, now_ms)
        .unwrap();
    let space_id = created.document.space.space_id.clone();
    access
        .submit_join_request(
            &space_id,
            &created.invite_link.invite_id,
            Some(&created.invite_link.invite_secret_hash_hex()),
            &owner.device_id,
            &owner.public_key_b64(),
            "Owner",
            None,
            false,
            now_ms,
        )
        .unwrap();
    access
        .admit_pending_member(&space_id, &org.device_id, &owner.device_id, SpaceRole::Member, now_ms)
        .unwrap();

    let mut doc = store.load_space_document(&space_id).unwrap().unwrap();
    doc.items.push(SpaceItem {
        item_id: "f-floor".into(),
        space_id: space_id.clone(),
        kind: SpaceItemKind::File,
        author_device_id: owner.device_id.clone(),
        parent_folder_id: None,
        zone_id: None,
        title: "Floor.bin".into(),
        note_text: None,
        link_url: None,
        file: Some(SpaceFileMetadata {
            source_device_id: owner.device_id.clone(),
            display_name: "Floor.bin".into(),
            relative_path: "Floor.bin".into(),
            size_bytes: 10,
            mime_type: "application/octet-stream".into(),
            content_version: "v1".into(),
            sha256_hex: None,
            availability: SpaceFileAvailability::Available,
            thumbnail_ref: None,
            thumbnail_width: None,
            thumbnail_height: None,
            thumbnail_bytes: None,
        }),
        board_position: None,
        revision: 1,
        created_at_ms: now_ms,
        updated_at_ms: now_ms,
        deleted: false,
    });
    store.save_space_document(&doc).unwrap();
    let index = SpaceFileCatalogIndex::from_document(&doc, false);

    let tracker = SpaceFileAvailabilityTracker::new(true);
    assert!(tracker.mark_owner_connected(&owner.device_id, "c-1", 1, now_ms));

    let make_report = |seq| SpaceFileVerificationReport {
        space_id: space_id.clone(),
        item_id: "f-floor".into(),
        owner_device_id: owner.device_id.clone(),
        content_version: "v1".into(),
        connection_id: "c-1".into(),
        access_generation: 1,
        check_sequence: seq,
        health: SharedSpaceBindingHealth::Available,
        checked_at_ms: now_ms,
        binding_fingerprint: None,
    };

    assert!(matches!(
        tracker.record_verification_result(make_report(1), &owner.device_id, &index, None, now_ms),
        SpaceVerificationApplyOutcome::Accepted(_)
    ));

    // Invalidate with min_next_sequence = 5 -> floor becomes 4; seq 2, 3, 4 rejected; seq 5 accepted.
    tracker.invalidate_binding_with_min_sequence(&owner.device_id, "f-floor", Some(5));
    let pending = tracker.evaluate("f-floor", &index, &org.device_id, None, None, now_ms);
    assert_eq!(pending.verification_state, SpaceFileVerificationState::Pending);

    for stale in [2, 3, 4] {
        assert_eq!(
            tracker.record_verification_result(make_report(stale), &owner.device_id, &index, None, now_ms),
            SpaceVerificationApplyOutcome::Rejected(
                downdone_core::spaces::SpaceVerificationRejectionReason::StaleSequence,
            )
        );
    }
    assert!(matches!(
        tracker.record_verification_result(make_report(5), &owner.device_id, &index, None, now_ms),
        SpaceVerificationApplyOutcome::Accepted(_)
    ));
    let ok = tracker.evaluate("f-floor", &index, &org.device_id, None, None, now_ms);
    assert_eq!(ok.verification_state, SpaceFileVerificationState::Verified);
    assert_eq!(ok.effective_availability, Some(SpaceFileAvailability::Available));
}
