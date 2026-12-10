use downdone_core::lan::{
    crypto::{Channel, Identity, Role},
    staging::{validate_component, PathSet},
};
use p256::SecretKey;
fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}
fn identities() -> (Identity, Identity) {
    let mut s = [0u8; 32];
    s[31] = 1;
    let mut r = [0u8; 32];
    r[31] = 2;
    (
        Identity::new(SecretKey::from_slice(&s).unwrap(), [0x11; 32]),
        Identity::new(SecretKey::from_slice(&r).unwrap(), [0x22; 32]),
    )
}
#[test]
fn macos_vector_and_tamper_replay() {
    let (s, r) = identities();
    assert_eq!(
        hex(&s.commit(Role::Sender)),
        "4b9365b98446f54c4c4ea51da6fde36de9b75ea548cca39851b25c68fbca9db0"
    );
    assert_eq!(
        hex(&r.commit(Role::Receiver)),
        "f9bf8b447a8bbd9bcb5b7718d9361d19a65ae16648c555680b61323279ea2e30"
    );
    let mut sender = Channel::derive(Role::Sender, &s, &r.reveal).unwrap();
    let mut receiver = Channel::derive(Role::Receiver, &r, &s.reveal).unwrap();
    assert_eq!(
        hex(&sender.transcript),
        "1b679ac706baf3a3b998fdb20dcab545a130b88a0bccc78fcc77eb5b52e4992c"
    );
    assert_eq!(sender.sas, "528373");
    let sr = sender.encrypt(b"authenticated payload").unwrap();
    assert_eq!(hex(&sr),"1001000000000000000000000006d4c12b0dcaaef9db137575d42fd7558533840610572211010223acbda271f5d5e874d928");
    let mut corrupt = sr.clone();
    *corrupt.last_mut().unwrap() ^= 1;
    assert!(receiver.decrypt(&corrupt).is_err());
    assert_eq!(receiver.decrypt(&sr).unwrap(), b"authenticated payload");
    assert!(receiver.decrypt(&sr).is_err());
    let rs = receiver.encrypt(b"authenticated payload").unwrap();
    assert_eq!(hex(&rs),"10020000000000000000000000cce5f280dc5efa5a319b29001c14a3ea6bd952589afdd91a976bcceadfe21a58bac272d056");
    assert_eq!(sender.decrypt(&rs).unwrap(), b"authenticated payload");
}
#[test]
fn path_rules() {
    for name in ["CON.txt", "COM¹", "x.", "a\\b", "a\u{202e}b"] {
        assert!(validate_component(name).is_err());
    }
    let mut paths = PathSet::default();
    paths.add_file("Folder/é.txt").unwrap();
    assert!(paths.add_file("folder/another").is_err());
    assert!(paths.add_file("Folder/e\u{301}.txt").is_err());
    assert!(paths.add_file("Folder").is_err());
}

#[tokio::test]
async fn duplex_single_and_nested_conflict() {
    use downdone_core::lan::transfer::{build_manifest, receive_transfer, send_transfer};
    let src = tempfile::tempdir().unwrap();
    let dst = tempfile::tempdir().unwrap();
    std::fs::write(src.path().join("one.txt"), b"hello").unwrap();
    let signing_key = ring::signature::Ed25519KeyPair::from_seed_unchecked(&[0x21; 32]).unwrap();
    for path in [src.path().join("one.txt"), src.path().join("folder")] {
        if path.ends_with("folder") {
            std::fs::create_dir_all(path.join("nested/empty")).unwrap();
            std::fs::write(path.join("nested/data"), b"world").unwrap();
            std::fs::create_dir(dst.path().join("folder")).unwrap();
        }
        let manifest = build_manifest(&[path], "sender".into(), "Sender".into()).unwrap();
        let (a, b) = tokio::io::duplex(1024 * 1024);
        let target = dst.path().to_owned();
        let (sent, received) = tokio::join!(
            send_transfer(a, manifest, Some(&signing_key), |_| async { true }, |_| {}),
            receive_transfer(
                b,
                |offer, _| async move {
                    assert!(offer.device_key.is_some());
                    assert!(offer.device_proof.is_none());
                    Some(target)
                },
                |_| {}
            )
        );
        sent.unwrap();
        let received = received.unwrap();
        if received.is_dir() {
            assert!(received.ends_with("folder (1)"));
            assert!(received.join("nested/empty").is_dir());
            assert_eq!(
                std::fs::read(received.join("nested/data")).unwrap(),
                b"world"
            );
        } else {
            assert_eq!(std::fs::read(received).unwrap(), b"hello");
        }
    }
}

