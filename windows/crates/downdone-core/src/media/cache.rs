use crate::media::{metadata::MediaMetadata, platforms::MediaPlatform};
use std::{
    collections::{HashMap, VecDeque},
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};

pub const DEFAULT_CACHE_TTL: Duration = Duration::from_secs(60);
pub const DEFAULT_MAX_ENTRIES: usize = 8;
pub const DEFAULT_MAX_TOTAL_FORMATS: usize = 1500;

/// Cache key combining exact normalized URL, platform family, and auth revision.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct MediaCacheKey {
    pub url: String,
    pub platform_family: String,
    pub auth_revision: u64,
}

impl MediaCacheKey {
    pub fn new(url: impl Into<String>, platform: MediaPlatform, auth_revision: u64) -> Self {
        Self {
            url: url.into(),
            platform_family: platform.family().to_string(),
            auth_revision,
        }
    }
}

struct CacheEntry {
    metadata: MediaMetadata,
    stored_at: Instant,
    format_count: usize,
}

struct CacheState {
    entries: HashMap<MediaCacheKey, CacheEntry>,
    order: VecDeque<MediaCacheKey>,
    total_formats: usize,
    revisions: HashMap<String, u64>,
}

type MonotonicClock = Arc<dyn Fn() -> Instant + Send + Sync>;

/// Short-lived in-memory cache for parsed `MediaMetadata`.
///
/// Enforces a 60-second monotonic TTL, max 8 entries, and max 1500 total formats across
/// all cached entries. Invalidating a platform family increments its auth revision and
/// evicts existing entries for that family.
pub struct MediaMetadataCache {
    ttl: Duration,
    max_entries: usize,
    max_total_formats: usize,
    now: MonotonicClock,
    state: Mutex<CacheState>,
}

impl Default for MediaMetadataCache {
    fn default() -> Self {
        Self::new()
    }
}

impl MediaMetadataCache {
    pub fn new() -> Self {
        Self::with_config(
            DEFAULT_CACHE_TTL,
            DEFAULT_MAX_ENTRIES,
            DEFAULT_MAX_TOTAL_FORMATS,
        )
    }

    pub fn with_config(ttl: Duration, max_entries: usize, max_total_formats: usize) -> Self {
        Self::with_clock(ttl, max_entries, max_total_formats, Arc::new(Instant::now))
    }

    pub fn with_clock(
        ttl: Duration,
        max_entries: usize,
        max_total_formats: usize,
        now: MonotonicClock,
    ) -> Self {
        Self {
            ttl: ttl.max(Duration::from_millis(1)),
            max_entries: max_entries.max(1),
            max_total_formats: max_total_formats.max(1),
            now,
            state: Mutex::new(CacheState {
                entries: HashMap::new(),
                order: VecDeque::new(),
                total_formats: 0,
                revisions: HashMap::new(),
            }),
        }
    }

    pub fn auth_revision(&self, family: &str) -> u64 {
        let state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        state.revisions.get(family).copied().unwrap_or(0)
    }

    /// Increments the auth revision for `family` and evicts all cached entries in that family.
    pub fn invalidate_family(&self, family: &str) -> u64 {
        let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let next = state
            .revisions
            .entry(family.to_string())
            .and_modify(|r| *r = r.saturating_add(1))
            .or_insert(1);
        let new_rev = *next;

        let to_remove: Vec<MediaCacheKey> = state
            .entries
            .keys()
            .filter(|k| k.platform_family == family)
            .cloned()
            .collect();
        for key in to_remove {
            Self::remove_key_locked(&mut state, &key);
        }
        new_rev
    }

    pub fn invalidate_url(&self, url: &str, platform: MediaPlatform) {
        let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let family = platform.family();
        let to_remove: Vec<MediaCacheKey> = state
            .entries
            .keys()
            .filter(|k| k.url == url && k.platform_family == family)
            .cloned()
            .collect();
        for key in to_remove {
            Self::remove_key_locked(&mut state, &key);
        }
    }

    pub fn clear(&self) {
        let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        state.entries.clear();
        state.order.clear();
        state.total_formats = 0;
    }

    pub fn len(&self) -> usize {
        let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        self.evict_expired_locked(&mut state, (self.now)());
        state.entries.len()
    }

    pub fn is_empty(&self) -> bool {
        self.len() == 0
    }

    pub fn total_formats(&self) -> usize {
        let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        self.evict_expired_locked(&mut state, (self.now)());
        state.total_formats
    }

    pub fn get(&self, url: &str, platform: MediaPlatform) -> Option<MediaMetadata> {
        let rev = self.auth_revision(platform.family());
        self.get_with_revision(url, platform, rev)
    }

    pub fn get_with_revision(
        &self,
        url: &str,
        platform: MediaPlatform,
        auth_revision: u64,
    ) -> Option<MediaMetadata> {
        let now = (self.now)();
        let key = MediaCacheKey::new(url, platform, auth_revision);
        let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        self.evict_expired_locked(&mut state, now);
        state.entries.get(&key).map(|e| e.metadata.clone())
    }

    pub fn put(
        &self,
        url: &str,
        platform: MediaPlatform,
        auth_revision: u64,
        metadata: MediaMetadata,
    ) {
        // Live streams and oversized format lists are never cached.
        let format_count = metadata.format_count();
        if metadata.is_live || format_count > self.max_total_formats {
            return;
        }
        let now = (self.now)();
        let key = MediaCacheKey::new(url, platform, auth_revision);
        let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        self.evict_expired_locked(&mut state, now);

        // Ignore stale puts whose auth_revision is already behind the current revision.
        let current_rev = state
            .revisions
            .get(&key.platform_family)
            .copied()
            .unwrap_or(0);
        if auth_revision < current_rev {
            return;
        }

        Self::remove_key_locked(&mut state, &key);
        state.entries.insert(
            key.clone(),
            CacheEntry {
                metadata,
                stored_at: now,
                format_count,
            },
        );
        state.order.push_back(key);
        state.total_formats += format_count;

        while state.entries.len() > self.max_entries
            || state.total_formats > self.max_total_formats
        {
            let Some(oldest) = state.order.pop_front() else {
                break;
            };
            if let Some(removed) = state.entries.remove(&oldest) {
                state.total_formats = state.total_formats.saturating_sub(removed.format_count);
            }
        }
    }

    fn evict_expired_locked(&self, state: &mut CacheState, now: Instant) {
        let expired: Vec<MediaCacheKey> = state
            .entries
            .iter()
            .filter_map(|(k, entry)| {
                let elapsed = now.saturating_duration_since(entry.stored_at);
                (elapsed >= self.ttl).then(|| k.clone())
            })
            .collect();
        for key in expired {
            Self::remove_key_locked(state, &key);
        }
    }

    fn remove_key_locked(state: &mut CacheState, key: &MediaCacheKey) {
        if let Some(removed) = state.entries.remove(key) {
            state.total_formats = state.total_formats.saturating_sub(removed.format_count);
            state.order.retain(|k| k != key);
        }
    }
}
