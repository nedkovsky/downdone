use super::{
    error::{extract_json_log_error, RcloneError},
    models::{rclone_path, sort_storage_items, RemoteFile, StorageItem},
};
use crate::{
    cloud::{
        coordinator::CloudCredentialCoordinator,
        providers::CloudAccountCredentials,
        rclone_config::{parse_redacted_remote_types, RcloneRemoteConfig},
        runtime_session::RcloneRuntimeSession,
    },
    platform::{ProcessResult, ProcessRunning},
};
use std::{
    collections::BTreeMap,
    path::{Path, PathBuf},
    time::Duration,
};
use uuid::Uuid;
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RcloneStatMetadata {
    pub size: Option<i64>,
    pub modified: Option<chrono::DateTime<chrono::Utc>>,
    pub mime_type: Option<String>,
    pub id: Option<String>,
    pub hashes: BTreeMap<String, String>,
    pub is_dir: bool,
}

impl RcloneStatMetadata {
    pub fn version_identifier(&self) -> String {
        let mut parts: Vec<String> = self
            .hashes
            .iter()
            .map(|(k, v)| format!("{k}={v}"))
            .collect();
        if let Some(id) = self.id.as_deref().filter(|s| !s.is_empty()) {
            parts.push(format!("id={id}"));
        }
        if let Some(mod_time) = self.modified {
            parts.push(format!("m={}", mod_time.timestamp_millis()));
        }
        if let Some(size) = self.size {
            parts.push(format!("s={size}"));
        }
        if parts.is_empty() {
            "unknown".into()
        } else {
            parts.join(";")
        }
    }
}

#[derive(Debug, serde::Deserialize)]
struct RawStatEntry {
    #[serde(rename = "Size", default)]
    size: Option<i64>,
    #[serde(rename = "MimeType", default)]
    mime_type: Option<String>,
    #[serde(rename = "ModTime", default)]
    mod_time: Option<chrono::DateTime<chrono::Utc>>,
    #[serde(rename = "IsDir", default)]
    is_dir: Option<bool>,
    #[serde(rename = "ID", default)]
    id: Option<String>,
    #[serde(rename = "Hashes", default)]
    hashes: Option<BTreeMap<String, String>>,
}

#[derive(Debug, Clone)]
pub enum RcloneConfigMode {
    Standard,
    TemporaryYandex {
        remote_name: String,
        normalized_token_json: String,
    },
    ManagedCloud {
        remote_name: String,
        backend_type: String,
        app_account_id: Uuid,
        initial_credentials: CloudAccountCredentials,
    },
}
pub struct RcloneService<'a> {
    pub rclone_path: &'a Path,
    pub runner: &'a dyn ProcessRunning,
    pub session: &'a RcloneRuntimeSession,
    pub coordinator: Option<&'a CloudCredentialCoordinator>,
    pub mode: RcloneConfigMode,
}
impl<'a> RcloneService<'a> {
    pub fn new(
        rclone_path: &'a Path,
        runner: &'a dyn ProcessRunning,
        session: &'a RcloneRuntimeSession,
        coordinator: Option<&'a CloudCredentialCoordinator>,
        mode: RcloneConfigMode,
    ) -> Self {
        Self {
            rclone_path,
            runner,
            session,
            coordinator,
            mode,
        }
    }
    pub async fn version(&self) -> Result<String, RcloneError> {
        let out = self.command(vec!["version".into()], 15).await?;
        let line = out.lines().find(|l| !l.trim().is_empty()).unwrap_or("");
        if !line.contains("rclone v") {
            return Err(RcloneError::InvalidOutput(out));
        }
        Ok(line.to_string())
    }
    pub async fn list_remotes(&self) -> Result<Vec<String>, RcloneError> {
        let list = self.command(vec!["listremotes".into()], 20).await?;
        let types = self
            .command(vec!["config".into(), "redacted".into()], 20)
            .await?;
        let types = parse_redacted_remote_types(&types);
        let mut result: Vec<_> = list
            .lines()
            .map(|s| s.trim().trim_end_matches(':'))
            .filter(|s| types.get(*s).is_some_and(|t| t == "yandex"))
            .map(str::to_string)
            .collect();
        result.sort();
        Ok(result)
    }
    pub async fn probe_oauth(&self, remote: &str) -> Result<(), RcloneError> {
        self.command(vec!["about".into(), rclone_path(remote, "")], 30)
            .await
            .map(|_| ())
    }
    pub async fn check_connection(&self, remote: &str) -> Result<(), RcloneError> {
        self.command(
            vec![
                "lsd".into(),
                rclone_path(remote, ""),
                "--max-depth".into(),
                "1".into(),
            ],
            30,
        )
        .await
        .map(|_| ())
    }
    pub async fn list_directory(
        &self,
        remote: &str,
        path: &str,
        connection_id: &str,
    ) -> Result<Vec<StorageItem>, RcloneError> {
        let out = self
            .command(
                vec![
                    "lsjson".into(),
                    rclone_path(remote, path),
                    "--max-depth".into(),
                    "1".into(),
                ],
                60,
            )
            .await?;
        let files: Vec<RemoteFile> =
            serde_json::from_str(&out).map_err(|e| RcloneError::InvalidOutput(e.to_string()))?;
        let mut items: Vec<_> = files
            .iter()
            .map(|f| f.to_storage_item(connection_id, path))
            .collect();
        sort_storage_items(&mut items);
        Ok(items)
    }

