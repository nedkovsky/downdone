use downdone_core::{
    downloads::engine::DownloadEngine,
    models::download_job::{DownloadEngineKind, TorrentSettings},
    p2p::{
        compute_file_sha256, compute_tail_hash, parse_p2p_share_link, prepare_send_manifest,
        read_verified_chunk, validate_ice_servers, verify_sender_tail_hash, P2pError, P2pManifest,
        P2pManifestFile, P2pReceiveSession, P2pResumeCheckpoint, P2pResumeStore,
        DEFAULT_SIGNALING_ORIGIN, DEFAULT_STUN_URL, MAX_CHUNK_SIZE, P2P_RESUME_WINDOW_SECS,
        P2P_TAIL_HASH_LEN,
    },
    torrent::{
        bencode::{self, BencodeValue},
        clear_metadata_cache, create_torrent_from_path,
        engine::{build_aria2_args, resolve_magnet_metadata, TorrentDownloadEngine},
        parse_magnet_uri, parse_torrent_bytes,
        path_policy::validate_relative_path,
        sha1::{hex as sha1_hex, sha1_digest, Sha1},
        TorrentError, TorrentRuntimeConfig,
    },
};
use std::{collections::BTreeMap, fs, path::PathBuf, time::Duration};
use tempfile::TempDir;

// ============================================================================
// 1. RFC 3174 SHA-1 Tests
// ============================================================================

#[test]
fn sha1_rfc3174_vectors() {
    assert_eq!(
        sha1_hex(&sha1_digest(b"")),
        "da39a3ee5e6b4b0d3255bfef95601890afd80709"
    );
    assert_eq!(
        sha1_hex(&sha1_digest(b"abc")),
        "a9993e364706816aba3e25717850c26c9cd0d89d"
    );
    assert_eq!(
        sha1_hex(&sha1_digest(
            b"abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq"
        )),
        "84983e441c3bd26ebaae4aa1f95129e5e54670f1"
    );

    // 1,000,000 repetitions of 'a' (streamed in odd-sized chunks to test buffering)
    let mut hasher = Sha1::new();
    let chunk = [b'a'; 137];
    let mut remaining = 1_000_000usize;
    while remaining > 0 {
        let n = remaining.min(chunk.len());
        hasher.update(&chunk[..n]);
        remaining -= n;
    }
    assert_eq!(
        sha1_hex(&hasher.finalize()),
        "34aa973cd4c4daa4f61eeb2bdbad27316534016f"
    );
}

// ============================================================================
// 2. Bencode Tests
// ============================================================================

#[test]
fn bencode_roundtrip_and_canonical_encoding() {
    let mut inner = BTreeMap::new();
    inner.insert(b"z".to_vec(), BencodeValue::Int(-42));
    inner.insert(b"a".to_vec(), BencodeValue::from_str("hello"));

    let mut root = BTreeMap::new();
    root.insert(
        b"list".to_vec(),
        BencodeValue::List(vec![
            BencodeValue::Int(0),
            BencodeValue::Bytes(vec![0, 1, 2, 255]),
            BencodeValue::Dict(inner),
        ]),
    );
    root.insert(b"empty".to_vec(), BencodeValue::Bytes(vec![]));

    let val = BencodeValue::Dict(root);
    let encoded = bencode::encode(&val);
    let decoded = bencode::decode(&encoded).expect("valid bencode");
    assert_eq!(decoded, val);

    // Dict keys must be canonically sorted ('empty' before 'list', 'a' before 'z')
    let expected = b"d5:empty0:4:listli0e4:\x00\x01\x02\xffd1:a5:hello1:zi-42eeee";
    assert_eq!(encoded.as_slice(), expected.as_slice());
}

#[test]
fn bencode_rejects_malformed_and_excessive_depth() {
    let bad_inputs: &[&[u8]] = &[
        b"",
        b"i-0e",
        b"i01e",
        b"i-01e",
        b"ie",
        b"i12",
        b"01:a",
        b"5:abc",
        b"li1e",
        b"d1:a",
        b"di1ei2ee", // non-bytes dict key
        b"i1ei2e",   // trailing bytes
        b"x",
    ];
    for input in bad_inputs {
        assert!(
            bencode::decode(input).is_err(),
            "expected error for malformed bencode: {:?}",
            String::from_utf8_lossy(input)
        );
    }

    // Depth 64 succeeds; depth 65 fails
    let mut deep_ok = Vec::new();
    for _ in 0..64 {
        deep_ok.push(b'l');
    }
    deep_ok.extend_from_slice(b"i1e");
    for _ in 0..64 {
        deep_ok.push(b'e');
    }
    assert!(bencode::decode(&deep_ok).is_ok());

    let mut deep_too_much = Vec::new();
    for _ in 0..65 {
        deep_too_much.push(b'l');
    }
    deep_too_much.extend_from_slice(b"i1e");
    for _ in 0..65 {
        deep_too_much.push(b'e');
    }
    assert!(matches!(
        bencode::decode(&deep_too_much),
        Err(TorrentError::NestingTooDeep { .. })
    ));
}

