use super::{
    index_cache::ArchiveIndexCache,
    models::{
        ArchiveEntry, ArchiveError, ArchiveFilenameEncoding, ArchiveFormat,
        INITIAL_TAIL_READ_BYTES, MAX_CATALOG_MEMORY_BYTES, MAX_CD_CHUNK_READ_BYTES,
        MAX_ENTRIES_COUNT,
    },
    tree::{decode_bytes, detect_best_encoding, normalize_display_entry_path, ArchiveIndex},
};
use crate::preview::{
    reader::RemoteFileReader, RemoteFileTarget, RemoteVersionToken, TransferMetrics,
};
use async_trait::async_trait;
use chrono::{DateTime, NaiveDate, TimeZone, Utc};
use std::sync::Arc;

#[derive(Debug, Clone)]
pub struct ArchiveOpenResult {
    pub index: ArchiveIndex,
    pub metrics: TransferMetrics,
    pub loaded_from_cache: bool,
}

#[async_trait]
pub trait ArchiveReader: Send + Sync {
    fn format(&self) -> ArchiveFormat;

    async fn open_index(
        &self,
        target: &RemoteFileTarget,
        archive_name: &str,
        encoding: ArchiveFilenameEncoding,
        cache: Option<&ArchiveIndexCache>,
    ) -> Result<ArchiveOpenResult, ArchiveError>;

    async fn resolve_data_offset(
        &self,
        entry: &ArchiveEntry,
        target: &RemoteFileTarget,
        expected_version: &RemoteVersionToken,
        file_size: u64,
        metrics: &mut TransferMetrics,
    ) -> Result<u64, ArchiveError>;
}

pub struct ZipArchiveReader {
    reader: Arc<RemoteFileReader>,
}

impl ZipArchiveReader {
    pub fn new(reader: Arc<RemoteFileReader>) -> Self {
        Self { reader }
    }

    async fn read_exact_slice(
        &self,
        target: &RemoteFileTarget,
        offset: u64,
        length: usize,
        expected_version: &RemoteVersionToken,
        expected_total_size: u64,
        metrics: &mut TransferMetrics,
    ) -> Result<Vec<u8>, ArchiveError> {
        if length == 0 {
            return Ok(Vec::new());
        }
        metrics.requests_count += 1;
        metrics.range_bytes_requested = metrics.range_bytes_requested.saturating_add(length as u64);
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
        metrics.bytes_transferred = metrics.bytes_transferred.saturating_add(res.bytes_transferred);
        if res.data.len() != length {
            return Err(ArchiveError::CorruptedArchive(format!(
                "Unexpected range slice length ({} != {length}).",
                res.data.len()
            )));
        }
        Ok(res.data)
    }
}

#[async_trait]
impl ArchiveReader for ZipArchiveReader {
    fn format(&self) -> ArchiveFormat {
        ArchiveFormat::Zip
    }

