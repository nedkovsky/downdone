use super::{
    PreviewError, PreviewFormat, PreviewMediaKind, RemoteFileMetadata, RemoteFileTarget,
    RemoteReadResult, MAX_PREVIEW_DIMENSION, MAX_PROVIDER_THUMBNAIL_BYTES,
};
use crate::{
    cloud::{
        coordinator::CloudCredentialCoordinator,
        icloud,
        providers::{CloudAccountCredentials, CloudProviderKind},
        runtime_session::RcloneRuntimeSession,
    },
    downloads::volume::canonical_destination,
    http::policy::{validate_public_url, HttpError},
    platform::{ProcessRunning, SecretStore},
    rclone::{RcloneConfigMode, RcloneError, RcloneService},
    stores::AccountStore,
};
use async_trait::async_trait;
use chrono::{DateTime, Utc};
use futures_util::StreamExt;
use std::{
    fs::{self, File},
    io::{Read, Seek, SeekFrom},
    path::{Path, PathBuf},
    sync::Arc,
    time::SystemTime,
};
use url::Url;

#[async_trait]
pub trait CloudPreviewContextProvider: Send + Sync {
    async fn resolve_rclone_mode(&self, account_id: &str) -> Result<CloudExecutionContext, PreviewError>;
    async fn resolve_oauth_token(&self, account_id: &str) -> Option<(String, String)>;
}

pub struct CloudExecutionContext {
    pub rclone_path: PathBuf,
    pub runner: Arc<dyn ProcessRunning>,
    pub session: Arc<RcloneRuntimeSession>,
    pub coordinator: Option<Arc<CloudCredentialCoordinator>>,
    pub mode: RcloneConfigMode,
}

pub struct DefaultCloudPreviewContext {
    pub rclone_path: PathBuf,
    pub runner: Arc<dyn ProcessRunning>,
    pub session: Arc<RcloneRuntimeSession>,
    pub coordinator: Arc<CloudCredentialCoordinator>,
    pub accounts: AccountStore,
    pub secrets: Arc<dyn SecretStore>,
}

#[async_trait]
impl CloudPreviewContextProvider for DefaultCloudPreviewContext {
    async fn resolve_rclone_mode(
        &self,
        account_id: &str,
    ) -> Result<CloudExecutionContext, PreviewError> {
        let records = self
            .accounts
            .load()
            .map_err(|e| PreviewError::OfflineOrUnavailable(e.to_string()))?;
        if let Some(record) = records
            .into_iter()
            .find(|r| r.id.to_string() == account_id)
        {
            let secret = self
                .secrets
                .read_token(record.id)
                .map_err(|e| PreviewError::AuthorizationRequired(e.to_string()))?
                .ok_or_else(|| PreviewError::AuthorizationRequired("missing credentials".into()))?;
            let credentials: CloudAccountCredentials = serde_json::from_str(&secret)
                .map_err(|_| PreviewError::AuthorizationRequired("invalid credentials".into()))?;
            let backend_type = backend_type_for_provider(&record.provider_id).ok_or_else(|| {
                PreviewError::OfflineOrUnavailable("unsupported provider".into())
            })?;
            return Ok(CloudExecutionContext {
                rclone_path: self.rclone_path.clone(),
                runner: Arc::clone(&self.runner),
                session: Arc::clone(&self.session),
                coordinator: Some(Arc::clone(&self.coordinator)),
                mode: RcloneConfigMode::ManagedCloud {
                    remote_name: record.remote_name,
                    backend_type: backend_type.into(),
                    app_account_id: record.id,
                    initial_credentials: credentials,
                },
            });
        }

        // Fallback to standard rclone config remote when account_id matches system remote
        Ok(CloudExecutionContext {
            rclone_path: self.rclone_path.clone(),
            runner: Arc::clone(&self.runner),
            session: Arc::clone(&self.session),
            coordinator: Some(Arc::clone(&self.coordinator)),
            mode: RcloneConfigMode::Standard,
        })
    }

    async fn resolve_oauth_token(&self, account_id: &str) -> Option<(String, String)> {
        let records = self.accounts.load().ok()?;
        let record = records
            .into_iter()
            .find(|r| r.id.to_string() == account_id)?;
        let secret = self.secrets.read_token(record.id).ok()??;
        let credentials: CloudAccountCredentials = serde_json::from_str(&secret).ok()?;
        let lease = self
            .coordinator
            .begin_operation(record.id, credentials, None)
            .await
            .ok()?;
        let token_json: serde_json::Value = serde_json::from_str(&lease.credentials.token).ok()?;
        let access_token = token_json
            .get("access_token")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())?
            .to_string();
        Some((access_token, record.provider_id))
    }
}

fn backend_type_for_provider(provider_id: &str) -> Option<&'static str> {
    match provider_id {
        "google-drive" => Some(CloudProviderKind::GoogleDrive.profile().backend_type),
        "dropbox" => Some(CloudProviderKind::Dropbox.profile().backend_type),
        "onedrive" => Some(CloudProviderKind::Onedrive.profile().backend_type),
        "yandex-disk" => Some("yandex"),
        _ => None,
    }
}

pub struct RemoteFileReader {
    cloud_context: Option<Arc<dyn CloudPreviewContextProvider>>,
    client: reqwest::Client,
}

