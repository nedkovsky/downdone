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
    assert!(!args.iter().any(|a| a.contains("RCLONE_RC_")));
    assert!(build_download_args("r:a", Path::new("d"), true, None, None)
        .contains(&"--create-empty-src-dirs".to_string()));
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
    std::fs::remove_file(&dest).unwrap();
    spec.allow_overwrite = false;
    let mut failure = step(1, "", "transfer failed");
    failure.write_partial = true;
    runner.steps.lock().unwrap().push_back(failure);
    assert!(execute_rclone_transfer(&service, &spec, callback)
        .await
        .is_err());
    assert!(!dest.exists());
}

#[tokio::test]
async fn transfer_retries_auth_and_syncs_updated_config_token() {
    let root = tempfile::tempdir().unwrap();
    let session = RcloneRuntimeSession::new(root.path()).unwrap();
    let runner = TestRunner::default();
    let mut success = step(0, "", "");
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
