use downdone_core::spaces::{
    host::{admit, describe, VerifiedJoin},
    SharedSpaceAccessController, SharedSpaceStore, SpaceDeviceIdentity, SpaceMode, SpaceRole,
};

#[test]
fn host_checks_identity_manual_approval_signature_role_and_revocation() {
    let root = tempfile::tempdir().unwrap();
    let store = SharedSpaceStore::open(root.path()).unwrap();
    let access = SharedSpaceAccessController::new(&store);
    let org = SpaceDeviceIdentity::generate().unwrap();
    let guest = SpaceDeviceIdentity::generate().unwrap();
    let link = access
        .create_space("Demo", SpaceMode::Folder, &org, "Host", None, None, None, 1)
        .unwrap()
        .invite_link;
    let sid = &link.space_id;
    assert!(describe(&store, &guest, &link, 2).is_err());
    access
        .set_manual_approval(sid, &org.device_id, true, 2)
        .unwrap();
    let join = |purpose: &str, invite: &str| {
        let peer_id = guest.device_id.clone();
        let public_key_b64 = guest.public_key_b64();
        let request_id = "0".repeat(64);
        let text = format!(
            "dd-space-device-v1:{purpose}:{sid}:{invite}:{request_id}:{peer_id}:{public_key_b64}"
        );
        VerifiedJoin {
            invite_id: invite.into(),
            request_id,
            peer_id,
            public_key_b64,
            display_name: "Guest".into(),
            membership: Some(purpose.into()),
            signature: Some(guest.sign(text.as_bytes()).unwrap()),
        }
    };
    let enroll = join("enroll", &link.invite_id);
    assert!(admit(&store, &org, &link, &enroll, false, 3).is_err());
    assert_eq!(
        admit(&store, &org, &link, &enroll, true, 4).unwrap(),
        SpaceRole::Member
    );
    let new_link = access.rotate_invite(sid, &org.device_id, None, 5).unwrap();
    assert!(describe(&store, &org, &link, 5).is_err());
    access
        .change_member_role(sid, &org.device_id, &guest.device_id, SpaceRole::Viewer, 6)
        .unwrap();
    let mut resume = join("resume", "resume");
    assert_eq!(
        admit(&store, &org, &new_link, &resume, false, 7).unwrap(),
        SpaceRole::Viewer
    );
    resume.request_id = "1".repeat(64);
    assert!(admit(&store, &org, &new_link, &resume, false, 8).is_err());
    access
        .deny_or_revoke_member(sid, &org.device_id, &guest.device_id, 9)
        .unwrap();
    assert!(admit(
        &store,
        &org,
        &new_link,
        &join("resume", "resume"),
        false,
        10
    )
    .is_err());
}

#[test]
fn pages_recheck_identity_membership_and_revision_and_omit_private_metadata() {
    use downdone_core::spaces::{host::catalog_page, SpaceItem, SpaceItemKind};
    let root = tempfile::tempdir().unwrap();
    let store = SharedSpaceStore::open(root.path()).unwrap();
    let access = SharedSpaceAccessController::new(&store);
    let org = SpaceDeviceIdentity::generate().unwrap();
    let guest = SpaceDeviceIdentity::generate().unwrap();
    let link = access
        .create_space(
            "Page Test",
            SpaceMode::Folder,
            &org,
            "Host",
            None,
            None,
            None,
            1,
        )
        .unwrap()
        .invite_link;
    let sid = &link.space_id;
    let join = VerifiedJoin {
        invite_id: link.invite_id.clone(),
        request_id: "0".repeat(64),
        peer_id: guest.device_id.clone(),
        public_key_b64: guest.public_key_b64(),
        display_name: "Guest".into(),
        membership: None,
        signature: None,
    };
    let read = |revision: Option<&str>, offset, key: &str, limit| {
        catalog_page(
            &store,
            &org,
            sid,
            &guest.device_id,
            key,
            revision,
            offset,
            limit,
            100,
        )
        .map(|s| serde_json::from_str::<serde_json::Value>(&s).unwrap())
    };
    let key = guest.public_key_b64();
    assert!(read(None, 0, &key, 65536).is_err());
    admit(&store, &org, &link, &join, false, 3).unwrap();
    let mut doc = store.load_space_document(sid).unwrap().unwrap();
    doc.space.catalog_revision = u64::MAX - 10;
    doc.items = (0..252)
        .map(|i| SpaceItem {
            item_id: format!("note-{i}"),
            space_id: sid.clone(),
            author_device_id: org.device_id.clone(),
            parent_folder_id: None,
            zone_id: None,
            title: "Пример".into(),
            note_text: Some("Hello".into()),
            kind: SpaceItemKind::Note,
            link_url: None,
            file: None,
            board_position: None,
            revision: 1,
            created_at_ms: 1,
            updated_at_ms: 1,
            deleted: i == 0,
        })
        .collect();
    store.save_space_document(&doc).unwrap();
    assert!(read(None, 0, &org.public_key_b64(), 65536).is_err());
    assert!(read(None, 0, &key, 1).is_err());
    let small = read(None, 0, &key, 1024).unwrap();
    assert!(small.to_string().len() <= 1024 && small["next"].as_u64().unwrap() < 250);
    let first = read(None, 0, &key, 65536).unwrap();
    let revision = first["revision"].as_str().unwrap();
    assert_eq!(revision, doc.space.catalog_revision.to_string());
    assert_eq!(first["items"].as_array().unwrap().len(), 250);
    assert_eq!(first["items"][0]["item_id"], "note-1");
    assert_eq!(first["next"], 251);
    assert!(!first.to_string().contains(&key) && !first.to_string().contains(&link.secret_string));
    let last = read(Some(revision), 251, &key, 65536).unwrap();
    assert_eq!(last["items"][0]["item_id"], "note-251");
    assert!(last.get("next").is_none());
    assert!(read(Some(revision), 253, &key, 65536).is_err());
    assert_eq!(read(Some("0"), 251, &key, 65536).unwrap()["offset"], 0);
    access
        .deny_or_revoke_member(sid, &org.device_id, &guest.device_id, 99)
        .unwrap();
    assert!(read(Some(revision), 251, &key, 65536).is_err());
}

#[test]
fn manual_approval_defaults_persists_toggles_and_isolates_boards() {
    let root = tempfile::tempdir().unwrap();
    let org = SpaceDeviceIdentity::generate().unwrap();
    let auto_guest = SpaceDeviceIdentity::generate().unwrap();
    let manual_guest = SpaceDeviceIdentity::generate().unwrap();
    let trusted = SpaceDeviceIdentity::generate().unwrap();
    let auto_guest_after_off = SpaceDeviceIdentity::generate().unwrap();

    let signed_join = |device: &SpaceDeviceIdentity, space_id: &str, purpose: &str, invite: &str| {
        let peer_id = device.device_id.clone();
        let public_key_b64 = device.public_key_b64();
        let request_id = "2".repeat(64);
        let text = format!(
            "dd-space-device-v1:{purpose}:{space_id}:{invite}:{request_id}:{peer_id}:{public_key_b64}"
        );
        VerifiedJoin {
            invite_id: invite.into(),
            request_id,
            peer_id,
            public_key_b64,
            display_name: "Participant".into(),
            membership: Some(purpose.into()),
            signature: Some(device.sign(text.as_bytes()).unwrap()),
        }
    };

    let (link_a, link_b, before_a) = {
        let store = SharedSpaceStore::open(root.path()).unwrap();
        let access = SharedSpaceAccessController::new(&store);
        let board_a = access
            .create_space("Board A", SpaceMode::Board, &org, "Host", None, Some(86_400), None, 10)
            .unwrap();
        let board_b = access
            .create_space("Board B", SpaceMode::Board, &org, "Host", None, Some(86_400), None, 11)
            .unwrap();
        let link_a = board_a.invite_link;
        let link_b = board_b.invite_link;
        assert!(!describe(&store, &org, &link_a, 12).unwrap().manual_approval);
        assert!(!describe(&store, &org, &link_b, 12).unwrap().manual_approval);

        // Default OFF admits a valid new guest automatically.
        let guest_join = VerifiedJoin {
            invite_id: link_a.invite_id.clone(),
            request_id: "0".repeat(64),
            peer_id: auto_guest.device_id.clone(),
            public_key_b64: auto_guest.public_key_b64(),
            display_name: "Auto Guest".into(),
            membership: None,
            signature: None,
        };
        assert_eq!(
            admit(&store, &org, &link_a, &guest_join, false, 13).unwrap(),
            SpaceRole::Member
        );

        // Enroll a trusted device before turning manual approval ON.
        let enroll = signed_join(&trusted, &link_a.space_id, "enroll", &link_a.invite_id);
        assert_eq!(
            admit(&store, &org, &link_a, &enroll, false, 14).unwrap(),
            SpaceRole::Member
        );

        let before_a = store.load_space_document(&link_a.space_id).unwrap().unwrap();
        access
            .set_manual_approval(&link_a.space_id, &org.device_id, true, 15)
            .unwrap();
        (link_a, link_b, before_a)
    };

    // Reopen store to confirm persistence, isolation, and invariant preservation.
    let link_a_reopened = {
        let store = SharedSpaceStore::open(root.path()).unwrap();
        assert!(describe(&store, &org, &link_a, 16).unwrap().manual_approval);
        assert!(!describe(&store, &org, &link_b, 16).unwrap().manual_approval);

        let after_a = store.load_space_document(&link_a.space_id).unwrap().unwrap();
        assert_eq!(after_a.space.expires_at_ms, before_a.space.expires_at_ms);
        assert_eq!(after_a.members, before_a.members);
        assert_eq!(after_a.invites, before_a.invites);
        assert_eq!(after_a.space.access_generation, before_a.space.access_generation);
        assert_eq!(after_a.space.catalog_revision, before_a.space.catalog_revision);

        // Trusted device resume bypasses manual approval even when ON.
        let resume = signed_join(&trusted, &link_a.space_id, "resume", "resume");
        assert_eq!(
            admit(&store, &org, &link_a, &resume, false, 17).unwrap(),
            SpaceRole::Member
        );

        // Invite secret hashes are in-memory; rotate to admit a new guest after reopen.
        let access = SharedSpaceAccessController::new(&store);
        let rotated = access
            .rotate_invite(&link_a.space_id, &org.device_id, None, 18)
            .unwrap();
        let new_guest = VerifiedJoin {
            invite_id: rotated.invite_id.clone(),
            request_id: "3".repeat(64),
            peer_id: manual_guest.device_id.clone(),
            public_key_b64: manual_guest.public_key_b64(),
            display_name: "Manual Guest".into(),
            membership: None,
            signature: None,
        };
        assert!(admit(&store, &org, &rotated, &new_guest, false, 19).is_err());
        assert_eq!(
            admit(&store, &org, &rotated, &new_guest, true, 20).unwrap(),
            SpaceRole::Member
        );

        access
            .set_manual_approval(&link_a.space_id, &org.device_id, false, 21)
            .unwrap();
        rotated
    };

    // Reopen again after turning manual approval OFF and confirm automatic admission returns.
    let store = SharedSpaceStore::open(root.path()).unwrap();
    assert!(!describe(&store, &org, &link_a_reopened, 22).unwrap().manual_approval);
    let access = SharedSpaceAccessController::new(&store);
    let final_link = access
        .rotate_invite(&link_a.space_id, &org.device_id, None, 23)
        .unwrap();
    let final_guest = VerifiedJoin {
        invite_id: final_link.invite_id.clone(),
        request_id: "4".repeat(64),
        peer_id: auto_guest_after_off.device_id.clone(),
        public_key_b64: auto_guest_after_off.public_key_b64(),
        display_name: "Auto Again".into(),
        membership: None,
        signature: None,
    };
    assert_eq!(
        admit(&store, &org, &final_link, &final_guest, false, 24).unwrap(),
        SpaceRole::Member
    );
}

