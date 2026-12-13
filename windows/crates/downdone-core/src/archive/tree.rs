use super::models::{ArchiveEntry, ArchiveFilenameEncoding, ArchiveFormat, ArchiveSelectionSummary};
use crate::preview::RemoteVersionToken;
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ArchiveIndex {
    pub format: ArchiveFormat,
    pub archive_name: String,
    pub file_size: u64,
    pub is_zip64: bool,
    pub version_token: RemoteVersionToken,
    pub encoding: ArchiveFilenameEncoding,
    pub comment: String,
    pub central_directory_offset: u64,
    pub central_directory_size: u64,
    pub entries: Vec<ArchiveEntry>,
    pub total_file_count: usize,
}

impl ArchiveIndex {
    #[allow(clippy::too_many_arguments)]
    pub fn new(
        format: ArchiveFormat,
        archive_name: String,
        file_size: u64,
        is_zip64: bool,
        version_token: RemoteVersionToken,
        encoding: ArchiveFilenameEncoding,
        comment: String,
        central_directory_offset: u64,
        central_directory_size: u64,
        entries: Vec<ArchiveEntry>,
    ) -> Self {
        let total_file_count = entries.iter().filter(|e| !e.is_directory).count();
        Self {
            format,
            archive_name,
            file_size,
            is_zip64,
            version_token,
            encoding,
            comment,
            central_directory_offset,
            central_directory_size,
            entries,
            total_file_count,
        }
    }

    pub fn items_in(&self, folder_path: &str) -> Vec<&ArchiveEntry> {
        let norm = normalize_display_folder(folder_path);
        self.entries
            .iter()
            .filter(|e| e.parent_path == norm)
            .collect()
    }

    pub fn search(&self, query: &str) -> Vec<&ArchiveEntry> {
        let trimmed = query.trim().to_lowercase();
        if trimmed.is_empty() {
            return self.entries.iter().collect();
        }
        self.entries
            .iter()
            .filter(|e| {
                e.name.to_lowercase().contains(&trimmed)
                    || e.path.to_lowercase().contains(&trimmed)
            })
            .collect()
    }

    pub fn expanded_entries(&self, selected_ids: &HashSet<String>) -> Vec<ArchiveEntry> {
        if selected_ids.is_empty() {
            return Vec::new();
        }
        let by_id: HashMap<&str, &ArchiveEntry> =
            self.entries.iter().map(|e| (e.id.as_str(), e)).collect();
        let mut selected_folders = Vec::new();
        let mut direct_ids = HashSet::new();

        for id in selected_ids {
            if let Some(item) = by_id.get(id.as_str()) {
                if item.is_directory {
                    selected_folders.push(item.path.as_str());
                }
                direct_ids.insert(id.as_str());
            }
        }

        let mut out = Vec::new();
        let mut seen = HashSet::new();
        for entry in &self.entries {
            let inside_folder = selected_folders.iter().any(|folder| {
                entry.path == *folder
                    || (entry.path.len() > folder.len()
                        && entry.path.starts_with(folder)
                        && entry.path.as_bytes()[folder.len()] == b'/')
            });
            if !(direct_ids.contains(entry.id.as_str()) || inside_folder) {
                continue;
            }
            let dedup_key = format!(
                "{}:{}#{}",
                if entry.is_directory { "d" } else { "f" },
                entry.path,
                entry.entry_index
            );
            if seen.insert(dedup_key) {
                out.push(entry.clone());
            }
        }
        out
    }

    pub fn selection_summary(&self, selected_ids: &HashSet<String>) -> ArchiveSelectionSummary {
        let expanded = self.expanded_entries(selected_ids);
        let mut file_count = 0usize;
        let mut folder_count = 0usize;
        let mut compressed = 0u64;
        let mut uncompressed = 0u64;
        for entry in expanded {
            if entry.is_directory {
                folder_count += 1;
            } else {
                file_count += 1;
                compressed = compressed.saturating_add(entry.compressed_size);
                uncompressed = uncompressed.saturating_add(entry.uncompressed_size);
            }
        }
        ArchiveSelectionSummary {
            selected_file_count: file_count,
            total_file_count: self.total_file_count,
            compressed_bytes: compressed,
            uncompressed_bytes: uncompressed,
            selected_folder_count: folder_count,
        }
    }

