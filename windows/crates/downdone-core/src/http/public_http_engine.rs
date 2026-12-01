use crate::downloads::engine::{
    DownloadEngine, DownloadEngineProgress, DownloadExecutionOutcome, JobControl, ProgressSink,
};
use crate::http::policy::{safe_local_name, validate_url_with_policy, HttpError};
use crate::http::resolvers::{
    normalize_yandex_public_url, send_following_safe_redirects, YandexPublicApiClient,
};
use crate::models::download_job::{DownloadEngineKind, DownloadJob};
use async_trait::async_trait;
use futures_util::StreamExt;
use reqwest::header::{CONTENT_LENGTH, CONTENT_RANGE};
use reqwest::Method;
use std::collections::{HashMap, HashSet};
use std::ffi::OsString;
use std::io;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};
use tokio::fs::OpenOptions;
use tokio::io::AsyncWriteExt;
use url::Url;

const PROGRESS_INTERVAL: Duration = Duration::from_millis(100);
const DOWNLOAD_TIMEOUT: Duration = Duration::from_secs(60 * 60 * 6);

#[derive(Debug, Clone)]
pub struct PublicHttpDownloadEngine {
    allow_private_for_tests: bool,
    yandex_api_base_url: Option<String>,
}

impl Default for PublicHttpDownloadEngine {
    fn default() -> Self {
        Self::new()
    }
}

impl PublicHttpDownloadEngine {
    pub fn new() -> Self {
        Self {
            allow_private_for_tests: false,
            yandex_api_base_url: None,
        }
    }

    pub fn with_allow_private_for_tests(mut self, allow: bool) -> Self {
        self.allow_private_for_tests = allow;
        self
    }

    pub fn with_yandex_api_base_url(mut self, base_url: String) -> Self {
        self.yandex_api_base_url = Some(base_url);
        self
    }

    fn yandex_api(&self) -> YandexPublicApiClient {
        match &self.yandex_api_base_url {
            Some(base) => {
                YandexPublicApiClient::with_base_url(base.clone(), self.allow_private_for_tests)
            }
            None => YandexPublicApiClient::new(),
        }
    }

