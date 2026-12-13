use super::{
    models::{ArchiveFilenameEncoding, MAX_INDEX_CACHE_BYTES},
    tree::ArchiveIndex,
};
use crate::preview::{RemoteFileTarget, RemoteVersionToken};
use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{collections::HashMap, fs, path::PathBuf};
use tokio::sync::Mutex;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ArchiveIndexCacheStats {
    pub total_bytes: u64,
    pub item_count: usize,
    pub max_bytes: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct ManifestEntry {
    key: String,
    account_id: String,
    provider_id: String,
    archive_path: String,
    version_id: String,
    encoding: String,
    byte_count: u64,
    last_accessed: DateTime<Utc>,
}

pub struct ArchiveIndexCache {
    root_dir: PathBuf,
    max_bytes: u64,
    entries: Mutex<HashMap<String, ManifestEntry>>,
}

impl ArchiveIndexCache {
    pub fn new(root_dir: PathBuf, max_bytes: u64) -> Self {
        let mut initial = HashMap::new();
        let _ = fs::create_dir_all(&root_dir);
        let manifest_path = root_dir.join("manifest.json");
        if let Ok(raw) = fs::read(&manifest_path) {
            if let Ok(list) = serde_json::from_slice::<Vec<ManifestEntry>>(&raw) {
                for item in list {
                    if root_dir.join(format!("{}.json", item.key)).exists() {
                        initial.insert(item.key.clone(), item);
                    }
                }
            }
        }
        Self {
            root_dir,
            max_bytes,
            entries: Mutex::new(initial),
        }
    }

    pub fn with_default_limit(root_dir: PathBuf) -> Self {
        Self::new(root_dir, MAX_INDEX_CACHE_BYTES)
    }

    pub fn cache_key(
        provider_id: &str,
        account_id: &str,
        archive_path: &str,
        version_id: &str,
        encoding: ArchiveFilenameEncoding,
    ) -> String {
        let composite = format!(
            "{provider_id}|{account_id}|{archive_path}|{version_id}|{}",
            encoding.as_str()
        );
        let mut hasher = Sha256::new();
        hasher.update(composite.as_bytes());
        format!("{:x}", hasher.finalize())
    }

    pub async fn get(
        &self,
        target: &RemoteFileTarget,
        version_token: &RemoteVersionToken,
        encoding: ArchiveFilenameEncoding,
    ) -> Option<ArchiveIndex> {
        if !version_token.is_strong() {
            return None;
        }
        let key = Self::cache_key(
            target.provider_key(),
            target.account_key(),
            &target.normalized_path(),
            &version_token.value,
            encoding,
        );
        let mut guard = self.entries.lock().await;
        let entry = guard.get(&key)?.clone();
        let file_path = self.root_dir.join(format!("{key}.json"));
        let Ok(raw) = fs::read(&file_path) else {
            guard.remove(&key);
            self.persist_manifest(&guard);
            return None;
        };
        let Ok(index) = serde_json::from_slice::<ArchiveIndex>(&raw) else {
            guard.remove(&key);
            let _ = fs::remove_file(&file_path);
            self.persist_manifest(&guard);
            return None;
        };
        if !index.version_token.matches(version_token) {
            guard.remove(&key);
            let _ = fs::remove_file(&file_path);
            self.persist_manifest(&guard);
            return None;
        }
        let mut updated = entry;
        updated.last_accessed = Utc::now();
        guard.insert(key, updated);
        self.persist_manifest(&guard);
        Some(index)
    }

    pub async fn put(
        &self,
        index: &ArchiveIndex,
        target: &RemoteFileTarget,
        encoding: ArchiveFilenameEncoding,
    ) {
        if !index.version_token.is_strong() {
            return;
        }
        let Ok(data) = serde_json::to_vec(index) else {
            return;
        };
        let byte_count = data.len() as u64;
        if byte_count > self.max_bytes {
            return;
        }
        let key = Self::cache_key(
            target.provider_key(),
            target.account_key(),
            &target.normalized_path(),
            &index.version_token.value,
            encoding,
        );
        let file_path = self.root_dir.join(format!("{key}.json"));
        if fs::create_dir_all(&self.root_dir).is_err() || fs::write(&file_path, &data).is_err() {
            return;
        }
        let mut guard = self.entries.lock().await;
        guard.insert(
            key.clone(),
            ManifestEntry {
                key,
                account_id: target.account_key().to_string(),
                provider_id: target.provider_key().to_string(),
                archive_path: target.normalized_path(),
                version_id: index.version_token.value.clone(),
                encoding: encoding.as_str().to_string(),
                byte_count,
                last_accessed: Utc::now(),
            },
        );
        self.evict_if_needed(&mut guard);
        self.persist_manifest(&guard);
    }

    pub async fn invalidate(&self, target: &RemoteFileTarget) {
        let p = target.provider_key();
        let a = target.account_key();
        let path = target.normalized_path();
        let mut guard = self.entries.lock().await;
        let doomed: Vec<String> = guard
            .values()
            .filter(|e| e.provider_id == p && e.account_id == a && e.archive_path == path)
            .map(|e| e.key.clone())
            .collect();
        if doomed.is_empty() {
            return;
        }
        for key in doomed {
            guard.remove(&key);
            let _ = fs::remove_file(self.root_dir.join(format!("{key}.json")));
        }
        self.persist_manifest(&guard);
    }

    pub fn clear_account_sync(&self, account_id: &str) -> u64 {
        let Ok(mut guard) = self.entries.try_lock() else {
            return 0;
        };
        let doomed: Vec<String> = guard
            .values()
            .filter(|e| e.account_id == account_id)
            .map(|e| e.key.clone())
            .collect();
        let mut freed = 0u64;
        for key in doomed {
            if let Some(removed) = guard.remove(&key) {
                freed = freed.saturating_add(removed.byte_count);
                let _ = fs::remove_file(self.root_dir.join(format!("{key}.json")));
            }
        }
        if freed > 0 {
            self.persist_manifest(&guard);
        }
        freed
    }

    pub async fn clear_all(&self) -> u64 {
        let mut guard = self.entries.lock().await;
        let mut freed = 0u64;
        for (key, entry) in guard.drain() {
            freed = freed.saturating_add(entry.byte_count);
            let _ = fs::remove_file(self.root_dir.join(format!("{key}.json")));
        }
        self.persist_manifest(&guard);
        freed
    }

    pub async fn stats(&self) -> ArchiveIndexCacheStats {
        let guard = self.entries.lock().await;
        let total = guard.values().map(|e| e.byte_count).sum();
        ArchiveIndexCacheStats {
            total_bytes: total,
            item_count: guard.len(),
            max_bytes: self.max_bytes,
        }
    }

    fn evict_if_needed(&self, guard: &mut HashMap<String, ManifestEntry>) {
        let mut total: u64 = guard.values().map(|e| e.byte_count).sum();
        if total <= self.max_bytes {
            return;
        }
        let mut items: Vec<ManifestEntry> = guard.values().cloned().collect();
        items.sort_by_key(|e| e.last_accessed);
        for item in items {
            if total <= self.max_bytes {
                break;
            }
            guard.remove(&item.key);
            let _ = fs::remove_file(self.root_dir.join(format!("{}.json", item.key)));
            total = total.saturating_sub(item.byte_count);
        }
    }

    fn persist_manifest(&self, guard: &HashMap<String, ManifestEntry>) {
        let list: Vec<&ManifestEntry> = guard.values().collect();
        if let Ok(raw) = serde_json::to_vec(&list) {
            let _ = fs::create_dir_all(&self.root_dir);
            let _ = fs::write(self.root_dir.join("manifest.json"), raw);
        }
    }
}