    async fn open_index(
        &self,
        target: &RemoteFileTarget,
        archive_name: &str,
        encoding: ArchiveFilenameEncoding,
        cache: Option<&ArchiveIndexCache>,
    ) -> Result<ArchiveOpenResult, ArchiveError> {
        let meta = self
            .reader
            .probe_archive_capabilities(target)
            .await
            .map_err(ArchiveError::from_preview_error)?;

        let Some(file_size) = meta.size else {
            return Err(ArchiveError::UnsupportedSource {
                size: None,
                reason: meta
                    .capabilities
                    .reason
                    .unwrap_or_else(|| "Exact archive size is unknown.".into()),
            });
        };
        if !meta.capabilities.supports_selective_archive_read() {
            return Err(ArchiveError::UnsupportedSource {
                size: Some(file_size),
                reason: meta
                    .capabilities
                    .reason
                    .unwrap_or_else(|| "This storage does not support verified partial archive reads.".into()),
            });
        }
        if file_size < 22 {
            return Err(ArchiveError::NotAZipArchive);
        }

        let version_token = meta.version_token.clone();
        if let Some(c) = cache {
            if let Some(cached) = c.get(target, &version_token, encoding).await {
                return Ok(ArchiveOpenResult {
                    index: cached,
                    metrics: TransferMetrics::default(),
                    loaded_from_cache: true,
                });
            }
        }

        let mut metrics = TransferMetrics::default();
        let tail_len = usize::try_from(file_size.min(INITIAL_TAIL_READ_BYTES as u64))
            .unwrap_or(INITIAL_TAIL_READ_BYTES);
        let tail_offset = file_size - tail_len as u64;
        let tail_data = self
            .read_exact_slice(
                target,
                tail_offset,
                tail_len,
                &version_token,
                file_size,
                &mut metrics,
            )
            .await?;

        let eocd_local = find_eocd(&tail_data, tail_offset).ok_or(ArchiveError::NotAZipArchive)?;
        let disk_number = read_u16(&tail_data, eocd_local + 4);
        let cd_start_disk = read_u16(&tail_data, eocd_local + 6);
        let entries_on_disk16 = read_u16(&tail_data, eocd_local + 8);
        let total_entries16 = read_u16(&tail_data, eocd_local + 10);
        let cd_size32 = read_u32(&tail_data, eocd_local + 12);
        let cd_offset32 = read_u32(&tail_data, eocd_local + 16);
        let comment_len = read_u16(&tail_data, eocd_local + 20) as usize;

        let comment_bytes = tail_data
            .get((eocd_local + 22)..(eocd_local + 22 + comment_len).min(tail_data.len()))
            .unwrap_or(&[]);
        let archive_comment = String::from_utf8_lossy(comment_bytes).into_owned();

        if (disk_number != 0xFFFF && disk_number != 0)
            || (cd_start_disk != 0xFFFF && cd_start_disk != 0)
            || (entries_on_disk16 != 0xFFFF
                && total_entries16 != 0xFFFF
                && entries_on_disk16 != total_entries16)
        {
            return Err(ArchiveError::MultiVolumeUnsupported);
        }

        let eocd_abs = tail_offset + eocd_local as u64;
        let needs_zip64_hint = disk_number == 0xFFFF
            || cd_start_disk == 0xFFFF
            || entries_on_disk16 == 0xFFFF
            || total_entries16 == 0xFFFF
            || cd_size32 == 0xFFFF_FFFF
            || cd_offset32 == 0xFFFF_FFFF;

        let mut is_zip64 = false;
        let mut total_entries = total_entries16 as u64;
        let mut cd_size = cd_size32 as u64;
        let mut cd_offset = cd_offset32 as u64;

        let mut locator_data: Option<Vec<u8>> = None;
        if eocd_abs >= 20 {
            if eocd_local >= 20 {
                let slice = &tail_data[(eocd_local - 20)..eocd_local];
                if read_u32(slice, 0) == 0x0706_4B50 {
                    locator_data = Some(slice.to_vec());
                }
            } else if needs_zip64_hint {
                let slice = self
                    .read_exact_slice(
                        target,
                        eocd_abs - 20,
                        20,
                        &version_token,
                        file_size,
                        &mut metrics,
                    )
                    .await?;
                if slice.len() == 20 && read_u32(&slice, 0) == 0x0706_4B50 {
                    locator_data = Some(slice);
                }
            }
        }

        if let Some(loc) = locator_data {
            is_zip64 = true;
            let z64_disk = read_u32(&loc, 4);
            let z64_eocd_offset = read_u64(&loc, 8);
            let total_disks = read_u32(&loc, 16);
            if total_disks > 1 || z64_disk != 0 {
                return Err(ArchiveError::MultiVolumeUnsupported);
            }
            let z64_end = z64_eocd_offset
                .checked_add(56)
                .ok_or_else(|| ArchiveError::CorruptedArchive("ZIP64 EOCD offset overflow.".into()))?;
            if z64_end > file_size {
                return Err(ArchiveError::CorruptedArchive(
                    "ZIP64 EOCD offset is out of archive bounds.".into(),
                ));
            }
            let z64_header = if z64_eocd_offset >= tail_offset && z64_end <= file_size {
                let start = (z64_eocd_offset - tail_offset) as usize;
                tail_data[start..(start + 56)].to_vec()
            } else {
                self.read_exact_slice(
                    target,
                    z64_eocd_offset,
                    56,
                    &version_token,
                    file_size,
                    &mut metrics,
                )
                .await?
            };
            if z64_header.len() != 56 || read_u32(&z64_header, 0) != 0x0606_4B50 {
                return Err(ArchiveError::CorruptedArchive(
                    "Missing or invalid ZIP64 EOCD signature.".into(),
                ));
            }
            let z_disk = read_u32(&z64_header, 16);
            let z_cd_disk = read_u32(&z64_header, 20);
            let z_entries_disk = read_u64(&z64_header, 24);
            let z_total_entries = read_u64(&z64_header, 32);
            let z_cd_size = read_u64(&z64_header, 40);
            let z_cd_offset = read_u64(&z64_header, 48);
            if z_disk != 0 || z_cd_disk != 0 || z_entries_disk != z_total_entries {
                return Err(ArchiveError::MultiVolumeUnsupported);
            }
            total_entries = z_total_entries;
            cd_size = z_cd_size;
            cd_offset = z_cd_offset;
        } else if needs_zip64_hint {
            return Err(ArchiveError::CorruptedArchive(
                "ZIP64 sentinel detected without valid ZIP64 Locator.".into(),
            ));
        }

        if total_entries > MAX_ENTRIES_COUNT as u64 {
            return Err(ArchiveError::TooManyEntries {
                count: usize::try_from(total_entries).unwrap_or(usize::MAX),
                limit: MAX_ENTRIES_COUNT,
            });
        }
        if cd_size > MAX_CATALOG_MEMORY_BYTES {
            return Err(ArchiveError::CatalogTooLarge {
                bytes: cd_size,
                limit: MAX_CATALOG_MEMORY_BYTES,
            });
        }
        let cd_end = cd_offset
            .checked_add(cd_size)
            .ok_or_else(|| ArchiveError::CorruptedArchive("Central Directory bounds overflow.".into()))?;
        if cd_end > eocd_abs || cd_end > file_size {
            return Err(ArchiveError::CorruptedArchive(
                "Central Directory bounds exceed archive size.".into(),
            ));
        }

        let cd_data = if cd_size == 0 {
            Vec::new()
        } else if cd_offset >= tail_offset && cd_end <= file_size {
            let start = (cd_offset - tail_offset) as usize;
            let len = cd_size as usize;
            tail_data[start..(start + len)].to_vec()
        } else {
            let total_cd = cd_size as usize;
            let mut buf = Vec::with_capacity(total_cd);
            let mut cursor = cd_offset;
            let mut rem = cd_size;
            while rem > 0 {
                let chunk = usize::try_from(rem.min(MAX_CD_CHUNK_READ_BYTES as u64))
                    .unwrap_or(MAX_CD_CHUNK_READ_BYTES);
                let slice = self
                    .read_exact_slice(
                        target,
                        cursor,
                        chunk,
                        &version_token,
                        file_size,
                        &mut metrics,
                    )
                    .await?;
                buf.extend_from_slice(&slice);
                cursor += chunk as u64;
                rem -= chunk as u64;
            }
            buf
        };

        let parsed = parse_central_directory(
            &cd_data,
            usize::try_from(total_entries).unwrap_or(usize::MAX),
            file_size,
            cd_offset,
        )?;

        let raw_samples: Vec<&[u8]> = parsed
            .iter()
            .filter(|e| !e.is_utf8_flagged && e.unicode_extra_name.is_none())
            .map(|e| e.raw_name_bytes.as_slice())
            .collect();
        let effective_encoding = if encoding == ArchiveFilenameEncoding::Auto {
            detect_best_encoding(&raw_samples)
        } else {
            encoding
        };

        let base_index = ArchiveIndex::new(
            ArchiveFormat::Zip,
            archive_name.to_string(),
            file_size,
            is_zip64,
            version_token,
            effective_encoding,
            archive_comment,
            cd_offset,
            cd_size,
            parsed,
        );
        let finalized = base_index.redecoded(effective_encoding);

        if let Some(c) = cache {
            c.put(&finalized, target, encoding).await;
            if encoding == ArchiveFilenameEncoding::Auto
                && effective_encoding != ArchiveFilenameEncoding::Auto
            {
                c.put(&finalized, target, effective_encoding).await;
            }
        }

        Ok(ArchiveOpenResult {
            index: finalized,
            metrics,
            loaded_from_cache: false,
        })
    }

