use super::{
    PreviewError, PreviewFormat, PreviewMediaKind, RangeSupportState, RemoteFileMetadata,
    RemoteFileTarget, RemoteReadResult, RemoteSourceCapabilities, RemoteVersionToken,
    RemoteVersionTokenKind, MAX_PREVIEW_DIMENSION, MAX_PROVIDER_THUMBNAIL_BYTES,
};
use crate::{
    cloud::{
        coordinator::CloudCredentialCoordinator,
        icloud,
        providers::{CloudAccountCredentials, CloudProviderKind},
        runtime_session::RcloneRuntimeSession,
    },
    downloads::volume::canonical_destination,
    http::{
        policy::{validate_public_url, HttpError},
        resolvers::parse_content_range,
    },
    platform::{ProcessRunning, SecretStore},
    rclone::{RcloneConfigMode, RcloneError, RcloneService},
    stores::AccountStore,
};
use async_trait::async_trait;
use chrono::{DateTime, Utc};
use futures_util::StreamExt;
use std::{
    collections::HashMap,
    fs::{self, File},
    io::{Read, Seek, SeekFrom},
    path::{Path, PathBuf},
    sync::Arc,
    time::{Duration, Instant, SystemTime},
};
use tokio::sync::RwLock;
use url::Url;

const CAPABILITY_CACHE_TTL: Duration = Duration::from_secs(15 * 60);

#[derive(Debug, Clone)]
struct CachedCapability {
    range_support: RangeSupportState,
    tail_read_supported: bool,
    efficiency_verified: bool,
    reason: Option<String>,
    recorded_at: Instant,
}

#[derive(Default)]
pub struct RemoteCapabilityCache {
    entries: RwLock<HashMap<String, CachedCapability>>,
}

impl RemoteCapabilityCache {
    pub fn new() -> Self {
        Self::default()
    }

    pub async fn get(
        &self,
        key: &str,
    ) -> Option<(RangeSupportState, bool, bool, Option<String>)> {
        let now = Instant::now();
        let guard = self.entries.read().await;
        let entry = guard.get(key)?;
        if now.duration_since(entry.recorded_at) > CAPABILITY_CACHE_TTL {
            drop(guard);
            let mut w = self.entries.write().await;
            w.remove(key);
            return None;
        }
        Some((
            entry.range_support,
            entry.tail_read_supported,
            entry.efficiency_verified,
            entry.reason.clone(),
        ))
    }

    pub async fn set(
        &self,
        key: String,
        range_support: RangeSupportState,
        tail_read_supported: bool,
        efficiency_verified: bool,
        reason: Option<String>,
    ) {
        let mut guard = self.entries.write().await;
        guard.insert(
            key,
            CachedCapability {
                range_support,
                tail_read_supported,
                efficiency_verified,
                reason,
                recorded_at: Instant::now(),
            },
        );
    }

    pub async fn invalidate(&self, key: &str) {
        let mut guard = self.entries.write().await;
        guard.remove(key);
    }
}

