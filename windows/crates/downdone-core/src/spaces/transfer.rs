use super::availability::{
    inspect_binding_with_source, verify_owned_original, verify_owned_original_async,
    SpaceFileAvailabilityReason, SpaceFileAvailabilityResolution, SpaceFileAvailabilityTracker,
    SpaceFileCatalogIndex, SpaceFileVerificationState, SpaceLocalFileSource,
    SpaceOwnerOriginalCheckOutcome, SystemSpaceLocalFileSource,
};
use super::crypto::{
    verify_transfer_grant, SpaceCryptoError, SpaceDeviceIdentity, SpaceGrantReplayGuard,
};
use super::limits::{SharedSpaceLimits, SPACE_LIMITS};
use super::models::{
    validate_relative_path, MembershipStatus, SpaceFileAvailability, SpaceFileMetadata,
    SpaceLocalFileBinding, SpaceState, SpaceTransferGrant,
};
use super::store::SharedSpaceStore;
use crate::stores::save_json;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::{HashMap, HashSet};
use std::fs::{self, File, OpenOptions};
use std::io::{Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::{Instant, UNIX_EPOCH};
use uuid::Uuid;

pub const DEFAULT_CHUNK_SIZE: usize = 65_536;
pub const TAIL_HASH_LENGTH: usize = 65_536;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SharedSpaceBindingHealth {
    Available,
    VolumeDisconnected,
    FileMoved,
    VersionChanged,
    AccessDenied,
}

impl SharedSpaceBindingHealth {
    pub fn as_file_availability(self) -> SpaceFileAvailability {
        match self {
            Self::Available => SpaceFileAvailability::Available,
            Self::VolumeDisconnected => SpaceFileAvailability::VolumeDisconnected,
            Self::FileMoved => SpaceFileAvailability::FileMoved,
            Self::VersionChanged => SpaceFileAvailability::VersionChanged,
            Self::AccessDenied => SpaceFileAvailability::AccessDenied,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SharedSpaceRelinkResult {
    Restored(SpaceLocalFileBinding),
    DifferentContent {
        size_bytes: u64,
        content_version: String,
        sha256_hex: String,
    },
}

#[derive(Debug, Clone, PartialEq, thiserror::Error)]
pub enum SharedSpaceTransferError {
    #[error("unauthorized transfer: {0}")]
    Unauthorized(String),
    #[error("item unavailable: {0:?}")]
    ItemUnavailable(SpaceFileAvailability),
    #[error("file verification pending")]
    VerificationPending,
    #[error("concurrency limit reached")]
    ConcurrencyLimitReached,
    #[error("transfer lease expired; paused")]
    LeaseExpiredPaused,
    #[error("revoked during transfer (latency {latency_ms:.3} ms)")]
    RevokedDuringTransfer { latency_ms: f64 },
    #[error("owner file modified during read")]
    ModifiedDuringRead,
    #[error("sha256 mismatch (expected {expected}, got {actual})")]
    Sha256Mismatch { expected: String, actual: String },
    #[error("clean restart required")]
    CleanRestartRequired,
    #[error("insufficient disk space")]
    InsufficientDiskSpace,
    #[error("concurrent writer blocked")]
    ConcurrentWriterBlocked,
    #[error("unsafe destination path")]
    UnsafeDestinationPath,
    #[error("I/O failed: {0}")]
    IoFailed(String),
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SharedSpaceResumeCheckpoint {
    pub space_id: String,
    pub item_id: String,
    pub content_version: String,
    pub total_bytes: u64,
    pub received_bytes: u64,
    pub tail_sha256_hex: String,
}

#[derive(Debug, Clone, PartialEq)]
pub struct SharedSpaceTransferMetrics {
    pub final_path: PathBuf,
    pub total_bytes: u64,
    pub resumed_from_offset: u64,
    pub retransmitted_bytes: u64,
    pub verified_sha256_hex: String,
    pub revocation_latency_ms: Option<f64>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SharedSpaceLargeOffsetCheck {
    pub virtual_size_bytes: u64,
    pub resume_offset: u64,
    pub remaining_bytes: u64,
    pub tail_window_start: u64,
    pub tail_window_length: u64,
    pub next_chunk_length: usize,
}

pub struct SharedSpaceTransferEngine<'a> {
    store: &'a SharedSpaceStore,
    limits: SharedSpaceLimits,
    active_writers: Mutex<HashSet<PathBuf>>,
    active_peer_transfers: Mutex<HashMap<String, usize>>,
    total_active_transfers: Mutex<usize>,
}

impl<'a> SharedSpaceTransferEngine<'a> {
    pub fn new(store: &'a SharedSpaceStore) -> Self {
        Self {
            store,
            limits: SPACE_LIMITS,
            active_writers: Mutex::new(HashSet::new()),
            active_peer_transfers: Mutex::new(HashMap::new()),
            total_active_transfers: Mutex::new(0),
        }
    }

    pub fn issue_transfer_grant(
        &self,
        space_id: &str,
        item_id: &str,
        requester_device_id: &str,
        transfer_id: Option<&str>,
        organizer_identity: &SpaceDeviceIdentity,
        now_ms: i64,
    ) -> Result<SpaceTransferGrant, SharedSpaceTransferError> {
        let _guard = self.store.catalog_lock.lock().expect("catalog lock");
        if self
            .store
            .is_closed_space(space_id)
            .map_err(|e| SharedSpaceTransferError::IoFailed(e.to_string()))?
        {
            return Err(SharedSpaceTransferError::Unauthorized("space_closed".into()));
        }
        let mut doc = self
            .store
            .load_space_document(space_id)
            .map_err(|e| SharedSpaceTransferError::IoFailed(e.to_string()))?
            .ok_or_else(|| SharedSpaceTransferError::Unauthorized("space_not_found".into()))?;

        if doc.space.state == SpaceState::Closed {
            return Err(SharedSpaceTransferError::Unauthorized("space_closed".into()));
        }
        if doc.space.state == SpaceState::Expired
            || doc.space.expires_at_ms.is_some_and(|exp| now_ms >= exp)
        {
            doc.space.state = SpaceState::Expired;
            let _ = self.store.save_space_document(&doc);
            return Err(SharedSpaceTransferError::Unauthorized("space_expired".into()));
        }
        if doc.space.state == SpaceState::Paused {
            return Err(SharedSpaceTransferError::Unauthorized("space_paused".into()));
        }
        if doc.space.organizer_device_id != organizer_identity.device_id {
            return Err(SharedSpaceTransferError::Unauthorized("not_organizer".into()));
        }

        let gen = doc.space.access_generation;
        let requester_ok = doc.members.iter().any(|m| {
            m.device_id == requester_device_id
                && m.status == MembershipStatus::Approved
                && m.access_generation == gen
        });
        if !requester_ok {
            return Err(SharedSpaceTransferError::Unauthorized(
                "requester_not_admitted".into(),
            ));
        }

        let item = doc
            .items
            .iter()
            .find(|i| i.item_id == item_id && !i.deleted)
            .ok_or(SharedSpaceTransferError::ItemUnavailable(
                SpaceFileAvailability::Unpublished,
            ))?;
        let file_meta = item.file.as_ref().ok_or(SharedSpaceTransferError::ItemUnavailable(
            SpaceFileAvailability::Unpublished,
        ))?;
        if file_meta.availability != SpaceFileAvailability::Available {
            return Err(SharedSpaceTransferError::ItemUnavailable(
                file_meta.availability,
            ));
        }

        let owner_ok = doc.members.iter().any(|m| {
            m.device_id == file_meta.source_device_id
                && m.status == MembershipStatus::Approved
                && m.access_generation == gen
        });
        if !owner_ok {
            return Err(SharedSpaceTransferError::Unauthorized(
                "owner_revoked".into(),
            ));
        }

        let grant = SpaceTransferGrant {
            grant_id: format!("g-{}", Uuid::new_v4()),
            space_id: space_id.to_string(),
            access_generation: gen,
            organizer_device_id: organizer_identity.device_id.clone(),
            requester_device_id: requester_device_id.to_string(),
            owner_device_id: file_meta.source_device_id.clone(),
            item_id: item_id.to_string(),
            content_version: file_meta.content_version.clone(),
            transfer_id: transfer_id
                .map(|s| s.to_string())
                .unwrap_or_else(|| format!("xfer-{}", Uuid::new_v4())),
            issued_at_ms: now_ms,
            expires_at_ms: grant_deadline(now_ms, doc.space.expires_at_ms, self.limits.transfer_lease_ttl_seconds)?,
            signature_b64: String::new(),
        };
        organizer_identity
            .sign_transfer_grant(grant)
            .map_err(|e| SharedSpaceTransferError::Unauthorized(e.to_string()))
    }

    pub fn cache_binding_sha256(
        &self,
        space_id: &str,
        item_id: &str,
    ) -> Result<SpaceLocalFileBinding, SharedSpaceTransferError> {
        let mut bindings = self
            .store
            .load_local_bindings(space_id)
            .map_err(|e| SharedSpaceTransferError::IoFailed(e.to_string()))?;
        let b = bindings
            .iter_mut()
            .find(|b| b.item_id == item_id)
            .ok_or(SharedSpaceTransferError::ItemUnavailable(
                SpaceFileAvailability::FileMoved,
            ))?;
        let p = Path::new(&b.local_path);
        if !p.exists() {
            return Err(SharedSpaceTransferError::ItemUnavailable(
                SpaceFileAvailability::FileMoved,
            ));
        }
        let sha = sha256_hex_of_file(p).map_err(|e| SharedSpaceTransferError::IoFailed(e.to_string()))?;
        b.verified_sha256_hex = Some(sha);
        let updated = b.clone();
        self.store
            .save_local_bindings(space_id, &bindings)
            .map_err(|e| SharedSpaceTransferError::IoFailed(e.to_string()))?;
        Ok(updated)
    }

    /// Read-only preparation step that evaluates effective availability without modifying the document.
    pub fn prepare_download(
        &self,
        space_id: &str,
        item_id: &str,
        requester_device_id: &str,
        availability_tracker: &SpaceFileAvailabilityTracker,
        organizer_online: Option<bool>,
        expected_binding_id: Option<&str>,
        now_ms: i64,
    ) -> Result<SpaceFileAvailabilityResolution, SharedSpaceTransferError> {
        if self
            .store
            .is_closed_space(space_id)
            .map_err(|e| SharedSpaceTransferError::IoFailed(e.to_string()))?
        {
            return Ok(SpaceFileAvailabilityResolution {
                effective_availability: Some(SpaceFileAvailability::AccessDenied),
                verification_state: SpaceFileVerificationState::NotApplicable,
                failed_health: None,
                reason: SpaceFileAvailabilityReason::SpaceClosed,
                can_request_download: false,
            });
        }
        let doc = self
            .store
            .load_space_document(space_id)
            .map_err(|e| SharedSpaceTransferError::IoFailed(e.to_string()))?
            .ok_or_else(|| SharedSpaceTransferError::Unauthorized("space_not_found".into()))?;
        let index = SpaceFileCatalogIndex::from_document(&doc, false);
        Ok(availability_tracker.evaluate(
            item_id,
            &index,
            requester_device_id,
            organizer_online,
            expected_binding_id,
            now_ms,
        ))
    }

    /// Organizer issues a short-lived signed `SpaceTransferGrant` (`<= 120s`) only when the
    /// live availability tracker confirms the specific owner session and version are verified.
    /// Never issues a grant solely on stored `availability == Available`.
    #[allow(clippy::too_many_arguments)]
    pub fn issue_verified_transfer_grant(
        &self,
        space_id: &str,
        item_id: &str,
        requester_device_id: &str,
        availability_tracker: &SpaceFileAvailabilityTracker,
        organizer_online: Option<bool>,
        expected_binding_id: Option<&str>,
        transfer_id: Option<&str>,
        organizer_identity: &SpaceDeviceIdentity,
        now_ms: i64,
    ) -> Result<SpaceTransferGrant, SharedSpaceTransferError> {
        self.issue_verified_grant_for_peers(
            space_id, item_id, requester_device_id, availability_tracker,
            organizer_online, expected_binding_id, transfer_id, organizer_identity, now_ms, &[],
        )
    }

    #[allow(clippy::too_many_arguments)]
    pub fn issue_verified_grant_for_peers(
        &self,
        space_id: &str,
        item_id: &str,
        requester_device_id: &str,
        availability_tracker: &SpaceFileAvailabilityTracker,
        organizer_online: Option<bool>,
        expected_binding_id: Option<&str>,
        transfer_id: Option<&str>,
        organizer_identity: &SpaceDeviceIdentity,
        now_ms: i64,
        expected_keys: &[(&str, &str)],
    ) -> Result<SpaceTransferGrant, SharedSpaceTransferError> {
        let _guard = self.store.catalog_lock.lock().expect("catalog lock");
        if self
            .store
            .is_closed_space(space_id)
            .map_err(|e| SharedSpaceTransferError::IoFailed(e.to_string()))?
        {
            return Err(SharedSpaceTransferError::Unauthorized("space_closed".into()));
        }
        let doc = self
            .store
            .load_space_document(space_id)
            .map_err(|e| SharedSpaceTransferError::IoFailed(e.to_string()))?
            .ok_or_else(|| SharedSpaceTransferError::Unauthorized("space_not_found".into()))?;
        let index = SpaceFileCatalogIndex::from_document(&doc, false);
        // Pin both authenticated channels against the same locked document used for issuance.
        if !expected_keys.is_empty() && (!super::host::is_local_organizer(&doc, organizer_identity)
            || expected_keys.iter().any(|(peer, key)| {
                !index.members_by_id.get(*peer).is_some_and(|member| member.public_key_b64 == *key)
            }))
        {
            return Err(SharedSpaceTransferError::Unauthorized("peer_key_changed".into()));
        }
        let resolution = availability_tracker.evaluate(
            item_id,
            &index,
            requester_device_id,
            organizer_online,
            expected_binding_id,
            now_ms,
        );
        if !resolution.can_request_download {
            return match resolution.reason {
                SpaceFileAvailabilityReason::SpaceClosed => {
                    Err(SharedSpaceTransferError::Unauthorized("space_closed".into()))
                }
                SpaceFileAvailabilityReason::SpaceExpired => {
                    Err(SharedSpaceTransferError::Unauthorized("space_expired".into()))
                }
                SpaceFileAvailabilityReason::SpacePaused => {
                    Err(SharedSpaceTransferError::Unauthorized("space_paused".into()))
                }
                SpaceFileAvailabilityReason::RequesterAccessDenied => Err(
                    SharedSpaceTransferError::Unauthorized("requester_not_admitted".into()),
                ),
                SpaceFileAvailabilityReason::OwnerAccessDenied => {
                    Err(SharedSpaceTransferError::Unauthorized("owner_revoked".into()))
                }
                SpaceFileAvailabilityReason::VerificationPending => {
                    Err(SharedSpaceTransferError::VerificationPending)
                }
                SpaceFileAvailabilityReason::NotFileItem
                | SpaceFileAvailabilityReason::ItemDeleted
                | SpaceFileAvailabilityReason::MissingFileMetadata
                | SpaceFileAvailabilityReason::Unpublished => Err(
                    SharedSpaceTransferError::ItemUnavailable(SpaceFileAvailability::Unpublished),
                ),
                SpaceFileAvailabilityReason::StoredUnavailable
                | SpaceFileAvailabilityReason::OrganizerOffline
                | SpaceFileAvailabilityReason::OwnerOffline
                | SpaceFileAvailabilityReason::VerificationFailed
                | SpaceFileAvailabilityReason::Available => {
                    Err(SharedSpaceTransferError::ItemUnavailable(
                        resolution
                            .effective_availability
                            .unwrap_or(SpaceFileAvailability::OwnerOffline),
                    ))
                }
            };
        }
        if doc.space.organizer_device_id != organizer_identity.device_id {
            return Err(SharedSpaceTransferError::Unauthorized("not_organizer".into()));
        }
        let item = index
            .items_by_id
            .get(item_id)
            .filter(|i| !i.deleted)
            .ok_or(SharedSpaceTransferError::ItemUnavailable(
                SpaceFileAvailability::Unpublished,
            ))?;
        let file_meta = item
            .file
            .as_ref()
            .ok_or(SharedSpaceTransferError::ItemUnavailable(
                SpaceFileAvailability::Unpublished,
            ))?;
        let grant = SpaceTransferGrant {
            grant_id: format!("g-{}", Uuid::new_v4()),
            space_id: space_id.to_string(),
            access_generation: doc.space.access_generation,
            organizer_device_id: organizer_identity.device_id.clone(),
            requester_device_id: requester_device_id.to_string(),
            owner_device_id: file_meta.source_device_id.clone(),
            item_id: item_id.to_string(),
            content_version: file_meta.content_version.clone(),
            transfer_id: transfer_id
                .map(|s| s.to_string())
                .unwrap_or_else(|| format!("xfer-{}", Uuid::new_v4())),
            issued_at_ms: now_ms,
            expires_at_ms: grant_deadline(now_ms, doc.space.expires_at_ms, self.limits.transfer_lease_ttl_seconds)?,
            signature_b64: String::new(),
        };
        organizer_identity
            .sign_transfer_grant(grant)
            .map_err(|e| SharedSpaceTransferError::Unauthorized(e.to_string()))
    }

    #[allow(clippy::too_many_arguments)]
    pub fn verify_and_report_local_original(
        &self,
        space_id: &str,
        item: &super::models::SpaceItem,
        local_device_id: &str,
        binding: &SpaceLocalFileBinding,
        connection_id: &str,
        access_generation: u64,
        check_sequence: u64,
        current_volume_id: Option<&str>,
        now_ms: i64,
        file_source: &dyn SpaceLocalFileSource,
    ) -> SpaceOwnerOriginalCheckOutcome {
        verify_owned_original(
            space_id,
            item,
            local_device_id,
            binding,
            connection_id,
            access_generation,
            check_sequence,
            current_volume_id,
            now_ms,
            file_source,
        )
    }

    #[allow(clippy::too_many_arguments)]
    pub async fn verify_and_report_local_original_async(
        &self,
        space_id: String,
        item: super::models::SpaceItem,
        local_device_id: String,
        binding: SpaceLocalFileBinding,
        connection_id: String,
        access_generation: u64,
        check_sequence: u64,
        current_volume_id: Option<String>,
        now_ms: i64,
        file_source: std::sync::Arc<dyn SpaceLocalFileSource>,
    ) -> Result<SpaceOwnerOriginalCheckOutcome, tokio::task::JoinError> {
        verify_owned_original_async(
            space_id,
            item,
            local_device_id,
            binding,
            connection_id,
            access_generation,
            check_sequence,
            current_volume_id,
            now_ms,
            file_source,
        )
        .await
    }

    pub fn inspect_local_binding(
        &self,
        binding: &SpaceLocalFileBinding,
        current_volume_id: Option<&str>,
    ) -> SharedSpaceBindingHealth {
        self.inspect_local_binding_with_source(
            binding,
            current_volume_id,
            &SystemSpaceLocalFileSource,
        )
    }

    pub fn inspect_local_binding_with_source(
        &self,
        binding: &SpaceLocalFileBinding,
        current_volume_id: Option<&str>,
        file_source: &dyn SpaceLocalFileSource,
    ) -> SharedSpaceBindingHealth {
        inspect_binding_with_source(
            binding,
            None,
            None,
            None,
            None,
            None,
            current_volume_id,
            file_source,
        )
        .health
    }

    pub fn relink_local_file(
        &self,
        space_id: &str,
        item_id: &str,
        candidate_path: &Path,
        candidate_volume_id: &str,
        candidate_volume_name: &str,
        now_ms: i64,
    ) -> Result<SharedSpaceRelinkResult, SharedSpaceTransferError> {
        let mut bindings = self
            .store
            .load_local_bindings(space_id)
            .map_err(|e| SharedSpaceTransferError::IoFailed(e.to_string()))?;
        let idx = bindings
            .iter()
            .position(|b| b.item_id == item_id)
            .ok_or(SharedSpaceTransferError::ItemUnavailable(
                SpaceFileAvailability::FileMoved,
            ))?;
        if !candidate_path.exists() {
            return Err(SharedSpaceTransferError::ItemUnavailable(
                SpaceFileAvailability::FileMoved,
            ));
        }
        let canonical = fs::canonicalize(candidate_path)
            .map_err(|_| SharedSpaceTransferError::ItemUnavailable(SpaceFileAvailability::AccessDenied))?;
        let meta = fs::metadata(&canonical)
            .map_err(|_| SharedSpaceTransferError::ItemUnavailable(SpaceFileAvailability::AccessDenied))?;
        let size = meta.len();
        let mod_ms = meta
            .modified()
            .ok()
            .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
            .map(|d| d.as_millis() as i64)
            .unwrap_or(0);
        let sha_hex = sha256_hex_of_file(&canonical)
            .map_err(|e| SharedSpaceTransferError::IoFailed(e.to_string()))?;

        let matches = if let Some(expected_sha) = bindings[idx].verified_sha256_hex.as_deref() {
            size == bindings[idx].expected_size_bytes && expected_sha.eq_ignore_ascii_case(&sha_hex)
        } else {
            size == bindings[idx].expected_size_bytes && mod_ms == bindings[idx].expected_modified_at_ms
        };

        if matches {
            bindings[idx].local_path = canonical.to_string_lossy().to_string();
            bindings[idx].volume_identifier = candidate_volume_id.to_string();
            bindings[idx].volume_name = candidate_volume_name.to_string();
            bindings[idx].expected_modified_at_ms = mod_ms;
            bindings[idx].verified_sha256_hex = Some(sha_hex);
            bindings[idx].readable = true;
            bindings[idx].last_checked_at_ms = now_ms;
            let restored = bindings[idx].clone();
            self.store
                .save_local_bindings(space_id, &bindings)
                .map_err(|e| SharedSpaceTransferError::IoFailed(e.to_string()))?;
            return Ok(SharedSpaceRelinkResult::Restored(restored));
        }

        Ok(SharedSpaceRelinkResult::DifferentContent {
            size_bytes: size,
            content_version: format!("v2-{size}-{mod_ms}"),
            sha256_hex: sha_hex,
        })
    }

    #[allow(clippy::too_many_arguments)]
    pub fn execute_direct_transfer<FRev, FNow>(
        &self,
        grant: &SpaceTransferGrant,
        organizer_public_key_b64: &str,
        expected_space_id: &str,
        expected_access_generation: u64,
        expected_requester_device_id: Option<&str>,
        owner_binding: &SpaceLocalFileBinding,
        owner_current_volume_id: Option<&str>,
        file_metadata: &SpaceFileMetadata,
        destination_dir: &Path,
        chunk_size: usize,
        checkpoint_path: Option<&Path>,
        replay_guard: Option<&SpaceGrantReplayGuard>,
        available_disk_bytes: Option<u64>,
        is_revoked: FRev,
        now_provider: FNow,
        interrupt_after_bytes: Option<u64>,
        mutate_source_after_bytes: Option<u64>,
    ) -> Result<SharedSpaceTransferMetrics, SharedSpaceTransferError>
    where
        FRev: Fn() -> bool,
        FNow: Fn() -> i64,
    {
        let initial_now = now_provider();
        let expected_owner = if owner_binding.space_id == expected_space_id {
            file_metadata.source_device_id.as_str()
        } else {
            ""
        };
        let expected_requester = expected_requester_device_id.unwrap_or(&grant.requester_device_id);
        if let Err(err) = verify_transfer_grant(
            grant,
            organizer_public_key_b64,
            expected_space_id,
            expected_access_generation,
            expected_owner,
            expected_requester,
            &owner_binding.item_id,
            &file_metadata.content_version,
            initial_now,
            &self.limits,
        ) {
            return match err {
                SpaceCryptoError::ExpiredGrant => Err(SharedSpaceTransferError::LeaseExpiredPaused),
                other => Err(SharedSpaceTransferError::Unauthorized(other.to_string())),
            };
        }

        if is_revoked() {
            return Err(SharedSpaceTransferError::RevokedDuringTransfer { latency_ms: 0.0 });
        }
        if let Some(guard) = replay_guard {
            guard
                .redeem(grant, initial_now)
                .map_err(|_| SharedSpaceTransferError::Unauthorized("grant_replay".into()))?;
        }

        self.acquire_transfer_slot(&grant.owner_device_id)?;
        let _slot_guard = SlotDrop {
            engine: self,
            peer_key: grant.owner_device_id.clone(),
        };

        if file_metadata.availability != SpaceFileAvailability::Available {
            return Err(SharedSpaceTransferError::ItemUnavailable(
                file_metadata.availability,
            ));
        }
        let detail = inspect_binding_with_source(
            owner_binding,
            Some(expected_space_id),
            Some(&grant.item_id),
            Some(&file_metadata.content_version),
            Some(file_metadata.size_bytes),
            file_metadata.sha256_hex.as_deref(),
            owner_current_volume_id,
            &SystemSpaceLocalFileSource,
        );
        match detail.health {
            SharedSpaceBindingHealth::Available => {}
            SharedSpaceBindingHealth::VolumeDisconnected => {
                return Err(SharedSpaceTransferError::ItemUnavailable(
                    SpaceFileAvailability::VolumeDisconnected,
                ))
            }
            SharedSpaceBindingHealth::FileMoved => {
                return Err(SharedSpaceTransferError::ItemUnavailable(
                    SpaceFileAvailability::FileMoved,
                ))
            }
            SharedSpaceBindingHealth::VersionChanged => {
                return Err(SharedSpaceTransferError::ItemUnavailable(
                    SpaceFileAvailability::VersionChanged,
                ))
            }
            SharedSpaceBindingHealth::AccessDenied => {
                return Err(SharedSpaceTransferError::ItemUnavailable(
                    SpaceFileAvailability::AccessDenied,
                ))
            }
        }

        validate_relative_path(&file_metadata.relative_path)
            .map_err(|_| SharedSpaceTransferError::UnsafeDestinationPath)?;
        let target_final_base = destination_dir.join(&file_metadata.relative_path);
        let part_path = PathBuf::from(format!("{}.downdone-part", target_final_base.display()));
        if let Some(parent) = part_path.parent() {
            fs::create_dir_all(parent)
                .map_err(|e| SharedSpaceTransferError::IoFailed(e.to_string()))?;
        }

        self.acquire_writer_lock(&part_path)?;
        let _writer_lock_guard = WriterLockDrop {
            engine: self,
            path: part_path.clone(),
        };

        let total_bytes = file_metadata.size_bytes;
        let mut resume_offset: u64 = 0;

        if let Some(cp_path) = checkpoint_path {
            if cp_path.exists() && part_path.exists() {
                let raw_cp = fs::read(cp_path)
                    .map_err(|e| SharedSpaceTransferError::IoFailed(e.to_string()))?;
                let cp: SharedSpaceResumeCheckpoint = serde_json::from_slice(&raw_cp)
                    .map_err(|_| SharedSpaceTransferError::CleanRestartRequired)?;
                let part_size = fs::metadata(&part_path)
                    .map(|m| m.len())
                    .unwrap_or(0);
                if cp.space_id != expected_space_id
                    || cp.item_id != grant.item_id
                    || cp.content_version != file_metadata.content_version
                    || cp.total_bytes != total_bytes
                    || cp.received_bytes == 0
                    || cp.received_bytes > part_size
                    || cp.received_bytes > total_bytes
                {
                    return Err(SharedSpaceTransferError::CleanRestartRequired);
                }
                let tail_len = cp.received_bytes.min(TAIL_HASH_LENGTH as u64) as usize;
                let actual_tail = sha256_hex_of_slice(&part_path, cp.received_bytes - tail_len as u64, tail_len)
                    .map_err(|e| SharedSpaceTransferError::IoFailed(e.to_string()))?;
                if !actual_tail.eq_ignore_ascii_case(&cp.tail_sha256_hex) {
                    return Err(SharedSpaceTransferError::CleanRestartRequired);
                }
                resume_offset = cp.received_bytes;
            }
        }

        let remaining = total_bytes.saturating_sub(resume_offset);
        if let Some(avail) = available_disk_bytes {
            if remaining > avail {
                return Err(SharedSpaceTransferError::InsufficientDiskSpace);
            }
        }

        let source_path = Path::new(&owner_binding.local_path);
        let expected_source_sha = sha256_hex_of_file(source_path)
            .map_err(|e| SharedSpaceTransferError::IoFailed(e.to_string()))?;

        let mut reader = File::open(source_path)
            .map_err(|e| SharedSpaceTransferError::IoFailed(e.to_string()))?;
        if resume_offset > 0 {
            reader
                .seek(SeekFrom::Start(resume_offset))
                .map_err(|e| SharedSpaceTransferError::IoFailed(e.to_string()))?;
        }

        let mut writer = OpenOptions::new()
            .create(true)
            .read(true)
            .write(true)
            .open(&part_path)
            .map_err(|e| SharedSpaceTransferError::IoFailed(e.to_string()))?;
        writer
            .set_len(resume_offset)
            .map_err(|e| SharedSpaceTransferError::IoFailed(e.to_string()))?;
        writer
            .seek(SeekFrom::Start(resume_offset))
            .map_err(|e| SharedSpaceTransferError::IoFailed(e.to_string()))?;

        let mut cursor = resume_offset;
        let mut new_transferred: u64 = 0;
        let mut injected_mutation_done = false;
        let step_max = chunk_size.max(1024);
        let mut buf = vec![0u8; step_max];

        while cursor < total_bytes {
            if is_revoked() {
                let t0 = Instant::now();
                let _ = writer.sync_all();
                let latency_ms = t0.elapsed().as_secs_f64() * 1000.0;
                return Err(SharedSpaceTransferError::RevokedDuringTransfer { latency_ms });
            }
            if now_provider() >= grant.expires_at_ms {
                let _ = writer.sync_all();
                if let Some(cp_path) = checkpoint_path {
                    if cursor > 0 {
                        let _ = save_checkpoint(
                            expected_space_id,
                            &grant.item_id,
                            &file_metadata.content_version,
                            total_bytes,
                            cursor,
                            &part_path,
                            cp_path,
                        );
                    }
                }
                return Err(SharedSpaceTransferError::LeaseExpiredPaused);
            }

            if let Some(mut_at) = mutate_source_after_bytes {
                if !injected_mutation_done && new_transferred >= mut_at {
                    injected_mutation_done = true;
                    if let Ok(mut f) = OpenOptions::new().write(true).open(source_path) {
                        let off = cursor.min(total_bytes.saturating_sub(1));
                        let _ = f.seek(SeekFrom::Start(off));
                        let _ = f.write_all(&[0xff]);
                        let _ = f.sync_all();
                    }
                }
            }

            let to_read = ((total_bytes - cursor).min(step_max as u64)) as usize;
            reader
                .read_exact(&mut buf[..to_read])
                .map_err(|_| SharedSpaceTransferError::ModifiedDuringRead)?;

            if let Ok(live_meta) = fs::metadata(source_path) {
                if live_meta.len() != owner_binding.expected_size_bytes {
                    return Err(SharedSpaceTransferError::ModifiedDuringRead);
                }
            }
            if injected_mutation_done {
                if let Ok(live_sha) = sha256_hex_of_file(source_path) {
                    if live_sha != expected_source_sha {
                        return Err(SharedSpaceTransferError::ModifiedDuringRead);
                    }
                }
            }

            writer
                .write_all(&buf[..to_read])
                .map_err(|e| SharedSpaceTransferError::IoFailed(e.to_string()))?;
            cursor += to_read as u64;
            new_transferred += to_read as u64;

            if let Some(drop_at) = interrupt_after_bytes {
                if new_transferred >= drop_at && cursor < total_bytes {
                    writer
                        .sync_all()
                        .map_err(|e| SharedSpaceTransferError::IoFailed(e.to_string()))?;
                    if let Some(cp_path) = checkpoint_path {
                        save_checkpoint(
                            expected_space_id,
                            &grant.item_id,
                            &file_metadata.content_version,
                            total_bytes,
                            cursor,
                            &part_path,
                            cp_path,
                        )?;
                    }
                    return Err(SharedSpaceTransferError::IoFailed(
                        "connection_interrupted".into(),
                    ));
                }
            }
        }

        writer
            .sync_all()
            .map_err(|e| SharedSpaceTransferError::IoFailed(e.to_string()))?;
        drop(writer);

        let live_end_sha = sha256_hex_of_file(source_path)
            .map_err(|e| SharedSpaceTransferError::IoFailed(e.to_string()))?;
        if live_end_sha != expected_source_sha {
            return Err(SharedSpaceTransferError::ModifiedDuringRead);
        }
        let part_final_sha = sha256_hex_of_file(&part_path)
            .map_err(|e| SharedSpaceTransferError::IoFailed(e.to_string()))?;
        if !part_final_sha.eq_ignore_ascii_case(&expected_source_sha) {
            return Err(SharedSpaceTransferError::Sha256Mismatch {
                expected: expected_source_sha,
                actual: part_final_sha,
            });
        }
        if let Some(meta_sha) = file_metadata.sha256_hex.as_deref() {
            if !part_final_sha.eq_ignore_ascii_case(meta_sha) {
                return Err(SharedSpaceTransferError::Sha256Mismatch {
                    expected: meta_sha.to_string(),
                    actual: part_final_sha,
                });
            }
        }

        let resolved_dest = unique_destination_path(&target_final_base);
        fs::rename(&part_path, &resolved_dest)
            .map_err(|e| SharedSpaceTransferError::IoFailed(e.to_string()))?;
        if let Some(cp_path) = checkpoint_path {
            if cp_path.exists() {
                let _ = fs::remove_file(cp_path);
            }
        }

        Ok(SharedSpaceTransferMetrics {
            final_path: resolved_dest,
            total_bytes,
            resumed_from_offset: resume_offset,
            retransmitted_bytes: 0,
            verified_sha256_hex: part_final_sha,
            revocation_latency_ms: None,
        })
    }

    pub fn verify_large_offset_64bit_math(
        virtual_size_bytes: u64,
        resume_offset: u64,
        chunk_size: usize,
    ) -> Result<SharedSpaceLargeOffsetCheck, SharedSpaceTransferError> {
        if resume_offset > virtual_size_bytes {
            return Err(SharedSpaceTransferError::CleanRestartRequired);
        }
        let remaining = virtual_size_bytes - resume_offset;
        let tail_len = resume_offset.min(TAIL_HASH_LENGTH as u64);
        let tail_start = resume_offset - tail_len;
        let next_chunk = remaining.min(chunk_size as u64) as usize;
        Ok(SharedSpaceLargeOffsetCheck {
            virtual_size_bytes,
            resume_offset,
            remaining_bytes: remaining,
            tail_window_start: tail_start,
            tail_window_length: tail_len,
            next_chunk_length: next_chunk,
        })
    }

    fn acquire_transfer_slot(&self, peer_key: &str) -> Result<(), SharedSpaceTransferError> {
        let mut peers = self.active_peer_transfers.lock().expect("peer slots");
        let mut total = self.total_active_transfers.lock().expect("total slots");
        let peer_count = peers.get(peer_key).copied().unwrap_or(0);
        if peer_count >= self.limits.max_concurrent_transfers_per_peer
            || *total >= self.limits.max_concurrent_transfers_total
        {
            return Err(SharedSpaceTransferError::ConcurrencyLimitReached);
        }
        peers.insert(peer_key.to_string(), peer_count + 1);
        *total += 1;
        Ok(())
    }

    fn release_transfer_slot(&self, peer_key: &str) {
        let mut peers = self.active_peer_transfers.lock().expect("peer slots");
        let mut total = self.total_active_transfers.lock().expect("total slots");
        if let Some(count) = peers.get(peer_key).copied() {
            if count <= 1 {
                peers.remove(peer_key);
            } else {
                peers.insert(peer_key.to_string(), count - 1);
            }
        }
        *total = total.saturating_sub(1);
    }

    fn acquire_writer_lock(&self, path: &Path) -> Result<(), SharedSpaceTransferError> {
        let mut writers = self.active_writers.lock().expect("writer locks");
        if !writers.insert(path.to_path_buf()) {
            return Err(SharedSpaceTransferError::ConcurrentWriterBlocked);
        }
        Ok(())
    }

    fn release_writer_lock(&self, path: &Path) {
        let mut writers = self.active_writers.lock().expect("writer locks");
        writers.remove(path);
    }
}

struct SlotDrop<'a, 'b> {
    engine: &'a SharedSpaceTransferEngine<'b>,
    peer_key: String,
}

impl Drop for SlotDrop<'_, '_> {
    fn drop(&mut self) {
        self.engine.release_transfer_slot(&self.peer_key);
    }
}

struct WriterLockDrop<'a, 'b> {
    engine: &'a SharedSpaceTransferEngine<'b>,
    path: PathBuf,
}

impl Drop for WriterLockDrop<'_, '_> {
    fn drop(&mut self) {
        self.engine.release_writer_lock(&self.path);
    }
}

fn save_checkpoint(
    space_id: &str,
    item_id: &str,
    content_version: &str,
    total_bytes: u64,
    received_bytes: u64,
    part_path: &Path,
    cp_path: &Path,
) -> Result<(), SharedSpaceTransferError> {
    let tail_len = received_bytes.min(TAIL_HASH_LENGTH as u64) as usize;
    let tail_sha = sha256_hex_of_slice(part_path, received_bytes - tail_len as u64, tail_len)
        .map_err(|e| SharedSpaceTransferError::IoFailed(e.to_string()))?;
    let cp = SharedSpaceResumeCheckpoint {
        space_id: space_id.to_string(),
        item_id: item_id.to_string(),
        content_version: content_version.to_string(),
        total_bytes,
        received_bytes,
        tail_sha256_hex: tail_sha,
    };
    save_json(cp_path, &cp).map_err(|e| SharedSpaceTransferError::IoFailed(e.to_string()))
}

pub fn sha256_hex_of_file(path: &Path) -> std::io::Result<String> {
    let mut f = File::open(path)?;
    let mut hasher = Sha256::new();
    let mut buf = [0u8; 256 * 1024];
    loop {
        let n = f.read(&mut buf)?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
    }
    let digest = hasher.finalize();
    let mut out = String::with_capacity(64);
    for b in digest {
        out.push_str(&format!("{b:02x}"));
    }
    Ok(out)
}

pub fn sha256_hex_of_slice(path: &Path, offset: u64, length: usize) -> std::io::Result<String> {
    let mut f = File::open(path)?;
    f.seek(SeekFrom::Start(offset))?;
    let mut remaining = length;
    let mut hasher = Sha256::new();
    let mut buf = [0u8; 65_536];
    while remaining > 0 {
        let step = remaining.min(buf.len());
        let n = f.read(&mut buf[..step])?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
        remaining -= n;
    }
    let digest = hasher.finalize();
    let mut out = String::with_capacity(64);
    for b in digest {
        out.push_str(&format!("{b:02x}"));
    }
    Ok(out)
}

pub fn unique_destination_path(preferred: &Path) -> PathBuf {
    if !preferred.exists() {
        return preferred.to_path_buf();
    }
    let parent = preferred.parent().unwrap_or_else(|| Path::new("."));
    let stem = preferred
        .file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or("file");
    let ext = preferred.extension().and_then(|e| e.to_str());
    for n in 2..10_000 {
        let name = match ext {
            Some(ext) if !ext.is_empty() => format!("{stem} ({n}).{ext}"),
            _ => format!("{stem} ({n})"),
        };
        let candidate = parent.join(name);
        if !candidate.exists() {
            return candidate;
        }
    }
    parent.join(format!("{stem}-{}", Uuid::new_v4()))
}

fn grant_deadline(now: i64, space_expiry: Option<i64>, seconds: i64) -> Result<i64, SharedSpaceTransferError> {
    let seconds = seconds.min(super::limits::SPACE_LIMITS.transfer_lease_ttl_seconds);
    if now < 0 || seconds <= 0 {
        return Err(SharedSpaceTransferError::LeaseExpiredPaused);
    }
    let deadline = now.saturating_add(seconds * 1000).min(space_expiry.unwrap_or(i64::MAX));
    if deadline <= now {
        return Err(SharedSpaceTransferError::LeaseExpiredPaused);
    }
    Ok(deadline)
}

#[test]
fn grant_deadline_respects_room_expiry_and_clock_limits() {
    assert_eq!(grant_deadline(10, Some(11), 120).unwrap(), 11);
    assert_eq!(grant_deadline(10, None, i64::MAX).unwrap(), 120010);
    assert_eq!(grant_deadline(i64::MAX - 1, None, 120).unwrap(), i64::MAX);
    assert!(grant_deadline(i64::MAX, None, 120).is_err());
    assert!(grant_deadline(10, Some(10), 120).is_err());
}
