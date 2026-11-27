use super::{
    providers::{has_valid_access_token, is_access_token_valid, CloudAccountCredentials},
    rclone_config::{extract_token_json_from_config, RcloneRemoteConfig},
    runtime_session::RcloneRuntimeSession,
    CloudConfigError,
};
use crate::platform::{PlatformError, SecretStore};
use async_trait::async_trait;
use chrono::{DateTime, Utc};
use std::{
    collections::HashMap,
    future::Future,
    path::PathBuf,
    sync::{Arc, Mutex},
    time::Duration,
};
use tokio::sync::watch;
use uuid::Uuid;

pub trait Clock: Send + Sync {
    fn now(&self) -> DateTime<Utc>;
}
#[derive(Default)]
pub struct SystemClock;
impl Clock for SystemClock {
    fn now(&self) -> DateTime<Utc> {
        Utc::now()
    }
}
#[async_trait]
pub trait TokenRefreshProvider: Send + Sync {
    async fn refresh(
        &self,
        app_account_id: Uuid,
        credentials: &CloudAccountCredentials,
    ) -> PreflightRefreshResult;
}
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PreflightFailure {
    Network,
    Timeout,
    RateLimit,
    InvalidGrant,
    CooldownRetry,
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PreflightRefreshResult {
    Refreshed(String),
    Unchanged,
    Failed(PreflightFailure),
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BackoffState {
    pub consecutive_failures: u32,
    pub next_retry_at: DateTime<Utc>,
    pub last_backoff_secs: u64,
    pub last_failure: PreflightFailure,
}
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
#[error("{message}")]
pub struct CloudCredentialUnavailableError {
    pub failure: PreflightFailure,
    pub retry_after_secs: Option<u64>,
    pub message: String,
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CredentialLease {
    pub app_account_id: Uuid,
    pub generation: u64,
    pub version: u64,
    pub credentials: CloudAccountCredentials,
}
#[derive(Debug, thiserror::Error)]
pub enum CloudCoordinatorError {
    #[error(transparent)]
    Platform(#[from] PlatformError),
    #[error(transparent)]
    Json(#[from] serde_json::Error),
}
#[derive(Debug, Clone)]
pub struct CoordinatorConfig {
    pub access_token_margin: Duration,
    pub backoff_base_delay: Duration,
    pub backoff_max_delay: Duration,
    pub token_sync_interval: Duration,
}
impl Default for CoordinatorConfig {
    fn default() -> Self {
        Self {
            access_token_margin: Duration::from_secs(90),
            backoff_base_delay: Duration::from_secs(10),
            backoff_max_delay: Duration::from_secs(300),
            token_sync_interval: Duration::from_secs(15),
        }
    }
}
struct Flight {
    id: Uuid,
    receiver: watch::Receiver<Option<Result<(), PreflightFailure>>>,
}
struct ConnectionState {
    generation: u64,
    version: u64,
    credentials: CloudAccountCredentials,
    backoff: Option<BackoffState>,
    flight: Option<Flight>,
}
struct Inner {
    states: Mutex<HashMap<Uuid, ConnectionState>>,
    secrets: Arc<dyn SecretStore>,
    refresh: Arc<dyn TokenRefreshProvider>,
    clock: Arc<dyn Clock>,
    config: CoordinatorConfig,
}
// Own the flight registration even if the spawned future is never polled.
struct FlightGuard {
    inner: Arc<Inner>,
    account_id: Uuid,
    flight_id: Uuid,
}
impl Drop for FlightGuard {
    fn drop(&mut self) {
        let mut states = self.inner.states.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(state) = states.get_mut(&self.account_id).filter(|state| {
            state
                .flight
                .as_ref()
                .is_some_and(|flight| flight.id == self.flight_id)
        }) {
            state.flight = None;
        }
    }
}
#[derive(Clone)]
pub struct CloudCredentialCoordinator {
    inner: Arc<Inner>,
}
impl CloudCredentialCoordinator {
    pub fn new(
        secrets: Arc<dyn SecretStore>,
        refresh: Arc<dyn TokenRefreshProvider>,
        clock: Arc<dyn Clock>,
        config: CoordinatorConfig,
    ) -> Self {
        Self {
            inner: Arc::new(Inner {
                states: Mutex::new(HashMap::new()),
                secrets,
                refresh,
                clock,
                config,
            }),
        }
    }
    pub fn backoff_state(&self, id: Uuid) -> Option<BackoffState> {
        self.inner
            .states
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get(&id)
            .and_then(|s| s.backoff.clone())
    }
    pub async fn begin_operation(
        &self,
        id: Uuid,
        initial: CloudAccountCredentials,
        force_refresh_if_version: Option<u64>,
    ) -> Result<CredentialLease, CloudCredentialUnavailableError> {
        let mut receiver = {
            let mut states = self.inner.states.lock().unwrap_or_else(|e| e.into_inner());
            let state = states.entry(id).or_insert_with(|| ConnectionState {
                generation: 1,
                version: 1,
                credentials: initial.clone(),
                backoff: None,
                flight: None,
            });
            let now = self.inner.clock.now();
            if is_access_token_valid(
                &state.credentials.token,
                self.inner.config.access_token_margin,
                now,
            ) && force_refresh_if_version != Some(state.version)
            {
                return Ok(lease(id, state));
            }
            if let Some(flight) = &state.flight {
                flight.receiver.clone()
            } else {
                if let Some(backoff) = state.backoff.as_ref().filter(|b| b.next_retry_at > now) {
                    let millis = (backoff.next_retry_at - now).num_milliseconds().max(0) as u64;
                    return Err(unavailable(
                        PreflightFailure::CooldownRetry,
                        Some(millis.saturating_add(999) / 1000),
                    ));
                }
                let (sender, receiver) = watch::channel(None);
                let flight_id = Uuid::new_v4();
                let generation = state.generation;
                let credentials = state.credentials.clone();
                state.flight = Some(Flight {
                    id: flight_id,
                    receiver: receiver.clone(),
                });
                let inner = self.inner.clone();
                let guard = FlightGuard {
                    inner: inner.clone(),
                    account_id: id,
                    flight_id,
                };
                tokio::spawn(async move {
                    let _guard = guard;
                    let result = inner.refresh.refresh(id, &credentials).await;
                    let mut states = inner.states.lock().unwrap_or_else(|e| e.into_inner());
                    let outcome = if let Some(state) = states.get_mut(&id).filter(|s| {
                        s.generation == generation
                            && s.flight.as_ref().is_some_and(|f| f.id == flight_id)
                    }) {
                        let result = match result {
                            PreflightRefreshResult::Refreshed(token)
                                if has_valid_access_token(&token) =>
                            {
                                let mut updated = state.credentials.clone();
                                updated.token = token;
                                match serde_json::to_string(&updated)
                                    .ok()
                                    .and_then(|json| inner.secrets.save_token(&json, id).ok())
                                {
                                    Some(()) => {
                                        state.credentials = updated;
                                        state.version = state.version.saturating_add(1);
                                        Ok(())
                                    }
                                    None => Err(PreflightFailure::Network),
                                }
                            }
                            PreflightRefreshResult::Refreshed(_) => Err(PreflightFailure::Network),
                            PreflightRefreshResult::Unchanged => Ok(()),
                            PreflightRefreshResult::Failed(f) => Err(f),
                        };
                        match result {
                            Ok(()) => state.backoff = None,
                            Err(failure) => {
                                let n = state
                                    .backoff
                                    .as_ref()
                                    .map_or(1, |b| b.consecutive_failures.saturating_add(1));
                                let factor =
                                    1u32.checked_shl(n.saturating_sub(1)).unwrap_or(u32::MAX);
                                let delay = inner
                                    .config
                                    .backoff_base_delay
                                    .saturating_mul(factor)
                                    .min(inner.config.backoff_max_delay);
                                let now = inner.clock.now();
                                let next = chrono::Duration::from_std(delay)
                                    .ok()
                                    .and_then(|d| now.checked_add_signed(d))
                                    .unwrap_or(DateTime::<Utc>::MAX_UTC);
                                state.backoff = Some(BackoffState {
                                    consecutive_failures: n,
                                    next_retry_at: next,
                                    last_backoff_secs: delay.as_secs(),
                                    last_failure: failure,
                                });
                            }
                        }
                        state.flight = None;
                        result
                    } else {
                        Ok(())
                    };
                    let _ = sender.send(Some(outcome));
                });
                receiver
            }
        };
        let outcome = loop {
            if let Some(result) = *receiver.borrow_and_update() {
                break result;
            }
            if receiver.changed().await.is_err() {
                break Err(PreflightFailure::Network);
            }
        };
        let states = self.inner.states.lock().unwrap_or_else(|e| e.into_inner());
        let Some(state) = states.get(&id) else {
            return Ok(CredentialLease {
                app_account_id: id,
                generation: 0,
                version: 0,
                credentials: initial,
            });
        };
        let valid = is_access_token_valid(
            &state.credentials.token,
            self.inner.config.access_token_margin,
            self.inner.clock.now(),
        );
        if (!valid || force_refresh_if_version == Some(state.version)) && outcome.is_err() {
            return Err(unavailable(
                outcome.err().unwrap_or(PreflightFailure::Network),
                state.backoff.as_ref().map(|b| b.last_backoff_secs),
            ));
        }
        Ok(lease(id, state))
    }
    pub fn checkpoint_operation(
        &self,
        lease: &CredentialLease,
        token: &str,
    ) -> Option<CredentialLease> {
        if !has_valid_access_token(token) {
            return None;
        }
        let mut states = self.inner.states.lock().unwrap_or_else(|e| e.into_inner());
        let state = states.get_mut(&lease.app_account_id)?;
        if state.generation != lease.generation
            || state.version != lease.version
            || state.credentials.token == token
        {
            return None;
        }
        let mut updated = state.credentials.clone();
        updated.token = token.to_owned();
        let json = serde_json::to_string(&updated).ok()?;
        self.inner
            .secrets
            .save_token(&json, lease.app_account_id)
            .ok()?;
        state.credentials = updated;
        state.version = state.version.saturating_add(1);
        state.backoff = None;
        Some(self::lease(lease.app_account_id, state))
    }
    pub fn end_operation(
        &self,
        lease: &CredentialLease,
        token: Option<&str>,
    ) -> Option<CredentialLease> {
        self.checkpoint_operation(lease, token?)
    }
    pub fn reconnect(
        &self,
        id: Uuid,
        credentials: CloudAccountCredentials,
    ) -> Result<(), CloudCoordinatorError> {
        let mut states = self.inner.states.lock().unwrap_or_else(|e| e.into_inner());
        self.inner
            .secrets
            .save_token(&serde_json::to_string(&credentials)?, id)?;
        let generation = states
            .get(&id)
            .map_or(1, |s| s.generation.saturating_add(1));
        states.insert(
            id,
            ConnectionState {
                generation,
                version: 1,
                credentials,
                backoff: None,
                flight: None,
            },
        );
        Ok(())
    }
    pub fn delete(&self, id: Uuid) -> Result<(), CloudCoordinatorError> {
        let mut states = self.inner.states.lock().unwrap_or_else(|e| e.into_inner());
        states.remove(&id);
        self.inner.secrets.delete_token(id)?;
        Ok(())
    }
    pub async fn with_remote_config<T, E, F, Fut>(
        &self,
        session: &RcloneRuntimeSession,
        mut lease: CredentialLease,
        mut config: RcloneRemoteConfig,
        operation: F,
    ) -> Result<Result<T, E>, CloudConfigError>
    where
        F: FnOnce(PathBuf) -> Fut,
        Fut: Future<Output = Result<T, E>>,
    {
        config.token_json = lease.credentials.token.clone();
        let ephemeral = session.create_ephemeral_config(&config.render_ini()?)?;
        let mut future = Box::pin(operation(ephemeral.config_path().to_owned()));
        let interval = self
            .inner
            .config
            .token_sync_interval
            .max(Duration::from_millis(1));
        let result = loop {
            match tokio::time::timeout(interval, &mut future).await {
                Ok(result) => break result,
                Err(_) => {
                    let token = ephemeral.read_contents().ok().and_then(|contents| {
                        extract_token_json_from_config(&contents, &config.remote_name)
                    });
                    if let Some(updated) =
                        token.and_then(|token| self.checkpoint_operation(&lease, &token))
                    {
                        lease = updated;
                    }
                }
            }
        };
        let token = ephemeral
            .read_contents()
            .ok()
            .and_then(|contents| extract_token_json_from_config(&contents, &config.remote_name));
        let _ = self.end_operation(&lease, token.as_deref());
        Ok(result)
    }
}
fn lease(id: Uuid, state: &ConnectionState) -> CredentialLease {
    CredentialLease {
        app_account_id: id,
        generation: state.generation,
        version: state.version,
        credentials: state.credentials.clone(),
    }
}
fn unavailable(
    failure: PreflightFailure,
    retry_after_secs: Option<u64>,
) -> CloudCredentialUnavailableError {
    CloudCredentialUnavailableError {
        failure,
        retry_after_secs,
        message: format!("cloud credentials unavailable: {failure:?}"),
    }
}