#[tokio::test]
async fn duplex_decline_and_wrong_sas() {
    use downdone_core::lan::transfer::{build_manifest, receive_transfer, send_transfer};
    let src = tempfile::tempdir().unwrap();
    let dst = tempfile::tempdir().unwrap();
    let file = src.path().join("a");
    std::fs::write(&file, b"a").unwrap();
    for approve in [false, true] {
        let manifest = build_manifest(
            std::slice::from_ref(&file),
            "sender".into(),
            "Sender".into(),
        )
        .unwrap();
        let (a, b) = tokio::io::duplex(65536);
        let target = dst.path().to_owned();
        let (sent, received) = tokio::join!(
            send_transfer(a, manifest, None, move |_| async move { !approve }, |_| {}),
            receive_transfer(
                b,
                move |_, _| async move {
                    if approve {
                        Some(target)
                    } else {
                        None
                    }
                },
                |_| {}
            )
        );
        assert!(sent.is_err());
        assert!(received.is_err());
    }
}

#[cfg(unix)]
#[test]
fn manifest_rejects_symlinks() {
    use downdone_core::lan::transfer::build_manifest;
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(dir.path().join("file"), b"x").unwrap();
    std::os::unix::fs::symlink("file", dir.path().join("link")).unwrap();
    assert!(build_manifest(&[dir.path().join("link")], "id".into(), "name".into()).is_err());
}

#[tokio::test]
async fn proof_from_another_session_does_not_identify_the_sender() {
    use base64::{engine::general_purpose::STANDARD, Engine};
    use downdone_core::lan::transfer::{build_manifest, receive_transfer, send_transfer};
    use ring::signature::{Ed25519KeyPair, KeyPair};

    let src = tempfile::tempdir().unwrap();
    let file = src.path().join("one.txt");
    std::fs::write(&file, b"hello").unwrap();
    let mut manifest = build_manifest(&[file], "sender".into(), "Sender".into()).unwrap();
    let key = Ed25519KeyPair::from_seed_unchecked(&[0x21; 32]).unwrap();
    let (sender, receiver) = identities();
    let other = Channel::derive(Role::Sender, &sender, &receiver.reveal).unwrap();
    let message = [
        b"DownDone-LAN-v1/sender-proof/".as_slice(),
        &other.transcript,
    ]
    .concat();
    manifest.offer.device_key = Some(STANDARD.encode(key.public_key()));
    manifest.offer.device_proof = Some(STANDARD.encode(key.sign(&message)));
    let (a, b) = tokio::io::duplex(64 * 1024);
    let (sent, received) = tokio::join!(
        send_transfer(a, manifest, None, |_| async { true }, |_| {}),
        receive_transfer(
            b,
            |offer, _| async move {
                assert!(offer.device_key.is_none());
                None
            },
            |_| {}
        )
    );
    assert!(sent.is_err());
    assert!(received.is_err());
}

#[tokio::test]
async fn lan_notes_limits_persistence_and_encrypted_sync() {
    use downdone_core::lan::{
        notes::{LanNotesPayload, LanNotesState, MAX_CHARACTERS, MAX_NOTES},
        transfer::{receive_incoming, sync_notes, IncomingResult},
    };
    use std::sync::{Arc, Mutex};

    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("lan-notes.json");
    let dev_a = uuid::Uuid::new_v4().to_string();
    let dev_b = uuid::Uuid::new_v4().to_string();

    let mut state_a = LanNotesState::default();
    assert!(state_a.add("   \n ", &dev_a, "PC A").is_err());
    assert!(state_a
        .add(&"a".repeat(MAX_CHARACTERS + 1), &dev_a, "PC A")
        .is_err());
    assert!(state_a.add("bad\0text", &dev_a, "PC A").is_err());

    let big = state_a
        .add_with_time(&"x".repeat(MAX_CHARACTERS), &dev_a, "PC A", 1_000)
        .unwrap();
    let multi = state_a
        .add_with_time("l1\r\nl2\tcol", &dev_a, "PC A", 2_000)
        .unwrap();
    assert_eq!(multi.text, "l1\nl2\tcol");
    for i in 3..=MAX_NOTES {
        state_a
            .add_with_time(&format!("note {i}"), &dev_a, "PC A", (i as i64) * 1_000)
            .unwrap();
    }
    assert!(state_a.add_with_time("note 6", &dev_a, "PC A", 6_000).is_err());

    assert!(state_a.delete_with_time(&big.id, 6_500));
    state_a.save(Some(&path));
    let reloaded = LanNotesState::load(Some(&path));
    assert_eq!(reloaded, state_a);
    assert_eq!(reloaded.notes().len(), 4);

    let mut state_b = LanNotesState::default();
    let from_b = state_b
        .add_with_time("From MacBook", &dev_b, "MacBook Pro", 7_000)
        .unwrap();
    state_b.merge(&LanNotesPayload {
        notes: vec![big.clone()],
        deleted: vec![],
    });
    let state_b = Arc::new(Mutex::new(state_b));

    let (a, b) = tokio::io::duplex(128 * 1024);
    let b_ref = state_b.clone();
    let (remote_for_a, incoming_res) = tokio::join!(
        sync_notes(a, state_a.payload()),
        receive_incoming(
            b,
            |_, _| async { None },
            |_| {},
            move |remote| {
                let mut guard = b_ref.lock().unwrap();
                guard.merge(&remote);
                guard.payload()
            },
            |_| None,
        )
    );
    let remote_for_a = remote_for_a.unwrap();
    assert!(matches!(incoming_res.unwrap(), IncomingResult::NotesSynced));
    state_a.merge(&remote_for_a);

    let final_b = state_b.lock().unwrap().clone();
    assert_eq!(state_a.revision(), final_b.revision());
    assert_eq!(state_a.notes().len(), 5);
    assert_eq!(final_b.notes().len(), 5);
    assert_eq!(state_a.notes()[0].id, from_b.id);
    assert!(!state_a.notes().iter().any(|n| n.id == big.id));
    assert!(!final_b.notes().iter().any(|n| n.id == big.id));
}