    async fn execute_yandex_folder(
        &self,
        job: &DownloadJob,
        public_key: &str,
        control: &JobControl,
        on_progress: &ProgressSink,
    ) -> DownloadExecutionOutcome {
        if control.is_cancelled() {
            return DownloadExecutionOutcome::Cancelled;
        }
        if control.is_paused() {
            return DownloadExecutionOutcome::Paused;
        }

        on_progress(DownloadEngineProgress {
            stage: Some("Listing public folder...".to_string()),
            indeterminate: true,
            ..Default::default()
        });

        let api = self.yandex_api();
        let root_api_path = if job.persisted.public_key.is_some()
            && job.persisted.source_path.starts_with('/')
        {
            job.persisted.source_path.clone()
        } else {
            "/".to_string()
        };

        let plan = match self.collect_yandex_folder(&api, public_key, &root_api_path, control).await {
            Ok(plan) => plan,
            Err(FolderPlanError::Cancelled) => return DownloadExecutionOutcome::Cancelled,
            Err(FolderPlanError::Paused) => return DownloadExecutionOutcome::Paused,
            Err(FolderPlanError::Error(e)) => return DownloadExecutionOutcome::Failed(e.to_string()),
        };

        let dest_root = PathBuf::from(&job.persisted.local_path);
        if let Err(e) = tokio::fs::create_dir_all(&dest_root).await {
            return DownloadExecutionOutcome::Failed(format!(
                "failed to create destination folder: {e}"
            ));
        }
        for rel_dir in &plan.directories {
            if let Err(e) = tokio::fs::create_dir_all(dest_root.join(rel_dir)).await {
                return DownloadExecutionOutcome::Failed(format!(
                    "failed to create subdirectory: {e}"
                ));
            }
        }

        let aggregate_total = if plan.total_bytes > 0 {
            Some(plan.total_bytes as i64)
        } else {
            None
        };

        on_progress(DownloadEngineProgress {
            bytes_downloaded: 0,
            total_bytes: aggregate_total,
            stage: Some("Downloading folder...".to_string()),
            ..Default::default()
        });

        let mut completed_bytes: u64 = 0;

        for file in &plan.files {
            if control.is_cancelled() {
                return DownloadExecutionOutcome::Cancelled;
            }
            if control.is_paused() {
                return DownloadExecutionOutcome::Paused;
            }

            let file_dest = dest_root.join(&file.relative_path);
            if let Some(parent) = file_dest.parent() {
                if let Err(e) = tokio::fs::create_dir_all(parent).await {
                    return DownloadExecutionOutcome::Failed(format!(
                        "failed to create parent directory: {e}"
                    ));
                }
            }

            if let Some(expected) = file.size_bytes {
                if let Ok(meta) = tokio::fs::metadata(&file_dest).await {
                    if meta.is_file() && meta.len() == expected {
                        completed_bytes = completed_bytes.saturating_add(expected);
                        on_progress(DownloadEngineProgress {
                            bytes_downloaded: completed_bytes as i64,
                            total_bytes: aggregate_total,
                            stage: Some(format!("Downloading {}", file.relative_path.display())),
                            ..Default::default()
                        });
                        continue;
                    }
                }
            }

            let mut attempt_outcome = DownloadExecutionOutcome::Failed("download did not start".into());
            for attempt in 0..3 {
                if control.is_cancelled() {
                    return DownloadExecutionOutcome::Cancelled;
                }
                if control.is_paused() {
                    return DownloadExecutionOutcome::Paused;
                }

                let download_url = match api.fetch_download_url(public_key, &file.api_path).await {
                    Ok(u) => u,
                    Err(e) => {
                        if attempt < 2
                            && matches!(e, HttpError::RateLimited | HttpError::ServerError(_, _))
                        {
                            tokio::time::sleep(Duration::from_secs(1)).await;
                            continue;
                        }
                        return DownloadExecutionOutcome::Failed(e.to_string());
                    }
                };

                let base = completed_bytes;
                let sink = on_progress.clone();
                let label = format!("Downloading {}", file.relative_path.display());
                let wrapped_progress: ProgressSink = std::sync::Arc::new(move |mut p| {
                    p.bytes_downloaded = base.saturating_add(p.bytes_downloaded.max(0) as u64) as i64;
                    if let Some(agg) = aggregate_total {
                        p.total_bytes = Some(agg);
                        if let Some(speed) = p.speed {
                            if speed > 0.0 && agg > p.bytes_downloaded {
                                p.eta = Some((agg - p.bytes_downloaded) as f64 / speed);
                            }
                        }
                    }
                    p.stage = Some(label.clone());
                    sink(p);
                });

                attempt_outcome = self
                    .stream_single_file(
                        &download_url,
                        &file_dest,
                        file.size_bytes,
                        job.persisted.allow_overwrite,
                        control,
                        &wrapped_progress,
                    )
                    .await;

                match &attempt_outcome {
                    DownloadExecutionOutcome::Completed
                    | DownloadExecutionOutcome::Paused
                    | DownloadExecutionOutcome::Cancelled => break,
                    DownloadExecutionOutcome::Failed(msg)
                        if attempt < 2
                            && (msg.contains("401")
                                || msg.contains("403")
                                || msg.contains("410")) =>
                    {
                        // Temporary link expired — loop and request fresh download URL.
                        continue;
                    }
                    DownloadExecutionOutcome::Failed(_) => break,
                }
            }

            match attempt_outcome {
                DownloadExecutionOutcome::Completed => {
                    let actual_len = tokio::fs::metadata(&file_dest)
                        .await
                        .map(|m| m.len())
                        .ok()
                        .or(file.size_bytes)
                        .unwrap_or(0);
                    completed_bytes = completed_bytes.saturating_add(actual_len);
                    on_progress(DownloadEngineProgress {
                        bytes_downloaded: completed_bytes as i64,
                        total_bytes: aggregate_total,
                        stage: Some("Downloading folder...".to_string()),
                        ..Default::default()
                    });
                }
                other => return other,
            }
        }

        on_progress(DownloadEngineProgress {
            bytes_downloaded: completed_bytes as i64,
            total_bytes: aggregate_total.or(Some(completed_bytes as i64)),
            eta: Some(0.0),
            delivered_destination: Some(dest_root),
            delivered_is_directory: Some(true),
            ..Default::default()
        });
        DownloadExecutionOutcome::Completed
    }

