use crate::downloads::engine::{
    DownloadEngine, DownloadEngineProgress, DownloadExecutionOutcome, JobControl, ProgressSink,
};
use crate::http::link_replacement::{
    strong_etag, DownloadLinkReplacementVerifier, StrictResumeValidationError,
};
use crate::http::policy::{
    is_attachment_disposition, safe_local_name, validate_url_with_policy, HttpError,
};
use crate::http::resolvers::{
    is_allowed_yandex_download_url, is_html_content_type, is_html_expected_file,
    looks_like_html_payload, normalize_yandex_public_key_str, normalize_yandex_public_url,
    parse_content_range, send_following_safe_redirects_with_if_range, YandexPublicApiClient,
};
use crate::models::download_job::{DownloadEngineKind, DownloadJob, DownloadStatus};
use async_trait::async_trait;
use futures_util::StreamExt;
use reqwest::header::{
    CONTENT_DISPOSITION, CONTENT_ENCODING, CONTENT_LENGTH, CONTENT_RANGE, CONTENT_TYPE, ETAG,
    LAST_MODIFIED,
};
use reqwest::Method;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::{HashMap, HashSet};
use std::ffi::OsString;
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant};
use tokio::fs::OpenOptions;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use url::Url;
use uuid::Uuid;

const PROGRESS_INTERVAL: Duration = Duration::from_millis(100);
const DOWNLOAD_TIMEOUT: Duration = Duration::from_secs(60 * 60 * 6);
const MAX_DOWNLOAD_ATTEMPTS: usize = 5;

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

    pub fn partial_file_path(dest: &Path) -> PathBuf {
        part_file_path(dest)
    }

    pub fn partial_sidecar_path(partial_path: &Path) -> PathBuf {
        sidecar_file_path(partial_path)
    }

    #[allow(clippy::too_many_arguments)]
    pub fn update_sidecar_identity(
        sidecar_path: &Path,
        identity_key: &str,
        expected_size: Option<u64>,
        sha256: Option<&str>,
        md5: Option<&str>,
        strong_etag: Option<&str>,
        last_modified: Option<&str>,
        origin_host: Option<&str>,
    ) -> io::Result<()> {
        let new_identity = Self::partial_identity(
            identity_key,
            "",
            expected_size,
            normalized_hex(sha256).as_deref(),
            normalized_hex(md5).as_deref(),
        );
        let sidecar = PublicPartialSidecar {
            identity: new_identity,
            etag: strong_etag.map(str::to_string),
            last_modified: last_modified.map(str::to_string),
            expected_size,
            url: Some(identity_key.to_string()),
            origin_host: origin_host.map(|h| h.to_lowercase()),
            sha256: normalized_hex(sha256),
        };
        write_sidecar(&sidecar, sidecar_path)
    }

    pub fn partial_identity(
        public_key: &str,
        api_path: &str,
        expected_size: Option<u64>,
        sha256: Option<&str>,
        md5: Option<&str>,
    ) -> String {
        let size_token = expected_size
            .map(|s| s.to_string())
            .unwrap_or_else(|| "unknown".to_string());
        let hash_token = normalized_hex(sha256)
            .or_else(|| normalized_hex(md5))
            .unwrap_or_default();
        let raw = format!("{public_key}|{api_path}|{size_token}|{hash_token}");
        let digest = Sha256::digest(raw.as_bytes());
        hex_lower(&digest)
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
        if control.is_paused() || control.is_terminating() {
            return DownloadExecutionOutcome::Paused;
        }

        on_progress(DownloadEngineProgress {
            stage: Some("Listing public folder...".to_string()),
            indeterminate: true,
            ..Default::default()
        });

        let api = self.yandex_api();
        let root_api_path = if job.persisted.public_key.is_some()
            && job.persisted.source_path.trim().starts_with('/')
        {
            normalize_api_path(&job.persisted.source_path)
        } else {
            "/".to_string()
        };

        let plan = match self
            .collect_yandex_folder(&api, public_key, &root_api_path, control)
            .await
        {
            Ok(plan) => plan,
            Err(FolderPlanError::Cancelled) => return DownloadExecutionOutcome::Cancelled,
            Err(FolderPlanError::Paused) => return DownloadExecutionOutcome::Paused,
            Err(FolderPlanError::Error(e)) => {
                return DownloadExecutionOutcome::Failed(e.to_string())
            }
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
            if control.is_paused() || control.is_terminating() {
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

            let base = completed_bytes;
            let sink = on_progress.clone();
            let label = format!("Downloading {}", file.relative_path.display());
            let wrapped_progress: ProgressSink = Arc::new(move |mut p| {
                p.bytes_downloaded = base.saturating_add(p.bytes_downloaded.max(0) as u64) as i64;
                if let Some(agg) = aggregate_total {
                    p.total_bytes = Some(agg);
                    if let Some(speed) = p.speed {
                        if speed > 0.0 && agg > p.bytes_downloaded {
                            p.eta = Some((agg - p.bytes_downloaded) as f64 / speed);
                        }
                    }
                }
                p.delivered_destination = None;
                p.delivered_is_directory = None;
                p.stage = Some(label.clone());
                sink(p);
            });

            let outcome = self
                .download_file_verified(
                    FileDownloadSource::Yandex {
                        api: &api,
                        public_key,
                        api_path: &file.api_path,
                        initial_url: None,
                    },
                    &file_dest,
                    file.size_bytes,
                    file.sha256.as_deref(),
                    file.md5.as_deref(),
                    job.persisted.allow_overwrite,
                    true,
                    control,
                    &wrapped_progress,
                )
                .await;

            match outcome {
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
            if control.is_paused() || control.is_terminating() {
                return Err(FolderPlanError::Paused);
            }
            if !visited.insert(api_path.clone()) {
                continue;
            }

            let items = tokio::select! {
                res = api.list_folder_all(public_key, &api_path) => {
                    res.map_err(FolderPlanError::Error)?
                }
                _ = control.cancelled() => return Err(FolderPlanError::Cancelled),
                _ = control.paused() => return Err(FolderPlanError::Paused),
                _ = control.terminated() => return Err(FolderPlanError::Paused),
            };

            for item in items {
                let used = used_per_dir.entry(rel_dir.clone()).or_default();
                let unique = allocate_unique_name(&item.name, used);
                let rel_path = rel_dir.join(&unique);
                let child_api_path = if item.path.trim().is_empty() {
                    join_api_path(&api_path, &item.name)
                } else {
                    normalize_api_path(&item.path)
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
                        sha256: item.sha256,
                        md5: item.md5,
                    });
                }
            }
        }

        Ok(plan)
    }

    #[allow(clippy::too_many_arguments)]
    async fn download_file_verified(
        &self,
        source: FileDownloadSource<'_>,
        dest: &Path,
        expected_size: Option<u64>,
        expected_sha256: Option<&str>,
        expected_md5: Option<&str>,
        allow_overwrite: bool,
        is_folder_item: bool,
        control: &JobControl,
        on_progress: &ProgressSink,
    ) -> DownloadExecutionOutcome {
        self.download_file_verified_with_options(
            source,
            dest,
            expected_size,
            expected_sha256,
            expected_md5,
            allow_overwrite,
            is_folder_item,
            None,
            false,
            None,
            control,
            on_progress,
        )
        .await
    }

    #[allow(clippy::too_many_arguments)]
    async fn download_file_verified_with_options(
        &self,
        source: FileDownloadSource<'_>,
        dest: &Path,
        expected_size: Option<u64>,
        expected_sha256: Option<&str>,
        expected_md5: Option<&str>,
        allow_overwrite: bool,
        is_folder_item: bool,
        staging_override: Option<&Path>,
        strict_206_resume: bool,
        pinned_validator: Option<&str>,
        control: &JobControl,
        on_progress: &ProgressSink,
    ) -> DownloadExecutionOutcome {
        if control.is_cancelled() {
            return DownloadExecutionOutcome::Cancelled;
        }
        if control.is_paused() || control.is_terminating() {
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

        let norm_sha256 = normalized_hex(expected_sha256);
        let norm_md5 = normalized_hex(expected_md5);
        let (identity_pk, identity_path) = match &source {
            FileDownloadSource::Yandex {
                public_key,
                api_path,
                ..
            } => (*public_key, *api_path),
            FileDownloadSource::Direct { identity_key, .. } => (*identity_key, ""),
        };
        let identity = Self::partial_identity(
            identity_pk,
            identity_path,
            expected_size,
            norm_sha256.as_deref(),
            norm_md5.as_deref(),
        );

        // Existing destination handling: never blindly skip solely on size == expected_size.
        let has_expected_checksum = norm_sha256.is_some() || norm_md5.is_some();
        if tokio::fs::try_exists(dest).await.unwrap_or(false) {
            let dest_meta = match tokio::fs::metadata(dest).await {
                Ok(m) if m.is_file() => m,
                _ => {
                    return DownloadExecutionOutcome::Failed(
                        "destination path already exists and is not a regular file".to_string(),
                    );
                }
            };
            let existing_size = dest_meta.len();
            let size_matches = expected_size.map_or(true, |exp| existing_size == exp);
            let verified_checksum = if has_expected_checksum {
                size_matches
                    && matches!(
                        verify_file_checksums(dest, norm_sha256.as_deref(), norm_md5.as_deref())
                            .await,
                        Ok(ChecksumOutcome::Matched)
                    )
            } else {
                false
            };

            if !allow_overwrite {
                if is_folder_item && has_expected_checksum && verified_checksum {
                    emit_completed_progress(
                        existing_size,
                        expected_size,
                        dest,
                        is_folder_item,
                        on_progress,
                    );
                    return DownloadExecutionOutcome::Completed;
                }
                return DownloadExecutionOutcome::Failed(
                    "destination file already exists and overwrite is disabled".to_string(),
                );
            } else if has_expected_checksum {
                if verified_checksum {
                    emit_completed_progress(
                        existing_size,
                        expected_size,
                        dest,
                        is_folder_item,
                        on_progress,
                    );
                    return DownloadExecutionOutcome::Completed;
                }
            } else if is_folder_item {
                if let Some(exp) = expected_size {
                    if existing_size == exp {
                        emit_completed_progress(
                            existing_size,
                            expected_size,
                            dest,
                            is_folder_item,
                            on_progress,
                        );
                        return DownloadExecutionOutcome::Completed;
                    }
                }
            }
        }

        let part_path = staging_override
            .map(PathBuf::from)
            .unwrap_or_else(|| part_file_path(dest));
        let sidecar_path = sidecar_file_path(&part_path);
        let sidecar_url = (!identity_pk.trim().is_empty()).then(|| identity_pk.to_string());
        if strict_206_resume && part_path.is_file() {
            let existing_ok = read_sidecar(&sidecar_path)
                .await
                .is_some_and(|s| s.identity == identity);
            if !existing_ok {
                return DownloadExecutionOutcome::Failed(
                    "Local partial sidecar does not match verified replacement identity."
                        .to_string(),
                );
            }
        }
        let mut sidecar = match Self::prepare_partial_and_sidecar(
            &part_path,
            &sidecar_path,
            &identity,
            expected_size,
            sidecar_url,
            norm_sha256.as_deref(),
            norm_md5.as_deref(),
            dest,
            allow_overwrite,
            is_folder_item,
            on_progress,
        )
        .await
        {
            PartialPrepResult::AlreadyCompleted => return DownloadExecutionOutcome::Completed,
            PartialPrepResult::Failed(msg) => return DownloadExecutionOutcome::Failed(msg),
            PartialPrepResult::Ready(s) => s,
        };

        let mut cached_initial_url = match &source {
            FileDownloadSource::Yandex { initial_url, .. } => initial_url.clone(),
            FileDownloadSource::Direct { url, .. } => Some((*url).clone()),
        };

        let mut last_error: Option<String> = None;

        for attempt in 0..MAX_DOWNLOAD_ATTEMPTS {
            if control.is_cancelled() {
                remove_partial_and_sidecar(&part_path, &sidecar_path).await;
                return DownloadExecutionOutcome::Cancelled;
            }
            if control.is_paused() || control.is_terminating() {
                return DownloadExecutionOutcome::Paused;
            }

            let target_url = if let Some(u) = cached_initial_url.take() {
                u
            } else {
                match &source {
                    FileDownloadSource::Yandex {
                        api,
                        public_key,
                        api_path,
                        ..
                    } => {
                        let url_res = tokio::select! {
                            res = api.fetch_download_url(public_key, api_path) => res,
                            _ = control.cancelled() => {
                                remove_partial_and_sidecar(&part_path, &sidecar_path).await;
                                return DownloadExecutionOutcome::Cancelled;
                            }
                            _ = control.paused() => return DownloadExecutionOutcome::Paused,
                            _ = control.terminated() => return DownloadExecutionOutcome::Paused,
                        };
                        match url_res {
                            Ok(u) => u,
                            Err(e) => {
                                let msg = e.to_string();
                                last_error = Some(msg.clone());
                                if attempt + 1 < MAX_DOWNLOAD_ATTEMPTS && is_retryable_http_err(&e)
                                {
                                    match wait_backoff_or_control(attempt, control).await {
                                        ControlWait::Continue => continue,
                                        ControlWait::Cancelled => {
                                            remove_partial_and_sidecar(&part_path, &sidecar_path)
                                                .await;
                                            return DownloadExecutionOutcome::Cancelled;
                                        }
                                        ControlWait::Paused => {
                                            return DownloadExecutionOutcome::Paused
                                        }
                                    }
                                }
                                return DownloadExecutionOutcome::Failed(msg);
                            }
                        }
                    }
                    FileDownloadSource::Direct { url, .. } => (*url).clone(),
                }
            };

            let enforce_yandex_host = matches!(source, FileDownloadSource::Yandex { .. })
                && !self.allow_private_for_tests
                && self.yandex_api_base_url.is_none();

            let effective_dest = if staging_override.is_some() {
                resolve_non_overwriting_destination(dest, allow_overwrite)
            } else {
                dest.to_path_buf()
            };
            match self
                .attempt_http_stream(
                    &target_url,
                    enforce_yandex_host,
                    &part_path,
                    &sidecar_path,
                    &mut sidecar,
                    &effective_dest,
                    expected_size,
                    norm_sha256.as_deref(),
                    norm_md5.as_deref(),
                    allow_overwrite,
                    is_folder_item,
                    strict_206_resume,
                    pinned_validator,
                    control,
                    on_progress,
                )
                .await
            {
                Ok(()) => return DownloadExecutionOutcome::Completed,
                Err(StreamAttemptOutcome::Cancelled) => {
                    remove_partial_and_sidecar(&part_path, &sidecar_path).await;
                    return DownloadExecutionOutcome::Cancelled;
                }
                Err(StreamAttemptOutcome::Paused) => {
                    return DownloadExecutionOutcome::Paused;
                }
                Err(StreamAttemptOutcome::ExpiredLink(msg)) => {
                    last_error = Some(msg.clone());
                    if matches!(source, FileDownloadSource::Yandex { .. })
                        && attempt + 1 < MAX_DOWNLOAD_ATTEMPTS
                    {
                        // Refresh temporary CDN URL via Yandex API on next iteration while keeping partial bytes.
                        continue;
                    }
                    return DownloadExecutionOutcome::Failed(msg);
                }
                Err(StreamAttemptOutcome::Retryable(msg)) => {
                    last_error = Some(msg.clone());
                    if let FileDownloadSource::Direct { url, .. } = &source {
                        cached_initial_url = Some((*url).clone());
                    }
                    if attempt + 1 < MAX_DOWNLOAD_ATTEMPTS {
                        match wait_backoff_or_control(attempt, control).await {
                            ControlWait::Continue => continue,
                            ControlWait::Cancelled => {
                                remove_partial_and_sidecar(&part_path, &sidecar_path).await;
                                return DownloadExecutionOutcome::Cancelled;
                            }
                            ControlWait::Paused => return DownloadExecutionOutcome::Paused,
                        }
                    }
                    return DownloadExecutionOutcome::Failed(msg);
                }
                Err(StreamAttemptOutcome::Fatal(msg)) => {
                    return DownloadExecutionOutcome::Failed(msg);
                }
            }
        }

        DownloadExecutionOutcome::Failed(
            last_error.unwrap_or_else(|| "could not download the file after several attempts".into()),
        )
    }

    #[allow(clippy::too_many_arguments)]
    async fn prepare_partial_and_sidecar(
        part_path: &Path,
        sidecar_path: &Path,
        identity: &str,
        expected_size: Option<u64>,
        source_url: Option<String>,
        expected_sha256: Option<&str>,
        expected_md5: Option<&str>,
        dest: &Path,
        allow_overwrite: bool,
        is_folder_item: bool,
        on_progress: &ProgressSink,
    ) -> PartialPrepResult {
        let mut existing_sidecar: Option<PublicPartialSidecar> = None;

        if tokio::fs::try_exists(part_path).await.unwrap_or(false) {
            if let Some(sidecar) = read_sidecar(sidecar_path).await {
                if sidecar.identity == identity {
                    existing_sidecar = Some(sidecar);
                    if let Some(exp) = expected_size {
                        if let Ok(meta) = tokio::fs::metadata(part_path).await {
                            if meta.is_file() && meta.len() == exp {
                                let checksum_ok =
                                    if expected_sha256.is_some() || expected_md5.is_some() {
                                        matches!(
                                            verify_file_checksums(
                                                part_path,
                                                expected_sha256,
                                                expected_md5,
                                            )
                                            .await,
                                            Ok(ChecksumOutcome::Matched)
                                        )
                                    } else {
                                        true
                                    };
                                if checksum_ok {
                                    if let Err(msg) = finalize_partial_file(
                                        part_path,
                                        sidecar_path,
                                        dest,
                                        allow_overwrite,
                                    )
                                    .await
                                    {
                                        return PartialPrepResult::Failed(msg);
                                    }
                                    emit_completed_progress(
                                        exp,
                                        expected_size,
                                        dest,
                                        is_folder_item,
                                        on_progress,
                                    );
                                    return PartialPrepResult::AlreadyCompleted;
                                }
                                remove_partial_and_sidecar(part_path, sidecar_path).await;
                                existing_sidecar = None;
                            }
                        }
                    }
                } else {
                    remove_partial_and_sidecar(part_path, sidecar_path).await;
                }
            } else {
                remove_partial_and_sidecar(part_path, sidecar_path).await;
            }
        } else {
            let _ = tokio::fs::remove_file(sidecar_path).await;
        }

        let origin_host = source_url
            .as_deref()
            .and_then(|s| Url::parse(s).ok())
            .and_then(|u| u.host_str().map(|h| h.to_lowercase()))
            .or_else(|| existing_sidecar.as_ref().and_then(|s| s.origin_host.clone()));
        let initial_sidecar = PublicPartialSidecar {
            identity: identity.to_string(),
            etag: existing_sidecar.as_ref().and_then(|s| s.etag.clone()),
            last_modified: existing_sidecar
                .as_ref()
                .and_then(|s| s.last_modified.clone()),
            expected_size: expected_size
                .or_else(|| existing_sidecar.as_ref().and_then(|s| s.expected_size)),
            url: source_url.or_else(|| existing_sidecar.as_ref().and_then(|s| s.url.clone())),
            origin_host,
            sha256: expected_sha256
                .map(str::to_string)
                .or_else(|| existing_sidecar.as_ref().and_then(|s| s.sha256.clone())),
        };
        if let Err(e) = write_sidecar(&initial_sidecar, sidecar_path) {
            return PartialPrepResult::Failed(format!("failed to write download sidecar: {e}"));
        }

        PartialPrepResult::Ready(initial_sidecar)
    }

    #[allow(clippy::too_many_arguments)]
    async fn attempt_http_stream(
        &self,
        url: &Url,
        enforce_yandex_host: bool,
        part_path: &Path,
        sidecar_path: &Path,
        sidecar: &mut PublicPartialSidecar,
        dest: &Path,
        expected_size: Option<u64>,
        expected_sha256: Option<&str>,
        expected_md5: Option<&str>,
        allow_overwrite: bool,
        is_folder_item: bool,
        strict_206_resume: bool,
        pinned_validator: Option<&str>,
        control: &JobControl,
        on_progress: &ProgressSink,
    ) -> Result<(), StreamAttemptOutcome> {
        let mut existing_bytes = tokio::fs::metadata(part_path)
            .await
            .ok()
            .filter(|m| m.is_file())
            .map(|m| m.len())
            .unwrap_or(0);

        if let Some(exp) = expected_size {
            if existing_bytes > exp {
                let mut f = open_partial_truncate(part_path).await.map_err(|e| {
                    StreamAttemptOutcome::Fatal(format!("failed truncating oversized partial: {e}"))
                })?;
                let _ = f.flush().await;
                existing_bytes = 0;
            }
        }

        let effective_strict_206 = strict_206_resume && existing_bytes > 0;
        let range_header = (existing_bytes > 0).then(|| format!("bytes={existing_bytes}-"));
        let if_range = if existing_bytes > 0 {
            pinned_validator
                .map(str::to_string)
                .or_else(|| sidecar.if_range_validator().map(str::to_string))
        } else {
            None
        };

        let req_fut = send_following_safe_redirects_with_if_range(
            url,
            Method::GET,
            range_header.as_deref(),
            if_range.as_deref(),
            self.allow_private_for_tests,
            DOWNLOAD_TIMEOUT,
        );

        let resp_res = tokio::select! {
            res = req_fut => res,
            _ = control.cancelled() => return Err(StreamAttemptOutcome::Cancelled),
            _ = control.paused() => return Err(StreamAttemptOutcome::Paused),
            _ = control.terminated() => return Err(StreamAttemptOutcome::Paused),
        };

        let (final_url, resp) = match resp_res {
            Ok(v) => v,
            Err(e) => {
                return Err(if is_retryable_http_err(&e) {
                    StreamAttemptOutcome::Retryable(e.to_string())
                } else {
                    StreamAttemptOutcome::Fatal(e.to_string())
                })
            }
        };

        if enforce_yandex_host && !is_allowed_yandex_download_url(&final_url) {
            return Err(StreamAttemptOutcome::Fatal(
                "download redirected to a disallowed host".to_string(),
            ));
        }

        let status = resp.status().as_u16();
        let etag = header_trimmed(resp.headers().get(ETAG));
        let last_modified = header_trimmed(resp.headers().get(LAST_MODIFIED));
        let content_length = resp
            .headers()
            .get(CONTENT_LENGTH)
            .and_then(|v| v.to_str().ok())
            .and_then(|s| s.trim().parse::<u64>().ok());

        if status == 416 {
            if existing_bytes > 0 && expected_size == Some(existing_bytes) {
                if expected_sha256.is_some() || expected_md5.is_some() {
                    match verify_file_checksums(part_path, expected_sha256, expected_md5).await {
                        Ok(ChecksumOutcome::Matched) => {}
                        Ok(ChecksumOutcome::Sha256Mismatch) => {
                            remove_partial_and_sidecar(part_path, sidecar_path).await;
                            return Err(StreamAttemptOutcome::Fatal(checksum_mismatch_msg(
                                dest, "SHA-256",
                            )));
                        }
                        Ok(ChecksumOutcome::Md5Mismatch) => {
                            remove_partial_and_sidecar(part_path, sidecar_path).await;
                            return Err(StreamAttemptOutcome::Fatal(checksum_mismatch_msg(
                                dest, "MD5",
                            )));
                        }
                        Err(e) => {
                            remove_partial_and_sidecar(part_path, sidecar_path).await;
                            return Err(StreamAttemptOutcome::Fatal(format!(
                                "downloaded file verification failed: {e}"
                            )));
                        }
                    }
                }
                finalize_partial_file(part_path, sidecar_path, dest, allow_overwrite)
                    .await
                    .map_err(StreamAttemptOutcome::Fatal)?;
                emit_completed_progress(
                    existing_bytes,
                    expected_size,
                    dest,
                    is_folder_item,
                    on_progress,
                );
                return Ok(());
            }
            remove_partial_and_sidecar(part_path, sidecar_path).await;
            return Err(StreamAttemptOutcome::Fatal(
                "the server did not allow resuming the download from the current position (HTTP 416)"
                    .to_string(),
            ));
        }

        if matches!(status, 401 | 403 | 410) {
            return Err(StreamAttemptOutcome::ExpiredLink(format!(
                "HTTP error {status}: temporary download link unavailable or expired"
            )));
        }

        if status == 429 || (500..=599).contains(&status) {
            return Err(StreamAttemptOutcome::Retryable(format!(
                "upstream HTTP error {status}"
            )));
        }

        if !(200..=299).contains(&status) {
            return Err(StreamAttemptOutcome::Fatal(format!("HTTP error {status}")));
        }

        let resp_encoding = resp
            .headers()
            .get(CONTENT_ENCODING)
            .and_then(|v| v.to_str().ok());
        if let Err(enc_err) =
            DownloadLinkReplacementVerifier::validate_content_encoding(resp_encoding)
        {
            return Err(StreamAttemptOutcome::Fatal(enc_err.to_string()));
        }

        let resp_content_type = resp
            .headers()
            .get(CONTENT_TYPE)
            .and_then(|v| v.to_str().ok());
        let is_attachment_resp = resp
            .headers()
            .get(CONTENT_DISPOSITION)
            .and_then(|v| v.to_str().ok())
            .is_some_and(is_attachment_disposition);
        let dest_name = dest.file_name().and_then(|n| n.to_str()).unwrap_or("");
        let html_expected = is_html_expected_file(dest_name);
        if is_html_content_type(resp_content_type) && !is_attachment_resp && !html_expected {
            return Err(StreamAttemptOutcome::Fatal(
                "HTML web page returned instead of a direct file".to_string(),
            ));
        }

        let (resuming, expected_http_total, explicitly_reported_zero_length) = if status == 206 {
            let content_range = resp
                .headers()
                .get(CONTENT_RANGE)
                .and_then(|v| v.to_str().ok())
                .ok_or_else(|| {
                    StreamAttemptOutcome::Retryable("HTTP 206 missing Content-Range header".into())
                })?;
            let parsed = parse_content_range(content_range).ok_or_else(|| {
                StreamAttemptOutcome::Retryable("HTTP 206 returned invalid Content-Range".into())
            })?;
            if parsed.start != existing_bytes {
                return Err(StreamAttemptOutcome::Fatal(format!(
                    "HTTP 206 Content-Range start {} does not match current offset {}",
                    parsed.start, existing_bytes
                )));
            }
            if let Some(pinned) = if_range.as_deref() {
                if let Some(actual_strong) = etag.as_deref().and_then(strong_etag) {
                    if actual_strong != pinned {
                        return Err(StreamAttemptOutcome::Fatal(
                            StrictResumeValidationError::ValidatorChangedBetweenVerifyAndResume {
                                expected: pinned.to_string(),
                                actual: Some(actual_strong),
                            }
                            .to_string(),
                        ));
                    }
                }
            }
            let expected_total = parsed
                .total
                .or_else(|| content_length.map(|cl| existing_bytes.saturating_add(cl)))
                .or(Some(parsed.end.saturating_add(1)));
            if etag.is_some() || last_modified.is_some() {
                sidecar.update_validators(etag, last_modified, false);
                write_sidecar(sidecar, sidecar_path).map_err(|e| {
                    StreamAttemptOutcome::Fatal(format!("failed updating sidecar: {e}"))
                })?;
            }
            (existing_bytes > 0, expected_total, parsed.total == Some(0))
        } else if status == 200 {
            if effective_strict_206 {
                return Err(StreamAttemptOutcome::Fatal(
                    StrictResumeValidationError::UnexpectedHttp200OnResume.to_string(),
                ));
            }
            sidecar.update_validators(etag, last_modified, true);
            write_sidecar(sidecar, sidecar_path).map_err(|e| {
                StreamAttemptOutcome::Fatal(format!("failed updating sidecar: {e}"))
            })?;
            (false, content_length, content_length == Some(0))
        } else {
            return Err(StreamAttemptOutcome::Fatal(format!(
                "unexpected HTTP status {status}"
            )));
        };

        let total_bytes = expected_http_total.or(expected_size);

        let mut file = if resuming {
            open_partial_append(part_path).await.map_err(|e| {
                StreamAttemptOutcome::Fatal(format!("failed to open partial file for resume: {e}"))
            })?
        } else {
            let f = open_partial_truncate(part_path).await.map_err(|e| {
                StreamAttemptOutcome::Fatal(format!("failed to create partial file: {e}"))
            })?;
            if existing_bytes > 0 {
                on_progress(DownloadEngineProgress {
                    bytes_downloaded: 0,
                    total_bytes: total_bytes.map(|t| t as i64),
                    ..Default::default()
                });
            }
            f
        };

        let mut written_bytes: u64 = if resuming { existing_bytes } else { 0 };
        on_progress(DownloadEngineProgress {
            bytes_downloaded: written_bytes as i64,
            total_bytes: total_bytes.map(|t| t as i64),
            ..Default::default()
        });

        let mut stream = resp.bytes_stream();
        let started = Instant::now();
        let start_bytes = written_bytes;
        let mut checked_initial_bytes = false;
        let mut last_emit: Option<Instant> = None;

        loop {
            let next_chunk = tokio::select! {
                biased;
                _ = control.cancelled() => {
                    let _ = file.flush().await;
                    drop(file);
                    return Err(StreamAttemptOutcome::Cancelled);
                }
                _ = control.paused() => {
                    let _ = file.flush().await;
                    let _ = file.sync_all().await;
                    drop(file);
                    return Err(StreamAttemptOutcome::Paused);
                }
                _ = control.terminated() => {
                    let _ = file.flush().await;
                    let _ = file.sync_all().await;
                    drop(file);
                    return Err(StreamAttemptOutcome::Paused);
                }
                chunk = stream.next() => chunk,
            };

            match next_chunk {
                Some(Ok(bytes)) => {
                    if !checked_initial_bytes && !bytes.is_empty() {
                        checked_initial_bytes = true;
                        if start_bytes == 0
                            && !is_attachment_resp
                            && !html_expected
                            && looks_like_html_payload(&bytes)
                        {
                            let _ = file.flush().await;
                            drop(file);
                            return Err(StreamAttemptOutcome::Fatal(
                                "HTML web page returned instead of a direct file".to_string(),
                            ));
                        }
                    }
                    if let Err(e) = file.write_all(&bytes).await {
                        let _ = file.flush().await;
                        return Err(StreamAttemptOutcome::Fatal(format!(
                            "failed writing to disk: {e}"
                        )));
                    }
                    written_bytes = written_bytes.saturating_add(bytes.len() as u64);

                    if last_emit.map_or(true, |t| t.elapsed() >= PROGRESS_INTERVAL) {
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
                            resumed_wire_bytes: Some(written_bytes.saturating_sub(start_bytes)),
                            ..Default::default()
                        });
                        last_emit = Some(Instant::now());
                    }
                }
                Some(Err(e)) => {
                    let _ = file.flush().await;
                    let _ = file.sync_all().await;
                    drop(file);
                    return Err(StreamAttemptOutcome::Retryable(format!(
                        "stream interrupted: {e}"
                    )));
                }
                None => break,
            }
        }

        if let Err(e) = file.flush().await {
            return Err(StreamAttemptOutcome::Fatal(format!(
                "failed flushing file: {e}"
            )));
        }
        if let Err(e) = file.sync_all().await {
            return Err(StreamAttemptOutcome::Fatal(format!(
                "failed syncing file: {e}"
            )));
        }
        drop(file);

        // Verify HTTP Content-Length / Content-Range total at EOF to catch silent network truncation.
        if let Some(expected_http) = expected_http_total {
            if written_bytes != expected_http {
                return Err(StreamAttemptOutcome::Retryable(format!(
                    "downloaded stream truncated: expected {expected_http} bytes from HTTP, got {written_bytes}"
                )));
            }
        }

        let actual_size = tokio::fs::metadata(part_path)
            .await
            .map(|m| m.len())
            .map_err(|e| StreamAttemptOutcome::Fatal(format!("failed to stat partial file: {e}")))?;

        if let Some(expected) = expected_size {
            if actual_size != expected {
                if expected_http_total.is_none() && actual_size < expected {
                    return Err(StreamAttemptOutcome::Retryable(format!(
                        "downloaded stream ended early: expected {expected} bytes, got {actual_size}"
                    )));
                }
                remove_partial_and_sidecar(part_path, sidecar_path).await;
                return Err(StreamAttemptOutcome::Fatal(format!(
                    "downloaded size mismatch: expected {expected} bytes, got {actual_size}"
                )));
            }
        } else if actual_size == 0 && !explicitly_reported_zero_length {
            remove_partial_and_sidecar(part_path, sidecar_path).await;
            return Err(StreamAttemptOutcome::Fatal(
                "downloaded file verification failed: file is empty without explicit Content-Length: 0"
                    .to_string(),
            ));
        }

        if expected_sha256.is_some() || expected_md5.is_some() {
            match verify_file_checksums(part_path, expected_sha256, expected_md5).await {
                Ok(ChecksumOutcome::Matched) => {}
                Ok(ChecksumOutcome::Sha256Mismatch) => {
                    remove_partial_and_sidecar(part_path, sidecar_path).await;
                    return Err(StreamAttemptOutcome::Fatal(checksum_mismatch_msg(
                        dest, "SHA-256",
                    )));
                }
                Ok(ChecksumOutcome::Md5Mismatch) => {
                    remove_partial_and_sidecar(part_path, sidecar_path).await;
                    return Err(StreamAttemptOutcome::Fatal(checksum_mismatch_msg(
                        dest, "MD5",
                    )));
                }
                Err(e) => {
                    remove_partial_and_sidecar(part_path, sidecar_path).await;
                    return Err(StreamAttemptOutcome::Fatal(format!(
                        "downloaded file verification failed: {e}"
                    )));
                }
            }
        }

        let resumed_wire = written_bytes.saturating_sub(start_bytes);
        finalize_partial_file(part_path, sidecar_path, dest, allow_overwrite)
            .await
            .map_err(StreamAttemptOutcome::Fatal)?;

        on_progress(DownloadEngineProgress {
            bytes_downloaded: actual_size as i64,
            total_bytes: expected_size.or(Some(actual_size)).map(|t| t as i64),
            eta: Some(0.0),
            delivered_destination: (!is_folder_item).then(|| dest.to_path_buf()),
            delivered_is_directory: (!is_folder_item).then_some(false),
            resumed_wire_bytes: Some(resumed_wire),
            ..Default::default()
        });
        Ok(())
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
        self.download_file_verified(
            FileDownloadSource::Direct {
                url,
                identity_key: url.as_str(),
            },
            dest,
            expected_size,
            None,
            None,
            allow_overwrite,
            false,
            control,
            on_progress,
        )
        .await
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
        if control.is_paused() || control.is_terminating() {
            return DownloadExecutionOutcome::Paused;
        }

        // Case 1: Yandex Disk public folder
        if job.persisted.is_directory {
            let raw_pk = job
                .persisted
                .public_key
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .unwrap_or(job.persisted.source_path.as_str());
            if raw_pk.trim().is_empty() {
                return DownloadExecutionOutcome::Failed(
                    "missing public folder link for directory download".to_string(),
                );
            }
            let public_key =
                normalize_yandex_public_key_str(raw_pk).unwrap_or_else(|| raw_pk.to_string());
            return self
                .execute_yandex_folder(job, &public_key, &control, &on_progress)
                .await;
        }

        // Case 2: Single file (Yandex public file, CloudPublic fallback, or Direct HTTP URL)
        let dest = PathBuf::from(&job.persisted.local_path);
        let mut expected_size = job
            .persisted
            .expected_size
            .and_then(|s| u64::try_from(s).ok());
        let mut expected_sha256 = normalized_hex(job.persisted.metadata.get("sha256").map(String::as_str));
        let mut expected_md5 = normalized_hex(job.persisted.metadata.get("md5").map(String::as_str));

        let transient_url = match &job.transient_source_url {
            Some(transient) => {
                match validate_url_with_policy(transient.as_str(), self.allow_private_for_tests) {
                    Ok(u) => Some(u),
                    Err(e) => return DownloadExecutionOutcome::Failed(e.to_string()),
                }
            }
            None => None,
        };

        if let Some((public_key, api_path)) = resolve_yandex_single_source(job) {
            let api = self.yandex_api();

            // Populate checksum/size metadata from Yandex Public API if not already supplied on the job.
            if expected_sha256.is_none() && expected_md5.is_none() {
                let meta_res = tokio::select! {
                    res = api.fetch_resource_meta(&public_key, &api_path) => Some(res),
                    _ = control.cancelled() => return DownloadExecutionOutcome::Cancelled,
                    _ = control.paused() => return DownloadExecutionOutcome::Paused,
                    _ = control.terminated() => return DownloadExecutionOutcome::Paused,
                };
                if let Some(Ok(meta)) = meta_res {
                    if !meta.is_directory {
                        if expected_sha256.is_none() {
                            expected_sha256 = meta.sha256;
                        }
                        if expected_md5.is_none() {
                            expected_md5 = meta.md5;
                        }
                        if expected_size.is_none() {
                            expected_size = meta.size_bytes;
                        }
                    }
                }
            }

            let initial_url = transient_url.filter(|u| {
                normalize_yandex_public_url(u).is_none()
                    && u.as_str() != job.persisted.source_path.trim()
            });

            return self
                .download_file_verified(
                    FileDownloadSource::Yandex {
                        api: &api,
                        public_key: &public_key,
                        api_path: &api_path,
                        initial_url,
                    },
                    &dest,
                    expected_size,
                    expected_sha256.as_deref(),
                    expected_md5.as_deref(),
                    job.persisted.allow_overwrite,
                    false,
                    &control,
                    &on_progress,
                )
                .await;
        }

        let target_url = match transient_url {
            Some(u) => u,
            None => match validate_url_with_policy(
                &job.persisted.source_path,
                self.allow_private_for_tests,
            ) {
                Ok(u) => u,
                Err(e) => return DownloadExecutionOutcome::Failed(e.to_string()),
            },
        };

        let identity_key = if !job.persisted.source_path.trim().is_empty() {
            job.persisted.source_path.as_str()
        } else {
            target_url.as_str()
        };

        let staging_override = job
            .persisted
            .metadata
            .get("linkReplacementStagingPath")
            .map(PathBuf::from);
        let strict_206_resume = job
            .persisted
            .metadata
            .get("linkReplacementStrict206")
            .is_some_and(|v| v == "true");
        let pinned_validator = job
            .persisted
            .metadata
            .get("linkReplacementPinnedValidator")
            .map(String::as_str);

        self.download_file_verified_with_options(
            FileDownloadSource::Direct {
                url: &target_url,
                identity_key,
            },
            &dest,
            expected_size,
            expected_sha256.as_deref(),
            expected_md5.as_deref(),
            job.persisted.allow_overwrite,
            false,
            staging_override.as_deref(),
            strict_206_resume,
            pinned_validator,
            &control,
            &on_progress,
        )
        .await
    }

    async fn cancel_queued(&self, job: &DownloadJob) {
        let dest = PathBuf::from(&job.persisted.local_path);
        let part = part_file_path(&dest);
        let sidecar = sidecar_file_path(&part);
        remove_partial_and_sidecar(&part, &sidecar).await;
    }

    fn cleanup_removed_job(&self, job: &DownloadJob) {
        if matches!(job.persisted.status, DownloadStatus::Completed) || job.persisted.is_directory {
            return;
        }
        let dest = PathBuf::from(&job.persisted.local_path);
        let part = part_file_path(&dest);
        let sidecar = sidecar_file_path(&part);
        let _ = std::fs::remove_file(part);
        let _ = std::fs::remove_file(sidecar);
    }
}