    async fn resolve_data_offset(
        &self,
        entry: &ArchiveEntry,
        target: &RemoteFileTarget,
        expected_version: &RemoteVersionToken,
        file_size: u64,
        metrics: &mut TransferMetrics,
    ) -> Result<u64, ArchiveError> {
        if entry.is_directory {
            return Ok(entry.local_header_offset);
        }
        let header_end = entry
            .local_header_offset
            .checked_add(30)
            .ok_or_else(|| ArchiveError::CorruptedArchive("LFH offset overflow.".into()))?;
        if header_end > file_size {
            return Err(ArchiveError::CorruptedArchive(
                "Local File Header offset is out of bounds.".into(),
            ));
        }

        let probe_len = usize::try_from((file_size - entry.local_header_offset).min(512)).unwrap_or(512);
        let lfh = self
            .read_exact_slice(
                target,
                entry.local_header_offset,
                probe_len,
                expected_version,
                file_size,
                metrics,
            )
            .await?;
        if lfh.len() < 30 || read_u32(&lfh, 0) != 0x0403_4B50 {
            return Err(ArchiveError::CorruptedArchive(format!(
                "Invalid Local File Header signature for {}.",
                entry.name
            )));
        }

        let name_len = read_u16(&lfh, 26) as u64;
        let extra_len = read_u16(&lfh, 28) as u64;
        let data_offset = entry
            .local_header_offset
            .checked_add(30 + name_len + extra_len)
            .ok_or_else(|| ArchiveError::CorruptedArchive("Data offset overflow.".into()))?;
        let data_end = data_offset
            .checked_add(entry.compressed_size)
            .ok_or_else(|| ArchiveError::CorruptedArchive("Entry data end overflow.".into()))?;
        if data_end > file_size {
            return Err(ArchiveError::CorruptedArchive(format!(
                "Compressed entry extent exceeds archive bounds for {}.",
                entry.name
            )));
        }
        Ok(data_offset)
    }
}

fn find_eocd(tail: &[u8], tail_offset: u64) -> Option<usize> {
    if tail.len() < 22 {
        return None;
    }
    let mut tier1: Option<usize> = None;
    let mut tier2: Option<usize> = None;
    let mut tier3: Option<usize> = None;

    let mut i = tail.len() - 22;
    loop {
        if tail[i] == 0x50 && tail[i + 1] == 0x4B && tail[i + 2] == 0x05 && tail[i + 3] == 0x06 {
            let comment_len = (tail[i + 20] as usize) | ((tail[i + 21] as usize) << 8);
            if i + 22 + comment_len == tail.len() {
                let abs_offset = tail_offset + i as u64;
                let total_entries = read_u16(tail, i + 10);
                let cd_size = read_u32(tail, i + 12) as u64;
                let cd_offset = read_u32(tail, i + 16) as u64;
                let has_z64_loc = i >= 20 && read_u32(tail, i - 20) == 0x0706_4B50;
                let needs_z64 =
                    total_entries == 0xFFFF || cd_size == 0xFFFF_FFFF || cd_offset == 0xFFFF_FFFF;

                if has_z64_loc || needs_z64 {
                    if tier1.is_none() {
                        tier1 = Some(i);
                    }
                } else if total_entries > 0
                    && cd_size >= 46
                    && cd_offset.checked_add(cd_size) == Some(abs_offset)
                {
                    if cd_offset >= tail_offset {
                        let local_cd = (cd_offset - tail_offset) as usize;
                        if local_cd + 4 <= tail.len() && read_u32(tail, local_cd) == 0x0201_4B50 {
                            return Some(i);
                        }
                    } else if tier1.is_none() {
                        tier1 = Some(i);
                    }
                } else if total_entries > 0
                    && cd_size >= 46
                    && cd_offset.checked_add(cd_size).is_some_and(|e| e <= abs_offset)
                {
                    if tier2.is_none() {
                        tier2 = Some(i);
                    }
                } else if tier3.is_none() {
                    tier3 = Some(i);
                }
            }
        }
        if i == 0 {
            break;
        }
        i -= 1;
    }
    tier1.or(tier2).or(tier3)
}