    pub fn redecoded(&self, new_encoding: ArchiveFilenameEncoding) -> Self {
        let real_entries: Vec<&ArchiveEntry> =
            self.entries.iter().filter(|e| e.entry_index >= 0).collect();
        let resolved = if new_encoding == ArchiveFilenameEncoding::Auto {
            let samples: Vec<&[u8]> = real_entries
                .iter()
                .filter(|e| !e.is_utf8_flagged && e.unicode_extra_name.is_none())
                .map(|e| e.raw_name_bytes.as_slice())
                .collect();
            detect_best_encoding(&samples)
        } else {
            new_encoding
        };

        let mut rebuilt = Vec::with_capacity(real_entries.len());
        for entry in real_entries {
            let decoded_raw = if let Some(u) = &entry.unicode_extra_name {
                u.clone()
            } else if entry.is_utf8_flagged {
                String::from_utf8_lossy(&entry.raw_name_bytes).into_owned()
            } else {
                decode_bytes(&entry.raw_name_bytes, resolved)
            };
            let (path, name, parent_path, ends_with_slash) =
                normalize_display_entry_path(&decoded_raw, entry.is_directory);
            let mut next = entry.clone();
            next.raw_decoded_path = decoded_raw;
            next.path = path;
            next.name = name;
            next.parent_path = parent_path;
            next.is_directory = entry.is_directory || ends_with_slash;
            rebuilt.push(next);
        }

        let with_dirs = synthesize_implicit_directories(rebuilt);
        Self::new(
            self.format,
            self.archive_name.clone(),
            self.file_size,
            self.is_zip64,
            self.version_token.clone(),
            resolved,
            self.comment.clone(),
            self.central_directory_offset,
            self.central_directory_size,
            with_dirs,
        )
    }
}

pub fn normalize_display_folder(folder: &str) -> String {
    folder
        .replace('\\', "/")
        .split('/')
        .filter(|s| !s.is_empty())
        .collect::<Vec<_>>()
        .join("/")
}

pub fn normalize_display_entry_path(raw: &str, declared_dir: bool) -> (String, String, String, bool) {
    let unified = raw.replace('\\', "/");
    let ends_with_slash = unified.ends_with('/');
    let mut parts: Vec<&str> = unified.split('/').filter(|s| !s.is_empty()).collect();
    while parts.first() == Some(&".") {
        parts.remove(0);
    }
    let clean = parts.join("/");
    let name = parts
        .last()
        .map(|s| (*s).to_string())
        .unwrap_or_else(|| if declared_dir { String::new() } else { raw.to_string() });
    let parent = if parts.len() > 1 {
        parts[..parts.len() - 1].join("/")
    } else {
        String::new()
    };
    (clean, name, parent, ends_with_slash)
}

pub fn synthesize_implicit_directories(real_entries: Vec<ArchiveEntry>) -> Vec<ArchiveEntry> {
    let mut existing_dirs = HashSet::new();
    let mut combined = Vec::with_capacity(real_entries.len());

    for entry in &real_entries {
        if entry.path.is_empty() {
            continue;
        }
        if entry.is_directory {
            if existing_dirs.insert(entry.path.clone()) {
                combined.push(entry.clone());
            }
        } else {
            combined.push(entry.clone());
        }
    }

    let mut implicit = Vec::new();
    for entry in &real_entries {
        if entry.path.is_empty() {
            continue;
        }
        let parts: Vec<&str> = entry.path.split('/').filter(|s| !s.is_empty()).collect();
        let limit = if entry.is_directory {
            parts.len()
        } else {
            parts.len().saturating_sub(1)
        };
        if limit == 0 {
            continue;
        }
        let mut current = Vec::new();
        for idx in 0..limit {
            current.push(parts[idx]);
            let dir_path = current.join("/");
            if existing_dirs.insert(dir_path.clone()) {
                let parent = if current.len() > 1 {
                    current[..current.len() - 1].join("/")
                } else {
                    String::new()
                };
                implicit.push(ArchiveEntry {
                    id: format!("vdir:{dir_path}"),
                    entry_index: -1,
                    raw_name_bytes: dir_path.as_bytes().to_vec(),
                    raw_decoded_path: format!("{dir_path}/"),
                    path: dir_path,
                    name: current[idx].to_string(),
                    parent_path: parent,
                    is_directory: true,
                    compression_method: 0,
                    compressed_size: 0,
                    uncompressed_size: 0,
                    crc32: 0,
                    modified: entry.modified,
                    local_header_offset: 0,
                    general_purpose_flags: 0,
                    external_attributes: 0,
                    disk_number_start: 0,
                    is_encrypted: false,
                    has_data_descriptor: false,
                    is_utf8_flagged: true,
                    has_unicode_path_extra: false,
                    unicode_extra_name: None,
                    is_symlink: false,
                    data_offset: None,
                });
            }
        }
    }
    combined.extend(implicit);
    combined
}

// High-byte lookup tables (0x80..0xFF) for DOS CP866, CP1251, and DOS CP437
const CP866_HIGH: [char; 128] = [
    'А','Б','В','Г','Д','Е','Ж','З','И','Й','К','Л','М','Н','О','П',
    'Р','С','Т','У','Ф','Х','Ц','Ч','Ш','Щ','Ъ','Ы','Ь','Э','Ю','Я',
    'а','б','в','г','д','е','ж','з','и','й','к','л','м','н','о','п',
    '░','▒','▓','│','┤','╡','╢','╖','╕','╣','║','╗','╝','╜','╛','┐',
    '└','┴','┬','├','─','┼','╞','╟','╚','╔','╩','╦','╠','═','╬','╧',
    '╨','╤','╥','╙','╘','╒','╓','╫','╪','┘','┌','█','▄','▌','▐','▀',
    'р','с','т','у','ф','х','ц','ч','ш','щ','ъ','ы','ь','э','ю','я',
    'Ё','ё','Є','є','Ї','ї','Ў','ў','°','∙','·','√','№','¤','■','\u{00A0}',
];

