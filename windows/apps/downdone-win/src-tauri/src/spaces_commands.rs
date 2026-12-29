pub mod direct;
use crate::dto::{
    CommandError, HostRegistrationDto, SharedSpaceDetailDto, SharedSpaceInviteParsedDto,
    SharedSpaceItemDto, SharedSpaceMemberDto, SharedSpaceRelinkDto, SharedSpaceSummaryDto,
    SharedSpaceThumbnailDto, SpaceLifecycleResultDto,
};
use crate::state::AppState;
use base64::{engine::general_purpose::STANDARD as B64_STD, Engine as _};
use chrono::Utc;
use downdone_core::spaces::{
    access::SharedSpaceAccessController,
    invite::{SharedSpaceInviteLink, DEFAULT_ORIGIN_URL},
    limits::SPACE_LIMITS,
    models::{
        validate_link_url, validate_note_text, validate_title, MembershipStatus,
        SpaceBoardPosition, SpaceFileAvailability, SpaceItem, SpaceItemKind, SpaceMode,
        SpaceOperation, SpaceOperationAction, SpaceRole, SpaceState, SpaceViewMode,
    },
    store::SharedSpaceDocument,
    sync::{
        default_board_position, sort_and_filter_items, SharedSpaceCreateItemPayload,
        SharedSpaceMoveItemPayload, SharedSpaceOpOutcome, SharedSpaceSortOrder,
        SharedSpaceSyncEngine, SharedSpaceUpdateNotePayload,
    },
    store::SharedSpaceStore,
    crypto::{SecretStoreSpaceKeyStore, SpaceDeviceIdentity, SpaceKeyStore},
    thumbnails::generate_stripped_thumbnail_from_path,
    transfer::{SharedSpaceBindingHealth, SharedSpaceRelinkResult, SharedSpaceTransferEngine},
};
use std::collections::{HashMap, HashSet};
use std::path::Path;
use std::sync::Arc;
use tauri::{Emitter, State};
use uuid::Uuid;

pub const SPACE_CATALOG_CHANGED_EVENT: &str = "space-catalog-changed";

#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SpaceCatalogChangedEvent {
    pub space_id: String,
    pub revision: String,
}

impl SpaceCatalogChangedEvent {
    pub fn new(space_id: impl Into<String>, catalog_revision: u64) -> Self {
        Self {
            space_id: space_id.into(),
            revision: catalog_revision.to_string(),
        }
    }
}

fn notify_catalog_changed_with<E, F>(space_id: &str, catalog_revision: u64, emit: F)
where
    E: std::fmt::Display,
    F: FnOnce(&SpaceCatalogChangedEvent) -> Result<(), E>,
{
    let payload = SpaceCatalogChangedEvent::new(space_id, catalog_revision);
    if let Err(error) = emit(&payload) {
        tracing::warn!("Failed to emit space catalog update for {space_id}: {error}");
    }
}

fn emit_catalog_changed<R: tauri::Runtime>(
    app: &tauri::AppHandle<R>,
    space_id: &str,
    catalog_revision: u64,
) {
    notify_catalog_changed_with(space_id, catalog_revision, |payload| {
        app.emit_to("main", SPACE_CATALOG_CHANGED_EVENT, payload)
    });
}

fn current_catalog_revision(store: &SharedSpaceStore, space_id: &str) -> Option<u64> {
    store
        .load_space_document(space_id)
        .ok()
        .flatten()
        .map(|doc| doc.space.catalog_revision)
}

fn err(code: &str, msg: impl std::fmt::Display) -> CommandError {
    CommandError::new(code, msg.to_string())
}

fn mode_str(m: SpaceMode) -> String {
    match m {
        SpaceMode::Folder => "folder".into(),
        SpaceMode::Board => "board".into(),
    }
}

fn view_str(v: SpaceViewMode) -> String {
    match v {
        SpaceViewMode::List => "list".into(),
        SpaceViewMode::Board => "board".into(),
    }
}

fn state_str(s: SpaceState) -> String {
    match s {
        SpaceState::Active => "active".into(),
        SpaceState::Paused => "paused".into(),
        SpaceState::Expired => "expired".into(),
        SpaceState::Closed => "closed".into(),
    }
}

fn kind_str(k: SpaceItemKind) -> String {
    match k {
        SpaceItemKind::File => "file".into(),
        SpaceItemKind::Folder => "folder".into(),
        SpaceItemKind::Note => "note".into(),
        SpaceItemKind::Link => "link".into(),
        SpaceItemKind::Reference => "reference".into(),
    }
}

fn role_str(r: SpaceRole) -> String {
    match r {
        SpaceRole::Organizer => "organizer".into(),
        SpaceRole::Member => "member".into(),
        SpaceRole::Viewer => "viewer".into(),
    }
}

fn status_str(s: MembershipStatus) -> String {
    match s {
        MembershipStatus::Pending => "pending".into(),
        MembershipStatus::Approved => "approved".into(),
        MembershipStatus::Revoked => "revoked".into(),
        MembershipStatus::Left => "left".into(),
    }
}

fn avail_str(a: SpaceFileAvailability) -> String {
    match a {
        SpaceFileAvailability::Available => "available".into(),
        SpaceFileAvailability::OwnerOffline => "owner_offline".into(),
        SpaceFileAvailability::OrganizerOffline => "organizer_offline".into(),
        SpaceFileAvailability::VolumeDisconnected => "volume_disconnected".into(),
        SpaceFileAvailability::FileMoved => "file_moved".into(),
        SpaceFileAvailability::VersionChanged => "version_changed".into(),
        SpaceFileAvailability::AccessDenied => "access_denied".into(),
        SpaceFileAvailability::Unpublished => "unpublished".into(),
    }
}

fn host_control_status_str(
    store: &SharedSpaceStore,
    doc: &SharedSpaceDocument,
    identity: &SpaceDeviceIdentity,
    key_store: &dyn SpaceKeyStore,
    allowed_origin: &str,
) -> String {
    host::inspect_host_credential(
        store,
        identity,
        key_store,
        &doc.space.space_id,
        allowed_origin,
    )
    .as_str()
    .into()
}

fn build_summary(
    doc: &SharedSpaceDocument,
    active_invites: &HashMap<String, SharedSpaceInviteLink>,
    is_local_organizer: bool,
    host_control_status: String,
) -> SharedSpaceSummaryDto {
    let active_invite = active_invites.get(&doc.space.space_id);
    SharedSpaceSummaryDto {
        space_id: doc.space.space_id.clone(),
        title: doc.space.title.clone(),
        organizer_device_id: doc.space.organizer_device_id.clone(),
        mode: mode_str(doc.space.mode),
        preferred_view: view_str(doc.space.preferred_view),
        state: state_str(doc.space.state),
        manual_approval: doc.space.manual_approval,
        created_at_ms: doc.space.created_at_ms,
        expires_at_ms: doc.space.expires_at_ms,
        catalog_revision: doc.space.catalog_revision,
        item_count: doc.items.iter().filter(|i| !i.deleted).count(),
        member_count: doc
            .members
            .iter()
            .filter(|m| m.status == MembershipStatus::Approved)
            .count(),
        active_invite_url: active_invite.map(|l| l.shareable_url().to_string()),
        active_invite_id: active_invite.map(|l| l.invite_id.clone()),
        is_local_organizer,
        host_control_status,
    }
}

fn build_summary_for_state(
    state: &AppState,
    doc: &SharedSpaceDocument,
    active_invites: &HashMap<String, SharedSpaceInviteLink>,
) -> SharedSpaceSummaryDto {
    let key_store = SecretStoreSpaceKeyStore::new(state.secrets.clone());
    let is_org = host::is_local_organizer(doc, &state.shared_spaces_identity);
    let control_status = host_control_status_str(
        &state.shared_spaces_store,
        doc,
        &state.shared_spaces_identity,
        &key_store,
        DEFAULT_ORIGIN_URL,
    );
    build_summary(doc, active_invites, is_org, control_status)
}

fn build_detail(
    state: &AppState,
    doc: &SharedSpaceDocument,
    parent_folder_id: Option<&str>,
    search_query: &str,
    sort_order: SharedSpaceSortOrder,
    ascending: bool,
) -> SharedSpaceDetailDto {
    let transfer = SharedSpaceTransferEngine::new(&state.shared_spaces_store);
    let health_map: HashMap<String, SpaceFileAvailability> = state
        .shared_spaces_store
        .load_local_bindings(&doc.space.space_id)
        .unwrap_or_default()
        .into_iter()
        .map(|b| {
            let av = match transfer.inspect_local_binding(&b, None) {
                SharedSpaceBindingHealth::Available => SpaceFileAvailability::Available,
                SharedSpaceBindingHealth::VolumeDisconnected => {
                    SpaceFileAvailability::VolumeDisconnected
                }
                SharedSpaceBindingHealth::FileMoved => SpaceFileAvailability::FileMoved,
                SharedSpaceBindingHealth::VersionChanged => SpaceFileAvailability::VersionChanged,
                SharedSpaceBindingHealth::AccessDenied => SpaceFileAvailability::AccessDenied,
            };
            (b.item_id, av)
        })
        .collect();

    let members_map: HashMap<String, _> = doc
        .members
        .iter()
        .map(|m| (m.device_id.clone(), m.clone()))
        .collect();
    let sorted = sort_and_filter_items(
        &doc.items,
        &members_map,
        parent_folder_id,
        search_query,
        sort_order,
        ascending,
    );

    let items = sorted
        .into_iter()
        .map(|item| {
            let owner_name = members_map
                .get(&item.author_device_id)
                .map(|m| m.display_name.clone())
                .unwrap_or_else(|| item.author_device_id.clone());
            let availability = if item.deleted {
                SpaceFileAvailability::Unpublished
            } else if let Some(&local_av) = health_map.get(&item.item_id) {
                local_av
            } else if let Some(file) = item.file.as_ref() {
                file.availability
            } else {
                SpaceFileAvailability::Available
            };
            SharedSpaceItemDto {
                item_id: item.item_id,
                space_id: item.space_id,
                kind: kind_str(item.kind),
                author_device_id: item.author_device_id,
                owner_display_name: owner_name,
                parent_folder_id: item.parent_folder_id,
                title: item.title,
                note_text: item.note_text,
                link_url: item.link_url,
                file_display_name: item.file.as_ref().map(|f| f.display_name.clone()),
                file_relative_path: item.file.as_ref().map(|f| f.relative_path.clone()),
                size_bytes: item.file.as_ref().map(|f| f.size_bytes),
                mime_type: item.file.as_ref().map(|f| f.mime_type.clone()),
                content_version: item.file.as_ref().map(|f| f.content_version.clone()),
                availability: avail_str(availability),
                board_x: item.board_position.as_ref().map(|p| p.x),
                board_y: item.board_position.as_ref().map(|p| p.y),
                board_width: item.board_position.as_ref().map(|p| p.width),
                board_height: item.board_position.as_ref().map(|p| p.height),
                board_z_index: item.board_position.as_ref().map(|p| p.z_index),
                revision: item.revision,
                updated_at_ms: item.updated_at_ms,
            }
        })
        .collect();

    let members = doc
        .members
        .iter()
        .map(|m| SharedSpaceMemberDto {
            device_id: m.device_id.clone(),
            display_name: m.display_name.clone(),
            device_label: m.device_label.clone(),
            role: role_str(m.role),
            status: status_str(m.status),
            is_temporary_guest: m.is_temporary_guest,
            last_seen_at_ms: m.last_seen_at_ms,
        })
        .collect();

    let invites = state
        .shared_spaces_active_invites
        .lock()
        .unwrap_or_else(|e| e.into_inner());
    SharedSpaceDetailDto {
        summary: build_summary_for_state(state, doc, &invites),
        members,
        items,
    }
}

#[tauri::command]
pub fn spaces_list(state: State<'_, Arc<AppState>>) -> Result<Vec<SharedSpaceSummaryDto>, CommandError> {
    let now_ms = Utc::now().timestamp_millis();
    let access = SharedSpaceAccessController::new(&state.shared_spaces_store);
    let docs = state
        .shared_spaces_store
        .list_space_documents()
        .map_err(|e| err("spaces", e))?;
    let invites = state
        .shared_spaces_active_invites
        .lock()
        .unwrap_or_else(|e| e.into_inner());
    Ok(docs
        .into_iter()
        .map(|mut doc| {
            if let Ok(st) = access.evaluate_expiration(&doc.space.space_id, now_ms) {
                doc.space.state = st;
            }
            build_summary_for_state(&state, &doc, &invites)
        })
        .collect())
}

#[tauri::command]
pub fn spaces_create(
    state: State<'_, Arc<AppState>>,
    title: String,
    mode: String,
    lifetime_seconds: Option<i64>,
) -> Result<SharedSpaceDetailDto, CommandError> {
    let parsed_mode = match mode.as_str() {
        "folder" => SpaceMode::Folder,
        "board" => SpaceMode::Board,
        _ => return Err(err("spaces", "Invalid space mode")),
    };
    let access = SharedSpaceAccessController::new(&state.shared_spaces_store);
    let now_ms = Utc::now().timestamp_millis();
    let hostname = crate::state::default_hostname();
    let created = access
        .create_space(
            &title,
            parsed_mode,
            &state.shared_spaces_identity,
            &hostname,
            Some("Windows"),
            lifetime_seconds,
            None,
            now_ms,
        )
        .map_err(|e| err("spaces", e))?;
    {
        let mut invites = state
            .shared_spaces_active_invites
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        invites.insert(created.document.space.space_id.clone(), created.invite_link);
    }
    Ok(build_detail(
        &state,
        &created.document,
        None,
        "",
        SharedSpaceSortOrder::Name,
        true,
    ))
}

#[tauri::command]
pub fn spaces_get_detail(
    state: State<'_, Arc<AppState>>,
    space_id: String,
    parent_folder_id: Option<String>,
    search_query: Option<String>,
    sort_order: Option<String>,
    ascending: Option<bool>,
) -> Result<SharedSpaceDetailDto, CommandError> {
    let now_ms = Utc::now().timestamp_millis();
    let access = SharedSpaceAccessController::new(&state.shared_spaces_store);
    let _ = access.evaluate_expiration(&space_id, now_ms);
    let doc = state
        .shared_spaces_store
        .load_space_document(&space_id)
        .map_err(|e| err("spaces", e))?
        .ok_or_else(|| err("spaces", "Space not found"))?;
    let sort = match sort_order.as_deref().unwrap_or("name") {
        "size" => SharedSpaceSortOrder::Size,
        "updated_at" | "updatedAt" => SharedSpaceSortOrder::UpdatedAt,
        "owner" => SharedSpaceSortOrder::Owner,
        _ => SharedSpaceSortOrder::Name,
    };
    Ok(build_detail(
        &state,
        &doc,
        parent_folder_id.as_deref(),
        search_query.as_deref().unwrap_or(""),
        sort,
        ascending.unwrap_or(true),
    ))
}

fn publish_paths_inner(
    store: &SharedSpaceStore,
    identity: &SpaceDeviceIdentity,
    space_id: &str,
    paths: &[String],
    parent_folder_id: Option<&str>,
    now_ms: i64,
    mut on_changed: impl FnMut(&str, u64),
) -> Result<(), CommandError> {
    let access = SharedSpaceAccessController::new(store);
    let sync = SharedSpaceSyncEngine::new(store, &access);
    let transfer = SharedSpaceTransferEngine::new(store);
    let path_refs: Vec<&Path> = paths.iter().map(|s| Path::new(s.as_str())).collect();
    let (report, ops) = sync
        .prepare_local_publish(space_id, identity, &path_refs, parent_folder_id, now_ms)
        .map_err(|e| err("spaces", e))?;
    let mut last_revision: Option<u64> = None;
    for op in &ops {
        match sync.apply_signed_operation(space_id, op, now_ms) {
            Ok(SharedSpaceOpOutcome::Applied {
                catalog_revision, ..
            }) => {
                last_revision = Some(
                    last_revision.map_or(catalog_revision, |prev| prev.max(catalog_revision)),
                );
            }
            Ok(_) => {}
            Err(e) => {
                if let Some(rev) = last_revision {
                    on_changed(space_id, rev);
                }
                return Err(err("spaces", e));
            }
        }
    }
    for b in &report.created_bindings {
        let _ = transfer.cache_binding_sha256(space_id, &b.item_id);
    }
    if let Some(rev) = last_revision {
        on_changed(space_id, rev);
    }
    Ok(())
}

#[tauri::command]
pub fn spaces_publish_paths(
    app: tauri::AppHandle,
    state: State<'_, Arc<AppState>>,
    space_id: String,
    paths: Vec<String>,
    parent_folder_id: Option<String>,
) -> Result<SharedSpaceDetailDto, CommandError> {
    let now_ms = Utc::now().timestamp_millis();
    publish_paths_inner(
        &state.shared_spaces_store,
        &state.shared_spaces_identity,
        &space_id,
        &paths,
        parent_folder_id.as_deref(),
        now_ms,
        |id, rev| emit_catalog_changed(&app, id, rev),
    )?;
    spaces_get_detail(state, space_id, parent_folder_id, None, None, None)
}

#[tauri::command]
pub fn spaces_relink_item(
    state: State<'_, Arc<AppState>>,
    space_id: String,
    item_id: String,
    candidate_path: String,
) -> Result<SharedSpaceRelinkDto, CommandError> {
    let now_ms = Utc::now().timestamp_millis();
    let transfer = SharedSpaceTransferEngine::new(&state.shared_spaces_store);
    let res = transfer
        .relink_local_file(
            &space_id,
            &item_id,
            Path::new(&candidate_path),
            "local-volume",
            "Local",
            now_ms,
        )
        .map_err(|e| err("spaces", e))?;
    Ok(match res {
        SharedSpaceRelinkResult::Restored(_) => SharedSpaceRelinkDto {
            outcome: "restored".into(),
            candidate_content_version: None,
            candidate_size_bytes: None,
        },
        SharedSpaceRelinkResult::DifferentContent {
            size_bytes,
            content_version,
            ..
        } => SharedSpaceRelinkDto {
            outcome: "different_content".into(),
            candidate_content_version: Some(content_version),
            candidate_size_bytes: Some(size_bytes),
        },
    })
}

fn unpublish_item_inner(
    store: &SharedSpaceStore,
    identity: &SpaceDeviceIdentity,
    space_id: &str,
    item_id: &str,
    now_ms: i64,
    mut on_changed: impl FnMut(&str, u64),
) -> Result<(), CommandError> {
    let doc = store
        .load_space_document(space_id)
        .map_err(|e| err("spaces", e))?
        .ok_or_else(|| err("spaces", "Space not found"))?;
    let item = doc
        .items
        .iter()
        .find(|i| i.item_id == item_id)
        .ok_or_else(|| err("spaces", "Item not found"))?;
    let access = SharedSpaceAccessController::new(store);
    let sync = SharedSpaceSyncEngine::new(store, &access);
    let op = identity
        .sign_operation(SpaceOperation {
            op_id: format!("op-{}", Uuid::new_v4()),
            space_id: space_id.to_string(),
            sequence: None,
            author_device_id: identity.device_id.clone(),
            base_item_revision: item.revision,
            action: SpaceOperationAction::UnpublishItem,
            target_item_id: Some(item_id.to_string()),
            access_generation: doc.space.access_generation,
            created_at_ms: now_ms,
            payload_json: "{}".into(),
            signature_b64: String::new(),
        })
        .map_err(|e| err("spaces", e))?;
    let outcome = sync
        .apply_signed_operation(space_id, &op, now_ms)
        .map_err(|e| err("spaces", e))?;
    if let SharedSpaceOpOutcome::Applied {
        catalog_revision, ..
    } = outcome
    {
        on_changed(space_id, catalog_revision);
    }
    Ok(())
}