impl RemoteFileReader {
    pub fn new(cloud_context: Option<Arc<dyn CloudPreviewContextProvider>>) -> Self {
        let client = reqwest::Client::builder()
            .redirect(reqwest::redirect::Policy::none())
            .build()
            .unwrap_or_else(|_| reqwest::Client::new());
        Self {
            cloud_context,
            client,
        }
    }

    pub async fn stat(&self, target: &RemoteFileTarget) -> Result<RemoteFileMetadata, PreviewError> {
        match target {
            RemoteFileTarget::Local {
                path,
                known_size,
                known_modified,
                ..
            } => stat_local_or_icloud(path, false, *known_size, *known_modified),
            RemoteFileTarget::ICloud {
                root_dir,
                relative_path,
                known_size,
                known_modified,
                ..
            } => {
                let root = icloud::checked_root(root_dir)
                    .map_err(|e| PreviewError::OfflineOrUnavailable(e.to_string()))?;
                let resolved = resolve_icloud_relative(&root, relative_path)?;
                stat_local_or_icloud(&resolved, true, *known_size, *known_modified)
            }
            RemoteFileTarget::Cloud {
                account_id,
                provider_id,
                remote_name,
                path,
                item_id,
                known_size,
                known_modified,
            } => {
                let ctx = self.cloud_context.as_ref().ok_or_else(|| {
                    PreviewError::OfflineOrUnavailable("cloud context unavailable".into())
                })?;
                let exec = ctx.resolve_rclone_mode(account_id).await?;
                let service = RcloneService::new(
                    &exec.rclone_path,
                    exec.runner.as_ref(),
                    &exec.session,
                    exec.coordinator.as_deref(),
                    exec.mode,
                );
                match service.stat_file(remote_name, path).await {
                    Ok(meta) => Ok(RemoteFileMetadata {
                        size: meta.size.and_then(|s| u64::try_from(s).ok()).or(*known_size),
                        supports_range: true,
                        version_id: meta.version_identifier(),
                        supports_provider_thumbnail: target.supports_provider_thumbnail(),
                        is_evicted_placeholder: false,
                        provider_file_id: meta.id.or_else(|| item_id.clone()),
                        mime_type: meta.mime_type,
                        modified: meta.modified.or(*known_modified),
                    }),
                    Err(err) if err.is_authorization_failure() => {
                        Err(PreviewError::AuthorizationRequired(err.to_string()))
                    }
                    Err(RcloneError::Cancelled) => Err(PreviewError::Cancelled),
                    Err(err) => {
                        if known_size.is_none() && known_modified.is_none() {
                            return Err(PreviewError::OfflineOrUnavailable(err.to_string()));
                        }
                        let mut parts = Vec::new();
                        if let Some(m) = known_modified {
                            parts.push(format!("m={}", m.timestamp_millis()));
                        }
                        if let Some(s) = known_size {
                            parts.push(format!("s={s}"));
                        }
                        Ok(RemoteFileMetadata {
                            size: *known_size,
                            supports_range: true,
                            version_id: if parts.is_empty() {
                                "cloud".into()
                            } else {
                                parts.join(";")
                            },
                            supports_provider_thumbnail: matches!(
                                provider_id.as_str(),
                                "yandex-disk" | "google-drive" | "dropbox" | "onedrive"
                            ),
                            is_evicted_placeholder: false,
                            provider_file_id: item_id.clone(),
                            mime_type: None,
                            modified: *known_modified,
                        })
                    }
                }
            }
            RemoteFileTarget::Http {
                url,
                headers,
                allow_loopback_for_testing,
                ..
            } => self.stat_http(url, headers, *allow_loopback_for_testing).await,
        }
    }

    pub async fn read_range(
        &self,
        target: &RemoteFileTarget,
        offset: u64,
        length: usize,
        max_bytes: usize,
        allow_evicted_placeholder: bool,
    ) -> Result<RemoteReadResult, PreviewError> {
        if length == 0 || length > max_bytes {
            return Err(PreviewError::ReadLimitExceeded(max_bytes as u64));
        }
        match target {
            RemoteFileTarget::Local {
                path,
                known_size,
                known_modified,
                ..
            } => {
                let meta = stat_local_or_icloud(path, false, *known_size, *known_modified)?;
                let data = read_local_range(path, offset, length)?;
                let len = data.len() as u64;
                Ok(RemoteReadResult {
                    data,
                    offset: (len > 0).then_some(offset),
                    bytes_transferred: len,
                    total_size: meta.size,
                    version_id: meta.version_id,
                })
            }
            RemoteFileTarget::ICloud {
                root_dir,
                relative_path,
                known_size,
                known_modified,
                ..
            } => {
                let root = icloud::checked_root(root_dir)
                    .map_err(|e| PreviewError::OfflineOrUnavailable(e.to_string()))?;
                let resolved = resolve_icloud_relative(&root, relative_path)?;
                let meta =
                    stat_local_or_icloud(&resolved, true, *known_size, *known_modified)?;
                if meta.is_evicted_placeholder && !allow_evicted_placeholder {
                    return Err(PreviewError::EvictedPlaceholder { size: meta.size });
                }
                let data = read_local_range(&resolved, offset, length)?;
                let len = data.len() as u64;
                Ok(RemoteReadResult {
                    data,
                    offset: (len > 0).then_some(offset),
                    bytes_transferred: len,
                    total_size: meta.size,
                    version_id: meta.version_id,
                })
            }
            RemoteFileTarget::Cloud {
                account_id,
                remote_name,
                path,
                ..
            } => {
                let meta = self.stat(target).await?;
                let ctx = self.cloud_context.as_ref().ok_or_else(|| {
                    PreviewError::OfflineOrUnavailable("cloud context unavailable".into())
                })?;
                let exec = ctx.resolve_rclone_mode(account_id).await?;
                let service = RcloneService::new(
                    &exec.rclone_path,
                    exec.runner.as_ref(),
                    &exec.session,
                    exec.coordinator.as_deref(),
                    exec.mode,
                );
                let data = service
                    .read_range(remote_name, path, offset, length, max_bytes)
                    .await
                    .map_err(map_rclone_error)?;
                let len = data.len() as u64;
                Ok(RemoteReadResult {
                    data,
                    offset: (len > 0).then_some(offset),
                    bytes_transferred: len,
                    total_size: meta.size,
                    version_id: meta.version_id,
                })
            }
            RemoteFileTarget::Http {
                url,
                headers,
                allow_loopback_for_testing,
                ..
            } => {
                self.read_http_range(url, headers, offset, length, max_bytes, *allow_loopback_for_testing)
                    .await
            }
        }
    }