#[tokio::test]
async fn duplex_many_small_files_drain_acknowledgements() {
    use downdone_core::lan::transfer::{build_manifest, receive_transfer, send_transfer};
    let src = tempfile::tempdir().unwrap();
    let dst = tempfile::tempdir().unwrap();
    let folder = src.path().join("many");
    std::fs::create_dir(&folder).unwrap();
    let mut expected = Vec::new();
    for i in 0..200 {
        let relative = format!("dir{}/file-{i}.bin", i % 7);
        let path = folder.join(&relative);
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        let data = vec![(i % 251) as u8; 128 + (i * 7_919) % 12_288];
        std::fs::write(&path, &data).unwrap();
        expected.push((relative, data));
    }
    let manifest = build_manifest(&[folder], "sender".into(), "Sender".into()).unwrap();
    let (a, b) = tokio::io::duplex(1024 * 1024);
    let target = dst.path().to_owned();
    let (sent, received) = tokio::join!(
        send_transfer(a, manifest, None, |_| async { true }, |_| {}),
        receive_transfer(b, |_, _| async move { Some(target) }, |_| {})
    );
    sent.unwrap();
    let root = received.unwrap();
    for (relative, data) in expected {
        assert_eq!(std::fs::read(root.join(relative)).unwrap(), data);
    }
}

#[test]
fn resume_manifest_hash_matches_macos() {
    use downdone_core::lan::transfer::manifest_hash;
    use downdone_core::lan::wire::ManifestEntry;
    // Reference values produced by LANTransfer.manifestHash on macOS.
    assert_eq!(
        manifest_hash(
            "report.pdf",
            1_234_567,
            &[ManifestEntry { id: 0, rel_path: "report.pdf".into(), size: 1_234_567 }]
        ),
        "62e8ded3390443ae889802616019912c9eaa9a56b7ae586286e2d6188e627585"
    );
    assert_eq!(
        manifest_hash(
            "Shared files",
            3000,
            &[
                ManifestEntry { id: 0, rel_path: "a.bin".into(), size: 1000 },
                ManifestEntry { id: 1, rel_path: "sub/b.bin".into(), size: 2000 },
            ]
        ),
        "3f61f06e6f9b5f6004acb6ebde8ec3340ae7283fc6076c15cfc8f0884c80c727"
    );
    assert_eq!(
        manifest_hash("Empty", 0, &[]),
        "152dbcacad0ffefe45132781dcdedf2cd0be28e9dbc8e53f077cfb930cb66f4e"
    );
}