#[test]
fn bencode_decode_with_info_span_preserves_non_canonical_info_slice() {
    // Deliberately non-canonical key order inside `info` ("z" before "a")
    let raw_info = b"d1:zi99e1:a3:fooe";
    let mut full = Vec::new();
    full.extend_from_slice(b"d8:announce15:https://ex.com/4:info");
    let expected_start = full.len();
    full.extend_from_slice(raw_info);
    let expected_end = full.len();
    full.push(b'e');

    let (val, span) = bencode::decode_with_info_span(&full).expect("decode succeeds");
    assert_eq!(span, Some((expected_start, expected_end)));
    assert_eq!(&full[expected_start..expected_end], raw_info);

    // Re-encoding changes byte order, proving why raw info_span is essential!
    let reencoded_info = bencode::encode(val.get(b"info").unwrap());
    assert_ne!(reencoded_info.as_slice(), raw_info);
    assert_eq!(reencoded_info.as_slice(), b"d1:a3:foo1:zi99ee");
}

// ============================================================================
// 3. Path Policy Tests
// ============================================================================

#[test]
fn torrent_path_policy_enforces_cross_platform_safety() {
    // Valid paths
    assert_eq!(
        validate_relative_path(&["folder".into(), "sub".into(), "video.mkv".into()]).unwrap(),
        PathBuf::from("folder/sub/video.mkv")
    );
    assert_eq!(
        validate_relative_path(&[".gitignore".into()]).unwrap(),
        PathBuf::from(".gitignore")
    );

    // Invalid paths
    let bad_cases: Vec<Vec<String>> = vec![
        vec![],
        vec!["".into()],
        vec!["   ".into()],
        vec![".".into()],
        vec!["..".into()],
        vec!["a".into(), "..".into(), "b".into()],
        vec!["/etc/passwd".into()],
        vec!["a/b".into()],
        vec![r"a\b".into()],
        vec!["bad\0name".into()],
        vec!["ctrl\x07char".into()],
        vec!["bidi\u{202E}txt".into()],
        vec!["bad<name".into()],
        vec!["bad>name".into()],
        vec!["C:".into(), "Windows".into()],
        vec!["bad\"quote".into()],
        vec!["bad|pipe".into()],
        vec!["bad?q".into()],
        vec!["bad*star".into()],
        vec!["trailing.".into()],
        vec!["trailing ".into()],
        vec!["CON".into()],
        vec!["prn.txt".into()],
        vec!["AUX".into()],
        vec!["nul.tar.gz".into()],
        vec!["COM1".into()],
        vec!["com9.log".into()],
        vec!["LPT1".into()],
        vec!["lpt9".into()],
    ];
    for case in bad_cases {
        assert!(
            validate_relative_path(&case).is_err(),
            "expected path policy rejection for {:?}",
            case
        );
    }

    // Depth > 32 rejected
    let too_deep: Vec<String> = (0..33).map(|i| format!("d{i}")).collect();
    assert!(validate_relative_path(&too_deep).is_err());

    // Total length > 240 rejected
    let too_long = vec!["a".repeat(121), "b".repeat(120)]; // 121 + 1 + 120 = 242
    assert!(validate_relative_path(&too_long).is_err());
}

// ============================================================================
// 4. Torrent Creator & Parser Round-Trip Tests
// ============================================================================

#[test]
fn torrent_create_and_parse_single_file_roundtrip() {
    let tmp = TempDir::new().unwrap();
    let src_file = tmp.path().join("archive.bin");
    // 600 KiB payload (spans multiple 256 KiB pieces!)
    let payload: Vec<u8> = (0..600 * 1024).map(|i| (i % 251) as u8).collect();
    fs::write(&src_file, &payload).unwrap();

    let out_torrent = tmp.path().join("archive.torrent");
    let trackers = vec![
        "udp://tracker.opentrackr.org:1337/announce".to_string(),
        "http://127.0.0.1:8080/announce".to_string(), // must be stripped
    ];

    let created = create_torrent_from_path(&src_file, &out_torrent, &trackers, false).unwrap();
    assert_eq!(created.name, "archive.bin");
    assert_eq!(created.total_size_bytes, payload.len() as u64);
    assert_eq!(created.file_count, 1);
    assert_eq!(created.info_hash.len(), 40);
    assert!(out_torrent.is_file());

    let bytes = fs::read(&out_torrent).unwrap();
    assert!(!bytes.windows(b"created by".len()).any(|key| key == b"created by"));
    let parsed = parse_torrent_bytes(&bytes).unwrap();
    assert_eq!(parsed.info_hash, created.info_hash);
    assert_eq!(parsed.name, "archive.bin");
    assert_eq!(parsed.total_size_bytes, payload.len() as u64);
    assert_eq!(parsed.piece_length, 256 * 1024);
    assert!(!parsed.is_private);
    assert_eq!(parsed.files.len(), 1);
    assert_eq!(parsed.files[0].index, 1);
    assert_eq!(parsed.files[0].path, "archive.bin");
    assert_eq!(parsed.files[0].size_bytes, payload.len() as u64);
    assert_eq!(
        parsed.trackers,
        vec!["udp://tracker.opentrackr.org:1337/announce"]
    );

    // Magnet URI produced by creator must parse back to identical info_hash & tracker
    let magnet = parse_magnet_uri(&created.magnet_uri).unwrap();
    assert_eq!(magnet.info_hash, created.info_hash);
    assert_eq!(magnet.display_name.as_deref(), Some("archive.bin"));
    assert_eq!(
        magnet.trackers,
        vec!["udp://tracker.opentrackr.org:1337/announce"]
    );
}