enum FileDownloadSource<'a> {
    Yandex {
        api: &'a YandexPublicApiClient,
        public_key: &'a str,
        api_path: &'a str,
        initial_url: Option<Url>,
    },
    Direct {
        url: &'a Url,
        identity_key: &'a str,
    },
}

enum PartialPrepResult {
    Ready(PublicPartialSidecar),
    AlreadyCompleted,
    Failed(String),
}

enum StreamAttemptOutcome {
    Cancelled,
    Paused,
    ExpiredLink(String),
    Retryable(String),
    Fatal(String),
}

enum ControlWait {
    Continue,
    Cancelled,
    Paused,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
struct PublicPartialSidecar {
    identity: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    etag: Option<String>,
    #[serde(default, alias = "last_modified", skip_serializing_if = "Option::is_none")]
    last_modified: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    expected_size: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    origin_host: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    sha256: Option<String>,
}

impl PublicPartialSidecar {
    fn if_range_validator(&self) -> Option<&str> {
        if let Some(etag) = self.etag.as_deref() {
            if !etag.is_empty() && !etag.starts_with("W/") && !etag.starts_with("w/") {
                return Some(etag);
            }
        }
        if let Some(lm) = self.last_modified.as_deref() {
            if !lm.is_empty() {
                return Some(lm);
            }
        }
        None
    }