    pub async fn stat_file(
        &self,
        remote: &str,
        path: &str,
    ) -> Result<RcloneStatMetadata, RcloneError> {
        let out = self
            .command(
                vec![
                    "lsjson".into(),
                    "--stat".into(),
                    "--hash".into(),
                    rclone_path(remote, path),
                ],
                25,
            )
            .await?;
        let raw: RawStatEntry = if let Ok(single) = serde_json::from_str(&out) {
            single
        } else if let Ok(list) = serde_json::from_str::<Vec<RawStatEntry>>(&out) {
            list.into_iter()
                .next()
                .ok_or_else(|| RcloneError::InvalidOutput("empty lsjson --stat output".into()))?
        } else {
            return Err(RcloneError::InvalidOutput(
                "invalid lsjson --stat output".into(),
            ));
        };
        Ok(RcloneStatMetadata {
            size: raw.size,
            modified: raw.mod_time,
            mime_type: raw.mime_type,
            id: raw.id,
            hashes: raw.hashes.unwrap_or_default(),
            is_dir: raw.is_dir.unwrap_or(false),
        })
    }

    pub async fn read_range(
        &self,
        remote: &str,
        path: &str,
        offset: u64,
        length: usize,
        max_bytes: usize,
    ) -> Result<Vec<u8>, RcloneError> {
        if length == 0 || length > max_bytes {
            return Err(RcloneError::InvalidOutput("invalid range length".into()));
        }
        let args = vec![
            "cat".into(),
            rclone_path(remote, path),
            "--offset".into(),
            offset.to_string(),
            "--count".into(),
            length.to_string(),
        ];
        self.command_bytes_bounded(args, 45, max_bytes).await
    }

    pub async fn read_full(
        &self,
        remote: &str,
        path: &str,
        max_bytes: usize,
    ) -> Result<Vec<u8>, RcloneError> {
        let args = vec!["cat".into(), rclone_path(remote, path)];
        self.command_bytes_bounded(args, 120, max_bytes).await
    }