#[test]
fn torrent_create_and_parse_multi_file_directory_skips_symlinks() {
    let tmp = TempDir::new().unwrap();
    let folder = tmp.path().join("album");
    let sub = folder.join("bonus");
    fs::create_dir_all(&sub).unwrap();

    fs::write(folder.join("track01.flac"), vec![1u8; 4096]).unwrap();
    fs::write(sub.join("cover.jpg"), vec![2u8; 2048]).unwrap();

    // Place a symlink inside the directory — creator must skip it safely
    #[cfg(unix)]
    {
        let outside = tmp.path().join("secret.txt");
        fs::write(&outside, b"top-secret").unwrap();
        std::os::unix::fs::symlink(&outside, folder.join("leak.txt")).unwrap();
    }

    let out_torrent = tmp.path().join("album.torrent");
    let created = create_torrent_from_path(
        &folder,
        &out_torrent,
        &["https://tracker.example.com/announce".to_string()],
        true,
    )
    .unwrap();

    assert_eq!(created.name, "album");
    assert_eq!(created.file_count, 2);
    assert_eq!(created.total_size_bytes, 4096 + 2048);

    let parsed = parse_torrent_bytes(&fs::read(&out_torrent).unwrap()).unwrap();
    assert_eq!(parsed.info_hash, created.info_hash);
    assert_eq!(parsed.name, "album");
    assert_eq!(parsed.files.len(), 2);
    // Deterministic UTF-8 byte order: "bonus/cover.jpg" before "track01.flac"
    assert_eq!(parsed.files[0].index, 1);
    assert_eq!(parsed.files[0].path, "bonus/cover.jpg");
    assert_eq!(parsed.files[0].size_bytes, 2048);
    assert_eq!(parsed.files[1].index, 2);
    assert_eq!(parsed.files[1].path, "track01.flac");
    assert_eq!(parsed.files[1].size_bytes, 4096);
}

// ============================================================================
// 5. Magnet URI & SSRF Tracker Sanitization Tests
// ============================================================================

#[test]
fn magnet_parser_supports_hex_base32_and_filters_private_trackers() {
    // 40-char uppercase hex + mixed safe and unsafe trackers
    let hex_uri = concat!(
        "magnet:?xt=urn:btih:A9993E364706816ABA3E25717850C26C9CD0D89D",
        "&dn=Ubuntu+ISO",
        "&tr=https%3A%2F%2Ftracker.ubuntu.com%2Fannounce",
        "&tr=udp%3A%2F%2Ftracker.opentrackr.org%3A1337%2Fannounce",
        "&tr=http%3A%2F%2F127.0.0.1%3A6969%2Fannounce",
        "&tr=http%3A%2F%2Flocalhost%2Fannounce",
        "&tr=http%3A%2F%2F192.168.1.10%2Fannounce",
        "&tr=http%3A%2F%2F10.0.0.1%2Fannounce",
        "&tr=http%3A%2F%2F169.254.169.254%2Flatest",
        "&tr=http%3A%2F%2F%5B%3A%3A1%5D%2Fannounce",
        "&tr=http%3A%2F%2Fretracker.local%2Fannounce",
        "&tr=https%3A%2F%2Fuser%3Apass%40tracker.example.com%2Fannounce",
        "&tr=ftp%3A%2F%2Ftracker.example.com%2Fannounce",
        "&tr=udp%3A%2F%2Ftracker.example.com%2Fannounce" // missing port for udp
    );

    let parsed = parse_magnet_uri(hex_uri).unwrap();
    assert_eq!(parsed.info_hash, "a9993e364706816aba3e25717850c26c9cd0d89d");
    assert_eq!(parsed.display_name.as_deref(), Some("Ubuntu ISO"));
    assert_eq!(
        parsed.trackers,
        vec![
            "https://tracker.ubuntu.com/announce",
            "udp://tracker.opentrackr.org:1337/announce",
        ]
    );

    // 32-char RFC 4648 base32 for SHA-1("abc") = a9993e364706816aba3e25717850c26c9cd0d89d
    let base32_uri = "magnet:?xt=urn:btih:VGMT4NSHA2AWVOR6EVYXQUGCNSONBWE5&dn=Base32Test";
    let parsed_b32 = parse_magnet_uri(base32_uri).unwrap();
    assert_eq!(
        parsed_b32.info_hash,
        "a9993e364706816aba3e25717850c26c9cd0d89d"
    );
    assert_eq!(parsed_b32.display_name.as_deref(), Some("Base32Test"));

    // Invalid magnets rejected
    assert!(parse_magnet_uri("https://example.com").is_err());
    assert!(parse_magnet_uri("magnet:?dn=NoHash").is_err());
    assert!(parse_magnet_uri("magnet:?xt=urn:btih:notavalidhash").is_err());
    assert!(matches!(
        parse_magnet_uri("magnet:?xt=urn:btmh:1220abcdef"),
        Err(TorrentError::Unsupported(_))
    ));
}

// ============================================================================
// 6. Torrent Engine Config, Metadata Cache Hit, and Cache Clearing
// ============================================================================