    fn update_validators(
        &mut self,
        etag: Option<String>,
        last_modified: Option<String>,
        is_full_reset: bool,
    ) {
        if is_full_reset {
            self.etag = etag;
            self.last_modified = last_modified;
        } else {
            if etag.is_some() {
                self.etag = etag;
            }
            if last_modified.is_some() {
                self.last_modified = last_modified;
            }
        }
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
    sha256: Option<String>,
    md5: Option<String>,
}

enum FolderPlanError {
    Cancelled,
    Paused,
    Error(HttpError),
}

fn resolve_yandex_single_source(job: &DownloadJob) -> Option<(String, String)> {
    let raw_pk = job
        .persisted
        .public_key
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty());

    let extract_api_path = || {
        let src = job.persisted.source_path.trim();
        if src.starts_with('/') || (!src.is_empty() && !src.contains("://") && Url::parse(src).is_err()) {
            normalize_api_path(src)
        } else {
            "/".to_string()
        }
    };

    if let Some(pk) = raw_pk {
        if let Some(norm) = normalize_yandex_public_key_str(pk) {
            return Some((norm, extract_api_path()));
        }

        // Only treat non-URL / custom public_key strings as Yandex if not another cloud URL.
        let looks_like_other_url = Url::parse(pk).is_ok();
        if !looks_like_other_url
            && (job.persisted.provider_id == "yandex-disk"
                || job.persisted.source_path.trim().starts_with('/'))
        {
            return Some((pk.to_string(), extract_api_path()));
        }
        return None;
    }

