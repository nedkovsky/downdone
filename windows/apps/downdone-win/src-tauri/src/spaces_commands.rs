use crate::dto::{
    CommandError, SharedSpaceDetailDto, SharedSpaceInviteParsedDto, SharedSpaceItemDto,
    SharedSpaceMemberDto, SharedSpaceRelinkDto, SharedSpaceSummaryDto, SharedSpaceThumbnailDto,
};
use crate::state::AppState;
use base64::{engine::general_purpose::STANDARD as B64_STD, Engine as _};
use chrono::Utc;
use downdone_core::spaces::{
    access::SharedSpaceAccessController,
    invite::SharedSpaceInviteLink,
    limits::SPACE_LIMITS,
    models::{
        validate_link_url, validate_note_text, validate_title, MembershipStatus,
        SpaceBoardPosition, SpaceFileAvailability, SpaceItem, SpaceItemKind, SpaceMode,
        SpaceOperation, SpaceOperationAction, SpaceRole, SpaceState, SpaceViewMode,
    },
    store::SharedSpaceDocument,
    sync::{
        default_board_position, sort_and_filter_items, SharedSpaceCreateItemPayload,
        SharedSpaceMoveItemPayload, SharedSpaceSortOrder, SharedSpaceSyncEngine,
        SharedSpaceUpdateNotePayload,
    },
    thumbnails::generate_stripped_thumbnail_from_path,
    transfer::{SharedSpaceBindingHealth, SharedSpaceRelinkResult, SharedSpaceTransferEngine},
};
use std::collections::HashMap;
use std::path::Path;
use std::sync::Arc;
use tauri::State;
use uuid::Uuid;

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