    pub async fn read_full(
        &self,
        target: &RemoteFileTarget,
        max_bytes: u64,
        known_metadata: Option<&RemoteFileMetadata>,
        allow_evicted_placeholder: bool,
    ) -> Result<RemoteReadResult, PreviewError> {
        let meta = match known_metadata {
            Some(m) => m.clone(),
            None => self.stat(target).await?,
        };
        if let Some(size) = meta.size {
            if size > max_bytes {
                return Err(PreviewError::FileTooLarge {
                    size,
                    limit: max_bytes,
                });
            }
        }
        let max_usize = usize::try_from(max_bytes)
            .map_err(|_| PreviewError::ReadLimitExceeded(max_bytes))?;

        match target {
            RemoteFileTarget::Local { path, .. } => {
                let data = read_local_full(path, max_usize)?;
                let len = data.len() as u64;
                Ok(RemoteReadResult {
                    data,
                    offset: None,
                    bytes_transferred: len,
                    total_size: meta.size.or(Some(len)),
                    version_id: meta.version_id,
                })
            }
            RemoteFileTarget::ICloud {
                root_dir,
                relative_path,
                ..
            } => {
                let root = icloud::checked_root(root_dir)
                    .map_err(|e| PreviewError::OfflineOrUnavailable(e.to_string()))?;
                let resolved = resolve_icloud_relative(&root, relative_path)?;
                if meta.is_evicted_placeholder && !allow_evicted_placeholder {
                    return Err(PreviewError::EvictedPlaceholder { size: meta.size });
                }
                let data = read_local_full(&resolved, max_usize)?;
                let len = data.len() as u64;
                Ok(RemoteReadResult {
                    data,
                    offset: None,
                    bytes_transferred: len,
                    total_size: meta.size.or(Some(len)),
                    version_id: meta.version_id,
                })
            }
            RemoteFileTarget::Cloud {
                account_id,
                remote_name,
                path,
                ..
            } => {
                let ctx = self.cloud_context.as_ref().ok_or_else(|| {
                    PreviewError::OfflineOrUnavailable("cloud context unavailable".into())
                })?;
                let exec = ctx.resolve_rclone_mode(account_id).await?;
                let service = RcloneService::new(
                    &exec.rclone_path,
                    exec.runner.as_ref(),
                    &exec.session,
                    exec.coordinator.as_deref(),
                    exec.mode,
                );
                let data = service
                    .read_full(remote_name, path, max_usize)
                    .await
                    .map_err(map_rclone_error)?;
                let len = data.len() as u64;
                Ok(RemoteReadResult {
                    data,
                    offset: None,
                    bytes_transferred: len,
                    total_size: meta.size.or(Some(len)),
                    version_id: meta.version_id,
                })
            }
            RemoteFileTarget::Http {
                url,
                headers,
                allow_loopback_for_testing,
                ..
            } => {
                self.read_http_full(
                    url,
                    headers,
                    max_usize,
                    &meta.version_id,
                    *allow_loopback_for_testing,
                )
                .await
            }
        }
    }

    pub async fn fetch_provider_thumbnail(
        &self,
        target: &RemoteFileTarget,
        metadata: Option<&RemoteFileMetadata>,
        max_dimension: u32,
    ) -> Option<Vec<u8>> {
        let RemoteFileTarget::Cloud {
            account_id,
            provider_id,
            path,
            item_id,
            ..
        } = target
        else {
            return None;
        };
        if !target.supports_provider_thumbnail() {
            return None;
        }
        let ctx = self.cloud_context.as_ref()?;
        let (token, _) = ctx.resolve_oauth_token(account_id).await?;
        let normalized = path.trim_matches('/');
        if normalized.is_empty() {
            return None;
        }

        let dim = max_dimension.min(MAX_PREVIEW_DIMENSION);
        let bytes = match provider_id.as_str() {
            "yandex-disk" => self.fetch_yandex_thumbnail(normalized, &token, dim).await?,
            "google-drive" => {
                let file_id = metadata
                    .and_then(|m| m.provider_file_id.as_deref())
                    .or(item_id.as_deref())?;
                self.fetch_google_drive_thumbnail(file_id, &token, dim).await?
            }
            "dropbox" => self.fetch_dropbox_thumbnail(normalized, &token, dim).await?,
            "onedrive" => self.fetch_onedrive_thumbnail(normalized, &token).await?,
            _ => return None,
        };

        if bytes.is_empty() || bytes.len() > MAX_PROVIDER_THUMBNAIL_BYTES {
            return None;
        }
        let sniffed = PreviewFormat::sniff(&bytes)?;
        if sniffed.kind() != PreviewMediaKind::Image {
            return None;
        }
        Some(bytes)
    }