#[tauri::command]
pub fn spaces_unpublish_item(
    app: tauri::AppHandle,
    state: State<'_, Arc<AppState>>,
    space_id: String,
    item_id: String,
) -> Result<SharedSpaceDetailDto, CommandError> {
    let now_ms = Utc::now().timestamp_millis();
    unpublish_item_inner(
        &state.shared_spaces_store,
        &state.shared_spaces_identity,
        &space_id,
        &item_id,
        now_ms,
        |id, rev| emit_catalog_changed(&app, id, rev),
    )?;
    spaces_get_detail(state, space_id, None, None, None, None)
}

#[tauri::command]
pub fn spaces_rotate_invite(
    state: State<'_, Arc<AppState>>,
    space_id: String,
) -> Result<SharedSpaceDetailDto, CommandError> {
    let now_ms = Utc::now().timestamp_millis();
    let access = SharedSpaceAccessController::new(&state.shared_spaces_store);
    let link = access
        .rotate_invite(&space_id, &state.shared_spaces_identity.device_id, None, now_ms)
        .map_err(|e| err("spaces", e))?;
    {
        let mut invites = state
            .shared_spaces_active_invites
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        invites.insert(space_id.clone(), link);
    }
    spaces_get_detail(state, space_id, None, None, None, None)
}

#[tauri::command]
pub fn spaces_set_view_mode(
    state: State<'_, Arc<AppState>>,
    space_id: String,
    view: String,
) -> Result<SharedSpaceDetailDto, CommandError> {
    let parsed_view = match view.as_str() {
        "list" => SpaceViewMode::List,
        "board" => SpaceViewMode::Board,
        _ => return Err(err("spaces", "Invalid view mode")),
    };
    let mut doc = state
        .shared_spaces_store
        .load_space_document(&space_id)
        .map_err(|e| err("spaces", e))?
        .ok_or_else(|| err("spaces", "Space not found"))?;
    doc.space.preferred_view = parsed_view;
    state
        .shared_spaces_store
        .save_space_document(&doc)
        .map_err(|e| err("spaces", e))?;
    spaces_get_detail(state, space_id, None, None, None, None)
}

fn set_manual_approval_with_invites(
    store: &SharedSpaceStore,
    identity: &SpaceDeviceIdentity,
    space_id: &str,
    enabled: bool,
    now_ms: i64,
    build: impl FnOnce(&SharedSpaceDocument) -> SharedSpaceSummaryDto,
) -> Result<SharedSpaceSummaryDto, CommandError> {
    let access = SharedSpaceAccessController::new(store);
    let doc = access
        .set_manual_approval(space_id, &identity.device_id, enabled, now_ms)
        .map_err(|e| err("spaces", e))?;
    Ok(build(&doc))
}

#[tauri::command]
pub fn spaces_set_manual_approval(
    state: State<'_, Arc<AppState>>,
    space_id: String,
    enabled: bool,
) -> Result<SharedSpaceSummaryDto, CommandError> {
    let now_ms = Utc::now().timestamp_millis();
    set_manual_approval_with_invites(
        &state.shared_spaces_store,
        &state.shared_spaces_identity,
        &space_id,
        enabled,
        now_ms,
        |doc| {
            let invites = state
                .shared_spaces_active_invites
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            build_summary_for_state(&state, doc, &invites)
        },
    )
}

#[tauri::command]
pub fn spaces_parse_invite_link(raw_url: String) -> Result<SharedSpaceInviteParsedDto, CommandError> {
    let parsed = SharedSpaceInviteLink::parse(&raw_url, true).map_err(|e| err("spaces", e))?;
    Ok(SharedSpaceInviteParsedDto {
        space_id: parsed.space_id.clone(),
        invite_id: parsed.invite_id.clone(),
        redacted_url: parsed.redacted_url().to_string(),
    })
}

fn create_note_inner(
    store: &SharedSpaceStore,
    identity: &SpaceDeviceIdentity,
    space_id: &str,
    title: &str,
    note_text: &str,
    parent_folder_id: Option<&str>,
    board_x: Option<f64>,
    board_y: Option<f64>,
    now_ms: i64,
    mut on_changed: impl FnMut(&str, u64),
) -> Result<(), CommandError> {
    let clean_title = validate_title(title, &SPACE_LIMITS).map_err(|e| err("spaces", e))?;
    validate_note_text(note_text, &SPACE_LIMITS).map_err(|e| err("spaces", e))?;
    let doc = store
        .load_space_document(space_id)
        .map_err(|e| err("spaces", e))?
        .ok_or_else(|| err("spaces", "Space not found"))?;
    let mut pos = default_board_position(doc.items.iter().filter(|i| !i.deleted).count());
    if let (Some(x), Some(y)) = (board_x, board_y) {
        pos.x = x;
        pos.y = y;
    }
    let item = SpaceItem {
        zone_id: None,
        item_id: format!("itm-{}", Uuid::new_v4()),
        space_id: space_id.to_string(),
        kind: SpaceItemKind::Note,
        author_device_id: identity.device_id.clone(),
        parent_folder_id: parent_folder_id.map(|s| s.to_string()),
        title: clean_title,
        note_text: Some(note_text.to_string()),
        link_url: None,
        file: None,
        board_position: Some(pos),
        revision: 1,
        created_at_ms: now_ms,
        updated_at_ms: now_ms,
        deleted: false,
    };
    let payload_json = serde_json::to_string(&SharedSpaceCreateItemPayload { item: item.clone() })
        .map_err(|e| err("spaces", e))?;
    let access = SharedSpaceAccessController::new(store);
    let sync = SharedSpaceSyncEngine::new(store, &access);
    let op = identity
        .sign_operation(SpaceOperation {
            op_id: format!("op-{}", Uuid::new_v4()),
            space_id: space_id.to_string(),
            sequence: None,
            author_device_id: identity.device_id.clone(),
            base_item_revision: 0,
            action: SpaceOperationAction::CreateItem,
            target_item_id: Some(item.item_id),
            access_generation: doc.space.access_generation,
            created_at_ms: now_ms,
            payload_json,
            signature_b64: String::new(),
        })
        .map_err(|e| err("spaces", e))?;
    let outcome = sync
        .apply_signed_operation(space_id, &op, now_ms)
        .map_err(|e| err("spaces", e))?;
    if let SharedSpaceOpOutcome::Applied {
        catalog_revision, ..
    } = outcome
    {
        on_changed(space_id, catalog_revision);
    }
    Ok(())
}

#[tauri::command]
pub fn spaces_create_note(
    app: tauri::AppHandle,
    state: State<'_, Arc<AppState>>,
    space_id: String,
    title: String,
    note_text: String,
    parent_folder_id: Option<String>,
    board_x: Option<f64>,
    board_y: Option<f64>,
) -> Result<SharedSpaceDetailDto, CommandError> {
    let now_ms = Utc::now().timestamp_millis();
    create_note_inner(
        &state.shared_spaces_store,
        &state.shared_spaces_identity,
        &space_id,
        &title,
        &note_text,
        parent_folder_id.as_deref(),
        board_x,
        board_y,
        now_ms,
        |id, rev| emit_catalog_changed(&app, id, rev),
    )?;
    spaces_get_detail(state, space_id, parent_folder_id, None, None, None)
}

fn update_note_inner(
    store: &SharedSpaceStore,
    identity: &SpaceDeviceIdentity,
    space_id: &str,
    item_id: &str,
    note_text: &str,
    now_ms: i64,
    mut on_changed: impl FnMut(&str, u64),
) -> Result<(), CommandError> {
    validate_note_text(note_text, &SPACE_LIMITS).map_err(|e| err("spaces", e))?;
    let doc = store
        .load_space_document(space_id)
        .map_err(|e| err("spaces", e))?
        .ok_or_else(|| err("spaces", "Space not found"))?;
    let item = doc
        .items
        .iter()
        .find(|i| i.item_id == item_id && !i.deleted)
        .ok_or_else(|| err("spaces", "Item not found"))?;
    let payload_json = serde_json::to_string(&SharedSpaceUpdateNotePayload {
        note_text: note_text.to_string(),
    })
    .map_err(|e| err("spaces", e))?;
    let access = SharedSpaceAccessController::new(store);
    let sync = SharedSpaceSyncEngine::new(store, &access);
    let op = identity
        .sign_operation(SpaceOperation {
            op_id: format!("op-{}", Uuid::new_v4()),
            space_id: space_id.to_string(),
            sequence: None,
            author_device_id: identity.device_id.clone(),
            base_item_revision: item.revision,
            action: SpaceOperationAction::UpdateNote,
            target_item_id: Some(item_id.to_string()),
            access_generation: doc.space.access_generation,
            created_at_ms: now_ms,
            payload_json,
            signature_b64: String::new(),
        })
        .map_err(|e| err("spaces", e))?;
    let outcome = sync
        .apply_signed_operation(space_id, &op, now_ms)
        .map_err(|e| err("spaces", e))?;
    if let SharedSpaceOpOutcome::Applied {
        catalog_revision, ..
    } = outcome
    {
        on_changed(space_id, catalog_revision);
    }
    Ok(())
}

#[tauri::command]
pub fn spaces_update_note(
    app: tauri::AppHandle,
    state: State<'_, Arc<AppState>>,
    space_id: String,
    item_id: String,
    note_text: String,
) -> Result<SharedSpaceDetailDto, CommandError> {
    let now_ms = Utc::now().timestamp_millis();
    update_note_inner(
        &state.shared_spaces_store,
        &state.shared_spaces_identity,
        &space_id,
        &item_id,
        &note_text,
        now_ms,
        |id, rev| emit_catalog_changed(&app, id, rev),
    )?;
    spaces_get_detail(state, space_id, None, None, None, None)
}

fn create_link_inner(
    store: &SharedSpaceStore,
    identity: &SpaceDeviceIdentity,
    space_id: &str,
    title: &str,
    url: &str,
    parent_folder_id: Option<&str>,
    board_x: Option<f64>,
    board_y: Option<f64>,
    now_ms: i64,
    mut on_changed: impl FnMut(&str, u64),
) -> Result<(), CommandError> {
    let valid_url = validate_link_url(url, &SPACE_LIMITS).map_err(|e| err("spaces", e))?;
    let effective_title = if title.trim().is_empty() {
        valid_url.host_str().unwrap_or(valid_url.as_str()).to_string()
    } else {
        title.to_string()
    };
    let clean_title = validate_title(&effective_title, &SPACE_LIMITS).map_err(|e| err("spaces", e))?;
    let doc = store
        .load_space_document(space_id)
        .map_err(|e| err("spaces", e))?
        .ok_or_else(|| err("spaces", "Space not found"))?;
    let mut pos = default_board_position(doc.items.iter().filter(|i| !i.deleted).count());
    if let (Some(x), Some(y)) = (board_x, board_y) {
        pos.x = x;
        pos.y = y;
    }
    let item = SpaceItem {
        zone_id: None,
        item_id: format!("itm-{}", Uuid::new_v4()),
        space_id: space_id.to_string(),
        kind: SpaceItemKind::Link,
        author_device_id: identity.device_id.clone(),
        parent_folder_id: parent_folder_id.map(|s| s.to_string()),
        title: clean_title,
        note_text: None,
        link_url: Some(valid_url.to_string()),
        file: None,
        board_position: Some(pos),
        revision: 1,
        created_at_ms: now_ms,
        updated_at_ms: now_ms,
        deleted: false,
    };
    let payload_json = serde_json::to_string(&SharedSpaceCreateItemPayload { item: item.clone() })
        .map_err(|e| err("spaces", e))?;
    let access = SharedSpaceAccessController::new(store);
    let sync = SharedSpaceSyncEngine::new(store, &access);
    let op = identity
        .sign_operation(SpaceOperation {
            op_id: format!("op-{}", Uuid::new_v4()),
            space_id: space_id.to_string(),
            sequence: None,
            author_device_id: identity.device_id.clone(),
            base_item_revision: 0,
            action: SpaceOperationAction::CreateItem,
            target_item_id: Some(item.item_id),
            access_generation: doc.space.access_generation,
            created_at_ms: now_ms,
            payload_json,
            signature_b64: String::new(),
        })
        .map_err(|e| err("spaces", e))?;
    let outcome = sync
        .apply_signed_operation(space_id, &op, now_ms)
        .map_err(|e| err("spaces", e))?;
    if let SharedSpaceOpOutcome::Applied {
        catalog_revision, ..
    } = outcome
    {
        on_changed(space_id, catalog_revision);
    }
    Ok(())
}

#[tauri::command]
pub fn spaces_create_link(
    app: tauri::AppHandle,
    state: State<'_, Arc<AppState>>,
    space_id: String,
    title: String,
    url: String,
    parent_folder_id: Option<String>,
    board_x: Option<f64>,
    board_y: Option<f64>,
) -> Result<SharedSpaceDetailDto, CommandError> {
    let now_ms = Utc::now().timestamp_millis();
    create_link_inner(
        &state.shared_spaces_store,
        &state.shared_spaces_identity,
        &space_id,
        &title,
        &url,
        parent_folder_id.as_deref(),
        board_x,
        board_y,
        now_ms,
        |id, rev| emit_catalog_changed(&app, id, rev),
    )?;
    spaces_get_detail(state, space_id, parent_folder_id, None, None, None)
}

#[allow(clippy::too_many_arguments)]
fn move_board_item_inner(
    store: &SharedSpaceStore,
    identity: &SpaceDeviceIdentity,
    space_id: &str,
    item_id: &str,
    x: f64,
    y: f64,
    width: Option<f64>,
    height: Option<f64>,
    z_index: Option<i64>,
    now_ms: i64,
    mut on_changed: impl FnMut(&str, u64),
) -> Result<(), CommandError> {
    let doc = store
        .load_space_document(space_id)
        .map_err(|e| err("spaces", e))?
        .ok_or_else(|| err("spaces", "Space not found"))?;
    let item = doc
        .items
        .iter()
        .find(|i| i.item_id == item_id && !i.deleted)
        .ok_or_else(|| err("spaces", "Item not found"))?;
    let prev = item
        .board_position
        .clone()
        .unwrap_or_else(|| default_board_position(0));
    let next_pos = SpaceBoardPosition {
        x,
        y,
        width: width.unwrap_or(prev.width).max(120.0),
        height: height.unwrap_or(prev.height).max(90.0),
        z_index: z_index.unwrap_or(prev.z_index).max(1),
    };
    let payload_json = serde_json::to_string(&SharedSpaceMoveItemPayload {
        parent_folder_id: None,
        board_position: Some(next_pos),
    })
    .map_err(|e| err("spaces", e))?;
    let access = SharedSpaceAccessController::new(store);
    let sync = SharedSpaceSyncEngine::new(store, &access);
    let op = identity
        .sign_operation(SpaceOperation {
            op_id: format!("op-{}", Uuid::new_v4()),
            space_id: space_id.to_string(),
            sequence: None,
            author_device_id: identity.device_id.clone(),
            base_item_revision: item.revision,
            action: SpaceOperationAction::MoveItem,
            target_item_id: Some(item_id.to_string()),
            access_generation: doc.space.access_generation,
            created_at_ms: now_ms,
            payload_json,
            signature_b64: String::new(),
        })
        .map_err(|e| err("spaces", e))?;
    let outcome = sync
        .apply_signed_operation(space_id, &op, now_ms)
        .map_err(|e| err("spaces", e))?;
    if let SharedSpaceOpOutcome::Applied {
        catalog_revision, ..
    } = outcome
    {
        on_changed(space_id, catalog_revision);
    }
    Ok(())
}

#[allow(clippy::too_many_arguments)]
fn move_board_item_guarded_inner(
    store: &SharedSpaceStore,
    identity: &SpaceDeviceIdentity,
    active_hosts: &std::sync::Mutex<HashMap<String, String>>,
    space_id: &str,
    item_id: &str,
    x: f64,
    y: f64,
    width: Option<f64>,
    height: Option<f64>,
    z_index: Option<i64>,
    now_ms: i64,
    mut on_changed: impl FnMut(&str, u64),
) -> Result<(), CommandError> {
    // Serialize host registration with the entire legacy move, including persistence.
    let active = active_hosts.lock().unwrap_or_else(|e| e.into_inner());
    if active.contains_key(space_id) {
        return Err(err(
            "spaces",
            "Board item move blocked while host session is active",
        ));
    }
    let mut changed = None;
    move_board_item_inner(
        store,
        identity,
        space_id,
        item_id,
        x,
        y,
        width,
        height,
        z_index,
        now_ms,
        |_, revision| changed = Some(revision),
    )?;
    drop(active);
    if let Some(revision) = changed {
        on_changed(space_id, revision);
    }
    Ok(())
}

#[tauri::command]
pub fn spaces_move_board_item(
    app: tauri::AppHandle,
    state: State<'_, Arc<AppState>>,
    space_id: String,
    item_id: String,
    x: f64,
    y: f64,
    width: Option<f64>,
    height: Option<f64>,
    z_index: Option<i64>,
) -> Result<SharedSpaceDetailDto, CommandError> {
    let now_ms = Utc::now().timestamp_millis();
    move_board_item_guarded_inner(
        &state.shared_spaces_store,
        &state.shared_spaces_identity,
        &state.shared_spaces_active_hosts,
        &space_id,
        &item_id,
        x,
        y,
        width,
        height,
        z_index,
        now_ms,
        |id, rev| emit_catalog_changed(&app, id, rev),
    )?;
    spaces_get_detail(state, space_id, None, None, None, None)
}

#[tauri::command]
pub fn spaces_get_item_thumbnail(
    state: State<'_, Arc<AppState>>,
    space_id: String,
    item_id: String,
) -> Result<Option<SharedSpaceThumbnailDto>, CommandError> {
    let bindings = state
        .shared_spaces_store
        .load_local_bindings(&space_id)
        .map_err(|e| err("spaces", e))?;
    let Some(binding) = bindings.into_iter().find(|b| b.item_id == item_id) else {
        return Ok(None);
    };
    let thumb = generate_stripped_thumbnail_from_path(
        Path::new(&binding.local_path),
        SPACE_LIMITS.max_thumbnail_side_px,
        SPACE_LIMITS.max_thumbnail_bytes,
    )
    .map_err(|e| err("spaces", e))?;
    Ok(Some(SharedSpaceThumbnailDto {
        mime_type: "image/jpeg".into(),
        data_url: format!("data:image/jpeg;base64,{}", B64_STD.encode(&thumb.jpeg_bytes)),
        width: thumb.width,
        height: thumb.height,
        byte_len: thumb.jpeg_bytes.len(),
        sha256_hex: thumb.sha256_hex,
    }))
}