    async fn collect_yandex_folder(
        &self,
        api: &YandexPublicApiClient,
        public_key: &str,
        root_api_path: &str,
        control: &JobControl,
    ) -> Result<FolderPlan, FolderPlanError> {
        let mut plan = FolderPlan::default();
        let mut visited: HashSet<String> = HashSet::new();
        let mut used_per_dir: HashMap<PathBuf, HashSet<String>> = HashMap::new();
        let mut queue: Vec<(String, PathBuf)> =
            vec![(normalize_api_path(root_api_path), PathBuf::new())];

        while let Some((api_path, rel_dir)) = queue.pop() {
            if control.is_cancelled() {
                return Err(FolderPlanError::Cancelled);
            }
            if control.is_paused() {
                return Err(FolderPlanError::Paused);
            }
            if !visited.insert(api_path.clone()) {
                continue;
            }

            let items = api
                .list_folder_all(public_key, &api_path)
                .await
                .map_err(FolderPlanError::Error)?;

            for item in items {
                let used = used_per_dir.entry(rel_dir.clone()).or_default();
                let unique = allocate_unique_name(&item.name, used);
                let rel_path = rel_dir.join(&unique);
                let child_api_path = if item.path.is_empty() {
                    join_api_path(&api_path, &item.name)
                } else {
                    item.path.clone()
                };

                if item.is_directory {
                    plan.directories.push(rel_path.clone());
                    queue.push((child_api_path, rel_path));
                } else {
                    plan.total_bytes = plan
                        .total_bytes
                        .saturating_add(item.size_bytes.unwrap_or(0));
                    plan.files.push(PlannedFile {
                        api_path: child_api_path,
                        relative_path: rel_path,
                        size_bytes: item.size_bytes,
                    });
                }
            }
        }

        Ok(plan)
    }