    async fn stat_http(
        &self,
        raw_url: &str,
        headers: &[(String, String)],
        allow_loopback: bool,
    ) -> Result<RemoteFileMetadata, PreviewError> {
        let url = validate_http_target(raw_url, allow_loopback)?;
        let mut req = self.client.head(url);
        for (k, v) in headers {
            req = req.header(k.as_str(), v.as_str());
        }
        let resp = req
            .send()
            .await
            .map_err(|e| PreviewError::OfflineOrUnavailable(e.to_string()))?;
        if !resp.status().is_success() {
            return Err(PreviewError::OfflineOrUnavailable(format!(
                "HTTP {}",
                resp.status().as_u16()
            )));
        }
        let h = resp.headers();
        let size = h
            .get(reqwest::header::CONTENT_LENGTH)
            .and_then(|v| v.to_str().ok())
            .and_then(|s| s.parse::<u64>().ok());
        let supports_range = h
            .get(reqwest::header::ACCEPT_RANGES)
            .and_then(|v| v.to_str().ok())
            .is_some_and(|v| v.to_ascii_lowercase().contains("bytes"));
        let etag = h
            .get(reqwest::header::ETAG)
            .and_then(|v| v.to_str().ok())
            .unwrap_or("");
        let last_mod = h
            .get(reqwest::header::LAST_MODIFIED)
            .and_then(|v| v.to_str().ok())
            .unwrap_or("");
        let mut parts = Vec::new();
        if !etag.is_empty() {
            parts.push(format!("etag={etag}"));
        }
        if !last_mod.is_empty() {
            parts.push(format!("lm={last_mod}"));
        }
        if let Some(s) = size {
            parts.push(format!("s={s}"));
        }
        let mime_type = h
            .get(reqwest::header::CONTENT_TYPE)
            .and_then(|v| v.to_str().ok())
            .map(ToOwned::to_owned);
        Ok(RemoteFileMetadata {
            size,
            supports_range,
            version_id: if parts.is_empty() {
                "http".into()
            } else {
                parts.join(";")
            },
            supports_provider_thumbnail: false,
            is_evicted_placeholder: false,
            provider_file_id: None,
            mime_type,
            modified: None,
        })
    }

    async fn read_http_range(
        &self,
        raw_url: &str,
        headers: &[(String, String)],
        offset: u64,
        length: usize,
        max_bytes: usize,
        allow_loopback: bool,
    ) -> Result<RemoteReadResult, PreviewError> {
        let url = validate_http_target(raw_url, allow_loopback)?;
        let end = offset + length as u64 - 1;
        let mut req = self
            .client
            .get(url)
            .header(reqwest::header::RANGE, format!("bytes={offset}-{end}"));
        for (k, v) in headers {
            req = req.header(k.as_str(), v.as_str());
        }
        let resp = req
            .send()
            .await
            .map_err(|e| PreviewError::OfflineOrUnavailable(e.to_string()))?;
        let status = resp.status();
        if status == reqwest::StatusCode::OK {
            let content_len = resp.content_length();
            if offset > 0 || content_len.is_none_or(|len| len > max_bytes as u64) {
                return Err(PreviewError::RangeIgnoredFullResponse);
            }
        } else if status != reqwest::StatusCode::PARTIAL_CONTENT {
            if matches!(
                status,
                reqwest::StatusCode::UNAUTHORIZED | reqwest::StatusCode::FORBIDDEN
            ) {
                return Err(PreviewError::AuthorizationRequired(format!(
                    "HTTP {}",
                    status.as_u16()
                )));
            }
            return Err(PreviewError::OfflineOrUnavailable(format!(
                "HTTP {}",
                status.as_u16()
            )));
        }

        let total_size = resp
            .headers()
            .get(reqwest::header::CONTENT_RANGE)
            .and_then(|v| v.to_str().ok())
            .and_then(parse_content_range_total)
            .or_else(|| {
                if status == reqwest::StatusCode::OK {
                    resp.content_length()
                } else {
                    None
                }
            });
        let version_id = resp
            .headers()
            .get(reqwest::header::ETAG)
            .and_then(|v| v.to_str().ok())
            .unwrap_or("http")
            .to_string();

        let mut buffer = Vec::with_capacity(length.min(max_bytes));
        let mut stream = resp.bytes_stream();
        while let Some(chunk) = stream.next().await {
            let chunk = chunk.map_err(|e| PreviewError::OfflineOrUnavailable(e.to_string()))?;
            if buffer.len().saturating_add(chunk.len()) > max_bytes {
                if status == reqwest::StatusCode::OK {
                    return Err(PreviewError::RangeIgnoredFullResponse);
                }
                return Err(PreviewError::ReadLimitExceeded(max_bytes as u64));
            }
            buffer.extend_from_slice(&chunk);
        }

        let bytes_transferred = buffer.len() as u64;
        Ok(RemoteReadResult {
            data: buffer,
            offset: (bytes_transferred > 0).then_some(offset),
            bytes_transferred,
            total_size: total_size.or_else(|| {
                (status == reqwest::StatusCode::OK).then_some(bytes_transferred)
            }),
            version_id,
        })
    }