    async fn command_bytes_bounded(
        &self,
        args: Vec<String>,
        seconds: u64,
        max_bytes: usize,
    ) -> Result<Vec<u8>, RcloneError> {
        use std::sync::{
            atomic::{AtomicUsize, Ordering},
            Arc,
        };
        use tokio::sync::Notify;

        let cap = max_bytes.saturating_add(16_384);
        let result = self
            .run_configured(|config| {
                let mut args = args.clone();
                async move {
                    if let Some(config) = config {
                        args.extend(["--config".into(), config.to_string_lossy().into_owned()]);
                    }
                    let seen = Arc::new(AtomicUsize::new(0));
                    let exceeded = Arc::new(Notify::new());
                    let seen_cb = Arc::clone(&seen);
                    let exceeded_cb = Arc::clone(&exceeded);
                    let handler: crate::platform::ProcessOutputHandler =
                        Arc::new(move |stream, chunk| {
                            if stream == crate::platform::ProcessStream::Stdout {
                                let total = seen_cb.fetch_add(chunk.len(), Ordering::Relaxed)
                                    + chunk.len();
                                if total > cap {
                                    exceeded_cb.notify_one();
                                }
                            }
                        });
                    tokio::select! {
                        biased;
                        _ = exceeded.notified() => {
                            Err(RcloneError::CommandFailed {
                                message: format!("read exceeded {max_bytes} bytes"),
                                exit_code: -1,
                            })
                        }
                        res = run_process(self.runner, self.rclone_path, &args, seconds, None, Some(handler)) => res
                    }
                }
            })
            .await?;

        if result.stdout.len() > max_bytes {
            return Err(RcloneError::CommandFailed {
                message: format!("read exceeded {max_bytes} bytes"),
                exit_code: -1,
            });
        }
        Ok(result.stdout)
    }
    pub(crate) async fn command(
        &self,
        args: Vec<String>,
        seconds: u64,
    ) -> Result<String, RcloneError> {
        let result = self
            .run_configured(|config| {
                let mut args = args.clone();
                async move {
                    if let Some(config) = config {
                        args.extend(["--config".into(), config.to_string_lossy().into_owned()]);
                    }
                    run_process(self.runner, self.rclone_path, &args, seconds, None, None).await
                }
            })
            .await?;
        Ok(String::from_utf8_lossy(&result.stdout).into_owned())
    }
    pub(crate) async fn run_configured<T, F, Fut>(&self, operation: F) -> Result<T, RcloneError>
    where
        F: Fn(Option<PathBuf>) -> Fut,
        Fut: std::future::Future<Output = Result<T, RcloneError>>,
    {
        match &self.mode {
            RcloneConfigMode::Standard => operation(None).await,
            RcloneConfigMode::TemporaryYandex {
                remote_name,
                normalized_token_json,
            } => {
                let config = remote_config(remote_name, "yandex", normalized_token_json);
                let temp = self
                    .session
                    .create_ephemeral_config(&config.render_ini()?)?;
                operation(Some(temp.config_path().to_owned())).await
            }
            RcloneConfigMode::ManagedCloud {
                remote_name,
                backend_type,
                app_account_id,
                initial_credentials,
            } => {
                let coordinator = self.coordinator.ok_or_else(|| {
                    RcloneError::InvalidOutput("missing credential coordinator".into())
                })?;
                let mut force = None;
                for attempt in 0..2 {
                    let lease = coordinator
                        .begin_operation(*app_account_id, initial_credentials.clone(), force)
                        .await?;
                    let version = lease.version;
                    let mut config =
                        remote_config(remote_name, backend_type, &lease.credentials.token);
                    config.options = lease.credentials.options.clone();
                    if let Some(value) = &lease.credentials.client_id {
                        config.options.insert("client_id".into(), value.clone());
                    }
                    if let Some(value) = &lease.credentials.client_secret {
                        config.options.insert("client_secret".into(), value.clone());
                    }
                    let result = coordinator
                        .with_remote_config(self.session, lease, config, |path| {
                            operation(Some(path))
                        })
                        .await?;
                    if attempt == 0
                        && result
                            .as_ref()
                            .err()
                            .is_some_and(RcloneError::is_authorization_failure)
                    {
                        force = Some(version);
                        continue;
                    }
                    return result;
                }
                Err(RcloneError::Cancelled)
            }
        }
    }
}
fn remote_config(name: &str, backend: &str, token: &str) -> RcloneRemoteConfig {
    RcloneRemoteConfig {
        remote_name: name.into(),
        backend_type: backend.into(),
        token_json: token.into(),
        options: BTreeMap::new(),
    }
}
pub(crate) async fn run_process(
    runner: &dyn ProcessRunning,
    path: &Path,
    args: &[String],
    seconds: u64,
    env: Option<&std::collections::HashMap<String, String>>,
    handler: Option<crate::platform::ProcessOutputHandler>,
) -> Result<ProcessResult, RcloneError> {
    let result = runner
        .run(path, args, Duration::from_secs(seconds), env, handler)
        .await
        .map_err(|e| match e {
            crate::platform::PlatformError::Io(ref e)
                if e.kind() == std::io::ErrorKind::NotFound =>
            {
                RcloneError::NotFound
            }
            _ => RcloneError::LaunchFailed(e.to_string()),
        })?;
    if result.timed_out {
        return Err(RcloneError::TimedOut { seconds });
    }
    if result.exit_code != 0 {
        return Err(RcloneError::CommandFailed {
            message: extract_json_log_error(&String::from_utf8_lossy(&result.stderr)),
            exit_code: result.exit_code,
        });
    }
    Ok(result)
}