#[tauri::command]
pub fn spaces_approve_member(
    state: State<'_, Arc<AppState>>,
    space_id: String,
    target_device_id: String,
    role: String,
) -> Result<SharedSpaceDetailDto, CommandError> {
    let now_ms = Utc::now().timestamp_millis();
    let parsed_role = match role.as_str() {
        "member" => SpaceRole::Member,
        "viewer" => SpaceRole::Viewer,
        _ => return Err(err("spaces", "Invalid assigned role")),
    };
    let access = SharedSpaceAccessController::new(&state.shared_spaces_store);
    access
        .admit_pending_member(
            &space_id,
            &state.shared_spaces_identity.device_id,
            &target_device_id,
            parsed_role,
            now_ms,
        )
        .map_err(|e| err("spaces", e))?;
    spaces_get_detail(state, space_id, None, None, None, None)
}

fn revoke_member_inner(
    store: &SharedSpaceStore,
    identity: &SpaceDeviceIdentity,
    space_id: &str,
    target_device_id: &str,
    now_ms: i64,
    on_revoked: impl FnOnce(&str, &str) -> Result<(), CommandError>,
    mut on_changed: impl FnMut(&str, u64),
) -> Result<(), CommandError> {
    let before_revision = current_catalog_revision(store, space_id);
    let access = SharedSpaceAccessController::new(store);
    access
        .deny_or_revoke_member(space_id, &identity.device_id, target_device_id, now_ms)
        .map_err(|e| err("spaces", e))?;
    on_revoked(space_id, target_device_id)?;
    if let (Some(before), Some(after)) = (before_revision, current_catalog_revision(store, space_id))
    {
        if after > before {
            on_changed(space_id, after);
        }
    }
    Ok(())
}

#[tauri::command]
pub fn spaces_revoke_member(
    app: tauri::AppHandle,
    state: State<'_, Arc<AppState>>,
    space_id: String,
    target_device_id: String,
) -> Result<SharedSpaceDetailDto, CommandError> {
    let now_ms = Utc::now().timestamp_millis();
    revoke_member_inner(
        &state.shared_spaces_store,
        &state.shared_spaces_identity,
        &space_id,
        &target_device_id,
        now_ms,
        |id, peer| {
            app.emit("space-member-revoked", (id, peer))
                .map_err(|_| err("spaces", "Failed to notify space host"))
        },
        |id, rev| emit_catalog_changed(&app, id, rev),
    )?;
    spaces_get_detail(state, space_id, None, None, None, None)
}

fn change_member_role_inner(
    store: &SharedSpaceStore,
    identity: &SpaceDeviceIdentity,
    space_id: &str,
    target_device_id: &str,
    new_role: &str,
    now_ms: i64,
    mut on_changed: impl FnMut(&str, u64),
) -> Result<(), CommandError> {
    let parsed_role = match new_role {
        "member" => SpaceRole::Member,
        "viewer" => SpaceRole::Viewer,
        _ => return Err(err("spaces", "Invalid member role")),
    };
    let before_revision = current_catalog_revision(store, space_id);
    let access = SharedSpaceAccessController::new(store);
    access
        .change_member_role(
            space_id,
            &identity.device_id,
            target_device_id,
            parsed_role,
            now_ms,
        )
        .map_err(|e| err("spaces", e))?;
    if let (Some(before), Some(after)) = (before_revision, current_catalog_revision(store, space_id))
    {
        if after > before {
            on_changed(space_id, after);
        }
    }
    Ok(())
}

#[tauri::command]
pub fn spaces_change_member_role(
    app: tauri::AppHandle,
    state: State<'_, Arc<AppState>>,
    space_id: String,
    target_device_id: String,
    new_role: String,
) -> Result<SharedSpaceDetailDto, CommandError> {
    let now_ms = Utc::now().timestamp_millis();
    change_member_role_inner(
        &state.shared_spaces_store,
        &state.shared_spaces_identity,
        &space_id,
        &target_device_id,
        &new_role,
        now_ms,
        |id, rev| emit_catalog_changed(&app, id, rev),
    )?;
    spaces_get_detail(state, space_id, None, None, None, None)
}

struct TransitionGuard<'a> {
    set: &'a std::sync::Mutex<HashSet<String>>,
    space_id: String,
}

impl<'a> TransitionGuard<'a> {
    fn acquire(
        set: &'a std::sync::Mutex<HashSet<String>>,
        space_id: &str,
    ) -> Result<Self, CommandError> {
        let mut guard = set.lock().unwrap_or_else(|e| e.into_inner());
        if !guard.insert(space_id.to_string()) {
            return Err(host_control_err(host::HostControlError::TransitionInProgress));
        }
        Ok(Self {
            set,
            space_id: space_id.to_string(),
        })
    }
}

impl Drop for TransitionGuard<'_> {
    fn drop(&mut self) {
        let mut guard = self.set.lock().unwrap_or_else(|e| e.into_inner());
        guard.remove(&self.space_id);
    }
}

#[allow(clippy::too_many_arguments)]
async fn lifecycle_action_inner(
    client: &reqwest::Client,
    store: &SharedSpaceStore,
    identity: &SpaceDeviceIdentity,
    key_store: &dyn SpaceKeyStore,
    active_invites: &std::sync::Mutex<HashMap<String, SharedSpaceInviteLink>>,
    transitions: &std::sync::Mutex<HashSet<String>>,
    space_id: &str,
    allowed_origin: &str,
    action: host::SpaceControlAction,
    keep_device_ids: &[String],
    reason: Option<String>,
    now_ms: i64,
    mut on_changed: impl FnMut(&str, u64),
) -> Result<host::LifecycleExecutionResult, CommandError> {
    let _transition = TransitionGuard::acquire(transitions, space_id)?;
    let before_revision = current_catalog_revision(store, space_id);

    let result = host::execute_lifecycle_action(
        client,
        store,
        identity,
        key_store,
        space_id,
        allowed_origin,
        action,
        keep_device_ids,
        reason,
        now_ms,
    )
    .await
    .map_err(host_control_err)?;

    match action {
        host::SpaceControlAction::Pause => {
            active_invites
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .remove(space_id);
            if let (Some(before), Some(after)) = (before_revision, result.catalog_revision) {
                if after > before {
                    on_changed(space_id, after);
                }
            }
        }
        host::SpaceControlAction::Reopen => {
            if result.state == SpaceState::Active {
                let access = SharedSpaceAccessController::new(store);
                let origin_opt = (allowed_origin != DEFAULT_ORIGIN_URL).then_some(allowed_origin);
                if let Ok(link) = access.rotate_invite(space_id, &identity.device_id, origin_opt, now_ms)
                {
                    active_invites
                        .lock()
                        .unwrap_or_else(|e| e.into_inner())
                        .insert(space_id.to_string(), link);
                }
            }
        }
        host::SpaceControlAction::Save => {
            if result.converted_from_board {
                active_invites
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .remove(space_id);
            }
            if let (Some(before), Some(after)) = (before_revision, result.catalog_revision) {
                if after > before {
                    on_changed(space_id, after);
                }
            }
        }
        host::SpaceControlAction::Delete => {
            active_invites
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .remove(space_id);
        }
    }

    Ok(result)
}

#[tauri::command]
pub async fn spaces_pause_space(
    app: tauri::AppHandle,
    state: State<'_, Arc<AppState>>,
    space_id: String,
) -> Result<SpaceLifecycleResultDto, CommandError> {
    let client = host::host_http_client().map_err(host_control_err)?;
    let key_store = SecretStoreSpaceKeyStore::new(state.secrets.clone());
    let result = lifecycle_action_inner(
        &client,
        &state.shared_spaces_store,
        &state.shared_spaces_identity,
        &key_store,
        &state.shared_spaces_active_invites,
        &state.shared_spaces_transitions,
        &space_id,
        DEFAULT_ORIGIN_URL,
        host::SpaceControlAction::Pause,
        &[],
        None,
        Utc::now().timestamp_millis(),
        |id, rev| emit_catalog_changed(&app, id, rev),
    )
    .await?;
    if let Ok(mut active) = state
        .shared_spaces_active_hosts
        .lock()
    {
        active.remove(&space_id);
    }
    close_file_status_session_for_space(&state, &space_id);
    let detail = spaces_get_detail(state, space_id, None, None, None, None)?;
    Ok(SpaceLifecycleResultDto {
        scope: result.scope.as_str().into(),
        server_confirmed: result.server_confirmed,
        detail: Some(detail),
    })
}

#[tauri::command]
pub async fn spaces_reopen_space(
    app: tauri::AppHandle,
    state: State<'_, Arc<AppState>>,
    space_id: String,
) -> Result<SpaceLifecycleResultDto, CommandError> {
    let client = host::host_http_client().map_err(host_control_err)?;
    let key_store = SecretStoreSpaceKeyStore::new(state.secrets.clone());
    let result = lifecycle_action_inner(
        &client,
        &state.shared_spaces_store,
        &state.shared_spaces_identity,
        &key_store,
        &state.shared_spaces_active_invites,
        &state.shared_spaces_transitions,
        &space_id,
        DEFAULT_ORIGIN_URL,
        host::SpaceControlAction::Reopen,
        &[],
        None,
        Utc::now().timestamp_millis(),
        |id, rev| emit_catalog_changed(&app, id, rev),
    )
    .await?;
    let detail = spaces_get_detail(state, space_id, None, None, None, None)?;
    Ok(SpaceLifecycleResultDto {
        scope: result.scope.as_str().into(),
        server_confirmed: result.server_confirmed,
        detail: Some(detail),
    })
}

#[cfg(test)]
fn save_space_inner(
    store: &SharedSpaceStore,
    identity: &SpaceDeviceIdentity,
    space_id: &str,
    keep_device_ids: &[String],
    now_ms: i64,
    mut on_changed: impl FnMut(&str, u64),
) -> Result<(), CommandError> {
    let before_revision = current_catalog_revision(store, space_id);
    let access = SharedSpaceAccessController::new(store);
    let saved = access
        .save_space(space_id, &identity.device_id, keep_device_ids, now_ms)
        .map_err(|e| err("spaces", e))?;
    if before_revision.is_some_and(|before| saved.space.catalog_revision > before) {
        on_changed(space_id, saved.space.catalog_revision);
    }
    Ok(())
}

#[tauri::command]
pub async fn spaces_save_space(
    app: tauri::AppHandle,
    state: State<'_, Arc<AppState>>,
    space_id: String,
    keep_device_ids: Option<Vec<String>>,
) -> Result<SpaceLifecycleResultDto, CommandError> {
    let client = host::host_http_client().map_err(host_control_err)?;
    let key_store = SecretStoreSpaceKeyStore::new(state.secrets.clone());
    let keep = keep_device_ids.unwrap_or_default();
    let result = lifecycle_action_inner(
        &client,
        &state.shared_spaces_store,
        &state.shared_spaces_identity,
        &key_store,
        &state.shared_spaces_active_invites,
        &state.shared_spaces_transitions,
        &space_id,
        DEFAULT_ORIGIN_URL,
        host::SpaceControlAction::Save,
        &keep,
        None,
        Utc::now().timestamp_millis(),
        |id, rev| emit_catalog_changed(&app, id, rev),
    )
    .await?;
    if result.converted_from_board || result.state == SpaceState::Paused {
        state
            .shared_spaces_active_hosts
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(&space_id);
        close_file_status_session_for_space(&state, &space_id);
    }
    let detail = spaces_get_detail(state, space_id, None, None, None, None)?;
    Ok(SpaceLifecycleResultDto {
        scope: result.scope.as_str().into(),
        server_confirmed: result.server_confirmed,
        detail: Some(detail),
    })
}

#[tauri::command]
pub async fn spaces_close_space(
    state: State<'_, Arc<AppState>>,
    space_id: String,
    reason: Option<String>,
) -> Result<SpaceLifecycleResultDto, CommandError> {
    let client = host::host_http_client().map_err(host_control_err)?;
    let key_store = SecretStoreSpaceKeyStore::new(state.secrets.clone());
    let result = lifecycle_action_inner(
        &client,
        &state.shared_spaces_store,
        &state.shared_spaces_identity,
        &key_store,
        &state.shared_spaces_active_invites,
        &state.shared_spaces_transitions,
        &space_id,
        DEFAULT_ORIGIN_URL,
        host::SpaceControlAction::Delete,
        &[],
        reason,
        Utc::now().timestamp_millis(),
        |_, _| {},
    )
    .await?;
    state
        .shared_spaces_active_hosts
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .remove(&space_id);
    close_file_status_session_for_space(&state, &space_id);
    Ok(SpaceLifecycleResultDto {
        scope: result.scope.as_str().into(),
        server_confirmed: result.server_confirmed,
        detail: None,
    })
}

#[tauri::command]
pub fn spaces_leave_space(
    state: State<'_, Arc<AppState>>,
    space_id: String,
) -> Result<(), CommandError> {
    let now_ms = Utc::now().timestamp_millis();
    let access = SharedSpaceAccessController::new(&state.shared_spaces_store);
    access
        .leave_space(&space_id, &state.shared_spaces_identity.device_id, now_ms)
        .map_err(|e| err("spaces", e))?;
    Ok(())
}

use downdone_core::spaces::host::{self, HostDescriptor, VerifiedJoin};

fn host_link(state: &AppState, space_id: &str) -> Result<SharedSpaceInviteLink, CommandError> {
    state.shared_spaces_active_invites.lock().unwrap_or_else(|e| e.into_inner())
        .get(space_id).cloned().ok_or_else(|| err("spaces", "Rotate invitation before hosting"))
}

#[tauri::command]
pub fn spaces_host_describe(
    state: State<'_, Arc<AppState>>,
    space_id: String,
) -> Result<HostDescriptor, CommandError> {
    host::describe(&state.shared_spaces_store, &state.shared_spaces_identity,
        &host_link(&state, &space_id)?, Utc::now().timestamp_millis()).map_err(|e| err("spaces", e))
}

fn host_control_err(e: host::HostControlError) -> CommandError {
    CommandError::new(e.code(), e.to_string())
}

async fn host_register_inner(
    client: &reqwest::Client,
    store: &SharedSpaceStore,
    identity: &SpaceDeviceIdentity,
    key_store: &dyn SpaceKeyStore,
    link: &SharedSpaceInviteLink,
    allowed_origin: &str,
    now_ms: i64,
) -> Result<HostRegistrationDto, CommandError> {
    let outcome = host::register_space(client, store, identity, key_store, link, allowed_origin, now_ms)
        .await
        .map_err(host_control_err)?;
    match outcome {
        host::HostRegistrationOutcome::Created => Ok(HostRegistrationDto {
            outcome: "created".into(),
            credential_state: "available".into(),
        }),
        host::HostRegistrationOutcome::ExistingWithCredential => Ok(HostRegistrationDto {
            outcome: "existing".into(),
            credential_state: "available".into(),
        }),
        host::HostRegistrationOutcome::ExistingWithoutCredential => Ok(HostRegistrationDto {
            outcome: "existing".into(),
            credential_state: "missing".into(),
        }),
    }
}

#[tauri::command]
pub async fn spaces_host_register(
    state: State<'_, Arc<AppState>>,
    space_id: String,
) -> Result<HostRegistrationDto, CommandError> {
    let link = host_link(&state, &space_id)?;
    let client = host::host_http_client().map_err(host_control_err)?;
    let key_store = SecretStoreSpaceKeyStore::new(state.secrets.clone());
    host_register_inner(
        &client,
        &state.shared_spaces_store,
        &state.shared_spaces_identity,
        &key_store,
        &link,
        DEFAULT_ORIGIN_URL,
        Utc::now().timestamp_millis(),
    )
    .await
}

fn host_proof_inner(
    store: &SharedSpaceStore,
    identity: &SpaceDeviceIdentity,
    key_store: &dyn SpaceKeyStore,
    link: &SharedSpaceInviteLink,
    allowed_origin: &str,
    nonce: &str,
    now_ms: i64,
) -> Result<String, CommandError> {
    host::compute_host_auth_proof(store, identity, key_store, link, allowed_origin, nonce, now_ms)
        .map_err(host_control_err)
}

#[tauri::command]
pub fn spaces_host_proof(
    state: State<'_, Arc<AppState>>,
    space_id: String,
    nonce: String,
) -> Result<String, CommandError> {
    let link = host_link(&state, &space_id)?;
    let key_store = SecretStoreSpaceKeyStore::new(state.secrets.clone());
    host_proof_inner(
        &state.shared_spaces_store,
        &state.shared_spaces_identity,
        &key_store,
        &link,
        DEFAULT_ORIGIN_URL,
        &nonce,
        Utc::now().timestamp_millis(),
    )
}

#[tauri::command]
pub fn spaces_host_admit(
    state: State<'_, Arc<AppState>>,
    space_id: String,
    join: VerifiedJoin,
    manual_decision: bool,
) -> Result<SpaceRole, CommandError> {
    host::admit(&state.shared_spaces_store, &state.shared_spaces_identity,
        &host_link(&state, &space_id)?, &join, manual_decision, Utc::now().timestamp_millis())
        .map_err(|e| err("spaces", e))
}

fn host_disconnect_inner(
    store: &SharedSpaceStore,
    identity: &SpaceDeviceIdentity,
    space_id: &str,
    peer_id: &str,
    now_ms: i64,
    mut on_changed: impl FnMut(&str, u64),
) -> Result<(), CommandError> {
    let doc = store
        .load_space_document(space_id)
        .map_err(|e| err("spaces", e))?
        .ok_or_else(|| err("spaces", "Unknown space"))?;
    if doc.space.organizer_device_id != identity.device_id
        || !doc.members.iter().any(|m| {
            m.device_id == peer_id
                && m.is_temporary_guest
                && m.status == MembershipStatus::Approved
        })
    {
        return Ok(());
    }
    let before_revision = doc.space.catalog_revision;
    SharedSpaceAccessController::new(store)
        .leave_space(space_id, peer_id, now_ms)
        .map_err(|e| err("spaces", e))?;
    if let Some(after) = current_catalog_revision(store, space_id) {
        if after > before_revision {
            on_changed(space_id, after);
        }
    }
    Ok(())
}

#[tauri::command]
pub fn spaces_host_disconnect(
    app: tauri::AppHandle,
    state: State<'_, Arc<AppState>>,
    space_id: String,
    peer_id: String,
) -> Result<(), CommandError> {
    let now_ms = Utc::now().timestamp_millis();
    clear_peer_cursors(&state.shared_spaces_host_cursors, &space_id, &peer_id);
    host_disconnect_inner(
        &state.shared_spaces_store,
        &state.shared_spaces_identity,
        &space_id,
        &peer_id,
        now_ms,
        |id, rev| emit_catalog_changed(&app, id, rev),
    )
}

fn clear_peer_cursors(
    cursors: &std::sync::Mutex<std::collections::HashMap<(String, String, String), host::HostCatalogCursor>>,
    space_id: &str,
    peer_id: &str,
) {
    let mut map = cursors.lock().unwrap_or_else(|e| e.into_inner());
    map.retain(|(sid, pid, _), _| !(sid == space_id && pid == peer_id));
}