    async fn read_http_full(
        &self,
        raw_url: &str,
        headers: &[(String, String)],
        max_bytes: usize,
        version_id: &str,
        allow_loopback: bool,
    ) -> Result<RemoteReadResult, PreviewError> {
        let url = validate_http_target(raw_url, allow_loopback)?;
        let mut req = self.client.get(url);
        for (k, v) in headers {
            req = req.header(k.as_str(), v.as_str());
        }
        let resp = req
            .send()
            .await
            .map_err(|e| PreviewError::OfflineOrUnavailable(e.to_string()))?;
        let status = resp.status();
        if !status.is_success() {
            if matches!(
                status,
                reqwest::StatusCode::UNAUTHORIZED | reqwest::StatusCode::FORBIDDEN
            ) {
                return Err(PreviewError::AuthorizationRequired(format!(
                    "HTTP {}",
                    status.as_u16()
                )));
            }
            return Err(PreviewError::OfflineOrUnavailable(format!(
                "HTTP {}",
                status.as_u16()
            )));
        }
        if let Some(len) = resp.content_length() {
            if len > max_bytes as u64 {
                return Err(PreviewError::FileTooLarge {
                    size: len,
                    limit: max_bytes as u64,
                });
            }
        }
        let etag = resp
            .headers()
            .get(reqwest::header::ETAG)
            .and_then(|v| v.to_str().ok())
            .map(ToOwned::to_owned);

        let mut buffer = Vec::new();
        let mut stream = resp.bytes_stream();
        while let Some(chunk) = stream.next().await {
            let chunk = chunk.map_err(|e| PreviewError::OfflineOrUnavailable(e.to_string()))?;
            if buffer.len().saturating_add(chunk.len()) > max_bytes {
                return Err(PreviewError::FileTooLarge {
                    size: (buffer.len() + chunk.len()) as u64,
                    limit: max_bytes as u64,
                });
            }
            buffer.extend_from_slice(&chunk);
        }

        let bytes_transferred = buffer.len() as u64;
        Ok(RemoteReadResult {
            data: buffer,
            offset: None,
            bytes_transferred,
            total_size: Some(bytes_transferred),
            version_id: etag.unwrap_or_else(|| version_id.to_string()),
        })
    }

    async fn fetch_yandex_thumbnail(
        &self,
        path: &str,
        token: &str,
        max_dimension: u32,
    ) -> Option<Vec<u8>> {
        let mut api_url = Url::parse("https://cloud-api.yandex.net/v1/disk/resources").ok()?;
        let size_param = if max_dimension >= 1200 { "XXL" } else { "XL" };
        api_url
            .query_pairs_mut()
            .append_pair("path", &format!("disk:/{path}"))
            .append_pair("fields", "preview,sizes")
            .append_pair("preview_size", size_param)
            .append_pair("preview_crop", "false");
        let resp = self
            .client
            .get(api_url)
            .header(reqwest::header::AUTHORIZATION, format!("OAuth {token}"))
            .send()
            .await
            .ok()?;
        if !resp.status().is_success() {
            return None;
        }
        let json: serde_json::Value = resp.json().await.ok()?;
        let preview_url_str = pick_yandex_preview_url(&json)?;
        let preview_url = validate_public_url(preview_url_str).ok()?;
        if preview_url.scheme() != "https" {
            return None;
        }
        let img_resp = self
            .client
            .get(preview_url)
            .header(reqwest::header::AUTHORIZATION, format!("OAuth {token}"))
            .send()
            .await
            .ok()?;
        if !img_resp.status().is_success() {
            return None;
        }
        read_bounded_response(img_resp, MAX_PROVIDER_THUMBNAIL_BYTES).await
    }

    async fn fetch_google_drive_thumbnail(
        &self,
        file_id: &str,
        token: &str,
        max_dimension: u32,
    ) -> Option<Vec<u8>> {
        if file_id.is_empty() {
            return None;
        }
        let mut api_url = Url::parse("https://www.googleapis.com/drive/v3/files").ok()?;
        api_url.path_segments_mut().ok()?.push(file_id);
        api_url
            .query_pairs_mut()
            .append_pair("fields", "thumbnailLink,hasThumbnail")
            .append_pair("supportsAllDrives", "true");
        let resp = self
            .client
            .get(api_url)
            .header(reqwest::header::AUTHORIZATION, format!("Bearer {token}"))
            .send()
            .await
            .ok()?;
        if !resp.status().is_success() {
            return None;
        }
        let json: serde_json::Value = resp.json().await.ok()?;
        let mut link = json.get("thumbnailLink")?.as_str()?.to_string();
        if let Some(pos) = link.rfind("=s") {
            let suffix = &link[pos + 2..];
            if !suffix.is_empty() && suffix.bytes().all(|b| b.is_ascii_digit()) {
                let target = max_dimension.min(1600);
                link.replace_range(pos.., &format!("=s{target}"));
            }
        }
        let thumb_url = validate_public_url(&link).ok()?;
        if thumb_url.scheme() != "https" {
            return None;
        }
        let mut req = self.client.get(thumb_url.clone());
        if thumb_url
            .host_str()
            .is_some_and(|h| h.ends_with("googleapis.com"))
        {
            req = req.header(reqwest::header::AUTHORIZATION, format!("Bearer {token}"));
        }
        let img_resp = req.send().await.ok()?;
        if !img_resp.status().is_success() {
            return None;
        }
        read_bounded_response(img_resp, MAX_PROVIDER_THUMBNAIL_BYTES).await
    }