    normalize_yandex_public_key_str(&job.persisted.source_path)
        .map(|norm| (norm, "/".to_string()))
}

fn resolve_non_overwriting_destination(dest: &Path, allow_overwrite: bool) -> PathBuf {
    if allow_overwrite || !dest.exists() {
        return dest.to_path_buf();
    }
    let parent = dest.parent().unwrap_or_else(|| Path::new(""));
    let stem = dest
        .file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or("download");
    let ext = dest.extension().and_then(|s| s.to_str());
    for idx in 1..=999 {
        let name = match ext {
            Some(e) if !e.is_empty() => format!("{stem} ({idx}).{e}"),
            _ => format!("{stem} ({idx})"),
        };
        let candidate = parent.join(name);
        if !candidate.exists() {
            return candidate;
        }
    }
    dest.to_path_buf()
}

fn emit_completed_progress(
    bytes: u64,
    total: Option<u64>,
    dest: &Path,
    is_folder_item: bool,
    on_progress: &ProgressSink,
) {
    on_progress(DownloadEngineProgress {
        bytes_downloaded: bytes as i64,
        total_bytes: total.or(Some(bytes)).map(|t| t as i64),
        eta: Some(0.0),
        delivered_destination: (!is_folder_item).then(|| dest.to_path_buf()),
        delivered_is_directory: (!is_folder_item).then_some(false),
        ..Default::default()
    });
}

async fn wait_backoff_or_control(attempt: usize, control: &JobControl) -> ControlWait {
    let shift = u32::try_from(attempt).unwrap_or(10).min(10);
    let millis = 500u64.saturating_mul(1u64 << shift).min(4_000);
    tokio::select! {
        _ = tokio::time::sleep(Duration::from_millis(millis)) => ControlWait::Continue,
        _ = control.cancelled() => ControlWait::Cancelled,
        _ = control.paused() => ControlWait::Paused,
        _ = control.terminated() => ControlWait::Paused,
    }
}

fn is_retryable_http_err(err: &HttpError) -> bool {
    matches!(
        err,
        HttpError::RateLimited | HttpError::ServerError(_, _) | HttpError::Network(_)
    )
}

fn header_trimmed(val: Option<&reqwest::header::HeaderValue>) -> Option<String> {
    val.and_then(|v| v.to_str().ok())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string)
}