#[tokio::test]
async fn torrent_engine_config_and_metadata_cache_work() {
    let tmp = TempDir::new().unwrap();
    let src_file = tmp.path().join("sample.dat");
    fs::write(&src_file, vec![42u8; 1024]).unwrap();

    let cache_dir = tmp.path().join("cache");
    fs::create_dir_all(&cache_dir).unwrap();

    // Create a torrent and seed it into cache_dir/<info_hash>.torrent
    let temp_torrent = tmp.path().join("temp.torrent");
    let created = create_torrent_from_path(&src_file, &temp_torrent, &[], false).unwrap();
    let cached_file = cache_dir.join(format!("{}.torrent", created.info_hash));
    fs::copy(&temp_torrent, &cached_file).unwrap();

    // resolve_magnet_metadata must hit the cache immediately without running aria2c!
    let (resolved_path, meta) = resolve_magnet_metadata(
        &PathBuf::from("/nonexistent/aria2c"),
        &created.magnet_uri,
        &cache_dir,
        None,
        TorrentSettings::default().privacy_modes(),
        Duration::from_secs(2),
    )
    .await
    .expect("cache hit must succeed without spawning aria2c");
    assert_eq!(resolved_path, cached_file);
    assert_eq!(meta.info_hash, created.info_hash);
    assert_eq!(meta.name, "sample.dat");

    // clear_metadata_cache frees the cached .torrent file
    let freed = clear_metadata_cache(&cache_dir).unwrap();
    assert!(freed > 0);
    assert!(!cached_file.exists());

    // Verify TorrentDownloadEngine trait metadata & CLI arg builder
    let cfg = TorrentRuntimeConfig {
        max_download_limit_kbps: 2048,
        max_upload_limit_kbps: 512,
        seed_after_download: true,
        seed_ratio_limit: 1.5,
        seed_time_minutes: 60,
        require_encryption: true,
        anonymous_mode: true,
        trackers_only: true,
        enable_ipv6_dht: true,
        listen_port: Some(51413),
        dht_listen_port: Some(51414),
        proxy_url: Some("http://127.0.0.1:8118".into()),
    };
    let engine = TorrentDownloadEngine::new(PathBuf::from("aria2c"), cfg.clone());
    assert_eq!(engine.kind(), DownloadEngineKind::Torrent);

    let args = build_aria2_args(&cfg, 6800, "secret123", tmp.path(), false);
    assert!(args.contains(&"--no-conf=true".to_string()));
    assert!(args.contains(&"--bt-enable-lpd=false".to_string()));
    assert!(args.contains(&"--bt-require-crypto=true".to_string()));
    assert!(args.contains(&"--bt-min-crypto-level=arc4".to_string()));
    assert!(args.contains(&"--peer-id-prefix=".to_string()));
    assert!(args.contains(&"--peer-agent=BitTorrent".to_string()));
    assert!(args.contains(&"--user-agent=BitTorrent".to_string()));
    assert!(args.contains(&"--enable-dht=false".to_string())); // trackers_only disables DHT
    assert!(args.contains(&"--enable-dht6=false".to_string()));
    assert!(args.contains(&"--enable-peer-exchange=false".to_string()));
    assert!(args.contains(&"--seed-ratio=1.50".to_string()));
    assert!(args.contains(&"--seed-time=60".to_string()));
    assert!(args.contains(&"--max-overall-download-limit=2048K".to_string()));
    assert!(args.contains(&"--max-overall-upload-limit=512K".to_string()));
    assert!(args.contains(&"--listen-port=51413".to_string()));
    assert!(args.contains(&"--dht-listen-port=51414".to_string()));
    assert!(args.contains(&"--http-proxy=http://127.0.0.1:8118".to_string()));
    assert!(args.contains(&"--https-proxy=http://127.0.0.1:8118".to_string()));
    assert!(args.contains(&"--ftp-proxy=http://127.0.0.1:8118".to_string()));
    assert!(args.contains(&"--no-proxy=".to_string()));

    let anonymous_only = TorrentRuntimeConfig {
        require_encryption: false,
        ..cfg.clone()
    };
    let args = build_aria2_args(&anonymous_only, 6800, "secret123", tmp.path(), false);
    assert!(args.contains(&"--bt-require-crypto=false".to_string()));
    assert!(!args.iter().any(|arg| arg.starts_with("--bt-min-crypto-level=")));
    assert!(args.contains(&"--peer-id-prefix=".to_string()));

    let encryption_only = TorrentRuntimeConfig { anonymous_mode: false, ..cfg };
    let args = build_aria2_args(&encryption_only, 6800, "secret123", tmp.path(), false);
    assert!(args.contains(&"--bt-min-crypto-level=arc4".to_string()));
    assert!(!args.iter().any(|arg| arg.starts_with("--peer-agent=")));
}

// ============================================================================
// 7. Internet P2P Link Parser & STUN-only ICE Policy Tests
// ============================================================================

