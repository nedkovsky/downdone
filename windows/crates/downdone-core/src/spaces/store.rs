use super::limits::SPACE_LIMITS;
use super::models::{
    validate_identifier, SharedSpace, SpaceClosedTombstone, SpaceDeviceMember, SpaceInviteRecord,
    SpaceItem, SpaceLocalFileBinding, SpaceOperation,
};
use crate::stores::{save_json, StoreError};
use chrono::Utc;
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SharedSpaceStoreMeta {
    pub schema_version: u32,
    pub updated_at_ms: i64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SpaceRemoteRegistrationState {
    PendingOrUncertain,
    Registered,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SpaceRemoteRegistration {
    pub origin: String,
    pub organizer_device_id: String,
    pub state: SpaceRemoteRegistrationState,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct SharedSpaceDocument {
    pub space: SharedSpace,
    pub members: Vec<SpaceDeviceMember>,
    pub items: Vec<SpaceItem>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub canvas: Option<super::canvas::SpaceCanvasLayout>,
    pub op_log: Vec<SpaceOperation>,
    pub invites: Vec<SpaceInviteRecord>,
    #[serde(default)]
    pub compacted_through_sequence: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub remote_registration: Option<SpaceRemoteRegistration>,
}

#[derive(Debug, thiserror::Error)]
pub enum SharedSpaceStoreError {
    #[error("unsupported shared space schema version: {0}")]
    UnsupportedSchemaVersion(u32),
    #[error("unsupported canvas schema version: {0}")]
    UnsupportedCanvasVersion(u32),
    #[error("invalid space canvas: {0}")]
    InvalidCanvas(&'static str),
    #[error("invalid space identifier: {0}")]
    InvalidSpaceIdentifier(String),
    #[error("corrupt metadata: {0}")]
    CorruptMetadata(String),
    #[error("store error: {0}")]
    Store(#[from] StoreError),
    #[error("I/O error: {0}")]
    Io(#[from] std::io::Error),
    #[error("JSON error: {0}")]
    Json(#[from] serde_json::Error),
}

pub struct SharedSpaceStore {
    root_dir: PathBuf,
    spaces_dir: PathBuf,
    bindings_dir: PathBuf,
    meta_path: PathBuf,
    tombstones_path: PathBuf,
    guest_trust_path: PathBuf,
    // Across short-lived Tauri controllers, serialize catalog transactions before file I/O.
    pub(super) catalog_lock: Mutex<()>,
    // Never serialize invitation verifiers with the public document.
    pub(super) invite_secret_hashes: Mutex<HashMap<String, String>>,
    lock: Mutex<()>,
}

impl SharedSpaceStore {
    pub fn open(root_dir: impl AsRef<Path>) -> Result<Self, SharedSpaceStoreError> {
        let root_dir = root_dir.as_ref().to_path_buf();
        let spaces_dir = root_dir.join("spaces");
        let bindings_dir = root_dir.join("bindings");
        let meta_path = root_dir.join("store-meta.json");
        let tombstones_path = root_dir.join("tombstones.json");
        let guest_trust_path = root_dir.join("guest-trust.json");

        let store = Self {
            root_dir,
            spaces_dir,
            bindings_dir,
            meta_path,
            tombstones_path,
            guest_trust_path,
            catalog_lock: Mutex::new(()),
            invite_secret_hashes: Mutex::new(HashMap::new()),
            lock: Mutex::new(()),
        };
        store.prepare()?;
        Ok(store)
    }

    pub fn root_dir(&self) -> &Path {
        &self.root_dir
    }

    pub fn prepare(&self) -> Result<(), SharedSpaceStoreError> {
        let _guard = self.lock.lock().expect("store lock");
        ensure_private_dir(&self.root_dir)?;
        ensure_private_dir(&self.spaces_dir)?;
        ensure_private_dir(&self.bindings_dir)?;

        cleanup_tmp_files(&self.root_dir);
        cleanup_tmp_files(&self.spaces_dir);
        cleanup_tmp_files(&self.bindings_dir);

        if self.meta_path.exists() {
            let bytes = fs::read(&self.meta_path)?;
            let meta: SharedSpaceStoreMeta = serde_json::from_slice(&bytes)
                .map_err(|e| SharedSpaceStoreError::CorruptMetadata(e.to_string()))?;
            if meta.schema_version != SPACE_LIMITS.schema_version {
                return Err(SharedSpaceStoreError::UnsupportedSchemaVersion(
                    meta.schema_version,
                ));
            }
        } else {
            let meta = SharedSpaceStoreMeta {
                schema_version: SPACE_LIMITS.schema_version,
                updated_at_ms: Utc::now().timestamp_millis(),
            };
            save_json(&self.meta_path, &meta)?;
        }
        Ok(())
    }

    pub fn schema_version(&self) -> Result<u32, SharedSpaceStoreError> {
        let _guard = self.lock.lock().expect("store lock");
        let bytes = fs::read(&self.meta_path)?;
        let meta: SharedSpaceStoreMeta = serde_json::from_slice(&bytes)?;
        Ok(meta.schema_version)
    }

    pub fn save_space_document(
        &self,
        document: &SharedSpaceDocument,
    ) -> Result<(), SharedSpaceStoreError> {
        let _guard = self.lock.lock().expect("store lock");
        let path = self.space_file_path(&document.space.space_id)?;
        document.validate_canvas()?;
        save_json(&path, document)?;
        Ok(())
    }

    pub fn set_remote_registration(
        &self,
        space_id: &str,
        registration: SpaceRemoteRegistration,
    ) -> Result<(), SharedSpaceStoreError> {
        let _catalog_guard = self.catalog_lock.lock().expect("access controller lock");
        let _guard = self.lock.lock().expect("store lock");
        let path = self.space_file_path(space_id)?;
        if !path.exists() {
            return Err(SharedSpaceStoreError::Io(std::io::Error::new(
                std::io::ErrorKind::NotFound,
                "space document not found",
            )));
        }
        let bytes = fs::read(&path)?;
        let mut doc: SharedSpaceDocument = serde_json::from_slice(&bytes)?;
        doc.validate_canvas()?;
        doc.remote_registration = Some(registration);
        save_json(&path, &doc)?;
        Ok(())
    }

    pub fn load_space_document(
        &self,
        space_id: &str,
    ) -> Result<Option<SharedSpaceDocument>, SharedSpaceStoreError> {
        let _guard = self.lock.lock().expect("store lock");
        let path = self.space_file_path(space_id)?;
        if !path.exists() {
            return Ok(None);
        }
        let bytes = fs::read(path)?;
        let doc: SharedSpaceDocument = serde_json::from_slice(&bytes)?;
        doc.validate_canvas()?;
        Ok(Some(doc))
    }

    pub fn list_space_documents(&self) -> Result<Vec<SharedSpaceDocument>, SharedSpaceStoreError> {
        let _guard = self.lock.lock().expect("store lock");
        let mut docs = Vec::new();
        for entry in fs::read_dir(&self.spaces_dir)? {
            let entry = entry?;
            let path = entry.path();
            if path.extension().and_then(|e| e.to_str()) == Some("json")
                && !path
                    .file_name()
                    .and_then(|n| n.to_str())
                    .is_some_and(|n| n.contains(".tmp.") || n.starts_with('.'))
            {
                if let Ok(bytes) = fs::read(&path) {
                    if let Ok(doc) = serde_json::from_slice::<SharedSpaceDocument>(&bytes) {
                        if doc.validate_canvas().is_ok() {
                            docs.push(doc);
                        }
                    }
                }
            }
        }
        docs.sort_by(|a, b| b.space.created_at_ms.cmp(&a.space.created_at_ms));
        Ok(docs)
    }

    pub fn delete_space_document(&self, space_id: &str) -> Result<(), SharedSpaceStoreError> {
        let _guard = self.lock.lock().expect("store lock");
        let doc_path = self.space_file_path(space_id)?;
        let bindings_path = self.bindings_file_path(space_id)?;
        if doc_path.exists() {
            fs::remove_file(doc_path)?;
        }
        if bindings_path.exists() {
            fs::remove_file(bindings_path)?;
        }
        Ok(())
    }

    pub fn save_local_bindings(
        &self,
        space_id: &str,
        bindings: &[SpaceLocalFileBinding],
    ) -> Result<(), SharedSpaceStoreError> {
        let _guard = self.lock.lock().expect("store lock");
        let path = self.bindings_file_path(space_id)?;
        save_json(&path, bindings)?;
        Ok(())
    }

    pub fn load_local_bindings(
        &self,
        space_id: &str,
    ) -> Result<Vec<SpaceLocalFileBinding>, SharedSpaceStoreError> {
        let _guard = self.lock.lock().expect("store lock");
        let path = self.bindings_file_path(space_id)?;
        if !path.exists() {
            return Ok(Vec::new());
        }
        let bytes = fs::read(path)?;
        Ok(serde_json::from_slice(&bytes)?)
    }

    pub fn record_tombstone(
        &self,
        tombstone: &SpaceClosedTombstone,
    ) -> Result<(), SharedSpaceStoreError> {
        let _guard = self.lock.lock().expect("store lock");
        let mut list = self.load_tombstones_locked()?;
        if let Some(existing) = list.iter_mut().find(|t| t.space_id == tombstone.space_id) {
            *existing = tombstone.clone();
        } else {
            list.push(tombstone.clone());
        }
        save_json(&self.tombstones_path, &list)?;
        Ok(())
    }

    pub fn load_tombstones(&self) -> Result<Vec<SpaceClosedTombstone>, SharedSpaceStoreError> {
        let _guard = self.lock.lock().expect("store lock");
        self.load_tombstones_locked()
    }

    pub fn is_closed_space(&self, space_id: &str) -> Result<bool, SharedSpaceStoreError> {
        Ok(self
            .load_tombstones()?
            .iter()
            .any(|t| t.space_id == space_id))
    }

    fn load_tombstones_locked(&self) -> Result<Vec<SpaceClosedTombstone>, SharedSpaceStoreError> {
        if !self.tombstones_path.exists() {
            return Ok(Vec::new());
        }
        let bytes = fs::read(&self.tombstones_path)?;
        Ok(serde_json::from_slice(&bytes)?)
    }

    pub fn load_guest_trust_records(
        &self,
    ) -> Result<Vec<super::guest::SpaceGuestTrustRecord>, SharedSpaceStoreError> {
        let _guard = self.lock.lock().expect("store lock");
        self.load_guest_trust_records_locked()
    }

    pub fn find_guest_trust_record(
        &self,
        space_id: &str,
        origin: &str,
    ) -> Result<Option<super::guest::SpaceGuestTrustRecord>, SharedSpaceStoreError> {
        let _guard = self.lock.lock().expect("store lock");
        let list = self.load_guest_trust_records_locked()?;
        Ok(list
            .into_iter()
            .find(|r| r.space_id == space_id && r.origin == origin))
    }

    pub fn save_guest_trust_record(
        &self,
        record: &super::guest::SpaceGuestTrustRecord,
    ) -> Result<(), SharedSpaceStoreError> {
        let _guard = self.lock.lock().expect("store lock");
        let mut list = self.load_guest_trust_records_locked()?;
        if let Some(existing) = list
            .iter_mut()
            .find(|r| r.space_id == record.space_id && r.origin == record.origin)
        {
            *existing = record.clone();
        } else {
            list.push(record.clone());
        }
        save_json(&self.guest_trust_path, &list)?;
        Ok(())
    }

    pub fn revoke_guest_trust_record(
        &self,
        space_id: &str,
        origin: &str,
        now_ms: i64,
    ) -> Result<(), SharedSpaceStoreError> {
        let _guard = self.lock.lock().expect("store lock");
        let mut list = self.load_guest_trust_records_locked()?;
        if let Some(existing) = list
            .iter_mut()
            .find(|r| r.space_id == space_id && r.origin == origin)
        {
            existing.revoked = true;
            existing.last_verified_at_ms = now_ms;
            save_json(&self.guest_trust_path, &list)?;
        }
        Ok(())
    }

    fn load_guest_trust_records_locked(
        &self,
    ) -> Result<Vec<super::guest::SpaceGuestTrustRecord>, SharedSpaceStoreError> {
        if !self.guest_trust_path.exists() {
            return Ok(Vec::new());
        }
        let bytes = fs::read(&self.guest_trust_path)?;
        Ok(serde_json::from_slice(&bytes)?)
    }

    fn space_file_path(&self, space_id: &str) -> Result<PathBuf, SharedSpaceStoreError> {
        validate_safe_space_stem(space_id)?;
        Ok(self.spaces_dir.join(format!("{space_id}.json")))
    }

    fn bindings_file_path(&self, space_id: &str) -> Result<PathBuf, SharedSpaceStoreError> {
        validate_safe_space_stem(space_id)?;
        Ok(self.bindings_dir.join(format!("{space_id}.json")))
    }
}

fn validate_safe_space_stem(space_id: &str) -> Result<(), SharedSpaceStoreError> {
    validate_identifier(space_id, "space_id", 128)
        .map_err(|_| SharedSpaceStoreError::InvalidSpaceIdentifier(space_id.to_string()))?;
    if space_id.contains('/')
        || space_id.contains('\\')
        || space_id == "."
        || space_id == ".."
        || space_id.contains("..")
    {
        return Err(SharedSpaceStoreError::InvalidSpaceIdentifier(
            space_id.to_string(),
        ));
    }
    Ok(())
}

fn ensure_private_dir(path: &Path) -> Result<(), SharedSpaceStoreError> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::DirBuilderExt;
        let mut builder = fs::DirBuilder::new();
        builder.recursive(true).mode(0o700).create(path)?;
    }
    #[cfg(not(unix))]
    fs::create_dir_all(path)?;
    Ok(())
}

fn cleanup_tmp_files(dir: &Path) {
    let Ok(entries) = fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        if let Some(name) = path.file_name().and_then(|n| n.to_str()) {
            if name.contains(".tmp") || (name.starts_with(".downdone-") && name.ends_with(".tmp")) {
                let _ = fs::remove_file(path);
            }
        }
    }
}
