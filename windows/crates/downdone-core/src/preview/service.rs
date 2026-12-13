use crate::archive::{
    ArchiveEntry, ArchiveError, ArchiveExtractionEngine, ArchiveIndex, STREAM_BUFFER_BYTES,
};
use super::{
    cache::{PreviewCache, PreviewCacheStats, PreviewCacheVariant},
    decoder::{EmbeddedThumbnailExtractor, ImagePreviewDecoder},
    reader::RemoteFileReader,
    PreviewError, PreviewFormat, PreviewMediaKind, PreviewSourceTier, RemoteFileTarget,
    MAX_AUTO_IMAGE_BYTES, MAX_AUTO_PDF_BYTES, MAX_CONCURRENT_REQUESTS, MAX_PREVIEW_DIMENSION,
    PARTIAL_READ_BUDGET_BYTES,
};
use std::{
    collections::HashMap,
    sync::{
        atomic::{AtomicU64, Ordering},
        Arc,
    },
};
use tokio::sync::{Mutex, Semaphore};
use tokio_util::sync::CancellationToken;

pub const MAX_CONFIRMED_PREVIEW_BYTES: u64 = 500 * 1024 * 1024;

#[derive(Debug, Clone)]
pub struct ArchivePreviewContext {
    pub archive_index: ArchiveIndex,
    pub entry: ArchiveEntry,
    pub archive_target: RemoteFileTarget,
}

#[derive(Debug, Clone)]
pub struct PreviewOpenRequest {
    pub id: String,
    pub name: String,
    pub format: PreviewFormat,
    pub target: RemoteFileTarget,
    pub force_download: bool,
    pub archive_context: Option<ArchivePreviewContext>,
}

#[derive(Debug, Clone)]
pub enum PreviewOpenOutcome {
    Loaded(PreviewLoadedPayload),
    NeedsConfirmation {
        size: Option<u64>,
        limit: u64,
        is_evicted_placeholder: bool,
    },
}

#[derive(Debug, Clone)]
pub struct PreviewLoadedPayload {
    pub data: Vec<u8>,
    pub format: PreviewFormat,
    pub mime_type: String,
    pub original_width: Option<u32>,
    pub original_height: Option<u32>,
    pub original_size: Option<u64>,
    pub bytes_transferred: u64,
    pub source_tier: PreviewSourceTier,
    pub page_count: Option<u32>,
}

pub struct PreviewService {
    reader: Arc<RemoteFileReader>,
    cache: Arc<PreviewCache>,
    semaphore: Arc<Semaphore>,
    next_seq: AtomicU64,
    active_tokens: Mutex<HashMap<u64, CancellationToken>>,
}

impl PreviewService {
    pub fn new(reader: Arc<RemoteFileReader>, cache: Arc<PreviewCache>) -> Self {
        Self {
            reader,
            cache,
            semaphore: Arc::new(Semaphore::new(MAX_CONCURRENT_REQUESTS)),
            next_seq: AtomicU64::new(1),
            active_tokens: Mutex::new(HashMap::new()),
        }
    }

    pub fn cache(&self) -> &Arc<PreviewCache> {
        &self.cache
    }

    pub async fn cache_stats(&self) -> PreviewCacheStats {
        self.cache.stats().await
    }

    pub async fn clear_cache(&self) -> u64 {
        self.cache.clear_all().await
    }

    pub async fn clear_account_cache(&self, account_id: &str) -> u64 {
        self.cache.clear_account(account_id).await
    }

    pub async fn cancel_all(&self) {
        let mut guard = self.active_tokens.lock().await;
        for token in guard.values() {
            token.cancel();
        }
        guard.clear();
    }

    pub async fn open(
        &self,
        request: PreviewOpenRequest,
    ) -> Result<PreviewOpenOutcome, PreviewError> {
        let seq = self.next_seq.fetch_add(1, Ordering::SeqCst);
        let token = CancellationToken::new();
        {
            let mut guard = self.active_tokens.lock().await;
            for existing in guard.values() {
                existing.cancel();
            }
            guard.clear();
            guard.insert(seq, token.clone());
        }

        let res = tokio::select! {
            biased;
            _ = token.cancelled() => Err(PreviewError::Cancelled),
            out = self.fetch_and_decode(request) => out,
        };

        self.active_tokens.lock().await.remove(&seq);
        res
    }

    pub async fn prefetch_small_thumbnails(&self, requests: Vec<PreviewOpenRequest>) {
        for req in requests {
            if req.format.kind() == PreviewMediaKind::Pdf || req.archive_context.is_some() {
                continue;
            }
            let reader = Arc::clone(&self.reader);
            let cache = Arc::clone(&self.cache);
            let semaphore = Arc::clone(&self.semaphore);
            tokio::spawn(async move {
                let Ok(_permit) = semaphore.acquire().await else {
                    return;
                };
                let _ = Self::prefetch_single(&req, &reader, &cache).await;
            });
        }
    }