    pub(crate) async fn stream_single_file(
        &self,
        url: &Url,
        dest: &Path,
        expected_size: Option<u64>,
        allow_overwrite: bool,
        control: &JobControl,
        on_progress: &ProgressSink,
    ) -> DownloadExecutionOutcome {
        if control.is_cancelled() {
            return DownloadExecutionOutcome::Cancelled;
        }
        if control.is_paused() {
            return DownloadExecutionOutcome::Paused;
        }

        if let Some(parent) = dest.parent() {
            if !parent.as_os_str().is_empty() {
                if let Err(e) = tokio::fs::create_dir_all(parent).await {
                    return DownloadExecutionOutcome::Failed(format!(
                        "failed to create destination directory: {e}"
                    ));
                }
            }
        }

        if tokio::fs::try_exists(dest).await.unwrap_or(false) && !allow_overwrite {
            return DownloadExecutionOutcome::Failed(
                "destination file already exists and overwrite is disabled".to_string(),
            );
        }

        let part_path = part_file_path(dest);

        // If a completed partial file already exists with exact expected size, finalize it.
        if let Some(expected) = expected_size {
            if let Ok(meta) = tokio::fs::metadata(&part_path).await {
                if meta.is_file() && meta.len() == expected {
                    if let Err(e) = replace_file(&part_path, dest) {
                        return DownloadExecutionOutcome::Failed(format!(
                            "failed to finalize downloaded file: {e}"
                        ));
                    }
                    on_progress(DownloadEngineProgress {
                        bytes_downloaded: expected as i64,
                        total_bytes: Some(expected as i64),
                        eta: Some(0.0),
                        delivered_destination: Some(dest.to_path_buf()),
                        delivered_is_directory: Some(false),
                        ..Default::default()
                    });
                    return DownloadExecutionOutcome::Completed;
                }
            }
        }

        let mut retried_range_reset = false;
        loop {
            if control.is_cancelled() {
                let _ = tokio::fs::remove_file(&part_path).await;
                return DownloadExecutionOutcome::Cancelled;
            }
            if control.is_paused() {
                return DownloadExecutionOutcome::Paused;
            }

            let existing_bytes = tokio::fs::metadata(&part_path)
                .await
                .ok()
                .filter(|m| m.is_file())
                .map(|m| m.len())
                .unwrap_or(0);

            let range_header = if existing_bytes > 0 {
                Some(format!("bytes={existing_bytes}-"))
            } else {
                None
            };

            let req_fut = send_following_safe_redirects(
                url,
                Method::GET,
                range_header.as_deref(),
                self.allow_private_for_tests,
                DOWNLOAD_TIMEOUT,
            );

            let resp_res = tokio::select! {
                res = req_fut => res,
                _ = control.cancelled() => {
                    let _ = tokio::fs::remove_file(&part_path).await;
                    return DownloadExecutionOutcome::Cancelled;
                }
                _ = control.paused() => {
                    return DownloadExecutionOutcome::Paused;
                }
            };

            let (_final_url, resp) = match resp_res {
                Ok(v) => v,
                Err(e) => return DownloadExecutionOutcome::Failed(e.to_string()),
            };

            let status = resp.status().as_u16();
            if status == 416 && existing_bytes > 0 && !retried_range_reset {
                retried_range_reset = true;
                let _ = tokio::fs::remove_file(&part_path).await;
                continue;
            }
            if !(200..=299).contains(&status) {
                return DownloadExecutionOutcome::Failed(format!("HTTP error {status}"));
            }

            let resuming = status == 206 && existing_bytes > 0;
            let content_length = resp
                .headers()
                .get(CONTENT_LENGTH)
                .and_then(|v| v.to_str().ok())
                .and_then(|s| s.trim().parse::<u64>().ok());

            let total_bytes: Option<u64> = if resuming {
                resp.headers()
                    .get(CONTENT_RANGE)
                    .and_then(|v| v.to_str().ok())
                    .and_then(parse_content_range_total)
                    .or_else(|| content_length.map(|cl| existing_bytes.saturating_add(cl)))
                    .or(expected_size)
            } else {
                content_length.or(expected_size)
            };

            let mut file = if resuming {
                match OpenOptions::new()
                    .create(true)
                    .append(true)
                    .open(&part_path)
                    .await
                {
                    Ok(f) => f,
                    Err(e) => {
                        return DownloadExecutionOutcome::Failed(format!(
                            "failed to open partial file for resume: {e}"
                        ))
                    }
                }
            } else {
                match OpenOptions::new()
                    .create(true)
                    .write(true)
                    .truncate(true)
                    .open(&part_path)
                    .await
                {
                    Ok(f) => f,
                    Err(e) => {
                        return DownloadExecutionOutcome::Failed(format!(
                            "failed to create partial file: {e}"
                        ))
                    }
                }
            };

            let mut written_bytes: u64 = if resuming { existing_bytes } else { 0 };
            let mut stream = resp.bytes_stream();
            let started = Instant::now();
            let start_bytes = written_bytes;
            let mut last_emit = Instant::now() - PROGRESS_INTERVAL;

            loop {
                let next_chunk = tokio::select! {
                    biased;
                    _ = control.cancelled() => {
                        let _ = file.flush().await;
                        drop(file);
                        let _ = tokio::fs::remove_file(&part_path).await;
                        return DownloadExecutionOutcome::Cancelled;
                    }
                    _ = control.paused() => {
                        let _ = file.flush().await;
                        drop(file);
                        return DownloadExecutionOutcome::Paused;
                    }
                    chunk = stream.next() => chunk,
                };

                match next_chunk {
                    Some(Ok(bytes)) => {
                        if let Err(e) = file.write_all(&bytes).await {
                            let _ = file.flush().await;
                            return DownloadExecutionOutcome::Failed(format!(
                                "failed writing to disk: {e}"
                            ));
                        }
                        written_bytes = written_bytes.saturating_add(bytes.len() as u64);

                        if last_emit.elapsed() >= PROGRESS_INTERVAL {
                            let elapsed = started.elapsed().as_secs_f64();
                            let session_bytes = written_bytes.saturating_sub(start_bytes) as f64;
                            let speed = if elapsed > 0.05 {
                                Some(session_bytes / elapsed)
                            } else {
                                None
                            };
                            let eta = match (total_bytes, speed) {
                                (Some(tot), Some(spd)) if spd > 0.0 && tot > written_bytes => {
                                    Some((tot - written_bytes) as f64 / spd)
                                }
                                _ => None,
                            };
                            on_progress(DownloadEngineProgress {
                                bytes_downloaded: written_bytes as i64,
                                total_bytes: total_bytes.map(|t| t as i64),
                                speed,
                                eta,
                                ..Default::default()
                            });
                            last_emit = Instant::now();
                        }
                    }
                    Some(Err(e)) => {
                        let _ = file.flush().await;
                        return DownloadExecutionOutcome::Failed(format!("stream interrupted: {e}"));
                    }
                    None => break,
                }
            }

            if let Err(e) = file.flush().await {
                return DownloadExecutionOutcome::Failed(format!("failed flushing file: {e}"));
            }
            if let Err(e) = file.sync_all().await {
                return DownloadExecutionOutcome::Failed(format!("failed syncing file: {e}"));
            }
            drop(file);

            if let Some(expected) = total_bytes {
                if expected > 0 && written_bytes != expected {
                    return DownloadExecutionOutcome::Failed(format!(
                        "downloaded size mismatch: expected {expected} bytes, got {written_bytes}"
                    ));
                }
            }

            if let Err(e) = replace_file(&part_path, dest) {
                return DownloadExecutionOutcome::Failed(format!(
                    "failed to move downloaded file into place: {e}"
                ));
            }

            on_progress(DownloadEngineProgress {
                bytes_downloaded: written_bytes as i64,
                total_bytes: total_bytes.or(Some(written_bytes)).map(|t| t as i64),
                eta: Some(0.0),
                delivered_destination: Some(dest.to_path_buf()),
                delivered_is_directory: Some(false),
                ..Default::default()
            });

            return DownloadExecutionOutcome::Completed;
        }
    }
}