fn build_summary(
    doc: &SharedSpaceDocument,
    active_invites: &HashMap<String, SharedSpaceInviteLink>,
) -> SharedSpaceSummaryDto {
    let active_invite = active_invites.get(&doc.space.space_id);
    SharedSpaceSummaryDto {
        space_id: doc.space.space_id.clone(),
        title: doc.space.title.clone(),
        organizer_device_id: doc.space.organizer_device_id.clone(),
        mode: mode_str(doc.space.mode),
        preferred_view: view_str(doc.space.preferred_view),
        state: state_str(doc.space.state),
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
    }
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
        summary: build_summary(doc, &invites),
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
            build_summary(&doc, &invites)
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

#[tauri::command]
pub fn spaces_publish_paths(
    state: State<'_, Arc<AppState>>,
    space_id: String,
    paths: Vec<String>,
    parent_folder_id: Option<String>,
) -> Result<SharedSpaceDetailDto, CommandError> {
    let now_ms = Utc::now().timestamp_millis();
    let access = SharedSpaceAccessController::new(&state.shared_spaces_store);
    let sync = SharedSpaceSyncEngine::new(&state.shared_spaces_store, &access);
    let transfer = SharedSpaceTransferEngine::new(&state.shared_spaces_store);
    let path_refs: Vec<&Path> = paths.iter().map(|s| Path::new(s.as_str())).collect();
    let (report, ops) = sync
        .prepare_local_publish(
            &space_id,
            &state.shared_spaces_identity,
            &path_refs,
            parent_folder_id.as_deref(),
            now_ms,
        )
        .map_err(|e| err("spaces", e))?;
    for op in &ops {
        sync.apply_signed_operation(&space_id, op, now_ms)
            .map_err(|e| err("spaces", e))?;
    }
    for b in &report.created_bindings {
        let _ = transfer.cache_binding_sha256(&space_id, &b.item_id);
    }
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

#[tauri::command]
pub fn spaces_unpublish_item(
    state: State<'_, Arc<AppState>>,
    space_id: String,
    item_id: String,
) -> Result<SharedSpaceDetailDto, CommandError> {
    let now_ms = Utc::now().timestamp_millis();
    let doc = state
        .shared_spaces_store
        .load_space_document(&space_id)
        .map_err(|e| err("spaces", e))?
        .ok_or_else(|| err("spaces", "Space not found"))?;
    let item = doc
        .items
        .iter()
        .find(|i| i.item_id == item_id)
        .ok_or_else(|| err("spaces", "Item not found"))?;
    let access = SharedSpaceAccessController::new(&state.shared_spaces_store);
    let sync = SharedSpaceSyncEngine::new(&state.shared_spaces_store, &access);
    let op = state
        .shared_spaces_identity
        .sign_operation(SpaceOperation {
            op_id: format!("op-{}", Uuid::new_v4()),
            space_id: space_id.clone(),
            sequence: None,
            author_device_id: state.shared_spaces_identity.device_id.clone(),
            base_item_revision: item.revision,
            action: SpaceOperationAction::UnpublishItem,
            target_item_id: Some(item_id),
            access_generation: doc.space.access_generation,
            created_at_ms: now_ms,
            payload_json: "{}".into(),
            signature_b64: String::new(),
        })
        .map_err(|e| err("spaces", e))?;
    sync.apply_signed_operation(&space_id, &op, now_ms)
        .map_err(|e| err("spaces", e))?;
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

#[tauri::command]
pub fn spaces_parse_invite_link(raw_url: String) -> Result<SharedSpaceInviteParsedDto, CommandError> {
    let parsed = SharedSpaceInviteLink::parse(&raw_url, true).map_err(|e| err("spaces", e))?;
    Ok(SharedSpaceInviteParsedDto {
        space_id: parsed.space_id.clone(),
        invite_id: parsed.invite_id.clone(),
        redacted_url: parsed.redacted_url().to_string(),
    })
}

#[tauri::command]
pub fn spaces_create_note(
    state: State<'_, Arc<AppState>>,
    space_id: String,
    title: String,
    note_text: String,
    parent_folder_id: Option<String>,
    board_x: Option<f64>,
    board_y: Option<f64>,
) -> Result<SharedSpaceDetailDto, CommandError> {
    let now_ms = Utc::now().timestamp_millis();
    let clean_title = validate_title(&title, &SPACE_LIMITS).map_err(|e| err("spaces", e))?;
    validate_note_text(&note_text, &SPACE_LIMITS).map_err(|e| err("spaces", e))?;
    let doc = state
        .shared_spaces_store
        .load_space_document(&space_id)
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
        space_id: space_id.clone(),
        kind: SpaceItemKind::Note,
        author_device_id: state.shared_spaces_identity.device_id.clone(),
        parent_folder_id: parent_folder_id.clone(),
        title: clean_title,
        note_text: Some(note_text),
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
    let access = SharedSpaceAccessController::new(&state.shared_spaces_store);
    let sync = SharedSpaceSyncEngine::new(&state.shared_spaces_store, &access);
    let op = state
        .shared_spaces_identity
        .sign_operation(SpaceOperation {
            op_id: format!("op-{}", Uuid::new_v4()),
            space_id: space_id.clone(),
            sequence: None,
            author_device_id: state.shared_spaces_identity.device_id.clone(),
            base_item_revision: 0,
            action: SpaceOperationAction::CreateItem,
            target_item_id: Some(item.item_id),
            access_generation: doc.space.access_generation,
            created_at_ms: now_ms,
            payload_json,
            signature_b64: String::new(),
        })
        .map_err(|e| err("spaces", e))?;
    sync.apply_signed_operation(&space_id, &op, now_ms)
        .map_err(|e| err("spaces", e))?;
    spaces_get_detail(state, space_id, parent_folder_id, None, None, None)
}

#[tauri::command]
pub fn spaces_update_note(
    state: State<'_, Arc<AppState>>,
    space_id: String,
    item_id: String,
    note_text: String,
) -> Result<SharedSpaceDetailDto, CommandError> {
    let now_ms = Utc::now().timestamp_millis();
    validate_note_text(&note_text, &SPACE_LIMITS).map_err(|e| err("spaces", e))?;
    let doc = state
        .shared_spaces_store
        .load_space_document(&space_id)
        .map_err(|e| err("spaces", e))?
        .ok_or_else(|| err("spaces", "Space not found"))?;
    let item = doc
        .items
        .iter()
        .find(|i| i.item_id == item_id && !i.deleted)
        .ok_or_else(|| err("spaces", "Item not found"))?;
    let payload_json = serde_json::to_string(&SharedSpaceUpdateNotePayload { note_text })
        .map_err(|e| err("spaces", e))?;
    let access = SharedSpaceAccessController::new(&state.shared_spaces_store);
    let sync = SharedSpaceSyncEngine::new(&state.shared_spaces_store, &access);
    let op = state
        .shared_spaces_identity
        .sign_operation(SpaceOperation {
            op_id: format!("op-{}", Uuid::new_v4()),
            space_id: space_id.clone(),
            sequence: None,
            author_device_id: state.shared_spaces_identity.device_id.clone(),
            base_item_revision: item.revision,
            action: SpaceOperationAction::UpdateNote,
            target_item_id: Some(item_id),
            access_generation: doc.space.access_generation,
            created_at_ms: now_ms,
            payload_json,
            signature_b64: String::new(),
        })
        .map_err(|e| err("spaces", e))?;
    sync.apply_signed_operation(&space_id, &op, now_ms)
        .map_err(|e| err("spaces", e))?;
    spaces_get_detail(state, space_id, None, None, None, None)
}

#[tauri::command]
pub fn spaces_create_link(
    state: State<'_, Arc<AppState>>,
    space_id: String,
    title: String,
    url: String,
    parent_folder_id: Option<String>,
    board_x: Option<f64>,
    board_y: Option<f64>,
) -> Result<SharedSpaceDetailDto, CommandError> {
    let now_ms = Utc::now().timestamp_millis();
    let valid_url = validate_link_url(&url, &SPACE_LIMITS).map_err(|e| err("spaces", e))?;
    let effective_title = if title.trim().is_empty() {
        valid_url.host_str().unwrap_or(valid_url.as_str()).to_string()
    } else {
        title
    };
    let clean_title = validate_title(&effective_title, &SPACE_LIMITS).map_err(|e| err("spaces", e))?;
    let doc = state
        .shared_spaces_store
        .load_space_document(&space_id)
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
        space_id: space_id.clone(),
        kind: SpaceItemKind::Link,
        author_device_id: state.shared_spaces_identity.device_id.clone(),
        parent_folder_id: parent_folder_id.clone(),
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
    let access = SharedSpaceAccessController::new(&state.shared_spaces_store);
    let sync = SharedSpaceSyncEngine::new(&state.shared_spaces_store, &access);
    let op = state
        .shared_spaces_identity
        .sign_operation(SpaceOperation {
            op_id: format!("op-{}", Uuid::new_v4()),
            space_id: space_id.clone(),
            sequence: None,
            author_device_id: state.shared_spaces_identity.device_id.clone(),
            base_item_revision: 0,
            action: SpaceOperationAction::CreateItem,
            target_item_id: Some(item.item_id),
            access_generation: doc.space.access_generation,
            created_at_ms: now_ms,
            payload_json,
            signature_b64: String::new(),
        })
        .map_err(|e| err("spaces", e))?;
    sync.apply_signed_operation(&space_id, &op, now_ms)
        .map_err(|e| err("spaces", e))?;
    spaces_get_detail(state, space_id, parent_folder_id, None, None, None)
}

#[tauri::command]
pub fn spaces_move_board_item(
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
    let doc = state
        .shared_spaces_store
        .load_space_document(&space_id)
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
    let access = SharedSpaceAccessController::new(&state.shared_spaces_store);
    let sync = SharedSpaceSyncEngine::new(&state.shared_spaces_store, &access);
    let op = state
        .shared_spaces_identity
        .sign_operation(SpaceOperation {
            op_id: format!("op-{}", Uuid::new_v4()),
            space_id: space_id.clone(),
            sequence: None,
            author_device_id: state.shared_spaces_identity.device_id.clone(),
            base_item_revision: item.revision,
            action: SpaceOperationAction::MoveItem,
            target_item_id: Some(item_id),
            access_generation: doc.space.access_generation,
            created_at_ms: now_ms,
            payload_json,
            signature_b64: String::new(),
        })
        .map_err(|e| err("spaces", e))?;
    sync.apply_signed_operation(&space_id, &op, now_ms)
        .map_err(|e| err("spaces", e))?;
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

#[tauri::command]
pub fn spaces_revoke_member(
    app: tauri::AppHandle,
    state: State<'_, Arc<AppState>>,
    space_id: String,
    target_device_id: String,
) -> Result<SharedSpaceDetailDto, CommandError> {
    let now_ms = Utc::now().timestamp_millis();
    let access = SharedSpaceAccessController::new(&state.shared_spaces_store);
    access
        .deny_or_revoke_member(
            &space_id,
            &state.shared_spaces_identity.device_id,
            &target_device_id,
            now_ms,
        )
        .map_err(|e| err("spaces", e))?;
    use tauri::Emitter;
    app.emit("space-member-revoked", (&space_id, &target_device_id))
        .map_err(|_| err("spaces", "Failed to notify space host"))?;
    spaces_get_detail(state, space_id, None, None, None, None)
}

#[tauri::command]
pub fn spaces_change_member_role(
    state: State<'_, Arc<AppState>>,
    space_id: String,
    target_device_id: String,
    new_role: String,
) -> Result<SharedSpaceDetailDto, CommandError> {
    let now_ms = Utc::now().timestamp_millis();
    let parsed_role = match new_role.as_str() {
        "member" => SpaceRole::Member,
        "viewer" => SpaceRole::Viewer,
        _ => return Err(err("spaces", "Invalid member role")),
    };
    let access = SharedSpaceAccessController::new(&state.shared_spaces_store);
    access
        .change_member_role(
            &space_id,
            &state.shared_spaces_identity.device_id,
            &target_device_id,
            parsed_role,
            now_ms,
        )
        .map_err(|e| err("spaces", e))?;
    spaces_get_detail(state, space_id, None, None, None, None)
}

#[tauri::command]
pub fn spaces_save_space(
    state: State<'_, Arc<AppState>>,
    space_id: String,
    keep_device_ids: Option<Vec<String>>,
) -> Result<SharedSpaceDetailDto, CommandError> {
    let now_ms = Utc::now().timestamp_millis();
    let access = SharedSpaceAccessController::new(&state.shared_spaces_store);
    access
        .save_space(
            &space_id,
            &state.shared_spaces_identity.device_id,
            &keep_device_ids.unwrap_or_default(),
            now_ms,
        )
        .map_err(|e| err("spaces", e))?;
    {
        let mut invites = state
            .shared_spaces_active_invites
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        invites.remove(&space_id);
    }
    spaces_get_detail(state, space_id, None, None, None, None)
}

#[tauri::command]
pub fn spaces_close_space(
    state: State<'_, Arc<AppState>>,
    space_id: String,
    reason: Option<String>,
) -> Result<(), CommandError> {
    let now_ms = Utc::now().timestamp_millis();
    let access = SharedSpaceAccessController::new(&state.shared_spaces_store);
    access
        .close_space_for_all(
            &space_id,
            &state.shared_spaces_identity.device_id,
            reason,
            now_ms,
        )
        .map_err(|e| err("spaces", e))?;
    {
        let mut invites = state
            .shared_spaces_active_invites
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        invites.remove(&space_id);
    }
    Ok(())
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

#[tauri::command]
pub fn spaces_host_proof(
    state: State<'_, Arc<AppState>>,
    space_id: String,
    nonce: String,
    token: Option<String>,
) -> Result<String, CommandError> {
    use sha2::{Digest, Sha256};
    use ring::hmac;
    use base64::engine::general_purpose::URL_SAFE_NO_PAD;
    let descriptor = spaces_host_describe(state.clone(), space_id.clone())?;
    if nonce.len() != 64 || !nonce.bytes().all(|byte| byte.is_ascii_hexdigit()) {
        return Err(err("spaces", "Invalid host challenge"));
    }
    let scope = format!("dd-space-host-token-v1:https://dd.denbych.com:{space_id}:{}", descriptor.organizer_device_id);
    let hash = Sha256::digest(scope);
    let slot = Uuid::from_slice(&hash[..16]).map_err(|_| err("spaces", "Invalid credential slot"))?;
    let credential_error = || err("spaces", "Room credential unavailable");
    let credential = match token {
        Some(token) => {
            if token.len() != 43 || URL_SAFE_NO_PAD.decode(&token).is_err() {
                return Err(credential_error());
            }
            state.secrets.save_token(&token, slot).map_err(|_| credential_error())?;
            token
        }
        None => state.secrets.read_token(slot).map_err(|_| credential_error())?.ok_or_else(credential_error)?,
    };
    let key = hmac::Key::new(hmac::HMAC_SHA256, &Sha256::digest(credential.as_bytes()));
    let challenge = format!("dd-space-host-v1:{space_id}:{nonce}");
    Ok(hmac::sign(&key, challenge.as_bytes()).as_ref().iter().map(|b| format!("{b:02x}")).collect())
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

#[tauri::command]
pub fn spaces_host_disconnect(
    state: State<'_, Arc<AppState>>,
    space_id: String,
    peer_id: String,
) -> Result<(), CommandError> {
    let doc = state.shared_spaces_store.load_space_document(&space_id)
        .map_err(|e| err("spaces", e))?.ok_or_else(|| err("spaces", "Unknown space"))?;
    if doc.space.organizer_device_id != state.shared_spaces_identity.device_id ||
        !doc.members.iter().any(|m| m.device_id == peer_id && m.is_temporary_guest && m.status == MembershipStatus::Approved) {
        return Ok(());
    }
    SharedSpaceAccessController::new(&state.shared_spaces_store)
        .leave_space(&space_id, &peer_id, Utc::now().timestamp_millis()).map_err(|e| err("spaces", e))
}

#[tauri::command]
pub fn spaces_host_catalog(
    state: State<'_, Arc<AppState>>,
    space_id: String,
    peer_id: String,
    peer_key: String,
    revision: Option<String>,
    offset: usize,
    max_bytes: usize,
) -> Result<String, CommandError> {
    host::catalog_page(
        &state.shared_spaces_store,
        &state.shared_spaces_identity,
        &space_id,
        &peer_id,
        &peer_key,
        revision.as_deref(),
        offset,
        max_bytes,
        Utc::now().timestamp_millis(),
    )
    .map_err(|_| err("spaces", "Catalog unavailable"))
}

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
