use super::{PreviewSourceTier, MAX_DISK_CACHE_BYTES};
use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    collections::HashMap,
    fs,
    path::{Path, PathBuf},
    sync::Mutex,
};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum PreviewCacheVariant {
    Thumbnail,
    Screen,
    Pdf,
}

impl PreviewCacheVariant {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Thumbnail => "thumbnail",
            Self::Screen => "screen",
            Self::Pdf => "pdf",
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PreviewCacheStats {
    pub total_bytes: u64,
    pub entry_count: usize,
    pub max_bytes: u64,
}

#[derive(Debug, Clone)]
pub struct PreviewCachedPayload {
    pub data: Vec<u8>,
    pub width: Option<u32>,
    pub height: Option<u32>,
    pub mime_type: String,
    pub source_tier: PreviewSourceTier,
    pub original_size: Option<u64>,
    pub bytes_transferred: u64,
    pub page_count: Option<u32>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct CacheEntry {
    key: String,
    account_hash: String,
    relative_file_path: String,
    byte_count: u64,
    last_accessed_at: DateTime<Utc>,
    width: Option<u32>,
    height: Option<u32>,
    mime_type: String,
    source_tier: PreviewSourceTier,
    original_size: Option<u64>,
    bytes_transferred: u64,
    page_count: Option<u32>,
}

#[derive(Debug, Default, Serialize, Deserialize)]
struct CacheIndex {
    version: u32,
    entries: HashMap<String, CacheEntry>,
}

pub struct PreviewCache {
    root_dir: PathBuf,
    max_bytes: u64,
    state: Mutex<CacheState>,
}

struct CacheState {
    loaded: bool,
    index: CacheIndex,
}

impl PreviewCache {
    pub fn new(root_dir: PathBuf, max_bytes: u64) -> Self {
        Self {
            root_dir,
            max_bytes: max_bytes.max(1024),
            state: Mutex::new(CacheState {
                loaded: false,
                index: CacheIndex {
                    version: 1,
                    entries: HashMap::new(),
                },
            }),
        }
    }

    pub fn with_default_limit(root_dir: PathBuf) -> Self {
        Self::new(root_dir, MAX_DISK_CACHE_BYTES)
    }

    pub fn root_dir(&self) -> &Path {
        &self.root_dir
    }

    pub fn cache_key(
        provider_id: &str,
        account_id: &str,
        path: &str,
        version_id: &str,
        variant: PreviewCacheVariant,
    ) -> String {
        let normalized = path.trim_matches('/');
        let material = format!(
            "{provider_id}\0{account_id}\0{normalized}\0{version_id}\0{}",
            variant.as_str()
        );
        sha256_hex(material.as_bytes())
    }

    pub fn account_hash(account_id: &str) -> String {
        sha256_hex(account_id.as_bytes())
    }

    pub async fn get(
        &self,
        provider_id: &str,
        account_id: &str,
        path: &str,
        version_id: &str,
        variant: PreviewCacheVariant,
    ) -> Option<PreviewCachedPayload> {
        let mut guard = self.state.lock().unwrap_or_else(|e| e.into_inner());
        ensure_loaded(&self.root_dir, &mut guard);

        let key = Self::cache_key(provider_id, account_id, path, version_id, variant);
        let entry = guard.index.entries.get(&key)?.clone();
        let file_path = self.root_dir.join(&entry.relative_file_path);

        let Ok(data) = fs::read(&file_path) else {
            guard.index.entries.remove(&key);
            let _ = fs::remove_file(&file_path);
            persist_index(&self.root_dir, &guard.index);
            return None;
        };

        if data.len() as u64 != entry.byte_count {
            guard.index.entries.remove(&key);
            let _ = fs::remove_file(&file_path);
            persist_index(&self.root_dir, &guard.index);
            return None;
        }

        if let Some(stored) = guard.index.entries.get_mut(&key) {
            stored.last_accessed_at = Utc::now();
        }
        persist_index(&self.root_dir, &guard.index);

        Some(PreviewCachedPayload {
            data,
            width: entry.width,
            height: entry.height,
            mime_type: entry.mime_type,
            source_tier: entry.source_tier,
            original_size: entry.original_size,
            bytes_transferred: entry.bytes_transferred,
            page_count: entry.page_count,
        })
    }

    #[allow(clippy::too_many_arguments)]
    pub async fn put(
        &self,
        data: &[u8],
        provider_id: &str,
        account_id: &str,
        path: &str,
        version_id: &str,
        variant: PreviewCacheVariant,
        width: Option<u32>,
        height: Option<u32>,
        mime_type: &str,
        source_tier: PreviewSourceTier,
        original_size: Option<u64>,
        bytes_transferred: u64,
        page_count: Option<u32>,
    ) {
        let byte_count = data.len() as u64;
        if byte_count == 0 || byte_count > self.max_bytes {
            return;
        }

        let mut guard = self.state.lock().unwrap_or_else(|e| e.into_inner());
        ensure_loaded(&self.root_dir, &mut guard);

        let key = Self::cache_key(provider_id, account_id, path, version_id, variant);
        let acc_hash = Self::account_hash(account_id);
        let account_dir = self.root_dir.join(&acc_hash);
        if fs::create_dir_all(&account_dir).is_err() {
            return;
        }

        let relative_file_path = format!("{acc_hash}/{key}.bin");
        let target_path = self.root_dir.join(&relative_file_path);
        if write_atomic(&target_path, data).is_err() {
            return;
        }

        guard.index.entries.insert(
            key.clone(),
            CacheEntry {
                key,
                account_hash: acc_hash,
                relative_file_path,
                byte_count,
                last_accessed_at: Utc::now(),
                width,
                height,
                mime_type: mime_type.to_string(),
                source_tier,
                original_size,
                bytes_transferred,
                page_count,
            },
        );

        evict_if_needed(&self.root_dir, &mut guard.index, self.max_bytes);
        persist_index(&self.root_dir, &guard.index);
    }