    async fn fetch_dropbox_thumbnail(
        &self,
        path: &str,
        token: &str,
        max_dimension: u32,
    ) -> Option<Vec<u8>> {
        let size_tag = if max_dimension >= 1200 {
            "w2048h1536"
        } else {
            "w960h640"
        };
        let arg = serde_json::json!({
            "resource": { ".tag": "path", "path": format!("/{path}") },
            "format": { ".tag": "jpeg" },
            "size": { ".tag": size_tag },
            "mode": { ".tag": "fitone_bestfit" }
        })
        .to_string();
        let resp = self
            .client
            .post("https://content.dropboxapi.com/2/files/get_thumbnail_v2")
            .header(reqwest::header::AUTHORIZATION, format!("Bearer {token}"))
            .header("Dropbox-API-Arg", arg)
            .send()
            .await
            .ok()?;
        if !resp.status().is_success() {
            return None;
        }
        read_bounded_response(resp, MAX_PROVIDER_THUMBNAIL_BYTES).await
    }

    async fn fetch_onedrive_thumbnail(&self, path: &str, token: &str) -> Option<Vec<u8>> {
        let mut url = Url::parse("https://graph.microsoft.com/v1.0/me/drive/root:").ok()?;
        {
            let mut segs = url.path_segments_mut().ok()?;
            for seg in path.split('/').filter(|s| !s.is_empty()) {
                segs.push(seg);
            }
        }
        let joined = format!("{}:/thumbnails/0/large/content", url.as_str().trim_end_matches('/'));
        let resp = self
            .client
            .get(&joined)
            .header(reqwest::header::AUTHORIZATION, format!("Bearer {token}"))
            .send()
            .await
            .ok()?;
        if !resp.status().is_success() {
            return None;
        }
        read_bounded_response(resp, MAX_PROVIDER_THUMBNAIL_BYTES).await
    }
}

async fn read_bounded_response(resp: reqwest::Response, max_bytes: usize) -> Option<Vec<u8>> {
    if let Some(len) = resp.content_length() {
        if len > max_bytes as u64 {
            return None;
        }
    }
    let mut out = Vec::new();
    let mut stream = resp.bytes_stream();
    while let Some(chunk) = stream.next().await {
        let chunk = chunk.ok()?;
        if out.len().saturating_add(chunk.len()) > max_bytes {
            return None;
        }
        out.extend_from_slice(&chunk);
    }
    Some(out)
}

fn pick_yandex_preview_url(json: &serde_json::Value) -> Option<&str> {
    if let Some(sizes) = json.get("sizes").and_then(|v| v.as_array()) {
        for desired in ["XXXL", "XXL", "XL", "L", "M"] {
            if let Some(url) = sizes.iter().find_map(|item| {
                (item.get("name").and_then(|v| v.as_str()) == Some(desired))
                    .then(|| item.get("url").and_then(|v| v.as_str()))
                    .flatten()
            }) {
                return Some(url);
            }
        }
    }
    json.get("preview").and_then(|v| v.as_str())
}

fn validate_http_target(raw_url: &str, allow_loopback: bool) -> Result<Url, PreviewError> {
    if allow_loopback {
        let parsed = Url::parse(raw_url)
            .map_err(|e| PreviewError::OfflineOrUnavailable(e.to_string()))?;
        if matches!(parsed.scheme(), "http" | "https") && parsed.host_str().is_some() {
            return Ok(parsed);
        }
    }
    validate_public_url(raw_url).map_err(|e: HttpError| PreviewError::OfflineOrUnavailable(e.to_string()))
}

fn parse_content_range_total(header: &str) -> Option<u64> {
    let (_, suffix) = header.rsplit_once('/')?;
    suffix.trim().parse::<u64>().ok()
}

fn resolve_icloud_relative(root: &Path, relative: &str) -> Result<PathBuf, PreviewError> {
    let mut path = root.to_path_buf();
    for part in relative.split('/').filter(|s| !s.is_empty()) {
        if part == "." || part == ".." || part.contains(['\\', ':', '\0']) {
            return Err(PreviewError::OfflineOrUnavailable("invalid iCloud path".into()));
        }
        path.push(part);
    }
    let canonical = canonical_destination(&path)
        .map_err(|e| PreviewError::OfflineOrUnavailable(e.to_string()))?;
    if canonical != path {
        return Err(PreviewError::OfflineOrUnavailable(
            "symlink targets are not allowed".into(),
        ));
    }
    Ok(path)
}