#[allow(clippy::too_many_arguments)]
fn host_catalog_with_cursor_inner(
    store: &SharedSpaceStore,
    identity: &SpaceDeviceIdentity,
    cursors: &std::sync::Mutex<std::collections::HashMap<(String, String, String), host::HostCatalogCursor>>,
    space_id: &str,
    peer_id: &str,
    peer_key: &str,
    revision: Option<&str>,
    catalog_version: Option<u8>,
    access_generation: Option<&str>,
    offset: usize,
    max_bytes: usize,
    now_ms: i64,
) -> Result<String, CommandError> {
    let key = (space_id.to_string(), peer_id.to_string(), peer_key.to_string());
    if offset == 0 {
        let mut map = cursors.lock().unwrap_or_else(|e| e.into_inner());
        map.remove(&key);
    }
    match host::catalog_page_for_request_with_cursor(
        store,
        identity,
        space_id,
        peer_id,
        peer_key,
        host::CatalogRequest {
            catalog_version,
            access_generation,
            revision,
            offset,
        },
        max_bytes,
        now_ms,
    ) {
        Ok((page, maybe_cursor)) => {
            if let Some(cursor) = maybe_cursor {
                let mut map = cursors.lock().unwrap_or_else(|e| e.into_inner());
                map.insert(key, cursor);
            }
            Ok(page)
        }
        Err(_) => {
            let mut map = cursors.lock().unwrap_or_else(|e| e.into_inner());
            map.remove(&key);
            Err(err("spaces", "Catalog unavailable"))
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn host_change_with_cursor_inner(
    store: &SharedSpaceStore,
    identity: &SpaceDeviceIdentity,
    cursors: &std::sync::Mutex<std::collections::HashMap<(String, String, String), host::HostCatalogCursor>>,
    space_id: &str,
    peer_id: &str,
    peer_key: &str,
    base_revision: &str,
    base_generation: &str,
    max_bytes: usize,
    now_ms: i64,
) -> Result<String, CommandError> {
    let base_rev = base_revision
        .parse::<u64>()
        .map_err(|_| err("spaces", "Invalid catalog revision"))?;
    let base_gen = base_generation
        .parse::<u64>()
        .map_err(|_| err("spaces", "Invalid access generation"))?;
    let key = (space_id.to_string(), peer_id.to_string(), peer_key.to_string());
    let base_sequence = {
        let map = cursors.lock().unwrap_or_else(|e| e.into_inner());
        map.get(&key)
            .filter(|c| c.catalog_revision == base_rev && c.access_generation == base_gen)
            .map(|c| c.op_sequence)
    };
    match host::catalog_change_for_request(
        store,
        identity,
        space_id,
        peer_id,
        peer_key,
        base_rev,
        base_gen,
        base_sequence,
        max_bytes,
        now_ms,
    ) {
        Ok(change) => {
            let mut map = cursors.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(next_cursor) = change.next_cursor {
                map.insert(key, next_cursor);
            } else {
                map.remove(&key);
            }
            Ok(change.frame)
        }
        Err(_) => {
            let mut map = cursors.lock().unwrap_or_else(|e| e.into_inner());
            map.remove(&key);
            Err(err("spaces", "Catalog unavailable"))
        }
    }
}

#[tauri::command]
pub fn spaces_host_catalog(
    state: State<'_, Arc<AppState>>,
    space_id: String,
    peer_id: String,
    peer_key: String,
    revision: Option<String>,
    catalog_version: Option<u8>,
    access_generation: Option<String>,
    offset: usize,
    max_bytes: usize,
) -> Result<String, CommandError> {
    host_catalog_with_cursor_inner(
        &state.shared_spaces_store,
        &state.shared_spaces_identity,
        &state.shared_spaces_host_cursors,
        &space_id,
        &peer_id,
        &peer_key,
        revision.as_deref(),
        catalog_version,
        access_generation.as_deref(),
        offset,
        max_bytes,
        Utc::now().timestamp_millis(),
    )
}

#[tauri::command]
pub fn spaces_host_cursor_participants(
    state: State<'_, Arc<AppState>>,
    space_id: String,
    peer_id: String,
    peer_key: String,
) -> Result<serde_json::Value, CommandError> {
    host::cursor_participants(
        &state.shared_spaces_store, &state.shared_spaces_identity,
        &space_id, &peer_id, &peer_key, Utc::now().timestamp_millis(),
    ).map_err(|_| err("spaces", "Cursor unavailable"))
}

#[tauri::command]
#[allow(clippy::too_many_arguments)]
pub fn spaces_host_drag_target(
    state: State<'_, Arc<AppState>>,
    space_id: String,
    peer_id: String,
    peer_key: String,
    item_id: Option<String>,
    target_kind: Option<String>,
    target_id: Option<String>,
    revision: String,
    zone_id: Option<String>,
    zone_revision: Option<String>,
) -> Result<serde_json::Value, CommandError> {
    let resolved_kind = target_kind.as_deref().unwrap_or("card");
    let resolved_id = match (target_id, item_id) {
        (Some(tid), None) => tid,
        (None, Some(iid)) if resolved_kind == "card" => iid,
        (Some(tid), Some(iid)) if resolved_kind == "card" && tid == iid => tid,
        _ => return Err(err("spaces", "Drag unavailable")),
    };
    host::resolve_drag_target(
        &state.shared_spaces_store,
        &state.shared_spaces_identity,
        &space_id,
        &peer_id,
        &peer_key,
        host::DragTargetQuery {
            target_kind: resolved_kind,
            target_id: &resolved_id,
            revision: &revision,
            zone_id: zone_id.as_deref(),
            zone_revision: zone_revision.as_deref(),
        },
        Utc::now().timestamp_millis(),
    )
    .map_err(|_| err("spaces", "Drag unavailable"))
}

fn set_host_session_active_inner(
    store: &SharedSpaceStore,
    identity: &SpaceDeviceIdentity,
    active_hosts: &std::sync::Mutex<HashMap<String, String>>,
    space_id: &str,
    session_id: &str,
    active: bool,
) -> Result<(), CommandError> {
    if session_id.trim().is_empty() || session_id.len() > 128 {
        return Err(err("spaces", "Invalid host session id"));
    }
    let mut map = active_hosts.lock().unwrap_or_else(|e| e.into_inner());
    if active {
        host::verify_organizer_document(store, identity, space_id).map_err(host_control_err)?;
        map.insert(space_id.to_string(), session_id.to_string());
    } else if map.get(space_id).map(|s| s.as_str()) == Some(session_id) {
        map.remove(space_id);
    }
    Ok(())
}

#[tauri::command]
pub fn spaces_host_session_active(
    state: State<'_, Arc<AppState>>,
    space_id: String,
    session_id: String,
    active: bool,
) -> Result<(), CommandError> {
    set_host_session_active_inner(
        &state.shared_spaces_store,
        &state.shared_spaces_identity,
        &state.shared_spaces_active_hosts,
        &space_id,
        &session_id,
        active,
    )?;
    if !active {
        close_matching_file_status_session(&state, &space_id, &session_id);
    }
    Ok(())
}

#[tauri::command]
#[allow(clippy::too_many_arguments)]
pub fn spaces_host_organizer_drag_target(
    state: State<'_, Arc<AppState>>,
    space_id: String,
    target_kind: String,
    target_id: String,
    revision: String,
    zone_id: Option<String>,
    zone_revision: Option<String>,
) -> Result<serde_json::Value, CommandError> {
    host::resolve_organizer_drag_target(
        &state.shared_spaces_store,
        &state.shared_spaces_identity,
        &space_id,
        host::DragTargetQuery {
            target_kind: &target_kind,
            target_id: &target_id,
            revision: &revision,
            zone_id: zone_id.as_deref(),
            zone_revision: zone_revision.as_deref(),
        },
        Utc::now().timestamp_millis(),
    )
    .map_err(|_| err("spaces", "Drag unavailable"))
}

// Intentionally does NOT emit `space-catalog-changed`: `spaceHostChannel.ts`
// broadcasts `SPACE_CATALOG_CHANGED` (including `zone_delta` for `move_zone`)
// to open subscribed guests and triggers the organizer refresh directly.
#[tauri::command]
#[allow(clippy::too_many_arguments)]
pub fn spaces_host_organizer_drag_commit(
    state: State<'_, Arc<AppState>>,
    space_id: String,
    target_kind: String,
    target_id: String,
    expected_version: String,
    expected_generation: String,
    zone_id: Option<String>,
    x: f64,
    y: f64,
) -> Result<String, CommandError> {
    host::organizer_drag_commit(
        &state.shared_spaces_store,
        &state.shared_spaces_identity,
        &space_id,
        host::OrganizerDragCommitRequest {
            target_kind: &target_kind,
            target_id: &target_id,
            expected_version: &expected_version,
            expected_generation: &expected_generation,
            zone_id: zone_id.as_deref(),
            x,
            y,
        },
        Utc::now().timestamp_millis(),
    )
    .map_err(|_| err("spaces", "Drag commit failed"))
}

#[tauri::command]
pub fn spaces_host_drag_operation_targets(
    state: State<'_, Arc<AppState>>,
    space_id: String,
    peer_id: String,
    peer_key: String,
    operation_json: String,
) -> Result<serde_json::Value, CommandError> {
    host::drag_operation_targets(
        &state.shared_spaces_store,
        &state.shared_spaces_identity,
        &space_id,
        &peer_id,
        &peer_key,
        &operation_json,
        Utc::now().timestamp_millis(),
    )
    .map_err(|_| err("spaces", "Drag unavailable"))
}

#[tauri::command]
pub fn spaces_host_change(
    state: State<'_, Arc<AppState>>,
    space_id: String,
    peer_id: String,
    peer_key: String,
    base_revision: String,
    base_generation: String,
    max_bytes: usize,
) -> Result<String, CommandError> {
    host_change_with_cursor_inner(
        &state.shared_spaces_store,
        &state.shared_spaces_identity,
        &state.shared_spaces_host_cursors,
        &space_id,
        &peer_id,
        &peer_key,
        &base_revision,
        &base_generation,
        max_bytes,
        Utc::now().timestamp_millis(),
    )
}

// Intentionally does NOT emit `space-catalog-changed`: `spaceHostChannel.ts`
// broadcasts `SPACE_CATALOG_CHANGED` to open subscribed guests and triggers the
// organizer panel refresh directly from the applied `SPACE_MOVE_RESULT`.
#[tauri::command]
pub fn spaces_host_move(
    state: State<'_, Arc<AppState>>,
    space_id: String,
    peer_id: String,
    peer_key: String,
    operation_json: String,
) -> Result<String, CommandError> {
    host::guest_move(
        &state.shared_spaces_store,
        &state.shared_spaces_identity,
        &space_id,
        &peer_id,
        &peer_key,
        &operation_json,
        Utc::now().timestamp_millis(),
    )
    .map_err(|_| err("spaces", "Invalid movement request"))
}

// Intentionally does NOT emit `space-catalog-changed`: `spaceHostChannel.ts`
// sends `SPACE_ZONE_RESULT` first, then broadcasts `SPACE_CATALOG_CHANGED` to
// open subscribed guests and triggers the organizer refresh directly.
#[tauri::command]
pub fn spaces_host_zone(
    state: State<'_, Arc<AppState>>,
    space_id: String,
    peer_id: String,
    peer_key: String,
    operation_json: String,
) -> Result<String, CommandError> {
    host::guest_zone(
        &state.shared_spaces_store,
        &state.shared_spaces_identity,
        &space_id,
        &peer_id,
        &peer_key,
        &operation_json,
        Utc::now().timestamp_millis(),
    )
    .map_err(|_| err("spaces", "Invalid zone command"))
}

// ===========================================================================
// Live File Availability Commands (DEV-only, S4.2b)
// ===========================================================================

#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize)]
#[serde(rename_all = "camelCase")]
pub struct LocalSpaceDeviceIdentityDto {
    pub device_id: String,
    pub public_key_b64: String,
}

#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize)]
#[serde(rename_all = "camelCase")]
pub struct HostFileStatusReverifyBeginDto {
    pub batch_id: String,
    pub access_generation: String,
    pub invalidated_entries: Vec<host::HostFileStatusPublicEntry>,
    pub job_count: usize,
}

fn close_file_status_session_for_space(state: &AppState, space_id: &str) {
    let removed = state
        .shared_spaces_file_status_sessions
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .remove(space_id);
    if let Some(session_arc) = removed {
        let mut session = session_arc.lock().unwrap_or_else(|e| e.into_inner());
        session.close();
    }
    state
        .shared_spaces_reverify_batches
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .retain(|_, batch| batch.space_id != space_id);
}

fn close_matching_file_status_session(state: &AppState, space_id: &str, host_session_id: &str) {
    let maybe_arc = {
        let mut sessions = state
            .shared_spaces_file_status_sessions
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let matches = sessions.get(space_id).is_some_and(|arc| {
            arc.lock()
                .unwrap_or_else(|e| e.into_inner())
                .host_session_id()
                == host_session_id
        });
        if matches {
            sessions.remove(space_id)
        } else {
            None
        }
    };
    if let Some(session_arc) = maybe_arc {
        let mut session = session_arc.lock().unwrap_or_else(|e| e.into_inner());
        session.close();
    }
    state
        .shared_spaces_reverify_batches
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .retain(|_, batch| !(batch.space_id == space_id && batch.host_session_id == host_session_id));
}

fn get_matching_file_status_session(
    sessions: &std::sync::Mutex<HashMap<String, Arc<std::sync::Mutex<host::HostFileStatusSession>>>>,
    space_id: &str,
    host_session_id: &str,
) -> Result<Arc<std::sync::Mutex<host::HostFileStatusSession>>, CommandError> {
    let map = sessions.lock().unwrap_or_else(|e| e.into_inner());
    let Some(session_arc) = map.get(space_id) else {
        return Err(err("spaces", "File status session not active"));
    };
    let matches = session_arc
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .host_session_id()
        == host_session_id;
    if !matches {
        return Err(err("spaces", "Stale file status session"));
    }
    Ok(Arc::clone(session_arc))
}

#[allow(clippy::too_many_arguments)]
fn host_file_status_open_inner(
    store: &SharedSpaceStore,
    identity: &SpaceDeviceIdentity,
    sessions: &std::sync::Mutex<HashMap<String, Arc<std::sync::Mutex<host::HostFileStatusSession>>>>,
    batches: &std::sync::Mutex<HashMap<String, host::HostOrganizerReverifyBatch>>,
    space_id: &str,
    host_session_id: &str,
    now_ms: i64,
) -> Result<host::HostFileStatusSyncResult, CommandError> {
    if host_session_id.trim().is_empty() || host_session_id.len() > 128 {
        return Err(err("spaces", "Invalid host session id"));
    }
    host::verify_organizer_document(store, identity, space_id).map_err(host_control_err)?;
    let mut next = host::HostFileStatusSession::new(space_id, host_session_id, &identity.device_id);
    let result = next
        .sync_catalog(store, identity, true, now_ms)
        .map_err(|e| err("spaces", e))?;
    let previous = {
        let mut map = sessions.lock().unwrap_or_else(|e| e.into_inner());
        map.insert(space_id.to_string(), Arc::new(std::sync::Mutex::new(next)))
    };
    if let Some(prev_arc) = previous {
        let mut prev = prev_arc.lock().unwrap_or_else(|e| e.into_inner());
        prev.close();
    }
    batches
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .retain(|_, batch| batch.space_id != space_id || batch.host_session_id == host_session_id);
    Ok(result)
}

#[tauri::command]
pub fn spaces_local_device_identity(
    state: State<'_, Arc<AppState>>,
) -> Result<LocalSpaceDeviceIdentityDto, CommandError> {
    Ok(LocalSpaceDeviceIdentityDto {
        device_id: state.shared_spaces_identity.device_id.clone(),
        public_key_b64: state.shared_spaces_identity.public_key_b64(),
    })
}

fn guest_err(e: downdone_core::spaces::GuestSessionError) -> CommandError {
    CommandError::new(e.code(), e.to_string())
}

#[tauri::command]
pub fn spaces_guest_session_begin(
    state: State<'_, Arc<AppState>>,
    request: downdone_core::spaces::GuestSessionBeginRequest,
) -> Result<downdone_core::spaces::GuestSessionBeginResponse, CommandError> {
    state
        .shared_spaces_guest_sessions
        .begin_session(
            &state.shared_spaces_store,
            &state.shared_spaces_identity,
            request,
            false,
        )
        .map_err(guest_err)
}

#[tauri::command]
pub fn spaces_guest_sign_join(
    state: State<'_, Arc<AppState>>,
    request: downdone_core::spaces::GuestSignJoinRequest,
) -> Result<downdone_core::spaces::GuestSignatureResponse, CommandError> {
    state
        .shared_spaces_guest_sessions
        .sign_join(&state.shared_spaces_identity, request)
        .map_err(guest_err)
}

#[tauri::command]
pub fn spaces_guest_confirm_admission(
    state: State<'_, Arc<AppState>>,
    request: downdone_core::spaces::GuestConfirmAdmissionRequest,
) -> Result<(), CommandError> {
    state
        .shared_spaces_guest_sessions
        .confirm_admission(
            &state.shared_spaces_store,
            &state.shared_spaces_identity,
            request,
            Utc::now().timestamp_millis(),
        )
        .map_err(guest_err)
}

#[tauri::command]
pub fn spaces_guest_sign_answer(
    state: State<'_, Arc<AppState>>,
    request: downdone_core::spaces::GuestSignAnswerRequest,
) -> Result<downdone_core::spaces::GuestSignatureResponse, CommandError> {
    state
        .shared_spaces_guest_sessions
        .sign_answer(&state.shared_spaces_identity, request)
        .map_err(guest_err)
}

#[tauri::command]
pub fn spaces_guest_sign_move(
    state: State<'_, Arc<AppState>>,
    request: downdone_core::spaces::GuestSignMoveRequest,
) -> Result<downdone_core::spaces::GuestSignedFrameResponse, CommandError> {
    state
        .shared_spaces_guest_sessions
        .sign_move(
            &state.shared_spaces_identity,
            request,
            Utc::now().timestamp_millis(),
        )
        .map_err(guest_err)
}

#[tauri::command]
pub fn spaces_guest_sign_zone_command(
    state: State<'_, Arc<AppState>>,
    request: downdone_core::spaces::GuestSignZoneCommandRequest,
) -> Result<downdone_core::spaces::GuestSignedZoneResponse, CommandError> {
    state
        .shared_spaces_guest_sessions
        .sign_zone_command(
            &state.shared_spaces_identity,
            request,
            Utc::now().timestamp_millis(),
        )
        .map_err(guest_err)
}

#[tauri::command]
pub fn spaces_guest_bind_file_status_session(
    state: State<'_, Arc<AppState>>,
    request: downdone_core::spaces::GuestBindFileStatusRequest,
) -> Result<downdone_core::spaces::GuestBindFileStatusResponse, CommandError> {
    state
        .shared_spaces_guest_sessions
        .bind_file_status_session(
            &state.shared_spaces_store,
            &state.shared_spaces_identity,
            request,
        )
        .map_err(guest_err)
}

#[tauri::command]
pub fn spaces_guest_session_end(
    state: State<'_, Arc<AppState>>,
    guest_session_id: String,
    reason: Option<String>,
) -> Result<(), CommandError> {
    state.shared_spaces_guest_sessions.end_session(
        &state.shared_spaces_store,
        &guest_session_id,
        reason.as_deref(),
        Utc::now().timestamp_millis(),
    );
    Ok(())
}

fn guest_binding_fingerprints_inner(
    store: &SharedSpaceStore,
    identity: &SpaceDeviceIdentity,
    guest_sessions: &downdone_core::spaces::GuestSessionManager,
    guest_session_id: &str,
    space_id: &str,
    item_ids: Option<&[String]>,
) -> Result<HashMap<String, String>, CommandError> {
    guest_sessions
        .authorize_file_status(store, identity, guest_session_id, space_id, None)
        .map_err(guest_err)?;
    host::try_local_binding_fingerprints(store, space_id, item_ids).map_err(|e| err("spaces", e))
}

#[tauri::command]
pub fn spaces_guest_binding_fingerprints(
    state: State<'_, Arc<AppState>>,
    guest_session_id: String,
    space_id: String,
    item_ids: Option<Vec<String>>,
) -> Result<HashMap<String, String>, CommandError> {
    guest_binding_fingerprints_inner(
        &state.shared_spaces_store,
        &state.shared_spaces_identity,
        &state.shared_spaces_guest_sessions,
        &guest_session_id,
        &space_id,
        item_ids.as_deref(),
    )
}

#[allow(clippy::too_many_arguments)]
async fn guest_verify_owned_files_inner(
    store: &SharedSpaceStore,
    identity: &SpaceDeviceIdentity,
    guest_sessions: &downdone_core::spaces::GuestSessionManager,
    file_source: Arc<dyn downdone_core::spaces::SpaceLocalFileSource>,
    guest_session_id: &str,
    space_id: &str,
    access_generation: &str,
    check_session_id: &str,
    items: &[host::GuestOwnedVerifyItemInput],
    now_ms: i64,
) -> Result<Vec<host::GuestOwnedVerificationReport>, CommandError> {
    let gen = access_generation
        .parse::<u64>()
        .ok()
        .filter(|g| g.to_string() == access_generation)
        .ok_or_else(|| err("spaces", "Invalid access_generation"))?;
    let auth = guest_sessions
        .authorize_file_status(
            store,
            identity,
            guest_session_id,
            space_id,
            Some((gen, check_session_id)),
        )
        .map_err(guest_err)?;
    let reports = host::verify_guest_owned_files_async(
        store,
        identity,
        file_source,
        space_id,
        access_generation,
        check_session_id,
        items,
        now_ms,
    )
    .await
    .map_err(|e| err("spaces", e))?;
    // Fail closed if session closed, revoked, or rebound during async SHA-256 verification.
    guest_sessions
        .verify_file_status_still_current(
            store,
            identity,
            guest_session_id,
            space_id,
            auth.epoch,
            (gen, check_session_id),
        )
        .map_err(guest_err)?;
    Ok(reports)
}

#[tauri::command]
pub async fn spaces_guest_verify_owned_files(
    state: State<'_, Arc<AppState>>,
    guest_session_id: String,
    space_id: String,
    access_generation: String,
    check_session_id: String,
    items: Vec<host::GuestOwnedVerifyItemInput>,
) -> Result<Vec<host::GuestOwnedVerificationReport>, CommandError> {
    let source = Arc::new(downdone_core::spaces::SystemSpaceLocalFileSource);
    guest_verify_owned_files_inner(
        &state.shared_spaces_store,
        &state.shared_spaces_identity,
        &state.shared_spaces_guest_sessions,
        source,
        &guest_session_id,
        &space_id,
        &access_generation,
        &check_session_id,
        &items,
        Utc::now().timestamp_millis(),
    )
    .await
}

#[tauri::command]
pub fn spaces_host_file_status_open(
    state: State<'_, Arc<AppState>>,
    space_id: String,
    host_session_id: String,
) -> Result<host::HostFileStatusSyncResult, CommandError> {
    host_file_status_open_inner(
        &state.shared_spaces_store,
        &state.shared_spaces_identity,
        &state.shared_spaces_file_status_sessions,
        &state.shared_spaces_reverify_batches,
        &space_id,
        &host_session_id,
        Utc::now().timestamp_millis(),
    )
}

#[tauri::command]
pub fn spaces_host_file_status_close(
    state: State<'_, Arc<AppState>>,
    space_id: String,
    host_session_id: String,
) -> Result<(), CommandError> {
    close_matching_file_status_session(&state, &space_id, &host_session_id);
    Ok(())
}

#[tauri::command]
pub fn spaces_host_file_status_sync_catalog(
    state: State<'_, Arc<AppState>>,
    space_id: String,
    host_session_id: String,
    force_generation_reset: Option<bool>,
) -> Result<host::HostFileStatusSyncResult, CommandError> {
    let session_arc = get_matching_file_status_session(
        &state.shared_spaces_file_status_sessions,
        &space_id,
        &host_session_id,
    )?;
    let mut session = session_arc.lock().unwrap_or_else(|e| e.into_inner());
    session
        .sync_catalog(
            &state.shared_spaces_store,
            &state.shared_spaces_identity,
            force_generation_reset.unwrap_or(false),
            Utc::now().timestamp_millis(),
        )
        .map_err(|e| err("spaces", e))
}

#[tauri::command]
#[allow(clippy::too_many_arguments)]
pub fn spaces_host_file_status_subscribe(
    state: State<'_, Arc<AppState>>,
    space_id: String,
    host_session_id: String,
    peer_id: String,
    peer_key: String,
    connection_binding: String,
    access_generation: String,
) -> Result<host::HostFileStatusSubscribeResult, CommandError> {
    let session_arc = get_matching_file_status_session(
        &state.shared_spaces_file_status_sessions,
        &space_id,
        &host_session_id,
    )?;
    let mut session = session_arc.lock().unwrap_or_else(|e| e.into_inner());
    session
        .subscribe_peer(
            &state.shared_spaces_store,
            &state.shared_spaces_identity,
            &peer_id,
            &peer_key,
            &connection_binding,
            &access_generation,
            Utc::now().timestamp_millis(),
        )
        .map_err(|e| err("spaces", e))
}

#[tauri::command]
pub fn spaces_host_file_status_disconnect_peer(
    state: State<'_, Arc<AppState>>,
    space_id: String,
    host_session_id: String,
    peer_id: String,
    connection_binding: String,
) -> Result<host::HostFileStatusDeltaResult, CommandError> {
    let session_arc = get_matching_file_status_session(
        &state.shared_spaces_file_status_sessions,
        &space_id,
        &host_session_id,
    )?;
    let mut session = session_arc.lock().unwrap_or_else(|e| e.into_inner());
    Ok(session.disconnect_peer(&peer_id, &connection_binding, Utc::now().timestamp_millis()))
}

#[tauri::command]
#[allow(clippy::too_many_arguments)]
pub fn spaces_host_file_status_report(
    state: State<'_, Arc<AppState>>,
    space_id: String,
    host_session_id: String,
    peer_id: String,
    peer_key: String,
    connection_binding: String,
    check_session_id: String,
    access_generation: String,
    reports: Vec<host::HostFileStatusPeerReportInput>,
) -> Result<host::HostFileStatusDeltaResult, CommandError> {
    let session_arc = get_matching_file_status_session(
        &state.shared_spaces_file_status_sessions,
        &space_id,
        &host_session_id,
    )?;
    let mut session = session_arc.lock().unwrap_or_else(|e| e.into_inner());
    Ok(session.apply_peer_reports(
        &state.shared_spaces_store,
        &state.shared_spaces_identity,
        &peer_id,
        &peer_key,
        &connection_binding,
        &check_session_id,
        &access_generation,
        &reports,
        Utc::now().timestamp_millis(),
    ))
}

#[tauri::command]
#[allow(clippy::too_many_arguments)]
pub fn spaces_host_file_status_invalidate(
    state: State<'_, Arc<AppState>>,
    space_id: String,
    host_session_id: String,
    peer_id: String,
    peer_key: String,
    connection_binding: String,
    check_session_id: String,
    access_generation: String,
    items: Vec<host::HostFileStatusInvalidateInput>,
) -> Result<host::HostFileStatusDeltaResult, CommandError> {
    let session_arc = get_matching_file_status_session(
        &state.shared_spaces_file_status_sessions,
        &space_id,
        &host_session_id,
    )?;
    let mut session = session_arc.lock().unwrap_or_else(|e| e.into_inner());
    Ok(session.apply_peer_invalidations(
        &state.shared_spaces_store,
        &state.shared_spaces_identity,
        &peer_id,
        &peer_key,
        &connection_binding,
        &check_session_id,
        &access_generation,
        &items,
        Utc::now().timestamp_millis(),
    ))
}

#[tauri::command]
pub fn spaces_host_file_status_invalidate_organizer(
    state: State<'_, Arc<AppState>>,
    space_id: String,
    host_session_id: String,
    item_id: String,
) -> Result<host::HostFileStatusDeltaResult, CommandError> {
    let session_arc = get_matching_file_status_session(
        &state.shared_spaces_file_status_sessions,
        &space_id,
        &host_session_id,
    )?;
    let mut session = session_arc.lock().unwrap_or_else(|e| e.into_inner());
    Ok(session.invalidate_organizer_binding(
        &state.shared_spaces_store,
        &state.shared_spaces_identity,
        &item_id,
        Utc::now().timestamp_millis(),
    ))
}

#[tauri::command]
pub fn spaces_host_file_status_reverify_organizer_begin(
    state: State<'_, Arc<AppState>>,
    space_id: String,
    host_session_id: String,
    item_ids: Option<Vec<String>>,
) -> Result<HostFileStatusReverifyBeginDto, CommandError> {
    let session_arc = get_matching_file_status_session(
        &state.shared_spaces_file_status_sessions,
        &space_id,
        &host_session_id,
    )?;
    let batch = {
        let mut session = session_arc.lock().unwrap_or_else(|e| e.into_inner());
        session
            .begin_organizer_reverify(
                &state.shared_spaces_store,
                &state.shared_spaces_identity,
                item_ids.as_deref(),
                Utc::now().timestamp_millis(),
            )
            .map_err(|e| err("spaces", e))?
    };
    let batch_id = format!("rev-{}", Uuid::new_v4());
    let dto = HostFileStatusReverifyBeginDto {
        batch_id: batch_id.clone(),
        access_generation: batch.access_generation.to_string(),
        invalidated_entries: batch.invalidated_entries.clone(),
        job_count: batch.jobs.len(),
    };
    if !batch.jobs.is_empty() {
        state
            .shared_spaces_reverify_batches
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(batch_id, batch);
    }
    Ok(dto)
}

#[tauri::command]
pub async fn spaces_host_file_status_reverify_organizer_run(
    state: State<'_, Arc<AppState>>,
    space_id: String,
    host_session_id: String,
    batch_id: String,
) -> Result<host::HostFileStatusDeltaResult, CommandError> {
    let batch = state
        .shared_spaces_reverify_batches
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .remove(&batch_id)
        .ok_or_else(|| err("spaces", "Reverify batch not found"))?;
    if batch.space_id != space_id || batch.host_session_id != host_session_id {
        return Err(err("spaces", "Stale reverify batch"));
    }
    let session_arc = get_matching_file_status_session(
        &state.shared_spaces_file_status_sessions,
        &space_id,
        &host_session_id,
    )?;
    let source = Arc::new(downdone_core::spaces::SystemSpaceLocalFileSource);
    let outcomes = host::run_organizer_reverify_async(
        &state.shared_spaces_store,
        source,
        &batch,
        Utc::now().timestamp_millis(),
    )
    .await;
    let mut session = session_arc.lock().unwrap_or_else(|e| e.into_inner());
    Ok(session.commit_organizer_reverify(&batch, &outcomes, Utc::now().timestamp_millis()))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Mutex;
    use tempfile::TempDir;

    fn setup_space(mode: SpaceMode) -> (TempDir, SharedSpaceStore, SpaceDeviceIdentity, String, SharedSpaceInviteLink) {
        let dir = TempDir::new().expect("temp dir");
        let store = SharedSpaceStore::open(dir.path()).expect("open store");
        let organizer = SpaceDeviceIdentity::generate().expect("organizer identity");
        let access = SharedSpaceAccessController::new(&store);
        let created = access
            .create_space(
                "Sync Test",
                mode,
                &organizer,
                "Organizer PC",
                Some("Windows"),
                if mode == SpaceMode::Board { Some(86_400) } else { None },
                None,
                1_000,
            )
            .expect("create space");
        let space_id = created.document.space.space_id.clone();
        (dir, store, organizer, space_id, created.invite_link)
    }

    fn admit_guest(
        store: &SharedSpaceStore,
        organizer: &SpaceDeviceIdentity,
        space_id: &str,
        invite: &SharedSpaceInviteLink,
        guest: &SpaceDeviceIdentity,
        role: SpaceRole,
        is_temporary_guest: bool,
        now_ms: i64,
    ) {
        let access = SharedSpaceAccessController::new(store);
        access
            .submit_join_request(
                space_id,
                &invite.invite_id,
                Some(&invite.invite_secret_hash_hex()),
                &guest.device_id,
                &guest.public_key_b64(),
                "Guest",
                Some("Browser"),
                is_temporary_guest,
                now_ms,
            )
            .expect("submit join");
        access
            .admit_pending_member(space_id, &organizer.device_id, &guest.device_id, role, now_ms)
            .expect("admit guest");
    }

    #[test]
    fn event_payload_serializes_exact_u64_string_without_secrets() {
        let event = SpaceCatalogChangedEvent::new("space-abc", 9_007_199_254_740_993u64);
        let json = serde_json::to_value(&event).expect("serialize");
        let obj = json.as_object().expect("json object");
        assert_eq!(obj.len(), 2);
        assert_eq!(obj.get("spaceId"), Some(&serde_json::json!("space-abc")));
        assert_eq!(
            obj.get("revision"),
            Some(&serde_json::json!("9007199254740993"))
        );

        let max_event = SpaceCatalogChangedEvent::new("space-max", u64::MAX);
        let max_json = serde_json::to_value(&max_event).expect("serialize max");
        assert_eq!(max_json["revision"], serde_json::json!(u64::MAX.to_string()));
    }

    #[test]
    fn delivery_error_does_not_fail_persisted_write() {
        let (_dir, store, organizer, space_id, _invite) = setup_space(SpaceMode::Board);
        let mut attempted = 0usize;
        create_note_inner(
            &store,
            &organizer,
            &space_id,
            "Persisted Note",
            "hello",
            None,
            None,
            None,
            2_000,
            |id, rev| {
                attempted += 1;
                notify_catalog_changed_with(id, rev, |_payload| Err::<(), &str>("ipc closed"));
            },
        )
        .expect("saved write must succeed even if event delivery fails");
        assert_eq!(attempted, 1);
        let doc = store
            .load_space_document(&space_id)
            .expect("load")
            .expect("exists");
        assert_eq!(doc.items.len(), 1);
        assert_eq!(doc.items[0].title, "Persisted Note");
        assert_eq!(doc.space.catalog_revision, 2);
    }

    #[test]
    fn revision_changing_commands_emit_and_noop_or_failed_writes_do_not() {
        use std::cell::RefCell;
        let (dir, store, organizer, space_id, invite) = setup_space(SpaceMode::Board);
        let events: RefCell<Vec<(String, String)>> = RefCell::new(Vec::new());
        let mut record = |id: &str, rev: u64| events.borrow_mut().push((id.to_string(), rev.to_string()));

        // Failed create_note (empty title) emits nothing
        assert!(create_note_inner(
            &store, &organizer, &space_id, "", "body", None, None, None, 2_000, &mut record
        )
        .is_err());
        assert!(events.borrow().is_empty());

        // create_note -> rev 2
        create_note_inner(
            &store,
            &organizer,
            &space_id,
            "Note 1",
            "v1",
            None,
            Some(10.0),
            Some(20.0),
            2_100,
            &mut record,
        )
        .expect("create note");
        let note_id = store
            .load_space_document(&space_id)
            .unwrap()
            .unwrap()
            .items[0]
            .item_id
            .clone();

        // update_note -> rev 3
        update_note_inner(&store, &organizer, &space_id, &note_id, "v2", 2_200, &mut record)
            .expect("update note");

        // create_link -> rev 4
        create_link_inner(
            &store,
            &organizer,
            &space_id,
            "Example",
            "https://example.com",
            None,
            None,
            None,
            2_300,
            &mut record,
        )
        .expect("create link");

        // move_board_item -> rev 5
        move_board_item_inner(
            &store,
            &organizer,
            &space_id,
            &note_id,
            100.0,
            200.0,
            None,
            None,
            None,
            2_400,
            &mut record,
        )
        .expect("move item");

        // publish_paths (folder + file) -> emits once with final rev 7
        let sub = dir.path().join("batch");
        std::fs::create_dir_all(&sub).unwrap();
        let file_path = sub.join("hello.txt");
        std::fs::write(&file_path, b"hello").unwrap();
        publish_paths_inner(
            &store,
            &organizer,
            &space_id,
            &[sub.to_string_lossy().into_owned()],
            None,
            2_500,
            &mut record,
        )
        .expect("publish paths");
        let pub_rev = current_catalog_revision(&store, &space_id).unwrap();
        assert_eq!(pub_rev, 7);

        // unpublish_item -> rev 8
        unpublish_item_inner(&store, &organizer, &space_id, &note_id, 2_600, &mut record)
            .expect("unpublish");
        // duplicate unpublish_item -> no emit
        let count_before_dup = events.borrow().len();
        unpublish_item_inner(&store, &organizer, &space_id, &note_id, 2_650, &mut record)
            .expect("duplicate unpublish");
        assert_eq!(events.borrow().len(), count_before_dup);

        // Admit guests for role change, revoke, and disconnect tests
        let guest_a = SpaceDeviceIdentity::generate().unwrap();
        let guest_b = SpaceDeviceIdentity::generate().unwrap();
        let guest_pending = SpaceDeviceIdentity::generate().unwrap();
        admit_guest(&store, &organizer, &space_id, &invite, &guest_a, SpaceRole::Viewer, false, 2_700);
        admit_guest(&store, &organizer, &space_id, &invite, &guest_b, SpaceRole::Member, true, 2_750);
        SharedSpaceAccessController::new(&store)
            .submit_join_request(
                &space_id,
                &invite.invite_id,
                Some(&invite.invite_secret_hash_hex()),
                &guest_pending.device_id,
                &guest_pending.public_key_b64(),
                "Pending",
                None,
                true,
                2_760,
            )
            .unwrap();

        // Upgrade Viewer -> Member does NOT bump catalog_revision or emit
        let count_before_upgrade = events.borrow().len();
        change_member_role_inner(
            &store,
            &organizer,
            &space_id,
            &guest_a.device_id,
            "member",
            2_800,
            &mut record,
        )
        .expect("upgrade");
        assert_eq!(events.borrow().len(), count_before_upgrade);

        // Downgrade Member -> Viewer DOES invalidate access and bump rev 9
        change_member_role_inner(
            &store,
            &organizer,
            &space_id,
            &guest_a.device_id,
            "viewer",
            2_850,
            &mut record,
        )
        .expect("downgrade");

        // Revoking a pending member does NOT bump catalog_revision or emit
        let count_before_pending_revoke = events.borrow().len();
        let mut revoked_calls = Vec::new();
        revoke_member_inner(
            &store,
            &organizer,
            &space_id,
            &guest_pending.device_id,
            2_900,
            |id, peer| {
                revoked_calls.push((id.to_string(), peer.to_string()));
                Ok(())
            },
            &mut record,
        )
        .expect("revoke pending");
        assert_eq!(events.borrow().len(), count_before_pending_revoke);

        // Revoking an approved member emits revoke FIRST, then catalog changed (rev 10)
        let order: RefCell<Vec<String>> = RefCell::new(Vec::new());
        revoke_member_inner(
            &store,
            &organizer,
            &space_id,
            &guest_a.device_id,
            2_950,
            |id, peer| {
                order.borrow_mut().push(format!("revoke:{id}:{peer}"));
                Ok(())
            },
            |id, rev| {
                order.borrow_mut().push(format!("catalog:{id}:{rev}"));
                record(id, rev);
            },
        )
        .expect("revoke approved");
        assert_eq!(
            *order.borrow(),
            vec![
                format!("revoke:{space_id}:{}", guest_a.device_id),
                format!("catalog:{space_id}:10"),
            ]
        );

        // host_disconnect for non-guest emits nothing
        let count_before_noop_disc = events.borrow().len();
        host_disconnect_inner(&store, &organizer, &space_id, "unknown", 3_000, &mut record)
            .expect("noop disconnect");
        assert_eq!(events.borrow().len(), count_before_noop_disc);

        // host_disconnect for approved temporary guest bumps rev 11 and emits
        host_disconnect_inner(
            &store,
            &organizer,
            &space_id,
            &guest_b.device_id,
            3_050,
            &mut record,
        )
        .expect("guest disconnect");

        // guest_move (spaces_host_move path) increments catalog_revision WITHOUT emitting local event
        let guest_c = SpaceDeviceIdentity::generate().unwrap();
        let access = SharedSpaceAccessController::new(&store);
        let new_invite = access
            .rotate_invite(&space_id, &organizer.device_id, None, 3_100)
            .expect("rotate");
        admit_guest(&store, &organizer, &space_id, &new_invite, &guest_c, SpaceRole::Member, true, 3_150);
        let doc_before_move = store.load_space_document(&space_id).unwrap().unwrap();
        let link_item = doc_before_move
            .items
            .iter()
            .find(|i| !i.deleted && i.kind == SpaceItemKind::Link)
            .unwrap();
        let mut pos = link_item.board_position.clone().unwrap();
        pos.x += 50.0;
        let move_op = guest_c
            .sign_operation(SpaceOperation {
                op_id: "op-guest-move-1".into(),
                space_id: space_id.clone(),
                sequence: None,
                author_device_id: guest_c.device_id.clone(),
                base_item_revision: link_item.revision,
                action: SpaceOperationAction::MoveItem,
                target_item_id: Some(link_item.item_id.clone()),
                access_generation: doc_before_move.space.access_generation,
                created_at_ms: 3_200,
                payload_json: serde_json::to_string(&SharedSpaceMoveItemPayload {
                    parent_folder_id: None,
                    board_position: Some(pos),
                })
                .unwrap(),
                signature_b64: String::new(),
            })
            .unwrap();
        let move_reply = host::guest_move(
            &store,
            &organizer,
            &space_id,
            &guest_c.device_id,
            &guest_c.public_key_b64(),
            &serde_json::to_string(&move_op).unwrap(),
            3_200,
        )
        .expect("guest move");
        let move_json: serde_json::Value = serde_json::from_str(&move_reply).unwrap();
        assert_eq!(move_json["status"], "applied");
        assert_eq!(move_json["revision"], "12");
        assert_eq!(events.borrow().last().map(|(_, r)| r.as_str()), Some("11"));

        // save_space Board -> Folder emits (rev 13); saving again as Folder does not emit
        save_space_inner(&store, &organizer, &space_id, &[], 3_300, &mut record)
            .expect("save board");
        let count_after_save = events.borrow().len();
        save_space_inner(&store, &organizer, &space_id, &[], 3_350, &mut record)
            .expect("save folder noop");
        assert_eq!(events.borrow().len(), count_after_save);

        let recorded = events.borrow();
        let revisions: Vec<&str> = recorded.iter().map(|(_, r)| r.as_str()).collect();
        assert_eq!(revisions, vec!["2", "3", "4", "5", "7", "8", "9", "10", "11", "13"]);
        assert!(recorded.iter().all(|(id, _)| id == &space_id));
    }

    #[test]
    fn emit_catalog_changed_targets_main_window_only() {
        use tauri::{
            test::{mock_builder, mock_context, noop_assets},
            Listener, WebviewUrl, WebviewWindowBuilder,
        };

        // No windows yet: must not panic or error
        let empty_app = mock_builder().build(mock_context(noop_assets())).expect("mock app");
        emit_catalog_changed(&empty_app.handle(), "space-empty", 2);

        let app = mock_builder().build(mock_context(noop_assets())).expect("mock app");
        let main_win = WebviewWindowBuilder::new(&app, "main", WebviewUrl::default())
            .build()
            .expect("main window");
        let qr_win = WebviewWindowBuilder::new(&app, "phone-qr", WebviewUrl::default())
            .build()
            .expect("qr window");

        let main_received = Arc::new(Mutex::new(Vec::<String>::new()));
        let qr_received = Arc::new(Mutex::new(Vec::<String>::new()));

        let main_sink = Arc::clone(&main_received);
        main_win.listen(SPACE_CATALOG_CHANGED_EVENT, move |event| {
            main_sink.lock().unwrap().push(event.payload().to_string());
        });
        let qr_sink = Arc::clone(&qr_received);
        qr_win.listen(SPACE_CATALOG_CHANGED_EVENT, move |event| {
            qr_sink.lock().unwrap().push(event.payload().to_string());
        });

        emit_catalog_changed(&app.handle(), "space-target", 9_007_199_254_740_995u64);

        let main_msgs = main_received.lock().unwrap();
        let qr_msgs = qr_received.lock().unwrap();
        assert_eq!(main_msgs.len(), 1);
        assert_eq!(
            serde_json::from_str::<serde_json::Value>(&main_msgs[0]).unwrap(),
            serde_json::json!({
                "spaceId": "space-target",
                "revision": "9007199254740995"
            })
        );
        assert!(qr_msgs.is_empty());
    }

    #[test]
    fn manual_approval_defaults_persists_isolates_boards_and_rejects_non_organizer() {
        let (dir, store, organizer, board_a, invite_a) = setup_space(SpaceMode::Board);
        let access = SharedSpaceAccessController::new(&store);
        let created_b = access
            .create_space(
                "Board B",
                SpaceMode::Board,
                &organizer,
                "Organizer PC",
                Some("Windows"),
                Some(86_400),
                None,
                1_100,
            )
            .expect("create board b");
        let board_b = created_b.document.space.space_id.clone();

        let mut active_invites = HashMap::new();
        active_invites.insert(board_a.clone(), invite_a.clone());
        active_invites.insert(board_b.clone(), created_b.invite_link.clone());

        let doc_a_before = store.load_space_document(&board_a).unwrap().unwrap();
        let make_summary = |doc: &SharedSpaceDocument| {
            let is_org = host::is_local_organizer(doc, &organizer);
            build_summary(doc, &active_invites, is_org, "missing".into())
        };
        let summary_a_initial = make_summary(&doc_a_before);
        assert!(!summary_a_initial.manual_approval);
        let summary_json = serde_json::to_value(&summary_a_initial).unwrap();
        assert_eq!(summary_json["manualApproval"], serde_json::json!(false));

        let other_device = SpaceDeviceIdentity::generate().unwrap();
        assert!(set_manual_approval_with_invites(
            &store,
            &other_device,
            &board_a,
            true,
            1_200,
            make_summary,
        )
        .is_err());
        let reopened_after_denied = SharedSpaceStore::open(dir.path()).unwrap();
        assert!(
            !reopened_after_denied
                .load_space_document(&board_a)
                .unwrap()
                .unwrap()
                .space
                .manual_approval
        );

        let enabled_summary = set_manual_approval_with_invites(
            &reopened_after_denied,
            &organizer,
            &board_a,
            true,
            1_300,
            make_summary,
        )
        .expect("organizer enables manual approval");
        assert!(enabled_summary.manual_approval);
        assert_eq!(
            enabled_summary.active_invite_url.as_deref(),
            Some(invite_a.shareable_url().as_str())
        );
        assert_eq!(
            enabled_summary.active_invite_id.as_deref(),
            Some(invite_a.invite_id.as_str())
        );

        let reopened_enabled = SharedSpaceStore::open(dir.path()).unwrap();
        let doc_a_enabled = reopened_enabled.load_space_document(&board_a).unwrap().unwrap();
        let doc_b_enabled = reopened_enabled.load_space_document(&board_b).unwrap().unwrap();
        assert!(doc_a_enabled.space.manual_approval);
        assert!(!doc_b_enabled.space.manual_approval);
        assert_eq!(doc_a_enabled.space.expires_at_ms, doc_a_before.space.expires_at_ms);
        assert_eq!(doc_a_enabled.members, doc_a_before.members);
        assert_eq!(doc_a_enabled.invites, doc_a_before.invites);
        assert_eq!(
            doc_a_enabled.space.access_generation,
            doc_a_before.space.access_generation
        );
        assert_eq!(
            doc_a_enabled.space.catalog_revision,
            doc_a_before.space.catalog_revision
        );

        // Non-organizer cannot turn manual approval back off either.
        assert!(set_manual_approval_with_invites(
            &reopened_enabled,
            &other_device,
            &board_a,
            false,
            1_400,
            make_summary,
        )
        .is_err());
        assert!(
            SharedSpaceStore::open(dir.path())
                .unwrap()
                .load_space_document(&board_a)
                .unwrap()
                .unwrap()
                .space
                .manual_approval
        );

        let disabled_summary = set_manual_approval_with_invites(
            &reopened_enabled,
            &organizer,
            &board_a,
            false,
            1_500,
            make_summary,
        )
        .expect("organizer disables manual approval");
        assert!(!disabled_summary.manual_approval);

        let reopened_disabled = SharedSpaceStore::open(dir.path()).unwrap();
        let doc_a_disabled = reopened_disabled.load_space_document(&board_a).unwrap().unwrap();
        assert!(!doc_a_disabled.space.manual_approval);
        assert_eq!(doc_a_disabled.space.expires_at_ms, doc_a_before.space.expires_at_ms);
        assert_eq!(doc_a_disabled.members, doc_a_before.members);
        assert_eq!(doc_a_disabled.invites, doc_a_before.invites);
        assert_eq!(
            doc_a_disabled.space.access_generation,
            doc_a_before.space.access_generation
        );
        assert_eq!(
            doc_a_disabled.space.catalog_revision,
            doc_a_before.space.catalog_revision
        );
    }

    #[tokio::test]
    async fn lifecycle_command_inner_manages_invites_unmanaged_and_concurrency_guard() {
        let (dir, store, organizer, space_id, invite) = setup_space(SpaceMode::Board);
        let key_store = downdone_core::spaces::InMemorySpaceKeyStore::new(None);
        let active_invites = Mutex::new(HashMap::from([(space_id.clone(), invite.clone())]));
        let transitions = Mutex::new(HashSet::from([space_id.clone()]));
        let client = host::host_http_client().unwrap();
        let mut revisions = Vec::new();

        // Active transition lock blocks overlapping lifecycle action.
        let busy = lifecycle_action_inner(
            &client,
            &store,
            &organizer,
            &key_store,
            &active_invites,
            &transitions,
            &space_id,
            DEFAULT_ORIGIN_URL,
            host::SpaceControlAction::Pause,
            &[],
            None,
            2_000,
            |_, rev| revisions.push(rev),
        )
        .await
        .unwrap_err();
        assert_eq!(busy.code, "TRANSITION_IN_PROGRESS");

        // Release lock: local pause drops active invite and bumps revision.
        transitions.lock().unwrap().clear();
        let paused = lifecycle_action_inner(
            &client,
            &store,
            &organizer,
            &key_store,
            &active_invites,
            &transitions,
            &space_id,
            DEFAULT_ORIGIN_URL,
            host::SpaceControlAction::Pause,
            &[],
            None,
            2_100,
            |_, rev| revisions.push(rev),
        )
        .await
        .unwrap();
        assert_eq!(paused.state, SpaceState::Paused);
        assert!(active_invites.lock().unwrap().get(&space_id).is_none());
        assert_eq!(revisions.len(), 1);

        // Local reopen generates a brand-new active invite.
        let reopened = lifecycle_action_inner(
            &client,
            &store,
            &organizer,
            &key_store,
            &active_invites,
            &transitions,
            &space_id,
            DEFAULT_ORIGIN_URL,
            host::SpaceControlAction::Reopen,
            &[],
            None,
            2_200,
            |_, rev| revisions.push(rev),
        )
        .await
        .unwrap();
        assert_eq!(reopened.state, SpaceState::Active);
        let new_invite = active_invites.lock().unwrap().get(&space_id).cloned().unwrap();
        assert_ne!(new_invite.invite_id, invite.invite_id);

        // Persisted PendingOrUncertain survives store reopen and blocks Delete.
        store
            .set_remote_registration(
                &space_id,
                downdone_core::spaces::SpaceRemoteRegistration {
                    origin: DEFAULT_ORIGIN_URL.into(),
                    organizer_device_id: organizer.device_id.clone(),
                    state: downdone_core::spaces::SpaceRemoteRegistrationState::PendingOrUncertain,
                },
            )
            .unwrap();
        let reopened_uncertain = SharedSpaceStore::open(dir.path()).unwrap();
        let doc_uncertain = reopened_uncertain.load_space_document(&space_id).unwrap().unwrap();
        assert_eq!(
            host_control_status_str(
                &reopened_uncertain,
                &doc_uncertain,
                &organizer,
                &key_store,
                DEFAULT_ORIGIN_URL,
            ),
            "registration_uncertain"
        );
        let blocked_uncertain = lifecycle_action_inner(
            &client,
            &reopened_uncertain,
            &organizer,
            &key_store,
            &active_invites,
            &transitions,
            &space_id,
            DEFAULT_ORIGIN_URL,
            host::SpaceControlAction::Delete,
            &[],
            None,
            2_250,
            |_, _| {},
        )
        .await
        .unwrap_err();
        assert_eq!(blocked_uncertain.code, "REGISTRATION_UNCERTAIN");

        // Persisted Registered without key survives store reopen as "unmanaged_remote" and blocks delete.
        reopened_uncertain
            .set_remote_registration(
                &space_id,
                downdone_core::spaces::SpaceRemoteRegistration {
                    origin: DEFAULT_ORIGIN_URL.into(),
                    organizer_device_id: organizer.device_id.clone(),
                    state: downdone_core::spaces::SpaceRemoteRegistrationState::Registered,
                },
            )
            .unwrap();
        let reopened_unmanaged = SharedSpaceStore::open(dir.path()).unwrap();
        let doc = reopened_unmanaged.load_space_document(&space_id).unwrap().unwrap();
        assert_eq!(
            host_control_status_str(
                &reopened_unmanaged,
                &doc,
                &organizer,
                &key_store,
                DEFAULT_ORIGIN_URL,
            ),
            "unmanaged_remote"
        );
        let blocked_del = lifecycle_action_inner(
            &client,
            &reopened_unmanaged,
            &organizer,
            &key_store,
            &active_invites,
            &transitions,
            &space_id,
            DEFAULT_ORIGIN_URL,
            host::SpaceControlAction::Delete,
            &[],
            None,
            2_300,
            |_, _| {},
        )
        .await
        .unwrap_err();
        assert_eq!(blocked_del.code, "HOST_CREDENTIAL_MISSING");
        assert!(reopened_unmanaged.load_space_document(&space_id).unwrap().is_some());
    }

    #[tokio::test]
    async fn save_command_inner_reconciles_dto_state_after_store_reopen() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        use tokio::net::TcpListener;

        let token = base64::Engine::encode(
            &base64::engine::general_purpose::URL_SAFE_NO_PAD,
            [0x44u8; 32],
        );
        let server_state = Arc::new(Mutex::new("paused".to_string()));
        let server_state_srv = Arc::clone(&server_state);
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let origin = format!("http://127.0.0.1:{}", listener.local_addr().unwrap().port());
        let srv = tokio::spawn(async move {
            loop {
                let Ok((mut socket, _)) = listener.accept().await else {
                    break;
                };
                let server_state_srv = Arc::clone(&server_state_srv);
                tokio::spawn(async move {
                    let mut buf = [0u8; 4096];
                    let _ = socket.read(&mut buf).await;
                    let st = server_state_srv.lock().unwrap().clone();
                    let body = serde_json::json!({ "state": st, "expiresAtMs": null }).to_string();
                    let resp = format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                        body.len()
                    );
                    let _ = socket.write_all(resp.as_bytes()).await;
                });
            }
        });

        let (dir, store, organizer, space_id, invite) = setup_space(SpaceMode::Board);
        let key_store = downdone_core::spaces::InMemorySpaceKeyStore::new(None);
        key_store
            .save_host_credential(&downdone_core::spaces::SpaceHostCredential {
                origin: origin.clone(),
                space_id: space_id.clone(),
                organizer_device_id: organizer.device_id.clone(),
                token,
            })
            .unwrap();
        let active_invites = Mutex::new(HashMap::from([(space_id.clone(), invite)]));
        let transitions = Mutex::new(HashSet::new());
        let client = host::host_http_client().unwrap();

        // Local is Active, server confirms Paused -> summary DTO after reopen must be "paused" + "folder".
        let res = lifecycle_action_inner(
            &client,
            &store,
            &organizer,
            &key_store,
            &active_invites,
            &transitions,
            &space_id,
            &origin,
            host::SpaceControlAction::Save,
            &[],
            None,
            2_000,
            |_, _| {},
        )
        .await
        .unwrap();
        assert_eq!(res.state, SpaceState::Paused);
        let reopened = SharedSpaceStore::open(dir.path()).unwrap();
        let doc = reopened.load_space_document(&space_id).unwrap().unwrap();
        let summary = build_summary(
            &doc,
            &active_invites.lock().unwrap(),
            host::is_local_organizer(&doc, &organizer),
            host_control_status_str(&reopened, &doc, &organizer, &key_store, &origin),
        );
        assert_eq!(summary.state, "paused");
        assert_eq!(summary.mode, "folder");
        assert_eq!(summary.expires_at_ms, None);
        assert_eq!(summary.active_invite_url, None);

        // Case B: Paused temporary Board where server confirms Active on Save -> summary DTO is "active" + "folder".
        let (dir_b, store_b, organizer_b, space_id_b, invite_b) = setup_space(SpaceMode::Board);
        SharedSpaceAccessController::new(&store_b)
            .pause_space(&space_id_b, &organizer_b.device_id, 2_050)
            .unwrap();
        let token_b = base64::Engine::encode(
            &base64::engine::general_purpose::URL_SAFE_NO_PAD,
            [0x45u8; 32],
        );
        key_store
            .save_host_credential(&downdone_core::spaces::SpaceHostCredential {
                origin: origin.clone(),
                space_id: space_id_b.clone(),
                organizer_device_id: organizer_b.device_id.clone(),
                token: token_b,
            })
            .unwrap();
        let active_invites_b = Mutex::new(HashMap::from([(space_id_b.clone(), invite_b)]));
        *server_state.lock().unwrap() = "active".into();
        let res2 = lifecycle_action_inner(
            &client,
            &store_b,
            &organizer_b,
            &key_store,
            &active_invites_b,
            &transitions,
            &space_id_b,
            &origin,
            host::SpaceControlAction::Save,
            &[],
            None,
            2_100,
            |_, _| {},
        )
        .await
        .unwrap();
        assert_eq!(res2.state, SpaceState::Active);
        let reopened2 = SharedSpaceStore::open(dir_b.path()).unwrap();
        let doc2 = reopened2.load_space_document(&space_id_b).unwrap().unwrap();
        let summary2 = build_summary(
            &doc2,
            &active_invites_b.lock().unwrap(),
            host::is_local_organizer(&doc2, &organizer_b),
            host_control_status_str(&reopened2, &doc2, &organizer_b, &key_store, &origin),
        );
        assert_eq!(summary2.state, "active");
        assert_eq!(summary2.mode, "folder");
        assert_eq!(summary2.expires_at_ms, None);
        assert_eq!(summary2.active_invite_url, None);
        srv.abort();
    }

    #[test]
    fn host_zone_command_applies_valid_ops_and_rejects_boundary_violations() {
        use downdone_core::spaces::sync::{SpaceZoneCommand, SpaceZoneCommandKind};
        let (_dir, store, organizer, space_id, invite) = setup_space(SpaceMode::Board);
        let member = SpaceDeviceIdentity::generate().unwrap();
        let other_key = SpaceDeviceIdentity::generate().unwrap().public_key_b64();
        admit_guest(
            &store,
            &organizer,
            &space_id,
            &invite,
            &member,
            SpaceRole::Member,
            true,
            1_100,
        );
        let doc = store.load_space_document(&space_id).unwrap().unwrap();
        let op = SharedSpaceSyncEngine::sign_zone_command(
            &member,
            &SpaceZoneCommand {
                op_id: "op-tauri-zone-1".into(),
                space_id: space_id.clone(),
                access_generation: doc.space.access_generation,
                created_at_ms: 1_200,
                kind: SpaceZoneCommandKind::CreateZone {
                    zone_id: "zone-tauri".into(),
                    title: "Tauri Zone".into(),
                    board_position: default_board_position(0),
                },
            },
        )
        .unwrap();
        let op_json = serde_json::to_string(&op).unwrap();
        let member_key = member.public_key_b64();

        // Organizer impersonation, wrong key, oversized frame, invalid op_id -> Err.
        assert!(host::guest_zone(&store, &organizer, &space_id, &organizer.device_id, &organizer.public_key_b64(), &op_json, 1_200).is_err());
        assert!(host::guest_zone(&store, &organizer, &space_id, &member.device_id, &other_key, &op_json, 1_200).is_err());
        assert!(host::guest_zone(&store, &organizer, &space_id, &member.device_id, &member_key, &"x".repeat(4097), 1_200).is_err());
        let bad_id = SpaceOperation { op_id: "bad|id".into(), ..op.clone() };
        assert!(host::guest_zone(&store, &organizer, &space_id, &member.device_id, &member_key, &serde_json::to_string(&bad_id).unwrap(), 1_200).is_err());

        // Non-zone actions -> denied without revision.
        for action in [SpaceOperationAction::DeleteItem, SpaceOperationAction::MoveItem] {
            let non_zone = member
                .sign_operation(SpaceOperation { action, ..op.clone() })
                .unwrap();
            let raw = host::guest_zone(
                &store,
                &organizer,
                &space_id,
                &member.device_id,
                &member_key,
                &serde_json::to_string(&non_zone).unwrap(),
                1_200,
            )
            .unwrap();
            let parsed: serde_json::Value = serde_json::from_str(&raw).unwrap();
            assert_eq!(parsed, serde_json::json!({"type":"SPACE_ZONE_RESULT","id":"op-tauri-zone-1","status":"denied"}));
        }

        // Valid zone creation -> applied with decimal revision.
        let reply = host::guest_zone(&store, &organizer, &space_id, &member.device_id, &member_key, &op_json, 1_200).unwrap();
        let parsed: serde_json::Value = serde_json::from_str(&reply).unwrap();
        let expected_rev = (doc.space.catalog_revision + 1).to_string();
        assert_eq!(parsed["type"], "SPACE_ZONE_RESULT");
        assert_eq!(parsed["id"], "op-tauri-zone-1");
        assert_eq!(parsed["status"], "applied");
        assert_eq!(parsed["revision"], expected_rev);

        // Revoked peer -> Err.
        SharedSpaceAccessController::new(&store)
            .deny_or_revoke_member(&space_id, &organizer.device_id, &member.device_id, 1_250)
            .unwrap();
        assert!(host::guest_zone(&store, &organizer, &space_id, &member.device_id, &member_key, &op_json, 1_260).is_err());
    }

    #[test]
    fn host_catalog_and_change_track_and_clear_peer_cursors() {
        let (_dir, store, organizer, space_id, invite) = setup_space(SpaceMode::Board);
        let member = SpaceDeviceIdentity::generate().unwrap();
        let member_key = member.public_key_b64();
        let access = SharedSpaceAccessController::new(&store);
        access
            .submit_join_request(
                &space_id, &invite.invite_id, Some(&invite.invite_secret_hash_hex()),
                &member.device_id, &member_key, "Member", None, true, 1_000,
            )
            .unwrap();
        access
            .admit_pending_member(&space_id, &organizer.device_id, &member.device_id, SpaceRole::Member, 1_050)
            .unwrap();

        let mut doc = store.load_space_document(&space_id).unwrap().unwrap().migrated_to_canvas().unwrap();
        let gen = doc.space.access_generation;
        doc.canvas.as_mut().unwrap().zones.push(downdone_core::spaces::SpaceCanvasZone {
            zone_id: "z-cursor".into(),
            title: "Cursor Zone".into(),
            author_device_id: member.device_id.clone(),
            revision: 1,
            board_position: downdone_core::spaces::SpaceBoardPosition {
                x: 0.0, y: 0.0, width: 300.0, height: 200.0, z_index: 1,
            },
        });
        store.save_space_document(&doc).unwrap();
        let base_rev = doc.space.catalog_revision;

        let cursors = Mutex::new(HashMap::new());
        let page = host_catalog_with_cursor_inner(
            &store, &organizer, &cursors, &space_id, &member.device_id, &member_key,
            None, Some(2), None, 0, 65_536, 1_100,
        )
        .unwrap();
        let parsed_page: serde_json::Value = serde_json::from_str(&page).unwrap();
        assert_eq!(parsed_page["revision"], base_rev.to_string());
        assert_eq!(cursors.lock().unwrap().len(), 1);

        // Apply move_zone -> spaces_host_change returns zone_delta v1 and advances cursor.
        let mv = downdone_core::spaces::sync::SharedSpaceSyncEngine::sign_zone_command(
            &member,
            &downdone_core::spaces::sync::SpaceZoneCommand {
                op_id: "op-cursor-mv-1".into(),
                space_id: space_id.clone(),
                access_generation: gen,
                created_at_ms: 1_200,
                kind: downdone_core::spaces::sync::SpaceZoneCommandKind::MoveZone {
                    zone_id: "z-cursor".into(),
                    base_zone_revision: 1,
                    world_origin: downdone_core::spaces::CanvasPoint { x: 15.5, y: -25.25 },
                },
            },
        )
        .unwrap();
        let mv_reply = host::guest_zone(
            &store, &organizer, &space_id, &member.device_id, &member_key,
            &serde_json::to_string(&mv).unwrap(), 1_200,
        )
        .unwrap();
        let mv_json: serde_json::Value = serde_json::from_str(&mv_reply).unwrap();
        assert_eq!(mv_json["status"], "applied");

        let ch = host_change_with_cursor_inner(
            &store, &organizer, &cursors, &space_id, &member.device_id, &member_key,
            &base_rev.to_string(), &gen.to_string(), 65_536, 1_210,
        )
        .unwrap();
        let ch_json: serde_json::Value = serde_json::from_str(&ch).unwrap();
        assert_eq!(ch_json["zone_delta"]["kind"], "move_zone");
        assert_eq!(ch_json["zone_delta"]["board_x"], 15.5);
        assert_eq!(ch_json["zone_delta"]["board_y"], -25.25);

        // Disconnect clears peer cursor.
        clear_peer_cursors(&cursors, &space_id, &member.device_id);
        assert!(cursors.lock().unwrap().is_empty());
    }

    #[test]
    fn drag_version_flag_and_drag_target_enforce_membership_without_mutating_store() {
        let (_dir, store, organizer, space_id, invite) = setup_space(SpaceMode::Board);
        let member = SpaceDeviceIdentity::generate().unwrap();
        let viewer = SpaceDeviceIdentity::generate().unwrap();
        admit_guest(&store, &organizer, &space_id, &invite, &member, SpaceRole::Member, true, 1_050);
        admit_guest(&store, &organizer, &space_id, &invite, &viewer, SpaceRole::Viewer, true, 1_060);

        create_note_inner(
            &store, &organizer, &space_id, "LooseNote", "body", None, Some(100.0), Some(50.0), 1_070, |_, _| {},
        )
        .unwrap();
        let doc_before = store.load_space_document(&space_id).unwrap().unwrap();
        let loose = doc_before.items.iter().find(|i| !i.deleted && i.zone_id.is_none()).unwrap();
        let m_key = member.public_key_b64();
        let v_key = viewer.public_key_b64();

        // v2 includes drag_version: 1, v1 omits it.
        let v2_page: serde_json::Value = serde_json::from_str(
            &host::catalog_page_for_request(
                &store,
                &organizer,
                &space_id,
                &member.device_id,
                &m_key,
                host::CatalogRequest {
                    catalog_version: Some(2),
                    access_generation: None,
                    revision: None,
                    offset: 0,
                },
                65_536,
                1_100,
            )
            .unwrap(),
        )
        .unwrap();
        assert_eq!(v2_page["cursor_version"], 1);
        assert_eq!(v2_page["drag_version"], 1);
        assert_eq!(v2_page["zone_drag_version"], 1);

        let v1_page: serde_json::Value = serde_json::from_str(
            &host::catalog_page_for_request(
                &store,
                &organizer,
                &space_id,
                &member.device_id,
                &m_key,
                host::CatalogRequest {
                    catalog_version: Some(1),
                    access_generation: None,
                    revision: None,
                    offset: 0,
                },
                65_536,
                1_100,
            )
            .unwrap(),
        )
        .unwrap();
        assert!(v1_page.get("drag_version").is_none());
        assert!(v1_page.get("zone_drag_version").is_none());

        // Member allowed, viewer denied, stale revision denied.
        let rev_str = loose.revision.to_string();
        let ok = host::drag_target(
            &store, &organizer, &space_id, &member.device_id, &m_key, &loose.item_id, &rev_str, 1_100,
        )
        .unwrap();
        assert_eq!(ok["allowed"], true);
        assert_eq!(ok["generation"], doc_before.space.access_generation.to_string());
        assert_eq!(ok["version"], rev_str);

        let denied_viewer = host::drag_target(
            &store, &organizer, &space_id, &viewer.device_id, &v_key, &loose.item_id, &rev_str, 1_100,
        )
        .unwrap();
        assert_eq!(denied_viewer["allowed"], false);

        let denied_stale = host::drag_target(
            &store, &organizer, &space_id, &member.device_id, &m_key, &loose.item_id, "999", 1_100,
        )
        .unwrap();
        assert_eq!(denied_stale["allowed"], false);

        // Zero document or op_log mutation.
        let doc_after = store.load_space_document(&space_id).unwrap().unwrap();
        assert_eq!(doc_after.space.catalog_revision, doc_before.space.catalog_revision);
        assert_eq!(doc_after.op_log.len(), doc_before.op_log.len());

        // Signed guest move commits exactly once.
        let mut moved = loose.board_position.clone().unwrap();
        moved.x = 320.5;
        moved.y = -12.25;
        let op = member
            .sign_operation(SpaceOperation {
                op_id: "op-drag-commit-cmd".into(),
                space_id: space_id.clone(),
                sequence: None,
                author_device_id: member.device_id.clone(),
                base_item_revision: loose.revision,
                action: SpaceOperationAction::MoveItem,
                target_item_id: Some(loose.item_id.clone()),
                access_generation: doc_before.space.access_generation,
                created_at_ms: 1_200,
                payload_json: serde_json::to_string(&SharedSpaceMoveItemPayload {
                    parent_folder_id: None,
                    board_position: Some(moved),
                })
                .unwrap(),
                signature_b64: String::new(),
            })
            .unwrap();
        let raw_op = serde_json::to_string(&op).unwrap();
        let reply1: serde_json::Value = serde_json::from_str(
            &host::guest_move(&store, &organizer, &space_id, &member.device_id, &m_key, &raw_op, 1_200).unwrap(),
        )
        .unwrap();
        assert_eq!(reply1["status"], "applied");
        let reply2: serde_json::Value = serde_json::from_str(
            &host::guest_move(&store, &organizer, &space_id, &member.device_id, &m_key, &raw_op, 1_201).unwrap(),
        )
        .unwrap();
        assert_eq!(reply2["status"], "duplicate");

        let doc_final = store.load_space_document(&space_id).unwrap().unwrap();
        assert_eq!(doc_final.op_log.len(), doc_before.op_log.len() + 1);
    }

    #[test]
    fn zone_drag_target_and_operation_targets_enforce_auth_and_revisions_without_mutating_store() {
        use downdone_core::spaces::sync::{SpaceZoneCommand, SpaceZoneCommandKind};
        let (_dir, store, organizer, space_id, invite) = setup_space(SpaceMode::Board);
        let member = SpaceDeviceIdentity::generate().unwrap();
        let viewer = SpaceDeviceIdentity::generate().unwrap();
        admit_guest(&store, &organizer, &space_id, &invite, &member, SpaceRole::Member, true, 1_050);
        admit_guest(&store, &organizer, &space_id, &invite, &viewer, SpaceRole::Viewer, true, 1_060);
        let m_key = member.public_key_b64();
        let v_key = viewer.public_key_b64();

        let mut doc = store.load_space_document(&space_id).unwrap().unwrap().migrated_to_canvas().unwrap();
        let gen = doc.space.access_generation;
        let hi_z_rev: u64 = 9_007_199_254_740_993;
        let hi_i_rev: u64 = 9_007_199_254_740_995;
        doc.canvas.as_mut().unwrap().zones.push(downdone_core::spaces::SpaceCanvasZone {
            zone_id: "same-id".into(),
            title: "SameIdZone".into(),
            author_device_id: member.device_id.clone(),
            revision: hi_z_rev,
            board_position: SpaceBoardPosition { x: 10.0, y: 20.0, width: 320.0, height: 240.0, z_index: 1 },
        });
        doc.items.push(SpaceItem {
            item_id: "child-1".into(),
            space_id: space_id.clone(),
            kind: SpaceItemKind::Note,
            author_device_id: organizer.device_id.clone(),
            parent_folder_id: None,
            zone_id: Some("same-id".into()),
            title: "Child".into(),
            note_text: Some("body".into()),
            link_url: None,
            file: None,
            board_position: Some(SpaceBoardPosition { x: 15.0, y: 25.0, width: 120.0, height: 90.0, z_index: 2 }),
            revision: hi_i_rev,
            created_at_ms: 1_070,
            updated_at_ms: 1_070,
            deleted: false,
        });
        doc.items.push(SpaceItem {
            item_id: "same-id".into(),
            space_id: space_id.clone(),
            kind: SpaceItemKind::Note,
            author_device_id: organizer.device_id.clone(),
            parent_folder_id: None,
            zone_id: None,
            title: "LooseSame".into(),
            note_text: None,
            link_url: None,
            file: None,
            board_position: Some(SpaceBoardPosition { x: 0.0, y: 0.0, width: 120.0, height: 90.0, z_index: 1 }),
            revision: 3,
            created_at_ms: 1_070,
            updated_at_ms: 1_070,
            deleted: false,
        });
        store.save_space_document(&doc).unwrap();
        let before = store.load_space_document(&space_id).unwrap().unwrap();

        let z_ok = host::resolve_drag_target(
            &store, &organizer, &space_id, &member.device_id, &m_key,
            host::DragTargetQuery { target_kind: "zone", target_id: "same-id", revision: &hi_z_rev.to_string(), zone_id: None, zone_revision: None },
            1_100,
        ).unwrap();
        assert_eq!(z_ok["allowed"], true);
        assert_eq!(z_ok["version"], hi_z_rev.to_string());

        let c_ok = host::resolve_drag_target(
            &store, &organizer, &space_id, &member.device_id, &m_key,
            host::DragTargetQuery { target_kind: "card", target_id: "child-1", revision: &hi_i_rev.to_string(), zone_id: Some("same-id"), zone_revision: Some(&hi_z_rev.to_string()) },
            1_100,
        ).unwrap();
        assert_eq!(c_ok["allowed"], true);
        assert_eq!(c_ok["version"], format!("{hi_i_rev}:{hi_z_rev}"));

        let v_denied = host::resolve_drag_target(
            &store, &organizer, &space_id, &viewer.device_id, &v_key,
            host::DragTargetQuery { target_kind: "zone", target_id: "same-id", revision: &hi_z_rev.to_string(), zone_id: None, zone_revision: None },
            1_100,
        ).unwrap();
        assert_eq!(v_denied["allowed"], false);

        let mv_op = SharedSpaceSyncEngine::sign_zone_command(
            &member,
            &SpaceZoneCommand {
                op_id: "op-tauri-zdrag".into(),
                space_id: space_id.clone(),
                access_generation: gen,
                created_at_ms: 1_200,
                kind: SpaceZoneCommandKind::MoveZone {
                    zone_id: "same-id".into(),
                    base_zone_revision: hi_z_rev,
                    world_origin: downdone_core::spaces::CanvasPoint { x: 100.5, y: -50.25 },
                },
            },
        ).unwrap();
        let mv_json = serde_json::to_string(&mv_op).unwrap();
        let op_targets = host::drag_operation_targets(
            &store, &organizer, &space_id, &member.device_id, &m_key, &mv_json, 1_100,
        ).unwrap();
        assert_eq!(op_targets["targets"], serde_json::json!([{ "kind": "zone", "id": "same-id", "parent": "" }]));

        // Zero mutation before final signed commit.
        let mid = store.load_space_document(&space_id).unwrap().unwrap();
        assert_eq!(mid.space.catalog_revision, before.space.catalog_revision);
        assert_eq!(mid.op_log.len(), before.op_log.len());

        let r1: serde_json::Value = serde_json::from_str(
            &host::guest_zone(&store, &organizer, &space_id, &member.device_id, &m_key, &mv_json, 1_200).unwrap(),
        ).unwrap();
        assert_eq!(r1["status"], "applied");
        let after = store.load_space_document(&space_id).unwrap().unwrap();
        assert_eq!(after.op_log.len(), before.op_log.len() + 1);
        assert_eq!(after.canvas_zone("same-id").unwrap().revision, hi_z_rev + 1);
    }

    #[test]
    fn active_host_session_blocks_move_board_item_and_preserves_local_offline_move() {
        let (_dir, store, organizer, space_id, _invite) = setup_space(SpaceMode::Board);
        let active_hosts: Mutex<HashMap<String, String>> = Mutex::new(HashMap::new());
        let mut events = 0usize;
        create_note_inner(
            &store, &organizer, &space_id, "LocalNote", "body", None, Some(10.0), Some(20.0), 1_050,
            |_, _| events += 1,
        ).unwrap();
        let item_id = store.load_space_document(&space_id).unwrap().unwrap().items[0].item_id.clone();

        // Mark host session active -> spaces_move_board_item guard blocks write.
        set_host_session_active_inner(&store, &organizer, &active_hosts, &space_id, "sess-1", true).unwrap();
        let before = store.load_space_document(&space_id).unwrap().unwrap();
        let err = move_board_item_guarded_inner(
            &store, &organizer, &active_hosts, &space_id, &item_id,
            100.0, 200.0, None, None, None, 1_100, |_, _| events += 1,
        ).unwrap_err();
        assert!(err.message.contains("host session is active"));
        assert_eq!(store.load_space_document(&space_id).unwrap().unwrap(), before);
        assert_eq!(events, 1);

        // Stale session id cannot clear active session marker.
        set_host_session_active_inner(&store, &organizer, &active_hosts, &space_id, "stale-sess", false).unwrap();
        assert!(move_board_item_guarded_inner(
            &store, &organizer, &active_hosts, &space_id, &item_id,
            100.0, 200.0, None, None, None, 1_110, |_, _| events += 1,
        ).is_err());

        // Matching session id clears marker -> local board move succeeds as before.
        set_host_session_active_inner(&store, &organizer, &active_hosts, &space_id, "sess-1", false).unwrap();
        move_board_item_guarded_inner(
            &store, &organizer, &active_hosts, &space_id, &item_id,
            125.5, 225.25, None, None, None, 1_120, |id, _| {
                assert_eq!(id, space_id);
                assert!(active_hosts.try_lock().is_ok(), "notify outside registration lock");
                events += 1;
            },
        ).unwrap();
        let after = store.load_space_document(&space_id).unwrap().unwrap();
        assert_eq!(after.items[0].board_position.as_ref().unwrap().x, 125.5);
        assert_eq!(after.items[0].board_position.as_ref().unwrap().y, 225.25);
        assert_eq!(events, 2);
    }

    #[test]
    fn organizer_drag_target_and_commit_commands_enforce_auth_and_preserve_store_until_commit() {
        let (_dir, store, organizer, space_id, invite) = setup_space(SpaceMode::Board);
        let member = SpaceDeviceIdentity::generate().unwrap();
        admit_guest(&store, &organizer, &space_id, &invite, &member, SpaceRole::Member, false, 1_050);
        let mut doc = store.load_space_document(&space_id).unwrap().unwrap().migrated_to_canvas().unwrap();
        let gen = doc.space.access_generation;
        doc.canvas.as_mut().unwrap().zones.push(downdone_core::spaces::SpaceCanvasZone {
            zone_id: "org-z".into(),
            title: "OrgZone".into(),
            author_device_id: organizer.device_id.clone(),
            revision: 2,
            board_position: SpaceBoardPosition { x: 20.0, y: 30.0, width: 300.0, height: 200.0, z_index: 1 },
        });
        store.save_space_document(&doc).unwrap();
        let before = store.load_space_document(&space_id).unwrap().unwrap();

        let target = host::resolve_organizer_drag_target(
            &store, &organizer, &space_id,
            host::DragTargetQuery { target_kind: "zone", target_id: "org-z", revision: "2", zone_id: None, zone_revision: None },
            1_100,
        ).unwrap();
        assert_eq!(target["allowed"], true);
        assert_eq!(store.load_space_document(&space_id).unwrap().unwrap(), before);

        let denied = host::resolve_organizer_drag_target(
            &store, &member, &space_id,
            host::DragTargetQuery { target_kind: "zone", target_id: "org-z", revision: "2", zone_id: None, zone_revision: None },
            1_100,
        );
        assert!(denied.is_err());

        let commit: serde_json::Value = serde_json::from_str(&host::organizer_drag_commit(
            &store, &organizer, &space_id,
            host::OrganizerDragCommitRequest {
                target_kind: "zone", target_id: "org-z", expected_version: "2",
                expected_generation: &gen.to_string(), zone_id: None, x: 55.25, y: -12.5,
            },
            1_200,
        ).unwrap()).unwrap();
        assert_eq!(commit["status"], "applied");
        let after = store.load_space_document(&space_id).unwrap().unwrap();
        assert_eq!(after.canvas_zone("org-z").unwrap().board_position.x, 55.25);
        assert_eq!(after.canvas_zone("org-z").unwrap().revision, 3);
    }

    #[test]
    fn host_file_status_session_open_and_stale_ipc_isolation() {
        let (_dir, store, organizer, space_id, _invite) = setup_space(SpaceMode::Folder);
        let sessions = Mutex::new(HashMap::new());
        let batches = Mutex::new(HashMap::new());

        let opened1 = host_file_status_open_inner(
            &store,
            &organizer,
            &sessions,
            &batches,
            &space_id,
            "sess-1",
            1_500,
        )
        .expect("open sess-1");
        assert_eq!(opened1.access_generation, "1");
        assert!(get_matching_file_status_session(&sessions, &space_id, "sess-1").is_ok());

        // Reopen with sess-2 replaces sess-1 and rejects stale sess-1 IPC.
        let _opened2 = host_file_status_open_inner(
            &store,
            &organizer,
            &sessions,
            &batches,
            &space_id,
            "sess-2",
            1_600,
        )
        .expect("open sess-2");
        assert!(get_matching_file_status_session(&sessions, &space_id, "sess-1").is_err());
        assert!(get_matching_file_status_session(&sessions, &space_id, "sess-2").is_ok());
    }

    #[test]
    fn guest_binding_fingerprints_and_verify_owned_files_strip_private_fields() {
        use downdone_core::spaces::models::SpaceLocalFileBinding;
        use downdone_core::spaces::transfer::SharedSpaceBindingHealth;
        use sha2::{Digest, Sha256};

        let (dir, store, guest, space_id, _invite) = setup_space(SpaceMode::Folder);
        let file_path = dir.path().join("owned-secret-name.bin");
        let payload = b"downdone-s42b-owned-verification-payload";
        std::fs::write(&file_path, payload).expect("write owned file");
        let mtime_ms = std::fs::metadata(&file_path)
            .expect("stat")
            .modified()
            .expect("mtime")
            .duration_since(std::time::UNIX_EPOCH)
            .expect("epoch")
            .as_millis() as i64;
        let sha_hex = {
            let mut hasher = Sha256::new();
            hasher.update(payload);
            let digest = hasher.finalize();
            digest.iter().map(|b| format!("{b:02x}")).collect::<String>()
        };
        let private_path_str = file_path.to_string_lossy().into_owned();
        store
            .save_local_bindings(
                &space_id,
                &[SpaceLocalFileBinding {
                    item_id: "item-ok".into(),
                    space_id: space_id.clone(),
                    local_path: private_path_str.clone(),
                    volume_identifier: "secret-vol-id-99".into(),
                    volume_name: "SecretVolumeName".into(),
                    expected_size_bytes: payload.len() as u64,
                    expected_modified_at_ms: mtime_ms,
                    verified_content_version: "v1-owned".into(),
                    verified_sha256_hex: Some(sha_hex),
                    bookmark_b64: Some("c2VjcmV0LWJvb2ttYXJr".into()),
                    readable: true,
                    last_checked_at_ms: 1_700,
                }],
            )
            .expect("save bindings");

        let requested = vec!["item-ok".to_string(), "item-missing".to_string()];
        let fps = host::local_binding_fingerprints(&store, &space_id, Some(&requested));
        assert_eq!(fps.len(), 1);
        let ok_fp = fps.get("item-ok").expect("fingerprint for item-ok");
        assert_eq!(ok_fp.len(), 64);
        assert!(ok_fp.chars().all(|c| c.is_ascii_hexdigit()));
        assert!(!fps.contains_key("item-missing"));
        let fps_json = serde_json::to_string(&fps).expect("serialize fps");
        assert!(!fps_json.contains(&private_path_str));
        assert!(!fps_json.contains("secret-vol-id-99"));
        assert!(!fps_json.contains("SecretVolumeName"));
        assert!(!fps_json.contains("c2VjcmV0LWJvb2ttYXJr"));

        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .expect("tokio rt");
        let reports = rt
            .block_on(host::verify_guest_owned_files_async(
                &store,
                &guest,
                Arc::new(downdone_core::spaces::SystemSpaceLocalFileSource),
                &space_id,
                "1",
                "fchk-cmd-1",
                &[
                    host::GuestOwnedVerifyItemInput {
                        item_id: "item-ok".into(),
                        content_version: "v1-owned".into(),
                        size_bytes: payload.len() as u64,
                        check_sequence: "1".into(),
                        item_revision: Some("1".into()),
                    },
                    host::GuestOwnedVerifyItemInput {
                        item_id: "item-missing".into(),
                        content_version: "v1-miss".into(),
                        size_bytes: 10,
                        check_sequence: "1".into(),
                        item_revision: Some("1".into()),
                    },
                ],
                1_800,
            ))
            .expect("verify owned files");

        assert_eq!(reports.len(), 2);
        let rep_ok = reports.iter().find(|r| r.item_id == "item-ok").expect("item-ok report");
        assert_eq!(rep_ok.health, SharedSpaceBindingHealth::Available);
        assert_eq!(rep_ok.binding_fingerprint.as_deref(), Some(ok_fp.as_str()));
        let rep_miss = reports.iter().find(|r| r.item_id == "item-missing").expect("item-missing report");
        assert_eq!(rep_miss.health, SharedSpaceBindingHealth::FileMoved);
        assert!(rep_miss.binding_fingerprint.is_none());

        let dto_json = serde_json::to_string(&reports).expect("serialize reports");
        for forbidden in [
            "local_path",
            "local_source_path",
            "bookmark",
            "volume_id",
            "file_id",
            "secret-vol-id-99",
            "SecretVolumeName",
            "owned-secret-name.bin",
            "c2VjcmV0LWJvb2ttYXJr",
        ] {
            assert!(!dto_json.contains(forbidden), "DTO leaked {forbidden}");
        }
        assert!(!dto_json.contains(&private_path_str));
    }

    #[test]
    fn guest_commands_enforce_trust_binding_batch_limits_version_and_post_await_fence() {
        use downdone_core::spaces::models::SpaceLocalFileBinding;
        use downdone_core::spaces::transfer::SharedSpaceBindingHealth;
        use downdone_core::spaces::{
            GuestBindFileStatusRequest, GuestConfirmAdmissionRequest, GuestSessionBeginRequest,
            GuestSessionManager, GuestSignJoinRequest, SpaceLocalFileSource, SpaceFileReadStream,
            SpaceFileSourceError, SpaceFileStat,
        };
        use sha2::{Digest, Sha256};

        let (dir, store, org, space_id, invite) = setup_space(SpaceMode::Board);
        let guest = SpaceDeviceIdentity::generate().unwrap();
        let guest_dir = TempDir::new().unwrap();
        let guest_store = SharedSpaceStore::open(guest_dir.path()).unwrap();
        let guest_sessions = Arc::new(GuestSessionManager::new());

        // Write a real file and save a trusted binding in guest_store
        let file_path = dir.path().join("owner-doc.bin");
        let payload = b"s42c-guest-ipc-hardening-payload";
        std::fs::write(&file_path, payload).unwrap();
        let mtime_ms = std::fs::metadata(&file_path)
            .unwrap()
            .modified()
            .unwrap()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_millis() as i64;
        let sha_hex = {
            let mut h = Sha256::new();
            h.update(payload);
            h.finalize().iter().map(|b| format!("{b:02x}")).collect::<String>()
        };
        let binding = SpaceLocalFileBinding {
            item_id: "g-item-1".into(),
            space_id: space_id.clone(),
            local_path: file_path.to_string_lossy().into_owned(),
            volume_identifier: "vol-guest".into(),
            volume_name: "GuestVol".into(),
            expected_size_bytes: payload.len() as u64,
            expected_modified_at_ms: mtime_ms,
            verified_content_version: "v1-trusted".into(),
            verified_sha256_hex: Some(sha_hex.clone()),
            bookmark_b64: None,
            readable: true,
            last_checked_at_ms: 1_500,
        };
        guest_store.save_local_bindings(&space_id, &[binding.clone()]).unwrap();

        // No trust record yet -> fingerprint IPC must fail closed even though bindings exist.
        assert!(guest_binding_fingerprints_inner(
            &guest_store, &guest, &guest_sessions, "gs-missing", &space_id, None
        ).is_err());

        // Enroll + confirm admission
        let begin = guest_sessions.begin_session(
            &guest_store,
            &guest,
            GuestSessionBeginRequest {
                space_id: space_id.clone(),
                origin: "https://dd.denbych.com".into(),
                mode: "enroll".into(),
                invite_id: Some(invite.invite_id.clone()),
                expected_organizer_device_id: None,
                expected_organizer_public_key_b64: None,
            },
            false,
        ).unwrap();
        let gs_id = begin.guest_session_id.unwrap();
        guest_sessions.sign_join(
            &guest,
            GuestSignJoinRequest {
                guest_session_id: gs_id.clone(),
                space_id: space_id.clone(),
                invite_id: invite.invite_id.clone(),
                nonce: "1".repeat(64),
            },
        ).unwrap();
        guest_sessions.confirm_admission(
            &guest_store,
            &guest,
            GuestConfirmAdmissionRequest {
                guest_session_id: gs_id.clone(),
                space_id: space_id.clone(),
                role: "member".into(),
                organizer_device_id: org.device_id.clone(),
                organizer_public_key_b64: org.public_key_b64(),
            },
            1_600,
        ).unwrap();
        guest_sessions.bind_file_status_session(
            &guest_store,
            &guest,
            GuestBindFileStatusRequest {
                guest_session_id: gs_id.clone(),
                space_id: space_id.clone(),
                access_generation: "1".into(),
                check_session_id: "fchk-ipc-1".into(),
            },
        ).unwrap();

        // Batch > 128 rejected for both fingerprints and verify
        let too_many_ids: Vec<String> = (0..129).map(|i| format!("id-{i}")).collect();
        assert!(guest_binding_fingerprints_inner(
            &guest_store, &guest, &guest_sessions, &gs_id, &space_id, Some(&too_many_ids)
        ).is_err());

        let rt = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
        let too_many_items: Vec<host::GuestOwnedVerifyItemInput> = (0..129)
            .map(|i| host::GuestOwnedVerifyItemInput {
                item_id: format!("id-{i}"),
                content_version: "v1".into(),
                size_bytes: 1,
                check_sequence: "1".into(),
                item_revision: Some("1".into()),
            })
            .collect();
        assert!(rt.block_on(guest_verify_owned_files_inner(
            &guest_store, &guest, &guest_sessions,
            Arc::new(downdone_core::spaces::SystemSpaceLocalFileSource),
            &gs_id, &space_id, "1", "fchk-ipc-1", &too_many_items, 1_700,
        )).is_err());

        // Mismatched content_version MUST return version_changed (never available!)
        let mismatch = rt.block_on(guest_verify_owned_files_inner(
            &guest_store, &guest, &guest_sessions,
            Arc::new(downdone_core::spaces::SystemSpaceLocalFileSource),
            &gs_id, &space_id, "1", "fchk-ipc-1",
            &[host::GuestOwnedVerifyItemInput {
                item_id: "g-item-1".into(),
                content_version: "v2-spoofed".into(),
                size_bytes: payload.len() as u64,
                check_sequence: "1".into(),
                item_revision: Some("1".into()),
            }],
            1_700,
        )).unwrap();
        assert_eq!(mismatch.len(), 1);
        assert_eq!(mismatch[0].health, SharedSpaceBindingHealth::VersionChanged);

        // Matching content_version with real file returns Available
        let ok = rt.block_on(guest_verify_owned_files_inner(
            &guest_store, &guest, &guest_sessions,
            Arc::new(downdone_core::spaces::SystemSpaceLocalFileSource),
            &gs_id, &space_id, "1", "fchk-ipc-1",
            &[host::GuestOwnedVerifyItemInput {
                item_id: "g-item-1".into(),
                content_version: "v1-trusted".into(),
                size_bytes: payload.len() as u64,
                check_sequence: "1".into(),
                item_revision: Some("1".into()),
            }],
            1_700,
        )).unwrap();
        assert_eq!(ok.len(), 1);
        assert_eq!(ok[0].health, SharedSpaceBindingHealth::Available);

        // Closing session mid-verification fails the IPC closed (post-await fence)
        struct EndSessionSource {
            inner: downdone_core::spaces::SystemSpaceLocalFileSource,
            store: SharedSpaceStore,
            sessions: Arc<GuestSessionManager>,
            gs_id: String,
        }
        impl SpaceLocalFileSource for EndSessionSource {
            fn volume_mount_exists(&self, local_path: &str) -> bool {
                self.inner.volume_mount_exists(local_path)
            }
            fn stat(&self, path: &str) -> Result<SpaceFileStat, SpaceFileSourceError> {
                self.sessions.end_session(&self.store, &self.gs_id, Some("CANCELLED"), 1_800);
                self.inner.stat(path)
            }
            fn open_for_reading(&self, path: &str) -> Result<Box<dyn SpaceFileReadStream>, SpaceFileSourceError> {
                self.inner.open_for_reading(path)
            }
        }
        let closed_src = Arc::new(EndSessionSource {
            inner: downdone_core::spaces::SystemSpaceLocalFileSource,
            store: SharedSpaceStore::open(guest_dir.path()).unwrap(),
            sessions: Arc::clone(&guest_sessions),
            gs_id: gs_id.clone(),
        });
        assert!(rt.block_on(guest_verify_owned_files_inner(
            &guest_store, &guest, &guest_sessions, closed_src,
            &gs_id, &space_id, "1", "fchk-ipc-1",
            &[host::GuestOwnedVerifyItemInput {
                item_id: "g-item-1".into(),
                content_version: "v1-trusted".into(),
                size_bytes: payload.len() as u64,
                check_sequence: "2".into(),
                item_revision: Some("1".into()),
            }],
            1_800,
        )).is_err());

        // Corrupt bindings file must return Err instead of empty map
        let bad_dir = TempDir::new().unwrap();
        let bad_store = SharedSpaceStore::open(bad_dir.path()).unwrap();
        std::fs::write(bad_dir.path().join("bindings").join(format!("{space_id}.json")), b"{not-json").unwrap();
        assert!(host::try_local_binding_fingerprints(&bad_store, &space_id, None).is_err());
        let _ = store;
        let _ = invite;
        let _ = sha_hex;
    }
}