#[test]
fn p2p_link_parser_accepts_trusted_origins_and_rejects_untrusted() {
    let session_id = "AbCdEfGh12345678_-Xy";
    let secret = "0123456789abcdefABCDEF_-0123456789abcdef";

    let primary = parse_p2p_share_link(&format!(
        "https://dd.denbych.com/s/{session_id}#{secret}"
    ))
    .unwrap();
    assert_eq!(primary.session_id, session_id);
    assert_eq!(primary.secret, secret);
    assert_eq!(primary.signaling_origin, DEFAULT_SIGNALING_ORIGIN);
    assert_eq!(
        primary.canonical_web_url,
        format!("https://dd.denbych.com/s/{session_id}#{secret}")
    );
    assert_eq!(
        primary.deep_link_url,
        format!("downdone://share?id={session_id}#{secret}")
    );
    // Display must redact the secret!
    let displayed = format!("{primary}");
    assert!(!displayed.contains(secret));
    assert!(displayed.contains(session_id));

    let legacy = parse_p2p_share_link(&format!(
        "https://downdone.denbych.com/s/{session_id}#{secret}"
    ))
    .unwrap();
    assert_eq!(legacy.session_id, session_id);
    assert_eq!(legacy.signaling_origin, "https://downdone.denbych.com");
    assert_eq!(
        legacy.canonical_web_url,
        format!("https://dd.denbych.com/s/{session_id}#{secret}")
    );

    let deep = parse_p2p_share_link(&format!("downdone://share?id={session_id}#{secret}")).unwrap();
    assert_eq!(deep.session_id, session_id);
    assert_eq!(deep.secret, secret);
    assert_eq!(deep.signaling_origin, DEFAULT_SIGNALING_ORIGIN);

    // Rejections
    assert!(parse_p2p_share_link(&format!(
        "http://dd.denbych.com/s/{session_id}#{secret}"
    ))
    .is_err());
    assert!(parse_p2p_share_link(&format!(
        "https://evil.example.com/s/{session_id}#{secret}"
    ))
    .is_err());
    assert!(matches!(
        parse_p2p_share_link(&format!("https://dd.denbych.com/s/{session_id}")),
        Err(P2pError::MissingSecret)
    ));
    assert!(parse_p2p_share_link(&format!(
        "https://dd.denbych.com/s/short#{secret}"
    ))
    .is_err());
    assert!(parse_p2p_share_link(&format!(
        "https://dd.denbych.com/s/{session_id}#short"
    ))
    .is_err());
    assert!(parse_p2p_share_link(&format!(
        "downdone://other?id={session_id}#{secret}"
    ))
    .is_err());
}

#[test]
fn p2p_ice_policy_enforces_strict_stun_only() {
    assert!(validate_ice_servers(&[DEFAULT_STUN_URL.to_string()]).is_ok());
    assert!(validate_ice_servers(&[
        "stun:dd.denbych.com:3478".to_string(),
        "stun:stun.example.org".to_string(),
    ])
    .is_ok());

    assert!(validate_ice_servers(&[]).is_err());
    assert!(matches!(
        validate_ice_servers(&["turn:relay.example.com:3478".to_string()]),
        Err(P2pError::RelayNotAllowed(_))
    ));
    assert!(matches!(
        validate_ice_servers(&["turns:relay.example.com:5349".to_string()]),
        Err(P2pError::RelayNotAllowed(_))
    ));
    assert!(validate_ice_servers(&["stun:user:pass@dd.denbych.com:3478".to_string()]).is_err());
    assert!(validate_ice_servers(&["https://dd.denbych.com".to_string()]).is_err());
}

// ============================================================================
// 8. P2P Manifest, Chunk Reader, and Atomic Staged Receiver Tests
// ============================================================================

#[test]
fn p2p_full_roundtrip_transfer_and_conflict_suffixing() {
    let src_dir = TempDir::new().unwrap();
    let dst_dir = TempDir::new().unwrap();

    let project = src_dir.path().join("project");
    let nested = project.join("docs");
    fs::create_dir_all(&nested).unwrap();

    let file_a = project.join("data.bin");
    let file_b = nested.join("readme.md");
    let payload_a: Vec<u8> = (0..300_000).map(|i| (i % 199) as u8).collect();
    let payload_b = b"# DownDone P2P\nVerified transfer!\n".to_vec();
    fs::write(&file_a, &payload_a).unwrap();
    fs::write(&file_b, &payload_b).unwrap();

    let (manifest, sources) = prepare_send_manifest(&[project.clone()]).unwrap();
    assert_eq!(manifest.root_name, "project");
    assert!(manifest.is_directory);
    assert_eq!(manifest.files.len(), 2);
    assert_eq!(manifest.total_bytes, (payload_a.len() + payload_b.len()) as u64);

    // Pre-create an existing `project` directory in destination to verify conflict suffixing
    fs::create_dir(dst_dir.path().join("project")).unwrap();

    let mut receiver = P2pReceiveSession::new(dst_dir.path(), manifest.clone()).unwrap();
    let staging_path = receiver.staging_dir().to_path_buf();
    assert!(staging_path.is_dir());

    // Stream every file in 64 KiB chunks via read_verified_chunk -> write_chunk -> verify_file
    for entry in &manifest.files {
        let src_path = &sources[entry.id as usize];
        let expected_sha = compute_file_sha256(src_path).unwrap();

        let mut offset = 0u64;
        while offset < entry.size_bytes {
            let chunk_len = ((entry.size_bytes - offset) as usize).min(65_536);
            let chunk = read_verified_chunk(src_path, offset, chunk_len).unwrap();
            let written = receiver.write_chunk(entry.id, offset, &chunk).unwrap();
            offset += chunk_len as u64;
            assert_eq!(written, offset);
        }

        let verified_sha = receiver.verify_file(entry.id, &expected_sha).unwrap();
        assert_eq!(verified_sha, expected_sha);
    }

    let published = receiver.finalize().unwrap();
    assert_eq!(published, dst_dir.path().join("project (2)"));
    assert!(!staging_path.exists(), "staging dir must be cleaned up after finalize");

    assert_eq!(fs::read(published.join("data.bin")).unwrap(), payload_a);
    assert_eq!(fs::read(published.join("docs/readme.md")).unwrap(), payload_b);
}