fn normalized_hex(value: Option<&str>) -> Option<String> {
    value
        .map(|s| s.trim().to_ascii_lowercase())
        .filter(|s| !s.is_empty())
}

fn hex_lower(bytes: &[u8]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(bytes.len() * 2);
    for &b in bytes {
        out.push(HEX[(b >> 4) as usize] as char);
        out.push(HEX[(b & 0x0F) as usize] as char);
    }
    out
}

enum ChecksumOutcome {
    Matched,
    Sha256Mismatch,
    Md5Mismatch,
}

fn checksum_mismatch_msg(dest: &Path, algorithm: &str) -> String {
    let name = dest
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("file");
    format!("{algorithm} checksum mismatch for file '{name}'")
}

/// Pure-Rust streaming RFC 1321 MD5 hasher (no external crate dependency).
struct Md5Hasher {
    state: [u32; 4],
    buffer: [u8; 64],
    buffer_len: usize,
    total_bytes: u64,
}

impl Md5Hasher {
    const K: [u32; 64] = [
        0xd76a_a478, 0xe8c7_b756, 0x2420_70db, 0xc1bd_ceee,
        0xf57c_0faf, 0x4787_c62a, 0xa830_4613, 0xfd46_9501,
        0x6980_98d8, 0x8b44_f7af, 0xffff_5bb1, 0x895c_d7be,
        0x6b90_1122, 0xfd98_7193, 0xa679_438e, 0x49b4_0821,
        0xf61e_2562, 0xc040_b340, 0x265e_5a51, 0xe9b6_c7aa,
        0xd62f_105d, 0x0244_1453, 0xd8a1_e681, 0xe7d3_fbc8,
        0x21e1_cde6, 0xc337_07d6, 0xf4d5_0d87, 0x455a_14ed,
        0xa9e3_e905, 0xfcef_a3f8, 0x676f_02d9, 0x8d2a_4c8a,
        0xfffa_3942, 0x8771_f681, 0x6d9d_6122, 0xfde5_380c,
        0xa4be_ea44, 0x4bde_cfa9, 0xf6bb_4b60, 0xbebf_bc70,
        0x289b_7ec6, 0xeaa1_27fa, 0xd4ef_3085, 0x0488_1d05,
        0xd9d4_d039, 0xe6db_99e5, 0x1fa2_7cf8, 0xc4ac_5665,
        0xf429_2244, 0x432a_ff97, 0xab94_23a7, 0xfc93_a039,
        0x655b_59c3, 0x8f0c_cc92, 0xffef_f47d, 0x8584_5dd1,
        0x6fa8_7e4f, 0xfe2c_e6e0, 0xa301_4314, 0x4e08_11a1,
        0xf753_7e82, 0xbd3a_f235, 0x2ad7_d2bb, 0xeb86_d391,
    ];

