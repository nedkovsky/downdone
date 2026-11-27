use super::{
    error::{JsonLogLineBuffer, RcloneError, RcloneStatsSnapshot},
    rc::{RcloneRCClient, RcloneRCEndpoint},
    service::{run_process, RcloneService},
};
use crate::platform::{ProcessOutputHandler, ProcessStream};
use std::{
    path::{Path, PathBuf},
    sync::{Arc, Mutex},
    time::Duration,
};
#[derive(Debug, Clone)]
pub struct RcloneDownloadSpec {
    pub source_spec: String,
    pub dest_path: PathBuf,
    pub is_directory: bool,
    pub allow_overwrite: bool,
}
pub type ProgressCallback = Arc<dyn Fn(RcloneStatsSnapshot) + Send + Sync>;
pub fn build_download_args(
    source_spec: &str,
    dest_path: &Path,
    is_directory: bool,
    config_path: Option<&Path>,
    rc_addr: Option<&str>,
) -> Vec<String> {
    let mut args = vec![
        if is_directory { "copy" } else { "copyto" }.to_string(),
        source_spec.into(),
        dest_path.to_string_lossy().into_owned(),
    ];
    if is_directory {
        args.push("--create-empty-src-dirs".into());
    }
    args.extend(
        [
            "--inplace",
            "--multi-thread-streams",
            "8",
            "--multi-thread-cutoff",
            "100M",
            "--retries",
            "10",
            "--low-level-retries",
            "20",
            "--stats",
            "1s",
            "--stats-one-line=false",
            "--use-json-log",
            "-v",
        ]
        .into_iter()
        .map(str::to_string),
    );
    if let Some(p) = config_path {
        args.extend(["--config".into(), p.to_string_lossy().into_owned()]);
    }
    if let Some(addr) = rc_addr {
        args.extend(["--rc".into(), "--rc-addr".into(), addr.into()]);
    }
    args
}
struct Cleanup {
    path: PathBuf,
    armed: bool,
}
impl Drop for Cleanup {
    fn drop(&mut self) {
        if self.armed {
            let _ = std::fs::remove_file(&self.path);
        }
    }
}
struct Poller(tokio::task::JoinHandle<()>);
impl Drop for Poller {
    fn drop(&mut self) {
        self.0.abort();
    }
}
pub struct RcloneTransferRunner<'a> {
    pub service: RcloneService<'a>,
}
impl RcloneTransferRunner<'_> {
    pub async fn execute(
        &self,
        spec: &RcloneDownloadSpec,
        progress: ProgressCallback,
    ) -> Result<(), RcloneError> {
        execute_rclone_transfer(&self.service, spec, progress).await
    }
}
pub async fn execute_rclone_transfer(
    service: &RcloneService<'_>,
    spec: &RcloneDownloadSpec,
    progress: ProgressCallback,
) -> Result<(), RcloneError> {
    let existed = spec.dest_path.exists();
    if existed && !spec.allow_overwrite {
        return Err(RcloneError::DestinationExists(spec.dest_path.clone()));
    }
    let parent = spec
        .dest_path
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or_else(|| Path::new("."));
    if !parent.is_dir() {
        return Err(RcloneError::MissingParentDirectory(parent.to_owned()));
    }
    let mut cleanup = Cleanup {
        path: spec.dest_path.clone(),
        armed: !spec.is_directory && !existed,
    };
    let result = service
        .run_configured(|config| {
            let progress = progress.clone();
            async move {
                let endpoint = RcloneRCEndpoint::allocate()
                    .map_err(|e| RcloneError::LaunchFailed(e.to_string()))?;
                let client = RcloneRCClient::new(endpoint.clone());
                let callback = progress.clone();
                let poller = Poller(tokio::spawn(async move {
                    loop {
                        if let Some(stats) = client.fetch_stats().await {
                            callback(stats);
                        }
                        tokio::time::sleep(Duration::from_secs(1)).await;
                    }
                }));
                let buffer = Arc::new(Mutex::new(JsonLogLineBuffer::new()));
                let shared = buffer.clone();
                let cb = progress.clone();
                let handler: ProcessOutputHandler = Arc::new(move |stream, bytes| {
                    if stream == ProcessStream::Stderr {
                        let stats = shared.lock().unwrap_or_else(|e| e.into_inner()).push(bytes);
                        for s in stats {
                            cb(s);
                        }
                    }
                });
                let args = build_download_args(
                    &spec.source_spec,
                    &spec.dest_path,
                    spec.is_directory,
                    config.as_deref(),
                    Some(&endpoint.addr()),
                );
                let env = endpoint.env_vars();
                let result = run_process(
                    service.runner,
                    service.rclone_path,
                    &args,
                    86400,
                    Some(&env),
                    Some(handler),
                )
                .await;
                drop(poller);
                let stats = buffer.lock().unwrap_or_else(|e| e.into_inner()).flush();
                for s in stats {
                    progress(s);
                }
                result.map(|_| ())
            }
        })
        .await;
    if result.is_ok() {
        cleanup.armed = false;
    }
    result
}
