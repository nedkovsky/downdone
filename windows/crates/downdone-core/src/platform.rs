use async_trait::async_trait;
use std::{
    collections::HashMap,
    path::{Path, PathBuf},
    sync::Arc,
    time::Duration,
};
use url::Url;
use uuid::Uuid;

#[derive(Debug, thiserror::Error)]
pub enum PlatformError {
    #[error("platform I/O error: {0}")]
    Io(#[from] std::io::Error),
    #[error("platform error: {0}")]
    Other(String),
}

pub trait ApplicationPathsProvider: Send + Sync {
    fn application_support_directory(&self) -> Result<PathBuf, PlatformError>;
    fn temporary_directory(&self) -> PathBuf;
    fn data_directory(&self) -> PathBuf {
        self.application_support_directory()
            .unwrap_or_else(|_| self.temporary_directory().join("DownDone"))
    }
}
pub trait SecretStore: Send + Sync {
    fn save_token(&self, token: &str, account_id: Uuid) -> Result<(), PlatformError>;
    fn read_token(&self, account_id: Uuid) -> Result<Option<String>, PlatformError>;
    fn delete_token(&self, account_id: Uuid) -> Result<(), PlatformError>;
}
pub trait DependencyLocating: Send + Sync {
    fn system_candidate_paths(&self, executable_name: &str) -> Vec<PathBuf>;
}
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ProcessStream {
    Stdout,
    Stderr,
}
pub type ProcessOutputHandler = Arc<dyn Fn(ProcessStream, &[u8]) + Send + Sync>;
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ProcessResult {
    pub exit_code: i32,
    pub stdout: Vec<u8>,
    pub stderr: Vec<u8>,
    pub timed_out: bool,
}
#[async_trait]
pub trait ProcessRunning: Send + Sync {
    async fn run(
        &self,
        executable: &Path,
        args: &[String],
        timeout: Duration,
        env: Option<&HashMap<String, String>>,
        on_output: Option<ProcessOutputHandler>,
    ) -> Result<ProcessResult, PlatformError>;
}
pub trait SleepProtecting: Send + Sync {
    fn acquire(&self);
    fn release(&self);
    fn is_active(&self) -> bool;
}
#[async_trait]
pub trait BrowserSessionPresenting: Send + Sync {
    async fn open(&self, url: Url, source_page: Option<Url>, allow_insecure_http: bool);
}