#[tokio::test]
async fn resume_receives_only_the_missing_files() {
    use downdone_core::lan::{
        staging::Staging,
        transfer::{
            build_manifest, receive_incoming, resume_receive, resume_send, IncomingResult,
            ReceiveResumeState, Received, ResumeMatch, ResumeRole, SendResumeState,
        },
        wire::ResumeRequest,
    };

    let src = tempfile::tempdir().unwrap();
    let folder = src.path().join("shared");
    std::fs::create_dir(&folder).unwrap();
    let first = vec![7u8; 1000];
    let second = vec![9u8; 2000];
    std::fs::write(folder.join("a.bin"), &first).unwrap();
    std::fs::write(folder.join("b.bin"), &second).unwrap();
    let manifest = build_manifest(&[folder.clone()], "sender".into(), "Sender".into()).unwrap();
    assert_eq!(manifest.files.len(), 2);
    let hash = manifest.hash();
    let transfer_id = uuid::Uuid::new_v4().to_string();

    let prepare = |dst: &std::path::Path| {
        let staging = Staging::new(dst).unwrap();
        {
            let mut file = staging.create_file("a.bin").unwrap();
            std::io::Write::write_all(&mut file, &first).unwrap();
            file.sync_all().unwrap();
        }
        Box::new(ReceiveResumeState {
            transfer_id: transfer_id.clone(),
            manifest_hash: hash.clone(),
            sender_id: "sender".into(),
            sender_name: "Sender".into(),
            offer: manifest.offer.clone(),
            directories: manifest.directories.clone(),
            files: manifest.files.clone(),
            paths: staging.into_paths(),
            completed_count: 1,
            completed_bytes: 1000,
        })
    };
    let send_state = |manifest_hash: String| SendResumeState {
        transfer_id: transfer_id.clone(),
        manifest_hash,
        peer_id: "sender".into(),
        sender_id: "sender".into(),
        manifest: manifest.clone(),
    };

    // A resend of the retained file would fail once its source disappears.
    std::fs::remove_file(folder.join("a.bin")).unwrap();

    // Sender-initiated resume over a fresh connection.
    let dst = tempfile::tempdir().unwrap();
    let state = prepare(dst.path());
    let expected_hash = hash.clone();
    let (a, b) = tokio::io::duplex(1024 * 1024);
    let (sent, received) = tokio::join!(
        resume_send(a, send_state(hash.clone()), |_| {}),
        receive_incoming(
            b,
            |_, _| async { None },
            |_| {},
            |_| unreachable!(),
            move |request: ResumeRequest| {
                assert_eq!(request.direction, "sender");
                assert_eq!(request.manifest_hash, expected_hash);
                Some(ResumeMatch {
                    role: ResumeRole::Receive(state),
                    progress: Box::new(|_| {}),
                })
            },
        )
    );
    sent.unwrap();
    let IncomingResult::File(path) = received.unwrap() else {
        panic!("expected a completed transfer");
    };
    assert_eq!(std::fs::read(path.join("a.bin")).unwrap(), first);
    assert_eq!(std::fs::read(path.join("b.bin")).unwrap(), second);

    // Receiver-initiated resume served by the original sender.
    let dst = tempfile::tempdir().unwrap();
    let state = prepare(dst.path());
    let (a, b) = tokio::io::duplex(1024 * 1024);
    let (received, served) = tokio::join!(
        resume_receive(b, *state, |_| {}),
        receive_incoming(
            a,
            |_, _| async { None },
            |_| {},
            |_| unreachable!(),
            move |request: ResumeRequest| {
                assert_eq!(request.direction, "receiver");
                assert_eq!(request.completed_count, Some(1));
                Some(ResumeMatch {
                    role: ResumeRole::Send(send_state(hash.clone())),
                    progress: Box::new(|_| {}),
                })
            },
        )
    );
    assert!(matches!(served.unwrap(), IncomingResult::Sent));
    let Received::Complete(path) = received.unwrap() else {
        panic!("expected a completed transfer");
    };
    assert_eq!(std::fs::read(path.join("b.bin")).unwrap(), second);
}

#[tokio::test]
async fn resume_without_state_is_refused() {
    use downdone_core::lan::transfer::{build_manifest, receive_incoming, resume_send, SendResumeState};
    let src = tempfile::tempdir().unwrap();
    let file = src.path().join("one.bin");
    std::fs::write(&file, b"payload").unwrap();
    let manifest = build_manifest(std::slice::from_ref(&file), "sender".into(), "Sender".into())
        .unwrap();
    let state = SendResumeState {
        transfer_id: uuid::Uuid::new_v4().to_string(),
        manifest_hash: manifest.hash(),
        peer_id: "sender".into(),
        sender_id: "sender".into(),
        manifest,
    };
    let (a, b) = tokio::io::duplex(64 * 1024);
    let (sent, served) = tokio::join!(
        resume_send(a, state, |_| {}),
        receive_incoming(
            b,
            |_, _| async { None },
            |_| {},
            |_| unreachable!(),
            |_| None,
        )
    );
    assert!(sent.is_err());
    assert!(served.is_err());
}
