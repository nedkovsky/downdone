use super::{
    ArchiveEntry, ArchiveError, ArchiveFilenameEncoding, ArchiveIndex, ArchiveIndexCache,
    ArchiveReader, ArchiveSelectionSummary, ZipArchiveReader,
};
use crate::preview::{reader::RemoteFileReader, RemoteFileTarget};
use std::{
    collections::{HashMap, HashSet},
    sync::Arc,
};
use tokio::sync::{Mutex, RwLock};
use tokio_util::sync::CancellationToken;
use uuid::Uuid;

#[derive(Debug, Clone)]
pub struct ArchiveOpenOutcome {
    pub session_id: String,
    pub index: ArchiveIndex,
    pub root_entries: Vec<ArchiveEntry>,
    pub loaded_from_cache: bool,
}

#[derive(Debug, Clone)]
pub struct OpenArchiveSession {
    pub target: RemoteFileTarget,
    pub index: ArchiveIndex,
}

pub struct ArchiveSessionManager {
    reader: Arc<RemoteFileReader>,
    cache: Arc<ArchiveIndexCache>,
    sessions: RwLock<HashMap<String, OpenArchiveSession>>,
    active_open_token: Mutex<Option<CancellationToken>>,
}

impl ArchiveSessionManager {
    pub fn new(reader: Arc<RemoteFileReader>, cache: Arc<ArchiveIndexCache>) -> Self {
        Self {
            reader,
            cache,
            sessions: RwLock::new(HashMap::new()),
            active_open_token: Mutex::new(None),
        }
    }

    pub async fn cancel_open(&self) {
        let mut guard = self.active_open_token.lock().await;
        if let Some(tok) = guard.take() {
            tok.cancel();
        }
    }

    pub async fn open(
        &self,
        target: RemoteFileTarget,
        archive_name: String,
        encoding: ArchiveFilenameEncoding,
    ) -> Result<ArchiveOpenOutcome, ArchiveError> {
        let cancel_token = CancellationToken::new();
        {
            let mut guard = self.active_open_token.lock().await;
            if let Some(prev) = guard.take() {
                prev.cancel();
            }
            *guard = Some(cancel_token.clone());
        }

        let zip_reader = ZipArchiveReader::new(Arc::clone(&self.reader));
        let open_res = tokio::select! {
            _ = cancel_token.cancelled() => Err(ArchiveError::Cancelled),
            res = zip_reader.open_index(&target, &archive_name, encoding, Some(&self.cache)) => res,
        };

        {
            let mut guard = self.active_open_token.lock().await;
            if guard.as_ref().is_some_and(|t| t.is_cancelled() || Arc::ptr_eq(&Arc::new(t.clone()), &Arc::new(cancel_token.clone()))) {
                *guard = None;
            }
        }
        if cancel_token.is_cancelled() {
            return Err(ArchiveError::Cancelled);
        }

        let opened = open_res?;
        let root_entries = opened.index.items_in("").into_iter().cloned().collect();
        let session_id = Uuid::new_v4().to_string();
        let mut guard = self.sessions.write().await;
        // Bound open sessions in memory to keep memory clean
        if guard.len() >= 16 {
            if let Some(oldest_key) = guard.keys().next().cloned() {
                guard.remove(&oldest_key);
            }
        }
        guard.insert(
            session_id.clone(),
            OpenArchiveSession {
                target,
                index: opened.index.clone(),
            },
        );
        Ok(ArchiveOpenOutcome {
            session_id,
            index: opened.index,
            root_entries,
            loaded_from_cache: opened.loaded_from_cache,
        })
    }

    pub async fn close(&self, session_id: &str) {
        self.sessions.write().await.remove(session_id);
    }

    pub async fn list_dir(&self, session_id: &str, folder_path: &str) -> Result<Vec<ArchiveEntry>, ArchiveError> {
        let guard = self.sessions.read().await;
        let session = guard
            .get(session_id)
            .ok_or_else(|| ArchiveError::OfflineOrUnavailable("Archive session expired.".into()))?;
        Ok(session.index.items_in(folder_path).into_iter().cloned().collect())
    }

    pub async fn search(&self, session_id: &str, query: &str) -> Result<Vec<ArchiveEntry>, ArchiveError> {
        let guard = self.sessions.read().await;
        let session = guard
            .get(session_id)
            .ok_or_else(|| ArchiveError::OfflineOrUnavailable("Archive session expired.".into()))?;
        Ok(session.index.search(query).into_iter().cloned().collect())
    }

    pub async fn selection_summary(
        &self,
        session_id: &str,
        selected_ids: &[String],
    ) -> Result<ArchiveSelectionSummary, ArchiveError> {
        let guard = self.sessions.read().await;
        let session = guard
            .get(session_id)
            .ok_or_else(|| ArchiveError::OfflineOrUnavailable("Archive session expired.".into()))?;
        let set: HashSet<String> = selected_ids.iter().cloned().collect();
        Ok(session.index.selection_summary(&set))
    }

    pub async fn redecode_encoding(
        &self,
        session_id: &str,
        encoding: ArchiveFilenameEncoding,
        current_folder: &str,
    ) -> Result<(ArchiveFilenameEncoding, Vec<ArchiveEntry>), ArchiveError> {
        let mut guard = self.sessions.write().await;
        let session = guard
            .get_mut(session_id)
            .ok_or_else(|| ArchiveError::OfflineOrUnavailable("Archive session expired.".into()))?;
        let next = session.index.redecoded(encoding);
        let eff = next.encoding;
        let entries = next.items_in(current_folder).into_iter().cloned().collect();
        session.index = next;
        Ok((eff, entries))
    }

    pub async fn get_session(&self, session_id: &str) -> Option<OpenArchiveSession> {
        self.sessions.read().await.get(session_id).cloned()
    }
}