#[async_trait]
pub trait CloudPreviewContextProvider: Send + Sync {
    async fn resolve_rclone_mode(&self, account_id: &str)
        -> Result<CloudExecutionContext, PreviewError>;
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

fn supports_direct_range_api(provider_id: &str) -> bool {
    matches!(
        provider_id,
        "google-drive" | "yandex-disk" | "dropbox" | "onedrive"
    )
}

pub struct RemoteFileReader {
    cloud_context: Option<Arc<dyn CloudPreviewContextProvider>>,
    client: reqwest::Client,
    capability_cache: Arc<RemoteCapabilityCache>,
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
            capability_cache: Arc::new(RemoteCapabilityCache::new()),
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
                self.stat_cloud(
                    target,
                    account_id,
                    provider_id,
                    remote_name,
                    path,
                    item_id.as_deref(),
                    *known_size,
                    *known_modified,
                )
                .await
            }
            RemoteFileTarget::Http {
                url,
                headers,
                allow_loopback_for_testing,
                ..
            } => {
                self.stat_http(target, url, headers, *allow_loopback_for_testing)
                    .await
            }
        }
    }

    pub async fn probe_archive_capabilities(
        &self,
        target: &RemoteFileTarget,
    ) -> Result<RemoteFileMetadata, PreviewError> {
        let meta = self.stat(target).await?;
        let cache_key = capability_key_for_target(target);

        match target {
            RemoteFileTarget::Local { .. } | RemoteFileTarget::ICloud { .. } => Ok(meta),
            RemoteFileTarget::Http { .. } => {
                if meta.capabilities.supports_selective_archive_read() {
                    return Ok(meta);
                }
                let Some(total_size) = meta.size.filter(|&s| s > 0) else {
                    return Ok(with_capability(
                        meta,
                        RangeSupportState::Unsupported,
                        false,
                        false,
                        Some("Exact archive size is unknown.".into()),
                    ));
                };
                if !meta.version_token.is_strong() {
                    return Ok(with_capability(
                        meta.clone(),
                        meta.range_support,
                        false,
                        false,
                        Some("This source does not provide a strong file version identifier.".into()),
                    ));
                }
                if meta.range_support == RangeSupportState::Unsupported {
                    return Ok(meta);
                }
                if let Some(cached) = self.capability_cache.get(&cache_key).await {
                    if cached.0 == RangeSupportState::Unsupported {
                        return Ok(with_capability(
                            meta,
                            RangeSupportState::Unsupported,
                            false,
                            false,
                            cached.3,
                        ));
                    }
                }
                let probe_offset = total_size.saturating_sub(1);
                match self
                    .read_range_verified(
                        target,
                        probe_offset,
                        1,
                        4096,
                        false,
                        Some(&meta.version_token),
                        Some(total_size),
                        true,
                    )
                    .await
                {
                    Ok(probe) if probe.data.len() == 1 => {
                        self.capability_cache
                            .set(
                                cache_key,
                                RangeSupportState::Confirmed,
                                true,
                                true,
                                None,
                            )
                            .await;
                        Ok(with_capability(
                            meta,
                            RangeSupportState::Confirmed,
                            true,
                            true,
                            None,
                        ))
                    }
                    Ok(_) => {
                        let reason = "The server returned an unexpected tail byte count.".to_string();
                        self.capability_cache
                            .set(
                                cache_key,
                                RangeSupportState::Unsupported,
                                false,
                                false,
                                Some(reason.clone()),
                            )
                            .await;
                        Ok(with_capability(
                            meta,
                            RangeSupportState::Unsupported,
                            false,
                            false,
                            Some(reason),
                        ))
                    }
                    Err(err) => {
                        let reason = err.to_string();
                        self.capability_cache
                            .set(
                                cache_key,
                                RangeSupportState::Unsupported,
                                false,
                                false,
                                Some(reason.clone()),
                            )
                            .await;
                        Ok(with_capability(
                            meta,
                            RangeSupportState::Unsupported,
                            false,
                            false,
                            Some(reason),
                        ))
                    }
                }
            }
            RemoteFileTarget::Cloud {
                account_id,
                provider_id,
                ..
            } => {
                let Some(total_size) = meta.size.filter(|&s| s > 0) else {
                    return Ok(with_capability(
                        meta,
                        RangeSupportState::Unsupported,
                        false,
                        false,
                        Some("Exact archive size is unknown.".into()),
                    ));
                };
                if !meta.version_token.is_strong() {
                    return Ok(with_capability(
                        meta.clone(),
                        meta.range_support,
                        false,
                        false,
                        Some("This storage does not provide a strong file version identifier.".into()),
                    ));
                }
                let has_direct = if let Some(ctx) = self.cloud_context.as_ref() {
                    supports_direct_range_api(provider_id)
                        && ctx
                            .resolve_oauth_token(account_id)
                            .await
                            .is_some_and(|(_, pid)| pid == *provider_id)
                } else {
                    false
                };
                if !has_direct {
                    return Ok(with_capability(
                        meta,
                        RangeSupportState::Unknown,
                        false,
                        false,
                        Some("Selective archive reads are not confirmed for this rclone connection.".into()),
                    ));
                }
                if let Some(cached) = self.capability_cache.get(&cache_key).await {
                    if cached.0 == RangeSupportState::Unsupported {
                        return Ok(with_capability(
                            meta,
                            RangeSupportState::Unsupported,
                            false,
                            false,
                            cached.3,
                        ));
                    }
                    if cached.0 == RangeSupportState::Confirmed && cached.1 && cached.2 {
                        return Ok(with_capability(
                            meta,
                            RangeSupportState::Confirmed,
                            true,
                            true,
                            None,
                        ));
                    }
                }
                let probe_offset = total_size.saturating_sub(1);
                match self
                    .read_range_verified(
                        target,
                        probe_offset,
                        1,
                        4096,
                        false,
                        Some(&meta.version_token),
                        Some(total_size),
                        true,
                    )
                    .await
                {
                    Ok(probe) if probe.data.len() == 1 => {
                        self.capability_cache
                            .set(
                                cache_key,
                                RangeSupportState::Confirmed,
                                true,
                                true,
                                None,
                            )
                            .await;
                        Ok(with_capability(
                            meta,
                            RangeSupportState::Confirmed,
                            true,
                            true,
                            None,
                        ))
                    }
                    Ok(_) => {
                        let reason = "Partial read verification returned unexpected data.".to_string();
                        self.capability_cache
                            .set(
                                cache_key,
                                RangeSupportState::Unsupported,
                                false,
                                false,
                                Some(reason.clone()),
                            )
                            .await;
                        Ok(with_capability(
                            meta,
                            RangeSupportState::Unsupported,
                            false,
                            false,
                            Some(reason),
                        ))
                    }
                    Err(err @ PreviewError::VersionMismatch { .. }) => Err(err),
                    Err(err) => {
                        let reason = err.to_string();
                        self.capability_cache
                            .set(
                                cache_key,
                                RangeSupportState::Unsupported,
                                false,
                                false,
                                Some(reason.clone()),
                            )
                            .await;
                        Ok(with_capability(
                            meta,
                            RangeSupportState::Unsupported,
                            false,
                            false,
                            Some(reason),
                        ))
                    }
                }
            }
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
        self.read_range_verified(
            target,
            offset,
            length,
            max_bytes,
            allow_evicted_placeholder,
            None,
            None,
            false,
        )
        .await
    }

    #[allow(clippy::too_many_arguments)]
    pub async fn read_range_verified(
        &self,
        target: &RemoteFileTarget,
        offset: u64,
        length: usize,
        max_bytes: usize,
        allow_evicted_placeholder: bool,
        expected_version: Option<&RemoteVersionToken>,
        expected_total_size: Option<u64>,
        require_exact_partial: bool,
    ) -> Result<RemoteReadResult, PreviewError> {
        if length == 0 || length > max_bytes {
            return Err(PreviewError::ReadLimitExceeded(max_bytes as u64));
        }
        let cache_key = capability_key_for_target(target);
        match target {
            RemoteFileTarget::Local {
                path,
                known_size,
                known_modified,
                ..
            } => {
                let meta = stat_local_or_icloud(path, false, *known_size, *known_modified)?;
                self.validate_version_if_expected(
                    expected_version,
                    &meta.version_token,
                    expected_total_size,
                    meta.size,
                    &cache_key,
                )
                .await?;
                let data = read_local_range(path, offset, length)?;
                let len = data.len() as u64;
                Ok(RemoteReadResult {
                    data,
                    offset: (len > 0).then_some(offset),
                    bytes_transferred: len,
                    total_size: meta.size,
                    version_id: meta.version_id,
                    version_token: meta.version_token,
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
                self.validate_version_if_expected(
                    expected_version,
                    &meta.version_token,
                    expected_total_size,
                    meta.size,
                    &cache_key,
                )
                .await?;
                let data = read_local_range(&resolved, offset, length)?;
                let len = data.len() as u64;
                Ok(RemoteReadResult {
                    data,
                    offset: (len > 0).then_some(offset),
                    bytes_transferred: len,
                    total_size: meta.size,
                    version_id: meta.version_id,
                    version_token: meta.version_token,
                })
            }
            RemoteFileTarget::Cloud {
                account_id,
                provider_id,
                remote_name,
                path,
                item_id,
                ..
            } => {
                if let Some(ctx) = self.cloud_context.as_ref() {
                    if supports_direct_range_api(provider_id) {
                        if let Some((token, resolved_pid)) = ctx.resolve_oauth_token(account_id).await {
                            if resolved_pid == *provider_id {
                                match self
                                    .read_cloud_direct_range(
                                        target,
                                        provider_id,
                                        path,
                                        item_id.as_deref(),
                                        &token,
                                        offset,
                                        length,
                                        max_bytes,
                                        expected_version,
                                        expected_total_size,
                                        require_exact_partial,
                                        &cache_key,
                                    )
                                    .await
                                {
                                    Ok(res) => return Ok(res),
                                    Err(err)
                                        if matches!(
                                            err,
                                            PreviewError::VersionMismatch { .. }
                                                | PreviewError::RangeIgnoredFullResponse
                                                | PreviewError::InvalidContentRange(_)
                                                | PreviewError::TruncatedResponse { .. }
                                                | PreviewError::AuthorizationRequired(_)
                                                | PreviewError::Cancelled
                                        ) =>
                                    {
                                        return Err(err);
                                    }
                                    Err(err) if require_exact_partial => return Err(err),
                                    Err(_) => {}
                                }
                            }
                        }
                    }
                }
                if require_exact_partial {
                    return Err(PreviewError::RangeUnsupported(
                        "This storage does not support verified partial reads.".into(),
                    ));
                }

                let meta = self.stat(target).await?;
                self.validate_version_if_expected(
                    expected_version,
                    &meta.version_token,
                    expected_total_size,
                    meta.size,
                    &cache_key,
                )
                .await?;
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
                    version_token: meta.version_token,
                })
            }
            RemoteFileTarget::Http {
                url,
                headers,
                allow_loopback_for_testing,
                ..
            } => {
                self.read_http_range_verified(
                    &cache_key,
                    url,
                    headers,
                    offset,
                    length,
                    max_bytes,
                    *allow_loopback_for_testing,
                    expected_version,
                    expected_total_size,
                    require_exact_partial,
                )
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
                    version_token: meta.version_token,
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
                    version_token: meta.version_token,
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
                    version_token: meta.version_token,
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
                    &meta.version_token,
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

    async fn validate_version_if_expected(
        &self,
        expected: Option<&RemoteVersionToken>,
        actual: &RemoteVersionToken,
        expected_total_size: Option<u64>,
        actual_total_size: Option<u64>,
        cache_key: &str,
    ) -> Result<(), PreviewError> {
        if let Some(exp) = expected {
            if !exp.matches(actual) {
                self.capability_cache.invalidate(cache_key).await;
                return Err(PreviewError::VersionMismatch {
                    expected: exp.value.clone(),
                    actual: actual.value.clone(),
                });
            }
        }
        if let (Some(exp_s), Some(act_s)) = (expected_total_size, actual_total_size) {
            if exp_s != act_s {
                self.capability_cache.invalidate(cache_key).await;
                return Err(PreviewError::VersionMismatch {
                    expected: format!("s={exp_s}"),
                    actual: format!("s={act_s}"),
                });
            }
        }
        Ok(())
    }

    #[allow(clippy::too_many_arguments)]
    async fn stat_cloud(
        &self,
        target: &RemoteFileTarget,
        account_id: &str,
        provider_id: &str,
        remote_name: &str,
        path: &str,
        item_id: Option<&str>,
        known_size: Option<u64>,
        known_modified: Option<DateTime<Utc>>,
    ) -> Result<RemoteFileMetadata, PreviewError> {
        let cache_key = capability_key_for_target(target);
        if let Some(ctx) = self.cloud_context.as_ref() {
            if supports_direct_range_api(provider_id) {
                if let Some((token, pid)) = ctx.resolve_oauth_token(account_id).await {
                    if pid == provider_id {
                        if let Ok(Some(direct)) = self
                            .stat_cloud_direct_api(
                                target,
                                provider_id,
                                remote_name,
                                path,
                                item_id,
                                &token,
                                account_id,
                                &cache_key,
                            )
                            .await
                        {
                            return Ok(direct);
                        }
                    }
                }
            }
        }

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
            Ok(meta) => {
                let size = meta.size.and_then(|s| u64::try_from(s).ok()).or(known_size);
                let version_token = RemoteVersionToken::from_rclone_metadata(
                    &meta.hashes,
                    meta.id.as_deref(),
                    meta.modified,
                    size,
                );
                let cached = self.capability_cache.get(&cache_key).await;
                let range_support = cached
                    .as_ref()
                    .map(|c| c.0)
                    .unwrap_or(RangeSupportState::Unknown);
                let tail = cached.as_ref().is_some_and(|c| c.1);
                let efficiency = cached.as_ref().is_some_and(|c| c.2);
                let reason = cached.and_then(|c| c.3);
                Ok(build_metadata(
                    size,
                    range_support,
                    tail,
                    efficiency,
                    version_token,
                    target.supports_provider_thumbnail(),
                    false,
                    meta.id.or_else(|| item_id.map(ToOwned::to_owned)),
                    meta.mime_type,
                    meta.modified.or(known_modified),
                    reason,
                ))
            }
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
                let fallback = if parts.is_empty() {
                    "cloud".to_string()
                } else {
                    parts.join(";")
                };
                Ok(build_metadata(
                    known_size,
                    RangeSupportState::Unknown,
                    false,
                    false,
                    RemoteVersionToken::weak_or_fallback(&fallback),
                    target.supports_provider_thumbnail(),
                    false,
                    item_id.map(ToOwned::to_owned),
                    None,
                    known_modified,
                    Some("Unable to verify partial-read support and file version.".into()),
                ))
            }
        }
    }

    #[allow(clippy::too_many_arguments)]
    async fn stat_cloud_direct_api(
        &self,
        _target: &RemoteFileTarget,
        provider_id: &str,
        remote_name: &str,
        path: &str,
        item_id: Option<&str>,
        token: &str,
        account_id: &str,
        cache_key: &str,
    ) -> Result<Option<RemoteFileMetadata>, PreviewError> {
        let normalized = path.trim_matches('/');
        if normalized.is_empty() {
            return Ok(None);
        }
        let cached = self.capability_cache.get(cache_key).await;
        let cached_range = cached.as_ref().map(|c| c.0).unwrap_or(RangeSupportState::Unknown);
        let cached_tail = cached.as_ref().is_some_and(|c| c.1);
        let cached_eff = cached.as_ref().is_some_and(|c| c.2);
        let cached_reason = cached.as_ref().and_then(|c| c.3.clone());

        match provider_id {
            "yandex-disk" => {
                let mut url = Url::parse("https://cloud-api.yandex.net/v1/disk/resources")
                    .map_err(|e| PreviewError::OfflineOrUnavailable(e.to_string()))?;
                url.query_pairs_mut()
                    .append_pair("path", &format!("disk:/{normalized}"))
                    .append_pair("fields", "size,sha256,md5,revision,mime_type,modified");
                let resp = self
                    .client
                    .get(url)
                    .header(reqwest::header::AUTHORIZATION, format!("OAuth {token}"))
                    .send()
                    .await
                    .map_err(|e| PreviewError::OfflineOrUnavailable(e.to_string()))?;
                if matches!(resp.status(), reqwest::StatusCode::UNAUTHORIZED | reqwest::StatusCode::FORBIDDEN) {
                    return Err(PreviewError::AuthorizationRequired(format!("HTTP {}", resp.status().as_u16())));
                }
                if !resp.status().is_success() {
                    return Ok(None);
                }
                let json: serde_json::Value = resp.json().await.map_err(|_| PreviewError::OfflineOrUnavailable("invalid json".into()))?;
                let size = json.get("size").and_then(|v| v.as_u64());
                let mut parts = Vec::new();
                if let Some(sha) = json.get("sha256").and_then(|v| v.as_str()).filter(|s| !s.is_empty()) {
                    parts.push(format!("sha256={sha}"));
                }
                if let Some(md5) = json.get("md5").and_then(|v| v.as_str()).filter(|s| !s.is_empty()) {
                    parts.push(format!("md5={md5}"));
                }
                if let Some(rev) = json.get("revision").and_then(|v| v.as_i64()) {
                    parts.push(format!("rev={rev}"));
                }
                if let Some(s) = size {
                    parts.push(format!("s={s}"));
                }
                let token_val = if parts.is_empty() {
                    RemoteVersionToken::weak_or_fallback("yandex")
                } else {
                    RemoteVersionToken::composite_strong(&parts.join(";"))
                };
                let range_support = if cached_range == RangeSupportState::Unknown {
                    RangeSupportState::Confirmed
                } else {
                    cached_range
                };
                Ok(Some(build_metadata(
                    size,
                    range_support,
                    cached_tail || range_support == RangeSupportState::Confirmed,
                    cached_eff,
                    token_val,
                    true,
                    false,
                    item_id.map(ToOwned::to_owned),
                    json.get("mime_type").and_then(|v| v.as_str()).map(ToOwned::to_owned),
                    None,
                    cached_reason,
                )))
            }
            "google-drive" => {
                let mut resolved_id = item_id.map(ToOwned::to_owned);
                if resolved_id.as_deref().is_none_or(str::is_empty) {
                    if let Some(ctx) = self.cloud_context.as_ref() {
                        if let Ok(exec) = ctx.resolve_rclone_mode(account_id).await {
                            let svc = RcloneService::new(
                                &exec.rclone_path,
                                exec.runner.as_ref(),
                                &exec.session,
                                exec.coordinator.as_deref(),
                                exec.mode,
                            );
                            if let Ok(st) = svc.stat_file(remote_name, path).await {
                                resolved_id = st.id;
                            }
                        }
                    }
                }
                let Some(file_id) = resolved_id.filter(|s| !s.is_empty()) else {
                    return Ok(None);
                };
                let mut url = Url::parse("https://www.googleapis.com/drive/v3/files")
                    .map_err(|e| PreviewError::OfflineOrUnavailable(e.to_string()))?;
                if let Ok(mut segs) = url.path_segments_mut() {
                    segs.push(&file_id);
                }
                url.query_pairs_mut()
                    .append_pair("fields", "id,size,md5Checksum,headRevisionId,version,mimeType,modifiedTime")
                    .append_pair("supportsAllDrives", "true");
                let resp = self
                    .client
                    .get(url)
                    .header(reqwest::header::AUTHORIZATION, format!("Bearer {token}"))
                    .send()
                    .await
                    .map_err(|e| PreviewError::OfflineOrUnavailable(e.to_string()))?;
                if matches!(resp.status(), reqwest::StatusCode::UNAUTHORIZED | reqwest::StatusCode::FORBIDDEN) {
                    return Err(PreviewError::AuthorizationRequired(format!("HTTP {}", resp.status().as_u16())));
                }
                if !resp.status().is_success() {
                    return Ok(None);
                }
                let json: serde_json::Value = resp.json().await.map_err(|_| PreviewError::OfflineOrUnavailable("invalid json".into()))?;
                let size = json
                    .get("size")
                    .and_then(|v| v.as_str().and_then(|s| s.parse::<u64>().ok()).or_else(|| v.as_u64()));
                let mut parts = Vec::new();
                if let Some(hrev) = json.get("headRevisionId").and_then(|v| v.as_str()).filter(|s| !s.is_empty()) {
                    parts.push(format!("hrev={hrev}"));
                }
                if let Some(md5) = json.get("md5Checksum").and_then(|v| v.as_str()).filter(|s| !s.is_empty()) {
                    parts.push(format!("md5={md5}"));
                }
                if let Some(ver) = json.get("version").and_then(|v| v.as_str()) {
                    parts.push(format!("ver={ver}"));
                }
                if let Some(s) = size {
                    parts.push(format!("s={s}"));
                }
                let token_val = if parts.is_empty() {
                    RemoteVersionToken::weak_or_fallback("gdrive")
                } else {
                    RemoteVersionToken::composite_strong(&parts.join(";"))
                };
                let range_support = if cached_range == RangeSupportState::Unknown {
                    RangeSupportState::Confirmed
                } else {
                    cached_range
                };
                Ok(Some(build_metadata(
                    size,
                    range_support,
                    cached_tail || range_support == RangeSupportState::Confirmed,
                    cached_eff,
                    token_val,
                    true,
                    false,
                    Some(file_id),
                    json.get("mimeType").and_then(|v| v.as_str()).map(ToOwned::to_owned),
                    None,
                    cached_reason,
                )))
            }
            "dropbox" => {
                let resp = self
                    .client
                    .post("https://api.dropboxapi.com/2/files/get_metadata")
                    .header(reqwest::header::AUTHORIZATION, format!("Bearer {token}"))
                    .json(&serde_json::json!({ "path": format!("/{normalized}") }))
                    .send()
                    .await
                    .map_err(|e| PreviewError::OfflineOrUnavailable(e.to_string()))?;
                if matches!(resp.status(), reqwest::StatusCode::UNAUTHORIZED | reqwest::StatusCode::FORBIDDEN) {
                    return Err(PreviewError::AuthorizationRequired(format!("HTTP {}", resp.status().as_u16())));
                }
                if !resp.status().is_success() {
                    return Ok(None);
                }
                let json: serde_json::Value = resp.json().await.map_err(|_| PreviewError::OfflineOrUnavailable("invalid json".into()))?;
                let size = json.get("size").and_then(|v| v.as_u64());
                let mut parts = Vec::new();
                if let Some(rev) = json.get("rev").and_then(|v| v.as_str()).filter(|s| !s.is_empty()) {
                    parts.push(format!("rev={rev}"));
                }
                if let Some(hash) = json.get("content_hash").and_then(|v| v.as_str()).filter(|s| !s.is_empty()) {
                    parts.push(format!("dbhash={hash}"));
                }
                if let Some(s) = size {
                    parts.push(format!("s={s}"));
                }
                let token_val = if parts.is_empty() {
                    RemoteVersionToken::weak_or_fallback("dropbox")
                } else {
                    RemoteVersionToken::composite_strong(&parts.join(";"))
                };
                let range_support = if cached_range == RangeSupportState::Unknown {
                    RangeSupportState::Confirmed
                } else {
                    cached_range
                };
                Ok(Some(build_metadata(
                    size,
                    range_support,
                    cached_tail || range_support == RangeSupportState::Confirmed,
                    cached_eff,
                    token_val,
                    true,
                    false,
                    json.get("id").and_then(|v| v.as_str()).map(ToOwned::to_owned).or_else(|| item_id.map(ToOwned::to_owned)),
                    None,
                    None,
                    cached_reason,
                )))
            }
            "onedrive" => {
                let mut url = Url::parse("https://graph.microsoft.com/v1.0/me/drive/root:")
                    .map_err(|e| PreviewError::OfflineOrUnavailable(e.to_string()))?;
                if let Ok(mut segs) = url.path_segments_mut() {
                    for seg in normalized.split('/').filter(|s| !s.is_empty()) {
                        segs.push(seg);
                    }
                }
                let item_url = format!("{}:?$select=id,size,eTag,cTag,file", url.as_str().trim_end_matches('/'));
                let resp = self
                    .client
                    .get(&item_url)
                    .header(reqwest::header::AUTHORIZATION, format!("Bearer {token}"))
                    .send()
                    .await
                    .map_err(|e| PreviewError::OfflineOrUnavailable(e.to_string()))?;
                if matches!(resp.status(), reqwest::StatusCode::UNAUTHORIZED | reqwest::StatusCode::FORBIDDEN) {
                    return Err(PreviewError::AuthorizationRequired(format!("HTTP {}", resp.status().as_u16())));
                }
                if !resp.status().is_success() {
                    return Ok(None);
                }
                let json: serde_json::Value = resp.json().await.map_err(|_| PreviewError::OfflineOrUnavailable("invalid json".into()))?;
                let size = json.get("size").and_then(|v| v.as_u64());
                let mut parts = Vec::new();
                if let Some(ctag) = json.get("cTag").and_then(|v| v.as_str()).filter(|s| !s.is_empty()) {
                    parts.push(format!("ctag={ctag}"));
                }
                if let Some(etag) = json.get("eTag").and_then(|v| v.as_str()).filter(|s| !s.is_empty()) {
                    parts.push(format!("etag={etag}"));
                }
                if let Some(s) = size {
                    parts.push(format!("s={s}"));
                }
                let token_val = if parts.is_empty() {
                    RemoteVersionToken::weak_or_fallback("onedrive")
                } else {
                    RemoteVersionToken::composite_strong(&parts.join(";"))
                };
                let range_support = if cached_range == RangeSupportState::Unknown {
                    RangeSupportState::Confirmed
                } else {
                    cached_range
                };
                Ok(Some(build_metadata(
                    size,
                    range_support,
                    cached_tail || range_support == RangeSupportState::Confirmed,
                    cached_eff,
                    token_val,
                    true,
                    false,
                    json.get("id").and_then(|v| v.as_str()).map(ToOwned::to_owned).or_else(|| item_id.map(ToOwned::to_owned)),
                    json.get("file").and_then(|f| f.get("mimeType")).and_then(|v| v.as_str()).map(ToOwned::to_owned),
                    None,
                    cached_reason,
                )))
            }
            _ => Ok(None),
        }
    }

    #[allow(clippy::too_many_arguments)]
    async fn read_cloud_direct_range(
        &self,
        target: &RemoteFileTarget,
        provider_id: &str,
        path: &str,
        _item_id: Option<&str>,
        token: &str,
        offset: u64,
        length: usize,
        max_bytes: usize,
        expected_version: Option<&RemoteVersionToken>,
        expected_total_size: Option<u64>,
        require_exact_partial: bool,
        cache_key: &str,
    ) -> Result<RemoteReadResult, PreviewError> {
        let meta = self.stat(target).await?;
        self.validate_version_if_expected(
            expected_version,
            &meta.version_token,
            expected_total_size,
            meta.size,
            cache_key,
        )
        .await?;
        let normalized = path.trim_matches('/');

        match provider_id {
            "google-drive" => {
                let file_id = meta
                    .provider_file_id
                    .as_deref()
                    .filter(|s| !s.is_empty())
                    .ok_or_else(|| PreviewError::OfflineOrUnavailable("missing file id".into()))?;
                let mut url = Url::parse("https://www.googleapis.com/drive/v3/files")
                    .map_err(|e| PreviewError::OfflineOrUnavailable(e.to_string()))?;
                if let Ok(mut segs) = url.path_segments_mut() {
                    segs.push(file_id);
                }
                url.query_pairs_mut()
                    .append_pair("alt", "media")
                    .append_pair("supportsAllDrives", "true");
                let mut res = self
                    .read_http_range_verified(
                        cache_key,
                        url.as_str(),
                        &[("Authorization".into(), format!("Bearer {token}"))],
                        offset,
                        length,
                        max_bytes,
                        false,
                        None,
                        expected_total_size.or(meta.size),
                        require_exact_partial,
                    )
                    .await?;
                res.version_id = meta.version_id;
                res.version_token = meta.version_token;
                if res.total_size.is_none() {
                    res.total_size = meta.size;
                }
                Ok(res)
            }
            "yandex-disk" => {
                let mut api_url = Url::parse("https://cloud-api.yandex.net/v1/disk/resources/download")
                    .map_err(|e| PreviewError::OfflineOrUnavailable(e.to_string()))?;
                api_url.query_pairs_mut().append_pair("path", &format!("disk:/{normalized}"));
                let resp = self
                    .client
                    .get(api_url)
                    .header(reqwest::header::AUTHORIZATION, format!("OAuth {token}"))
                    .send()
                    .await
                    .map_err(|e| PreviewError::OfflineOrUnavailable(e.to_string()))?;
                if matches!(resp.status(), reqwest::StatusCode::UNAUTHORIZED | reqwest::StatusCode::FORBIDDEN) {
                    return Err(PreviewError::AuthorizationRequired(format!("HTTP {}", resp.status().as_u16())));
                }
                if !resp.status().is_success() {
                    return Err(PreviewError::OfflineOrUnavailable(format!("HTTP {}", resp.status().as_u16())));
                }
                let json: serde_json::Value = resp.json().await.map_err(|_| PreviewError::OfflineOrUnavailable("invalid json".into()))?;
                let href = json.get("href").and_then(|v| v.as_str()).ok_or_else(|| PreviewError::OfflineOrUnavailable("missing download href".into()))?;
                let parsed = validate_public_url(href).map_err(|e| PreviewError::OfflineOrUnavailable(e.to_string()))?;
                let mut res = self
                    .read_http_range_verified(
                        cache_key,
                        parsed.as_str(),
                        &[],
                        offset,
                        length,
                        max_bytes,
                        false,
                        None,
                        expected_total_size.or(meta.size),
                        require_exact_partial,
                    )
                    .await?;
                res.version_id = meta.version_id;
                res.version_token = meta.version_token;
                if res.total_size.is_none() {
                    res.total_size = meta.size;
                }
                Ok(res)
            }
            "dropbox" => {
                let arg = serde_json::json!({ "path": format!("/{normalized}") }).to_string();
                let mut res = self
                    .read_http_range_verified(
                        cache_key,
                        "https://content.dropboxapi.com/2/files/download",
                        &[
                            ("Authorization".into(), format!("Bearer {token}")),
                            ("Dropbox-API-Arg".into(), arg),
                        ],
                        offset,
                        length,
                        max_bytes,
                        false,
                        None,
                        expected_total_size.or(meta.size),
                        require_exact_partial,
                    )
                    .await?;
                res.version_id = meta.version_id;
                res.version_token = meta.version_token;
                if res.total_size.is_none() {
                    res.total_size = meta.size;
                }
                Ok(res)
            }
            "onedrive" => {
                let mut url = Url::parse("https://graph.microsoft.com/v1.0/me/drive/root:")
                    .map_err(|e| PreviewError::OfflineOrUnavailable(e.to_string()))?;
                if let Ok(mut segs) = url.path_segments_mut() {
                    for seg in normalized.split('/').filter(|s| !s.is_empty()) {
                        segs.push(seg);
                    }
                }
                let item_url = format!("{}:?$select=id,size,@microsoft.graph.downloadUrl", url.as_str().trim_end_matches('/'));
                let resp = self
                    .client
                    .get(&item_url)
                    .header(reqwest::header::AUTHORIZATION, format!("Bearer {token}"))
                    .send()
                    .await
                    .map_err(|e| PreviewError::OfflineOrUnavailable(e.to_string()))?;
                if matches!(resp.status(), reqwest::StatusCode::UNAUTHORIZED | reqwest::StatusCode::FORBIDDEN) {
                    return Err(PreviewError::AuthorizationRequired(format!("HTTP {}", resp.status().as_u16())));
                }
                if !resp.status().is_success() {
                    return Err(PreviewError::OfflineOrUnavailable(format!("HTTP {}", resp.status().as_u16())));
                }
                let json: serde_json::Value = resp.json().await.map_err(|_| PreviewError::OfflineOrUnavailable("invalid json".into()))?;
                let dl_url = json.get("@microsoft.graph.downloadUrl").and_then(|v| v.as_str()).ok_or_else(|| PreviewError::OfflineOrUnavailable("missing OneDrive downloadUrl".into()))?;
                let parsed = validate_public_url(dl_url).map_err(|e| PreviewError::OfflineOrUnavailable(e.to_string()))?;
                let mut res = self
                    .read_http_range_verified(
                        cache_key,
                        parsed.as_str(),
                        &[],
                        offset,
                        length,
                        max_bytes,
                        false,
                        None,
                        expected_total_size.or(meta.size),
                        require_exact_partial,
                    )
                    .await?;
                res.version_id = meta.version_id;
                res.version_token = meta.version_token;
                if res.total_size.is_none() {
                    res.total_size = meta.size;
                }
                Ok(res)
            }
            _ => Err(PreviewError::RangeUnsupported(
                "Direct range read is unavailable for this provider.".into(),
            )),
        }
    }

    async fn stat_http(
        &self,
        target: &RemoteFileTarget,
        raw_url: &str,
        headers: &[(String, String)],
        allow_loopback: bool,
    ) -> Result<RemoteFileMetadata, PreviewError> {
        let resp = self
            .send_http_following_redirects(
                reqwest::Method::HEAD,
                raw_url,
                headers,
                None,
                None,
                allow_loopback,
            )
            .await?;
        if matches!(
            resp.status(),
            reqwest::StatusCode::UNAUTHORIZED | reqwest::StatusCode::FORBIDDEN
        ) {
            return Err(PreviewError::AuthorizationRequired(format!(
                "HTTP {}",
                resp.status().as_u16()
            )));
        }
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
        let accept_ranges = h
            .get(reqwest::header::ACCEPT_RANGES)
            .and_then(|v| v.to_str().ok())
            .unwrap_or("")
            .to_ascii_lowercase();
        let content_encoding = h
            .get(reqwest::header::CONTENT_ENCODING)
            .and_then(|v| v.to_str().ok())
            .unwrap_or("")
            .trim()
            .to_ascii_lowercase();
        let etag = h.get(reqwest::header::ETAG).and_then(|v| v.to_str().ok());
        let last_mod = h
            .get(reqwest::header::LAST_MODIFIED)
            .and_then(|v| v.to_str().ok());
        let version_token = RemoteVersionToken::from_http_headers(etag, last_mod, size);
        let cache_key = capability_key_for_target(target);
        let cached = self.capability_cache.get(&cache_key).await;
        let non_identity = !content_encoding.is_empty() && content_encoding != "identity";

        let (range_support, tail, efficiency, reason) = if non_identity {
            (
                RangeSupportState::Unsupported,
                false,
                false,
                Some("Compressed HTTP transfer encoding is incompatible with partial archive reads.".into()),
            )
        } else if accept_ranges.contains("none") {
            (
                RangeSupportState::Unsupported,
                false,
                false,
                Some("The server reported that byte ranges are not supported.".into()),
            )
        } else if let Some(c) = cached {
            c
        } else if accept_ranges.contains("bytes") {
            (RangeSupportState::Confirmed, true, false, None)
        } else {
            (RangeSupportState::Unknown, false, false, None)
        };

        let mime_type = h
            .get(reqwest::header::CONTENT_TYPE)
            .and_then(|v| v.to_str().ok())
            .map(ToOwned::to_owned);
        Ok(build_metadata(
            size,
            range_support,
            tail,
            efficiency,
            version_token,
            false,
            false,
            None,
            mime_type,
            None,
            reason,
        ))
    }

    #[allow(clippy::too_many_arguments)]
    async fn read_http_range_verified(
        &self,
        cache_key: &str,
        raw_url: &str,
        headers: &[(String, String)],
        offset: u64,
        length: usize,
        max_bytes: usize,
        allow_loopback: bool,
        expected_version: Option<&RemoteVersionToken>,
        expected_total_size: Option<u64>,
        require_exact_partial: bool,
    ) -> Result<RemoteReadResult, PreviewError> {
        let end = offset + length as u64 - 1;
        let range_header = format!("bytes={offset}-{end}");
        let if_match = expected_version
            .filter(|v| v.kind == RemoteVersionTokenKind::StrongETag)
            .map(|v| v.value.strip_prefix("etag=").unwrap_or(&v.value))
            .filter(|raw| !RemoteVersionToken::is_weak_etag(raw));

        let resp = self
            .send_http_following_redirects(
                reqwest::Method::GET,
                raw_url,
                headers,
                Some(&range_header),
                if_match,
                allow_loopback,
            )
            .await?;
        let status = resp.status();

        let content_encoding = resp
            .headers()
            .get(reqwest::header::CONTENT_ENCODING)
            .and_then(|v| v.to_str().ok())
            .unwrap_or("")
            .trim()
            .to_ascii_lowercase();
        if !content_encoding.is_empty() && content_encoding != "identity" {
            let reason = "Compressed HTTP transfer encoding is incompatible with partial archive reads.".to_string();
            self.capability_cache
                .set(
                    cache_key.to_string(),
                    RangeSupportState::Unsupported,
                    false,
                    false,
                    Some(reason.clone()),
                )
                .await;
            return Err(PreviewError::RangeUnsupported(reason));
        }

        if status == reqwest::StatusCode::PRECONDITION_FAILED {
            self.capability_cache.invalidate(cache_key).await;
            let actual = resp
                .headers()
                .get(reqwest::header::ETAG)
                .and_then(|v| v.to_str().ok())
                .unwrap_or("changed")
                .to_string();
            return Err(PreviewError::VersionMismatch {
                expected: expected_version.map(|v| v.value.clone()).unwrap_or_default(),
                actual,
            });
        }
        if status == reqwest::StatusCode::RANGE_NOT_SATISFIABLE {
            self.capability_cache.invalidate(cache_key).await;
            let cr = resp
                .headers()
                .get(reqwest::header::CONTENT_RANGE)
                .and_then(|v| v.to_str().ok())
                .unwrap_or("HTTP 416")
                .to_string();
            return Err(PreviewError::InvalidContentRange(cr));
        }

        if status == reqwest::StatusCode::OK {
            let content_len = resp.content_length();
            if require_exact_partial || offset > 0 || content_len.is_none_or(|len| len > max_bytes as u64) {
                self.capability_cache
                    .set(
                        cache_key.to_string(),
                        RangeSupportState::Unsupported,
                        false,
                        false,
                        Some("The server ignored the range request and tried to send the full file.".into()),
                    )
                    .await;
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

        let mut parsed_range = None;
        if status == reqwest::StatusCode::PARTIAL_CONTENT {
            let raw_cr = resp
                .headers()
                .get(reqwest::header::CONTENT_RANGE)
                .and_then(|v| v.to_str().ok());
            let Some(parts) = raw_cr.and_then(parse_content_range) else {
                self.capability_cache
                    .set(
                        cache_key.to_string(),
                        RangeSupportState::Unsupported,
                        false,
                        false,
                        Some("Invalid Content-Range header".into()),
                    )
                    .await;
                return Err(PreviewError::InvalidContentRange(
                    raw_cr.unwrap_or_default().to_string(),
                ));
            };
            let slice_len = parts.end - parts.start + 1;
            if parts.start != offset || parts.end > end || slice_len > max_bytes as u64 {
                self.capability_cache
                    .set(
                        cache_key.to_string(),
                        RangeSupportState::Unsupported,
                        false,
                        false,
                        Some("Mismatched Content-Range header".into()),
                    )
                    .await;
                return Err(PreviewError::InvalidContentRange(
                    raw_cr.unwrap_or_default().to_string(),
                ));
            }
            if let (Some(exp_total), Some(act_total)) = (expected_total_size, parts.total) {
                if exp_total != act_total {
                    self.capability_cache.invalidate(cache_key).await;
                    return Err(PreviewError::VersionMismatch {
                        expected: format!("s={exp_total}"),
                        actual: format!("s={act_total}"),
                    });
                }
            }
            parsed_range = Some(parts);
        }

        let response_total = parsed_range.and_then(|p| p.total).or_else(|| {
            if status == reqwest::StatusCode::OK {
                resp.content_length()
            } else {
                None
            }
        });
        let etag = resp
            .headers()
            .get(reqwest::header::ETAG)
            .and_then(|v| v.to_str().ok());
        let last_mod = resp
            .headers()
            .get(reqwest::header::LAST_MODIFIED)
            .and_then(|v| v.to_str().ok());
        let actual_token = RemoteVersionToken::from_http_headers(etag, last_mod, response_total);

        if let Some(exp) = expected_version {
            if exp.is_strong() && !exp.matches(&actual_token) {
                self.capability_cache.invalidate(cache_key).await;
                return Err(PreviewError::VersionMismatch {
                    expected: exp.value.clone(),
                    actual: actual_token.value,
                });
            }
        }

        let mut buffer = Vec::with_capacity(length.min(max_bytes));
        let mut stream = resp.bytes_stream();
        while let Some(chunk_res) = stream.next().await {
            let chunk = match chunk_res {
                Ok(c) => c,
                Err(e) => {
                    if let Some(parts) = parsed_range {
                        let expected_len =
                            usize::try_from(parts.end - parts.start + 1).unwrap_or(usize::MAX);
                        if !buffer.is_empty() && buffer.len() < expected_len {
                            self.capability_cache.invalidate(cache_key).await;
                            return Err(PreviewError::TruncatedResponse {
                                expected: expected_len,
                                actual: buffer.len(),
                            });
                        }
                    }
                    return Err(PreviewError::OfflineOrUnavailable(e.to_string()));
                }
            };
            if buffer.len().saturating_add(chunk.len()) > max_bytes {
                if status == reqwest::StatusCode::OK {
                    self.capability_cache
                        .set(
                            cache_key.to_string(),
                            RangeSupportState::Unsupported,
                            false,
                            false,
                            Some("Range ignored full response".into()),
                        )
                        .await;
                    return Err(PreviewError::RangeIgnoredFullResponse);
                }
                return Err(PreviewError::ReadLimitExceeded(max_bytes as u64));
            }
            buffer.extend_from_slice(&chunk);
        }

        if let Some(parts) = parsed_range {
            let expected_len = usize::try_from(parts.end - parts.start + 1).unwrap_or(usize::MAX);
            if buffer.len() < expected_len {
                self.capability_cache.invalidate(cache_key).await;
                return Err(PreviewError::TruncatedResponse {
                    expected: expected_len,
                    actual: buffer.len(),
                });
            }
        } else if require_exact_partial && buffer.len() < length {
            self.capability_cache.invalidate(cache_key).await;
            return Err(PreviewError::TruncatedResponse {
                expected: length,
                actual: buffer.len(),
            });
        }

        let bytes_transferred = buffer.len() as u64;
        Ok(RemoteReadResult {
            data: buffer,
            offset: (bytes_transferred > 0).then_some(offset),
            bytes_transferred,
            total_size: response_total.or_else(|| {
                (status == reqwest::StatusCode::OK).then_some(bytes_transferred)
            }),
            version_id: actual_token.value.clone(),
            version_token: actual_token,
        })
    }

    async fn read_http_full(
        &self,
        raw_url: &str,
        headers: &[(String, String)],
        max_bytes: usize,
        version_token: &RemoteVersionToken,
        allow_loopback: bool,
    ) -> Result<RemoteReadResult, PreviewError> {
        let resp = self
            .send_http_following_redirects(
                reqwest::Method::GET,
                raw_url,
                headers,
                None,
                None,
                allow_loopback,
            )
            .await?;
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
        let last_mod = resp
            .headers()
            .get(reqwest::header::LAST_MODIFIED)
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
        let actual = RemoteVersionToken::from_http_headers(
            etag.as_deref(),
            last_mod.as_deref(),
            Some(bytes_transferred),
        );
        let resolved = if actual.is_strong() {
            actual
        } else {
            version_token.clone()
        };
        Ok(RemoteReadResult {
            data: buffer,
            offset: None,
            bytes_transferred,
            total_size: Some(bytes_transferred),
            version_id: resolved.value.clone(),
            version_token: resolved,
        })
    }

    async fn send_http_following_redirects(
        &self,
        method: reqwest::Method,
        raw_url: &str,
        headers: &[(String, String)],
        range: Option<&str>,
        if_match: Option<&str>,
        allow_loopback: bool,
    ) -> Result<reqwest::Response, PreviewError> {
        let mut current = validate_http_target(raw_url, allow_loopback)?;
        let initial_origin = (
            current.scheme().to_string(),
            current.host_str().unwrap_or_default().to_ascii_lowercase(),
            current.port_or_known_default(),
        );
        for _ in 0..=8 {
            let same_origin = (
                current.scheme().to_string(),
                current.host_str().unwrap_or_default().to_ascii_lowercase(),
                current.port_or_known_default(),
            ) == initial_origin;
            let mut req = self
                .client
                .request(method.clone(), current.clone())
                .header(reqwest::header::ACCEPT_ENCODING, "identity");
            if let Some(r) = range {
                req = req.header(reqwest::header::RANGE, r);
            }
            if let Some(im) = if_match {
                req = req.header(reqwest::header::IF_MATCH, im);
            }
            for (k, v) in headers {
                if !same_origin && k.eq_ignore_ascii_case("authorization") {
                    continue;
                }
                req = req.header(k.as_str(), v.as_str());
            }
            let resp = req
                .send()
                .await
                .map_err(|e| PreviewError::OfflineOrUnavailable(e.to_string()))?;
            let status = resp.status().as_u16();
            if (300..=399).contains(&status) {
                let loc = resp
                    .headers()
                    .get(reqwest::header::LOCATION)
                    .and_then(|v| v.to_str().ok())
                    .ok_or_else(|| {
                        PreviewError::OfflineOrUnavailable("redirect missing Location".into())
                    })?;
                let next = current
                    .join(loc)
                    .map_err(|e| PreviewError::OfflineOrUnavailable(e.to_string()))?;
                current = validate_http_target(next.as_str(), allow_loopback)?;
                continue;
            }
            return Ok(resp);
        }
        Err(PreviewError::OfflineOrUnavailable("too many redirects".into()))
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
        let joined = format!(
            "{}:/thumbnails/0/large/content",
            url.as_str().trim_end_matches('/')
        );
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

#[allow(clippy::too_many_arguments)]
fn build_metadata(
    size: Option<u64>,
    range_support: RangeSupportState,
    tail_read_supported: bool,
    efficiency_verified: bool,
    version_token: RemoteVersionToken,
    supports_provider_thumbnail: bool,
    is_evicted_placeholder: bool,
    provider_file_id: Option<String>,
    mime_type: Option<String>,
    modified: Option<DateTime<Utc>>,
    reason: Option<String>,
) -> RemoteFileMetadata {
    let version_id = version_token.value.clone();
    let capabilities = RemoteSourceCapabilities {
        exact_size: size,
        range_support,
        tail_read_supported,
        version_token: version_token.clone(),
        efficiency_verified,
        reason,
    };
    RemoteFileMetadata {
        size,
        range_support,
        supports_range: range_support == RangeSupportState::Confirmed,
        version_id,
        version_token,
        capabilities,
        supports_provider_thumbnail,
        is_evicted_placeholder,
        provider_file_id,
        mime_type,
        modified,
    }
}

fn with_capability(
    mut meta: RemoteFileMetadata,
    range_support: RangeSupportState,
    tail_read_supported: bool,
    efficiency_verified: bool,
    reason: Option<String>,
) -> RemoteFileMetadata {
    meta.range_support = range_support;
    meta.supports_range = range_support == RangeSupportState::Confirmed;
    meta.capabilities = RemoteSourceCapabilities {
        exact_size: meta.size,
        range_support,
        tail_read_supported,
        version_token: meta.version_token.clone(),
        efficiency_verified,
        reason,
    };
    meta
}

fn capability_key_for_target(target: &RemoteFileTarget) -> String {
    match target {
        RemoteFileTarget::Cloud {
            account_id,
            provider_id,
            remote_name,
            ..
        } => format!("cloud:{provider_id}:{account_id}:{remote_name}"),
        RemoteFileTarget::ICloud { account_id, .. } => format!("icloud:{account_id}"),
        RemoteFileTarget::Local {
            path, account_id, ..
        } => format!("local:{account_id}:{}", path.to_string_lossy()),
        RemoteFileTarget::Http {
            url, account_id, ..
        } => {
            if let Ok(parsed) = Url::parse(url) {
                let host = parsed.host_str().unwrap_or("unknown").to_ascii_lowercase();
                let port = parsed.port().map(|p| format!(":{p}")).unwrap_or_default();
                format!("http:{account_id}:{}://{host}{port}", parsed.scheme())
            } else {
                format!("http:{account_id}:{url}")
            }
        }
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
    validate_public_url(raw_url)
        .map_err(|e: HttpError| PreviewError::OfflineOrUnavailable(e.to_string()))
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
    if let Ok(mod_sys) = sym_meta.modified() {
        if let Ok(dur) = mod_sys.duration_since(SystemTime::UNIX_EPOCH) {
            version_parts.push(format!("m={}.{}", dur.as_secs(), dur.subsec_nanos()));
        }
    } else if let Some(mod_time) = modified {
        version_parts.push(format!("m={}", mod_time.timestamp_millis()));
    }
    if let Some(s) = size {
        version_parts.push(format!("s={s}"));
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        version_parts.push(format!("i={}", sym_meta.ino()));
    }
    let version_str = if version_parts.is_empty() {
        "local".to_string()
    } else {
        version_parts.join(";")
    };
    let version_token = RemoteVersionToken::local_inode_mtime(&version_str);
    let range_support = if is_evicted_placeholder {
        RangeSupportState::Unsupported
    } else {
        RangeSupportState::Confirmed
    };
    let reason = is_evicted_placeholder
        .then(|| "This iCloud Drive file is stored only in the cloud and requires download first.".into());

    Ok(build_metadata(
        size,
        range_support,
        !is_evicted_placeholder,
        !is_evicted_placeholder,
        version_token,
        false,
        is_evicted_placeholder,
        None,
        None,
        modified,
        reason,
    ))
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
    (attrs
        & (FILE_ATTRIBUTE_OFFLINE
            | FILE_ATTRIBUTE_RECALL_ON_OPEN
            | FILE_ATTRIBUTE_RECALL_ON_DATA_ACCESS))
        != 0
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

    #[tokio::test]
    async fn stage5_capability_probe_verifies_start_mid_end_weak_etag_and_same_size_replacement() {
        let payload: Vec<u8> = (0..4096usize).map(|i| (i.wrapping_mul(37) & 0xFF) as u8).collect();
        let bytes_sent = Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let version_flag = Arc::new(std::sync::atomic::AtomicU8::new(1));
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();

        let payload_srv = payload.clone();
        let sent_srv = Arc::clone(&bytes_sent);
        let ver_srv = Arc::clone(&version_flag);

        let server = tokio::spawn(async move {
            loop {
                let Ok((mut socket, _)) = listener.accept().await else {
                    break;
                };
                let p = payload_srv.clone();
                let s = Arc::clone(&sent_srv);
                let v = Arc::clone(&ver_srv);
                tokio::spawn(async move {
                    let mut req_buf = [0u8; 4096];
                    let Ok(n) = socket.read(&mut req_buf).await else { return };
                    if n == 0 { return; }
                    let req = String::from_utf8_lossy(&req_buf[..n]);
                    let first_line = req.lines().next().unwrap_or("");
                    let etag = if v.load(std::sync::atomic::Ordering::SeqCst) == 1 {
                        "\"strong-v1\""
                    } else {
                        "\"strong-v2\""
                    };

                    if first_line.contains("/weak") {
                        let resp = "HTTP/1.1 200 OK\r\nContent-Length: 4096\r\nAccept-Ranges: bytes\r\nETag: W/\"weak-1\"\r\nConnection: close\r\n\r\n";
                        let _ = socket.write_all(resp.as_bytes()).await;
                        return;
                    }
                    if first_line.contains("/bad-cr") {
                        if first_line.starts_with("HEAD ") {
                            let resp = "HTTP/1.1 200 OK\r\nContent-Length: 4096\r\nAccept-Ranges: bytes\r\nETag: \"badcr\"\r\nConnection: close\r\n\r\n";
                            let _ = socket.write_all(resp.as_bytes()).await;
                        } else {
                            let resp = "HTTP/1.1 206 Partial Content\r\nContent-Length: 1\r\nContent-Range: bytes 0-0/4096\r\nETag: \"badcr\"\r\nConnection: close\r\n\r\nX";
                            let _ = socket.write_all(resp.as_bytes()).await;
                        }
                        return;
                    }
                    if first_line.contains("/truncated") {
                        let resp = "HTTP/1.1 206 Partial Content\r\nContent-Length: 100\r\nContent-Range: bytes 0-99/4096\r\nETag: \"trunc\"\r\nConnection: close\r\n\r\nSHORT";
                        let _ = socket.write_all(resp.as_bytes()).await;
                        return;
                    }

                    if first_line.starts_with("HEAD ") {
                        let resp = format!("HTTP/1.1 200 OK\r\nContent-Length: {}\r\nAccept-Ranges: bytes\r\nETag: {etag}\r\nConnection: close\r\n\r\n", p.len());
                        let _ = socket.write_all(resp.as_bytes()).await;
                        return;
                    }

                    if let Some(range_line) = req.lines().find(|l| l.to_ascii_lowercase().starts_with("range:")) {
                        let range_val = range_line.split_once(':').unwrap().1.trim().trim_start_matches("bytes=");
                        if let Some((a, b)) = range_val.split_once('-') {
                            let start: usize = a.parse().unwrap_or(0);
                            let end: usize = b.parse().unwrap_or(p.len() - 1).min(p.len() - 1);
                            let slice = &p[start..=end];
                            let resp = format!(
                                "HTTP/1.1 206 Partial Content\r\nContent-Length: {}\r\nContent-Range: bytes {start}-{end}/{}\r\nETag: {etag}\r\nConnection: close\r\n\r\n",
                                slice.len(),
                                p.len()
                            );
                            let _ = socket.write_all(resp.as_bytes()).await;
                            let _ = socket.write_all(slice).await;
                            s.fetch_add(slice.len(), std::sync::atomic::Ordering::SeqCst);
                        }
                    }
                });
            }
        });

        let reader = RemoteFileReader::new(None);
        let good = RemoteFileTarget::Http {
            url: format!("http://{addr}/good.zip"),
            account_id: "test".into(),
            headers: vec![],
            allow_loopback_for_testing: true,
        };
        let meta = reader.probe_archive_capabilities(&good).await.unwrap();
        assert!(meta.capabilities.supports_selective_archive_read());

        // Start, middle, end reads with expected version check
        let s = reader.read_range_verified(&good, 0, 64, 1024, false, Some(&meta.version_token), meta.size, true).await.unwrap();
        let m = reader.read_range_verified(&good, 2000, 128, 1024, false, Some(&meta.version_token), meta.size, true).await.unwrap();
        let e = reader.read_range_verified(&good, 4000, 96, 1024, false, Some(&meta.version_token), meta.size, true).await.unwrap();
        assert_eq!(s.data, &payload[0..64]);
        assert_eq!(m.data, &payload[2000..2128]);
        assert_eq!(e.data, &payload[4000..4096]);
        // Only 1 (probe) + 64 + 128 + 96 = 289 bytes transferred from 4096-byte file!
        assert_eq!(bytes_sent.load(std::sync::atomic::Ordering::SeqCst), 289);

        // Same-size file replacement updates strong ETag -> immediately triggers VersionMismatch
        version_flag.store(2, std::sync::atomic::Ordering::SeqCst);
        let err = reader.read_range_verified(&good, 0, 16, 1024, false, Some(&meta.version_token), meta.size, true).await.unwrap_err();
        assert!(matches!(err, PreviewError::VersionMismatch { .. }));

        // Weak ETag fails selective archive gate
        let weak = RemoteFileTarget::Http {
            url: format!("http://{addr}/weak"),
            account_id: "test-weak".into(),
            headers: vec![],
            allow_loopback_for_testing: true,
        };
        let weak_meta = reader.probe_archive_capabilities(&weak).await.unwrap();
        assert!(!weak_meta.capabilities.supports_selective_archive_read());

        // Mismatched Content-Range fails selective archive gate
        let bad_cr = RemoteFileTarget::Http {
            url: format!("http://{addr}/bad-cr"),
            account_id: "test-badcr".into(),
            headers: vec![],
            allow_loopback_for_testing: true,
        };
        let badcr_meta = reader.probe_archive_capabilities(&bad_cr).await.unwrap();
        assert!(!badcr_meta.capabilities.supports_selective_archive_read());

        // Truncated body fails with TruncatedResponse
        let trunc = RemoteFileTarget::Http {
            url: format!("http://{addr}/truncated"),
            account_id: "test-trunc".into(),
            headers: vec![],
            allow_loopback_for_testing: true,
        };
        let trunc_err = reader.read_range_verified(&trunc, 0, 100, 1024, false, None, None, true).await.unwrap_err();
        assert!(matches!(trunc_err, PreviewError::TruncatedResponse { .. }));

        server.abort();
    }
}