#[test]
fn p2p_receiver_rejects_tampered_data_and_cleans_staging() {
    let src_dir = TempDir::new().unwrap();
    let dst_dir = TempDir::new().unwrap();

    let src_file = src_dir.path().join("report.pdf");
    let original = b"Original untampered content for SHA-256 verification".to_vec();
    fs::write(&src_file, &original).unwrap();

    let (manifest, sources) = prepare_send_manifest(&[src_file.clone()]).unwrap();
    let expected_sha = compute_file_sha256(&sources[0]).unwrap();

    // Oversized chunk request must be rejected
    assert!(matches!(
        read_verified_chunk(&sources[0], 0, MAX_CHUNK_SIZE + 1),
        Err(P2pError::ChunkTooLarge { .. })
    ));

    let staging_path;
    {
        let mut receiver = P2pReceiveSession::new(dst_dir.path(), manifest.clone()).unwrap();
        staging_path = receiver.staging_dir().to_path_buf();

        let mut tampered = read_verified_chunk(&sources[0], 0, original.len()).unwrap();
        tampered[0] ^= 0xFF; // flip bits!
        receiver.write_chunk(0, 0, &tampered).unwrap();

        let err = receiver.verify_file(0, &expected_sha).unwrap_err();
        assert!(matches!(err, P2pError::ChecksumMismatch { file_id: 0, .. }));

        // Finalize must fail because file 0 is unverified
        assert!(matches!(
            receiver.finalize(),
            Err(P2pError::UnverifiedFile(0))
        ));
    }

    // Staging directory must be completely removed and destination must remain untouched
    assert!(!staging_path.exists());
    assert!(!dst_dir.path().join("report.pdf").exists());
}

#[test]
fn p2p_rejects_symlinks_and_unsafe_manifest_paths() {
    let tmp = TempDir::new().unwrap();
    let dst_dir = TempDir::new().unwrap();

    #[cfg(unix)]
    {
        let real_file = tmp.path().join("real.txt");
        fs::write(&real_file, b"hello").unwrap();
        let sym = tmp.path().join("link.txt");
        std::os::unix::fs::symlink(&real_file, &sym).unwrap();
        assert!(matches!(
            prepare_send_manifest(&[sym]),
            Err(P2pError::SymlinkRejected(_))
        ));
    }

    // Traversal manifest must be rejected before creating staging dir
    let evil_manifest = P2pManifest {
        root_name: "share".into(),
        is_directory: true,
        total_bytes: 5,
        files: vec![P2pManifestFile {
            id: 0,
            relative_path: "../escape.txt".into(),
            size_bytes: 5,
        }],
    };
    assert!(matches!(
        P2pReceiveSession::new(dst_dir.path(), evil_manifest),
        Err(P2pError::UnsafePath(_))
    ));

    // Windows reserved device name in manifest must also be rejected
    let reserved_manifest = P2pManifest {
        root_name: "share".into(),
        is_directory: true,
        total_bytes: 5,
        files: vec![P2pManifestFile {
            id: 0,
            relative_path: "sub/CON.txt".into(),
            size_bytes: 5,
        }],
    };
    assert!(matches!(
        P2pReceiveSession::new(dst_dir.path(), reserved_manifest),
        Err(P2pError::UnsafePath(_))
    ));
}

// ============================================================================
// 9. 6-Hour P2P Resume Store, Tail-Hash & Resumed Staged Receiver Tests
// ============================================================================

#[test]
fn p2p_resume_store_saves_loads_expires_and_prunes_checkpoints() {
    let tmp = TempDir::new().unwrap();
    let store = P2pResumeStore::new(tmp.path());

    assert_eq!(P2P_RESUME_WINDOW_SECS, 6 * 3600);
    assert_eq!(P2P_TAIL_HASH_LEN, 65_536);

    let manifest = P2pManifest {
        root_name: "archive.tar".into(),
        is_directory: false,
        total_bytes: 1_000_000,
        files: vec![P2pManifestFile {
            id: 0,
            relative_path: "archive.tar".into(),
            size_bytes: 1_000_000,
        }],
    };

    let created_at = 1_700_000_000u64;
    let checkpoint = P2pResumeCheckpoint {
        session_id: "Session_AbC-123".into(),
        resume_token_hex: "aa".repeat(32),
        resume_auth_key_hex: "bb".repeat(32),
        manifest: manifest.clone(),
        destination_dir: tmp.path().join("dest"),
        staging_dir: tmp.path().join("dest/.downdone-p2p-stage"),
        completed_file_ids: vec![],
        current_file_id: Some(0),
        current_file_offset: 131_072,
        created_at_unix: created_at,
        expires_at_unix: created_at + P2P_RESUME_WINDOW_SECS,
    };

    store.save(&checkpoint).unwrap();

    // Verify camelCase JSON format and Unix 0600 permissions
    let cp_path = store.checkpoint_path(&checkpoint.session_id).unwrap();
    assert!(cp_path.is_file());
    let raw_json = fs::read_to_string(&cp_path).unwrap();
    assert!(raw_json.contains("\"sessionId\""));
    assert!(raw_json.contains("\"resumeTokenHex\""));
    assert!(raw_json.contains("\"resumeAuthKeyHex\""));
    assert!(raw_json.contains("\"currentFileOffset\""));
    assert!(raw_json.contains("\"expiresAtUnix\""));
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mode = fs::metadata(&cp_path).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o600);
    }

    // Active within 6-hour window -> loads identically
    let loaded = store
        .load_at(&checkpoint.session_id, created_at + P2P_RESUME_WINDOW_SECS - 1)
        .unwrap()
        .expect("checkpoint should be valid before expiry");
    assert_eq!(loaded, checkpoint);

    // At or past expiry -> returns None and deletes file from disk
    let expired = store
        .load_at(&checkpoint.session_id, created_at + P2P_RESUME_WINDOW_SECS)
        .unwrap();
    assert!(expired.is_none());
    assert!(
        !cp_path.exists(),
        "expired checkpoint file must be deleted on load"
    );

    // prune_expired_at deletes only expired checkpoints and preserves fresh ones
    let mut old_cp = checkpoint.clone();
    old_cp.session_id = "old_session_01".into();
    old_cp.expires_at_unix = created_at + 100;

    let mut fresh_cp = checkpoint;
    fresh_cp.session_id = "fresh_session_02".into();
    fresh_cp.expires_at_unix = created_at + P2P_RESUME_WINDOW_SECS;

    store.save(&old_cp).unwrap();
    store.save(&fresh_cp).unwrap();

    let pruned = store.prune_expired_at(created_at + 100).unwrap();
    assert_eq!(pruned, 1);
    assert!(store.load_at(&old_cp.session_id, created_at).unwrap().is_none());
    assert!(store
        .load_at(&fresh_cp.session_id, created_at + 100)
        .unwrap()
        .is_some());

    store.remove(&fresh_cp.session_id).unwrap();
    assert!(store
        .load_at(&fresh_cp.session_id, created_at + 100)
        .unwrap()
        .is_none());
}