#[async_trait]
impl DownloadEngine for PublicHttpDownloadEngine {
    fn kind(&self) -> DownloadEngineKind {
        DownloadEngineKind::PublicHttp
    }

    fn supports_pause(&self, _job: &DownloadJob) -> bool {
        true
    }

    async fn execute(
        &self,
        job: &DownloadJob,
        control: JobControl,
        on_progress: ProgressSink,
    ) -> DownloadExecutionOutcome {
        if control.is_cancelled() {
            return DownloadExecutionOutcome::Cancelled;
        }
        if control.is_paused() {
            return DownloadExecutionOutcome::Paused;
        }

        // Case 1: Yandex Disk public folder
        if job.persisted.is_directory {
            let public_key = job
                .persisted
                .public_key
                .clone()
                .unwrap_or_else(|| job.persisted.source_path.clone());
            if public_key.trim().is_empty() {
                return DownloadExecutionOutcome::Failed(
                    "missing public folder link for directory download".to_string(),
                );
            }
            return self
                .execute_yandex_folder(job, &public_key, &control, &on_progress)
                .await;
        }

        // Case 2: Single file (direct HTTP URL or Yandex single public file)
        let target_url = if let Some(transient) = &job.transient_source_url {
            match validate_url_with_policy(transient.as_str(), self.allow_private_for_tests) {
                Ok(u) => u,
                Err(e) => return DownloadExecutionOutcome::Failed(e.to_string()),
            }
        } else if let Some(public_key) = &job.persisted.public_key {
            let api_path = if job.persisted.source_path.starts_with('/') {
                job.persisted.source_path.as_str()
            } else {
                "/"
            };
            match self.yandex_api().fetch_download_url(public_key, api_path).await {
                Ok(u) => u,
                Err(e) => return DownloadExecutionOutcome::Failed(e.to_string()),
            }
        } else {
            let parsed = match validate_url_with_policy(
                &job.persisted.source_path,
                self.allow_private_for_tests,
            ) {
                Ok(u) => u,
                Err(e) => return DownloadExecutionOutcome::Failed(e.to_string()),
            };
            // If someone queued a Yandex public link directly into PublicHttp, resolve fresh download URL.
            if let Some(norm) = normalize_yandex_public_url(&parsed) {
                match self.yandex_api().fetch_download_url(norm.as_str(), "/").await {
                    Ok(u) => u,
                    Err(e) => return DownloadExecutionOutcome::Failed(e.to_string()),
                }
            } else {
                parsed
            }
        };

        let dest = PathBuf::from(&job.persisted.local_path);
        let expected_size = job
            .persisted
            .expected_size
            .and_then(|s| u64::try_from(s).ok());

        self.stream_single_file(
            &target_url,
            &dest,
            expected_size,
            job.persisted.allow_overwrite,
            &control,
            &on_progress,
        )
        .await
    }