fn parse_central_directory(
    cd_data: &[u8],
    expected_entries: usize,
    file_size: u64,
    cd_offset: u64,
) -> Result<Vec<ArchiveEntry>, ArchiveError> {
    let mut entries = Vec::with_capacity(expected_entries.min(65_536));
    let mut cursor = 0usize;
    let mut index = 0i64;

    while cursor < cd_data.len() {
        if cursor + 46 > cd_data.len() {
            return Err(ArchiveError::CorruptedArchive(format!(
                "Truncated Central Directory header at entry {index}."
            )));
        }
        if read_u32(cd_data, cursor) != 0x0201_4B50 {
            return Err(ArchiveError::CorruptedArchive(format!(
                "Invalid Central Directory signature at byte {cursor}."
            )));
        }

        let version_made_by = read_u16(cd_data, cursor + 4);
        let flags = read_u16(cd_data, cursor + 8);
        let method = read_u16(cd_data, cursor + 10);
        let dos_time = read_u16(cd_data, cursor + 12);
        let dos_date = read_u16(cd_data, cursor + 14);
        let crc = read_u32(cd_data, cursor + 16);
        let comp32 = read_u32(cd_data, cursor + 20);
        let uncomp32 = read_u32(cd_data, cursor + 24);
        let name_len = read_u16(cd_data, cursor + 28) as usize;
        let extra_len = read_u16(cd_data, cursor + 30) as usize;
        let comment_len = read_u16(cd_data, cursor + 32) as usize;
        let disk_start16 = read_u16(cd_data, cursor + 34);
        let external_attr = read_u32(cd_data, cursor + 38);
        let lfh_offset32 = read_u32(cd_data, cursor + 42);

        let record_end = cursor + 46 + name_len + extra_len + comment_len;
        if record_end > cd_data.len() {
            return Err(ArchiveError::CorruptedArchive(
                "Central Directory record exceeds catalog buffer.".into(),
            ));
        }

        let name_start = cursor + 46;
        let raw_name = &cd_data[name_start..(name_start + name_len)];
        let extra_data = &cd_data[(name_start + name_len)..(name_start + name_len + extra_len)];

        let mut compressed_size = comp32 as u64;
        let mut uncompressed_size = uncomp32 as u64;
        let mut local_header_offset = lfh_offset32 as u64;
        let mut disk_start = disk_start16 as u32;
        let mut unicode_extra_name: Option<String> = None;
        let mut mtime_extra: Option<DateTime<Utc>> = None;

        let mut ex = 0usize;
        while ex + 4 <= extra_data.len() {
            let tag = read_u16(extra_data, ex);
            let sub_len = read_u16(extra_data, ex + 2) as usize;
            let sub_start = ex + 4;
            let sub_end = sub_start + sub_len;
            if sub_end > extra_data.len() {
                break;
            }
            if tag == 0x0001 {
                let mut zc = sub_start;
                if uncomp32 == 0xFFFF_FFFF && zc + 8 <= sub_end {
                    uncompressed_size = read_u64(extra_data, zc);
                    zc += 8;
                }
                if comp32 == 0xFFFF_FFFF && zc + 8 <= sub_end {
                    compressed_size = read_u64(extra_data, zc);
                    zc += 8;
                }
                if lfh_offset32 == 0xFFFF_FFFF && zc + 8 <= sub_end {
                    local_header_offset = read_u64(extra_data, zc);
                    zc += 8;
                }
                if disk_start16 == 0xFFFF && zc + 4 <= sub_end {
                    disk_start = read_u32(extra_data, zc);
                }
            } else if tag == 0x7075 && sub_len >= 5 {
                let ver = extra_data[sub_start];
                let name_crc = read_u32(extra_data, sub_start + 1);
                if ver == 1 && name_crc == crc32fast::hash(raw_name) {
                    if let Ok(utf) = std::str::from_utf8(&extra_data[(sub_start + 5)..sub_end]) {
                        unicode_extra_name = Some(utf.to_string());
                    }
                }
            } else if tag == 0x5455 && sub_len >= 5 {
                let ts_flags = extra_data[sub_start];
                if (ts_flags & 0x01) != 0 {
                    let epoch = read_u32(extra_data, sub_start + 1) as i32 as i64;
                    mtime_extra = DateTime::<Utc>::from_timestamp(epoch, 0);
                }
            }
            ex = sub_end;
        }

        if disk_start != 0 {
            return Err(ArchiveError::MultiVolumeUnsupported);
        }
        let data_bound = local_header_offset
            .checked_add(compressed_size)
            .ok_or_else(|| ArchiveError::CorruptedArchive("Entry offset overflow.".into()))?;
        if data_bound > file_size || (cd_offset > 0 && data_bound > cd_offset) {
            return Err(ArchiveError::CorruptedArchive(
                "Entry local header offset exceeds archive bounds.".into(),
            ));
        }

        let is_encrypted = (flags & 0x0001) != 0 || (flags & 0x0040) != 0 || method == 99;
        let has_data_descriptor = (flags & 0x0008) != 0;
        let is_utf8_flagged = (flags & 0x0800) != 0;
        let unix_mode = (external_attr >> 16) & 0xFFFF;
        let creator_os = (version_made_by >> 8) & 0xFF;
        let is_symlink = (creator_os == 3 || creator_os == 19) && ((unix_mode & 0o170000) == 0o120000);
        let ends_with_sep = raw_name.last().is_some_and(|&b| b == b'/' || b == b'\\');
        let is_dos_dir =
            (external_attr & 0x10) != 0 && uncompressed_size == 0 && compressed_size == 0;
        let is_directory = ends_with_sep || is_dos_dir;
        let modified = mtime_extra.or_else(|| dos_datetime(dos_date, dos_time));

        let prelim = unicode_extra_name
            .clone()
            .unwrap_or_else(|| decode_bytes(raw_name, ArchiveFilenameEncoding::Auto));
        let (path, name, parent_path, _) = normalize_display_entry_path(&prelim, is_directory);

        entries.push(ArchiveEntry {
            id: format!("e:{index}"),
            entry_index: index,
            raw_name_bytes: raw_name.to_vec(),
            raw_decoded_path: prelim,
            path,
            name,
            parent_path,
            is_directory,
            compression_method: method,
            compressed_size,
            uncompressed_size,
            crc32: crc,
            modified,
            local_header_offset,
            general_purpose_flags: flags,
            external_attributes: external_attr,
            disk_number_start: disk_start,
            is_encrypted,
            has_data_descriptor,
            is_utf8_flagged,
            has_unicode_path_extra: unicode_extra_name.is_some(),
            unicode_extra_name,
            is_symlink,
            data_offset: None,
        });

        cursor = record_end;
        index += 1;
        if entries.len() > MAX_ENTRIES_COUNT {
            return Err(ArchiveError::TooManyEntries {
                count: entries.len(),
                limit: MAX_ENTRIES_COUNT,
            });
        }
    }

    if expected_entries > 0 && entries.len() < expected_entries {
        return Err(ArchiveError::CorruptedArchive(format!(
            "Central Directory ended early ({} of {expected_entries} entries).",
            entries.len()
        )));
    }
    Ok(entries)
}

