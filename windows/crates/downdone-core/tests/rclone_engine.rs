use downdone_core::rclone::*;
use std::path::Path;

#[test]
fn models_paths_and_order() {
    let mut files: Vec<RemoteFile> = serde_json::from_str(r#"[{"Name":"file10"},{"Name":"File2","ModTime":"2024-01-01T12:00:00Z"},{"Name":"folder","IsDir":true,"ModTime":"2024-01-01T12:00:00.123Z"}]"#).unwrap();
    sort_remote_files(&mut files);
    assert_eq!(
        files.iter().map(|f| f.name.as_str()).collect::<Vec<_>>(),
        ["folder", "File2", "file10"]
    );
    assert!(files[0].mod_time.is_some());
    assert!(files[1].mod_time.is_some());
    let item = files[1].to_storage_item("abc", "/parent/");
    assert_eq!(item.id, "abc:parent/File2");
    assert_eq!(item.size, Some(0));
    assert_eq!(rclone_path("remote:", "/a/"), "remote:a");
    assert_eq!(joined_remote_path("/a/", "/b/"), "a/b");
}
#[test]
fn logs_and_arguments() {
    let clean = sanitized_error_message(
        "2024/01/01 12:00:00 ERROR : last error was: token=abc Bearer xyz secret=foo",
    );
    assert_eq!(clean, "token=*** Bearer *** secret=***");
    assert_eq!(
        sanitized_error_message(&"я".repeat(1501)).chars().count(),
        1501
    );
    assert_eq!(
        extract_json_log_error("{\"level\":\"error\",\"msg\":\"bad\"}\n"),
        "bad"
    );
    let mut buffer = JsonLogLineBuffer::new();
    assert!(buffer.push(b"{\"stats\":{\"bytes\":-1,").is_empty());
    let stats = buffer.push(b"\"totalBytes\":0,\"eta\":-1}}\n");
    assert_eq!(stats[0].bytes, 0);
    assert_eq!(stats[0].eta, None);
    assert_eq!(stats[0].total_bytes, None);
    buffer.push(b"{\"stats\":{\"bytes\":2}}");
    assert_eq!(buffer.flush()[0].bytes, 2);
    let args = build_download_args(
        "remote:--dry-run",
        Path::new("destination"),
        false,
        None,
        Some("127.0.0.1:123"),
    );
    assert_eq!(&args[..3], ["copyto", "remote:--dry-run", "destination"]);
    assert!(!args.contains(&"--inplace".to_string()));
    assert!(RCLONE_PARTIAL_SUFFIX.len() <= 16);
    assert_eq!(RCLONE_PARTIAL_SUFFIX, ".downdone.part");
    assert!(args
        .windows(2)
        .any(|w| w == ["--partial-suffix", ".downdone.part"]));
    assert!(args.windows(2).any(|w| w == ["--retries-sleep", "5s"]));
    assert!(!args.iter().any(|a| a.contains("RCLONE_RC_")));
    assert!(build_download_args("r:a", Path::new("d"), true, None, None)
        .contains(&"--create-empty-src-dirs".to_string()));

    let serve_args = build_serve_http_args(
        "YD:folder",
        "127.0.0.1:4567",
        Path::new("/tmp/files.raw"),
        Some(Path::new("/tmp/rclone.conf")),
    );
    assert_eq!(&serve_args[..3], ["serve", "http", "YD:folder"]);
    assert!(serve_args
        .windows(2)
        .any(|w| w == ["--addr", "127.0.0.1:4567"]));
    assert!(serve_args.contains(&"--read-only".to_string()));
    assert!(serve_args.contains(&"--no-modtime".to_string()));
    assert!(serve_args
        .windows(2)
        .any(|w| w == ["--files-from-raw", "/tmp/files.raw"]));
    assert!(!serve_args.iter().any(|a| a.contains("RCLONE_USER")));

    let conf = build_rclone_http_aria2_conf(6800, "rpcsecret", "user1", "pass1");
    assert!(conf.contains("http-user=user1\n"));
    assert!(conf.contains("http-passwd=pass1\n"));
    assert!(conf.contains("no-proxy=127.0.0.1\n"));
    assert!(conf.contains("continue=true\n"));
    assert!(conf.contains("split=8\n"));
    assert!(conf.contains("auto-save-interval=60\n"));
    assert!(conf.contains("file-allocation=none\n"));

    let aria2_args = build_rclone_http_aria2_args(Path::new("/tmp/aria2.conf"));
    assert!(aria2_args.contains(&"--conf-path=/tmp/aria2.conf".to_string()));
    assert!(aria2_args.contains(&"--continue=true".to_string()));
    assert!(aria2_args.contains(&"--split=8".to_string()));
    assert!(aria2_args.contains(&"--auto-save-interval=60".to_string()));
    assert!(aria2_args.contains(&"--file-allocation=none".to_string()));
    assert!(!aria2_args.iter().any(|a| a.contains("http-passwd")));

    assert_eq!(
        split_remote_source("YD:folder/sub/file.bin"),
        Some(("YD:folder/sub".into(), "file.bin".into()))
    );
    assert_eq!(
        split_remote_source("YD:file.bin"),
        Some(("YD:".into(), "file.bin".into()))
    );
    assert_eq!(split_remote_source("YD:"), None);
    assert_eq!(split_remote_source("YD:../escape.bin"), None);
    assert_eq!(split_remote_source("YD:folder/../escape.bin"), None);
    assert_eq!(split_remote_source("/tmp/local.bin"), None);
    assert_eq!(split_remote_source(r"C:\Users\demo\local.bin"), None);
    assert_eq!(split_remote_source("C:/Users/demo/local.bin"), None);
}

use async_trait::async_trait;
use base64::{engine::general_purpose::STANDARD, Engine};
use chrono::{DateTime, TimeZone, Utc};
use downdone_core::{
    cloud::{
        coordinator::{
            Clock, CloudCredentialCoordinator, CoordinatorConfig, PreflightRefreshResult,
            TokenRefreshProvider,
        },
        providers::CloudAccountCredentials,
        runtime_session::RcloneRuntimeSession,
    },
    platform::{
        PlatformError, ProcessOutputHandler, ProcessResult, ProcessRunning, ProcessStream,
        SecretStore,
    },
};
use std::{
    collections::{BTreeMap, HashMap, VecDeque},
    sync::{
        atomic::{AtomicUsize, Ordering},
        Arc, Mutex,
    },
    time::Duration,
};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use uuid::Uuid;

#[test]
fn storage_items_sort_folders_first_naturally_and_case_insensitively() {
    let files: Vec<RemoteFile> = serde_json::from_str(r#"[{"Name":"file10"},{"Name":"folder10","IsDir":true},{"Name":"File2"},{"Name":"Folder2","IsDir":true}]"#).unwrap();
    let mut items: Vec<_> = files.iter().map(|f| f.to_storage_item("id", "")).collect();
    sort_storage_items(&mut items);
    assert_eq!(
        items.iter().map(|i| i.name.as_str()).collect::<Vec<_>>(),
        ["Folder2", "folder10", "File2", "file10"]
    );
}

async fn rc_response(response: String) -> (Option<RcloneStatsSnapshot>, String) {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let endpoint = RcloneRCEndpoint {
        port: listener.local_addr().unwrap().port(),
        username: "user".into(),
        password: "pass:word".into(),
    };
    let env = endpoint.env_vars();
    let expected_auth = format!(
        "Authorization: Basic {}",
        STANDARD.encode(format!(
            "{}:{}",
            env["RCLONE_RC_USER"], env["RCLONE_RC_PASS"]
        ))
    );
    let server = tokio::spawn(async move {
        let (mut stream, _) = listener.accept().await.unwrap();
        let mut request = Vec::new();
        let mut buf = [0; 1024];
        loop {
            let n = stream.read(&mut buf).await.unwrap();
            assert!(n > 0);
            request.extend_from_slice(&buf[..n]);
            if request.windows(4).any(|w| w == b"\r\n\r\n") && request.ends_with(b"{}") {
                break;
            }
        }
        stream.write_all(response.as_bytes()).await.unwrap();
        String::from_utf8(request).unwrap()
    });
    let result = RcloneRCClient::new(endpoint).fetch_stats().await;
    let request = server.await.unwrap();
    assert!(request.starts_with("POST /core/stats HTTP/1.1\r\n"));
    assert!(request.lines().any(|line| line == expected_auth));
    (result, request)
}

#[tokio::test]
async fn rc_client_handles_json_chunked_redirect_and_refused_connection() {
    let body = r#"{"bytes":42,"totalBytes":100}"#;
    let (stats, _) = rc_response(format!(
        "HTTP/1.1 200 OK\r\nContent-Length: {}\r\n\r\n{}",
        body.len(),
        body
    ))
    .await;
    let stats = stats.unwrap();
    assert_eq!(stats.bytes, 42);
    assert_eq!(stats.total_bytes, Some(100));
    let (stats, _) = rc_response(format!(
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n{:x}\r\n{}\r\n0\r\n\r\n",
        body.len(),
        body
    ))
    .await;
    assert_eq!(stats.unwrap().bytes, 42);
    let (stats, _) =
        rc_response("HTTP/1.1 302 Found\r\nLocation: /other\r\nContent-Length: 0\r\n\r\n".into())
            .await;
    assert!(stats.is_none());
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    drop(listener);
    assert!(RcloneRCClient::new(RcloneRCEndpoint {
        port,
        username: "u".into(),
        password: "p".into()
    })
    .fetch_stats()
    .await
    .is_none());
}

#[derive(Default)]
struct TestSecrets(Mutex<HashMap<Uuid, String>>);
impl SecretStore for TestSecrets {
    fn save_token(&self, token: &str, id: Uuid) -> Result<(), PlatformError> {
        self.0.lock().unwrap().insert(id, token.into());
        Ok(())
    }
    fn read_token(&self, id: Uuid) -> Result<Option<String>, PlatformError> {
        Ok(self.0.lock().unwrap().get(&id).cloned())
    }
    fn delete_token(&self, id: Uuid) -> Result<(), PlatformError> {
        self.0.lock().unwrap().remove(&id);
        Ok(())
    }
}
struct TestClock;
impl Clock for TestClock {
    fn now(&self) -> DateTime<Utc> {
        Utc.with_ymd_and_hms(2024, 1, 1, 0, 0, 0).unwrap()
    }
}
struct TestRefresh(AtomicUsize);
#[async_trait]
impl TokenRefreshProvider for TestRefresh {
    async fn refresh(&self, _: Uuid, _: &CloudAccountCredentials) -> PreflightRefreshResult {
        self.0.fetch_add(1, Ordering::SeqCst);
        PreflightRefreshResult::Refreshed(test_token("refreshed"))
    }
}
fn test_token(value: &str) -> String {
    format!(r#"{{"access_token":"{value}","expiry":"2030-01-01T00:00:00Z"}}"#)
}
fn test_credentials() -> CloudAccountCredentials {
    CloudAccountCredentials {
        client_id: None,
        client_secret: None,
        options: BTreeMap::new(),
        token: test_token("original"),
    }
}
fn managed_mode(id: Uuid) -> RcloneConfigMode {
    RcloneConfigMode::ManagedCloud {
        remote_name: "remote".into(),
        backend_type: "drive".into(),
        app_account_id: id,
        initial_credentials: test_credentials(),
    }
}
fn coordinator(secrets: Arc<TestSecrets>, refresh: Arc<TestRefresh>) -> CloudCredentialCoordinator {
    CloudCredentialCoordinator::new(
        secrets,
        refresh,
        Arc::new(TestClock),
        CoordinatorConfig::default(),
    )
}
struct Step {
    result: ProcessResult,
    write_partial: bool,
    updated_token: Option<String>,
    progress: bool,
}
fn step(code: i32, stdout: &str, stderr: &str) -> Step {
    Step {
        result: ProcessResult {
            exit_code: code,
            stdout: stdout.as_bytes().to_vec(),
            stderr: stderr.as_bytes().to_vec(),
            timed_out: false,
        },
        write_partial: false,
        updated_token: None,
        progress: false,
    }
}
#[derive(Default)]
struct TestRunner {
    steps: Mutex<VecDeque<Step>>,
    calls: Mutex<Vec<(Vec<String>, String)>>,
}
#[async_trait]
impl ProcessRunning for TestRunner {
    async fn run(
        &self,
        _: &Path,
        args: &[String],
        _: Duration,
        _: Option<&HashMap<String, String>>,
        handler: Option<ProcessOutputHandler>,
    ) -> Result<ProcessResult, PlatformError> {
        let config_path = args
            .iter()
            .position(|a| a == "--config")
            .map(|i| &args[i + 1]);
        let config = config_path
            .map(|p| std::fs::read_to_string(p).unwrap())
            .unwrap_or_default();
        self.calls.lock().unwrap().push((args.to_vec(), config));
        let step = self
            .steps
            .lock()
            .unwrap()
            .pop_front()
            .expect("unexpected process invocation");
        if step.write_partial {
            std::fs::write(&args[2], "partial").unwrap();
        }
        if let Some(token) = step.updated_token {
            std::fs::write(
                config_path.unwrap(),
                format!("[remote]\ntype = drive\ntoken = {token}\n"),
            )
            .unwrap();
        }
        if step.progress {
            handler.unwrap()(
                ProcessStream::Stderr,
                b"{\"stats\":{\"bytes\":17,\"totalBytes\":30}}\n",
            );
        }
        Ok(step.result)
    }
}

#[tokio::test]
async fn list_directory_maps_sorts_and_retries_one_auth_failure() {
    let root = tempfile::tempdir().unwrap();
    let session = RcloneRuntimeSession::new(root.path()).unwrap();
    let runner = TestRunner::default();
    let listing =
        r#"[{"Name":"file10","Size":10},{"Name":"folder","IsDir":true},{"Name":"file2","Size":2}]"#;
    runner.steps.lock().unwrap().push_back(step(0, listing, ""));
    let service = RcloneService::new(
        Path::new("rclone"),
        &runner,
        &session,
        None,
        RcloneConfigMode::Standard,
    );
    let items = service
        .list_directory("remote:", "/parent/", "conn")
        .await
        .unwrap();
    assert_eq!(
        items.iter().map(|i| i.name.as_str()).collect::<Vec<_>>(),
        ["folder", "file2", "file10"]
    );
    assert_eq!(items[1].id, "conn:parent/file2");
    assert_eq!(items[1].size, Some(2));
    assert_eq!(
        &runner.calls.lock().unwrap()[0].0[..],
        ["lsjson", "remote:parent", "--max-depth", "1"]
    );

    let runner = TestRunner::default();
    runner
        .steps
        .lock()
        .unwrap()
        .extend([step(1, "", "401 unauthorized"), step(0, listing, "")]);
    let secrets = Arc::new(TestSecrets::default());
    let refresh = Arc::new(TestRefresh(AtomicUsize::new(0)));
    let coordinator = coordinator(secrets, refresh.clone());
    let service = RcloneService::new(
        Path::new("rclone"),
        &runner,
        &session,
        Some(&coordinator),
        managed_mode(Uuid::new_v4()),
    );
    assert_eq!(
        service
            .list_directory("remote", "parent", "conn")
            .await
            .unwrap()
            .len(),
        3
    );
    assert_eq!(refresh.0.load(Ordering::SeqCst), 1);
    let calls = runner.calls.lock().unwrap();
    assert_eq!(calls.len(), 2);
    assert!(calls[0].1.contains(&test_token("original")));
    assert!(calls[1].1.contains(&test_token("refreshed")));
}

#[tokio::test]
async fn transfer_conflict_overwrite_progress_and_partial_cleanup() {
    let root = tempfile::tempdir().unwrap();
    let session = RcloneRuntimeSession::new(root.path()).unwrap();
    let runner = TestRunner::default();
    let service = RcloneService::new(
        Path::new("rclone"),
        &runner,
        &session,
        None,
        RcloneConfigMode::Standard,
    );
    let dest = root.path().join("file");
    std::fs::write(&dest, "existing").unwrap();
    let mut spec = RcloneDownloadSpec {
        source_spec: "remote:file".into(),
        dest_path: dest.clone(),
        is_directory: false,
        allow_overwrite: false,
        expected_size: None,
    };
    let progress = Arc::new(Mutex::new(Vec::new()));
    let sink = progress.clone();
    let callback: ProgressCallback = Arc::new(move |s| sink.lock().unwrap().push(s.bytes));
    assert!(matches!(
        execute_rclone_transfer(&service, &spec, callback.clone()).await,
        Err(RcloneError::DestinationExists(_))
    ));
    assert!(runner.calls.lock().unwrap().is_empty());
    spec.allow_overwrite = true;
    let mut success = step(0, "", "");
    success.progress = true;
    runner.steps.lock().unwrap().push_back(success);
    execute_rclone_transfer(&service, &spec, callback.clone())
        .await
        .unwrap();
    assert_eq!(*progress.lock().unwrap(), [17]);
    assert!(dest.exists());

    // Failure never deletes destination file, and cleans orphaned *.downdone.part files.
    let orphaned_part = root.path().join("file.abc123.downdone.part");
    std::fs::write(&orphaned_part, "partial").unwrap();
    let failure = step(1, "", "transfer failed");
    runner.steps.lock().unwrap().push_back(failure);
    assert!(execute_rclone_transfer(&service, &spec, callback)
        .await
        .is_err());
    assert!(dest.exists());
    assert!(!orphaned_part.exists());
}

#[tokio::test]
async fn transfer_retries_auth_and_syncs_updated_config_token() {
    let root = tempfile::tempdir().unwrap();
    let session = RcloneRuntimeSession::new(root.path()).unwrap();
    let runner = TestRunner::default();
    let mut success = step(0, "", "");
    success.write_partial = true;
    success.updated_token = Some(test_token("back-synced"));
    runner
        .steps
        .lock()
        .unwrap()
        .extend([step(1, "", "401 unauthorized"), success]);
    let secrets = Arc::new(TestSecrets::default());
    let refresh = Arc::new(TestRefresh(AtomicUsize::new(0)));
    let coordinator = coordinator(secrets.clone(), refresh.clone());
    let id = Uuid::new_v4();
    let service = RcloneService::new(
        Path::new("rclone"),
        &runner,
        &session,
        Some(&coordinator),
        managed_mode(id),
    );
    let spec = RcloneDownloadSpec {
        source_spec: "remote:file".into(),
        dest_path: root.path().join("file"),
        is_directory: false,
        allow_overwrite: false,
        expected_size: None,
    };
    execute_rclone_transfer(&service, &spec, Arc::new(|_| {}))
        .await
        .unwrap();
    assert_eq!(refresh.0.load(Ordering::SeqCst), 1);
    let calls = runner.calls.lock().unwrap();
    assert_eq!(calls.len(), 2);
    assert!(calls[0].1.contains(&test_token("original")));
    assert!(calls[1].1.contains(&test_token("refreshed")));
    let stored: CloudAccountCredentials =
        serde_json::from_str(&secrets.read_token(id).unwrap().unwrap()).unwrap();
    assert_eq!(stored.token, test_token("back-synced"));
}

#[tokio::test]
async fn transfer_verifies_destination_existence_and_expected_size_after_zero_exit() {
    let root = tempfile::tempdir().unwrap();
    let session = RcloneRuntimeSession::new(root.path()).unwrap();
    let runner = TestRunner::default();
    let dest = root.path().join("verified.bin");
    runner.steps.lock().unwrap().push_back(step(0, "", ""));
    let service = RcloneService::new(
        Path::new("rclone"),
        &runner,
        &session,
        None,
        RcloneConfigMode::Standard,
    );
    let mut spec = RcloneDownloadSpec {
        source_spec: "remote:verified.bin".into(),
        dest_path: dest.clone(),
        is_directory: false,
        allow_overwrite: false,
        expected_size: Some(7),
    };
    let err = execute_rclone_transfer(&service, &spec, Arc::new(|_| {}))
        .await
        .unwrap_err();
    assert!(err.to_string().contains("verification failed"));

    // Size mismatch when exit_code == 0 fails verification.
    let mut wrong_size = step(0, "", "");
    wrong_size.write_partial = true; // writes "partial" (7 bytes), expect 100
    runner.steps.lock().unwrap().push_back(wrong_size);
    spec.expected_size = Some(100);
    let err = execute_rclone_transfer(&service, &spec, Arc::new(|_| {}))
        .await
        .unwrap_err();
    assert!(err.to_string().contains("size mismatch"));

    // Unknown size (e.g. Google Docs export with expected_size = None) passes if file exists.
    spec.allow_overwrite = true;
    spec.expected_size = None;
    runner.steps.lock().unwrap().push_back(step(0, "", ""));
    execute_rclone_transfer(&service, &spec, Arc::new(|_| {}))
        .await
        .unwrap();
}

#[test]
fn rclone_engine_pause_eligibility_and_http_sidecar_preparation() {
    use downdone_core::{
        downloads::{DownloadEngine, RcloneDownloadEngine},
        models::download_job::{DownloadEngineKind, DownloadJob, LinkResourceType, PersistedDownloadJob},
    };
    let root = tempfile::tempdir().unwrap();
    let helpers = root.path().join("helpers");
    std::fs::create_dir_all(&helpers).unwrap();
    let fake_rclone = helpers.join("rclone");
    let fake_aria2 = helpers.join(if cfg!(windows) { "aria2c.exe" } else { "aria2c" });
    std::fs::write(&fake_rclone, b"").unwrap();
    std::fs::write(&fake_aria2, b"").unwrap();
    let session = Arc::new(RcloneRuntimeSession::new(root.path()).unwrap());

    let engine = RcloneDownloadEngine {
        rclone_path: fake_rclone,
        runner: Arc::new(TestRunner::default()),
        session: session.clone(),
        coordinator: None,
        mode: RcloneConfigMode::Standard,
    };

    let make_job = |remote: &str, source: &str, is_dir: bool, expected: Option<i64>| {
        let mut job = DownloadJob::from(PersistedDownloadJob {
            id: Uuid::new_v4(),
            account_id: "acc".into(),
            remote_name: remote.into(),
            public_key: None,
            provider_id: "yandex-disk".into(),
            engine_id: DownloadEngineKind::Rclone,
            direction: downdone_core::models::download_job::JobDirection::Download,
            destination_remote_path: String::new(),
            is_directory: is_dir,
            resource_type: if is_dir {
                LinkResourceType::Folder
            } else {
                LinkResourceType::File
            },
            source_path: source.into(),
            name: "item".into(),
            local_path: root.path().join("out").to_string_lossy().into_owned(),
            expected_size: expected,
            allow_overwrite: false,
            metadata: BTreeMap::new(),
            added_at: Utc::now(),
            status: downdone_core::models::download_job::DownloadStatus::Downloading,
            started_at: None,
            completed_at: None,
            bytes_downloaded: 0,
            total_bytes: expected,
            error_message: None,
            torrent: None,
            media_options_json: None,
            selected_torrent_files: None,
            torrent_metadata_path: None,
            provider_label: None,
            media_thumbnail_url: None,
            schema_version: 4,
        });
        job.persisted.status = downdone_core::models::download_job::DownloadStatus::Downloading;
        job
    };

    // Folders always support pause.
    assert!(engine.supports_pause(&make_job("YD", "Folder", true, None)));
    // Remote single files >= 1 MiB support pause when aria2c is available.
    assert!(engine.supports_pause(&make_job("YD", "big.bin", false, Some(1024 * 1024))));
    // Small (< 1 MiB), unknown size (Google Docs), or local paths fall back and cannot pause.
    assert!(!engine.supports_pause(&make_job("YD", "small.bin", false, Some(1024 * 1024 - 1))));
    assert!(!engine.supports_pause(&make_job("YD", "doc.gdoc", false, None)));
    assert!(!engine.supports_pause(&make_job("YD", "doc.gdoc", false, Some(0))));
    assert!(!engine.supports_pause(&make_job("", "/tmp/local.bin", false, Some(2 * 1024 * 1024))));

    // Engine without aria2c binary cannot pause single files, even >= 1 MiB.
    let engine_no_aria2 = RcloneDownloadEngine {
        rclone_path: root.path().join("isolated-rclone"),
        runner: Arc::new(TestRunner::default()),
        session,
        coordinator: None,
        mode: RcloneConfigMode::Standard,
    };
    assert!(!engine_no_aria2.supports_pause(&make_job("YD", "big.bin", false, Some(5 * 1024 * 1024))));
    assert!(engine_no_aria2.supports_pause(&make_job("YD", "Folder", true, None)));

    // Sidecar and orphaned .aria2 control file handling.
    let dest = root.path().join("big.bin");
    let aria2_file = aria2_state_path(&dest);
    let sidecar_file = rclone_http_sidecar_path(&dest);
    std::fs::write(&aria2_file, b"orphan").unwrap();
    prepare_rclone_http_destination(&dest, "YD:big.bin", Some(2_000_000), false).unwrap();
    assert!(!aria2_file.exists());
    assert!(sidecar_file.exists());

    // Resuming matching partial + .aria2 + sidecar succeeds even with allow_overwrite == false.
    std::fs::write(&dest, b"partial-bytes").unwrap();
    std::fs::write(&aria2_file, b"control").unwrap();
    prepare_rclone_http_destination(&dest, "YD:big.bin", Some(2_000_000), false).unwrap();

    // Mismatched source against existing partial + .aria2 fails without allow_overwrite.
    let err = prepare_rclone_http_destination(&dest, "YD:other.bin", Some(2_000_000), false)
        .unwrap_err();
    assert!(matches!(err, RcloneError::DestinationExists(_)));

    // allow_overwrite = true removes stale existing file without .aria2 so aria2c never splices.
    let overwrite_dest = root.path().join("replace.bin");
    std::fs::write(&overwrite_dest, b"old-data").unwrap();
    prepare_rclone_http_destination(&overwrite_dest, "YD:replace.bin", Some(2_000_000), true)
        .unwrap();
    assert!(!overwrite_dest.exists());

    // cleanup_rclone_http_partial_files removes partial + .aria2 + sidecar when .aria2 exists.
    cleanup_rclone_http_partial_files(&dest);
    assert!(!dest.exists());
    assert!(!aria2_file.exists());
    assert!(!sidecar_file.exists());
}

#[tokio::test]
async fn rclone_folder_pause_and_resume_preserves_directory() {
    use downdone_core::{
        downloads::{
            DownloadEngine, DownloadManager, DownloadManagerConfig, DownloadRequest,
            RcloneDownloadEngine,
        },
        models::download_job::{DownloadEngineKind, DownloadStatus, LinkResourceType},
        platform::SleepProtecting,
        stores::DownloadHistoryStore,
    };

    #[derive(Default)]
    struct NoopSleep;
    impl SleepProtecting for NoopSleep {
        fn acquire(&self) {}
        fn release(&self) {}
        fn is_active(&self) -> bool {
            false
        }
    }

    struct FolderPauseRunner {
        dest_dir: std::path::PathBuf,
        calls: AtomicUsize,
        first_started: Arc<tokio::sync::Notify>,
    }
    #[async_trait]
    impl ProcessRunning for FolderPauseRunner {
        async fn run(
            &self,
            _: &Path,
            _: &[String],
            _: Duration,
            _: Option<&HashMap<String, String>>,
            _: Option<ProcessOutputHandler>,
        ) -> Result<ProcessResult, PlatformError> {
            let n = self.calls.fetch_add(1, Ordering::SeqCst);
            std::fs::create_dir_all(&self.dest_dir).unwrap();
            if n == 0 {
                self.first_started.notify_one();
                std::future::pending::<()>().await;
                unreachable!()
            }
            Ok(ProcessResult {
                exit_code: 0,
                stdout: vec![],
                stderr: vec![],
                timed_out: false,
            })
        }
    }

    let root = tempfile::tempdir().unwrap();
    let session = Arc::new(RcloneRuntimeSession::new(root.path()).unwrap());
    let folder_dest = root.path().join("MyFolder");
    let first_started = Arc::new(tokio::sync::Notify::new());
    let runner = Arc::new(FolderPauseRunner {
        dest_dir: folder_dest.clone(),
        calls: AtomicUsize::new(0),
        first_started: first_started.clone(),
    });
    let engine = Arc::new(RcloneDownloadEngine {
        rclone_path: "rclone".into(),
        runner: runner.clone(),
        session,
        coordinator: None,
        mode: RcloneConfigMode::Standard,
    });
    let mut engines: HashMap<DownloadEngineKind, Arc<dyn DownloadEngine>> = HashMap::new();
    engines.insert(DownloadEngineKind::Rclone, engine);

    let manager = DownloadManager::new(
        DownloadHistoryStore::new(root.path().join("store")),
        Arc::new(NoopSleep),
        engines,
        Arc::new(TestClock),
        DownloadManagerConfig::default(),
    )
    .unwrap();

    let id = manager.enqueue(vec![DownloadRequest {
        account_id: "acc".into(),
        remote_name: "YD".into(),
        public_key: None,
        provider_id: "yandex-disk".into(),
        engine_id: DownloadEngineKind::Rclone,
        direction: downdone_core::models::download_job::JobDirection::Download,
        destination_remote_path: String::new(),
        is_directory: true,
        resource_type: LinkResourceType::Folder,
        source_path: "MyFolder".into(),
        name: "MyFolder".into(),
        local_path: folder_dest.to_string_lossy().into_owned(),
        expected_size: None,
        allow_overwrite: false,
        metadata: BTreeMap::new(),
        torrent: None,
        transient_source_url: None,
    }])[0];

    first_started.notified().await;
    assert!(manager.can_pause(&manager.jobs()[0]));
    manager.pause(id).await;
    assert_eq!(manager.jobs()[0].persisted.status, DownloadStatus::Paused);
    assert!(folder_dest.is_dir());

    manager.resume(id);
    for _ in 0..40 {
        if manager.jobs()[0].persisted.status == DownloadStatus::Completed {
            break;
        }
        tokio::task::yield_now().await;
        tokio::time::sleep(Duration::from_millis(5)).await;
    }
    assert_eq!(manager.jobs()[0].persisted.status, DownloadStatus::Completed);
    assert_eq!(runner.calls.load(Ordering::SeqCst), 2);
}

#[test]
fn upload_arguments_copy_only_and_protect_conflicts() {
    let source = Path::new("/tmp/local source folder");
    let args = build_upload_args(source, "YD:parent/name", false, false, None, None);
    assert_eq!(
        &args[..3],
        ["copyto", "/tmp/local source folder", "YD:parent/name"]
    );
    assert!(args.contains(&"--ignore-existing".to_string()));
    assert!(!args.iter().any(|a| matches!(
        a.as_str(),
        "sync" | "move" | "delete" | "deletefile" | "--partial-suffix"
    )));

    let replace = build_upload_args(source, "YD:parent/name", false, true, None, None);
    assert!(!replace.contains(&"--ignore-existing".to_string()));

    let folder = build_upload_args(source, "YD:parent/folder", true, false, None, None);
    assert_eq!(&folder[..3], ["copy", "/tmp/local source folder", "YD:parent/folder"]);
    assert!(folder.contains(&"--create-empty-src-dirs".to_string()));
    assert!(folder.contains(&"--ignore-existing".to_string()));
}

fn upload_job(
    source: &Path,
    destination: &str,
    is_directory: bool,
) -> downdone_core::models::download_job::DownloadJob {
    use downdone_core::models::download_job::{
        DownloadJob, JobDirection, LinkResourceType, PersistedDownloadJob,
    };
    DownloadJob::from(PersistedDownloadJob {
        id: Uuid::new_v4(),
        account_id: "acc".into(),
        remote_name: "YD".into(),
        public_key: None,
        provider_id: "yandex-disk".into(),
        engine_id: downdone_core::models::download_job::DownloadEngineKind::Rclone,
        direction: JobDirection::Upload,
        destination_remote_path: destination.into(),
        is_directory,
        resource_type: if is_directory {
            LinkResourceType::Folder
        } else {
            LinkResourceType::File
        },
        source_path: source.to_string_lossy().into_owned(),
        name: source.file_name().unwrap().to_string_lossy().into_owned(),
        local_path: source.to_string_lossy().into_owned(),
        expected_size: None,
        allow_overwrite: false,
        metadata: BTreeMap::new(),
        added_at: Utc::now(),
        status: downdone_core::models::download_job::DownloadStatus::Downloading,
        started_at: None,
        completed_at: None,
        bytes_downloaded: 0,
        total_bytes: None,
        error_message: None,
        torrent: None,
        media_options_json: None,
        selected_torrent_files: None,
        torrent_metadata_path: None,
        provider_label: None,
        media_thumbnail_url: None,
        schema_version: 5,
    })
}

#[tokio::test]
async fn fake_runner_upload_progress_failure_and_permission() {
    use downdone_core::{
        downloads::{DownloadEngine, DownloadExecutionOutcome, JobControl, RcloneDownloadEngine},
        rclone::service::RcloneConfigMode,
    };

    let root = tempfile::tempdir().unwrap();
    let source = root.path().join("source file.txt");
    std::fs::write(&source, b"local bytes").unwrap();
    let runner = Arc::new(TestRunner::default());
    let mut success = step(0, "", "");
    success.progress = true;
    runner.steps.lock().unwrap().push_back(success);
    let engine = RcloneDownloadEngine {
        rclone_path: "rclone".into(),
        runner: runner.clone(),
        session: Arc::new(RcloneRuntimeSession::new(root.path()).unwrap()),
        coordinator: None,
        mode: RcloneConfigMode::Standard,
    };
    let progress = Arc::new(Mutex::new(Vec::new()));
    let sink = progress.clone();
    let outcome = engine
        .execute(
            &upload_job(&source, "parent/source file.txt", false),
            JobControl::default(),
            Arc::new(move |p| sink.lock().unwrap().push(p)),
        )
        .await;
    assert_eq!(outcome, DownloadExecutionOutcome::Completed);
    assert_eq!(std::fs::read(&source).unwrap(), b"local bytes");
    let snapshots = progress.lock().unwrap();
    assert!(snapshots.iter().any(|p| p.bytes_downloaded == 17));
    assert!(snapshots.iter().any(|p| p.total_bytes == Some(30)));
    drop(snapshots);
    let calls = runner.calls.lock().unwrap();
    assert_eq!(
        calls[0].0[..3],
        [
            "copyto",
            source.to_string_lossy().as_ref(),
            "YD:parent/source file.txt"
        ]
    );
    assert!(calls[0].0.contains(&"--ignore-existing".to_string()));
    drop(calls);

    let runner = Arc::new(TestRunner::default());
    runner
        .steps
        .lock()
        .unwrap()
        .push_back(step(1, "", "transfer failed"));
    let engine = RcloneDownloadEngine {
        rclone_path: "rclone".into(),
        runner: runner.clone(),
        session: Arc::new(RcloneRuntimeSession::new(root.path()).unwrap()),
        coordinator: None,
        mode: RcloneConfigMode::Standard,
    };
    let outcome = engine
        .execute(
            &upload_job(&source, "parent/source file.txt", false),
            JobControl::default(),
            Arc::new(|_| {}),
        )
        .await;
    assert!(
        matches!(outcome, DownloadExecutionOutcome::Failed(ref m) if m.contains("transfer failed"))
    );
    assert_eq!(std::fs::read(&source).unwrap(), b"local bytes");

    let runner = Arc::new(TestRunner::default());
    runner
        .steps
        .lock()
        .unwrap()
        .push_back(step(1, "", "403 Forbidden: insufficient permissions"));
    let engine = RcloneDownloadEngine {
        rclone_path: "rclone".into(),
        runner: runner.clone(),
        session: Arc::new(RcloneRuntimeSession::new(root.path()).unwrap()),
        coordinator: None,
        mode: RcloneConfigMode::Standard,
    };
    let outcome = engine
        .execute(
            &upload_job(&source, "parent/source file.txt", false),
            JobControl::default(),
            Arc::new(|_| {}),
        )
        .await;
    assert!(matches!(
        outcome,
        DownloadExecutionOutcome::Failed(ref m)
            if m == downdone_core::downloads::upload::UPLOAD_PERMISSION_DENIED_MARKER
    ));

    // Malformed persisted destinations are rejected before any process starts.
    let runner = Arc::new(TestRunner::default());
    let engine = RcloneDownloadEngine {
        rclone_path: "rclone".into(),
        runner: runner.clone(),
        session: Arc::new(RcloneRuntimeSession::new(root.path()).unwrap()),
        coordinator: None,
        mode: RcloneConfigMode::Standard,
    };
    let outcome = engine
        .execute(
            &upload_job(&source, "../escape.txt", false),
            JobControl::default(),
            Arc::new(|_| {}),
        )
        .await;
    assert!(matches!(outcome, DownloadExecutionOutcome::Failed(ref m) if m.contains("invalid")));
    assert!(runner.calls.lock().unwrap().is_empty());
}

#[tokio::test]
async fn actual_rclone_local_backend_upload_preserves_tree_and_conflicts() {
    use std::process::Command;

    if Command::new("rclone").arg("version").output().is_err() {
        eprintln!("rclone not available; skipping local-backend integration test");
        return;
    }
    let root = tempfile::tempdir().unwrap();
    let source = root.path().join("source folder");
    let target = root.path().join("target");
    std::fs::create_dir_all(source.join("empty dir")).unwrap();
    std::fs::create_dir_all(&target).unwrap();
    std::fs::write(source.join("visible.txt"), b"visible").unwrap();
    std::fs::write(source.join(".hidden"), b"hidden").unwrap();
    std::fs::write(source.join("юникод с пробелами.txt"), b"unicode").unwrap();
    let config = root.path().join("rclone.conf");
    std::fs::write(&config, "[dest]\ntype = local\n").unwrap();

    let run = |allow_overwrite: bool| {
        let destination = format!("dest:{}", target.join("uploaded folder").display());
        let args = build_upload_args(
            &source,
            &destination,
            true,
            allow_overwrite,
            Some(&config),
            None,
        );
        let output = Command::new("rclone").args(&args).output().unwrap();
        assert!(
            output.status.success(),
            "rclone failed: {}",
            String::from_utf8_lossy(&output.stderr)
        );
    };
    run(false);
    let uploaded = target.join("uploaded folder");
    assert_eq!(std::fs::read(uploaded.join("visible.txt")).unwrap(), b"visible");
    assert_eq!(std::fs::read(uploaded.join(".hidden")).unwrap(), b"hidden");
    assert_eq!(
        std::fs::read(uploaded.join("юникод с пробелами.txt")).unwrap(),
        b"unicode"
    );
    assert!(uploaded.join("empty dir").is_dir());

    // Conflict without replacement keeps the remote file and still copies new files.
    std::fs::write(source.join("visible.txt"), b"changed").unwrap();
    std::fs::write(source.join("new.txt"), b"new").unwrap();
    run(false);
    assert_eq!(
        std::fs::read(uploaded.join("visible.txt")).unwrap(),
        b"visible"
    );
    assert_eq!(std::fs::read(uploaded.join("new.txt")).unwrap(), b"new");
    assert_eq!(std::fs::read(source.join("visible.txt")).unwrap(), b"changed");

    // Explicit replacement changes only the confirmed item; source stays intact.
    run(true);
    assert_eq!(
        std::fs::read(uploaded.join("visible.txt")).unwrap(),
        b"changed"
    );
    assert_eq!(std::fs::read(source.join("visible.txt")).unwrap(), b"changed");
}