    async fn fetch_and_decode(
        &self,
        req: PreviewOpenRequest,
    ) -> Result<PreviewOpenOutcome, PreviewError> {
        let _permit = self
            .semaphore
            .acquire()
            .await
            .map_err(|_| PreviewError::Cancelled)?;

        if let Some(ctx) = req.archive_context.as_ref() {
            return self.fetch_archive_entry_and_decode(&req, ctx).await;
        }

        let target = &req.target;
        let meta = self.reader.stat(target).await?;
        let provider_key = target.provider_key();
        let account_key = target.account_key();
        let norm_path = target.normalized_path();
        let version_id = &meta.version_id;

        if req.format.kind() == PreviewMediaKind::Pdf {
            if let Some(hit) = self
                .cache
                .get(
                    provider_key,
                    account_key,
                    &norm_path,
                    version_id,
                    PreviewCacheVariant::Pdf,
                )
                .await
            {
                return Ok(PreviewOpenOutcome::Loaded(PreviewLoadedPayload {
                    data: hit.data,
                    format: PreviewFormat::Pdf,
                    mime_type: hit.mime_type,
                    original_width: hit.width,
                    original_height: hit.height,
                    original_size: hit.original_size.or(meta.size),
                    bytes_transferred: 0,
                    source_tier: PreviewSourceTier::Cache,
                    page_count: hit.page_count,
                }));
            }
        } else {
            let cached = self
                .cache
                .get(
                    provider_key,
                    account_key,
                    &norm_path,
                    version_id,
                    PreviewCacheVariant::Screen,
                )
                .await;
            let cached = match cached {
                Some(hit) => Some(hit),
                None if !req.force_download => {
                    self.cache
                        .get(
                            provider_key,
                            account_key,
                            &norm_path,
                            version_id,
                            PreviewCacheVariant::Thumbnail,
                        )
                        .await
                }
                None => None,
            };
            if let Some(hit) = cached {
                return Ok(PreviewOpenOutcome::Loaded(PreviewLoadedPayload {
                    data: hit.data,
                    format: req.format,
                    mime_type: hit.mime_type,
                    original_width: hit.width,
                    original_height: hit.height,
                    original_size: hit.original_size.or(meta.size),
                    bytes_transferred: 0,
                    source_tier: PreviewSourceTier::Cache,
                    page_count: None,
                }));
            }
        }

        if meta.is_evicted_placeholder && !req.force_download {
            if let Some(size) = meta.size {
                if size > req.format.max_auto_load_bytes() {
                    return Ok(PreviewOpenOutcome::NeedsConfirmation {
                        size: Some(size),
                        limit: req.format.max_auto_load_bytes(),
                        is_evicted_placeholder: true,
                    });
                }
            }
        }

        if req.format.kind() == PreviewMediaKind::Pdf {
            let limit = if req.force_download {
                MAX_CONFIRMED_PREVIEW_BYTES
            } else {
                MAX_AUTO_PDF_BYTES
            };
            match self
                .reader
                .read_full(target, limit, Some(&meta), req.force_download)
                .await
            {
                Ok(res) => {
                    if !PreviewFormat::is_actual_format_safe(&res.data, PreviewMediaKind::Pdf) {
                        return Err(PreviewError::CorruptedFile(
                            "file does not contain a valid PDF document".into(),
                        ));
                    }
                    self.cache
                        .put(
                            &res.data,
                            provider_key,
                            account_key,
                            &norm_path,
                            version_id,
                            PreviewCacheVariant::Pdf,
                            None,
                            None,
                            "application/pdf",
                            PreviewSourceTier::FullDownload,
                            res.total_size.or(meta.size),
                            res.bytes_transferred,
                            None,
                        )
                        .await;
                    return Ok(PreviewOpenOutcome::Loaded(PreviewLoadedPayload {
                        data: res.data,
                        format: PreviewFormat::Pdf,
                        mime_type: "application/pdf".into(),
                        original_width: None,
                        original_height: None,
                        original_size: res.total_size.or(meta.size),
                        bytes_transferred: res.bytes_transferred,
                        source_tier: PreviewSourceTier::FullDownload,
                        page_count: None,
                    }));
                }
                Err(PreviewError::FileTooLarge { size, limit }) => {
                    return Ok(PreviewOpenOutcome::NeedsConfirmation {
                        size: Some(size),
                        limit,
                        is_evicted_placeholder: meta.is_evicted_placeholder,
                    });
                }
                Err(PreviewError::EvictedPlaceholder { size }) => {
                    return Ok(PreviewOpenOutcome::NeedsConfirmation {
                        size,
                        limit: MAX_AUTO_PDF_BYTES,
                        is_evicted_placeholder: true,
                    });
                }
                Err(e) => return Err(e),
            }
        }

        // Tier 1: Cloud provider thumbnail
        if !req.force_download && target.supports_provider_thumbnail() {
            if let Some(thumb) = self
                .reader
                .fetch_provider_thumbnail(target, Some(&meta), MAX_PREVIEW_DIMENSION)
                .await
            {
                let transferred = thumb.len() as u64;
                if let Ok(decoded) = ImagePreviewDecoder::decode_async(
                    thumb,
                    PreviewMediaKind::Image,
                    MAX_PREVIEW_DIMENSION,
                )
                .await
                {
                    self.cache
                        .put(
                            &decoded.encoded_data,
                            provider_key,
                            account_key,
                            &norm_path,
                            version_id,
                            PreviewCacheVariant::Thumbnail,
                            Some(decoded.original_width),
                            Some(decoded.original_height),
                            &decoded.mime_type,
                            PreviewSourceTier::ProviderThumbnail,
                            meta.size,
                            transferred,
                            None,
                        )
                        .await;
                    return Ok(PreviewOpenOutcome::Loaded(PreviewLoadedPayload {
                        data: decoded.encoded_data,
                        format: req.format,
                        mime_type: decoded.mime_type,
                        original_width: Some(decoded.original_width),
                        original_height: Some(decoded.original_height),
                        original_size: meta.size,
                        bytes_transferred: transferred,
                        source_tier: PreviewSourceTier::ProviderThumbnail,
                        page_count: None,
                    }));
                }
            }
        }

        // Tier 2 & 3: Bounded partial read (512 KiB)
        if !req.force_download && meta.supports_range && !meta.is_evicted_placeholder {
            let desired = meta
                .size
                .map(|s| usize::try_from(s.min(PARTIAL_READ_BUDGET_BYTES as u64)).unwrap_or(PARTIAL_READ_BUDGET_BYTES).max(1))
                .unwrap_or(PARTIAL_READ_BUDGET_BYTES);
            if let Ok(partial) = self
                .reader
                .read_range(target, 0, desired, PARTIAL_READ_BUDGET_BYTES, false)
                .await
            {
                let is_complete = meta
                    .size
                    .is_some_and(|s| (partial.data.len() as u64) >= s);
                if is_complete {
                    if let Ok(decoded) = ImagePreviewDecoder::decode_async(
                        partial.data,
                        req.format.kind(),
                        MAX_PREVIEW_DIMENSION,
                    )
                    .await
                    {
                        self.cache
                            .put(
                                &decoded.encoded_data,
                                provider_key,
                                account_key,
                                &norm_path,
                                version_id,
                                PreviewCacheVariant::Screen,
                                Some(decoded.original_width),
                                Some(decoded.original_height),
                                &decoded.mime_type,
                                PreviewSourceTier::PartialRead,
                                meta.size,
                                partial.bytes_transferred,
                                None,
                            )
                            .await;
                        return Ok(PreviewOpenOutcome::Loaded(PreviewLoadedPayload {
                            data: decoded.encoded_data,
                            format: req.format,
                            mime_type: decoded.mime_type,
                            original_width: Some(decoded.original_width),
                            original_height: Some(decoded.original_height),
                            original_size: meta.size,
                            bytes_transferred: partial.bytes_transferred,
                            source_tier: PreviewSourceTier::PartialRead,
                            page_count: None,
                        }));
                    }
                } else if let Some(embedded) = EmbeddedThumbnailExtractor::extract_jpeg(&partial.data) {
                    if let Ok(decoded) = ImagePreviewDecoder::decode_async(
                        embedded,
                        PreviewMediaKind::Image,
                        MAX_PREVIEW_DIMENSION,
                    )
                    .await
                    {
                        self.cache
                            .put(
                                &decoded.encoded_data,
                                provider_key,
                                account_key,
                                &norm_path,
                                version_id,
                                PreviewCacheVariant::Thumbnail,
                                Some(decoded.original_width),
                                Some(decoded.original_height),
                                &decoded.mime_type,
                                PreviewSourceTier::EmbeddedThumbnail,
                                meta.size,
                                partial.bytes_transferred,
                                None,
                            )
                            .await;
                        return Ok(PreviewOpenOutcome::Loaded(PreviewLoadedPayload {
                            data: decoded.encoded_data,
                            format: req.format,
                            mime_type: decoded.mime_type,
                            original_width: Some(decoded.original_width),
                            original_height: Some(decoded.original_height),
                            original_size: meta.size,
                            bytes_transferred: partial.bytes_transferred,
                            source_tier: PreviewSourceTier::EmbeddedThumbnail,
                            page_count: None,
                        }));
                    }
                }
            }
        }

        // Tier 4: Full original bounded read
        let limit = if req.force_download {
            MAX_CONFIRMED_PREVIEW_BYTES
        } else {
            MAX_AUTO_IMAGE_BYTES
        };
        let full = match self
            .reader
            .read_full(target, limit, Some(&meta), req.force_download)
            .await
        {
            Ok(res) => res,
            Err(PreviewError::FileTooLarge { size, limit }) => {
                return Ok(PreviewOpenOutcome::NeedsConfirmation {
                    size: Some(size),
                    limit,
                    is_evicted_placeholder: meta.is_evicted_placeholder,
                });
            }
            Err(PreviewError::EvictedPlaceholder { size }) => {
                return Ok(PreviewOpenOutcome::NeedsConfirmation {
                    size,
                    limit: MAX_AUTO_IMAGE_BYTES,
                    is_evicted_placeholder: true,
                });
            }
            Err(e) => return Err(e),
        };

        let decoded =
            ImagePreviewDecoder::decode_async(full.data, req.format.kind(), MAX_PREVIEW_DIMENSION)
                .await?;
        let source_tier = match target {
            RemoteFileTarget::Local { .. } => PreviewSourceTier::LocalDirect,
            _ => PreviewSourceTier::FullDownload,
        };
        self.cache
            .put(
                &decoded.encoded_data,
                provider_key,
                account_key,
                &norm_path,
                version_id,
                PreviewCacheVariant::Screen,
                Some(decoded.original_width),
                Some(decoded.original_height),
                &decoded.mime_type,
                source_tier,
                full.total_size.or(meta.size),
                full.bytes_transferred,
                None,
            )
            .await;

        Ok(PreviewOpenOutcome::Loaded(PreviewLoadedPayload {
            data: decoded.encoded_data,
            format: req.format,
            mime_type: decoded.mime_type,
            original_width: Some(decoded.original_width),
            original_height: Some(decoded.original_height),
            original_size: full.total_size.or(meta.size),
            bytes_transferred: full.bytes_transferred,
            source_tier,
            page_count: None,
        }))
    }