    const S: [u32; 64] = [
        7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22,
        5,  9, 14, 20, 5,  9, 14, 20, 5,  9, 14, 20, 5,  9, 14, 20,
        4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23,
        6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21,
    ];

    fn new() -> Self {
        Self {
            state: [0x6745_2301, 0xefcd_ab89, 0x98ba_dcfe, 0x1032_5476],
            buffer: [0u8; 64],
            buffer_len: 0,
            total_bytes: 0,
        }
    }

    fn update(&mut self, mut input: &[u8]) {
        self.total_bytes = self.total_bytes.wrapping_add(input.len() as u64);

        if self.buffer_len > 0 {
            let take = (64 - self.buffer_len).min(input.len());
            self.buffer[self.buffer_len..self.buffer_len + take].copy_from_slice(&input[..take]);
            self.buffer_len += take;
            input = &input[take..];
            if self.buffer_len == 64 {
                let block = self.buffer;
                self.compress(&block);
                self.buffer_len = 0;
            }
        }

        while input.len() >= 64 {
            let block: [u8; 64] = input[..64].try_into().unwrap();
            self.compress(&block);
            input = &input[64..];
        }

        if !input.is_empty() {
            self.buffer[..input.len()].copy_from_slice(input);
            self.buffer_len = input.len();
        }
    }