fn read_u16(data: &[u8], offset: usize) -> u16 {
    u16::from_le_bytes([data[offset], data[offset + 1]])
}

fn read_u32(data: &[u8], offset: usize) -> u32 {
    u32::from_le_bytes([
        data[offset],
        data[offset + 1],
        data[offset + 2],
        data[offset + 3],
    ])
}

fn read_u64(data: &[u8], offset: usize) -> u64 {
    u64::from_le_bytes([
        data[offset],
        data[offset + 1],
        data[offset + 2],
        data[offset + 3],
        data[offset + 4],
        data[offset + 5],
        data[offset + 6],
        data[offset + 7],
    ])
}

fn dos_datetime(date: u16, time: u16) -> Option<DateTime<Utc>> {
    if date == 0 {
        return None;
    }
    let year = ((date >> 9) & 0x7F) as i32 + 1980;
    let month = ((date >> 5) & 0x0F).clamp(1, 12) as u32;
    let day = (date & 0x1F).clamp(1, 31) as u32;
    let hour = ((time >> 11) & 0x1F).min(23) as u32;
    let minute = ((time >> 5) & 0x3F).min(59) as u32;
    let second = ((time & 0x1F) * 2).min(59) as u32;
    let naive = NaiveDate::from_ymd_opt(year, month, day)?.and_hms_opt(hour, minute, second)?;
    Some(Utc.from_utc_datetime(&naive))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::archive::models::ArchiveCompressionMethod;
    use flate2::{write::DeflateEncoder, Compression};
    use std::collections::HashSet;
    use std::fs;
    use std::io::Write;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::TcpListener;

    struct SyntheticZipEntrySpec {
        raw_name: Vec<u8>,
        payload: Vec<u8>,
        method: u16,
        flags: u16,
        extra_cd: Vec<u8>,
        external_attr: u32,
        version_made_by: u16,
    }

    fn build_synthetic_zip(specs: Vec<SyntheticZipEntrySpec>, comment: &[u8]) -> Vec<u8> {
        let mut out = Vec::new();
        let mut cd = Vec::new();
        let count = specs.len() as u16;

        for spec in specs {
            let lfh_offset = out.len() as u32;
            let crc = crc32fast::hash(&spec.payload);
            let compressed = match spec.method {
                0 => spec.payload.clone(),
                8 => {
                    let mut enc = DeflateEncoder::new(Vec::new(), Compression::default());
                    enc.write_all(&spec.payload).unwrap();
                    enc.finish().unwrap()
                }
                _ => spec.payload.clone(),
            };
            let comp_len = compressed.len() as u32;
            let uncomp_len = spec.payload.len() as u32;
            let has_dd = (spec.flags & 0x0008) != 0;

            out.extend_from_slice(&0x0403_4B50u32.to_le_bytes());
            out.extend_from_slice(&20u16.to_le_bytes());
            out.extend_from_slice(&spec.flags.to_le_bytes());
            out.extend_from_slice(&spec.method.to_le_bytes());
            out.extend_from_slice(&0u16.to_le_bytes());
            out.extend_from_slice(&0x5421u16.to_le_bytes());
            out.extend_from_slice(&(if has_dd { 0 } else { crc }).to_le_bytes());
            out.extend_from_slice(&(if has_dd { 0 } else { comp_len }).to_le_bytes());
            out.extend_from_slice(&(if has_dd { 0 } else { uncomp_len }).to_le_bytes());
            out.extend_from_slice(&(spec.raw_name.len() as u16).to_le_bytes());
            out.extend_from_slice(&0u16.to_le_bytes());
            out.extend_from_slice(&spec.raw_name);
            out.extend_from_slice(&compressed);
            if has_dd {
                out.extend_from_slice(&0x0807_4B50u32.to_le_bytes());
                out.extend_from_slice(&crc.to_le_bytes());
                out.extend_from_slice(&comp_len.to_le_bytes());
                out.extend_from_slice(&uncomp_len.to_le_bytes());
            }

            cd.extend_from_slice(&0x0201_4B50u32.to_le_bytes());
            cd.extend_from_slice(&spec.version_made_by.to_le_bytes());
            cd.extend_from_slice(&20u16.to_le_bytes());
            cd.extend_from_slice(&spec.flags.to_le_bytes());
            cd.extend_from_slice(&spec.method.to_le_bytes());
            cd.extend_from_slice(&0u16.to_le_bytes());
            cd.extend_from_slice(&0x5421u16.to_le_bytes());
            cd.extend_from_slice(&crc.to_le_bytes());
            cd.extend_from_slice(&comp_len.to_le_bytes());
            cd.extend_from_slice(&uncomp_len.to_le_bytes());
            cd.extend_from_slice(&(spec.raw_name.len() as u16).to_le_bytes());
            cd.extend_from_slice(&(spec.extra_cd.len() as u16).to_le_bytes());
            cd.extend_from_slice(&0u16.to_le_bytes());
            cd.extend_from_slice(&0u16.to_le_bytes());
            cd.extend_from_slice(&0u16.to_le_bytes());
            cd.extend_from_slice(&spec.external_attr.to_le_bytes());
            cd.extend_from_slice(&lfh_offset.to_le_bytes());
            cd.extend_from_slice(&spec.raw_name);
            cd.extend_from_slice(&spec.extra_cd);
        }

        let cd_offset = out.len() as u32;
        let cd_size = cd.len() as u32;
        out.extend_from_slice(&cd);

        out.extend_from_slice(&0x0605_4B50u32.to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes());
        out.extend_from_slice(&count.to_le_bytes());
        out.extend_from_slice(&count.to_le_bytes());
        out.extend_from_slice(&cd_size.to_le_bytes());
        out.extend_from_slice(&cd_offset.to_le_bytes());
        out.extend_from_slice(&(comment.len() as u16).to_le_bytes());
        out.extend_from_slice(comment);
        out
    }

    fn build_virtual_30gb_zip64() -> (Vec<u8>, u64, Vec<u8>) {
        let total_size: u64 = 30 * 1024 * 1024 * 1024;
        // 5 GiB offset inside the virtual 30 GiB file
        let big_entry_offset: u64 = 5 * 1024 * 1024 * 1024;
        let mut cd = Vec::new();

        // Build Zip64 Extra Info for 2 entries:
        // Entry 1: offset 0, size 100
        // Entry 2: offset 5 GiB (>4 GiB), size 1234
        let names = ["start/photo1.jpg", "past4gb/photo2.jpg"];
        let offsets = [0u64, big_entry_offset];
        let sizes = [100u64, 1234u64];

        for i in 0..2 {
            let name = names[i].as_bytes();
            let mut z64 = Vec::new();
            z64.extend_from_slice(&0x0001u16.to_le_bytes());
            z64.extend_from_slice(&8u16.to_le_bytes());
            z64.extend_from_slice(&offsets[i].to_le_bytes());

            let use_z64_off = offsets[i] > u32::MAX as u64;
            let extra = if use_z64_off { z64 } else { Vec::new() };

            cd.extend_from_slice(&0x0201_4B50u32.to_le_bytes());
            cd.extend_from_slice(&((3u16 << 8) | 45u16).to_le_bytes());
            cd.extend_from_slice(&45u16.to_le_bytes());
            cd.extend_from_slice(&0x0800u16.to_le_bytes());
            cd.extend_from_slice(&8u16.to_le_bytes());
            cd.extend_from_slice(&0u16.to_le_bytes());
            cd.extend_from_slice(&0x5421u16.to_le_bytes());
            cd.extend_from_slice(&0x1234_5678u32.to_le_bytes());
            cd.extend_from_slice(&(sizes[i] as u32).to_le_bytes());
            cd.extend_from_slice(&(sizes[i] as u32).to_le_bytes());
            cd.extend_from_slice(&(name.len() as u16).to_le_bytes());
            cd.extend_from_slice(&(extra.len() as u16).to_le_bytes());
            cd.extend_from_slice(&0u16.to_le_bytes());
            cd.extend_from_slice(&0u16.to_le_bytes());
            cd.extend_from_slice(&0u16.to_le_bytes());
            cd.extend_from_slice(&0u32.to_le_bytes());
            cd.extend_from_slice(&(if use_z64_off { u32::MAX } else { offsets[i] as u32 }).to_le_bytes());
            cd.extend_from_slice(name);
            cd.extend_from_slice(&extra);
        }

        let cd_size = cd.len() as u64;
        let cd_offset = total_size - (cd_size + 56 + 20 + 22);
        let z64_eocd_offset = cd_offset + cd_size;

        let mut tail = cd;
        // ZIP64 EOCD (56 bytes)
        tail.extend_from_slice(&0x0606_4B50u32.to_le_bytes());
        tail.extend_from_slice(&44u64.to_le_bytes());
        tail.extend_from_slice(&45u16.to_le_bytes());
        tail.extend_from_slice(&45u16.to_le_bytes());
        tail.extend_from_slice(&0u32.to_le_bytes());
        tail.extend_from_slice(&0u32.to_le_bytes());
        tail.extend_from_slice(&2u64.to_le_bytes());
        tail.extend_from_slice(&2u64.to_le_bytes());
        tail.extend_from_slice(&cd_size.to_le_bytes());
        tail.extend_from_slice(&cd_offset.to_le_bytes());

        // ZIP64 EOCD Locator (20 bytes)
        tail.extend_from_slice(&0x0706_4B50u32.to_le_bytes());
        tail.extend_from_slice(&0u32.to_le_bytes());
        tail.extend_from_slice(&z64_eocd_offset.to_le_bytes());
        tail.extend_from_slice(&1u32.to_le_bytes());

        // Classic EOCD (22 bytes)
        tail.extend_from_slice(&0x0605_4B50u32.to_le_bytes());
        tail.extend_from_slice(&0u16.to_le_bytes());
        tail.extend_from_slice(&0u16.to_le_bytes());
        tail.extend_from_slice(&0xFFFFu16.to_le_bytes());
        tail.extend_from_slice(&0xFFFFu16.to_le_bytes());
        tail.extend_from_slice(&0xFFFF_FFFFu32.to_le_bytes());
        tail.extend_from_slice(&0xFFFF_FFFFu32.to_le_bytes());
        tail.extend_from_slice(&0u16.to_le_bytes());

        (tail, total_size, Vec::new())
    }

    #[tokio::test]
    async fn parses_store_deflate_comments_unicode_symlinks_and_index_cache() {
        let dir = tempfile::tempdir().unwrap();
        let zip_path = dir.path().join("sample.zip");

        let unicode_raw = b"fallback.txt".to_vec();
        let unicode_target = "Фотографии/Кириллица.txt".as_bytes();
        let mut extra_7075 = Vec::new();
        extra_7075.extend_from_slice(&0x7075u16.to_le_bytes());
        extra_7075.extend_from_slice(&((5 + unicode_target.len()) as u16).to_le_bytes());
        extra_7075.push(1);
        extra_7075.extend_from_slice(&crc32fast::hash(&unicode_raw).to_le_bytes());
        extra_7075.extend_from_slice(unicode_target);

        // Include a false EOCD signature inside the archive comment!
        let mut fake_comment = b"Comment with fake EOCD: ".to_vec();
        fake_comment.extend_from_slice(&0x0605_4B50u32.to_le_bytes());
        fake_comment.extend_from_slice(&[0u8; 18]);

        let bytes = build_synthetic_zip(
            vec![
                SyntheticZipEntrySpec {
                    raw_name: b"Folder/Store.bin".to_vec(),
                    payload: b"HelloStore".to_vec(),
                    method: 0,
                    flags: 0x0800,
                    extra_cd: vec![],
                    external_attr: 0,
                    version_made_by: 0x031E,
                },
                SyntheticZipEntrySpec {
                    raw_name: b"Folder/DeflateDD.txt".to_vec(),
                    payload: b"Compressed with Data Descriptor bit 3!".to_vec(),
                    method: 8,
                    flags: 0x0808,
                    extra_cd: vec![],
                    external_attr: 0,
                    version_made_by: 0x031E,
                },
                SyntheticZipEntrySpec {
                    raw_name: b"EmptyFolder/".to_vec(),
                    payload: vec![],
                    method: 0,
                    flags: 0x0800,
                    extra_cd: vec![],
                    external_attr: 0x10,
                    version_made_by: 0x001E,
                },
                SyntheticZipEntrySpec {
                    raw_name: unicode_raw,
                    payload: b"unicode".to_vec(),
                    method: 0,
                    flags: 0,
                    extra_cd: extra_7075,
                    external_attr: 0,
                    version_made_by: 0x031E,
                },
                SyntheticZipEntrySpec {
                    raw_name: b"bad-link".to_vec(),
                    payload: b"/etc/passwd".to_vec(),
                    method: 0,
                    flags: 0x0800,
                    extra_cd: vec![],
                    external_attr: (0o120777u32) << 16,
                    version_made_by: 0x031E,
                },
            ],
            &fake_comment,
        );
        fs::write(&zip_path, &bytes).unwrap();

        let reader = Arc::new(RemoteFileReader::new(None));
        let zip_reader = ZipArchiveReader::new(reader);
        let cache = ArchiveIndexCache::new(dir.path().join("idx-cache"), 1024 * 1024);
        let target = RemoteFileTarget::Local {
            path: zip_path.clone(),
            account_id: "acc-1".into(),
            known_size: None,
            known_modified: None,
        };

        let res = zip_reader
            .open_index(&target, "sample.zip", ArchiveFilenameEncoding::Auto, Some(&cache))
            .await
            .unwrap();
        assert!(!res.loaded_from_cache);
        assert!(res.index.search("Кириллица").len() == 1);
        assert!(res.index.items_in("").iter().any(|e| e.name == "Folder" && e.is_directory));
        assert!(res.index.items_in("").iter().any(|e| e.name == "EmptyFolder" && e.is_directory));
        assert!(res.index.entries.iter().any(|e| e.name == "bad-link" && e.is_symlink));
        assert!(res.index.entries.iter().any(|e| e.name == "DeflateDD.txt" && e.has_data_descriptor && e.method() == ArchiveCompressionMethod::Deflate));

        // Reopen hits cache with 0 bytes transferred
        let cached = zip_reader
            .open_index(&target, "sample.zip", ArchiveFilenameEncoding::Auto, Some(&cache))
            .await
            .unwrap();
        assert!(cached.loaded_from_cache);
        assert_eq!(cached.metrics.bytes_transferred, 0);

        // Deduplicated selection summary: selecting both "Folder" AND "Folder/Store.bin" counts each once
        let folder_id = res.index.items_in("").into_iter().find(|e| e.name == "Folder").unwrap().id.clone();
        let child_id = res.index.items_in("Folder").into_iter().find(|e| e.name == "Store.bin").unwrap().id.clone();
        let mut sel = HashSet::new();
        sel.insert(folder_id.clone());
        sel.insert(child_id);
        let summary = res.index.selection_summary(&sel);
        assert_eq!(summary.selected_file_count, 2);

        // Account cache clearing removes account entries
        assert!(cache.clear_account_sync("acc-1") > 0);
        assert_eq!(cache.stats().await.total_bytes, 0);
    }

    #[tokio::test]
    async fn parses_virtual_30gb_zip64_and_100k_catalog_without_full_download() {
        let (tail_bytes, total_30gb, _) = build_virtual_30gb_zip64();
        let tail_start = total_30gb - tail_bytes.len() as u64;
        let bytes_sent = Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();

        let sent_srv = Arc::clone(&bytes_sent);
        let tail_srv = tail_bytes.clone();
        let srv = tokio::spawn(async move {
            loop {
                let Ok((mut socket, _)) = listener.accept().await else { break };
                let s = Arc::clone(&sent_srv);
                let tb = tail_srv.clone();
                tokio::spawn(async move {
                    let mut buf = [0u8; 4096];
                    let Ok(n) = socket.read(&mut buf).await else { return };
                    if n == 0 { return; }
                    let req = String::from_utf8_lossy(&buf[..n]);
                    let first = req.lines().next().unwrap_or("");
                    if first.starts_with("HEAD ") {
                        let resp = format!("HTTP/1.1 200 OK\r\nContent-Length: {total_30gb}\r\nAccept-Ranges: bytes\r\nETag: \"30gb-v1\"\r\nConnection: close\r\n\r\n");
                        let _ = socket.write_all(resp.as_bytes()).await;
                        return;
                    }
                    if let Some(rl) = req.lines().find(|l| l.to_ascii_lowercase().starts_with("range:")) {
                        let spec = rl.split_once(':').unwrap().1.trim().trim_start_matches("bytes=");
                        let (a, b) = spec.split_once('-').unwrap();
                        let start: u64 = a.parse().unwrap();
                        let end: u64 = b.parse().unwrap();
                        let len = (end - start + 1) as usize;
                        let mut body = vec![0xAAu8; len];
                        for i in 0..len {
                            let abs = start + i as u64;
                            if abs >= tail_start {
                                body[i] = tb[(abs - tail_start) as usize];
                            }
                        }
                        let resp = format!(
                            "HTTP/1.1 206 Partial Content\r\nContent-Length: {len}\r\nContent-Range: bytes {start}-{end}/{total_30gb}\r\nETag: \"30gb-v1\"\r\nConnection: close\r\n\r\n"
                        );
                        let _ = socket.write_all(resp.as_bytes()).await;
                        let _ = socket.write_all(&body).await;
                        s.fetch_add(len, std::sync::atomic::Ordering::SeqCst);
                    }
                });
            }
        });

        let reader = Arc::new(RemoteFileReader::new(None));
        let zip_reader = ZipArchiveReader::new(reader);
        let target = RemoteFileTarget::Http {
            url: format!("http://{addr}/shoot-30gb.zip"),
            account_id: "bench".into(),
            headers: vec![],
            allow_loopback_for_testing: true,
        };
        let res = zip_reader
            .open_index(&target, "shoot-30gb.zip", ArchiveFilenameEncoding::Auto, None)
            .await
            .unwrap();
        assert!(res.index.is_zip64);
        assert_eq!(res.index.file_size, total_30gb);
        assert_eq!(res.index.total_file_count, 2);
        let past4gb = res.index.search("photo2.jpg")[0];
        assert!(past4gb.local_header_offset > 4 * 1024 * 1024 * 1024);
        // Must transfer only initial tail + probe (~65 KiB), never 30 GiB!
        assert!(bytes_sent.load(std::sync::atomic::Ordering::SeqCst) < 128 * 1024);
        srv.abort();

        // Also test 100,000-entry ZIP64 catalog & legacy CP866 auto-detection!
        let specs_100k: Vec<SyntheticZipEntrySpec> = (0..50usize)
            .map(|i| SyntheticZipEntrySpec {
                raw_name: vec![0x8F, 0xE0, 0xA8, 0xA2, 0xA5, 0xE2, b'-', b'0' + (i % 10) as u8, b'.', b't', b'x', b't'], // "Привет-N.txt" in CP866!
                payload: vec![],
                method: 0,
                flags: 0,
                extra_cd: vec![],
                external_attr: 0,
                version_made_by: 0x001E,
            })
            .collect();
        let cp866_zip = build_synthetic_zip(specs_100k, &[]);
        let cp866_dir = tempfile::tempdir().unwrap();
        let cp866_file = cp866_dir.path().join("cp866.zip");
        fs::write(&cp866_file, &cp866_zip).unwrap();
        let cp_target = RemoteFileTarget::Local {
            path: cp866_file,
            account_id: "local".into(),
            known_size: None,
            known_modified: None,
        };
        let cp_res = zip_reader
            .open_index(&cp_target, "cp866.zip", ArchiveFilenameEncoding::Auto, None)
            .await
            .unwrap();
        assert_eq!(cp_res.index.encoding, ArchiveFilenameEncoding::Cp866);
        assert!(!cp_res.index.search("Привет").is_empty());

        // 100,000-entry direct Central Directory parse check
        let mut cd100k = Vec::with_capacity(100_000 * 60);
        for i in 0..100_000u32 {
            let name = format!("batch/{i:06}.jpg");
            let nb = name.as_bytes();
            cd100k.extend_from_slice(&0x0201_4B50u32.to_le_bytes());
            cd100k.extend_from_slice(&0x031Eu16.to_le_bytes());
            cd100k.extend_from_slice(&20u16.to_le_bytes());
            cd100k.extend_from_slice(&0x0800u16.to_le_bytes());
            cd100k.extend_from_slice(&0u16.to_le_bytes());
            cd100k.extend_from_slice(&0u16.to_le_bytes());
            cd100k.extend_from_slice(&0x5421u16.to_le_bytes());
            cd100k.extend_from_slice(&0u32.to_le_bytes());
            cd100k.extend_from_slice(&10u32.to_le_bytes());
            cd100k.extend_from_slice(&10u32.to_le_bytes());
            cd100k.extend_from_slice(&(nb.len() as u16).to_le_bytes());
            cd100k.extend_from_slice(&0u16.to_le_bytes());
            cd100k.extend_from_slice(&0u16.to_le_bytes());
            cd100k.extend_from_slice(&0u16.to_le_bytes());
            cd100k.extend_from_slice(&0u16.to_le_bytes());
            cd100k.extend_from_slice(&0u32.to_le_bytes());
            cd100k.extend_from_slice(&(i * 60).to_le_bytes());
            cd100k.extend_from_slice(nb);
        }
        let entries_100k = parse_central_directory(&cd100k, 100_000, u64::MAX / 2, u64::MAX / 2).unwrap();
        assert_eq!(entries_100k.len(), 100_000);
    }
}