    async fn fetch_archive_entry_and_decode(
        &self,
        req: &PreviewOpenRequest,
        ctx: &ArchivePreviewContext,
    ) -> Result<PreviewOpenOutcome, PreviewError> {
        let entry = &ctx.entry;
        let archive_target = &ctx.archive_target;
        let provider_key = archive_target.provider_key();
        let account_key = archive_target.account_key();
        let cache_path = format!("{}#entry:{}", archive_target.normalized_path(), entry.id);
        let version_id = &ctx.archive_index.version_token.value;
        let is_pdf = req.format.kind() == PreviewMediaKind::Pdf;
        let variant = if is_pdf {
            PreviewCacheVariant::Pdf
        } else {
            PreviewCacheVariant::Screen
        };

        if let Some(hit) = self
            .cache
            .get(provider_key, account_key, &cache_path, version_id, variant)
            .await
        {
            return Ok(PreviewOpenOutcome::Loaded(PreviewLoadedPayload {
                data: hit.data,
                format: req.format,
                mime_type: hit.mime_type,
                original_width: hit.width,
                original_height: hit.height,
                original_size: hit.original_size.or(Some(entry.uncompressed_size)),
                bytes_transferred: 0,
                source_tier: PreviewSourceTier::Cache,
                page_count: hit.page_count,
            }));
        }

        let auto_limit = req.format.max_auto_load_bytes();
        let guarded_size = entry.compressed_size.max(entry.uncompressed_size);
        if !req.force_download && guarded_size > auto_limit {
            return Ok(PreviewOpenOutcome::NeedsConfirmation {
                size: Some(guarded_size),
                limit: auto_limit,
                is_evicted_placeholder: false,
            });
        }
        let max_cap = if req.force_download {
            MAX_CONFIRMED_PREVIEW_BYTES
        } else {
            auto_limit
        };
        if guarded_size > max_cap {
            return Err(PreviewError::FileTooLarge {
                size: guarded_size,
                limit: max_cap,
            });
        }

        let extractor = ArchiveExtractionEngine::with_limits(
            Arc::clone(&self.reader),
            max_cap,
            STREAM_BUFFER_BYTES,
        );
        let (entry_bytes, transferred) = extractor
            .extract_entry_bytes(
                archive_target,
                &ctx.archive_index,
                entry,
                max_cap,
                None,
                None,
            )
            .await
            .map_err(|err| match err {
                ArchiveError::VersionMismatch { expected, actual } => {
                    PreviewError::VersionMismatch { expected, actual }
                }
                ArchiveError::AuthorizationRequired(s) => PreviewError::AuthorizationRequired(s),
                ArchiveError::OfflineOrUnavailable(s) => PreviewError::OfflineOrUnavailable(s),
                ArchiveError::Cancelled => PreviewError::Cancelled,
                ArchiveError::ZipBombDetected { actual, .. } => PreviewError::FileTooLarge {
                    size: actual,
                    limit: max_cap,
                },
                other => PreviewError::CorruptedFile(other.to_string()),
            })?;

        if is_pdf {
            if !PreviewFormat::is_actual_format_safe(&entry_bytes, PreviewMediaKind::Pdf) {
                return Err(PreviewError::CorruptedFile(
                    "archive entry does not contain a valid PDF document".into(),
                ));
            }
            self.cache
                .put(
                    &entry_bytes,
                    provider_key,
                    account_key,
                    &cache_path,
                    version_id,
                    PreviewCacheVariant::Pdf,
                    None,
                    None,
                    "application/pdf",
                    PreviewSourceTier::FullDownload,
                    Some(entry.uncompressed_size),
                    transferred,
                    None,
                )
                .await;
            return Ok(PreviewOpenOutcome::Loaded(PreviewLoadedPayload {
                data: entry_bytes,
                format: PreviewFormat::Pdf,
                mime_type: "application/pdf".into(),
                original_width: None,
                original_height: None,
                original_size: Some(entry.uncompressed_size),
                bytes_transferred: transferred,
                source_tier: PreviewSourceTier::FullDownload,
                page_count: None,
            }));
        }

        let decoded = ImagePreviewDecoder::decode_async(
            entry_bytes,
            req.format.kind(),
            MAX_PREVIEW_DIMENSION,
        )
        .await?;
        self.cache
            .put(
                &decoded.encoded_data,
                provider_key,
                account_key,
                &cache_path,
                version_id,
                PreviewCacheVariant::Screen,
                Some(decoded.original_width),
                Some(decoded.original_height),
                &decoded.mime_type,
                PreviewSourceTier::FullDownload,
                Some(entry.uncompressed_size),
                transferred,
                None,
            )
            .await;

        Ok(PreviewOpenOutcome::Loaded(PreviewLoadedPayload {
            data: decoded.encoded_data,
            format: req.format,
            mime_type: decoded.mime_type,
            original_width: Some(decoded.original_width),
            original_height: Some(decoded.original_height),
            original_size: Some(entry.uncompressed_size),
            bytes_transferred: transferred,
            source_tier: PreviewSourceTier::FullDownload,
            page_count: None,
        }))
    }

