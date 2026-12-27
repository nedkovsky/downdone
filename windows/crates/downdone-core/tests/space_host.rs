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
