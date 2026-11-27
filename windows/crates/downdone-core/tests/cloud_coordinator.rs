use async_trait::async_trait;
use chrono::{DateTime, TimeZone, Utc};
use downdone_core::{
    cloud::{
        account_manager::{
            classify_preflight_failure, generate_remote_name, is_authorization_failure,
        },
        coordinator::{
            Clock, CloudCredentialCoordinator, CoordinatorConfig, PreflightFailure,
            PreflightRefreshResult, TokenRefreshProvider,
        },
        providers::CloudAccountCredentials,
        rclone_config::RcloneRemoteConfig,
        runtime_session::RcloneRuntimeSession,
    },
    platform::{PlatformError, SecretStore},
};
use std::{
    collections::{BTreeMap, HashMap, HashSet},
    sync::{
        atomic::{AtomicUsize, Ordering},
        Arc, Mutex,
    },
    time::Duration,
};
use uuid::Uuid;

#[derive(Default)]
struct Secrets {
    data: Mutex<HashMap<Uuid, String>>,
    fail: Mutex<bool>,
    saves: AtomicUsize,
    deletes: AtomicUsize,
}
impl SecretStore for Secrets {
    fn save_token(&self, token: &str, id: Uuid) -> Result<(), PlatformError> {
        if *self.fail.lock().unwrap() {
            return Err(PlatformError::Other("write failure".into()));
        }
        self.saves.fetch_add(1, Ordering::SeqCst);
        self.data.lock().unwrap().insert(id, token.into());
        Ok(())
    }
    fn read_token(&self, id: Uuid) -> Result<Option<String>, PlatformError> {
        Ok(self.data.lock().unwrap().get(&id).cloned())
    }
    fn delete_token(&self, id: Uuid) -> Result<(), PlatformError> {
        self.deletes.fetch_add(1, Ordering::SeqCst);
        self.data.lock().unwrap().remove(&id);
        Ok(())
    }
}
struct ManualClock(Mutex<DateTime<Utc>>);
impl Clock for ManualClock {
    fn now(&self) -> DateTime<Utc> {
        *self.0.lock().unwrap()
    }
}
struct Refresh {
    calls: AtomicUsize,
    result: Mutex<PreflightRefreshResult>,
    delay: Duration,
}
#[async_trait]
impl TokenRefreshProvider for Refresh {
    async fn refresh(&self, _: Uuid, _: &CloudAccountCredentials) -> PreflightRefreshResult {
        self.calls.fetch_add(1, Ordering::SeqCst);
        tokio::time::sleep(self.delay).await;
        self.result.lock().unwrap().clone()
    }
}
fn token(value: &str, expiry: &str) -> String {
    format!(r#"{{"access_token":"{value}","expiry":"{expiry}"}}"#)
}
fn credentials(token: String) -> CloudAccountCredentials {
    CloudAccountCredentials {
        client_id: None,
        client_secret: None,
        options: BTreeMap::new(),
        token,
    }
}
fn setup(
    result: PreflightRefreshResult,
) -> (
    CloudCredentialCoordinator,
    Arc<Secrets>,
    Arc<Refresh>,
    Arc<ManualClock>,
) {
    let secrets = Arc::new(Secrets::default());
    let refresh = Arc::new(Refresh {
        calls: AtomicUsize::new(0),
        result: Mutex::new(result),
        delay: Duration::from_millis(20),
    });
    let clock = Arc::new(ManualClock(Mutex::new(
        Utc.with_ymd_and_hms(2024, 1, 1, 0, 0, 0).unwrap(),
    )));
    (
        CloudCredentialCoordinator::new(
            secrets.clone(),
            refresh.clone(),
            clock.clone(),
            CoordinatorConfig::default(),
        ),
        secrets,
        refresh,
        clock,
    )
}
fn valid() -> String {
    token("old", "2030-01-01T00:00:00Z")
}
fn expired() -> String {
    token("old", "2020-01-01T00:00:00Z")
}
#[tokio::test]
async fn commits_are_versioned_and_generation_guarded() {
    let (coordinator, secrets, _, _) = setup(PreflightRefreshResult::Unchanged);
    let id = Uuid::new_v4();
    let initial = credentials(valid());
    let lease = coordinator
        .begin_operation(id, initial.clone(), None)
        .await
        .unwrap();
    for bad in ["", "not json", r#"{"refresh_token":"only"}"#] {
        assert!(coordinator.checkpoint_operation(&lease, bad).is_none());
    }
    *secrets.fail.lock().unwrap() = true;
    assert!(coordinator
        .checkpoint_operation(&lease, &token("new", "2030-01-01T00:00:00Z"))
        .is_none());
    *secrets.fail.lock().unwrap() = false;
    let next = coordinator
        .end_operation(&lease, Some(&token("new", "2030-01-01T00:00:00Z")))
        .unwrap();
    assert_eq!(next.version, 2);
    assert!(coordinator
        .end_operation(&lease, Some(&token("stale", "2030-01-01T00:00:00Z")))
        .is_none());
    coordinator.reconnect(id, initial.clone()).unwrap();
    assert!(coordinator.checkpoint_operation(&next, &valid()).is_none());
    let fresh = coordinator
        .begin_operation(id, initial, None)
        .await
        .unwrap();
    assert_eq!(fresh.generation, 2);
    coordinator.delete(id).unwrap();
    assert!(coordinator
        .checkpoint_operation(&fresh, &token("late", "2030-01-01T00:00:00Z"))
        .is_none());
    assert!(secrets.read_token(id).unwrap().is_none());
}
#[tokio::test]
async fn refresh_is_shared_and_backoff_fails_closed() {
    let refreshed = token("new", "2030-01-01T00:00:00Z");
    let (coordinator, _, provider, clock) =
        setup(PreflightRefreshResult::Refreshed(refreshed.clone()));
    let id = Uuid::new_v4();
    let mut tasks = Vec::new();
    for _ in 0..6 {
        let c = coordinator.clone();
        tasks.push(tokio::spawn(async move {
            c.begin_operation(id, credentials(expired()), None)
                .await
                .unwrap()
        }));
    }
    for task in tasks {
        let lease = task.await.unwrap();
        assert_eq!(lease.version, 2);
        assert_eq!(lease.credentials.token, refreshed);
    }
    assert_eq!(provider.calls.load(Ordering::SeqCst), 1);
    let id = Uuid::new_v4();
    *provider.result.lock().unwrap() = PreflightRefreshResult::Failed(PreflightFailure::Timeout);
    assert_eq!(
        coordinator
            .begin_operation(id, credentials(expired()), None)
            .await
            .unwrap_err()
            .failure,
        PreflightFailure::Timeout
    );
    assert_eq!(
        coordinator
            .begin_operation(id, credentials(expired()), None)
            .await
            .unwrap_err()
            .failure,
        PreflightFailure::CooldownRetry
    );
    *clock.0.lock().unwrap() += chrono::Duration::seconds(11);
    assert!(coordinator
        .begin_operation(id, credentials(expired()), None)
        .await
        .is_err());
    assert_eq!(coordinator.backoff_state(id).unwrap().last_backoff_secs, 20);
}
#[tokio::test]
async fn final_sync_happens_on_error_and_config_is_removed() {
    let (coordinator, secrets, _, _) = setup(PreflightRefreshResult::Unchanged);
    let id = Uuid::new_v4();
    let lease = coordinator
        .begin_operation(id, credentials(valid()), None)
        .await
        .unwrap();
    let dir = tempfile::tempdir().unwrap();
    let session = RcloneRuntimeSession::new(dir.path()).unwrap();
    let updated = token("updated", "2030-01-01T00:00:00Z");
    let config = RcloneRemoteConfig {
        remote_name: "test".into(),
        backend_type: "drive".into(),
        token_json: valid(),
        options: BTreeMap::new(),
    };
    let saved_path = Arc::new(Mutex::new(None));
    let target = saved_path.clone();
    let new_token = updated.clone();
    let result = coordinator
        .with_remote_config(&session, lease, config, move |path| async move {
            *target.lock().unwrap() = Some(path.clone());
            std::fs::write(path, format!("[test]\ntype = drive\ntoken = {new_token}\n")).unwrap();
            Err::<(), _>("failed")
        })
        .await
        .unwrap();
    assert_eq!(result, Err("failed"));
    let path = saved_path.lock().unwrap().clone().unwrap();
    assert!(!path.parent().unwrap().exists());
    let stored: CloudAccountCredentials =
        serde_json::from_str(&secrets.read_token(id).unwrap().unwrap()).unwrap();
    assert_eq!(stored.token, updated);
}
#[test]
fn account_helpers_classify_and_deduplicate() {
    let name = generate_remote_name("google-drive", "Привет Мир", &HashSet::new());
    assert_eq!(name, "GD_privet_mir");
    assert_eq!(
        generate_remote_name("google-drive", "Привет Мир", &HashSet::from([name])),
        "GD_privet_mir_2"
    );
    for (s, expected) in [
        ("invalid_grant", PreflightFailure::InvalidGrant),
        ("too many requests", PreflightFailure::RateLimit),
        ("context deadline exceeded", PreflightFailure::Timeout),
        ("connection refused", PreflightFailure::Network),
    ] {
        assert_eq!(classify_preflight_failure(s, false, false), expected);
    }
    assert!(is_authorization_failure("HTTP 401"));
    assert!(!is_authorization_failure("network down"));
}
#[tokio::test]
async fn cancelled_waiter_does_not_cancel_refresh_and_deleted_state_stays_deleted() {
    let (coordinator, secrets, provider, _) = setup(PreflightRefreshResult::Refreshed(token(
        "new",
        "2030-01-01T00:00:00Z",
    )));
    let id = Uuid::new_v4();
    let c = coordinator.clone();
    let first =
        tokio::spawn(async move { c.begin_operation(id, credentials(expired()), None).await });
    tokio::time::sleep(Duration::from_millis(5)).await;
    let c = coordinator.clone();
    let second =
        tokio::spawn(async move { c.begin_operation(id, credentials(expired()), None).await });
    first.abort();
    let lease = second.await.unwrap().unwrap();
    assert_eq!(lease.version, 2);
    assert_eq!(provider.calls.load(Ordering::SeqCst), 1);
    let other = Uuid::new_v4();
    let c = coordinator.clone();
    let pending =
        tokio::spawn(async move { c.begin_operation(other, credentials(expired()), None).await });
    tokio::time::sleep(Duration::from_millis(5)).await;
    coordinator.delete(other).unwrap();
    assert_eq!(pending.await.unwrap().unwrap().generation, 0);
    assert!(secrets.read_token(other).unwrap().is_none());
}
#[tokio::test]
async fn reconnect_during_refresh_preserves_new_generation() {
    let (coordinator, secrets, _, _) = setup(PreflightRefreshResult::Refreshed(token(
        "stale",
        "2030-01-01T00:00:00Z",
    )));
    let id = Uuid::new_v4();
    let c = coordinator.clone();
    let pending =
        tokio::spawn(async move { c.begin_operation(id, credentials(expired()), None).await });
    tokio::time::sleep(Duration::from_millis(5)).await;
    let replacement = credentials(token("replacement", "2030-01-01T00:00:00Z"));
    coordinator.reconnect(id, replacement.clone()).unwrap();
    let lease = pending.await.unwrap().unwrap();
    assert_eq!(lease.generation, 2);
    assert_eq!(lease.credentials, replacement);
    let stored: CloudAccountCredentials =
        serde_json::from_str(&secrets.read_token(id).unwrap().unwrap()).unwrap();
    assert_eq!(stored, replacement);
}

// A gate makes the overlap observable without relying on refresh timing.
struct GatedRefresh {
    calls: AtomicUsize,
    active: AtomicUsize,
    peak: AtomicUsize,
    started: tokio::sync::Semaphore,
    release: tokio::sync::Semaphore,
    result: PreflightRefreshResult,
}
impl GatedRefresh {
    fn new(result: PreflightRefreshResult) -> Self {
        Self {
            calls: AtomicUsize::new(0),
            active: AtomicUsize::new(0),
            peak: AtomicUsize::new(0),
            started: tokio::sync::Semaphore::new(0),
            release: tokio::sync::Semaphore::new(0),
            result,
        }
    }
    async fn wait_started(&self, count: usize) {
        for _ in 0..count {
            self.started.acquire().await.unwrap().forget();
        }
    }
}
#[async_trait]
impl TokenRefreshProvider for GatedRefresh {
    async fn refresh(&self, _: Uuid, _: &CloudAccountCredentials) -> PreflightRefreshResult {
        self.calls.fetch_add(1, Ordering::SeqCst);
        let active = self.active.fetch_add(1, Ordering::SeqCst) + 1;
        self.peak.fetch_max(active, Ordering::SeqCst);
        self.started.add_permits(1);
        self.release.acquire().await.unwrap().forget();
        self.active.fetch_sub(1, Ordering::SeqCst);
        self.result.clone()
    }
}
fn gated_coordinator(
    provider: Arc<GatedRefresh>,
    secrets: Arc<Secrets>,
) -> CloudCredentialCoordinator {
    CloudCredentialCoordinator::new(
        secrets,
        provider,
        Arc::new(ManualClock(Mutex::new(
            Utc.with_ymd_and_hms(2024, 1, 1, 0, 0, 0).unwrap(),
        ))),
        CoordinatorConfig::default(),
    )
}

#[tokio::test]
async fn leases_and_concurrent_commits_share_one_consistent_version() {
    let (coordinator, secrets, _, _) = setup(PreflightRefreshResult::Unchanged);
    let id = Uuid::new_v4();
    let initial = credentials(valid());
    let first = coordinator
        .begin_operation(id, initial.clone(), None)
        .await
        .unwrap();
    let second = coordinator
        .begin_operation(id, initial.clone(), None)
        .await
        .unwrap();
    assert_eq!(
        (first.generation, first.version),
        (second.generation, second.version)
    );
    let new_token = token("committed", "2030-01-01T00:00:00Z");
    let updated = coordinator.end_operation(&first, Some(&new_token)).unwrap();
    assert!(coordinator
        .end_operation(&second, Some(&token("loser", "2030-01-01T00:00:00Z")))
        .is_none());
    let observed = coordinator
        .begin_operation(id, initial.clone(), None)
        .await
        .unwrap();
    assert_eq!(observed, updated);
    assert_eq!(observed.credentials.token, new_token);
    let mut tasks = Vec::new();
    for i in 0..6 {
        let c = coordinator.clone();
        let lease = observed.clone();
        tasks.push(tokio::spawn(async move {
            c.end_operation(
                &lease,
                Some(&token(&format!("winner-{i}"), "2030-01-01T00:00:00Z")),
            )
        }));
    }
    let mut winners = Vec::new();
    for task in tasks {
        if let Some(winner) = task.await.unwrap() {
            winners.push(winner);
        }
    }
    assert_eq!(winners.len(), 1);
    assert_eq!(winners[0].version, observed.version + 1);
    let current = coordinator
        .begin_operation(id, initial, None)
        .await
        .unwrap();
    assert_eq!(current, winners[0]);
    let persisted: CloudAccountCredentials =
        serde_json::from_str(&secrets.read_token(id).unwrap().unwrap()).unwrap();
    assert_eq!(persisted, current.credentials);
}

#[tokio::test]
async fn single_flight_has_one_active_refresh_and_accounts_run_in_parallel() {
    let provider = Arc::new(GatedRefresh::new(PreflightRefreshResult::Refreshed(token(
        "fresh",
        "2030-01-01T00:00:00Z",
    ))));
    let coordinator = gated_coordinator(provider.clone(), Arc::new(Secrets::default()));
    let id = Uuid::new_v4();
    let mut tasks = Vec::new();
    for _ in 0..6 {
        let c = coordinator.clone();
        tasks.push(tokio::spawn(async move {
            c.begin_operation(id, credentials(expired()), None)
                .await
                .unwrap()
        }));
    }
    provider.wait_started(1).await;
    tokio::task::yield_now().await;
    assert_eq!(provider.calls.load(Ordering::SeqCst), 1);
    assert_eq!(provider.peak.load(Ordering::SeqCst), 1);
    provider.release.add_permits(1);
    for task in tasks {
        assert_eq!(task.await.unwrap().version, 2);
    }
    coordinator
        .begin_operation(id, credentials(expired()), None)
        .await
        .unwrap();
    assert_eq!(provider.calls.load(Ordering::SeqCst), 1);

    let provider = Arc::new(GatedRefresh::new(PreflightRefreshResult::Refreshed(token(
        "fresh",
        "2030-01-01T00:00:00Z",
    ))));
    let coordinator = gated_coordinator(provider.clone(), Arc::new(Secrets::default()));
    let mut tasks = Vec::new();
    for _ in 0..2 {
        let c = coordinator.clone();
        let id = Uuid::new_v4();
        tasks.push(tokio::spawn(async move {
            c.begin_operation(id, credentials(expired()), None)
                .await
                .unwrap()
        }));
    }
    provider.wait_started(2).await;
    assert_eq!(provider.peak.load(Ordering::SeqCst), 2);
    provider.release.add_permits(2);
    for task in tasks {
        task.await.unwrap();
    }
}

#[tokio::test]
async fn all_preflight_failures_coalesce_without_writing_secrets() {
    for failure in [
        PreflightFailure::Network,
        PreflightFailure::Timeout,
        PreflightFailure::InvalidGrant,
        PreflightFailure::RateLimit,
    ] {
        let provider = Arc::new(GatedRefresh::new(PreflightRefreshResult::Failed(failure)));
        let secrets = Arc::new(Secrets::default());
        let coordinator = gated_coordinator(provider.clone(), secrets.clone());
        let id = Uuid::new_v4();
        let mut tasks = Vec::new();
        for _ in 0..6 {
            let c = coordinator.clone();
            tasks.push(tokio::spawn(async move {
                c.begin_operation(id, credentials(expired()), None)
                    .await
                    .unwrap_err()
            }));
        }
        provider.wait_started(1).await;
        tokio::task::yield_now().await;
        provider.release.add_permits(1);
        for task in tasks {
            assert_eq!(task.await.unwrap().failure, failure);
        }
        assert_eq!(provider.calls.load(Ordering::SeqCst), 1);
        assert_eq!(provider.peak.load(Ordering::SeqCst), 1);
        assert!(secrets.data.lock().unwrap().is_empty());
        assert_eq!(secrets.saves.load(Ordering::SeqCst), 0);
        assert_eq!(secrets.deletes.load(Ordering::SeqCst), 0);
    }
}

#[tokio::test]
async fn cooldown_blocks_refresh_and_exponential_backoff_caps_at_300_seconds() {
    let (coordinator, secrets, provider, clock) =
        setup(PreflightRefreshResult::Failed(PreflightFailure::Network));
    let id = Uuid::new_v4();
    for (index, delay) in [10, 20, 40, 80, 160, 300, 300].into_iter().enumerate() {
        let error = coordinator
            .begin_operation(id, credentials(expired()), None)
            .await
            .unwrap_err();
        assert_eq!(error.failure, PreflightFailure::Network);
        assert_eq!(
            coordinator.backoff_state(id).unwrap().last_backoff_secs,
            delay
        );
        let calls = provider.calls.load(Ordering::SeqCst);
        assert_eq!(calls, index + 1);
        let error = coordinator
            .begin_operation(id, credentials(expired()), None)
            .await
            .unwrap_err();
        assert_eq!(error.failure, PreflightFailure::CooldownRetry);
        assert_eq!(error.retry_after_secs, Some(delay));
        assert_eq!(provider.calls.load(Ordering::SeqCst), calls);
        *clock.0.lock().unwrap() += chrono::Duration::seconds(delay as i64 + 1);
    }
    assert!(secrets.data.lock().unwrap().is_empty());
}

struct PanicOnceRefresh(AtomicUsize);
#[async_trait]
impl TokenRefreshProvider for PanicOnceRefresh {
    async fn refresh(&self, _: Uuid, _: &CloudAccountCredentials) -> PreflightRefreshResult {
        assert_ne!(
            self.0.fetch_add(1, Ordering::SeqCst),
            0,
            "simulated refresh panic"
        );
        PreflightRefreshResult::Refreshed(token("recovered", "2030-01-01T00:00:00Z"))
    }
}
#[tokio::test]
async fn panicked_preflight_clears_flight_so_next_caller_can_retry() {
    let provider = Arc::new(PanicOnceRefresh(AtomicUsize::new(0)));
    let coordinator = CloudCredentialCoordinator::new(
        Arc::new(Secrets::default()),
        provider.clone(),
        Arc::new(ManualClock(Mutex::new(
            Utc.with_ymd_and_hms(2024, 1, 1, 0, 0, 0).unwrap(),
        ))),
        CoordinatorConfig::default(),
    );
    let id = Uuid::new_v4();
    let first = tokio::time::timeout(
        Duration::from_secs(2),
        coordinator.begin_operation(id, credentials(expired()), None),
    )
    .await
    .unwrap()
    .unwrap_err();
    assert_eq!(first.failure, PreflightFailure::Network);
    let recovered = tokio::time::timeout(
        Duration::from_secs(2),
        coordinator.begin_operation(id, credentials(expired()), None),
    )
    .await
    .unwrap()
    .unwrap();
    assert_eq!(recovered.version, 2);
    assert_eq!(provider.0.load(Ordering::SeqCst), 2);
}

#[tokio::test]
async fn final_sync_happens_on_success_and_removes_the_config_directory() {
    let (coordinator, secrets, _, _) = setup(PreflightRefreshResult::Unchanged);
    let id = Uuid::new_v4();
    let lease = coordinator
        .begin_operation(id, credentials(valid()), None)
        .await
        .unwrap();
    let root = tempfile::tempdir().unwrap();
    let session = RcloneRuntimeSession::new(root.path()).unwrap();
    let updated = token("updated-success", "2030-01-01T00:00:00Z");
    let config = RcloneRemoteConfig {
        remote_name: "test".into(),
        backend_type: "drive".into(),
        token_json: valid(),
        options: BTreeMap::new(),
    };
    let saved_path = Arc::new(Mutex::new(None));
    let target = saved_path.clone();
    let refreshed = updated.clone();
    let result = coordinator
        .with_remote_config(&session, lease, config, move |path| async move {
            *target.lock().unwrap() = Some(path.clone());
            std::fs::write(path, format!("[test]\ntype = drive\ntoken = {refreshed}\n")).unwrap();
            Ok::<_, &'static str>(42)
        })
        .await
        .unwrap();
    assert_eq!(result, Ok(42));
    let path = saved_path.lock().unwrap().clone().unwrap();
    assert!(!path.parent().unwrap().exists());
    let stored: CloudAccountCredentials =
        serde_json::from_str(&secrets.read_token(id).unwrap().unwrap()).unwrap();
    assert_eq!(stored.token, updated);
}

use downdone_core::{
    cloud::account_manager::{AccountError, AccountManager},
    platform::{ProcessOutputHandler, ProcessResult, ProcessRunning},
    stores::AccountStore,
};
use std::path::{Path, PathBuf};

#[derive(Default)]
struct MockRunner {
    results: Mutex<std::collections::VecDeque<ProcessResult>>,
    calls: Mutex<Vec<(Vec<String>, String)>>,
}
#[async_trait]
impl ProcessRunning for MockRunner {
    async fn run(
        &self,
        _: &Path,
        args: &[String],
        _: Duration,
        _: Option<&HashMap<String, String>>,
        _: Option<ProcessOutputHandler>,
    ) -> Result<ProcessResult, PlatformError> {
        let config = args
            .iter()
            .position(|arg| arg == "--config")
            .and_then(|index| args.get(index + 1))
            .map(|path| std::fs::read_to_string(path).unwrap())
            .unwrap_or_default();
        self.calls.lock().unwrap().push((args.to_vec(), config));
        self.results
            .lock()
            .unwrap()
            .pop_front()
            .ok_or_else(|| PlatformError::Other("unexpected process invocation".into()))
    }
}
fn process_result(exit_code: i32, stderr: &str) -> ProcessResult {
    ProcessResult {
        exit_code,
        stdout: Vec::new(),
        stderr: stderr.as_bytes().to_vec(),
        timed_out: false,
    }
}
fn manager_with(
    root: &Path,
    secrets: Arc<dyn SecretStore>,
    runner: Arc<MockRunner>,
    refresh: Arc<dyn TokenRefreshProvider>,
) -> AccountManager {
    let clock = Arc::new(ManualClock(Mutex::new(
        Utc.with_ymd_and_hms(2024, 1, 1, 0, 0, 0).unwrap(),
    )));
    let coordinator = CloudCredentialCoordinator::new(
        secrets.clone(),
        refresh,
        clock,
        CoordinatorConfig::default(),
    );
    AccountManager::new(
        AccountStore::new(root.join("accounts")),
        secrets,
        runner,
        RcloneRuntimeSession::new(&root.join("runtime")).unwrap(),
        coordinator,
    )
}

// Sabotage the destination only after the manager has loaded its metadata and saved the secret.
struct SaveSabotage {
    inner: Secrets,
    destination: PathBuf,
    deletions: AtomicUsize,
}
impl SecretStore for SaveSabotage {
    fn save_token(&self, token: &str, id: Uuid) -> Result<(), PlatformError> {
        self.inner.save_token(token, id)?;
        std::fs::create_dir_all(&self.destination)?;
        Ok(())
    }
    fn read_token(&self, id: Uuid) -> Result<Option<String>, PlatformError> {
        self.inner.read_token(id)
    }
    fn delete_token(&self, id: Uuid) -> Result<(), PlatformError> {
        self.deletions.fetch_add(1, Ordering::SeqCst);
        self.inner.delete_token(id)
    }
}
#[test]
fn failed_metadata_save_rolls_back_saved_secret() {
    let root = tempfile::tempdir().unwrap();
    let secrets = Arc::new(SaveSabotage {
        inner: Secrets::default(),
        destination: root.path().join("accounts").join("accounts.json"),
        deletions: AtomicUsize::new(0),
    });
    let refresh = Arc::new(Refresh {
        calls: AtomicUsize::new(0),
        result: Mutex::new(PreflightRefreshResult::Unchanged),
        delay: Duration::ZERO,
    });
    let manager = manager_with(
        root.path(),
        secrets.clone(),
        Arc::new(MockRunner::default()),
        refresh,
    );
    let result =
        manager.add_cloud_account("dropbox", "Example", credentials(valid()), &HashSet::new());
    assert!(matches!(result, Err(AccountError::Store(_))));
    assert_eq!(secrets.deletions.load(Ordering::SeqCst), 1);
    assert!(secrets.inner.data.lock().unwrap().is_empty());
}
#[test]
fn rename_preserves_remote_name_and_system_accounts_are_not_deletable() {
    let root = tempfile::tempdir().unwrap();
    let secrets = Arc::new(Secrets::default());
    let refresh = Arc::new(Refresh {
        calls: AtomicUsize::new(0),
        result: Mutex::new(PreflightRefreshResult::Unchanged),
        delay: Duration::ZERO,
    });
    let manager = manager_with(
        root.path(),
        secrets,
        Arc::new(MockRunner::default()),
        refresh,
    );
    let account = manager
        .add_cloud_account("dropbox", "Original", credentials(valid()), &HashSet::new())
        .unwrap();
    let renamed = manager.rename_account(&account.id, "Changed").unwrap();
    assert_eq!(renamed.display_name, "Changed");
    assert_eq!(renamed.remote_name, account.remote_name);
    assert_eq!(
        manager.store.load().unwrap()[0].remote_name,
        account.remote_name
    );
    assert!(matches!(
        manager.rename_account("system:remote", "Changed"),
        Err(AccountError::NotDeletable)
    ));
    assert!(matches!(
        manager.delete_account("system:remote"),
        Err(AccountError::NotDeletable)
    ));
}
#[tokio::test]
async fn check_account_forces_one_refresh_and_retries_authorization_failure() {
    let root = tempfile::tempdir().unwrap();
    let secrets = Arc::new(Secrets::default());
    let runner = Arc::new(MockRunner::default());
    runner
        .results
        .lock()
        .unwrap()
        .extend([process_result(1, "401 unauthorized"), process_result(0, "")]);
    let refreshed = token("refreshed", "2030-01-01T00:00:00Z");
    let refresh = Arc::new(Refresh {
        calls: AtomicUsize::new(0),
        result: Mutex::new(PreflightRefreshResult::Refreshed(refreshed.clone())),
        delay: Duration::ZERO,
    });
    let manager = manager_with(
        root.path(),
        secrets.clone(),
        runner.clone(),
        refresh.clone(),
    );
    let account = manager
        .add_cloud_account("dropbox", "Example", credentials(valid()), &HashSet::new())
        .unwrap();
    manager
        .check_account(Path::new("rclone"), &account)
        .await
        .unwrap();
    assert_eq!(refresh.calls.load(Ordering::SeqCst), 1);
    let calls = runner.calls.lock().unwrap();
    assert_eq!(calls.len(), 2);
    for (args, _) in calls.iter() {
        assert_eq!(args[0], "lsd");
        assert_eq!(args[1], format!("{}:", account.remote_name));
        assert_eq!(args[2], "--max-depth");
        assert_eq!(args[3], "1");
    }
    assert!(calls[0].1.contains(&valid()));
    assert!(calls[1].1.contains(&refreshed));
    let stored: CloudAccountCredentials = serde_json::from_str(
        &secrets
            .read_token(account.app_account_id.unwrap())
            .unwrap()
            .unwrap(),
    )
    .unwrap();
    assert_eq!(stored.token, refreshed);
}

#[tokio::test]
async fn check_account_does_not_retry_a_second_authorization_failure() {
    let root = tempfile::tempdir().unwrap();
    let secrets = Arc::new(Secrets::default());
    let runner = Arc::new(MockRunner::default());
    runner.results.lock().unwrap().extend([
        process_result(1, "401 unauthorized"),
        process_result(1, "401 unauthorized"),
    ]);
    let refresh = Arc::new(Refresh {
        calls: AtomicUsize::new(0),
        result: Mutex::new(PreflightRefreshResult::Refreshed(token(
            "refreshed",
            "2030-01-01T00:00:00Z",
        ))),
        delay: Duration::ZERO,
    });
    let manager = manager_with(root.path(), secrets, runner.clone(), refresh.clone());
    let account = manager
        .add_cloud_account("dropbox", "Example", credentials(valid()), &HashSet::new())
        .unwrap();
    assert!(matches!(
        manager.check_account(Path::new("rclone"), &account).await,
        Err(AccountError::Process(_))
    ));
    assert_eq!(refresh.calls.load(Ordering::SeqCst), 1);
    assert_eq!(runner.calls.lock().unwrap().len(), 2);
}
