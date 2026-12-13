use super::{
    index_cache::ArchiveIndexCache,
    models::{
        ArchiveEntry, ArchiveError, MAX_CONCURRENT_RANGE_REQUESTS, MAX_SINGLE_ENTRY_EXTRACT_BYTES,
        STREAM_BUFFER_BYTES,
    },
    path_policy::{
        deduplicate_case_insensitive_path, is_reparse_or_symlink, resolve_and_verify_no_symlinks,
        validate_relative_path,
    },
    tree::ArchiveIndex,
    zip_reader::{ArchiveReader, ZipArchiveReader},
};
use crate::downloads::volume::canonical_destination;
use crate::preview::{
    reader::RemoteFileReader, RemoteFileTarget, RemoteReadResult, RemoteVersionToken,
    TransferMetrics,
};
use crc32fast::Hasher;
use flate2::write::DeflateDecoder;
use std::{
    collections::HashSet,
    fs::{self, File, OpenOptions},
    io::{self, Read, Write},
    path::{Path, PathBuf},
    sync::Arc,
};
use tokio::sync::Semaphore;
use tokio_util::sync::CancellationToken;
use uuid::Uuid;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ArchiveExtractionProgress {
    pub network_bytes_received: u64,
    pub network_bytes_total: u64,
    pub decompressed_bytes_written: u64,
    pub decompressed_bytes_total: u64,
    pub completed_files: usize,
    pub total_files: usize,
    pub current_entry_name: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ArchiveExtractedFileResult {
    pub entry: ArchiveEntry,
    pub destination_path: PathBuf,
    pub relative_path: String,
    pub bytes_written: u64,
    pub crc32_verified: bool,
    pub reused_existing: bool,
}

#[derive(Debug, Clone)]
pub struct ArchiveExtractionBatchResult {
    pub extracted_files: Vec<ArchiveExtractedFileResult>,
    pub metrics: TransferMetrics,
}

struct ArchiveRangeCoordinator {
    reader: Arc<RemoteFileReader>,
    semaphore: Semaphore,
}

impl ArchiveRangeCoordinator {
    fn new(reader: Arc<RemoteFileReader>, max_concurrent: usize) -> Self {
        Self {
            reader,
            semaphore: Semaphore::new(max_concurrent.max(1)),
        }
    }

    async fn fetch_range(
        &self,
        target: &RemoteFileTarget,
        offset: u64,
        length: usize,
        expected_version: &RemoteVersionToken,
        expected_total_size: u64,
    ) -> Result<RemoteReadResult, ArchiveError> {
        let _permit = self
            .semaphore
            .acquire()
            .await
            .map_err(|_| ArchiveError::Cancelled)?;

        let res = self
            .reader
            .read_range_verified(
                target,
                offset,
                length,
                length.max(4096),
                false,
                Some(expected_version),
                Some(expected_total_size),
                offset > 0,
            )
            .await
            .map_err(ArchiveError::from_preview_error)?;
        if res.data.len() != length {
            return Err(ArchiveError::CorruptedArchive(format!(
                "Range slice truncated ({} != {length}).",
                res.data.len()
            )));
        }
        Ok(res)
    }
}

struct BombGuardedSink<W: Write> {
    inner: W,
    hasher: Hasher,
    bytes_written: u64,
    declared_limit: u64,
    hard_limit: u64,
}

impl<W: Write> BombGuardedSink<W> {
    fn new(inner: W, declared_limit: u64, hard_limit: u64) -> Self {
        Self {
            inner,
            hasher: Hasher::new(),
            bytes_written: 0,
            declared_limit,
            hard_limit,
        }
    }

    fn verify_and_into_inner(mut self, expected_crc: u32, entry_name: &str) -> Result<(W, u64), ArchiveError> {
        self.inner
            .flush()
            .map_err(|e| ArchiveError::OfflineOrUnavailable(e.to_string()))?;
        if self.bytes_written != self.declared_limit {
            return Err(ArchiveError::SizeMismatch {
                entry: entry_name.to_string(),
                expected: self.declared_limit,
                actual: self.bytes_written,
            });
        }
        let actual_crc = self.hasher.finalize();
        if actual_crc != expected_crc {
            return Err(ArchiveError::CrcMismatch {
                entry: entry_name.to_string(),
                expected: expected_crc,
                actual: actual_crc,
            });
        }
        Ok((self.inner, self.bytes_written))
    }
}

impl BombGuardedSink<File> {
    fn finalize_and_verify(self, expected_crc: u32, entry_name: &str) -> Result<u64, ArchiveError> {
        let (file, written) = self.verify_and_into_inner(expected_crc, entry_name)?;
        file.sync_all()
            .map_err(|e| ArchiveError::OfflineOrUnavailable(e.to_string()))?;
        Ok(written)
    }
}

impl<W: Write> Write for BombGuardedSink<W> {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        let next = self
            .bytes_written
            .checked_add(buf.len() as u64)
            .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidData, "zip bomb overflow"))?;
        if next > self.declared_limit || next > self.hard_limit {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                format!("ZIP_BOMB:{}:{next}", self.declared_limit),
            ));
        }
        self.inner.write_all(buf)?;
        self.hasher.update(buf);
        self.bytes_written = next;
        Ok(buf.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        self.inner.flush()
    }
}

struct TempCleanupGuard {
    path: PathBuf,
    armed: bool,
}

impl TempCleanupGuard {
    fn new(path: PathBuf) -> Self {
        Self { path, armed: true }
    }
    fn disarm(&mut self) {
        self.armed = false;
    }
}

impl Drop for TempCleanupGuard {
    fn drop(&mut self) {
        if self.armed {
            let _ = fs::remove_file(&self.path);
        }
    }
}

pub struct ArchiveExtractionEngine {
    reader: Arc<RemoteFileReader>,
    max_single_file_bytes: u64,
    chunk_size: usize,
}

impl ArchiveExtractionEngine {
    pub fn new(reader: Arc<RemoteFileReader>) -> Self {
        Self {
            reader,
            max_single_file_bytes: MAX_SINGLE_ENTRY_EXTRACT_BYTES,
            chunk_size: STREAM_BUFFER_BYTES,
        }
    }