    pub async fn stats(&self) -> PreviewCacheStats {
        let mut guard = self.state.lock().unwrap_or_else(|e| e.into_inner());
        ensure_loaded(&self.root_dir, &mut guard);
        if prune_missing_files(&self.root_dir, &mut guard.index) {
            persist_index(&self.root_dir, &guard.index);
        }
        let total_bytes = guard
            .index
            .entries
            .values()
            .map(|e| e.byte_count)
            .sum::<u64>();
        PreviewCacheStats {
            total_bytes,
            entry_count: guard.index.entries.len(),
            max_bytes: self.max_bytes,
        }
    }

    pub fn clear_account_sync(&self, account_id: &str) -> u64 {
        let mut guard = self.state.lock().unwrap_or_else(|e| e.into_inner());
        ensure_loaded(&self.root_dir, &mut guard);
        let acc_hash = Self::account_hash(account_id);
        let keys: Vec<String> = guard
            .index
            .entries
            .iter()
            .filter_map(|(k, v)| (v.account_hash == acc_hash).then(|| k.clone()))
            .collect();
        let mut freed = 0u64;
        for key in keys {
            if let Some(removed) = guard.index.entries.remove(&key) {
                freed = freed.saturating_add(removed.byte_count);
                let _ = fs::remove_file(self.root_dir.join(&removed.relative_file_path));
            }
        }
        let _ = fs::remove_dir_all(self.root_dir.join(&acc_hash));
        persist_index(&self.root_dir, &guard.index);
        freed
    }

    pub async fn clear_account(&self, account_id: &str) -> u64 {
        self.clear_account_sync(account_id)
    }

    pub async fn clear_all(&self) -> u64 {
        let mut guard = self.state.lock().unwrap_or_else(|e| e.into_inner());
        ensure_loaded(&self.root_dir, &mut guard);
        let freed = guard
            .index
            .entries
            .values()
            .map(|e| e.byte_count)
            .sum::<u64>();
        guard.index.entries.clear();

        if let Ok(entries) = fs::read_dir(&self.root_dir) {
            for entry in entries.flatten() {
                let path = entry.path();
                if path.is_dir() {
                    let _ = fs::remove_dir_all(path);
                } else {
                    let _ = fs::remove_file(path);
                }
            }
        }

        persist_index(&self.root_dir, &guard.index);
        freed
    }
}

fn sha256_hex(input: &[u8]) -> String {
    let mut hasher = Sha256::new();
    hasher.update(input);
    hasher
        .finalize()
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect()
}

fn index_path(root: &Path) -> PathBuf {
    root.join("index.json")
}

fn ensure_loaded(root: &Path, state: &mut CacheState) {
    if state.loaded {
        return;
    }
    let _ = fs::create_dir_all(root);
    if let Ok(bytes) = fs::read(index_path(root)) {
        if let Ok(decoded) = serde_json::from_slice::<CacheIndex>(&bytes) {
            state.index = decoded;
        }
    }
    state.loaded = true;
}

fn persist_index(root: &Path, index: &CacheIndex) {
    let _ = fs::create_dir_all(root);
    if let Ok(bytes) = serde_json::to_vec(index) {
        let _ = write_atomic(&index_path(root), &bytes);
    }
}

fn write_atomic(path: &Path, data: &[u8]) -> std::io::Result<()> {
    let parent = path.parent().unwrap_or_else(|| Path::new("."));
    fs::create_dir_all(parent)?;
    let tmp = parent.join(format!(".tmp-{}", uuid::Uuid::new_v4()));
    fs::write(&tmp, data)?;
    if let Err(err) = fs::rename(&tmp, path) {
        let _ = fs::remove_file(&tmp);
        return Err(err);
    }
    Ok(())
}

fn evict_if_needed(root: &Path, index: &mut CacheIndex, max_bytes: u64) {
    let mut total = index.entries.values().map(|e| e.byte_count).sum::<u64>();
    if total <= max_bytes {
        return;
    }
    let mut entries: Vec<(String, DateTime<Utc>, u64, String)> = index
        .entries
        .iter()
        .map(|(k, v)| {
            (
                k.clone(),
                v.last_accessed_at,
                v.byte_count,
                v.relative_file_path.clone(),
            )
        })
        .collect();
    entries.sort_by_key(|item| item.1);
    for (key, _, size, rel) in entries {
        if total <= max_bytes {
            break;
        }
        index.entries.remove(&key);
        let _ = fs::remove_file(root.join(rel));
        total = total.saturating_sub(size);
    }
}

fn prune_missing_files(root: &Path, index: &mut CacheIndex) -> bool {
    let missing: Vec<String> = index
        .entries
        .iter()
        .filter_map(|(k, v)| (!root.join(&v.relative_file_path).is_file()).then(|| k.clone()))
        .collect();
    if missing.is_empty() {
        return false;
    }
    for k in missing {
        index.entries.remove(&k);
    }
    true
}
