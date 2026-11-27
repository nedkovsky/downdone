use async_trait::async_trait;
use downdone_core::platform::{
    ApplicationPathsProvider, DependencyLocating, PlatformError, ProcessOutputHandler,
    ProcessResult, ProcessRunning, ProcessStream, SecretStore, SleepProtecting,
};
use std::{
    collections::HashMap,
    path::{Path, PathBuf},
    process::Stdio,
    sync::RwLock,
    time::Duration,
};
use tokio::io::{AsyncRead, AsyncReadExt};
use uuid::Uuid;

pub struct FallbackPaths;
impl ApplicationPathsProvider for FallbackPaths {
    fn application_support_directory(&self) -> Result<PathBuf, PlatformError> {
        Ok(std::env::var_os("HOME")
            .filter(|v| !v.is_empty())
            .map(PathBuf::from)
            .map(|p| p.join("Library/Application Support/DownDone-WinDev"))
            .unwrap_or_else(|| PathBuf::from("/tmp/downdone-win-dev")))
    }
    fn temporary_directory(&self) -> PathBuf {
        std::env::temp_dir()
    }
}
#[derive(Default)]
pub struct FallbackSecrets(RwLock<HashMap<Uuid, String>>);
impl SecretStore for FallbackSecrets {
    fn save_token(&self, token: &str, id: Uuid) -> Result<(), PlatformError> {
        self.0
            .write()
            .unwrap_or_else(|e| e.into_inner())
            .insert(id, token.into());
        Ok(())
    }
    fn read_token(&self, id: Uuid) -> Result<Option<String>, PlatformError> {
        Ok(self
            .0
            .read()
            .unwrap_or_else(|e| e.into_inner())
            .get(&id)
            .cloned())
    }
    fn delete_token(&self, id: Uuid) -> Result<(), PlatformError> {
        self.0
            .write()
            .unwrap_or_else(|e| e.into_inner())
            .remove(&id);
        Ok(())
    }
}
pub struct FallbackLocator;
impl DependencyLocating for FallbackLocator {
    fn system_candidate_paths(&self, name: &str) -> Vec<PathBuf> {
        let mut dirs: Vec<_> = std::env::var_os("PATH")
            .map(|p| std::env::split_paths(&p).collect())
            .unwrap_or_default();
        dirs.push(PathBuf::from("/opt/homebrew/bin"));
        dirs.into_iter()
            .map(|p| p.join(name))
            .filter(|p| p.is_file())
            .collect()
    }
}
pub struct FallbackSleep;
impl SleepProtecting for FallbackSleep {
    fn acquire(&self) {}
    fn release(&self) {}
    fn is_active(&self) -> bool {
        false
    }
}
pub struct FallbackRunner;
async fn read_output<R: AsyncRead + Unpin>(
    mut reader: R,
    stream: ProcessStream,
    callback: Option<ProcessOutputHandler>,
) -> std::io::Result<Vec<u8>> {
    let mut result = Vec::new();
    let mut buf = [0; 8192];
    loop {
        let n = reader.read(&mut buf).await?;
        if n == 0 {
            break;
        }
        result.extend_from_slice(&buf[..n]);
        if let Some(cb) = &callback {
            cb(stream, &buf[..n]);
        }
    }
    Ok(result)
}
#[async_trait]
impl ProcessRunning for FallbackRunner {
    async fn run(
        &self,
        executable: &Path,
        args: &[String],
        timeout: Duration,
        env: Option<&HashMap<String, String>>,
        callback: Option<ProcessOutputHandler>,
    ) -> Result<ProcessResult, PlatformError> {
        let mut cmd = tokio::process::Command::new(executable);
        cmd.args(args)
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .kill_on_drop(true);
        if let Some(env) = env {
            cmd.envs(env);
        }
        let mut child = cmd.spawn()?;
        let stdout = child
            .stdout
            .take()
            .ok_or_else(|| PlatformError::Other("missing stdout".into()))?;
        let stderr = child
            .stderr
            .take()
            .ok_or_else(|| PlatformError::Other("missing stderr".into()))?;
        let out = tokio::spawn(read_output(stdout, ProcessStream::Stdout, callback.clone()));
        let err = tokio::spawn(read_output(stderr, ProcessStream::Stderr, callback));
        let (exit_code, timed_out) = match tokio::time::timeout(timeout, child.wait()).await {
            Ok(status) => (status?.code().unwrap_or(-1), false),
            Err(_) => {
                child.kill().await?;
                (-1, true)
            }
        };
        let stdout = out
            .await
            .map_err(|e| PlatformError::Other(e.to_string()))??;
        let stderr = err
            .await
            .map_err(|e| PlatformError::Other(e.to_string()))??;
        Ok(ProcessResult {
            exit_code,
            stdout,
            stderr,
            timed_out,
        })
    }
}