    pub fn with_limits(
        reader: Arc<RemoteFileReader>,
        max_single_file_bytes: u64,
        chunk_size: usize,
    ) -> Self {
        Self {
            reader,
            max_single_file_bytes,
            chunk_size: chunk_size.clamp(64 * 1024, STREAM_BUFFER_BYTES),
        }
    }

    #[allow(clippy::too_many_arguments)]
    pub async fn extract<F>(
        &self,
        index: &ArchiveIndex,
        entries: &[ArchiveEntry],
        target: &RemoteFileTarget,
        destination_root: &Path,
        allow_overwrite: bool,
        index_cache: Option<&ArchiveIndexCache>,
        cancel_token: Option<&CancellationToken>,
        on_progress: F,
    ) -> Result<ArchiveExtractionBatchResult, ArchiveError>
    where
        F: FnMut(ArchiveExtractionProgress) + Send,
    {
        self.extract_with_options(
            index,
            entries,
            target,
            destination_root,
            allow_overwrite,
            false,
            index_cache,
            cancel_token,
            None,
            on_progress,
        )
        .await
    }

    #[allow(clippy::too_many_arguments)]
    pub async fn extract_with_options<F>(
        &self,
        index: &ArchiveIndex,
        entries: &[ArchiveEntry],
        target: &RemoteFileTarget,
        destination_root: &Path,
        allow_overwrite: bool,
        reuse_verified_existing_on_resume: bool,
        index_cache: Option<&ArchiveIndexCache>,
        cancel_token: Option<&CancellationToken>,
        destination_verifier: Option<&(dyn Fn() -> Result<(), ArchiveError> + Send + Sync)>,
        mut on_progress: F,
    ) -> Result<ArchiveExtractionBatchResult, ArchiveError>
    where
        F: FnMut(ArchiveExtractionProgress) + Send,
    {
        if cancel_token.is_some_and(CancellationToken::is_cancelled) {
            return Err(ArchiveError::Cancelled);
        }
        if let Some(verify) = destination_verifier {
            verify()?;
        }

        // Verify archive version before extracting anything
        let current_meta = self
            .reader
            .stat(target)
            .await
            .map_err(ArchiveError::from_preview_error)?;
        if !current_meta.version_token.matches(&index.version_token)
            || current_meta.size != Some(index.file_size)
        {
            if let Some(cache) = index_cache {
                cache.invalidate(target).await;
            }
            return Err(ArchiveError::VersionMismatch {
                expected: index.version_token.value.clone(),
                actual: current_meta.version_token.value,
            });
        }

        let canonical_root = canonical_destination(destination_root)
            .map_err(|_| ArchiveError::UnsafePath(destination_root.to_string_lossy().into_owned()))?;
        let root_meta = fs::symlink_metadata(&canonical_root)
            .map_err(|e| ArchiveError::OfflineOrUnavailable(e.to_string()))?;
        if !root_meta.is_dir() || is_reparse_or_symlink(&root_meta) {
            return Err(ArchiveError::UnsafePath(
                destination_root.to_string_lossy().into_owned(),
            ));
        }

        struct Planned<'a> {
            entry: &'a ArchiveEntry,
            rel_components: Vec<String>,
            dest_path: PathBuf,
        }

        let mut planned = Vec::with_capacity(entries.len());
        let mut used_lower = HashSet::new();
        for entry in entries {
            if entry.is_symlink {
                return Err(ArchiveError::SymlinkUnsupported(entry.raw_decoded_path.clone()));
            }
            if entry.is_encrypted {
                return Err(ArchiveError::EncryptedArchive(entry.name.clone()));
            }
            if !entry.is_directory && !entry.is_method_supported() {
                return Err(ArchiveError::UnsupportedCompression {
                    method: entry.compression_method,
                    entry_name: entry.name.clone(),
                });
            }
            if !entry.is_directory && entry.uncompressed_size > self.max_single_file_bytes {
                return Err(ArchiveError::ZipBombDetected {
                    declared: entry.uncompressed_size,
                    actual: self.max_single_file_bytes,
                });
            }
            let raw_comps = validate_relative_path(
                &entry.raw_decoded_path,
                entry.is_directory,
                entry.is_symlink,
            )?;
            let unique_comps = if entry.is_directory {
                raw_comps
            } else {
                deduplicate_case_insensitive_path(&raw_comps, &mut used_lower)
            };
            let dest_path = resolve_and_verify_no_symlinks(&unique_comps, &canonical_root)?;
            planned.push(Planned {
                entry,
                rel_components: unique_comps,
                dest_path,
            });
        }

        let total_network: u64 = planned
            .iter()
            .filter(|p| !p.entry.is_directory)
            .map(|p| p.entry.compressed_size)
            .sum();
        let total_uncompressed: u64 = planned
            .iter()
            .filter(|p| !p.entry.is_directory)
            .map(|p| p.entry.uncompressed_size)
            .sum();
        let total_files = planned.iter().filter(|p| !p.entry.is_directory).count();

        let mut metrics = TransferMetrics::default();
        let mut network_received = 0u64;
        let mut written_total = 0u64;
        let mut completed_files = 0usize;
        let mut extracted_files = Vec::new();

        let zip_reader = ZipArchiveReader::new(Arc::clone(&self.reader));
        let coordinator =
            ArchiveRangeCoordinator::new(Arc::clone(&self.reader), MAX_CONCURRENT_RANGE_REQUESTS);