fn stat_local_or_icloud(
    path: &Path,
    is_icloud: bool,
    known_size: Option<u64>,
    known_modified: Option<DateTime<Utc>>,
) -> Result<RemoteFileMetadata, PreviewError> {
    let sym_meta = fs::symlink_metadata(path)
        .map_err(|e| PreviewError::OfflineOrUnavailable(e.to_string()))?;
    if sym_meta.file_type().is_symlink() || !sym_meta.is_file() {
        return Err(PreviewError::OfflineOrUnavailable(
            "selected item is not a regular file".into(),
        ));
    }

    let size = Some(sym_meta.len()).or(known_size);
    let modified = sym_meta
        .modified()
        .ok()
        .map(DateTime::<Utc>::from)
        .or(known_modified);

    let is_evicted_placeholder = is_evicted_file(&sym_meta, is_icloud);

    let mut version_parts = Vec::new();
    if let Some(mod_time) = modified {
        version_parts.push(format!("m={}", mod_time.timestamp_millis()));
    }
    if let Some(s) = size {
        version_parts.push(format!("s={s}"));
    }
    if version_parts.is_empty() {
        if let Ok(modified_sys) = sym_meta.modified() {
            if let Ok(dur) = modified_sys.duration_since(SystemTime::UNIX_EPOCH) {
                version_parts.push(format!("m={}", dur.as_millis()));
            }
        }
    }

    Ok(RemoteFileMetadata {
        size,
        supports_range: true,
        version_id: if version_parts.is_empty() {
            "local".into()
        } else {
            version_parts.join(";")
        },
        supports_provider_thumbnail: false,
        is_evicted_placeholder,
        provider_file_id: None,
        mime_type: None,
        modified,
    })
}

#[cfg(windows)]
fn is_evicted_file(meta: &fs::Metadata, is_icloud: bool) -> bool {
    use std::os::windows::fs::MetadataExt;
    if !is_icloud {
        return false;
    }
    const FILE_ATTRIBUTE_OFFLINE: u32 = 0x0000_1000;
    const FILE_ATTRIBUTE_RECALL_ON_OPEN: u32 = 0x0004_0000;
    const FILE_ATTRIBUTE_RECALL_ON_DATA_ACCESS: u32 = 0x0040_0000;
    let attrs = meta.file_attributes();
    (attrs & (FILE_ATTRIBUTE_OFFLINE | FILE_ATTRIBUTE_RECALL_ON_OPEN | FILE_ATTRIBUTE_RECALL_ON_DATA_ACCESS)) != 0
}

#[cfg(not(windows))]
fn is_evicted_file(_meta: &fs::Metadata, _is_icloud: bool) -> bool {
    false
}

fn read_local_range(path: &Path, offset: u64, length: usize) -> Result<Vec<u8>, PreviewError> {
    let sym = fs::symlink_metadata(path)
        .map_err(|e| PreviewError::OfflineOrUnavailable(e.to_string()))?;
    if sym.file_type().is_symlink() || !sym.is_file() {
        return Err(PreviewError::OfflineOrUnavailable(
            "selected item is not a regular file".into(),
        ));
    }
    let mut file =
        File::open(path).map_err(|e| PreviewError::OfflineOrUnavailable(e.to_string()))?;
    let total = file
        .metadata()
        .map_err(|e| PreviewError::OfflineOrUnavailable(e.to_string()))?
        .len();
    if offset >= total {
        return Ok(Vec::new());
    }
    let to_read = usize::try_from((total - offset).min(length as u64)).unwrap_or(length);
    file.seek(SeekFrom::Start(offset))
        .map_err(|e| PreviewError::OfflineOrUnavailable(e.to_string()))?;
    let mut buf = vec![0u8; to_read];
    let mut read_total = 0usize;
    while read_total < to_read {
        let n = file
            .read(&mut buf[read_total..])
            .map_err(|e| PreviewError::OfflineOrUnavailable(e.to_string()))?;
        if n == 0 {
            break;
        }
        read_total += n;
    }
    buf.truncate(read_total);
    Ok(buf)
}

fn read_local_full(path: &Path, max_bytes: usize) -> Result<Vec<u8>, PreviewError> {
    let sym = fs::symlink_metadata(path)
        .map_err(|e| PreviewError::OfflineOrUnavailable(e.to_string()))?;
    if sym.file_type().is_symlink() || !sym.is_file() {
        return Err(PreviewError::OfflineOrUnavailable(
            "selected item is not a regular file".into(),
        ));
    }
    if sym.len() > max_bytes as u64 {
        return Err(PreviewError::FileTooLarge {
            size: sym.len(),
            limit: max_bytes as u64,
        });
    }
    let mut file =
        File::open(path).map_err(|e| PreviewError::OfflineOrUnavailable(e.to_string()))?;
    let len = usize::try_from(sym.len()).unwrap_or(max_bytes);
    let mut buf = Vec::with_capacity(len);
    let mut chunk = [0u8; 64 * 1024];
    loop {
        let n = file
            .read(&mut chunk)
            .map_err(|e| PreviewError::OfflineOrUnavailable(e.to_string()))?;
        if n == 0 {
            break;
        }
        if buf.len().saturating_add(n) > max_bytes {
            return Err(PreviewError::FileTooLarge {
                size: (buf.len() + n) as u64,
                limit: max_bytes as u64,
            });
        }
        buf.extend_from_slice(&chunk[..n]);
    }
    Ok(buf)
}