// --- Commit 1: Host credential storage, ownership, origin, redirect, and proof tests ---

mod host_credentials_tests {
    use base64::engine::general_purpose::URL_SAFE_NO_PAD;
    use base64::Engine as _;
    use downdone_core::platform::{PlatformError, SecretStore};
    use downdone_core::spaces::{
        host::{
            compute_host_auth_proof, control_space_remote, host_http_client,
            inspect_host_credential, register_space, HostControlError, HostCredentialStatus,
            HostRegistrationOutcome, SpaceControlAction,
        },
        SecretStoreSpaceKeyStore, SharedSpaceAccessController, SharedSpaceStore,
        SpaceCryptoError, SpaceDeviceIdentity, SpaceHostCredential, SpaceKeyStore, SpaceMode,
    };
    use std::collections::HashMap;
    use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
    use std::sync::{Arc, Mutex};
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::TcpListener;
    use uuid::Uuid;

    #[derive(Default)]
    struct MockSecretStore {
        entries: Mutex<HashMap<Uuid, String>>,
        fail_all: AtomicBool,
        save_calls: AtomicUsize,
    }

    impl SecretStore for MockSecretStore {
        fn save_token(&self, token: &str, id: Uuid) -> Result<(), PlatformError> {
            self.save_calls.fetch_add(1, Ordering::SeqCst);
            if self.fail_all.load(Ordering::SeqCst) {
                return Err(PlatformError::Other("secret store offline".into()));
            }
            self.entries
                .lock()
                .unwrap()
                .insert(id, token.to_string());
            Ok(())
        }

        fn read_token(&self, id: Uuid) -> Result<Option<String>, PlatformError> {
            if self.fail_all.load(Ordering::SeqCst) {
                return Err(PlatformError::Other("secret store offline".into()));
            }
            Ok(self.entries.lock().unwrap().get(&id).cloned())
        }

        fn delete_token(&self, id: Uuid) -> Result<(), PlatformError> {
            if self.fail_all.load(Ordering::SeqCst) {
                return Err(PlatformError::Other("secret store offline".into()));
            }
            self.entries.lock().unwrap().remove(&id);
            Ok(())
        }
    }

    fn make_token(byte: u8) -> String {
        URL_SAFE_NO_PAD.encode([byte; 32])
    }