    fn finalize(mut self) -> [u8; 16] {
        let bit_len = self.total_bytes.wrapping_mul(8);
        self.update(&[0x80]);
        let pad_zeros = if self.buffer_len <= 56 {
            56 - self.buffer_len
        } else {
            120 - self.buffer_len
        };
        let zeros = [0u8; 64];
        if pad_zeros > 0 {
            self.update(&zeros[..pad_zeros]);
        }
        self.update(&bit_len.to_le_bytes());

        let mut out = [0u8; 16];
        out[0..4].copy_from_slice(&self.state[0].to_le_bytes());
        out[4..8].copy_from_slice(&self.state[1].to_le_bytes());
        out[8..12].copy_from_slice(&self.state[2].to_le_bytes());
        out[12..16].copy_from_slice(&self.state[3].to_le_bytes());
        out
    }

    fn compress(&mut self, block: &[u8; 64]) {
        let mut m = [0u32; 16];
        for (i, chunk) in block.chunks_exact(4).enumerate() {
            m[i] = u32::from_le_bytes([chunk[0], chunk[1], chunk[2], chunk[3]]);
        }

        let [mut a, mut b, mut c, mut d] = self.state;
        for i in 0..64 {
            let (f, g) = match i {
                0..=15 => ((b & c) | ((!b) & d), i),
                16..=31 => ((d & b) | ((!d) & c), (5 * i + 1) % 16),
                32..=47 => (b ^ c ^ d, (3 * i + 5) % 16),
                _ => (c ^ (b | (!d)), (7 * i) % 16),
            };
            let tmp = f
                .wrapping_add(a)
                .wrapping_add(Self::K[i])
                .wrapping_add(m[g]);
            a = d;
            d = c;
            c = b;
            b = b.wrapping_add(tmp.rotate_left(Self::S[i]));
        }

        self.state[0] = self.state[0].wrapping_add(a);
        self.state[1] = self.state[1].wrapping_add(b);
        self.state[2] = self.state[2].wrapping_add(c);
        self.state[3] = self.state[3].wrapping_add(d);
    }
}

async fn verify_file_checksums(
    path: &Path,
    expected_sha256: Option<&str>,
    expected_md5: Option<&str>,
) -> io::Result<ChecksumOutcome> {
    let target_sha256 = normalized_hex(expected_sha256);
    let target_md5 = normalized_hex(expected_md5);
    if target_sha256.is_none() && target_md5.is_none() {
        return Ok(ChecksumOutcome::Matched);
    }

    let mut file = tokio::fs::File::open(path).await?;
    let mut sha256_hasher = target_sha256.is_some().then(Sha256::new);
    let mut md5_hasher = target_md5.is_some().then(Md5Hasher::new);
    let mut buf = vec![0u8; 256 * 1024];

    loop {
        let n = file.read(&mut buf).await?;
        if n == 0 {
            break;
        }
        let chunk = &buf[..n];
        if let Some(ref mut h) = sha256_hasher {
            h.update(chunk);
        }
        if let Some(ref mut h) = md5_hasher {
            h.update(chunk);
        }
    }

    if let (Some(expected), Some(h)) = (target_sha256, sha256_hasher) {
        if hex_lower(&h.finalize()) != expected {
            return Ok(ChecksumOutcome::Sha256Mismatch);
        }
    }
    if let (Some(expected), Some(h)) = (target_md5, md5_hasher) {
        if hex_lower(&h.finalize()) != expected {
            return Ok(ChecksumOutcome::Md5Mismatch);
        }
    }

    Ok(ChecksumOutcome::Matched)
}

