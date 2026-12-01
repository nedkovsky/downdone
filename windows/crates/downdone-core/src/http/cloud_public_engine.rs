use crate::downloads::engine::{
    DownloadEngine, DownloadEngineProgress, DownloadExecutionOutcome, JobControl, ProgressSink,
};
use crate::http::aria2_engine::{Aria2DownloadEngine, Aria2PathResolver};
use crate::http::public_http_engine::PublicHttpDownloadEngine;
use crate::http::resolvers::{HttpResolverClient, ResolvedLinkKind};
use crate::models::download_job::{DownloadEngineKind, DownloadJob};
use async_trait::async_trait;
use url::Url;

/// Download engine for public cloud share links (Yandex Disk, Google Drive, Dropbox, OneDrive).
///
/// On every start or retry, re-resolves `job.persisted.source_path` fresh so short-lived
/// tokenized download URLs are never persisted to job state or history.
pub struct CloudPublicDownloadEngine {
    resolver_client: HttpResolverClient,
    aria2: Aria2DownloadEngine,
    public_http: PublicHttpDownloadEngine,
}

impl CloudPublicDownloadEngine {
    pub fn new(aria2_resolver: Aria2PathResolver) -> Self {
        let public_http = PublicHttpDownloadEngine::new();
        let aria2 = Aria2DownloadEngine::new(aria2_resolver)
            .with_fallback_engine(public_http.clone());
        Self {
            resolver_client: HttpResolverClient::new(),
            aria2,
            public_http,
        }
    }

    pub fn with_components(
        resolver_client: HttpResolverClient,
        aria2: Aria2DownloadEngine,
        public_http: PublicHttpDownloadEngine,
    ) -> Self {
        Self {
            resolver_client,
            aria2,
            public_http,
        }
    }
}

#[async_trait]
impl DownloadEngine for CloudPublicDownloadEngine {
    fn kind(&self) -> DownloadEngineKind {
        DownloadEngineKind::CloudPublic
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

        let source_url = job.persisted.source_path.trim();
        if source_url.is_empty() {
            return DownloadExecutionOutcome::Failed(
                "public cloud job is missing source URL".to_string(),
            );
        }

        on_progress(DownloadEngineProgress {
            stage: Some("Resolving public link...".to_string()),
            indeterminate: true,
            ..Default::default()
        });

        // Always re-resolve fresh from source_path; never persist temporary tokenized URLs.
        let resolved = tokio::select! {
            res = self.resolver_client.resolve_link(source_url) => match res {
                Ok(link) => link,
                Err(e) => return DownloadExecutionOutcome::Failed(e.to_string()),
            },
            _ = control.cancelled() => return DownloadExecutionOutcome::Cancelled,
            _ = control.paused() => return DownloadExecutionOutcome::Paused,
        };

        if control.is_cancelled() {
            return DownloadExecutionOutcome::Cancelled;
        }
        if control.is_paused() {
            return DownloadExecutionOutcome::Paused;
        }

        match resolved.kind {
            ResolvedLinkKind::YandexPublicFolder => {
                let mut folder_job = job.clone();
                folder_job.persisted.is_directory = true;
                folder_job.persisted.public_key = Some(resolved.original_url);
                folder_job.transient_source_url = None;
                self.public_http
                    .execute(&folder_job, control, on_progress)
                    .await
            }
            ResolvedLinkKind::HtmlPage { .. } => DownloadExecutionOutcome::Failed(
                resolved.warning.unwrap_or_else(|| {
                    "The link points to a web page that requires manual action in a browser."
                        .to_string()
                }),
            ),
            ResolvedLinkKind::YandexPublicFile
            | ResolvedLinkKind::GoogleDrivePublic
            | ResolvedLinkKind::DropboxPublic
            | ResolvedLinkKind::OneDrivePublic
            | ResolvedLinkKind::DirectHttp => {
                let Some(direct_str) = resolved.direct_url else {
                    return DownloadExecutionOutcome::Failed(
                        "provider did not return a direct download URL".to_string(),
                    );
                };
                let direct_url = match Url::parse(&direct_str) {
                    Ok(u) => u,
                    Err(e) => {
                        return DownloadExecutionOutcome::Failed(format!(
                            "provider returned invalid download URL: {e}"
                        ))
                    }
                };

                // Transient URL exists only on this in-memory execution clone.
                let mut exec_job = job.clone();
                exec_job.transient_source_url = Some(direct_url);
                exec_job.persisted.is_directory = false;
                if exec_job.persisted.expected_size.is_none() {
                    exec_job.persisted.expected_size =
                        resolved.size_bytes.and_then(|s| i64::try_from(s).ok());
                }

                // Aria2DownloadEngine uses aria2c when available and falls back to PublicHttpDownloadEngine.
                self.aria2.execute(&exec_job, control, on_progress).await
            }
        }
    }

    async fn cancel_queued(&self, job: &DownloadJob) {
        self.aria2.cancel_queued(job).await;
        self.public_http.cancel_queued(job).await;
    }
}