#[test]
fn p2p_tail_hash_computes_and_verifies_match_and_mismatch() {
    let tmp = TempDir::new().unwrap();
    let src_path = tmp.path().join("payload.bin");
    let data: Vec<u8> = (0..150_000).map(|i| ((i * 31) % 251) as u8).collect();
    fs::write(&src_path, &data).unwrap();

    // Offset 0 -> None
    assert_eq!(compute_tail_hash(&src_path, 0).unwrap(), None);
    assert!(verify_sender_tail_hash(&src_path, 0, "").unwrap());
    assert!(!verify_sender_tail_hash(&src_path, 0, &"00".repeat(32)).unwrap());

    // Offset smaller than 64 KiB -> hashes [0..offset)
    let small_offset = 10_000u64;
    let small_hash = compute_tail_hash(&src_path, small_offset)
        .unwrap()
        .expect("non-zero offset must return a tail hash");
    assert_eq!(small_hash.len(), 64);
    assert!(verify_sender_tail_hash(&src_path, small_offset, &small_hash).unwrap());
    assert!(verify_sender_tail_hash(&src_path, small_offset, &small_hash.to_uppercase()).unwrap());

    // Offset larger than 64 KiB -> hashes exact last 65,536 bytes [offset-65536..offset)
    let large_offset = 120_000u64;
    let large_hash = compute_tail_hash(&src_path, large_offset)
        .unwrap()
        .expect("large offset must return a tail hash");
    assert!(verify_sender_tail_hash(&src_path, large_offset, &large_hash).unwrap());

    // Mutate a byte inside the 64 KiB tail window -> mismatch!
    let mut tampered_tail = data.clone();
    tampered_tail[(large_offset as usize) - 10] ^= 0xFF;
    let tampered_path = tmp.path().join("tampered.bin");
    fs::write(&tampered_path, &tampered_tail).unwrap();
    assert!(!verify_sender_tail_hash(&tampered_path, large_offset, &large_hash).unwrap());

    // Malformed / wrong-length hex -> false
    assert!(!verify_sender_tail_hash(&src_path, large_offset, "deadbeef").unwrap());
    assert!(!verify_sender_tail_hash(&src_path, large_offset, &"z".repeat(64)).unwrap());

    // Offset past file length -> OutOfBounds error
    assert!(matches!(
        compute_tail_hash(&src_path, data.len() as u64 + 1),
        Err(P2pError::OutOfBounds(_))
    ));
}