async fn open_partial_append(part_path: &Path) -> io::Result<tokio::fs::File> {
    let mut opts = OpenOptions::new();
    opts.create(true).append(true);
    #[cfg(unix)]
    opts.mode(0o600);
    opts.open(part_path).await
}

async fn open_partial_truncate(part_path: &Path) -> io::Result<tokio::fs::File> {
    let mut opts = OpenOptions::new();
    opts.create(true).write(true).truncate(true);
    #[cfg(unix)]
    opts.mode(0o600);
    opts.open(part_path).await
}

async fn read_sidecar(sidecar_path: &Path) -> Option<PublicPartialSidecar> {
    let bytes = tokio::fs::read(sidecar_path).await.ok()?;
    serde_json::from_slice(&bytes).ok()
}

fn write_sidecar(sidecar: &PublicPartialSidecar, sidecar_path: &Path) -> io::Result<()> {
    let parent = sidecar_path
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or_else(|| Path::new("."));
    std::fs::create_dir_all(parent)?;
    let bytes = serde_json::to_vec(sidecar)
        .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e.to_string()))?;
    let temp = parent.join(format!(".downdone-part-sidecar-{}.tmp", Uuid::new_v4()));

    let res = (|| -> io::Result<()> {
        let mut opts = std::fs::OpenOptions::new();
        opts.write(true).create_new(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            opts.mode(0o600);
        }
        let mut file = opts.open(&temp)?;
        file.write_all(&bytes)?;
        file.flush()?;
        file.sync_all()?;
        drop(file);
        replace_file(&temp, sidecar_path)?;
        Ok(())
    })();

    if res.is_err() {
        let _ = std::fs::remove_file(&temp);
    }
    res
}

async fn remove_partial_and_sidecar(part_path: &Path, sidecar_path: &Path) {
    let _ = tokio::fs::remove_file(part_path).await;
    let _ = tokio::fs::remove_file(sidecar_path).await;
}

async fn finalize_partial_file(
    part_path: &Path,
    sidecar_path: &Path,
    dest: &Path,
    allow_overwrite: bool,
) -> Result<(), String> {
    if !allow_overwrite && tokio::fs::try_exists(dest).await.unwrap_or(false) {
        return Err("destination file already exists and overwrite is disabled".to_string());
    }
    replace_file(part_path, dest)
        .map_err(|e| format!("failed to finalize downloaded file: {e}"))?;
    let _ = tokio::fs::remove_file(sidecar_path).await;
    Ok(())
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
    let parent = dest.parent().unwrap_or_else(|| Path::new(""));
    match dest.file_name() {
        Some(name) => {
            let mut os = OsString::from(".");
            os.push(name);
            os.push(".downdone-part");
            parent.join(os)
        }
        None => {
            let mut os = OsString::from(dest.as_os_str());
            os.push(".downdone-part");
            PathBuf::from(os)
        }
    }
}

pub(crate) fn sidecar_file_path(partial_path: &Path) -> PathBuf {
    let mut os = OsString::from(partial_path.as_os_str());
    os.push(".json");
    PathBuf::from(os)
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

#[cfg(test)]
mod tests {
    use super::*;
    use crate::models::download_job::PersistedDownloadJob;
    use tempfile::tempdir;
    use tokio::net::TcpListener;

    #[tokio::test]
    async fn control_terminate_preserves_partial_and_sidecar_and_returns_paused() {
        let payload: Vec<u8> = (0..16_384u32).map(|i| (i % 251) as u8).collect();
        let server = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = server.local_addr().unwrap();

        tokio::spawn(async move {
            if let Ok((mut s, _)) = server.accept().await {
                let mut req_buf = [0u8; 2048];
                let _ = s.read(&mut req_buf).await;
                let hdr = format!(
                    "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nETag: \"v1\"\r\nAccept-Ranges: bytes\r\nConnection: close\r\n\r\n",
                    payload.len()
                );
                let _ = s.write_all(hdr.as_bytes()).await;
                let _ = s.write_all(&payload[..2048]).await;
                let _ = s.flush().await;
                tokio::time::sleep(Duration::from_secs(5)).await;
            }
        });

        let tmp = tempdir().unwrap();
        let dest = tmp.path().join("term-file.bin");
        let persisted: PersistedDownloadJob = serde_json::from_value(serde_json::json!({
            "id": Uuid::new_v4(),
            "providerID": "http",
            "engineID": "publicHTTP",
            "sourcePath": format!("http://{addr}/term-file.bin"),
            "name": "term-file.bin",
            "localPath": dest.to_string_lossy(),
            "allowOverwrite": false,
            "status": "queued"
        }))
        .unwrap();
        let job = DownloadJob::from(persisted);
        let control = JobControl::default();
        let control_clone = control.clone();

        let sink: ProgressSink = Arc::new(move |p| {
            if p.bytes_downloaded > 0 {
                control_clone.terminate();
            }
        });

        let engine = PublicHttpDownloadEngine::new().with_allow_private_for_tests(true);
        let outcome = engine.execute(&job, control, sink).await;
        assert_eq!(outcome, DownloadExecutionOutcome::Paused);

        let part = PublicHttpDownloadEngine::partial_file_path(&dest);
        let sidecar = PublicHttpDownloadEngine::partial_sidecar_path(&part);
        assert!(part.is_file(), "partial file must survive termination");
        assert!(sidecar.is_file(), "sidecar must survive termination");
        assert!(!dest.exists(), "incomplete file must not be published");
    }

    #[test]
    fn md5_hasher_matches_rfc1321_and_streaming_boundaries() {
        let cases: &[(&[u8], &str)] = &[
            (b"", "d41d8cd98f00b204e9800998ecf8427e"),
            (b"a", "0cc175b9c0f1b6a831c399e269772661"),
            (b"abc", "900150983cd24fb0d6963f7d28e17f72"),
            (b"message digest", "f96b697d7cb7938d525a2f31aaf161d0"),
            (
                b"abcdefghijklmnopqrstuvwxyz",
                "c3fcd3d76192e4007dfb496cca67e13b",
            ),
            (
                b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789",
                "d174ab98d277d9f5a5611c2c9f419d9f",
            ),
        ];
        for &(input, expected) in cases {
            let mut h = Md5Hasher::new();
            h.update(input);
            assert_eq!(hex_lower(&h.finalize()), expected);
        }

        // Verify streaming across block padding boundaries (55, 56, 57, 63, 64, 200 bytes)
        let boundary_cases: &[(usize, &str)] = &[
            (55, "6912ee65fff2d9f9ce2508cddf8bcda0"),
            (56, "51fdd1acda72405dfdfa03fcb85896d7"),
            (57, "5320ef4c17ef34a0cf2db763338d25eb"),
            (63, "48a6295221902e8e0938f773a7185e72"),
            (64, "b2d3f56bc197fd985d5965079b5e7148"),
            (200, "fb7001d34b8e82c9b579be5005d5b0a5"),
        ];
        for &(len, expected) in boundary_cases {
            let data: Vec<u8> = (0..len).map(|i| (i % 251) as u8).collect();
            let mut h = Md5Hasher::new();
            for chunk in data.chunks(13) {
                h.update(chunk);
            }
            assert_eq!(hex_lower(&h.finalize()), expected, "len={len}");
        }
    }
}