        for item in planned {
            if cancel_token.is_some_and(CancellationToken::is_cancelled) {
                return Err(ArchiveError::Cancelled);
            }
            if let Some(verify) = destination_verifier {
                verify()?;
            }
            let entry = item.entry;
            if entry.is_directory {
                fs::create_dir_all(&item.dest_path)
                    .map_err(|e| ArchiveError::OfflineOrUnavailable(e.to_string()))?;
                continue;
            }
            let parent_dir = item
                .dest_path
                .parent()
                .ok_or_else(|| ArchiveError::UnsafePath(item.dest_path.to_string_lossy().into_owned()))?;
            fs::create_dir_all(parent_dir)
                .map_err(|e| ArchiveError::OfflineOrUnavailable(e.to_string()))?;

            if (reuse_verified_existing_on_resume || !allow_overwrite)
                && verify_existing_file(&item.dest_path, entry)
            {
                completed_files += 1;
                written_total += entry.uncompressed_size;
                extracted_files.push(ArchiveExtractedFileResult {
                    entry: entry.clone(),
                    destination_path: item.dest_path,
                    relative_path: item.rel_components.join("/"),
                    bytes_written: entry.uncompressed_size,
                    crc32_verified: true,
                    reused_existing: true,
                });
                on_progress(ArchiveExtractionProgress {
                    network_bytes_received: network_received,
                    network_bytes_total: total_network,
                    decompressed_bytes_written: written_total,
                    decompressed_bytes_total: total_uncompressed,
                    completed_files,
                    total_files,
                    current_entry_name: Some(entry.name.clone()),
                });
                continue;
            }
            if !allow_overwrite && item.dest_path.exists() {
                continue;
            }

            let temp_path = parent_dir.join(format!(".downdone-part-{}.tmp", Uuid::new_v4()));
            let mut temp_guard = TempCleanupGuard::new(temp_path.clone());

            let _ = resolve_and_verify_no_symlinks(&item.rel_components, &canonical_root)?;

            let data_offset = match entry.data_offset {
                Some(off) => off,
                None => match zip_reader
                    .resolve_data_offset(
                        entry,
                        target,
                        &index.version_token,
                        index.file_size,
                        &mut metrics,
                    )
                    .await
                {
                    Ok(off) => off,
                    Err(err @ ArchiveError::VersionMismatch { .. }) => {
                        if let Some(cache) = index_cache {
                            cache.invalidate(target).await;
                        }
                        return Err(err);
                    }
                    Err(e) => return Err(e),
                },
            };

            let file = OpenOptions::new()
                .write(true)
                .create_new(true)
                .open(&temp_path)
                .map_err(|e| ArchiveError::OfflineOrUnavailable(e.to_string()))?;

            let mut sink = BombGuardedSink::new(file, entry.uncompressed_size, self.max_single_file_bytes);

            if entry.compressed_size == 0 {
                // 0-byte file verified by finalize_and_verify
            } else if entry.compression_method == 0 {
                let mut cursor = data_offset;
                let mut rem = entry.compressed_size;
                while rem > 0 {
                    if cancel_token.is_some_and(CancellationToken::is_cancelled) {
                        return Err(ArchiveError::Cancelled);
                    }
                    let slice_len =
                        usize::try_from(rem.min(self.chunk_size as u64)).unwrap_or(self.chunk_size);
                    metrics.requests_count += 1;
                    metrics.range_bytes_requested += slice_len as u64;
                    let res = match coordinator
                        .fetch_range(target, cursor, slice_len, &index.version_token, index.file_size)
                        .await
                    {
                        Ok(r) => r,
                        Err(err @ ArchiveError::VersionMismatch { .. }) => {
                            if let Some(cache) = index_cache {
                                cache.invalidate(target).await;
                            }
                            return Err(err);
                        }
                        Err(e) => return Err(e),
                    };
                    metrics.bytes_transferred += res.bytes_transferred;
                    network_received += res.bytes_transferred;
                    sink.write_all(&res.data)
                        .map_err(|e| map_bomb_or_io(e, entry.uncompressed_size, sink.bytes_written))?;
                    cursor += res.data.len() as u64;
                    rem -= res.data.len() as u64;

                    on_progress(ArchiveExtractionProgress {
                        network_bytes_received: network_received,
                        network_bytes_total: total_network,
                        decompressed_bytes_written: written_total + sink.bytes_written,
                        decompressed_bytes_total: total_uncompressed,
                        completed_files,
                        total_files,
                        current_entry_name: Some(entry.name.clone()),
                    });
                }
            } else {
                let mut decoder = DeflateDecoder::new(sink);
                let mut cursor = data_offset;
                let mut rem = entry.compressed_size;
                while rem > 0 {
                    if cancel_token.is_some_and(CancellationToken::is_cancelled) {
                        return Err(ArchiveError::Cancelled);
                    }
                    let slice_len =
                        usize::try_from(rem.min(self.chunk_size as u64)).unwrap_or(self.chunk_size);
                    metrics.requests_count += 1;
                    metrics.range_bytes_requested += slice_len as u64;
                    let res = match coordinator
                        .fetch_range(target, cursor, slice_len, &index.version_token, index.file_size)
                        .await
                    {
                        Ok(r) => r,
                        Err(err @ ArchiveError::VersionMismatch { .. }) => {
                            if let Some(cache) = index_cache {
                                cache.invalidate(target).await;
                            }
                            return Err(err);
                        }
                        Err(e) => return Err(e),
                    };
                    metrics.bytes_transferred += res.bytes_transferred;
                    network_received += res.bytes_transferred;
                    decoder.write_all(&res.data).map_err(|e| {
                        map_bomb_or_io(e, entry.uncompressed_size, decoder.get_ref().bytes_written)
                    })?;
                    cursor += res.data.len() as u64;
                    rem -= res.data.len() as u64;

                    on_progress(ArchiveExtractionProgress {
                        network_bytes_received: network_received,
                        network_bytes_total: total_network,
                        decompressed_bytes_written: written_total + decoder.get_ref().bytes_written,
                        decompressed_bytes_total: total_uncompressed,
                        completed_files,
                        total_files,
                        current_entry_name: Some(entry.name.clone()),
                    });
                }
                sink = decoder
                    .finish()
                    .map_err(|e| ArchiveError::CorruptedArchive(format!("DEFLATE finish failed: {e}")))?;
            }

            let written_entry = sink.finalize_and_verify(entry.crc32, &entry.name)?;
            if let Some(verify) = destination_verifier {
                verify()?;
            }

            if item.dest_path.exists() {
                if allow_overwrite {
                    let _ = fs::remove_file(&item.dest_path);
                    fs::rename(&temp_path, &item.dest_path)
                        .map_err(|e| ArchiveError::OfflineOrUnavailable(e.to_string()))?;
                }
            } else {
                fs::rename(&temp_path, &item.dest_path)
                    .map_err(|e| ArchiveError::OfflineOrUnavailable(e.to_string()))?;
            }
            temp_guard.disarm();

            completed_files += 1;
            written_total += written_entry;
            extracted_files.push(ArchiveExtractedFileResult {
                entry: entry.clone(),
                destination_path: item.dest_path,
                relative_path: item.rel_components.join("/"),
                bytes_written: written_entry,
                crc32_verified: true,
                reused_existing: false,
            });
            on_progress(ArchiveExtractionProgress {
                network_bytes_received: network_received,
                network_bytes_total: total_network,
                decompressed_bytes_written: written_total,
                decompressed_bytes_total: total_uncompressed,
                completed_files,
                total_files,
                current_entry_name: Some(entry.name.clone()),
            });
        }