#[test]
fn p2p_partial_receive_resumes_truncates_and_verifies_full_sha256() {
    let src_dir = TempDir::new().unwrap();
    let dst_dir = TempDir::new().unwrap();

    let bundle = src_dir.path().join("bundle");
    fs::create_dir_all(&bundle).unwrap();

    let file0_path = bundle.join("alpha.bin");
    let file1_path = bundle.join("beta.bin");
    let payload0: Vec<u8> = (0..40_000).map(|i| (i % 173) as u8).collect();
    let payload1: Vec<u8> = (0..220_000).map(|i| ((i * 7) % 241) as u8).collect();
    fs::write(&file0_path, &payload0).unwrap();
    fs::write(&file1_path, &payload1).unwrap();

    let (manifest, sources) = prepare_send_manifest(&[bundle.clone()]).unwrap();
    let sha0 = compute_file_sha256(&sources[0]).unwrap();
    let sha1 = compute_file_sha256(&sources[1]).unwrap();

    // Phase 1: Receive file 0 completely, receive 130,000 bytes of file 1, then simulate disconnect.
    let staging_dir;
    let checkpoint_offset = 100_000u64;
    {
        let mut session = P2pReceiveSession::new(dst_dir.path(), manifest.clone()).unwrap();
        staging_dir = session.staging_dir().to_path_buf();

        // Complete & verify file 0
        let c0 = read_verified_chunk(&sources[0], 0, payload0.len()).unwrap();
        session.write_chunk(0, 0, &c0).unwrap();
        assert_eq!(session.finish_file(0, &sha0).unwrap(), sha0);

        // Partially write file 1: write 100,000 valid bytes + 10,000 trailing bytes (simulating
        // unacknowledged/dirty tail beyond checkpoint_offset that truncate_file_to must strip!)
        let part_a = read_verified_chunk(&sources[1], 0, checkpoint_offset as usize).unwrap();
        session.write_chunk(1, 0, &part_a).unwrap();
        let dirty_tail = vec![0xEEu8; 10_000];
        session.write_chunk(1, checkpoint_offset, &dirty_tail).unwrap();

        assert!(session.file_stage_path(1).unwrap().is_file());

        // Preserve staging on drop for 6-hour resume
        session.keep_staging_on_drop(true);
    }
    assert!(
        staging_dir.is_dir(),
        "staging directory must survive drop when keep_staging_on_drop(true)"
    );

    // Phase 2: Reopen session via resume_existing, verify tail hash at checkpoint_offset,
    // truncate dirty tail, stream remaining bytes, verify full-file SHA-256, and finalize!
    let mut resumed =
        P2pReceiveSession::resume_existing(manifest.clone(), dst_dir.path(), &staging_dir, &[0])
            .unwrap();

    let tail_hash = resumed
        .compute_file_tail_hash(1, checkpoint_offset)
        .unwrap()
        .expect("tail hash must be present for non-zero offset");
    assert!(verify_sender_tail_hash(&sources[1], checkpoint_offset, &tail_hash).unwrap());

    resumed.truncate_file_to(1, checkpoint_offset).unwrap();
    assert_eq!(
        fs::metadata(resumed.file_stage_path(1).unwrap())
            .unwrap()
            .len(),
        checkpoint_offset
    );

    let mut offset = checkpoint_offset;
    while offset < payload1.len() as u64 {
        let len = ((payload1.len() as u64 - offset) as usize).min(32_768);
        let chunk = read_verified_chunk(&sources[1], offset, len).unwrap();
        let written = resumed.write_chunk(1, offset, &chunk).unwrap();
        offset += len as u64;
        assert_eq!(written, offset);
    }

    // finish_file must check full-file SHA-256 across [0..checkpoint_offset) + [checkpoint_offset..end)
    let verified_sha1 = resumed.finish_file(1, &sha1).unwrap();
    assert_eq!(verified_sha1, sha1);

    let published = resumed.finalize().unwrap();
    assert_eq!(published, dst_dir.path().join("bundle"));
    assert!(!staging_dir.exists(), "staging dir must be removed on finalize");
    assert_eq!(fs::read(published.join("alpha.bin")).unwrap(), payload0);
    assert_eq!(fs::read(published.join("beta.bin")).unwrap(), payload1);
}

#[test]
fn p2p_resumed_file_with_tampered_prefix_fails_full_sha256_verification() {
    let src_dir = TempDir::new().unwrap();
    let dst_dir = TempDir::new().unwrap();

    let file_path = src_dir.path().join("video.bin");
    let payload: Vec<u8> = (0..180_000).map(|i| (i % 223) as u8).collect();
    fs::write(&file_path, &payload).unwrap();

    let (manifest, sources) = prepare_send_manifest(&[file_path]).unwrap();
    let expected_sha = compute_file_sha256(&sources[0]).unwrap();

    let resume_offset = 100_000u64;
    let staging_dir;
    let stage_file_path;
    {
        let mut session = P2pReceiveSession::new(dst_dir.path(), manifest.clone()).unwrap();
        staging_dir = session.staging_dir().to_path_buf();
        stage_file_path = session.file_stage_path(0).unwrap().to_path_buf();
        let first_part = read_verified_chunk(&sources[0], 0, resume_offset as usize).unwrap();
        session.write_chunk(0, 0, &first_part).unwrap();
        session.keep_staging_on_drop(true);
    }

    // Tamper with byte 0 (BEFORE the 64 KiB tail window, so tail hash at 100_000 still matches,
    // proving why truncate_file_to MUST re-hash [0..offset) for full-file SHA-256!)
    let mut staged_bytes = fs::read(&stage_file_path).unwrap();
    staged_bytes[0] ^= 0xFF;
    fs::write(&stage_file_path, &staged_bytes).unwrap();

    let mut resumed =
        P2pReceiveSession::resume_existing(manifest, dst_dir.path(), &staging_dir, &[]).unwrap();

    // Tail hash at 100_000 covers [34_464..100_000) so it matches the sender
    let tail_hash = resumed
        .compute_file_tail_hash(0, resume_offset)
        .unwrap()
        .unwrap();
    assert!(verify_sender_tail_hash(&sources[0], resume_offset, &tail_hash).unwrap());

    resumed.truncate_file_to(0, resume_offset).unwrap();
    let remainder = read_verified_chunk(
        &sources[0],
        resume_offset,
        payload.len() - resume_offset as usize,
    )
    .unwrap();
    resumed.write_chunk(0, resume_offset, &remainder).unwrap();

    // Full-file SHA-256 MUST catch the tampered byte 0!
    assert!(matches!(
        resumed.finish_file(0, &expected_sha),
        Err(P2pError::ChecksumMismatch { file_id: 0, .. })
    ));
}