fn map_rclone_error(err: RcloneError) -> PreviewError {
    if err.is_authorization_failure() {
        PreviewError::AuthorizationRequired(err.to_string())
    } else if matches!(err, RcloneError::Cancelled) {
        PreviewError::Cancelled
    } else {
        PreviewError::OfflineOrUnavailable(err.to_string())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::preview::cache::{PreviewCache, PreviewCacheVariant};
    use crate::preview::PreviewSourceTier;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::TcpListener;

    #[tokio::test]
    async fn preview_cache_enforces_lru_and_account_isolation() {
        let dir = tempfile::tempdir().unwrap();
        let cache = PreviewCache::new(dir.path().to_path_buf(), 1200);

        cache
            .put(
                &[1u8; 500],
                "yandex-disk",
                "acc-a",
                "photos/1.jpg",
                "v1",
                PreviewCacheVariant::Screen,
                Some(100),
                Some(100),
                "image/jpeg",
                PreviewSourceTier::PartialRead,
                Some(500),
                500,
                None,
            )
            .await;
        tokio::time::sleep(std::time::Duration::from_millis(10)).await;
        cache
            .put(
                &[2u8; 500],
                "yandex-disk",
                "acc-b",
                "photos/1.jpg",
                "v1",
                PreviewCacheVariant::Screen,
                Some(100),
                Some(100),
                "image/jpeg",
                PreviewSourceTier::PartialRead,
                Some(500),
                500,
                None,
            )
            .await;

        // Access acc-a so acc-b becomes oldest
        let hit_a = cache
            .get(
                "yandex-disk",
                "acc-a",
                "photos/1.jpg",
                "v1",
                PreviewCacheVariant::Screen,
            )
            .await;
        assert!(hit_a.is_some());
        // Different version must miss
        let miss_ver = cache
            .get(
                "yandex-disk",
                "acc-a",
                "photos/1.jpg",
                "v2",
                PreviewCacheVariant::Screen,
            )
            .await;
        assert!(miss_ver.is_none());

        tokio::time::sleep(std::time::Duration::from_millis(10)).await;
        // Adding 600 bytes puts total at 1600 > 1200 -> evicts acc-b (oldest)
        cache
            .put(
                &[3u8; 600],
                "yandex-disk",
                "acc-a",
                "photos/2.jpg",
                "v1",
                PreviewCacheVariant::Screen,
                Some(200),
                Some(200),
                "image/jpeg",
                PreviewSourceTier::PartialRead,
                Some(600),
                600,
                None,
            )
            .await;

        let stats = cache.stats().await;
        assert!(stats.total_bytes <= 1200);
        assert!(cache
            .get(
                "yandex-disk",
                "acc-b",
                "photos/1.jpg",
                "v1",
                PreviewCacheVariant::Screen
            )
            .await
            .is_none());
        assert!(cache
            .get(
                "yandex-disk",
                "acc-a",
                "photos/2.jpg",
                "v1",
                PreviewCacheVariant::Screen
            )
            .await
            .is_some());

        let freed = cache.clear_account("acc-a").await;
        assert_eq!(freed, 1100);
        assert_eq!(cache.stats().await.total_bytes, 0);
    }

    #[tokio::test]
    async fn http_range_reader_counts_bytes_and_aborts_on_ignored_range() {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();

        let server = tokio::spawn(async move {
            for _ in 0..2 {
                let (mut socket, _) = listener.accept().await.unwrap();
                let mut req_buf = [0u8; 2048];
                let n = socket.read(&mut req_buf).await.unwrap();
                let req = String::from_utf8_lossy(&req_buf[..n]);
                if req.contains("/range") {
                    let body = b"PARTIAL123";
                    let resp = format!(
                        "HTTP/1.1 206 Partial Content\r\nContent-Length: {}\r\nContent-Range: bytes 10-19/1000\r\nETag: \"v1\"\r\nConnection: close\r\n\r\n",
                        body.len()
                    );
                    socket.write_all(resp.as_bytes()).await.unwrap();
                    socket.write_all(body).await.unwrap();
                } else {
                    // Server ignores Range and replies 200 OK with large Content-Length
                    let resp = "HTTP/1.1 200 OK\r\nContent-Length: 5000000\r\nConnection: close\r\n\r\n";
                    let _ = socket.write_all(resp.as_bytes()).await;
                }
            }
        });

        let reader = RemoteFileReader::new(None);
        let target_range = RemoteFileTarget::Http {
            url: format!("http://{addr}/range"),
            account_id: "test".into(),
            headers: vec![],
            allow_loopback_for_testing: true,
        };
        let res = reader
            .read_range(&target_range, 10, 10, 1024, false)
            .await
            .unwrap();
        assert_eq!(res.bytes_transferred, 10);
        assert_eq!(res.data, b"PARTIAL123");
        assert_eq!(res.total_size, Some(1000));

        let target_full = RemoteFileTarget::Http {
            url: format!("http://{addr}/ignore"),
            account_id: "test".into(),
            headers: vec![],
            allow_loopback_for_testing: true,
        };
        let err = reader
            .read_range(&target_full, 10, 10, 1024, false)
            .await
            .unwrap_err();
        assert!(matches!(err, PreviewError::RangeIgnoredFullResponse));
        server.await.unwrap();
    }
}