    async fn spawn_http_mock<F>(handler: F) -> (String, tokio::task::JoinHandle<()>)
    where
        F: Fn(String, String, Option<String>, String) -> (u16, String, Vec<(String, String)>)
            + Send
            + Sync
            + 'static,
    {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let handler = Arc::new(handler);
        let handle = tokio::spawn(async move {
            loop {
                let Ok((mut socket, _)) = listener.accept().await else {
                    break;
                };
                let handler = Arc::clone(&handler);
                tokio::spawn(async move {
                    let mut buf = Vec::new();
                    let mut chunk = [0u8; 4096];
                    let header_end = loop {
                        let Ok(n) = socket.read(&mut chunk).await else {
                            return;
                        };
                        if n == 0 {
                            return;
                        }
                        buf.extend_from_slice(&chunk[..n]);
                        if let Some(pos) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
                            break pos + 4;
                        }
                    };
                    let head = String::from_utf8_lossy(&buf[..header_end]).to_string();
                    let mut lines = head.split("\r\n");
                    let req_line = lines.next().unwrap_or("");
                    let mut parts = req_line.split_whitespace();
                    let method = parts.next().unwrap_or("").to_string();
                    let path = parts.next().unwrap_or("").to_string();
                    let mut content_len = 0usize;
                    let mut auth = None;
                    for line in lines {
                        if let Some((k, v)) = line.split_once(':') {
                            let kl = k.trim().to_ascii_lowercase();
                            if kl == "content-length" {
                                content_len = v.trim().parse().unwrap_or(0);
                            } else if kl == "authorization" {
                                auth = Some(v.trim().to_string());
                            }
                        }
                    }
                    let mut body = buf[header_end..].to_vec();
                    while body.len() < content_len {
                        let Ok(n) = socket.read(&mut chunk).await else {
                            return;
                        };
                        if n == 0 {
                            break;
                        }
                        body.extend_from_slice(&chunk[..n]);
                    }
                    let body_str = String::from_utf8_lossy(&body[..content_len.min(body.len())]).to_string();
                    let (status, resp_body, extra_headers) = handler(method, path, auth, body_str);
                    let reason = match status {
                        200 => "OK",
                        201 => "Created",
                        301 => "Moved Permanently",
                        302 => "Found",
                        307 => "Temporary Redirect",
                        401 => "Unauthorized",
                        404 => "Not Found",
                        409 => "Conflict",
                        410 => "Gone",
                        _ => "Error",
                    };
                    let mut resp = format!(
                        "HTTP/1.1 {status} {reason}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n",
                        resp_body.len()
                    );
                    for (k, v) in extra_headers {
                        resp.push_str(&format!("{k}: {v}\r\n"));
                    }
                    resp.push_str("\r\n");
                    resp.push_str(&resp_body);
                    let _ = socket.write_all(resp.as_bytes()).await;
                });
            }
        });
        (format!("http://127.0.0.1:{}", addr.port()), handle)
    }

    #[tokio::test]
    async fn register_201_restart_409_reuses_credential_and_never_leaks_token() {
        let token = make_token(0x42);
        let token_for_srv = token.clone();
        let req_count = Arc::new(AtomicUsize::new(0));
        let req_count_srv = Arc::clone(&req_count);
        let (origin, srv) = spawn_http_mock(move |method, path, _auth, body| {
            assert_eq!(method, "POST");
            assert_eq!(path, "/api/v1/spaces");
            let parsed: serde_json::Value = serde_json::from_str(&body).unwrap();
            let sid = parsed["spaceId"].as_str().unwrap();
            let n = req_count_srv.fetch_add(1, Ordering::SeqCst);
            if n == 0 {
                (
                    201,
                    serde_json::json!({ "spaceId": sid, "hostToken": token_for_srv }).to_string(),
                    vec![],
                )
            } else {
                (
                    409,
                    serde_json::json!({ "error": "SPACE_EXISTS" }).to_string(),
                    vec![],
                )
            }
        })
        .await;

        let dir = tempfile::tempdir().unwrap();
        let secrets = Arc::new(MockSecretStore::default());
        let key_store = SecretStoreSpaceKeyStore::new(secrets.clone());
        let org = SpaceDeviceIdentity::generate().unwrap();
        let store = SharedSpaceStore::open(dir.path()).unwrap();
        let access = SharedSpaceAccessController::new(&store);
        let created = access
            .create_space(
                "Persist Room",
                SpaceMode::Board,
                &org,
                "Host",
                Some("Windows"),
                Some(86_400),
                Some(&origin),
                1_000,
            )
            .unwrap();
        let space_id = created.document.space.space_id.clone();
        let client = host_http_client().unwrap();

        let first = register_space(
            &client,
            &store,
            &org,
            &key_store,
            &created.invite_link,
            &origin,
            1_001,
        )
        .await
        .unwrap();
        assert_eq!(first, HostRegistrationOutcome::Created);
        assert_eq!(secrets.save_calls.load(Ordering::SeqCst), 1);

        // Verify token is NOT written to any JSON file under the store directory.
        for entry in [
            dir.path().join("spaces").join(format!("{space_id}.json")),
            dir.path().join("store-meta.json"),
        ] {
            let content = std::fs::read_to_string(entry).unwrap();
            assert!(!content.contains(&token));
        }

        // Verify Debug formatting redacts token.
        let stored = key_store.load_host_credential(&space_id).unwrap().unwrap();
        let debug_str = format!("{stored:?}");
        assert!(!debug_str.contains(&token));
        assert!(debug_str.contains("[REDACTED]"));

        // Simulated restart: reopen SharedSpaceStore with the same SecretStore.
        let reopened = SharedSpaceStore::open(dir.path()).unwrap();
        let rotated = SharedSpaceAccessController::new(&reopened)
            .rotate_invite(&space_id, &org.device_id, Some(&origin), 2_000)
            .unwrap();
        let second = register_space(
            &client,
            &reopened,
            &org,
            &key_store,
            &rotated,
            &origin,
            2_001,
        )
        .await
        .unwrap();
        assert_eq!(second, HostRegistrationOutcome::ExistingWithCredential);
        assert_eq!(secrets.save_calls.load(Ordering::SeqCst), 1);

        assert_eq!(
            inspect_host_credential(&reopened, &org, &key_store, &space_id, &origin),
            HostCredentialStatus::Available
        );

        let nonce = "a".repeat(64);
        let proof = compute_host_auth_proof(
            &reopened,
            &org,
            &key_store,
            &rotated,
            &origin,
            &nonce,
            2_002,
        )
        .unwrap();
        let expected_proof = stored.host_auth_proof(&nonce).unwrap();
        assert_eq!(proof, expected_proof);

        srv.abort();
    }

    #[tokio::test]
    async fn conflict_without_key_and_store_unavailable_are_distinct() {
        let (origin, srv) = spawn_http_mock(|_m, _p, _a, _b| {
            (409, serde_json::json!({ "error": "SPACE_EXISTS" }).to_string(), vec![])
        })
        .await;
        let dir = tempfile::tempdir().unwrap();
        let secrets = Arc::new(MockSecretStore::default());
        let key_store = SecretStoreSpaceKeyStore::new(secrets.clone());
        let org = SpaceDeviceIdentity::generate().unwrap();
        let store = SharedSpaceStore::open(dir.path()).unwrap();
        let created = SharedSpaceAccessController::new(&store)
            .create_space("Legacy Room", SpaceMode::Folder, &org, "Host", None, None, Some(&origin), 1_000)
            .unwrap();
        let space_id = created.document.space.space_id.clone();
        let client = host_http_client().unwrap();

        // Missing key: 409 succeeds as ExistingWithoutCredential, does NOT write to store.
        let outcome = register_space(&client, &store, &org, &key_store, &created.invite_link, &origin, 1_001)
            .await
            .unwrap();
        assert_eq!(outcome, HostRegistrationOutcome::ExistingWithoutCredential);
        assert_eq!(secrets.save_calls.load(Ordering::SeqCst), 0);
        assert_eq!(
            inspect_host_credential(&store, &org, &key_store, &space_id, &origin),
            HostCredentialStatus::UnmanagedRemote
        );
        assert_eq!(
            compute_host_auth_proof(&store, &org, &key_store, &created.invite_link, &origin, &"b".repeat(64), 1_002)
                .unwrap_err(),
            HostControlError::CredentialMissing
        );

        // Unavailable secret store is strictly distinct from missing key.
        secrets.fail_all.store(true, Ordering::SeqCst);
        assert_eq!(
            inspect_host_credential(&store, &org, &key_store, &space_id, &origin),
            HostCredentialStatus::StoreUnavailable
        );
        assert_eq!(
            register_space(&client, &store, &org, &key_store, &created.invite_link, &origin, 1_003)
                .await
                .unwrap_err(),
            HostControlError::SecretStoreUnavailable
        );
        assert_eq!(
            compute_host_auth_proof(&store, &org, &key_store, &created.invite_link, &origin, &"b".repeat(64), 1_004)
                .unwrap_err(),
            HostControlError::SecretStoreUnavailable
        );

        srv.abort();
    }

    #[tokio::test]
    async fn register_201_fails_without_fallback_if_secret_store_unavailable() {
        let token = make_token(0x77);
        let (origin, srv) = spawn_http_mock(move |_m, _p, _a, body| {
            let parsed: serde_json::Value = serde_json::from_str(&body).unwrap();
            (
                201,
                serde_json::json!({ "spaceId": parsed["spaceId"], "hostToken": token }).to_string(),
                vec![],
            )
        })
        .await;
        let dir = tempfile::tempdir().unwrap();
        let secrets = Arc::new(MockSecretStore::default());
        secrets.fail_all.store(true, Ordering::SeqCst);
        let key_store = SecretStoreSpaceKeyStore::new(secrets.clone());
        let org = SpaceDeviceIdentity::generate().unwrap();
        let store = SharedSpaceStore::open(dir.path()).unwrap();
        let created = SharedSpaceAccessController::new(&store)
            .create_space("No Fallback", SpaceMode::Folder, &org, "Host", None, None, Some(&origin), 1_000)
            .unwrap();
        let client = host_http_client().unwrap();

        let err = register_space(&client, &store, &org, &key_store, &created.invite_link, &origin, 1_001)
            .await
            .unwrap_err();
        assert_eq!(err, HostControlError::SecretStoreUnavailable);
        assert!(!err.to_string().contains(&make_token(0x77)));
        assert!(secrets.entries.lock().unwrap().is_empty());

        srv.abort();
    }

    #[tokio::test]
    async fn rejects_wrong_owner_wrong_origin_and_http_redirects() {
        let redirect_hit = Arc::new(AtomicUsize::new(0));
        let redirect_hit_srv = Arc::clone(&redirect_hit);
        let (redirect_target, target_srv) = spawn_http_mock(move |_m, _p, _a, _b| {
            redirect_hit_srv.fetch_add(1, Ordering::SeqCst);
            (200, serde_json::json!({ "state": "paused" }).to_string(), vec![])
        })
        .await;
        let target_loc = format!("{redirect_target}/steal");
        let (origin, srv) = spawn_http_mock(move |_m, _p, _a, _b| {
            (302, String::new(), vec![("Location".into(), target_loc.clone())])
        })
        .await;

        let dir = tempfile::tempdir().unwrap();
        let secrets = Arc::new(MockSecretStore::default());
        let key_store = SecretStoreSpaceKeyStore::new(secrets.clone());
        let org = SpaceDeviceIdentity::generate().unwrap();
        let other = SpaceDeviceIdentity::generate().unwrap();
        let store = SharedSpaceStore::open(dir.path()).unwrap();
        let created = SharedSpaceAccessController::new(&store)
            .create_space("Guard Room", SpaceMode::Folder, &org, "Host", None, None, Some(&origin), 1_000)
            .unwrap();
        let space_id = created.document.space.space_id.clone();
        let client = host_http_client().unwrap();

        // Wrong owner rejected on inspect and register.
        assert_eq!(
            inspect_host_credential(&store, &other, &key_store, &space_id, &origin),
            HostCredentialStatus::OwnerMismatch
        );
        assert_eq!(
            register_space(&client, &store, &other, &key_store, &created.invite_link, &origin, 1_001)
                .await
                .unwrap_err(),
            HostControlError::Unauthorized
        );

        // Wrong origin rejected.
        assert_eq!(
            register_space(
                &client,
                &store,
                &org,
                &key_store,
                &created.invite_link,
                "https://evil.example",
                1_001,
            )
            .await
            .unwrap_err(),
            HostControlError::OriginMismatch
        );

        // Redirect blocked on register and control without hitting Location target.
        assert_eq!(
            register_space(&client, &store, &org, &key_store, &created.invite_link, &origin, 1_001)
                .await
                .unwrap_err(),
            HostControlError::RedirectBlocked
        );
        let cred = SpaceHostCredential {
            origin: origin.clone(),
            space_id: space_id.clone(),
            organizer_device_id: org.device_id.clone(),
            token: make_token(0x55),
        };
        assert_eq!(
            control_space_remote(&client, &cred, &origin, SpaceControlAction::Pause)
                .await
                .unwrap_err(),
            HostControlError::RedirectBlocked
        );
        assert_eq!(redirect_hit.load(Ordering::SeqCst), 0);

        // Credential bound to wrong owner or wrong origin rejected.
        let bad_owner_cred = SpaceHostCredential {
            origin: origin.clone(),
            space_id: space_id.clone(),
            organizer_device_id: other.device_id.clone(),
            token: make_token(0x55),
        };
        key_store.save_host_credential(&bad_owner_cred).unwrap();
        assert_eq!(
            inspect_host_credential(&store, &org, &key_store, &space_id, &origin),
            HostCredentialStatus::OwnerMismatch
        );
        assert_eq!(
            compute_host_auth_proof(&store, &org, &key_store, &created.invite_link, &origin, &"c".repeat(64), 1_002)
                .unwrap_err(),
            HostControlError::OwnerMismatch
        );

        let bad_origin_cred = SpaceHostCredential {
            origin: "https://other.example".into(),
            space_id: space_id.clone(),
            organizer_device_id: org.device_id.clone(),
            token: make_token(0x55),
        };
        key_store.save_host_credential(&bad_origin_cred).unwrap();
        assert_eq!(
            inspect_host_credential(&store, &org, &key_store, &space_id, &origin),
            HostCredentialStatus::OriginMismatch
        );
        assert_eq!(
            control_space_remote(&client, &bad_origin_cred, &origin, SpaceControlAction::Pause)
                .await
                .unwrap_err(),
            HostControlError::OriginMismatch
        );

        // Non-canonical token rejected by validate.
        assert_eq!(
            SpaceHostCredential {
                origin,
                space_id,
                organizer_device_id: org.device_id,
                token: "not-a-valid-token".into(),
            }
            .host_auth_proof(&"d".repeat(64))
            .unwrap_err(),
            SpaceCryptoError::InvalidHostToken
        );

        srv.abort();
        target_srv.abort();
    }

    #[tokio::test]
    async fn control_rejects_network_errors_and_does_not_leak_bearer_token() {
        let token = make_token(0x99);
        let cred = SpaceHostCredential {
            origin: "http://127.0.0.1:1".into(),
            space_id: "space-unreachable-1".into(),
            organizer_device_id: "org-device-1".into(),
            token: token.clone(),
        };
        let client = host_http_client().unwrap();
        let err = control_space_remote(
            &client,
            &cred,
            "http://127.0.0.1:1",
            SpaceControlAction::Pause,
        )
        .await
        .unwrap_err();
        assert_eq!(err, HostControlError::NetworkError);
        assert!(!err.to_string().contains(&token));
    }

    // --- Commit 2: Organizer lifecycle actions (pause, reopen, save, delete, fault recovery) ---

    use downdone_core::spaces::{
        host::{execute_lifecycle_action, LifecycleExecutionScope},
        MembershipStatus, SpaceRole, SpaceState,
    };

    async fn spawn_drop_once_mock(
        apply_pause: Arc<AtomicBool>,
        hits: Arc<AtomicUsize>,
    ) -> (String, tokio::task::JoinHandle<()>) {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let handle = tokio::spawn(async move {
            loop {
                let Ok((mut socket, _)) = listener.accept().await else {
                    break;
                };
                let apply_pause = Arc::clone(&apply_pause);
                let hits = Arc::clone(&hits);
                tokio::spawn(async move {
                    let mut buf = [0u8; 4096];
                    let _ = socket.read(&mut buf).await;
                    let n = hits.fetch_add(1, Ordering::SeqCst);
                    if n == 0 {
                        // Server applies pause, then drops connection before responding.
                        apply_pause.store(true, Ordering::SeqCst);
                        drop(socket);
                        return;
                    }
                    let body = serde_json::json!({ "state": "paused", "expiresAtMs": null }).to_string();
                    let resp = format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                        body.len()
                    );
                    let _ = socket.write_all(resp.as_bytes()).await;
                });
            }
        });
        (format!("http://127.0.0.1:{}", addr.port()), handle)
    }

    fn setup_board_with_members(
        origin: &str,
        now_ms: i64,
    ) -> (
        tempfile::TempDir,
        SharedSpaceStore,
        SpaceDeviceIdentity,
        SpaceDeviceIdentity,
        SpaceDeviceIdentity,
        String,
        downdone_core::spaces::SharedSpaceInviteLink,
    ) {
        let dir = tempfile::tempdir().unwrap();
        let store = SharedSpaceStore::open(dir.path()).unwrap();
        let org = SpaceDeviceIdentity::generate().unwrap();
        let perm = SpaceDeviceIdentity::generate().unwrap();
        let guest = SpaceDeviceIdentity::generate().unwrap();
        let access = SharedSpaceAccessController::new(&store);
        let created = access
            .create_space(
                "Board Life",
                SpaceMode::Board,
                &org,
                "Organizer",
                Some("Windows"),
                Some(86_400),
                Some(origin),
                now_ms,
            )
            .unwrap();
        let sid = created.document.space.space_id.clone();
        let inv = created.invite_link.clone();
        access.set_manual_approval(&sid, &org.device_id, true, now_ms + 1).unwrap();
        for (dev, is_guest) in [(&perm, false), (&guest, true)] {
            access
                .submit_join_request(
                    &sid,
                    &inv.invite_id,
                    Some(&inv.invite_secret_hash_hex()),
                    &dev.device_id,
                    &dev.public_key_b64(),
                    if is_guest { "Temp Guest" } else { "Perm Member" },
                    None,
                    is_guest,
                    now_ms + 2,
                )
                .unwrap();
            access
                .admit_pending_member(&sid, &org.device_id, &dev.device_id, SpaceRole::Member, now_ms + 3)
                .unwrap();
        }
        (dir, store, org, perm, guest, sid, inv)
    }

    #[tokio::test]
    async fn pause_save_on_pause_restart_reopen_and_delete_full_lifecycle() {
        #[derive(Clone)]
        struct RoomSim {
            token: String,
            state: String,
            expires_at_ms: Option<i64>,
            deleted: bool,
        }
        let token = make_token(0x31);
        let sim = Arc::new(Mutex::new(HashMap::<String, RoomSim>::new()));
        let sim_srv = Arc::clone(&sim);
        let token_srv = token.clone();
        let auth_seen = Arc::new(Mutex::new(Vec::<Option<String>>::new()));
        let auth_seen_srv = Arc::clone(&auth_seen);

        let (origin, srv) = spawn_http_mock(move |method, path, auth, body| {
            let mut rooms = sim_srv.lock().unwrap();
            if method == "POST" && path == "/api/v1/spaces" {
                let parsed: serde_json::Value = serde_json::from_str(&body).unwrap();
                let sid = parsed["spaceId"].as_str().unwrap().to_string();
                let exp = parsed["expiresAtMs"].as_i64();
                rooms.insert(
                    sid.clone(),
                    RoomSim {
                        token: token_srv.clone(),
                        state: "active".into(),
                        expires_at_ms: exp,
                        deleted: false,
                    },
                );
                return (
                    201,
                    serde_json::json!({ "spaceId": sid, "hostToken": token_srv }).to_string(),
                    vec![],
                );
            }
            auth_seen_srv.lock().unwrap().push(auth.clone());
            let rest = path.strip_prefix("/api/v1/spaces/").unwrap_or("");
            let (sid, action) = match rest.split_once('/') {
                Some((s, a)) => (s, a),
                None => (rest, "delete"),
            };
            let Some(room) = rooms.get_mut(sid) else {
                return (404, serde_json::json!({ "error": "SPACE_NOT_FOUND" }).to_string(), vec![]);
            };
            if room.deleted {
                if action == "delete" {
                    return (200, serde_json::json!({ "ok": true, "state": "closed" }).to_string(), vec![]);
                }
                return (410, serde_json::json!({ "error": "SPACE_CLOSED" }).to_string(), vec![]);
            }
            if auth.as_deref() != Some(&format!("Bearer {}", room.token)) {
                return (401, serde_json::json!({ "error": "UNAUTHORIZED" }).to_string(), vec![]);
            }
            match action {
                "pause" => {
                    room.state = "paused".into();
                    (200, serde_json::json!({ "state": "paused", "expiresAtMs": room.expires_at_ms }).to_string(), vec![])
                }
                "reopen" => {
                    room.state = "active".into();
                    (200, serde_json::json!({ "state": "active", "expiresAtMs": room.expires_at_ms }).to_string(), vec![])
                }
                "save" => {
                    room.expires_at_ms = None;
                    (200, serde_json::json!({ "state": room.state, "expiresAtMs": null }).to_string(), vec![])
                }
                "delete" => {
                    room.deleted = true;
                    (200, serde_json::json!({ "ok": true, "state": "closed" }).to_string(), vec![])
                }
                _ => (404, serde_json::json!({ "error": "NOT_FOUND" }).to_string(), vec![]),
            }
        })
        .await;

        let now = 1_765_700_000_000i64;
        let (dir, store, org, perm, guest, sid, inv) = setup_board_with_members(&origin, now);
        let original_expiry = store.load_space_document(&sid).unwrap().unwrap().space.expires_at_ms;
        let original_file = dir.path().join("original-user-file.txt");
        std::fs::write(&original_file, b"keep my bytes").unwrap();

        let secrets = Arc::new(MockSecretStore::default());
        let key_store = SecretStoreSpaceKeyStore::new(secrets.clone());
        let client = host_http_client().unwrap();

        // Register room (201)
        assert_eq!(
            register_space(&client, &store, &org, &key_store, &inv, &origin, now + 10)
                .await
                .unwrap(),
            HostRegistrationOutcome::Created
        );

        // Non-organizer rejected on all lifecycle actions.
        let other = SpaceDeviceIdentity::generate().unwrap();
        for action in [
            SpaceControlAction::Pause,
            SpaceControlAction::Reopen,
            SpaceControlAction::Save,
            SpaceControlAction::Delete,
        ] {
            assert_eq!(
                execute_lifecycle_action(
                    &client, &store, &other, &key_store, &sid, &origin, action, &[], None, now + 15
                )
                .await
                .unwrap_err(),
                HostControlError::Unauthorized
            );
        }

        // Pause
        let paused = execute_lifecycle_action(
            &client, &store, &org, &key_store, &sid, &origin, SpaceControlAction::Pause, &[], None, now + 20
        )
        .await
        .unwrap();
        assert_eq!(paused.scope, LifecycleExecutionScope::Remote);
        assert!(paused.server_confirmed);
        assert_eq!(paused.state, SpaceState::Paused);
        let doc_paused = store.load_space_document(&sid).unwrap().unwrap();
        assert_eq!(doc_paused.space.state, SpaceState::Paused);
        assert_eq!(doc_paused.space.expires_at_ms, original_expiry);
        assert!(doc_paused.space.manual_approval);
        assert!(doc_paused.invites.iter().all(|i| i.revoked));
        assert_eq!(
            doc_paused.members.iter().find(|m| m.device_id == perm.device_id).unwrap().status,
            MembershipStatus::Approved
        );
        assert_eq!(
            doc_paused.members.iter().find(|m| m.device_id == guest.device_id).unwrap().status,
            MembershipStatus::Revoked
        );

        // Save while paused -> removes expiry, converts to Folder, keeps Paused!
        let saved = execute_lifecycle_action(
            &client, &store, &org, &key_store, &sid, &origin, SpaceControlAction::Save, &[], None, now + 30
        )
        .await
        .unwrap();
        assert!(saved.converted_from_board);
        assert_eq!(saved.state, SpaceState::Paused);
        let doc_saved = store.load_space_document(&sid).unwrap().unwrap();
        assert_eq!(doc_saved.space.mode, SpaceMode::Folder);
        assert_eq!(doc_saved.space.expires_at_ms, None);
        assert_eq!(doc_saved.space.state, SpaceState::Paused);

        // Simulated restart (new SharedSpaceStore, same SecretStore) -> Reopen
        let reopened_store = SharedSpaceStore::open(dir.path()).unwrap();
        let reopened = execute_lifecycle_action(
            &client, &reopened_store, &org, &key_store, &sid, &origin, SpaceControlAction::Reopen, &[], None, now + 40
        )
        .await
        .unwrap();
        assert_eq!(reopened.state, SpaceState::Active);
        assert!(reopened.server_confirmed);
        let new_inv = SharedSpaceAccessController::new(&reopened_store)
            .rotate_invite(&sid, &org.device_id, Some(&origin), now + 41)
            .unwrap();
        let proof = compute_host_auth_proof(
            &reopened_store, &org, &key_store, &new_inv, &origin, &"e".repeat(64), now + 42
        )
        .unwrap();
        assert_eq!(proof.len(), 64);

        // Delete permanently -> local tombstone written, credential removed, original file untouched.
        let deleted = execute_lifecycle_action(
            &client, &reopened_store, &org, &key_store, &sid, &origin, SpaceControlAction::Delete, &[], Some("Done".into()), now + 50
        )
        .await
        .unwrap();
        assert_eq!(deleted.state, SpaceState::Closed);
        assert!(deleted.server_confirmed);
        assert!(reopened_store.is_closed_space(&sid).unwrap());
        assert!(reopened_store.load_space_document(&sid).unwrap().is_none());
        assert!(key_store.load_host_credential(&sid).unwrap().is_none());
        assert_eq!(std::fs::read(&original_file).unwrap(), b"keep my bytes");

        // Closed space cannot be reopened.
        assert_eq!(
            execute_lifecycle_action(
                &client, &reopened_store, &org, &key_store, &sid, &origin, SpaceControlAction::Reopen, &[], None, now + 60
            )
            .await
            .unwrap_err(),
            HostControlError::SpaceClosed
        );

        // Every control request used Bearer token.
        assert!(auth_seen
            .lock()
            .unwrap()
            .iter()
            .all(|h| h.as_deref() == Some(&format!("Bearer {token}"))));

        srv.abort();
    }

    #[tokio::test]
    async fn lost_response_retry_and_404_reopen_vs_other_actions_and_errors() {
        // 1) Lost response on pause -> NetworkError -> local stays Active -> retry succeeds!
        let apply_pause = Arc::new(AtomicBool::new(false));
        let hits = Arc::new(AtomicUsize::new(0));
        let (drop_origin, drop_srv) = spawn_drop_once_mock(Arc::clone(&apply_pause), Arc::clone(&hits)).await;
        let now = 1_765_700_000_000i64;
        let (_dir, store, org, _perm, _guest, sid, _inv) = setup_board_with_members(&drop_origin, now);
        let secrets = Arc::new(MockSecretStore::default());
        let key_store = SecretStoreSpaceKeyStore::new(secrets.clone());
        key_store
            .save_host_credential(&SpaceHostCredential {
                origin: drop_origin.clone(),
                space_id: sid.clone(),
                organizer_device_id: org.device_id.clone(),
                token: make_token(0x61),
            })
            .unwrap();
        let client = host_http_client().unwrap();

        assert_eq!(
            execute_lifecycle_action(
                &client, &store, &org, &key_store, &sid, &drop_origin, SpaceControlAction::Pause, &[], None, now + 10
            )
            .await
            .unwrap_err(),
            HostControlError::NetworkError
        );
        assert!(apply_pause.load(Ordering::SeqCst));
        assert_eq!(store.load_space_document(&sid).unwrap().unwrap().space.state, SpaceState::Active);

        let retried = execute_lifecycle_action(
            &client, &store, &org, &key_store, &sid, &drop_origin, SpaceControlAction::Pause, &[], None, now + 20
        )
        .await
        .unwrap();
        assert_eq!(retried.state, SpaceState::Paused);
        assert_eq!(store.load_space_document(&sid).unwrap().unwrap().space.state, SpaceState::Paused);
        drop_srv.abort();

        // 2) 404 SPACE_NOT_FOUND: pause/save/delete refuse without recreating; reopen republishes with original expiry!
        let register_hits = Arc::new(AtomicUsize::new(0));
        let register_hits_srv = Arc::clone(&register_hits);
        let expiry_seen = Arc::new(Mutex::new(None::<i64>));
        let expiry_seen_srv = Arc::clone(&expiry_seen);
        let next_status = Arc::new(Mutex::new((404u16, "SPACE_NOT_FOUND".to_string())));
        let next_status_srv = Arc::clone(&next_status);
        let new_token = make_token(0x62);
        let new_token_srv = new_token.clone();
        let (origin, srv) = spawn_http_mock(move |method, path, _auth, body| {
            if method == "POST" && path == "/api/v1/spaces" {
                register_hits_srv.fetch_add(1, Ordering::SeqCst);
                let parsed: serde_json::Value = serde_json::from_str(&body).unwrap();
                *expiry_seen_srv.lock().unwrap() = parsed["expiresAtMs"].as_i64();
                return (
                    201,
                    serde_json::json!({ "spaceId": parsed["spaceId"], "hostToken": new_token_srv }).to_string(),
                    vec![],
                );
            }
            let (st, code) = next_status_srv.lock().unwrap().clone();
            (st, serde_json::json!({ "error": code }).to_string(), vec![])
        })
        .await;

        let (_dir2, store2, org2, _p2, _g2, sid2, _inv2) = setup_board_with_members(&origin, now);
        let expected_expiry = store2.load_space_document(&sid2).unwrap().unwrap().space.expires_at_ms;
        let secrets2 = Arc::new(MockSecretStore::default());
        let ks2 = SecretStoreSpaceKeyStore::new(secrets2.clone());
        ks2.save_host_credential(&SpaceHostCredential {
            origin: origin.clone(),
            space_id: sid2.clone(),
            organizer_device_id: org2.device_id.clone(),
            token: make_token(0x63),
        })
        .unwrap();

        // pause, save, delete on 404 do not recreate room or mutate local store.
        for action in [SpaceControlAction::Pause, SpaceControlAction::Save, SpaceControlAction::Delete] {
            assert_eq!(
                execute_lifecycle_action(
                    &client, &store2, &org2, &ks2, &sid2, &origin, action, &[], None, now + 10
                )
                .await
                .unwrap_err(),
                HostControlError::RoomNotFound
            );
        }
        assert_eq!(register_hits.load(Ordering::SeqCst), 0);

        // 401, 410 SPACE_CLOSED, 410 SPACE_EXPIRED do not recreate room or mutate local store.
        for (st, code, expected) in [
            (401, "UNAUTHORIZED", HostControlError::Unauthorized),
            (410, "SPACE_CLOSED", HostControlError::SpaceClosed),
            (410, "SPACE_EXPIRED", HostControlError::SpaceExpired),
        ] {
            *next_status.lock().unwrap() = (st, code.into());
            assert_eq!(
                execute_lifecycle_action(
                    &client, &store2, &org2, &ks2, &sid2, &origin, SpaceControlAction::Reopen, &[], None, now + 11
                )
                .await
                .unwrap_err(),
                expected
            );
        }
        assert_eq!(register_hits.load(Ordering::SeqCst), 0);

        // Pause locally, then Reopen on 404 republishes preserving original expiry.
        SharedSpaceAccessController::new(&store2).pause_space(&sid2, &org2.device_id, now + 12).unwrap();
        *next_status.lock().unwrap() = (404, "SPACE_NOT_FOUND".into());
        let reopened = execute_lifecycle_action(
            &client, &store2, &org2, &ks2, &sid2, &origin, SpaceControlAction::Reopen, &[], None, now + 13
        )
        .await
        .unwrap();
        assert_eq!(reopened.state, SpaceState::Active);
        assert_eq!(register_hits.load(Ordering::SeqCst), 1);
        assert_eq!(*expiry_seen.lock().unwrap(), expected_expiry);
        assert_eq!(ks2.load_host_credential(&sid2).unwrap().unwrap().token, new_token);

        // Expired board refuses pause/reopen/save with zero HTTP calls; delete still allowed.
        let exp_time = expected_expiry.unwrap() + 1;
        let before_regs = register_hits.load(Ordering::SeqCst);
        for action in [SpaceControlAction::Pause, SpaceControlAction::Reopen, SpaceControlAction::Save] {
            assert_eq!(
                execute_lifecycle_action(
                    &client, &store2, &org2, &ks2, &sid2, &origin, action, &[], None, exp_time
                )
                .await
                .unwrap_err(),
                HostControlError::SpaceExpired
            );
        }
        assert_eq!(register_hits.load(Ordering::SeqCst), before_regs);
        srv.abort();
    }

    #[tokio::test]
    async fn local_board_and_unmanaged_remote_room_semantics() {
        let now = 1_765_700_000_000i64;
        let (dir, store, org, _perm, _guest, sid, _inv) =
            setup_board_with_members("https://dd.denbych.com", now);
        let secrets = Arc::new(MockSecretStore::default());
        let key_store = SecretStoreSpaceKeyStore::new(secrets);
        let client = host_http_client().unwrap();

        // Persisted unmanaged remote registration refuses lifecycle mutation without key.
        store
            .set_remote_registration(
                &sid,
                downdone_core::spaces::SpaceRemoteRegistration {
                    origin: "https://dd.denbych.com".into(),
                    organizer_device_id: org.device_id.clone(),
                    state: downdone_core::spaces::SpaceRemoteRegistrationState::Registered,
                },
            )
            .unwrap();
        assert_eq!(
            execute_lifecycle_action(
                &client,
                &store,
                &org,
                &key_store,
                &sid,
                "https://dd.denbych.com",
                SpaceControlAction::Pause,
                &[],
                None,
                now + 10,
            )
            .await
            .unwrap_err(),
            HostControlError::CredentialMissing
        );
        assert_eq!(store.load_space_document(&sid).unwrap().unwrap().space.state, SpaceState::Active);

        // Brand-new purely local board works without network calls across restart.
        let (_local_dir, local_store, local_org, _lp, _lg, local_sid, _linv) =
            setup_board_with_members("https://dd.denbych.com", now);
        assert_eq!(
            inspect_host_credential(&local_store, &local_org, &key_store, &local_sid, "https://dd.denbych.com"),
            HostCredentialStatus::Missing
        );
        let p = execute_lifecycle_action(
            &client,
            &local_store,
            &local_org,
            &key_store,
            &local_sid,
            "https://dd.denbych.com",
            SpaceControlAction::Pause,
            &[],
            None,
            now + 11,
        )
        .await
        .unwrap();
        assert_eq!(p.scope, LifecycleExecutionScope::Local);
        assert!(!p.server_confirmed);
        assert_eq!(p.state, SpaceState::Paused);

        let s = execute_lifecycle_action(
            &client,
            &local_store,
            &local_org,
            &key_store,
            &local_sid,
            "https://dd.denbych.com",
            SpaceControlAction::Save,
            &[],
            None,
            now + 12,
        )
        .await
        .unwrap();
        assert_eq!(s.state, SpaceState::Paused);
        assert!(s.converted_from_board);

        let r = execute_lifecycle_action(
            &client,
            &local_store,
            &local_org,
            &key_store,
            &local_sid,
            "https://dd.denbych.com",
            SpaceControlAction::Reopen,
            &[],
            None,
            now + 13,
        )
        .await
        .unwrap();
        assert_eq!(r.state, SpaceState::Active);

        let d = execute_lifecycle_action(
            &client,
            &local_store,
            &local_org,
            &key_store,
            &local_sid,
            "https://dd.denbych.com",
            SpaceControlAction::Delete,
            &[],
            None,
            now + 14,
        )
        .await
        .unwrap();
        assert_eq!(d.state, SpaceState::Closed);
        assert!(local_store.is_closed_space(&local_sid).unwrap());
        drop(dir);
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn disk_error_after_server_200_returns_local_persist_failed_and_preserves_credential() {
        use std::os::unix::fs::PermissionsExt;
        let (origin, srv) = spawn_http_mock(|method, path, _auth, _body| {
            if method == "DELETE" {
                (200, serde_json::json!({ "ok": true, "state": "closed" }).to_string(), vec![])
            } else if path.ends_with("/pause") {
                (200, serde_json::json!({ "state": "paused", "expiresAtMs": null }).to_string(), vec![])
            } else {
                (200, serde_json::json!({ "state": "paused", "expiresAtMs": null }).to_string(), vec![])
            }
        })
        .await;
        let now = 1_765_700_000_000i64;
        let (dir, store, org, _p, _g, sid, _inv) = setup_board_with_members(&origin, now);
        let secrets = Arc::new(MockSecretStore::default());
        let key_store = SecretStoreSpaceKeyStore::new(secrets);
        key_store
            .save_host_credential(&SpaceHostCredential {
                origin: origin.clone(),
                space_id: sid.clone(),
                organizer_device_id: org.device_id.clone(),
                token: make_token(0x88),
            })
            .unwrap();
        let client = host_http_client().unwrap();
        let spaces_dir = dir.path().join("spaces");
        let orig_perms = std::fs::metadata(&spaces_dir).unwrap().permissions();
        let mut ro_perms = orig_perms.clone();
        ro_perms.set_mode(0o500);
        std::fs::set_permissions(&spaces_dir, ro_perms).unwrap();

        let err = execute_lifecycle_action(
            &client, &store, &org, &key_store, &sid, &origin, SpaceControlAction::Pause, &[], None, now + 10
        )
        .await;
        std::fs::set_permissions(&spaces_dir, orig_perms.clone()).unwrap();

        // On non-root Unix, read-only dir blocks save/delete -> LocalPersistFailed & credential preserved.
        if err.is_err() {
            assert_eq!(err.unwrap_err(), HostControlError::LocalPersistFailed);
            assert!(key_store.load_host_credential(&sid).unwrap().is_some());

            // Retry Pause after restoring permissions succeeds.
            assert_eq!(
                execute_lifecycle_action(
                    &client, &store, &org, &key_store, &sid, &origin, SpaceControlAction::Pause, &[], None, now + 20
                )
                .await
                .unwrap()
                .state,
                SpaceState::Paused
            );

            // Now test partial Delete failure (tombstone written, doc delete fails) and idempotent retry.
            let mut ro_perms2 = orig_perms.clone();
            ro_perms2.set_mode(0o500);
            std::fs::set_permissions(&spaces_dir, ro_perms2).unwrap();
            let del_err = execute_lifecycle_action(
                &client, &store, &org, &key_store, &sid, &origin, SpaceControlAction::Delete, &[], None, now + 21
            )
            .await;
            std::fs::set_permissions(&spaces_dir, orig_perms).unwrap();
            assert_eq!(del_err.unwrap_err(), HostControlError::LocalPersistFailed);
            assert!(key_store.load_host_credential(&sid).unwrap().is_some());

            // Retry Delete completes local cleanup and only then removes credential.
            assert_eq!(
                execute_lifecycle_action(
                    &client, &store, &org, &key_store, &sid, &origin, SpaceControlAction::Delete, &[], None, now + 22
                )
                .await
                .unwrap()
                .state,
                SpaceState::Closed
            );
            assert!(store.load_space_document(&sid).unwrap().is_none());
            assert!(key_store.load_host_credential(&sid).unwrap().is_none());
        }
        srv.abort();
    }

    #[tokio::test]
    async fn defect1_repro_remote_room_without_key_blocks_local_mutation_after_restart() {
        let token = make_token(0x4a);
        let token_srv = token.clone();
        let next_mode = Arc::new(AtomicBool::new(false)); // false -> 409 SPACE_EXISTS, true -> 201 Created
        let next_mode_srv = Arc::clone(&next_mode);
        let (origin, srv) = spawn_http_mock(move |method, path, _auth, body| {
            assert_eq!(method, "POST");
            assert_eq!(path, "/api/v1/spaces");
            let parsed: serde_json::Value = serde_json::from_str(&body).unwrap();
            if next_mode_srv.load(Ordering::SeqCst) {
                (
                    201,
                    serde_json::json!({ "spaceId": parsed["spaceId"], "hostToken": token_srv }).to_string(),
                    vec![],
                )
            } else {
                (409, serde_json::json!({ "error": "SPACE_EXISTS" }).to_string(), vec![])
            }
        })
        .await;

        let now = 1_765_700_000_000i64;
        let client = host_http_client().unwrap();

        // Scenario 1: 409 SPACE_EXISTS without stored key -> restart (no register_space call!) -> must block!
        let (dir1, store1, org1, _p1, _g1, sid1, inv1) = setup_board_with_members(&origin, now);
        let secrets1 = Arc::new(MockSecretStore::default());
        let ks1 = SecretStoreSpaceKeyStore::new(secrets1);
        let out1 = register_space(&client, &store1, &org1, &ks1, &inv1, &origin, now + 10)
            .await
            .unwrap();
        assert_eq!(out1, HostRegistrationOutcome::ExistingWithoutCredential);
        drop(store1);

        let restarted1 = SharedSpaceStore::open(dir1.path()).unwrap();
        assert_eq!(
            inspect_host_credential(&restarted1, &org1, &ks1, &sid1, &origin),
            HostCredentialStatus::UnmanagedRemote
        );
        for action in [SpaceControlAction::Pause, SpaceControlAction::Save, SpaceControlAction::Delete] {
            let err = execute_lifecycle_action(
                &client,
                &restarted1,
                &org1,
                &ks1,
                &sid1,
                &origin,
                action,
                &[],
                None,
                now + 20,
            )
            .await
            .expect_err("registered remote room without key MUST NOT fall back to local mutation after restart");
            assert_eq!(err, HostControlError::CredentialMissing);
        }
        let doc1 = restarted1.load_space_document(&sid1).unwrap().unwrap();
        assert_eq!(doc1.space.state, SpaceState::Active);
        assert_eq!(doc1.space.mode, SpaceMode::Board);

        // Scenario 2: 201 Created -> key deleted from Credential Manager -> restart -> must block!
        next_mode.store(true, Ordering::SeqCst);
        let (dir2, store2, org2, _p2, _g2, sid2, inv2) = setup_board_with_members(&origin, now);
        let secrets2 = Arc::new(MockSecretStore::default());
        let ks2 = SecretStoreSpaceKeyStore::new(secrets2);
        let out2 = register_space(&client, &store2, &org2, &ks2, &inv2, &origin, now + 10)
            .await
            .unwrap();
        assert_eq!(out2, HostRegistrationOutcome::Created);
        ks2.delete_host_credential(&sid2).unwrap();
        drop(store2);

        let restarted2 = SharedSpaceStore::open(dir2.path()).unwrap();
        assert_eq!(
            inspect_host_credential(&restarted2, &org2, &ks2, &sid2, &origin),
            HostCredentialStatus::UnmanagedRemote
        );
        for action in [SpaceControlAction::Pause, SpaceControlAction::Save, SpaceControlAction::Delete] {
            let err = execute_lifecycle_action(
                &client,
                &restarted2,
                &org2,
                &ks2,
                &sid2,
                &origin,
                action,
                &[],
                None,
                now + 20,
            )
            .await
            .expect_err("201-registered room with lost key MUST NOT fall back to local mutation after restart");
            assert_eq!(err, HostControlError::CredentialMissing);
        }
        let doc2 = restarted2.load_space_document(&sid2).unwrap().unwrap();
        assert_eq!(doc2.space.state, SpaceState::Active);
        assert_eq!(doc2.space.mode, SpaceMode::Board);

        srv.abort();
    }

    #[tokio::test]
    async fn registration_uncertain_on_secret_store_failure_lost_response_and_prerequest_disk_failure() {
        let now = 1_765_700_000_000i64;
        let client = host_http_client().unwrap();

        // 1) 201 Created but SecretStore save fails -> PendingOrUncertain stays on disk, NO token leaked.
        let secret_token = make_token(0x2b);
        let secret_token_srv = secret_token.clone();
        let (ok_origin, ok_srv) = spawn_http_mock(move |_m, _p, _a, body| {
            let parsed: serde_json::Value = serde_json::from_str(&body).unwrap();
            (
                201,
                serde_json::json!({ "spaceId": parsed["spaceId"], "hostToken": secret_token_srv }).to_string(),
                vec![],
            )
        })
        .await;
        let (dir1, store1, org1, _p1, _g1, sid1, inv1) = setup_board_with_members(&ok_origin, now);
        let secrets1 = Arc::new(MockSecretStore::default());
        secrets1.fail_all.store(true, Ordering::SeqCst);
        let ks1 = SecretStoreSpaceKeyStore::new(secrets1.clone());
        assert_eq!(
            register_space(&client, &store1, &org1, &ks1, &inv1, &ok_origin, now + 10)
                .await
                .unwrap_err(),
            HostControlError::SecretStoreUnavailable
        );
        let doc1_raw = std::fs::read_to_string(dir1.path().join("spaces").join(format!("{sid1}.json"))).unwrap();
        assert!(!doc1_raw.contains(&secret_token));
        secrets1.fail_all.store(false, Ordering::SeqCst);
        let reopened1 = SharedSpaceStore::open(dir1.path()).unwrap();
        assert_eq!(
            inspect_host_credential(&reopened1, &org1, &ks1, &sid1, &ok_origin),
            HostCredentialStatus::RegistrationUncertain
        );
        for action in [SpaceControlAction::Pause, SpaceControlAction::Save, SpaceControlAction::Delete] {
            assert_eq!(
                execute_lifecycle_action(
                    &client, &reopened1, &org1, &ks1, &sid1, &ok_origin, action, &[], None, now + 20
                )
                .await
                .unwrap_err(),
                HostControlError::RegistrationUncertain
            );
        }
        ok_srv.abort();

        // 2) Lost registration response -> PendingOrUncertain -> blocks local ops -> next register reconciles!
        let hits = Arc::new(AtomicUsize::new(0));
        let hits_srv = Arc::clone(&hits);
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let drop_origin = format!("http://127.0.0.1:{port}");
        let drop_srv = tokio::spawn(async move {
            loop {
                let Ok((mut socket, _)) = listener.accept().await else {
                    break;
                };
                let hits_srv = Arc::clone(&hits_srv);
                tokio::spawn(async move {
                    let mut buf = [0u8; 4096];
                    let _ = socket.read(&mut buf).await;
                    let n = hits_srv.fetch_add(1, Ordering::SeqCst);
                    if n == 0 {
                        drop(socket);
                        return;
                    }
                    let body = serde_json::json!({ "error": "SPACE_EXISTS" }).to_string();
                    let resp = format!(
                        "HTTP/1.1 409 Conflict\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                        body.len()
                    );
                    let _ = socket.write_all(resp.as_bytes()).await;
                });
            }
        });
        let (dir2, store2, org2, _p2, _g2, sid2, inv2) = setup_board_with_members(&drop_origin, now);
        let secrets2 = Arc::new(MockSecretStore::default());
        let ks2 = SecretStoreSpaceKeyStore::new(secrets2);
        assert_eq!(
            register_space(&client, &store2, &org2, &ks2, &inv2, &drop_origin, now + 10)
                .await
                .unwrap_err(),
            HostControlError::NetworkError
        );
        let reopened2 = SharedSpaceStore::open(dir2.path()).unwrap();
        assert_eq!(
            inspect_host_credential(&reopened2, &org2, &ks2, &sid2, &drop_origin),
            HostCredentialStatus::RegistrationUncertain
        );
        assert_eq!(
            execute_lifecycle_action(
                &client, &reopened2, &org2, &ks2, &sid2, &drop_origin, SpaceControlAction::Delete, &[], None, now + 15
            )
            .await
            .unwrap_err(),
            HostControlError::RegistrationUncertain
        );
        let rot2 = SharedSpaceAccessController::new(&reopened2)
            .rotate_invite(&sid2, &org2.device_id, Some(&drop_origin), now + 16)
            .unwrap();
        assert_eq!(
            register_space(&client, &reopened2, &org2, &ks2, &rot2, &drop_origin, now + 17)
                .await
                .unwrap(),
            HostRegistrationOutcome::ExistingWithoutCredential
        );
        assert_eq!(
            inspect_host_credential(&reopened2, &org2, &ks2, &sid2, &drop_origin),
            HostCredentialStatus::UnmanagedRemote
        );
        drop_srv.abort();

        // 3) Pre-request marker write failure -> returns StoreError and sends ZERO HTTP requests!
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let req_hits = Arc::new(AtomicUsize::new(0));
            let req_hits_srv = Arc::clone(&req_hits);
            let (origin3, srv3) = spawn_http_mock(move |_m, _p, _a, _b| {
                req_hits_srv.fetch_add(1, Ordering::SeqCst);
                (500, serde_json::json!({ "error": "SHOULD_NOT_HIT" }).to_string(), vec![])
            })
            .await;
            let (dir3, store3, org3, _p3, _g3, _sid3, inv3) = setup_board_with_members(&origin3, now);
            let secrets3 = Arc::new(MockSecretStore::default());
            let ks3 = SecretStoreSpaceKeyStore::new(secrets3);
            let spaces_dir = dir3.path().join("spaces");
            let orig_perms = std::fs::metadata(&spaces_dir).unwrap().permissions();
            let mut ro_perms = orig_perms.clone();
            ro_perms.set_mode(0o500);
            std::fs::set_permissions(&spaces_dir, ro_perms).unwrap();
            let res = register_space(&client, &store3, &org3, &ks3, &inv3, &origin3, now + 10).await;
            std::fs::set_permissions(&spaces_dir, orig_perms).unwrap();
            if res.is_err() {
                assert_eq!(res.unwrap_err(), HostControlError::StoreError);
                assert_eq!(req_hits.load(Ordering::SeqCst), 0);
            }
            srv3.abort();
        }
    }

    #[tokio::test]
    async fn defect2_repro_save_after_lost_pause_and_lost_reopen_atomically_reconciles_disk() {
        let now = 1_765_700_000_000i64;
        let client = host_http_client().unwrap();

        // Case A: pause applied on server, response lost (local still Active) -> save returns paused.
        let token_a = make_token(0x91);
        let token_a_srv = token_a.clone();
        let pause_drops = Arc::new(AtomicBool::new(true));
        let pause_drops_srv = Arc::clone(&pause_drops);
        let srv_state_a = Arc::new(Mutex::new("active".to_string()));
        let srv_state_a_ref = Arc::clone(&srv_state_a);
        let listener_a = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let origin_a = format!("http://127.0.0.1:{}", listener_a.local_addr().unwrap().port());
        let srv_a = tokio::spawn(async move {
            loop {
                let Ok((mut socket, _)) = listener_a.accept().await else {
                    break;
                };
                let token_a_srv = token_a_srv.clone();
                let pause_drops_srv = Arc::clone(&pause_drops_srv);
                let srv_state_a_ref = Arc::clone(&srv_state_a_ref);
                tokio::spawn(async move {
                    let mut buf = [0u8; 4096];
                    let n = socket.read(&mut buf).await.unwrap_or(0);
                    let req = String::from_utf8_lossy(&buf[..n]).to_string();
                    let path = req.lines().next().unwrap_or("").split_whitespace().nth(1).unwrap_or("");
                    if path == "/api/v1/spaces" {
                        let start = req.find("\r\n\r\n").unwrap() + 4;
                        let parsed: serde_json::Value = serde_json::from_str(&req[start..]).unwrap();
                        let body = serde_json::json!({ "spaceId": parsed["spaceId"], "hostToken": token_a_srv }).to_string();
                        let resp = format!("HTTP/1.1 201 Created\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len());
                        let _ = socket.write_all(resp.as_bytes()).await;
                    } else if path.ends_with("/pause") {
                        *srv_state_a_ref.lock().unwrap() = "paused".into();
                        if pause_drops_srv.swap(false, Ordering::SeqCst) {
                            drop(socket);
                            return;
                        }
                        let body = serde_json::json!({ "state": "paused", "expiresAtMs": null }).to_string();
                        let resp = format!("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len());
                        let _ = socket.write_all(resp.as_bytes()).await;
                    } else if path.ends_with("/save") {
                        let st = srv_state_a_ref.lock().unwrap().clone();
                        let body = serde_json::json!({ "state": st, "expiresAtMs": null }).to_string();
                        let resp = format!("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len());
                        let _ = socket.write_all(resp.as_bytes()).await;
                    }
                });
            }
        });

        let (dir_a, store_a, org_a, perm_a, guest_a, sid_a, inv_a) = setup_board_with_members(&origin_a, now);
        let secrets_a = Arc::new(MockSecretStore::default());
        let ks_a = SecretStoreSpaceKeyStore::new(secrets_a);
        assert_eq!(
            register_space(&client, &store_a, &org_a, &ks_a, &inv_a, &origin_a, now + 1).await.unwrap(),
            HostRegistrationOutcome::Created
        );
        let before_a = store_a.load_space_document(&sid_a).unwrap().unwrap();
        assert_eq!(
            execute_lifecycle_action(&client, &store_a, &org_a, &ks_a, &sid_a, &origin_a, SpaceControlAction::Pause, &[], None, now + 2)
                .await
                .unwrap_err(),
            HostControlError::NetworkError
        );
        assert_eq!(store_a.load_space_document(&sid_a).unwrap().unwrap().space.state, SpaceState::Active);

        let saved_a = execute_lifecycle_action(&client, &store_a, &org_a, &ks_a, &sid_a, &origin_a, SpaceControlAction::Save, &[], None, now + 3)
            .await
            .unwrap();
        assert_eq!(saved_a.state, SpaceState::Paused);
        let reopened_a = SharedSpaceStore::open(dir_a.path()).unwrap();
        let doc_a = reopened_a.load_space_document(&sid_a).unwrap().unwrap();
        assert_eq!(doc_a.space.state, SpaceState::Paused, "persisted doc MUST match server-confirmed paused state after Save");
        assert_eq!(doc_a.space.mode, SpaceMode::Folder);
        assert_eq!(doc_a.space.expires_at_ms, None);
        assert_eq!(doc_a.space.access_generation, before_a.space.access_generation + 1);
        assert_eq!(doc_a.space.catalog_revision, before_a.space.catalog_revision + 1);
        assert_eq!(doc_a.members.iter().find(|m| m.device_id == org_a.device_id).unwrap().role, SpaceRole::Organizer);
        assert_eq!(doc_a.members.iter().find(|m| m.device_id == perm_a.device_id).unwrap().status, MembershipStatus::Approved);
        assert_eq!(doc_a.members.iter().find(|m| m.device_id == guest_a.device_id).unwrap().status, MembershipStatus::Revoked);
        assert_eq!(
            SharedSpaceAccessController::new(&reopened_a)
                .rotate_invite(&sid_a, &org_a.device_id, Some(&origin_a), now + 4)
                .unwrap_err(),
            downdone_core::spaces::SharedSpaceAccessError::SpacePaused
        );
        srv_a.abort();

        // Case B: reopen applied on server, response lost (local still Paused) -> save returns active.
        let token_b = make_token(0x92);
        let token_b_srv = token_b.clone();
        let reopen_drops = Arc::new(AtomicBool::new(true));
        let reopen_drops_srv = Arc::clone(&reopen_drops);
        let srv_state_b = Arc::new(Mutex::new("paused".to_string()));
        let srv_state_b_ref = Arc::clone(&srv_state_b);
        let listener_b = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let origin_b = format!("http://127.0.0.1:{}", listener_b.local_addr().unwrap().port());
        let srv_b = tokio::spawn(async move {
            loop {
                let Ok((mut socket, _)) = listener_b.accept().await else {
                    break;
                };
                let token_b_srv = token_b_srv.clone();
                let reopen_drops_srv = Arc::clone(&reopen_drops_srv);
                let srv_state_b_ref = Arc::clone(&srv_state_b_ref);
                tokio::spawn(async move {
                    let mut buf = [0u8; 4096];
                    let n = socket.read(&mut buf).await.unwrap_or(0);
                    let req = String::from_utf8_lossy(&buf[..n]).to_string();
                    let path = req.lines().next().unwrap_or("").split_whitespace().nth(1).unwrap_or("");
                    if path == "/api/v1/spaces" {
                        let start = req.find("\r\n\r\n").unwrap() + 4;
                        let parsed: serde_json::Value = serde_json::from_str(&req[start..]).unwrap();
                        let body = serde_json::json!({ "spaceId": parsed["spaceId"], "hostToken": token_b_srv }).to_string();
                        let resp = format!("HTTP/1.1 201 Created\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len());
                        let _ = socket.write_all(resp.as_bytes()).await;
                    } else if path.ends_with("/pause") {
                        *srv_state_b_ref.lock().unwrap() = "paused".into();
                        let body = serde_json::json!({ "state": "paused", "expiresAtMs": null }).to_string();
                        let resp = format!("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len());
                        let _ = socket.write_all(resp.as_bytes()).await;
                    } else if path.ends_with("/reopen") {
                        *srv_state_b_ref.lock().unwrap() = "active".into();
                        if reopen_drops_srv.swap(false, Ordering::SeqCst) {
                            drop(socket);
                            return;
                        }
                        let body = serde_json::json!({ "state": "active", "expiresAtMs": null }).to_string();
                        let resp = format!("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len());
                        let _ = socket.write_all(resp.as_bytes()).await;
                    } else if path.ends_with("/save") {
                        let st = srv_state_b_ref.lock().unwrap().clone();
                        let body = serde_json::json!({ "state": st, "expiresAtMs": null }).to_string();
                        let resp = format!("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len());
                        let _ = socket.write_all(resp.as_bytes()).await;
                    }
                });
            }
        });

        let (dir_b, store_b, org_b, perm_b, guest_b, sid_b, inv_b) = setup_board_with_members(&origin_b, now);
        let secrets_b = Arc::new(MockSecretStore::default());
        let ks_b = SecretStoreSpaceKeyStore::new(secrets_b);
        assert_eq!(
            register_space(&client, &store_b, &org_b, &ks_b, &inv_b, &origin_b, now + 1).await.unwrap(),
            HostRegistrationOutcome::Created
        );
        assert_eq!(
            execute_lifecycle_action(&client, &store_b, &org_b, &ks_b, &sid_b, &origin_b, SpaceControlAction::Pause, &[], None, now + 2)
                .await
                .unwrap()
                .state,
            SpaceState::Paused
        );
        let before_b = store_b.load_space_document(&sid_b).unwrap().unwrap();
        assert_eq!(
            execute_lifecycle_action(&client, &store_b, &org_b, &ks_b, &sid_b, &origin_b, SpaceControlAction::Reopen, &[], None, now + 3)
                .await
                .unwrap_err(),
            HostControlError::NetworkError
        );
        assert_eq!(store_b.load_space_document(&sid_b).unwrap().unwrap().space.state, SpaceState::Paused);

        let saved_b = execute_lifecycle_action(&client, &store_b, &org_b, &ks_b, &sid_b, &origin_b, SpaceControlAction::Save, &[], None, now + 4)
            .await
            .unwrap();
        assert_eq!(saved_b.state, SpaceState::Active, "returned state MUST match server-confirmed active state");
        let reopened_b = SharedSpaceStore::open(dir_b.path()).unwrap();
        let doc_b = reopened_b.load_space_document(&sid_b).unwrap().unwrap();
        assert_eq!(doc_b.space.state, SpaceState::Active, "persisted doc MUST match server-confirmed active state after Save");
        assert_eq!(doc_b.space.mode, SpaceMode::Folder);
        assert_eq!(doc_b.space.expires_at_ms, None);
        assert_eq!(doc_b.space.access_generation, before_b.space.access_generation + 1);
        assert_eq!(doc_b.space.catalog_revision, before_b.space.catalog_revision + 1);
        assert_eq!(doc_b.members.iter().find(|m| m.device_id == org_b.device_id).unwrap().role, SpaceRole::Organizer);
        assert_eq!(doc_b.members.iter().find(|m| m.device_id == perm_b.device_id).unwrap().status, MembershipStatus::Approved);
        assert_eq!(doc_b.members.iter().find(|m| m.device_id == guest_b.device_id).unwrap().status, MembershipStatus::Revoked);
        // Active saved folder can rotate invite and describe() cleanly.
        let fresh_inv = SharedSpaceAccessController::new(&reopened_b)
            .rotate_invite(&sid_b, &org_b.device_id, Some(&origin_b), now + 5)
            .unwrap();
        assert!(downdone_core::spaces::host::describe(&reopened_b, &org_b, &fresh_inv, now + 6).is_ok());

        // Case C: disk failure during Save after server 200 leaves local board unchanged and retry succeeds.
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let (origin_c, srv_c) = spawn_http_mock(|method, path, _auth, body| {
                if method == "POST" && path == "/api/v1/spaces" {
                    let parsed: serde_json::Value = serde_json::from_str(&body).unwrap();
                    return (
                        201,
                        serde_json::json!({ "spaceId": parsed["spaceId"], "hostToken": make_token(0x93) }).to_string(),
                        vec![],
                    );
                }
                (200, serde_json::json!({ "state": "paused", "expiresAtMs": null }).to_string(), vec![])
            })
            .await;
            let (dir_c, store_c, org_c, _pc, _gc, sid_c, inv_c) = setup_board_with_members(&origin_c, now);
            let secrets_c = Arc::new(MockSecretStore::default());
            let ks_c = SecretStoreSpaceKeyStore::new(secrets_c);
            register_space(&client, &store_c, &org_c, &ks_c, &inv_c, &origin_c, now + 1).await.unwrap();

            let spaces_dir = dir_c.path().join("spaces");
            let orig_perms = std::fs::metadata(&spaces_dir).unwrap().permissions();
            let mut ro_perms = orig_perms.clone();
            ro_perms.set_mode(0o500);
            std::fs::set_permissions(&spaces_dir, ro_perms).unwrap();
            let save_err = execute_lifecycle_action(
                &client, &store_c, &org_c, &ks_c, &sid_c, &origin_c, SpaceControlAction::Save, &[], None, now + 2
            ).await;
            std::fs::set_permissions(&spaces_dir, orig_perms).unwrap();

            if save_err.is_err() {
                assert_eq!(save_err.unwrap_err(), HostControlError::LocalPersistFailed);
                let unchanged = SharedSpaceStore::open(dir_c.path()).unwrap().load_space_document(&sid_c).unwrap().unwrap();
                assert_eq!(unchanged.space.mode, SpaceMode::Board);
                assert_eq!(unchanged.space.state, SpaceState::Active);

                let retried = execute_lifecycle_action(
                    &client, &store_c, &org_c, &ks_c, &sid_c, &origin_c, SpaceControlAction::Save, &[], None, now + 3
                ).await.unwrap();
                assert_eq!(retried.state, SpaceState::Paused);
                let persisted = SharedSpaceStore::open(dir_c.path()).unwrap().load_space_document(&sid_c).unwrap().unwrap();
                assert_eq!(persisted.space.mode, SpaceMode::Folder);
                assert_eq!(persisted.space.state, SpaceState::Paused);
                assert_eq!(persisted.space.expires_at_ms, None);
            }
            srv_c.abort();
        }

        srv_b.abort();
    }
}

#[test]
fn catalog_v2_projects_paginated_world_geometry_and_rechecks_each_cursor() {
    use downdone_core::spaces::{
        host::{catalog_page_for_request, CatalogRequest},
        SpaceBoardPosition, SpaceCanvasLayout, SpaceCanvasZone, SpaceItem, SpaceItemKind,
        SpaceViewMode,
    };
    use serde_json::{json, Value};

    let root = tempfile::tempdir().unwrap();
    let store = SharedSpaceStore::open(root.path()).unwrap();
    let access = SharedSpaceAccessController::new(&store);
    let org = SpaceDeviceIdentity::generate().unwrap();
    let guest = SpaceDeviceIdentity::generate().unwrap();
    let link = access
        .create_space(
            "Studio",
            SpaceMode::Board,
            &org,
            "Host",
            None,
            None,
            None,
            1,
        )
        .unwrap()
        .invite_link;
    let mut doc = store.load_space_document(&link.space_id).unwrap().unwrap();
    let sid = "space-network";
    let rev = "9007199254740993";
    doc.space.space_id = sid.into();
    doc.space.catalog_revision = rev.parse().unwrap();
    doc.space.preferred_view = SpaceViewMode::Board;
    doc.space.access_generation = 7;
    doc.members[0].access_generation = 7;
    let mut reader = doc.members[0].clone();
    reader.device_id = guest.device_id.clone();
    reader.public_key_b64 = guest.public_key_b64();
    reader.role = SpaceRole::Viewer;
    doc.members.push(reader);

    let zone = |id: &str, title: &str, x| SpaceCanvasZone {
        zone_id: id.into(),
        title: title.into(),
        author_device_id: org.device_id.clone(),
        revision: 3,
        board_position: SpaceBoardPosition {
            x,
            y: 40.5,
            width: 580.,
            height: 290.,
            z_index: 1,
        },
    };
    doc.canvas = Some(SpaceCanvasLayout {
        schema_version: 1,
        zones: vec![
            zone("zone-a", "Монтаж 🎞", -100.25),
            zone("zone-empty", "Empty", 600.),
        ],
    });
    doc.items.push(SpaceItem {
        item_id: "note-a".into(),
        space_id: sid.into(),
        author_device_id: "host-a".into(),
        parent_folder_id: None,
        zone_id: Some("zone-a".into()),
        title: "Take".into(),
        note_text: Some("Scene 1".into()),
        kind: SpaceItemKind::Note,
        link_url: None,
        file: None,
        board_position: Some(SpaceBoardPosition {
            x: 20.,
            y: 20.,
            width: 220.,
            height: 120.,
            z_index: 2,
        }),
        revision: 4,
        created_at_ms: 1,
        updated_at_ms: 1,
        deleted: false,
    });
    store.save_space_document(&doc).unwrap();
    let authorize = |key: &str| downdone_core::spaces::host::cursor_participants(
        &store, &org, sid, &guest.device_id, key, 100,
    );
    let info = authorize(&guest.public_key_b64()).unwrap();
    assert_eq!(info["generation"], "7");
    assert_eq!(info["role"], "viewer");
    assert_eq!(info["ownerId"], org.device_id);
    assert!(authorize(&org.public_key_b64()).is_err());
    let read = |version, revision: Option<&str>, generation: Option<&str>, offset, max| {
        catalog_page_for_request(
            &store,
            &org,
            sid,
            &guest.device_id,
            &guest.public_key_b64(),
            CatalogRequest {
                catalog_version: version,
                access_generation: generation,
                revision,
                offset,
            },
            max,
            100,
        )
        .map(|s| {
            assert!(s.len() <= max.min(65536));
            serde_json::from_str::<Value>(&s).unwrap()
        })
    };
    let fixture: Value = serde_json::from_str(include_str!(
        "../../../../fixtures/stage7/catalog-zones-v2.json"
    ))
    .unwrap();
    for (index, page) in fixture["pages"].as_array().unwrap().iter().enumerate() {
        let mut expected = page.clone();
        // JSON integer literals and integral coordinates encoded as f64 are equivalent.
        for key in ["zones", "items"] {
            for row in expected[key].as_array_mut().unwrap() {
                for field in ["board_x", "board_y", "board_width", "board_height"] {
                    row[field] = json!(row[field].as_f64().unwrap());
                }
            }
        }
        expected["zone_commands_version"] = json!(1);
        expected["cursor_version"] = json!(1);
        expected["drag_version"] = json!(1);
        expected["zone_drag_version"] = json!(1);
        let budget = expected.to_string().len();
        let after = (index > 0).then_some(rev);
        let generation = after.map(|_| "7");
        assert_eq!(
            read(Some(2), after, generation, index, budget).unwrap(),
            expected
        );
        assert!(read(Some(2), after, generation, index, budget - 1).is_err());
    }
    let flat = read(None, None, None, 0, 65536).unwrap();
    assert!(
        flat.get("zones").is_none()
            && flat.get("catalog_version").is_none()
            && flat.get("zone_commands_version").is_none()
            && flat.get("cursor_version").is_none()
            && flat.get("drag_version").is_none()
            && flat.get("zone_drag_version").is_none()
    );
    assert_eq!(flat["items"][0]["board_x"], -80.25);
    assert!(read(Some(2), Some(rev), None, 1, 65536).is_err());
    assert!(read(Some(2), Some(rev), Some("7"), 4, 65536).is_err());
    assert_eq!(
        read(Some(2), Some(rev), Some("6"), 1, 65536).unwrap()["offset"],
        0
    );

    // More than a page of zones and no cards. An old cursor must restart at zero.
    doc.items.clear();
    doc.space.catalog_revision += 1;
    doc.canvas.as_mut().unwrap().zones = (0..251)
        .map(|i| zone(&format!("z-{i}"), "Empty", 0.))
        .collect();
    store.save_space_document(&doc).unwrap();
    let first = read(Some(2), Some(rev), Some("7"), 1, 65536).unwrap();
    assert_eq!(first["offset"], 0);
    assert_eq!(first["next"], 250);
    assert_eq!(first["zones"].as_array().unwrap().len(), 250);
    let next = || read(Some(2), first["revision"].as_str(), Some("7"), 250, 65536);
    assert_eq!(next().unwrap()["zones"][0]["zone_id"], "z-250");
    access.pause_space(sid, &org.device_id, 20).unwrap();
    assert!(next().is_err());
    access.reopen_space(sid, &org.device_id, 21).unwrap();
    assert_eq!(next().unwrap()["offset"], 0);
    access
        .deny_or_revoke_member(sid, &org.device_id, &guest.device_id, 22)
        .unwrap();
    assert!(next().is_err());
}
