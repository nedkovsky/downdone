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