    async fn prefetch_single(
        req: &PreviewOpenRequest,
        reader: &RemoteFileReader,
        cache: &PreviewCache,
    ) -> Result<(), PreviewError> {
        let target = &req.target;
        let meta = reader.stat(target).await?;
        let provider_key = target.provider_key();
        let account_key = target.account_key();
        let norm_path = target.normalized_path();
        let version_id = &meta.version_id;

        if cache
            .get(
                provider_key,
                account_key,
                &norm_path,
                version_id,
                PreviewCacheVariant::Thumbnail,
            )
            .await
            .is_some()
            || cache
                .get(
                    provider_key,
                    account_key,
                    &norm_path,
                    version_id,
                    PreviewCacheVariant::Screen,
                )
                .await
                .is_some()
        {
            return Ok(());
        }

        if target.supports_provider_thumbnail() {
            if let Some(thumb) = reader
                .fetch_provider_thumbnail(target, Some(&meta), MAX_PREVIEW_DIMENSION)
                .await
            {
                let transferred = thumb.len() as u64;
                if let Ok(decoded) = ImagePreviewDecoder::decode_async(
                    thumb,
                    PreviewMediaKind::Image,
                    MAX_PREVIEW_DIMENSION,
                )
                .await
                {
                    cache
                        .put(
                            &decoded.encoded_data,
                            provider_key,
                            account_key,
                            &norm_path,
                            version_id,
                            PreviewCacheVariant::Thumbnail,
                            Some(decoded.original_width),
                            Some(decoded.original_height),
                            &decoded.mime_type,
                            PreviewSourceTier::ProviderThumbnail,
                            meta.size,
                            transferred,
                            None,
                        )
                        .await;
                    return Ok(());
                }
            }
        }

        if meta.supports_range && !meta.is_evicted_placeholder {
            let desired = meta
                .size
                .map(|s| usize::try_from(s.min(PARTIAL_READ_BUDGET_BYTES as u64)).unwrap_or(PARTIAL_READ_BUDGET_BYTES).max(1))
                .unwrap_or(PARTIAL_READ_BUDGET_BYTES);
            if let Ok(partial) = reader
                .read_range(target, 0, desired, PARTIAL_READ_BUDGET_BYTES, false)
                .await
            {
                let candidate = if meta.size.is_some_and(|s| (partial.data.len() as u64) >= s) {
                    Some(partial.data)
                } else {
                    EmbeddedThumbnailExtractor::extract_jpeg(&partial.data)
                };
                if let Some(candidate_data) = candidate {
                    if let Ok(decoded) = ImagePreviewDecoder::decode_async(
                        candidate_data,
                        req.format.kind(),
                        MAX_PREVIEW_DIMENSION,
                    )
                    .await
                    {
                        cache
                            .put(
                                &decoded.encoded_data,
                                provider_key,
                                account_key,
                                &norm_path,
                                version_id,
                                PreviewCacheVariant::Thumbnail,
                                Some(decoded.original_width),
                                Some(decoded.original_height),
                                &decoded.mime_type,
                                PreviewSourceTier::EmbeddedThumbnail,
                                meta.size,
                                partial.bytes_transferred,
                                None,
                            )
                            .await;
                    }
                }
            }
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use image::{codecs::jpeg::JpegEncoder, ImageBuffer, ImageEncoder, Rgb};

    fn make_jpeg_with_orientation(w: u32, h: u32, orientation: u16) -> Vec<u8> {
        let img = ImageBuffer::from_fn(w, h, |x, y| {
            Rgb([(x % 255) as u8, (y % 255) as u8, 128])
        });
        let mut raw_jpeg = Vec::new();
        ImageEncoder::write_image(
            JpegEncoder::new_with_quality(&mut raw_jpeg, 85),
            img.as_raw(),
            w,
            h,
            image::ExtendedColorType::Rgb8,
        )
        .unwrap();
        // Build minimal APP1 Exif header with TIFF IFD0 orientation tag (0x0112)
        let mut app1 = Vec::new();
        app1.extend_from_slice(&[0xFF, 0xE1]);
        let payload_len = 2 + 6 + 8 + 2 + 12 + 4;
        app1.extend_from_slice(&(payload_len as u16).to_be_bytes());
        app1.extend_from_slice(b"Exif\0\0");
        app1.extend_from_slice(&[0x4D, 0x4D, 0x00, 0x2A, 0x00, 0x00, 0x00, 0x08]); // MM TIFF
        app1.extend_from_slice(&1u16.to_be_bytes()); // 1 IFD entry
        app1.extend_from_slice(&0x0112u16.to_be_bytes()); // Orientation
        app1.extend_from_slice(&3u16.to_be_bytes()); // SHORT
        app1.extend_from_slice(&1u32.to_be_bytes()); // count
        app1.extend_from_slice(&orientation.to_be_bytes());
        app1.extend_from_slice(&[0x00, 0x00]);
        app1.extend_from_slice(&0u32.to_be_bytes());

        let mut out = Vec::with_capacity(raw_jpeg.len() + app1.len());
        out.extend_from_slice(&raw_jpeg[0..2]); // SOI
        out.extend_from_slice(&app1);
        out.extend_from_slice(&raw_jpeg[2..]);
        out
    }

    #[test]
    fn decoder_applies_exif_orientation_caps_2560px_and_rejects_corrupted() {
        let oriented = make_jpeg_with_orientation(3000, 1200, 6);
        let decoded = ImagePreviewDecoder::decode(&oriented, PreviewMediaKind::Image, 2560).unwrap();
        // Orientation 6 rotates 90 degrees -> width=1200, height=3000 before cap
        assert_eq!(decoded.original_width, 1200);
        assert_eq!(decoded.original_height, 3000);
        assert!(decoded.display_height <= 2560);
        assert!(decoded.display_width <= 2560);

        let bad = b"<html>404 not found</html>";
        assert!(ImagePreviewDecoder::decode(bad, PreviewMediaKind::Image, 2560).is_err());
    }

    #[test]
    fn decoder_handles_gif_tiff_heic_fallback_and_raw_embedded_thumbnail() {
        let img = image::DynamicImage::ImageRgb8(ImageBuffer::from_fn(80, 60, |x, y| {
            Rgb([x as u8, y as u8, 200])
        }));
        let mut gif_bytes = Vec::new();
        img.write_to(&mut std::io::Cursor::new(&mut gif_bytes), image::ImageFormat::Gif)
            .unwrap();
        let decoded_gif =
            ImagePreviewDecoder::decode(&gif_bytes, PreviewMediaKind::Image, 2560).unwrap();
        assert_eq!((decoded_gif.original_width, decoded_gif.original_height), (80, 60));

        let mut tiff_bytes = Vec::new();
        img.write_to(&mut std::io::Cursor::new(&mut tiff_bytes), image::ImageFormat::Tiff)
            .unwrap();
        let decoded_tiff =
            ImagePreviewDecoder::decode(&tiff_bytes, PreviewMediaKind::Image, 2560).unwrap();
        assert_eq!((decoded_tiff.original_width, decoded_tiff.original_height), (80, 60));

        // Synthetic CR2 RAW prefix with embedded 120x90 JPEG thumbnail
        let thumb = make_jpeg_with_orientation(120, 90, 1);
        let mut raw_blob = vec![0x49, 0x49, 0x2A, 0x00, 0x10, 0x00, 0x00, 0x00, b'C', b'R'];
        raw_blob.extend_from_slice(&[0u8; 64]);
        raw_blob.extend_from_slice(&thumb);
        let extracted = EmbeddedThumbnailExtractor::extract_jpeg(&raw_blob).unwrap();
        let decoded_raw =
            ImagePreviewDecoder::decode(&extracted, PreviewMediaKind::Image, 2560).unwrap();
        assert_eq!((decoded_raw.original_width, decoded_raw.original_height), (120, 90));

        // HEIC/HEIF graceful unsupported fallback when no system decoder is present
        let heic_header = b"\x00\x00\x00\x18ftypheic\x00\x00\x00\x00";
        assert!(matches!(
            ImagePreviewDecoder::decode(heic_header, PreviewMediaKind::Image, 2560),
            Err(PreviewError::UnsupportedFormat(_))
        ));
    }

    #[tokio::test]
    async fn preview_service_version_invalidation_50_photos_offline_and_cancel() {
        let dir = tempfile::tempdir().unwrap();
        let cache = Arc::new(PreviewCache::with_default_limit(dir.path().join("cache")));
        let reader = Arc::new(RemoteFileReader::new(None));
        let service = PreviewService::new(reader, Arc::clone(&cache));

        // 50 local photos + version invalidation check
        for i in 1..=50u32 {
            let path = dir.path().join(format!("p-{i}.jpg"));
            let jpeg = make_jpeg_with_orientation(90 + i, 80, 1);
            std::fs::write(&path, &jpeg).unwrap();
            if i == 1 || i == 50 {
                let req = PreviewOpenRequest {
                    id: format!("p-{i}"),
                    name: format!("p-{i}.jpg"),
                    format: PreviewFormat::Jpeg,
                    target: RemoteFileTarget::Local {
                        path,
                        account_id: "acc-ssd".into(),
                        known_size: Some(jpeg.len() as u64),
                        known_modified: None,
                    },
                    force_download: false,
                    archive_context: None,
                };
                let PreviewOpenOutcome::Loaded(loaded) = service.open(req).await.unwrap() else {
                    panic!("expected loaded");
                };
                assert_eq!(loaded.original_width, Some(90 + i));
            }
        }

        // Modify file -> version changes -> cache misses and decodes new dimensions
        let p1 = dir.path().join("p-1.jpg");
        tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        let new_jpeg = make_jpeg_with_orientation(250, 80, 1);
        std::fs::write(&p1, &new_jpeg).unwrap();
        let PreviewOpenOutcome::Loaded(updated) = service
            .open(PreviewOpenRequest {
                id: "p-1".into(),
                name: "p-1.jpg".into(),
                format: PreviewFormat::Jpeg,
                target: RemoteFileTarget::Local {
                    path: p1,
                    account_id: "acc-ssd".into(),
                    known_size: Some(new_jpeg.len() as u64),
                    known_modified: None,
                },
                force_download: false,
                archive_context: None,
            })
            .await
            .unwrap()
        else {
            panic!("expected updated");
        };
        assert_eq!(updated.original_width, Some(250));
        assert_ne!(updated.source_tier, PreviewSourceTier::Cache);

        // Missing/offline file error
        let missing = dir.path().join("offline.jpg");
        assert!(matches!(
            service
                .open(PreviewOpenRequest {
                    id: "off".into(),
                    name: "offline.jpg".into(),
                    format: PreviewFormat::Jpeg,
                    target: RemoteFileTarget::Local {
                        path: missing,
                        account_id: "acc-ssd".into(),
                        known_size: None,
                        known_modified: None,
                    },
                    force_download: false,
                    archive_context: None,
                })
                .await,
            Err(PreviewError::OfflineOrUnavailable(_))
        ));

        // 2 GB large file confirmation gate with zero auto-download
        let huge_pdf = dir.path().join("huge.pdf");
        let f = std::fs::File::create(&huge_pdf).unwrap();
        f.set_len(2 * 1024 * 1024 * 1024).unwrap();
        let outcome = service
            .open(PreviewOpenRequest {
                id: "huge-pdf".into(),
                name: "huge.pdf".into(),
                format: PreviewFormat::Pdf,
                target: RemoteFileTarget::Local {
                    path: huge_pdf,
                    account_id: "acc-ssd".into(),
                    known_size: Some(2 * 1024 * 1024 * 1024),
                    known_modified: None,
                },
                force_download: false,
                archive_context: None,
            })
            .await
            .unwrap();
        assert!(matches!(
            outcome,
            PreviewOpenOutcome::NeedsConfirmation {
                size: Some(s),
                ..
            } if s == 2 * 1024 * 1024 * 1024
        ));

        // Account cleanup & cancel_all
        service.cancel_all().await;
        assert!(cache.clear_account_sync("acc-ssd") > 0);
        assert_eq!(cache.stats().await.total_bytes, 0);
    }

    #[tokio::test]
    async fn preview_service_gates_large_files_and_caches_reopen() {
        let dir = tempfile::tempdir().unwrap();
        let img_path = dir.path().join("test.jpg");
        let jpeg = make_jpeg_with_orientation(200, 100, 1);
        std::fs::write(&img_path, &jpeg).unwrap();

        let cache = Arc::new(PreviewCache::with_default_limit(dir.path().join("cache")));
        let reader = Arc::new(RemoteFileReader::new(None));
        let service = PreviewService::new(reader, Arc::clone(&cache));

        let req = PreviewOpenRequest {
            id: "1".into(),
            name: "test.jpg".into(),
            format: PreviewFormat::Jpeg,
            target: RemoteFileTarget::Local {
                path: img_path,
                account_id: "local".into(),
                known_size: Some(jpeg.len() as u64),
                known_modified: None,
            },
            force_download: false,
            archive_context: None,
        };
        let first = service.open(req.clone()).await.unwrap();
        let PreviewOpenOutcome::Loaded(payload1) = first else {
            panic!("expected loaded");
        };
        assert_eq!(payload1.original_width, Some(200));
        assert!(payload1.bytes_transferred > 0);

        let second = service.open(req).await.unwrap();
        let PreviewOpenOutcome::Loaded(payload2) = second else {
            panic!("expected cache hit");
        };
        assert_eq!(payload2.source_tier, PreviewSourceTier::Cache);
        assert_eq!(payload2.bytes_transferred, 0);
    }

    #[tokio::test]
    async fn preview_service_handles_archive_entries_bounds_and_version_invalidation() {
        use crate::archive::{
            models::ArchiveFilenameEncoding,
            zip_reader::{ArchiveReader, ZipArchiveReader},
        };
        use flate2::{write::DeflateEncoder, Compression};
        use std::io::Write;

        fn build_zip(items: Vec<(&str, &[u8], u16)>) -> Vec<u8> {
            let mut out = Vec::new();
            let mut cd = Vec::new();
            let count = items.len() as u16;
            for (name, payload, method) in items {
                let lfh_off = out.len() as u32;
                let crc = crc32fast::hash(payload);
                let comp = if method == 8 {
                    let mut enc = DeflateEncoder::new(Vec::new(), Compression::default());
                    enc.write_all(payload).unwrap();
                    enc.finish().unwrap()
                } else {
                    payload.to_vec()
                };
                let nb = name.as_bytes();
                out.extend_from_slice(&0x0403_4B50u32.to_le_bytes());
                out.extend_from_slice(&20u16.to_le_bytes());
                out.extend_from_slice(&0x0800u16.to_le_bytes());
                out.extend_from_slice(&method.to_le_bytes());
                out.extend_from_slice(&0u32.to_le_bytes());
                out.extend_from_slice(&crc.to_le_bytes());
                out.extend_from_slice(&(comp.len() as u32).to_le_bytes());
                out.extend_from_slice(&(payload.len() as u32).to_le_bytes());
                out.extend_from_slice(&(nb.len() as u16).to_le_bytes());
                out.extend_from_slice(&0u16.to_le_bytes());
                out.extend_from_slice(nb);
                out.extend_from_slice(&comp);

                cd.extend_from_slice(&0x0201_4B50u32.to_le_bytes());
                cd.extend_from_slice(&0x031Eu16.to_le_bytes());
                cd.extend_from_slice(&20u16.to_le_bytes());
                cd.extend_from_slice(&0x0800u16.to_le_bytes());
                cd.extend_from_slice(&method.to_le_bytes());
                cd.extend_from_slice(&0u32.to_le_bytes());
                cd.extend_from_slice(&crc.to_le_bytes());
                cd.extend_from_slice(&(comp.len() as u32).to_le_bytes());
                cd.extend_from_slice(&(payload.len() as u32).to_le_bytes());
                cd.extend_from_slice(&(nb.len() as u16).to_le_bytes());
                cd.extend_from_slice(&0u16.to_le_bytes());
                cd.extend_from_slice(&0u16.to_le_bytes());
                cd.extend_from_slice(&0u16.to_le_bytes());
                cd.extend_from_slice(&0u16.to_le_bytes());
                cd.extend_from_slice(&0u32.to_le_bytes());
                cd.extend_from_slice(&lfh_off.to_le_bytes());
                cd.extend_from_slice(nb);
            }
            let cd_off = out.len() as u32;
            let cd_len = cd.len() as u32;
            out.extend_from_slice(&cd);
            out.extend_from_slice(&0x0605_4B50u32.to_le_bytes());
            out.extend_from_slice(&0u16.to_le_bytes());
            out.extend_from_slice(&0u16.to_le_bytes());
            out.extend_from_slice(&count.to_le_bytes());
            out.extend_from_slice(&count.to_le_bytes());
            out.extend_from_slice(&cd_len.to_le_bytes());
            out.extend_from_slice(&cd_off.to_le_bytes());
            out.extend_from_slice(&0u16.to_le_bytes());
            out
        }

        let dir = tempfile::tempdir().unwrap();
        let jpg_bytes = make_jpeg_with_orientation(180, 120, 1);
        let pdf_bytes = b"%PDF-1.4\n1 0 obj <<>> endobj\ntrailer <<>>\n%%EOF\n".to_vec();
        let zip_bytes = build_zip(vec![
            ("photos/shot.jpg", &jpg_bytes, 0),
            ("docs/manual.pdf", &pdf_bytes, 8),
        ]);
        let zip_path = dir.path().join("gallery.zip");
        std::fs::write(&zip_path, &zip_bytes).unwrap();

        let reader = Arc::new(RemoteFileReader::new(None));
        let cache = Arc::new(PreviewCache::with_default_limit(dir.path().join("cache")));
        let service = PreviewService::new(Arc::clone(&reader), Arc::clone(&cache));

        let target = RemoteFileTarget::Local {
            path: zip_path.clone(),
            account_id: "local-test".into(),
            known_size: Some(zip_bytes.len() as u64),
            known_modified: None,
        };
        let zip_reader = ZipArchiveReader::new(Arc::clone(&reader));
        let opened = zip_reader
            .open_index(&target, "gallery.zip", ArchiveFilenameEncoding::Auto, None)
            .await
            .unwrap();
        let jpg_entry = opened
            .index
            .entries
            .iter()
            .find(|e| e.path == "photos/shot.jpg")
            .unwrap()
            .clone();
        let pdf_entry = opened
            .index
            .entries
            .iter()
            .find(|e| e.path == "docs/manual.pdf")
            .unwrap()
            .clone();

        let jpg_req = PreviewOpenRequest {
            id: jpg_entry.id.clone(),
            name: jpg_entry.name.clone(),
            format: PreviewFormat::Jpeg,
            target: target.clone(),
            force_download: false,
            archive_context: Some(ArchivePreviewContext {
                archive_index: opened.index.clone(),
                entry: jpg_entry.clone(),
                archive_target: target.clone(),
            }),
        };

        let PreviewOpenOutcome::Loaded(first_jpg) = service.open(jpg_req.clone()).await.unwrap()
        else {
            panic!("expected loaded JPEG");
        };
        assert_eq!(first_jpg.original_width, Some(180));
        assert_eq!(first_jpg.source_tier, PreviewSourceTier::FullDownload);

        let PreviewOpenOutcome::Loaded(cached_jpg) = service.open(jpg_req).await.unwrap() else {
            panic!("expected cache hit");
        };
        assert_eq!(cached_jpg.source_tier, PreviewSourceTier::Cache);
        assert_eq!(cached_jpg.bytes_transferred, 0);

        let pdf_req = PreviewOpenRequest {
            id: pdf_entry.id.clone(),
            name: pdf_entry.name.clone(),
            format: PreviewFormat::Pdf,
            target: target.clone(),
            force_download: false,
            archive_context: Some(ArchivePreviewContext {
                archive_index: opened.index.clone(),
                entry: pdf_entry,
                archive_target: target.clone(),
            }),
        };
        let PreviewOpenOutcome::Loaded(loaded_pdf) = service.open(pdf_req).await.unwrap() else {
            panic!("expected loaded PDF");
        };
        assert_eq!(loaded_pdf.format, PreviewFormat::Pdf);

        let mut oversized = jpg_entry.clone();
        oversized.id = format!("{}#huge", jpg_entry.id);
        oversized.uncompressed_size = MAX_AUTO_IMAGE_BYTES + 1024;
        let PreviewOpenOutcome::NeedsConfirmation { limit, .. } = service
            .open(PreviewOpenRequest {
                id: oversized.id.clone(),
                name: "huge.jpg".into(),
                format: PreviewFormat::Jpeg,
                target: target.clone(),
                force_download: false,
                archive_context: Some(ArchivePreviewContext {
                    archive_index: opened.index.clone(),
                    entry: oversized,
                    archive_target: target.clone(),
                }),
            })
            .await
            .unwrap()
        else {
            panic!("expected confirmation gate");
        };
        assert_eq!(limit, MAX_AUTO_IMAGE_BYTES);

        tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        let jpg_v2 = make_jpeg_with_orientation(310, 120, 1);
        let zip_v2 = build_zip(vec![("photos/shot.jpg", &jpg_v2, 0)]);
        std::fs::write(&zip_path, &zip_v2).unwrap();
        let target_v2 = RemoteFileTarget::Local {
            path: zip_path,
            account_id: "local-test".into(),
            known_size: Some(zip_v2.len() as u64),
            known_modified: None,
        };
        let opened_v2 = zip_reader
            .open_index(&target_v2, "gallery.zip", ArchiveFilenameEncoding::Auto, None)
            .await
            .unwrap();
        let entry_v2 = opened_v2
            .index
            .entries
            .iter()
            .find(|e| e.path == "photos/shot.jpg")
            .unwrap()
            .clone();
        let PreviewOpenOutcome::Loaded(reloaded) = service
            .open(PreviewOpenRequest {
                id: entry_v2.id.clone(),
                name: entry_v2.name.clone(),
                format: PreviewFormat::Jpeg,
                target: target_v2.clone(),
                force_download: false,
                archive_context: Some(ArchivePreviewContext {
                    archive_index: opened_v2.index,
                    entry: entry_v2,
                    archive_target: target_v2,
                }),
            })
            .await
            .unwrap()
        else {
            panic!("expected re-decoded JPEG after version change");
        };
        assert_eq!(reloaded.original_width, Some(310));
        assert_eq!(reloaded.source_tier, PreviewSourceTier::FullDownload);
    }
}