const CP1251_HIGH: [char; 128] = [
    'Ђ','Ѓ','‚','ѓ','„','…','†','‡','€','‰','Љ','‹','Њ','Ќ','Ћ','Џ',
    'ђ','‘','’','“','”','•','–','—','\u{FFFD}','™','љ','›','њ','ќ','ћ','џ',
    '\u{00A0}','Ў','ў','Ј','¤','Ґ','¦','§','Ё','©','Є','«','¬','\u{00AD}','®','Ї',
    '°','±','І','і','ґ','µ','¶','·','ё','№','є','»','ј','Ѕ','ѕ','ї',
    'А','Б','В','Г','Д','Е','Ж','З','И','Й','К','Л','М','Н','О','П',
    'Р','С','Т','У','Ф','Х','Ц','Ч','Ш','Щ','Ъ','Ы','Ь','Э','Ю','Я',
    'а','б','в','г','д','е','ж','з','и','й','к','л','м','н','о','п',
    'р','с','т','у','ф','х','ц','ч','ш','щ','ъ','ы','ь','э','ю','я',
];

const CP437_HIGH: [char; 128] = [
    'Ç','ü','é','â','ä','à','å','ç','ê','ë','è','ï','î','ì','Ä','Å',
    'É','æ','Æ','ô','ö','ò','û','ù','ÿ','Ö','Ü','¢','£','¥','₧','ƒ',
    'á','í','ó','ú','ñ','Ñ','ª','º','¿','⌐','¬','½','¼','¡','«','»',
    '░','▒','▓','│','┤','╡','╢','╖','╕','╣','║','╗','╝','╜','╛','┐',
    '└','┴','┬','├','─','┼','╞','╟','╚','╔','╩','╦','╠','═','╬','╧',
    '╨','╤','╥','╙','╘','╒','╓','╫','╪','┘','┌','█','▄','▌','▐','▀',
    'α','ß','Γ','π','Σ','σ','µ','τ','Φ','Θ','Ω','δ','∞','φ','ε','∩',
    '≡','±','≥','≤','⌠','⌡','÷','≈','°','∙','·','√','ⁿ','²','■','\u{00A0}',
];

pub fn decode_bytes(bytes: &[u8], encoding: ArchiveFilenameEncoding) -> String {
    match encoding {
        ArchiveFilenameEncoding::Auto | ArchiveFilenameEncoding::Utf8 => {
            if let Ok(s) = std::str::from_utf8(bytes) {
                s.to_string()
            } else {
                decode_table(bytes, &CP866_HIGH)
            }
        }
        ArchiveFilenameEncoding::Cp866 => decode_table(bytes, &CP866_HIGH),
        ArchiveFilenameEncoding::Cp1251 => decode_table(bytes, &CP1251_HIGH),
        ArchiveFilenameEncoding::Cp437 => decode_table(bytes, &CP437_HIGH),
        ArchiveFilenameEncoding::Latin1 => bytes.iter().map(|&b| b as char).collect(),
        ArchiveFilenameEncoding::ShiftJis => String::from_utf8_lossy(bytes).into_owned(),
    }
}

fn decode_table(bytes: &[u8], table: &[char; 128]) -> String {
    let mut out = String::with_capacity(bytes.len());
    for &b in bytes {
        if b < 0x80 {
            out.push(b as char);
        } else {
            out.push(table[(b - 0x80) as usize]);
        }
    }
    out
}

pub fn detect_best_encoding(samples: &[&[u8]]) -> ArchiveFilenameEncoding {
    let non_ascii: Vec<&[u8]> = samples
        .iter()
        .copied()
        .filter(|s| s.iter().any(|&b| b >= 0x80))
        .collect();
    if non_ascii.is_empty() {
        return ArchiveFilenameEncoding::Utf8;
    }
    if non_ascii.iter().all(|s| std::str::from_utf8(s).is_ok()) {
        return ArchiveFilenameEncoding::Utf8;
    }
    let s866 = score_cyrillic(&non_ascii, ArchiveFilenameEncoding::Cp866);
    let s1251 = score_cyrillic(&non_ascii, ArchiveFilenameEncoding::Cp1251);
    if s866 >= s1251 && s866 > 0 {
        ArchiveFilenameEncoding::Cp866
    } else if s1251 > s866 {
        ArchiveFilenameEncoding::Cp1251
    } else {
        ArchiveFilenameEncoding::Cp866
    }
}

fn score_cyrillic(samples: &[&[u8]], enc: ArchiveFilenameEncoding) -> i32 {
    let mut score = 0i32;
    for sample in samples {
        for ch in decode_bytes(sample, enc).chars() {
            let code = ch as u32;
            if (0x0410..=0x044F).contains(&code) || code == 0x0401 || code == 0x0451 {
                score += 3;
            } else if (0x2500..=0x259F).contains(&code) {
                score -= 4;
            } else if code == 0xFFFD {
                score -= 5;
            }
        }
    }
    score
}