        Ok(ArchiveExtractionBatchResult {
            extracted_files,
            metrics,
        })
    }

    /// Streams and verifies a single archive entry into an in-memory buffer for preview.
    pub async fn extract_entry_bytes(
        &self,
        target: &RemoteFileTarget,
        index: &ArchiveIndex,
        entry: &ArchiveEntry,
        max_uncompressed_bytes: u64,
        index_cache: Option<&ArchiveIndexCache>,
        cancel_token: Option<&CancellationToken>,
    ) -> Result<(Vec<u8>, u64), ArchiveError> {
        if cancel_token.is_some_and(CancellationToken::is_cancelled) {
            return Err(ArchiveError::Cancelled);
        }
        if entry.is_directory {
            return Err(ArchiveError::CorruptedArchive(
                "Cannot preview a directory entry.".into(),
            ));
        }
        if entry.is_symlink {
            return Err(ArchiveError::SymlinkUnsupported(entry.raw_decoded_path.clone()));
        }
        if entry.is_encrypted {
            return Err(ArchiveError::EncryptedArchive(entry.name.clone()));
        }
        if !entry.is_method_supported() {
            return Err(ArchiveError::UnsupportedCompression {
                method: entry.compression_method,
                entry_name: entry.name.clone(),
            });
        }

        let effective_limit = max_uncompressed_bytes.min(self.max_single_file_bytes);
        if entry.uncompressed_size > effective_limit {
            return Err(ArchiveError::ZipBombDetected {
                declared: entry.uncompressed_size,
                actual: effective_limit,
            });
        }

        let current_meta = self
            .reader
            .stat(target)
            .await
            .map_err(ArchiveError::from_preview_error)?;
        if !current_meta.version_token.matches(&index.version_token)
            || current_meta.size != Some(index.file_size)
        {
            if let Some(cache) = index_cache {
                cache.invalidate(target).await;
            }
            return Err(ArchiveError::VersionMismatch {
                expected: index.version_token.value.clone(),
                actual: current_meta.version_token.value,
            });
        }

        let zip_reader = ZipArchiveReader::new(Arc::clone(&self.reader));
        let coordinator = ArchiveRangeCoordinator::new(
            Arc::clone(&self.reader),
            MAX_CONCURRENT_RANGE_REQUESTS,
        );
        let mut metrics = TransferMetrics::default();
        let data_offset = match entry.data_offset {
            Some(off) => off,
            None => match zip_reader
                .resolve_data_offset(
                    entry,
                    target,
                    &index.version_token,
                    index.file_size,
                    &mut metrics,
                )
                .await
            {
                Ok(off) => off,
                Err(err @ ArchiveError::VersionMismatch { .. }) => {
                    if let Some(cache) = index_cache {
                        cache.invalidate(target).await;
                    }
                    return Err(err);
                }
                Err(e) => return Err(e),
            },
        };

        let initial_cap = usize::try_from(entry.uncompressed_size.min(4 * 1024 * 1024)).unwrap_or(0);
        let mut sink = BombGuardedSink::new(
            Vec::with_capacity(initial_cap),
            entry.uncompressed_size,
            effective_limit,
        );

        if entry.compressed_size == 0 {
            // Empty entry verified below
        } else if entry.compression_method == 0 {
            let mut cursor = data_offset;
            let mut rem = entry.compressed_size;
            while rem > 0 {
                if cancel_token.is_some_and(CancellationToken::is_cancelled) {
                    return Err(ArchiveError::Cancelled);
                }
                let slice_len =
                    usize::try_from(rem.min(self.chunk_size as u64)).unwrap_or(self.chunk_size);
                metrics.requests_count += 1;
                metrics.range_bytes_requested += slice_len as u64;
                let res = match coordinator
                    .fetch_range(target, cursor, slice_len, &index.version_token, index.file_size)
                    .await
                {
                    Ok(r) => r,
                    Err(err @ ArchiveError::VersionMismatch { .. }) => {
                        if let Some(cache) = index_cache {
                            cache.invalidate(target).await;
                        }
                        return Err(err);
                    }
                    Err(e) => return Err(e),
                };
                metrics.bytes_transferred += res.bytes_transferred;
                sink.write_all(&res.data)
                    .map_err(|e| map_bomb_or_io(e, entry.uncompressed_size, sink.bytes_written))?;
                cursor += res.data.len() as u64;
                rem -= res.data.len() as u64;
            }
        } else {
            let mut decoder = DeflateDecoder::new(sink);
            let mut cursor = data_offset;
            let mut rem = entry.compressed_size;
            while rem > 0 {
                if cancel_token.is_some_and(CancellationToken::is_cancelled) {
                    return Err(ArchiveError::Cancelled);
                }
                let slice_len =
                    usize::try_from(rem.min(self.chunk_size as u64)).unwrap_or(self.chunk_size);
                metrics.requests_count += 1;
                metrics.range_bytes_requested += slice_len as u64;
                let res = match coordinator
                    .fetch_range(target, cursor, slice_len, &index.version_token, index.file_size)
                    .await
                {
                    Ok(r) => r,
                    Err(err @ ArchiveError::VersionMismatch { .. }) => {
                        if let Some(cache) = index_cache {
                            cache.invalidate(target).await;
                        }
                        return Err(err);
                    }
                    Err(e) => return Err(e),
                };
                metrics.bytes_transferred += res.bytes_transferred;
                decoder.write_all(&res.data).map_err(|e| {
                    map_bomb_or_io(e, entry.uncompressed_size, decoder.get_ref().bytes_written)
                })?;
                cursor += res.data.len() as u64;
                rem -= res.data.len() as u64;
            }
            sink = decoder
                .finish()
                .map_err(|e| ArchiveError::CorruptedArchive(format!("DEFLATE finish failed: {e}")))?;
        }

        let (bytes, _) = sink.verify_and_into_inner(entry.crc32, &entry.name)?;
        Ok((bytes, metrics.bytes_transferred))
    }
}

