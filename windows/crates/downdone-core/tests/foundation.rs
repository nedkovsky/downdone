use downdone_core::{
    models::{account::AppAccountRecord, download_job::*},
    stores::{AccountStore, DownloadHistoryStore},
};
use serde_json::{json, Value};
use std::fs;
use tempfile::tempdir;
use url::Url;
use uuid::Uuid;

fn basic() -> Value {
    json!({"id": Uuid::new_v4(), "localPath": "/tmp/out", "status": "failed"})
}
fn job(value: Value) -> DownloadJob {
    serde_json::from_value::<PersistedDownloadJob>(value)
        .unwrap()
        .into()
}

#[test]
fn legacy_accounts_and_private_write() {
    let dir = tempdir().unwrap();
    let store = AccountStore::new(dir.path().join("data"));
    fs::create_dir(dir.path().join("data")).unwrap();
    let path = dir.path().join("data/accounts.json");
    fs::write(&path, json!([{"id":Uuid::new_v4(),"displayName":"A","remoteName":"YD","createdAt":"2020-01-02T03:04:05Z"}]).to_string()).unwrap();
    let records: Vec<AppAccountRecord> = store.load().unwrap();
    assert_eq!(records[0].provider_id, "yandex-disk");
    assert_eq!(records[0].schema_version, 1);
    store.save(&records).unwrap();
    store.save(&records).unwrap();
    let out: Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
    assert_eq!(out[0]["schemaVersion"], 2);
    assert!(out[0].get("token").is_none());
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        assert_eq!(
            fs::metadata(path).unwrap().permissions().mode() & 0o777,
            0o600
        );
    }
}
#[test]
fn legacy_defaults_and_versions() {
    let dir = tempdir().unwrap();
    let store = DownloadHistoryStore::new(dir.path());
    for version in 1..=3 {
        let mut entries = Vec::new();
        for (provider, expected) in [
            ("media", DownloadEngineKind::Ytdlp),
            ("p2p-share", DownloadEngineKind::P2pShare),
            ("torrent", DownloadEngineKind::Torrent),
            ("http", DownloadEngineKind::Aria2),
            ("other", DownloadEngineKind::PublicHttp),
        ] {
            let mut v = basic();
            v["providerID"] = json!(provider);
            v["publicKey"] = json!("key");
            v["schemaVersion"] = json!(version);
            v["isDirectory"] = json!(true);
            let j = job(v.clone());
            assert_eq!(j.persisted.engine_id, expected);
            assert_eq!(j.persisted.resource_type, LinkResourceType::Folder);
            entries.push(v);
        }
        let v = basic();
        let j = job(v.clone());
        assert_eq!(j.persisted.provider_id, "yandex-disk");
        assert_eq!(j.persisted.schema_version, 1);
        assert!(j.persisted.allow_overwrite);
        assert_eq!(j.persisted.engine_id, DownloadEngineKind::Rclone);
        assert_eq!(j.persisted.resource_type, LinkResourceType::File);
        entries.push(v);
        fs::write(
            dir.path().join("download-history.json"),
            json!(entries).to_string(),
        )
        .unwrap();
        let jobs = store.load().unwrap();
        store.save(&jobs).unwrap();
        let out: Value =
            serde_json::from_slice(&fs::read(dir.path().join("download-history.json")).unwrap())
                .unwrap();
        assert!(out
            .as_array()
            .unwrap()
            .iter()
            .all(|v| v["schemaVersion"] == 4));
    }
}
#[test]
fn torrent_roundtrip_and_transients() {
    let dir = tempdir().unwrap();
    let store = DownloadHistoryStore::new(dir.path());
    let mut v = basic();
    v["engineID"] = json!("lanShare");
    v["torrent"] = json!({"metadata":{"infoHash":"abc","name":"n","controlName":"c","files":[{"index":1,"pathComponents":["a"],"length":12}],"totalSize":12,"pieceLength":16,"isPrivate":false,"sourceKind":"torrentFile","sanitizedMagnet":"magnet:?xt=x","warnings":[]},"selectedIndices":[1],"output":{"rootName":"n","controlName":"c","isDirectory":true,"relativePaths":{"1":"a"},"warnings":[]}});
    let mut j = job(v);
    j.speed = Some(8.0);
    j.eta = Some(2.0);
    j.transient_source_url = Some(Url::parse("https://example.com/secret").unwrap());
    j.stage = Some("x".into());
    j.peer_count = Some(1);
    store.save(&[j.clone()]).unwrap();
    let text = fs::read_to_string(dir.path().join("download-history.json")).unwrap();
    for forbidden in [
        "speed",
        "eta\"",
        "transientSource",
        "stage",
        "peerCount",
        "secret",
    ] {
        assert!(!text.contains(forbidden), "{forbidden}");
    }
    let loaded = store.load().unwrap();
    assert_eq!(loaded[0].persisted.torrent, j.persisted.torrent);
    assert_eq!(loaded[0].persisted.engine_id, DownloadEngineKind::LanShare);
}
#[test]
fn recovery_and_corruption() {
    let dir = tempdir().unwrap();
    let store = DownloadHistoryStore::new(dir.path());
    let path = dir.path().join("download-history.json");
    let statuses = [
        "queued",
        "preparing",
        "downloading",
        "paused",
        "completed",
        "failed",
        "cancelled",
        "interrupted",
    ];
    let mut values: Vec<_> = statuses
        .iter()
        .map(|s| {
            let mut v = basic();
            v["status"] = json!(s);
            v
        })
        .collect();
    values.push(json!({"bad":true}));
    fs::write(&path, json!(values).to_string()).unwrap();
    let jobs = store.load().unwrap();
    assert_eq!(jobs.len(), 8);
    for (i, j) in jobs.iter().enumerate() {
        assert_eq!(
            serde_json::to_value(j.persisted.status).unwrap(),
            json!(if i < 3 { "interrupted" } else { statuses[i] })
        );
        assert!(j.speed.is_none() && j.eta.is_none());
    }
    for bad in ["{", "{}"] {
        fs::write(&path, bad).unwrap();
        assert!(store.load().unwrap().is_empty());
    }
    assert_eq!(fs::read_dir(dir.path()).unwrap().count(), 2);
    let accounts = AccountStore::new(dir.path());
    fs::write(dir.path().join("accounts.json"), "null").unwrap();
    assert!(accounts.load().unwrap().is_empty());
}
#[test]
fn helpers_match_swift() {
    let mut j = job(basic());
    j.persisted.remote_name = " YD: ".into();
    j.persisted.source_path = "///foo/bar//".into();
    assert_eq!(j.source_spec(), "YD:foo/bar");
    j.persisted.source_path = "///".into();
    assert_eq!(j.source_spec(), "YD:");
    j.persisted.remote_name = " ".into();
    assert_eq!(j.source_spec(), "///");
    assert!(j.is_retryable());
    j.persisted.status = DownloadStatus::Paused;
    assert!(!j.is_retryable());
    j.persisted.status = DownloadStatus::Failed;
    for engine in [
        DownloadEngineKind::Webkit,
        DownloadEngineKind::LanShare,
        DownloadEngineKind::Torrent,
        DownloadEngineKind::P2pShare,
    ] {
        j.persisted.engine_id = engine;
        assert!(!j.is_retryable());
    }
    j.persisted.engine_id = DownloadEngineKind::P2pShare;
    j.transient_source_url = Some(Url::parse("https://example.com").unwrap());
    assert!(j.is_retryable());
    j.persisted.engine_id = DownloadEngineKind::Rclone;
    j.transient_source_url = None;
    j.persisted
        .metadata
        .insert("browserDownload".into(), "true".into());
    assert!(!j.is_retryable());
}
