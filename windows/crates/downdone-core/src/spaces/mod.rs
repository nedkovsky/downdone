pub mod access;
pub mod availability;
pub mod canvas;
pub mod crypto;
pub mod drag;
pub mod guest;
pub mod host;
pub mod intake;
pub mod invite;
pub mod limits;
pub mod models;
pub mod store;
pub mod sync;
pub mod thumbnails;
pub mod transfer;

pub use access::{CreatedSharedSpaceResult, SharedSpaceAccessAction, SharedSpaceAccessController, SharedSpaceAccessError};
pub use availability::{
    binding_fingerprint, inspect_binding_with_source, verify_owned_original,
    verify_owned_original_async, SpaceFileAvailabilityReason, SpaceFileAvailabilityResolution,
    SpaceFileAvailabilityTracker, SpaceFileCatalogIndex, SpaceFileIdentity, SpaceFileReadStream,
    SpaceFileSourceError, SpaceFileStat, SpaceFileVerificationReport, SpaceFileVerificationState,
    SpaceLocalFileSource, SpaceOwnerConnectionSession, SpaceOwnerOriginalCheckOutcome,
    SpaceOwnerOriginalVerificationDetail, SpaceVerificationApplyOutcome,
    SpaceVerificationRejectionReason, SystemSpaceLocalFileSource,
};
pub use canvas::{
    CanvasArrangePlan, CanvasArrangeTarget, CanvasBounds, CanvasItemPlacement, CanvasPoint, SpaceCanvasError, SpaceCanvasLayout, SpaceCanvasZone,
};
pub use crypto::{
    canonical_grant_bytes, canonical_operation_bytes, normalize_verified_origin,
    validate_host_token, verify_operation, verify_signature, verify_transfer_grant,
    InMemorySpaceKeyStore, SecretStoreSpaceKeyStore, SpaceCryptoError, SpaceDeviceIdentity,
    SpaceGrantReplayGuard, SpaceHostCredential, SpaceKeyStore, StoredSpaceIdentityRecord,
};
pub use invite::{SharedSpaceInviteLink, SharedSpaceLinkError};
pub use limits::{SharedSpaceLimits, SPACE_LIMITS};
pub use models::{
    MembershipStatus, SharedSpace, SharedSpaceValidationError, SpaceBoardPosition,
    SpaceClosedTombstone, SpaceDeviceMember, SpaceFileAvailability, SpaceFileMetadata,
    SpaceInviteRecord, SpaceItem, SpaceItemKind, SpaceLocalFileBinding, SpaceMode,
    SpaceOperation, SpaceOperationAction, SpaceRole, SpaceSnapshotPage, SpaceState,
    SpaceTransferGrant, SpaceViewMode,
};
pub use store::{
    SharedSpaceDocument, SharedSpaceStore, SharedSpaceStoreError, SharedSpaceStoreMeta,
    SpaceRemoteRegistration, SpaceRemoteRegistrationState,
};
pub use sync::{SharedSpaceReplicaDeltaOutcome, SharedSpaceReplicaError};
pub use guest::{
    is_valid_drag_token, is_valid_nonce, validate_guest_origin, validate_p256_public_key_b64,
    GuestAuthorizedFileStatus, GuestBindFileStatusRequest, GuestBindFileStatusResponse,
    GuestConfirmAdmissionRequest, GuestSessionBeginRequest, GuestSessionBeginResponse,
    GuestSessionError, GuestSessionManager, GuestSignAnswerRequest, GuestSignJoinRequest,
    GuestSignMoveRequest, GuestSignZoneCommandRequest, GuestSignatureResponse,
    GuestSignedFrameResponse, GuestSignedZoneResponse, SpaceGuestTrustRecord,
};
pub use host::{
    local_binding_fingerprints, run_organizer_reverify_async, try_local_binding_fingerprints,
    verify_guest_owned_files_async, GuestOwnedVerificationReport, GuestOwnedVerifyItemInput,
    HostFileStatusDeltaResult, HostFileStatusInvalidateInput, HostFileStatusMetrics,
    HostFileStatusPeerReportInput, HostFileStatusPublicEntry, HostFileStatusSession,
    HostFileStatusSubscribeResult, HostFileStatusSyncResult, HostOrganizerReverifyBatch,
    HostOrganizerVerifyJob, HostOrganizerVerifyOutcome, MAX_CONCURRENT_OWNER_VERIFICATIONS,
    MAX_FILE_STATUS_TIMESTAMP_MS,
};
pub use intake::{
    batch_drop_points, create_import_item, image_snapshot_binding, link_draft,
    prune_image_snapshots, store_image_snapshot, text_draft, SpaceImageSnapshotRef,
    SpaceImportContent, SpaceIntakeError, SpaceLinkDraft, SpaceTextDraft,
};