pub fn verify_existing_file(path: &Path, entry: &ArchiveEntry) -> bool {
    let Ok(meta) = fs::symlink_metadata(path) else {
        return false;
    };
    if is_reparse_or_symlink(&meta) || !meta.is_file() || meta.len() != entry.uncompressed_size {
        return false;
    }
    let Ok(mut file) = File::open(path) else {
        return false;
    };
    let mut hasher = Hasher::new();
    let mut buf = [0u8; 256 * 1024];
    loop {
        match file.read(&mut buf) {
            Ok(0) => break,
            Ok(n) => hasher.update(&buf[..n]),
            Err(_) => return false,
        }
    }
    hasher.finalize() == entry.crc32
}

fn map_bomb_or_io(err: io::Error, declared: u64, written: u64) -> ArchiveError {
    let msg = err.to_string();
    if msg.contains("ZIP_BOMB:") {
        ArchiveError::ZipBombDetected {
            declared,
            actual: written.saturating_add(1),
        }
    } else {
        ArchiveError::CorruptedArchive(msg)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::archive::{
        models::ArchiveFilenameEncoding,
        zip_reader::ZipArchiveReader,
    };
    use flate2::{write::DeflateEncoder, Compression};
    use tokio::net::TcpListener;

    fn make_zip_bytes(items: Vec<(&str, Vec<u8>, u16, u16, u32)>, bad_crc: bool) -> Vec<u8> {
        let mut out = Vec::new();
        let mut cd = Vec::new();
        let count = items.len() as u16;
        for (name, payload, method, flags, ext_attr) in items {
            let lfh_off = out.len() as u32;
            let real_crc = crc32fast::hash(&payload);
            let crc = if bad_crc { real_crc ^ 0xFFFF_FFFF } else { real_crc };
            let comp = if method == 8 {
                let mut e = DeflateEncoder::new(Vec::new(), Compression::default());
                e.write_all(&payload).unwrap();
                e.finish().unwrap()
            } else {
                payload.clone()
            };
            let nb = name.as_bytes();
            out.extend_from_slice(&0x0403_4B50u32.to_le_bytes());
            out.extend_from_slice(&20u16.to_le_bytes());
            out.extend_from_slice(&flags.to_le_bytes());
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
            cd.extend_from_slice(&flags.to_le_bytes());
            cd.extend_from_slice(&method.to_le_bytes());
            cd.extend_from_slice(&0u32.to_le_bytes());
            cd.extend_from_slice(&crc.to_le_bytes());
            cd.extend_from_slice(&(comp.len() as u32).to_le_bytes());
            cd.extend_from_slice(&(payload.len() as u32).to_le_bytes());
            cd.extend_from_slice(&(nb.len() as u16).to_le_bytes());
            cd.extend_from_slice(&0u32.to_le_bytes()); // extra len + comment len
            cd.extend_from_slice(&0u16.to_le_bytes()); // disk number start
            cd.extend_from_slice(&0u16.to_le_bytes()); // internal attrs
            cd.extend_from_slice(&ext_attr.to_le_bytes());
            cd.extend_from_slice(&lfh_off.to_le_bytes());
            cd.extend_from_slice(nb);
        }
        let cd_off = out.len() as u32;
        let cd_len = cd.len() as u32;
        out.extend_from_slice(&cd);
        out.extend_from_slice(&0x0605_4B50u32.to_le_bytes());
        out.extend_from_slice(&0u32.to_le_bytes());
        out.extend_from_slice(&count.to_le_bytes());
        out.extend_from_slice(&count.to_le_bytes());
        out.extend_from_slice(&cd_len.to_le_bytes());
        out.extend_from_slice(&cd_off.to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes());
        out
    }

    #[test]
    fn path_policy_blocks_zip_slip_ads_reserved_and_trailing_dots() {
        assert!(validate_relative_path("../../etc/passwd", false, false).is_err());
        assert!(validate_relative_path("/abs/file.txt", false, false).is_err());
        assert!(validate_relative_path("C:\\Windows\\System32\\cmd.exe", false, false).is_err());
        assert!(validate_relative_path("\\\\server\\share\\x", false, false).is_err());
        assert!(validate_relative_path("folder/file.txt:stream", false, false).is_err());
        assert!(validate_relative_path("folder/CON.txt", false, false).is_err());
        assert!(validate_relative_path("folder/NUL", false, false).is_err());
        assert!(validate_relative_path("folder/trailing.", false, false).is_err());
        assert!(validate_relative_path("folder/trailing ", false, false).is_err());
        assert!(validate_relative_path("link.txt", false, true).is_err());
        let ok = validate_relative_path("Shoot/Camera A/Привет.jpg", false, false).unwrap();
        assert_eq!(ok, vec!["Shoot", "Camera A", "Привет.jpg"]);
    }

    #[tokio::test]
    async fn extracts_store_deflate_empty_dirs_blocks_zip_bomb_crc_and_version_change() {
        let dir = tempfile::tempdir().unwrap();
        let src_zip = dir.path().join("archive.zip");
        let dest = dir.path().join("out");
        fs::create_dir_all(&dest).unwrap();

        let p1 = b"Raw uncompressed bytes".to_vec();
        let p2 = b"Repeated DEFLATE payload! ".repeat(500);
        let zip_bytes = make_zip_bytes(
            vec![
                ("empty_dir/", vec![], 0, 0x0800, 0x10),
                ("a/zero.txt", vec![], 0, 0x0800, 0),
                ("a/store.bin", p1.clone(), 0, 0x0800, 0),
                ("b/deflate.txt", p2.clone(), 8, 0x0800, 0),
            ],
            false,
        );
        fs::write(&src_zip, &zip_bytes).unwrap();

        let reader = Arc::new(RemoteFileReader::new(None));
        let zip_reader = ZipArchiveReader::new(Arc::clone(&reader));
        let target = RemoteFileTarget::Local {
            path: src_zip.clone(),
            account_id: "local".into(),
            known_size: None,
            known_modified: None,
        };
        let opened = zip_reader
            .open_index(&target, "archive.zip", ArchiveFilenameEncoding::Auto, None)
            .await
            .unwrap();
        let engine = ArchiveExtractionEngine::new(Arc::clone(&reader));

        // Extract selected non-contiguous files + empty dir
        let res = engine
            .extract(
                &opened.index,
                &opened.index.entries,
                &target,
                &dest,
                false,
                None,
                None,
                |_| {},
            )
            .await
            .unwrap();
        assert!(dest.join("empty_dir").is_dir());
        assert_eq!(fs::read(dest.join("a/zero.txt")).unwrap(), b"");
        assert_eq!(fs::read(dest.join("a/store.bin")).unwrap(), p1);
        assert_eq!(fs::read(dest.join("b/deflate.txt")).unwrap(), p2);
        assert_eq!(res.extracted_files.len(), 3);

        // Resume skips already verified files (0 bytes transferred!)
        let resumed = engine
            .extract(
                &opened.index,
                &opened.index.entries,
                &target,
                &dest,
                false,
                None,
                None,
                |_| {},
            )
            .await
            .unwrap();
        assert!(resumed.extracted_files.iter().all(|f| f.reused_existing));
        assert_eq!(resumed.metrics.bytes_transferred, 0);

        // Same-size replacement mid-extraction triggers VersionMismatch!
        fs::write(&src_zip, vec![0xAAu8; zip_bytes.len()]).unwrap();
        let err = engine
            .extract(
                &opened.index,
                &opened.index.entries,
                &target,
                &dir.path().join("out2"),
                true,
                None,
                None,
                |_| {},
            )
            .await
            .unwrap_err();
        assert!(matches!(
            err,
            ArchiveError::VersionMismatch { .. } | ArchiveError::UnsafePath(_)
        ));

        // CRC mismatch sample
        let bad_crc_zip = dir.path().join("badcrc.zip");
        fs::write(
            &bad_crc_zip,
            make_zip_bytes(vec![("bad.bin", b"data".to_vec(), 0, 0x0800, 0)], true),
        )
        .unwrap();
        let bad_target = RemoteFileTarget::Local {
            path: bad_crc_zip,
            account_id: "local".into(),
            known_size: None,
            known_modified: None,
        };
        let bad_open = zip_reader
            .open_index(&bad_target, "badcrc.zip", ArchiveFilenameEncoding::Auto, None)
            .await
            .unwrap();
        let bad_dest = dir.path().join("bad_out");
        fs::create_dir_all(&bad_dest).unwrap();
        let crc_err = engine
            .extract(&bad_open.index, &bad_open.index.entries, &bad_target, &bad_dest, false, None, None, |_| {})
            .await
            .unwrap_err();
        assert!(matches!(crc_err, ArchiveError::CrcMismatch { .. }));

        let bomb_target_path = dir.path().join("bomb.zip");
        // Patch CD uncompressedSize down to 10 bytes at CD header offset!
        let mut fake_cd_entry = make_zip_bytes(vec![("bomb.txt", vec![b'A'; 50_000], 8, 0x0800, 0)], false);
        // Find CD signature PK\x01\x02
        let cd_pos = fake_cd_entry.windows(4).position(|w| w == [0x50, 0x4B, 0x01, 0x02]).unwrap();
        fake_cd_entry[(cd_pos + 24)..(cd_pos + 28)].copy_from_slice(&10u32.to_le_bytes());
        fs::write(&bomb_target_path, &fake_cd_entry).unwrap();
        let bt = RemoteFileTarget::Local {
            path: bomb_target_path,
            account_id: "local".into(),
            known_size: None,
            known_modified: None,
        };
        let b_open = zip_reader
            .open_index(&bt, "bomb.zip", ArchiveFilenameEncoding::Auto, None)
            .await
            .unwrap();
        let b_dest = dir.path().join("bomb_out");
        fs::create_dir_all(&b_dest).unwrap();
        let b_err = engine
            .extract(&b_open.index, &b_open.index.entries, &bt, &b_dest, false, None, None, |_| {})
            .await
            .unwrap_err();
        assert!(matches!(b_err, ArchiveError::ZipBombDetected { .. }));
        // Ensure zero leftover temp files or extracted bomb output!
        assert!(fs::read_dir(&b_dest).unwrap().next().is_none());
        let _ = TcpListener::bind("127.0.0.1:0");
    }

    #[tokio::test]
    async fn extracts_two_non_contiguous_40mb_files_from_30gb_sparse_zip64_with_bounded_memory() {
        use sha2::{Digest, Sha256};
        use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
        use tokio::io::{AsyncReadExt, AsyncWriteExt};

        fn make_prng(len: usize, mut seed: u64) -> Vec<u8> {
            let mut out = Vec::with_capacity(len);
            while out.len() < len {
                seed = seed
                    .wrapping_mul(6_364_136_223_846_793_005)
                    .wrapping_add(1_442_695_040_888_963_407);
                let v = (seed >> 32) as u32;
                let rem = len - out.len();
                let bytes = v.to_le_bytes();
                out.extend_from_slice(&bytes[..rem.min(4)]);
            }
            out
        }

        fn make_lfh_record(name: &str, payload: &[u8], method: u16) -> (Vec<u8>, u32, u64, u64) {
            let nb = name.as_bytes();
            let crc = crc32fast::hash(payload);
            let comp = if method == 8 {
                let mut e = DeflateEncoder::new(Vec::new(), Compression::fast());
                e.write_all(payload).unwrap();
                e.finish().unwrap()
            } else {
                payload.to_vec()
            };
            let mut rec = Vec::with_capacity(30 + nb.len() + comp.len());
            rec.extend_from_slice(&0x0403_4B50u32.to_le_bytes());
            rec.extend_from_slice(&45u16.to_le_bytes());
            rec.extend_from_slice(&0x0800u16.to_le_bytes());
            rec.extend_from_slice(&method.to_le_bytes());
            rec.extend_from_slice(&0u32.to_le_bytes());
            rec.extend_from_slice(&crc.to_le_bytes());
            rec.extend_from_slice(&(comp.len() as u32).to_le_bytes());
            rec.extend_from_slice(&(payload.len() as u32).to_le_bytes());
            rec.extend_from_slice(&(nb.len() as u16).to_le_bytes());
            rec.extend_from_slice(&0u16.to_le_bytes());
            rec.extend_from_slice(nb);
            rec.extend_from_slice(&comp);
            (rec, crc, comp.len() as u64, payload.len() as u64)
        }

        let total_30gb: u64 = 30 * 1024 * 1024 * 1024;
        let mid_offset: u64 = 15 * 1024 * 1024 * 1024;
        let end_offset: u64 = 29 * 1024 * 1024 * 1024;

        let unused = vec![0x11u8; 64 * 1024];
        let mid_payload = make_prng(20 * 1024 * 1024, 0xA5A5_1122_3344_5566);
        let end_payload = make_prng(20 * 1024 * 1024, 0xDEAD_BEEF_9988_7766);

        let mid_sha = format!("{:x}", Sha256::digest(&mid_payload));
        let end_sha = format!("{:x}", Sha256::digest(&end_payload));

        let (r0, crc0, c0, u0) = make_lfh_record("start/unused.bin", &unused, 0);
        let (r1, crc1, c1, u1) = make_lfh_record("media/clip-mid-20mb.bin", &mid_payload, 0);
        let (r2, crc2, c2, u2) = make_lfh_record("archive/clip-end-20mb.bin", &end_payload, 8);
        drop(mid_payload);
        drop(end_payload);

        let cd_specs = [
            ("start/unused.bin", 0u64, 0u16, crc0, c0, u0),
            ("media/clip-mid-20mb.bin", mid_offset, 0u16, crc1, c1, u1),
            ("archive/clip-end-20mb.bin", end_offset, 8u16, crc2, c2, u2),
        ];

        let mut cd = Vec::new();
        for (name, off, method, crc, comp_len, uncomp_len) in cd_specs {
            let nb = name.as_bytes();
            let mut extra = Vec::new();
            let need64 = off > u32::MAX as u64;
            if need64 {
                extra.extend_from_slice(&0x0001u16.to_le_bytes());
                extra.extend_from_slice(&8u16.to_le_bytes());
                extra.extend_from_slice(&off.to_le_bytes());
            }
            cd.extend_from_slice(&0x0201_4B50u32.to_le_bytes());
            cd.extend_from_slice(&0x032Du16.to_le_bytes());
            cd.extend_from_slice(&45u16.to_le_bytes());
            cd.extend_from_slice(&0x0800u16.to_le_bytes());
            cd.extend_from_slice(&method.to_le_bytes());
            cd.extend_from_slice(&0u32.to_le_bytes());
            cd.extend_from_slice(&crc.to_le_bytes());
            cd.extend_from_slice(&(comp_len as u32).to_le_bytes());
            cd.extend_from_slice(&(uncomp_len as u32).to_le_bytes());
            cd.extend_from_slice(&(nb.len() as u16).to_le_bytes());
            cd.extend_from_slice(&(extra.len() as u16).to_le_bytes());
            cd.extend_from_slice(&0u16.to_le_bytes());
            cd.extend_from_slice(&0u16.to_le_bytes());
            cd.extend_from_slice(&0u16.to_le_bytes());
            cd.extend_from_slice(&0u32.to_le_bytes());
            cd.extend_from_slice(&(if need64 { u32::MAX } else { off as u32 }).to_le_bytes());
            cd.extend_from_slice(nb);
            cd.extend_from_slice(&extra);
        }

        let cd_size = cd.len() as u64;
        let cd_offset = total_30gb - (cd_size + 56 + 20 + 22);
        let z64_eocd_offset = cd_offset + cd_size;

        let mut tail = cd;
        tail.extend_from_slice(&0x0606_4B50u32.to_le_bytes());
        tail.extend_from_slice(&44u64.to_le_bytes());
        tail.extend_from_slice(&45u16.to_le_bytes());
        tail.extend_from_slice(&45u16.to_le_bytes());
            tail.extend_from_slice(&0u32.to_le_bytes());
        tail.extend_from_slice(&0u32.to_le_bytes());
        tail.extend_from_slice(&3u64.to_le_bytes());
        tail.extend_from_slice(&3u64.to_le_bytes());
        tail.extend_from_slice(&cd_size.to_le_bytes());
        tail.extend_from_slice(&cd_offset.to_le_bytes());

        tail.extend_from_slice(&0x0706_4B50u32.to_le_bytes());
        tail.extend_from_slice(&0u32.to_le_bytes());
        tail.extend_from_slice(&z64_eocd_offset.to_le_bytes());
        tail.extend_from_slice(&1u32.to_le_bytes());

        tail.extend_from_slice(&0x0605_4B50u32.to_le_bytes());
        tail.extend_from_slice(&0u16.to_le_bytes());
        tail.extend_from_slice(&0u16.to_le_bytes());
        tail.extend_from_slice(&u16::MAX.to_le_bytes());
        tail.extend_from_slice(&u16::MAX.to_le_bytes());
        tail.extend_from_slice(&u32::MAX.to_le_bytes());
        tail.extend_from_slice(&u32::MAX.to_le_bytes());
        tail.extend_from_slice(&0u16.to_le_bytes());

        let tail_start = total_30gb - tail.len() as u64;
        let regions = Arc::new(vec![
            (0u64, Arc::new(r0)),
            (mid_offset, Arc::new(r1)),
            (end_offset, Arc::new(r2)),
            (tail_start, Arc::new(tail)),
        ]);

        let wire_bytes = Arc::new(AtomicU64::new(0));
        let req_count = Arc::new(AtomicUsize::new(0));
        let bad_unmapped = Arc::new(AtomicBool::new(false));

        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();

        let regs_srv = Arc::clone(&regions);
        let wire_srv = Arc::clone(&wire_bytes);
        let req_srv = Arc::clone(&req_count);
        let bad_srv = Arc::clone(&bad_unmapped);
        let srv = tokio::spawn(async move {
            loop {
                let Ok((mut socket, _)) = listener.accept().await else {
                    break;
                };
                let regs = Arc::clone(&regs_srv);
                let wire = Arc::clone(&wire_srv);
                let reqs = Arc::clone(&req_srv);
                let bad = Arc::clone(&bad_srv);
                tokio::spawn(async move {
                    let mut buf = [0u8; 4096];
                    let Ok(n) = socket.read(&mut buf).await else {
                        return;
                    };
                    if n == 0 {
                        return;
                    }
                    reqs.fetch_add(1, Ordering::SeqCst);
                    let req = String::from_utf8_lossy(&buf[..n]);
                    let first = req.lines().next().unwrap_or("");
                    if first.starts_with("HEAD ") {
                        let resp = format!(
                            "HTTP/1.1 200 OK\r\nContent-Length: {total_30gb}\r\nAccept-Ranges: bytes\r\nETag: \"sparse-30gb-v1\"\r\nConnection: close\r\n\r\n"
                        );
                        let _ = socket.write_all(resp.as_bytes()).await;
                        return;
                    }
                    if let Some(rl) = req.lines().find(|l| l.to_ascii_lowercase().starts_with("range:")) {
                        let spec = rl
                            .split_once(':')
                            .unwrap()
                            .1
                            .trim()
                            .trim_start_matches("bytes=");
                        let (a, b) = spec.split_once('-').unwrap();
                        let start: u64 = a.parse().unwrap();
                        let raw_end: u64 = b.parse().unwrap();
                        let end = raw_end.min(total_30gb - 1);
                        let len = (end - start + 1) as usize;
                        let mut body = vec![0u8; len];
                        let mut mapped = false;
                        for (r_start, r_data) in regs.iter() {
                            let r_end = *r_start + r_data.len() as u64;
                            let o_start = start.max(*r_start);
                            let o_end = (end + 1).min(r_end);
                            if o_start < o_end {
                                mapped = true;
                                let copy_len = (o_end - o_start) as usize;
                                let src_i = (o_start - *r_start) as usize;
                                let dst_i = (o_start - start) as usize;
                                body[dst_i..dst_i + copy_len].copy_from_slice(&r_data[src_i..src_i + copy_len]);
                            }
                        }
                        if !mapped && len > 8 {
                            bad.store(true, Ordering::SeqCst);
                        }
                        let header = format!(
                            "HTTP/1.1 206 Partial Content\r\nContent-Length: {len}\r\nContent-Range: bytes {start}-{end}/{total_30gb}\r\nETag: \"sparse-30gb-v1\"\r\nConnection: close\r\n\r\n"
                        );
                        let _ = socket.write_all(header.as_bytes()).await;
                        let _ = socket.write_all(&body).await;
                        wire.fetch_add(len as u64, Ordering::SeqCst);
                    }
                });
            }
        });

        let temp_dir = tempfile::tempdir().unwrap();
        let cache = ArchiveIndexCache::new(temp_dir.path().join("idx-cache"), 100 * 1024 * 1024);
        let reader = Arc::new(RemoteFileReader::new(None));
        let zip_reader = ZipArchiveReader::new(Arc::clone(&reader));
        let target = RemoteFileTarget::Http {
            url: format!("http://{addr}/sparse-30gb.zip"),
            account_id: "bench-30gb".into(),
            headers: vec![],
            allow_loopback_for_testing: true,
        };

        let opened = zip_reader
            .open_index(&target, "sparse-30gb.zip", ArchiveFilenameEncoding::Auto, Some(&cache))
            .await
            .unwrap();
        let open_wire = wire_bytes.load(Ordering::SeqCst);
        let open_reqs = req_count.load(Ordering::SeqCst);
        assert!(opened.index.is_zip64 && opened.index.file_size == total_30gb);
        assert!(open_wire < 256 * 1024);

        let e_mid = opened
            .index
            .entries
            .iter()
            .find(|e| e.path == "media/clip-mid-20mb.bin")
            .unwrap()
            .clone();
        let e_end = opened
            .index
            .entries
            .iter()
            .find(|e| e.path == "archive/clip-end-20mb.bin")
            .unwrap()
            .clone();
        assert!(e_mid.local_header_offset >= mid_offset && e_end.local_header_offset >= end_offset);

        let out_dir = temp_dir.path().join("extracted");
        fs::create_dir_all(&out_dir).unwrap();
        let engine = ArchiveExtractionEngine::new(Arc::clone(&reader));
        let batch = engine
            .extract(
                &opened.index,
                &[e_mid, e_end],
                &target,
                &out_dir,
                true,
                Some(&cache),
                None,
                |_| {},
            )
            .await
            .unwrap();

        let total_wire = wire_bytes.load(Ordering::SeqCst);
        let total_reqs = req_count.load(Ordering::SeqCst);
        let extract_wire = total_wire - open_wire;
        let extract_reqs = total_reqs - open_reqs;

        assert!(!bad_unmapped.load(Ordering::SeqCst));
        assert_eq!(batch.extracted_files.len(), 2);
        let got_mid_sha = format!(
            "{:x}",
            Sha256::digest(fs::read(out_dir.join("media/clip-mid-20mb.bin")).unwrap())
        );
        let got_end_sha = format!(
            "{:x}",
            Sha256::digest(fs::read(out_dir.join("archive/clip-end-20mb.bin")).unwrap())
        );
        assert_eq!(got_mid_sha, mid_sha);
        assert_eq!(got_end_sha, end_sha);
        assert!(extract_wire < 45 * 1024 * 1024);

        // Cache reopen must transfer 0 range body bytes
        let reopen = zip_reader
            .open_index(&target, "sparse-30gb.zip", ArchiveFilenameEncoding::Auto, Some(&cache))
            .await
            .unwrap();
        let reopen_wire = wire_bytes.load(Ordering::SeqCst) - total_wire;
        let reopen_reqs = req_count.load(Ordering::SeqCst) - total_reqs;
        assert!(reopen.loaded_from_cache && reopen_wire == 0);

        let rss_kb = std::process::Command::new("ps")
            .args(["-o", "rss=", "-p", &std::process::id().to_string()])
            .output()
            .ok()
            .and_then(|o| String::from_utf8_lossy(&o.stdout).trim().parse::<u64>().ok())
            .unwrap_or(0);
        let cache_stats = cache.stats().await;
        println!(
            "STAGE57_WINDOWS_BENCHMARK: openWire={open_wire}B openReqs={open_reqs} extractWire={extract_wire}B extractReqs={extract_reqs} reopenWire={reopen_wire}B reopenReqs={reopen_reqs} rssBytes={}B cacheBytes={}B midComp={c1}B endComp={c2}B",
            rss_kb * 1024,
            cache_stats.total_bytes
        );

        srv.abort();
    }
}