    async fn cancel_queued(&self, job: &DownloadJob) {
        let dest = PathBuf::from(&job.persisted.local_path);
        let _ = tokio::fs::remove_file(part_file_path(&dest)).await;
    }
}

#[derive(Default)]
struct FolderPlan {
    directories: Vec<PathBuf>,
    files: Vec<PlannedFile>,
    total_bytes: u64,
}

struct PlannedFile {
    api_path: String,
    relative_path: PathBuf,
    size_bytes: Option<u64>,
}

enum FolderPlanError {
    Cancelled,
    Paused,
    Error(HttpError),
}

fn normalize_api_path(path: &str) -> String {
    let trimmed = path.trim();
    if trimmed.is_empty() || trimmed == "/" {
        "/".to_string()
    } else if trimmed.starts_with('/') {
        trimmed.to_string()
    } else {
        format!("/{trimmed}")
    }
}

fn join_api_path(parent: &str, name: &str) -> String {
    let clean_parent = parent.trim_end_matches('/');
    let clean_name = name.trim_start_matches('/');
    if clean_parent.is_empty() {
        format!("/{clean_name}")
    } else {
        format!("{clean_parent}/{clean_name}")
    }
}

fn allocate_unique_name(raw: &str, used: &mut HashSet<String>) -> String {
    let base_safe = safe_local_name(raw, "item");
    let lower = base_safe.to_ascii_lowercase();
    if used.insert(lower) {
        return base_safe;
    }

    let (stem, ext) = match base_safe.rfind('.') {
        Some(idx) if idx > 0 => (&base_safe[..idx], Some(&base_safe[idx..])),
        _ => (base_safe.as_str(), None),
    };

    let mut counter = 2u32;
    loop {
        let candidate = match ext {
            Some(e) => format!("{stem}-{counter}{e}"),
            None => format!("{stem}-{counter}"),
        };
        if used.insert(candidate.to_ascii_lowercase()) {
            return candidate;
        }
        counter += 1;
    }
}

pub(crate) fn part_file_path(dest: &Path) -> PathBuf {
    let mut os = OsString::from(dest.as_os_str());
    os.push(".downdone.part");
    PathBuf::from(os)
}

fn parse_content_range_total(header: &str) -> Option<u64> {
    let total = header.rsplit('/').next()?.trim();
    if total == "*" {
        return None;
    }
    total.parse::<u64>().ok()
}

#[cfg(not(windows))]
pub(crate) fn replace_file(from: &Path, to: &Path) -> io::Result<()> {
    std::fs::rename(from, to)
}

#[cfg(windows)]
pub(crate) fn replace_file(from: &Path, to: &Path) -> io::Result<()> {
    use std::os::windows::ffi::OsStrExt;
    use windows_sys::Win32::Storage::FileSystem::{
        MoveFileExW, MOVEFILE_REPLACE_EXISTING, MOVEFILE_WRITE_THROUGH,
    };
    let from: Vec<u16> = from.as_os_str().encode_wide().chain(Some(0)).collect();
    let to: Vec<u16> = to.as_os_str().encode_wide().chain(Some(0)).collect();
    if unsafe {
        MoveFileExW(
            from.as_ptr(),
            to.as_ptr(),
            MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH,
        )
    } == 0
    {
        Err(io::Error::last_os_error())
    } else {
        Ok(())
    }
}
