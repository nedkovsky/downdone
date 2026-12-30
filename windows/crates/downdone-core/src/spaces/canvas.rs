//! Durable canvas data. Neither camera state nor transient drag events belong here.
use super::limits::SPACE_LIMITS;
use super::models::{
    validate_identifier, validate_title, SharedSpaceValidationError, SpaceBoardPosition, SpaceItem,
};
use super::store::{SharedSpaceDocument, SharedSpaceStoreError as Error};
use super::sync::default_board_position;
use serde::{Deserialize, Serialize};
use std::collections::HashMap;

const CANVAS_VERSION: u32 = 1;

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct SpaceCanvasLayout {
    pub schema_version: u32,
    pub zones: Vec<SpaceCanvasZone>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct SpaceCanvasZone {
    pub zone_id: String,
    pub title: String,
    pub author_device_id: String,
    pub revision: u64,
    pub board_position: SpaceBoardPosition,
}

#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct CanvasPoint {
    pub x: f64,
    pub y: f64,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct CanvasItemPlacement {
    pub zone_id: Option<String>,
    pub local_position: SpaceBoardPosition,
    pub world_position: SpaceBoardPosition,
    pub item_revision: u64,
}

/// Bounds in shared canvas units. Camera position and zoom are deliberately absent.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct CanvasBounds {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "entity_kind", rename_all = "snake_case")]
pub enum CanvasArrangeTarget {
    Item {
        item_id: String,
        position: SpaceBoardPosition,
    },
    Zone {
        zone_id: String,
        position: SpaceBoardPosition,
    },
}

/// A deterministic, non-mutating plan. Call `apply_arrange` to persist it as
/// one explicit shared operation in the host layer.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct CanvasArrangePlan {
    pub base_catalog_revision: u64,
    pub placements: Vec<CanvasArrangeTarget>,
    pub bounds: Option<CanvasBounds>,
}

#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum SpaceCanvasError {
    #[error("unsupported canvas schema version: {0}")]
    UnsupportedCanvasVersion(u32),
    #[error("invalid space canvas: {0}")]
    InvalidCanvas(&'static str),
    #[error("invalid canvas geometry: {0}")]
    InvalidGeometry(&'static str),
    #[error("validation failed: {0}")]
    Validation(#[from] SharedSpaceValidationError),
    #[error("zone limit exceeded")]
    ZoneLimitExceeded,
    #[error("duplicate zone id: {0}")]
    DuplicateZoneId(String),
    #[error("zone not found: {0}")]
    ZoneNotFound(String),
    #[error("item not found: {0}")]
    ItemNotFound(String),
    #[error("item is deleted: {0}")]
    ItemDeleted(String),
    #[error("item already belongs to zone: {0}")]
    ItemAlreadyInZone(String),
    #[error("item does not belong to any zone: {0}")]
    ItemNotInZone(String),
    #[error("item belongs to zone '{actual}', expected '{expected}'")]
    ZoneMembershipMismatch { expected: String, actual: String },
    #[error("cannot transfer item within the same zone: {0}")]
    SameZoneTransfer(String),
    #[error("revision overflow")]
    RevisionOverflow,
    #[error("arrange plan is stale or non-canonical")]
    InvalidArrangePlan,
}

fn map_canvas_store_error(err: Error) -> SpaceCanvasError {
    match err {
        Error::UnsupportedCanvasVersion(v) => SpaceCanvasError::UnsupportedCanvasVersion(v),
        Error::InvalidCanvas(msg) => SpaceCanvasError::InvalidCanvas(msg),
        _ => SpaceCanvasError::InvalidCanvas("invalid canvas state"),
    }
}

fn valid_point(p: CanvasPoint) -> bool {
    p.x.is_finite() && p.y.is_finite()
}

fn valid_position(p: &SpaceBoardPosition) -> bool {
    p.x.is_finite()
        && p.y.is_finite()
        && p.width.is_finite()
        && p.height.is_finite()
        && p.width > 0.0
        && p.height > 0.0
}

fn translated(mut p: SpaceBoardPosition, zone: &SpaceCanvasZone) -> Option<SpaceBoardPosition> {
    p.x += zone.board_position.x;
    p.y += zone.board_position.y;
    valid_position(&p).then_some(p)
}

fn to_local_position(
    world_origin: CanvasPoint,
    template: &SpaceBoardPosition,
    zone: &SpaceCanvasZone,
) -> Result<(SpaceBoardPosition, SpaceBoardPosition), SpaceCanvasError> {
    if !valid_point(world_origin) || !valid_position(template) {
        return Err(SpaceCanvasError::InvalidGeometry("invalid coordinates"));
    }
    let local = SpaceBoardPosition {
        x: world_origin.x - zone.board_position.x,
        y: world_origin.y - zone.board_position.y,
        width: template.width,
        height: template.height,
        z_index: template.z_index,
    };
    if !valid_position(&local) {
        return Err(SpaceCanvasError::InvalidGeometry(
            "zone-relative position overflow",
        ));
    }
    let world = translated(local.clone(), zone)
        .ok_or(SpaceCanvasError::InvalidGeometry("world position overflow"))?;
    Ok((local, world))
}

impl SharedSpaceDocument {
    /// Include all visible world frames, even children extending beyond their zone.
    pub fn fit_bounds(&self) -> Result<Option<CanvasBounds>, SpaceCanvasError> {
        self.validate_canvas().map_err(map_canvas_store_error)?;
        let mut bounds: Option<CanvasBounds> = None;
        let mut include = |p: &SpaceBoardPosition| -> Result<(), SpaceCanvasError> {
            if !valid_position(p) {
                return Err(SpaceCanvasError::InvalidGeometry("invalid item bounds"));
            }
            let right = p.x + p.width;
            let bottom = p.y + p.height;
            if !right.is_finite() || !bottom.is_finite() {
                return Err(SpaceCanvasError::InvalidGeometry("bounds overflow"));
            }
            bounds = Some(match bounds {
                None => CanvasBounds {
                    x: p.x,
                    y: p.y,
                    width: p.width,
                    height: p.height,
                },
                Some(b) => {
                    let x = b.x.min(p.x);
                    let y = b.y.min(p.y);
                    let r = (b.x + b.width).max(right);
                    let bot = (b.y + b.height).max(bottom);
                    CanvasBounds {
                        x,
                        y,
                        width: r - x,
                        height: bot - y,
                    }
                }
            });
            Ok(())
        };
        for item in self.items.iter().filter(|i| !i.deleted) {
            if let Some(p) = self.world_position(item) {
                include(&p)?;
            }
        }
        if let Some(canvas) = &self.canvas {
            for zone in &canvas.zones {
                include(&zone.board_position)?;
            }
        }
        Ok(bounds)
    }

    /// Plan a stable four-column row-major arrangement. Sort is `(z_index, id)`.
    /// The plan only contains standalone items and zones, preserving child-local positions.
    pub fn arrange_plan(&self) -> Result<CanvasArrangePlan, SpaceCanvasError> {
        self.validate_canvas().map_err(map_canvas_store_error)?;
        #[derive(Clone)]
        enum Entity {
            Item(String, SpaceBoardPosition),
            Zone(String, SpaceBoardPosition),
        }
        let mut entities: Vec<(i64, String, Entity)> = Vec::new();
        for item in self
            .items
            .iter()
            .filter(|i| !i.deleted && i.zone_id.is_none())
        {
            let Some(p) = item.board_position.clone() else {
                continue; // Legacy rows without a frame are not on the canvas.
            };
            if !valid_position(&p) {
                return Err(SpaceCanvasError::InvalidGeometry("invalid item position"));
            }
            entities.push((
                p.z_index,
                item.item_id.clone(),
                Entity::Item(item.item_id.clone(), p),
            ));
        }
        if let Some(canvas) = &self.canvas {
            for zone in &canvas.zones {
                entities.push((
                    zone.board_position.z_index,
                    zone.zone_id.clone(),
                    Entity::Zone(zone.zone_id.clone(), zone.board_position.clone()),
                ));
            }
        }
        entities.sort_by(|a, b| {
            a.0.cmp(&b.0)
                .then_with(|| a.1.as_bytes().cmp(b.1.as_bytes()))
                .then_with(|| {
                    let kind = |e: &Entity| match e {
                        Entity::Item(..) => 0_u8,
                        Entity::Zone(..) => 1_u8,
                    };
                    kind(&a.2).cmp(&kind(&b.2))
                })
        });
        let cell_width = entities
            .iter()
            .map(|e| match &e.2 {
                Entity::Item(_, p) | Entity::Zone(_, p) => p.width,
            })
            .fold(0.0_f64, f64::max);
        let cell_height = entities
            .iter()
            .map(|e| match &e.2 {
                Entity::Item(_, p) | Entity::Zone(_, p) => p.height,
            })
            .fold(0.0_f64, f64::max);
        let mut placements = Vec::with_capacity(entities.len());
        for (i, (_, _, entity)) in entities.into_iter().enumerate() {
            let (id, mut p, is_zone) = match entity {
                Entity::Item(id, p) => (id, p, false),
                Entity::Zone(id, p) => (id, p, true),
            };
            p.x = 40.0 + (i % 4) as f64 * (cell_width + 24.0);
            p.y = 40.0 + (i / 4) as f64 * (cell_height + 24.0);
            if is_zone {
                placements.push(CanvasArrangeTarget::Zone {
                    zone_id: id,
                    position: p,
                });
            } else {
                placements.push(CanvasArrangeTarget::Item {
                    item_id: id,
                    position: p,
                });
            }
        }
        let bounds = bounds_for_arrange(&placements);
        Ok(CanvasArrangePlan {
            base_catalog_revision: self.space.catalog_revision,
            placements,
            bounds,
        })
    }

    /// Apply a previously calculated plan as a single explicit model mutation.
    pub fn apply_arrange(
        &mut self,
        plan: &CanvasArrangePlan,
        updated_at_ms: Option<i64>,
    ) -> Result<(), SpaceCanvasError> {
        self.validate_canvas().map_err(map_canvas_store_error)?;
        if &self.arrange_plan()? != plan {
            return Err(SpaceCanvasError::InvalidArrangePlan);
        }
        let next_catalog_revision = if plan.placements.is_empty() {
            self.space.catalog_revision
        } else {
            self.space
                .catalog_revision
                .checked_add(1)
                .ok_or(SpaceCanvasError::RevisionOverflow)?
        };
        let item_indexes: HashMap<String, usize> = self
            .items
            .iter()
            .enumerate()
            .map(|(idx, item)| (item.item_id.clone(), idx))
            .collect();
        let zone_indexes: HashMap<String, usize> = self
            .canvas
            .as_ref()
            .map(|canvas| {
                canvas
                    .zones
                    .iter()
                    .enumerate()
                    .map(|(idx, zone)| (zone.zone_id.clone(), idx))
                    .collect()
            })
            .unwrap_or_default();
        for target in &plan.placements {
            match target {
                CanvasArrangeTarget::Item { item_id, position } => {
                    if !valid_position(position) {
                        return Err(SpaceCanvasError::InvalidGeometry(
                            "invalid arranged position",
                        ));
                    }
                    let item = item_indexes
                        .get(item_id)
                        .map(|idx| &self.items[*idx])
                        .filter(|i| !i.deleted && i.zone_id.is_none())
                        .ok_or_else(|| SpaceCanvasError::ItemNotFound(item_id.clone()))?;
                    item.revision
                        .checked_add(1)
                        .ok_or(SpaceCanvasError::RevisionOverflow)?;
                }
                CanvasArrangeTarget::Zone { zone_id, position } => {
                    if !valid_position(position) {
                        return Err(SpaceCanvasError::InvalidGeometry(
                            "invalid arranged position",
                        ));
                    }
                    let zone = zone_indexes
                        .get(zone_id)
                        .map(|idx| &self.canvas.as_ref().unwrap().zones[*idx])
                        .ok_or_else(|| SpaceCanvasError::ZoneNotFound(zone_id.clone()))?;
                    zone.revision
                        .checked_add(1)
                        .ok_or(SpaceCanvasError::RevisionOverflow)?;
                }
            }
        }
        for target in &plan.placements {
            match target {
                CanvasArrangeTarget::Item { item_id, position } => {
                    let item =
                        &mut self.items[*item_indexes.get(item_id).expect("prevalidated item")];
                    item.board_position = Some(position.clone());
                    item.revision += 1;
                    if let Some(ts) = updated_at_ms {
                        item.updated_at_ms = ts;
                    }
                }
                CanvasArrangeTarget::Zone { zone_id, position } => {
                    let zone = &mut self.canvas.as_mut().expect("prevalidated canvas").zones
                        [*zone_indexes.get(zone_id).expect("prevalidated zone")];
                    zone.board_position = position.clone();
                    zone.revision += 1;
                }
            }
        }
        self.space.catalog_revision = next_catalog_revision;
        Ok(())
    }
    /// Explicit upgrade. Opening an old catalog does not rewrite the user's data.
    pub fn migrated_to_canvas(mut self) -> Result<Self, Error> {
        self.validate_canvas()?;
        if self.canvas.is_none() {
            self.canvas = Some(SpaceCanvasLayout {
                schema_version: CANVAS_VERSION,
                zones: Vec::new(),
            });
        }
        for (index, item) in self.items.iter_mut().enumerate() {
            item.board_position
                .get_or_insert_with(|| default_board_position(index));
        }
        self.validate_canvas()?;
        Ok(self)
    }

    pub fn canvas_zone(&self, zone_id: &str) -> Option<&SpaceCanvasZone> {
        self.canvas
            .as_ref()?
            .zones
            .iter()
            .find(|z| z.zone_id == zone_id)
    }

    /// Resolve one item's local position, keeping its own size and stacking order.
    pub fn world_position(&self, item: &SpaceItem) -> Option<SpaceBoardPosition> {
        let p = item.board_position.clone()?;
        if let Some(id) = &item.zone_id {
            let zone = self
                .canvas
                .as_ref()?
                .zones
                .iter()
                .find(|z| z.zone_id == *id)?;
            translated(p, zone)
        } else {
            valid_position(&p).then_some(p)
        }
    }

    pub fn validate_canvas(&self) -> Result<(), Error> {
        let Some(canvas) = &self.canvas else {
            if self.items.iter().any(|i| i.zone_id.is_some()) {
                return Err(Error::InvalidCanvas("zone without canvas"));
            }
            return Ok(());
        };
        if canvas.schema_version != CANVAS_VERSION {
            return Err(Error::UnsupportedCanvasVersion(canvas.schema_version));
        }
        if canvas.zones.len() > SPACE_LIMITS.max_items_per_space {
            return Err(Error::InvalidCanvas("too many zones"));
        }
        let mut zones = HashMap::with_capacity(canvas.zones.len());
        for zone in &canvas.zones {
            if zone.zone_id.trim().is_empty()
                || validate_identifier(&zone.zone_id, "zone_id", 128).is_err()
                || validate_title(&zone.title, &SPACE_LIMITS).is_err()
                || zone.author_device_id.trim().is_empty()
                || validate_identifier(&zone.author_device_id, "author_device_id", 128).is_err()
                || zone.revision == 0
                || !valid_position(&zone.board_position)
                || zones.insert(zone.zone_id.as_str(), zone).is_some()
            {
                return Err(Error::InvalidCanvas("invalid or duplicate zone"));
            }
        }
        for item in &self.items {
            if let Some(id) = &item.zone_id {
                let zone = zones
                    .get(id.as_str())
                    .ok_or(Error::InvalidCanvas("unknown zone"))?;
                item.board_position
                    .clone()
                    .and_then(|p| translated(p, zone))
                    .ok_or(Error::InvalidCanvas("invalid zone-relative position"))?;
            } else if item
                .board_position
                .as_ref()
                .is_some_and(|p| !valid_position(p))
            {
                return Err(Error::InvalidCanvas("invalid position"));
            }
        }
        Ok(())
    }

    pub fn create_zone(
        &mut self,
        zone_id: &str,
        title: &str,
        author_device_id: &str,
        board_position: SpaceBoardPosition,
    ) -> Result<SpaceCanvasZone, SpaceCanvasError> {
        self.validate_canvas().map_err(map_canvas_store_error)?;
        validate_identifier(zone_id, "zone_id", 128)?;
        if zone_id.trim().is_empty() {
            return Err(SpaceCanvasError::Validation(
                SharedSpaceValidationError::EmptyField("zone_id".to_string()),
            ));
        }
        let clean_title = validate_title(title, &SPACE_LIMITS)?;
        validate_identifier(author_device_id, "author_device_id", 128)?;
        if author_device_id.trim().is_empty() {
            return Err(SpaceCanvasError::Validation(
                SharedSpaceValidationError::EmptyField("author_device_id".to_string()),
            ));
        }
        if !valid_position(&board_position) {
            return Err(SpaceCanvasError::InvalidGeometry("invalid zone frame"));
        }
        if let Some(canvas) = &self.canvas {
            if canvas.zones.iter().any(|z| z.zone_id == zone_id) {
                return Err(SpaceCanvasError::DuplicateZoneId(zone_id.to_string()));
            }
            if canvas.zones.len() >= SPACE_LIMITS.max_items_per_space {
                return Err(SpaceCanvasError::ZoneLimitExceeded);
            }
        }

        let zone = SpaceCanvasZone {
            zone_id: zone_id.to_string(),
            title: clean_title,
            author_device_id: author_device_id.to_string(),
            revision: 1,
            board_position,
        };
        let layout = self.canvas.get_or_insert_with(|| SpaceCanvasLayout {
            schema_version: CANVAS_VERSION,
            zones: Vec::new(),
        });
        layout.zones.push(zone.clone());
        Ok(zone)
    }

    pub fn rename_zone(
        &mut self,
        zone_id: &str,
        new_title: &str,
    ) -> Result<SpaceCanvasZone, SpaceCanvasError> {
        self.validate_canvas().map_err(map_canvas_store_error)?;
        let clean_title = validate_title(new_title, &SPACE_LIMITS)?;
        let zone_idx = self
            .canvas
            .as_ref()
            .and_then(|c| c.zones.iter().position(|z| z.zone_id == zone_id))
            .ok_or_else(|| SpaceCanvasError::ZoneNotFound(zone_id.to_string()))?;
        let next_rev = self.canvas.as_ref().unwrap().zones[zone_idx]
            .revision
            .checked_add(1)
            .ok_or(SpaceCanvasError::RevisionOverflow)?;

        let zone = &mut self.canvas.as_mut().unwrap().zones[zone_idx];
        zone.title = clean_title;
        zone.revision = next_rev;
        Ok(zone.clone())
    }

    /// Move only the zone's world origin and bump its revision.
    /// Child local positions, revisions, and timestamps are left untouched.
    pub fn move_zone(
        &mut self,
        zone_id: &str,
        world_origin: CanvasPoint,
    ) -> Result<SpaceCanvasZone, SpaceCanvasError> {
        self.validate_canvas().map_err(map_canvas_store_error)?;
        if !valid_point(world_origin) {
            return Err(SpaceCanvasError::InvalidGeometry("invalid zone origin"));
        }
        let zone_idx = self
            .canvas
            .as_ref()
            .and_then(|c| c.zones.iter().position(|z| z.zone_id == zone_id))
            .ok_or_else(|| SpaceCanvasError::ZoneNotFound(zone_id.to_string()))?;
        let current_zone = &self.canvas.as_ref().unwrap().zones[zone_idx];
        let next_rev = current_zone
            .revision
            .checked_add(1)
            .ok_or(SpaceCanvasError::RevisionOverflow)?;

        let mut moved_zone = current_zone.clone();
        moved_zone.board_position.x = world_origin.x;
        moved_zone.board_position.y = world_origin.y;
        moved_zone.revision = next_rev;
        if !valid_position(&moved_zone.board_position) {
            return Err(SpaceCanvasError::InvalidGeometry("invalid zone frame"));
        }
        for item in &self.items {
            if item.zone_id.as_deref() == Some(zone_id) {
                item.board_position
                    .clone()
                    .and_then(|p| translated(p, &moved_zone))
                    .ok_or(SpaceCanvasError::InvalidGeometry(
                        "zone move overflows child position",
                    ))?;
            }
        }

        let zone = &mut self.canvas.as_mut().unwrap().zones[zone_idx];
        zone.board_position = moved_zone.board_position;
        zone.revision = next_rev;
        Ok(zone.clone())
    }

    /// Dissolve a zone while keeping every item at its exact world position.
    /// Deleted items have `zone_id` cleared without resurrecting them.
    pub fn dissolve_zone(
        &mut self,
        zone_id: &str,
        updated_at_ms: Option<i64>,
    ) -> Result<Vec<String>, SpaceCanvasError> {
        self.validate_canvas().map_err(map_canvas_store_error)?;
        let zone_idx = self
            .canvas
            .as_ref()
            .and_then(|c| c.zones.iter().position(|z| z.zone_id == zone_id))
            .ok_or_else(|| SpaceCanvasError::ZoneNotFound(zone_id.to_string()))?;
        let zone = self.canvas.as_ref().unwrap().zones[zone_idx].clone();

        let mut detached = Vec::new();
        for (idx, item) in self.items.iter().enumerate() {
            if item.zone_id.as_deref() == Some(zone_id) {
                let world = item
                    .board_position
                    .clone()
                    .and_then(|p| translated(p, &zone))
                    .ok_or(SpaceCanvasError::InvalidGeometry("invalid child position"))?;
                let next_rev = if !item.deleted {
                    Some(
                        item.revision
                            .checked_add(1)
                            .ok_or(SpaceCanvasError::RevisionOverflow)?,
                    )
                } else {
                    None
                };
                detached.push((idx, world, next_rev));
            }
        }

        self.canvas.as_mut().unwrap().zones.remove(zone_idx);
        let mut active_ids = Vec::new();
        for (idx, world, next_rev) in detached {
            let item = &mut self.items[idx];
            item.zone_id = None;
            item.board_position = Some(world);
            if let Some(rev) = next_rev {
                item.revision = rev;
                if let Some(ts) = updated_at_ms {
                    item.updated_at_ms = ts;
                }
                active_ids.push(item.item_id.clone());
            }
        }
        Ok(active_ids)
    }

    pub fn put_item_in_zone(
        &mut self,
        item_id: &str,
        target_zone_id: &str,
        target_world_origin: Option<CanvasPoint>,
        updated_at_ms: Option<i64>,
    ) -> Result<CanvasItemPlacement, SpaceCanvasError> {
        self.validate_canvas().map_err(map_canvas_store_error)?;
        let zone_idx = self
            .canvas
            .as_ref()
            .and_then(|c| c.zones.iter().position(|z| z.zone_id == target_zone_id))
            .ok_or_else(|| SpaceCanvasError::ZoneNotFound(target_zone_id.to_string()))?;
        let item_idx = self
            .items
            .iter()
            .position(|i| i.item_id == item_id)
            .ok_or_else(|| SpaceCanvasError::ItemNotFound(item_id.to_string()))?;

        let item = &self.items[item_idx];
        if item.space_id != self.space.space_id {
            return Err(SpaceCanvasError::InvalidCanvas("cross-space item"));
        }
        if item.deleted {
            return Err(SpaceCanvasError::ItemDeleted(item_id.to_string()));
        }
        if let Some(existing) = &item.zone_id {
            return Err(SpaceCanvasError::ItemAlreadyInZone(existing.clone()));
        }
        let old_pos = item
            .board_position
            .as_ref()
            .filter(|p| valid_position(p))
            .ok_or(SpaceCanvasError::InvalidGeometry(
                "item has no valid board position",
            ))?;
        let origin = target_world_origin.unwrap_or(CanvasPoint {
            x: old_pos.x,
            y: old_pos.y,
        });
        let target_zone = &self.canvas.as_ref().unwrap().zones[zone_idx];
        let (local, world) = to_local_position(origin, old_pos, target_zone)?;
        let next_item_rev = item
            .revision
            .checked_add(1)
            .ok_or(SpaceCanvasError::RevisionOverflow)?;
        let next_zone_rev = target_zone
            .revision
            .checked_add(1)
            .ok_or(SpaceCanvasError::RevisionOverflow)?;

        let item = &mut self.items[item_idx];
        item.zone_id = Some(target_zone_id.to_string());
        item.board_position = Some(local.clone());
        item.revision = next_item_rev;
        if let Some(ts) = updated_at_ms {
            item.updated_at_ms = ts;
        }
        self.canvas.as_mut().unwrap().zones[zone_idx].revision = next_zone_rev;

        Ok(CanvasItemPlacement {
            zone_id: Some(target_zone_id.to_string()),
            local_position: local,
            world_position: world,
            item_revision: next_item_rev,
        })
    }

    pub fn transfer_item_zone(
        &mut self,
        item_id: &str,
        source_zone_id: &str,
        target_zone_id: &str,
        target_world_origin: Option<CanvasPoint>,
        updated_at_ms: Option<i64>,
    ) -> Result<CanvasItemPlacement, SpaceCanvasError> {
        self.validate_canvas().map_err(map_canvas_store_error)?;
        if source_zone_id == target_zone_id {
            return Err(SpaceCanvasError::SameZoneTransfer(
                source_zone_id.to_string(),
            ));
        }
        let zones = &self
            .canvas
            .as_ref()
            .ok_or_else(|| SpaceCanvasError::ZoneNotFound(source_zone_id.to_string()))?
            .zones;
        let src_idx = zones
            .iter()
            .position(|z| z.zone_id == source_zone_id)
            .ok_or_else(|| SpaceCanvasError::ZoneNotFound(source_zone_id.to_string()))?;
        let dst_idx = zones
            .iter()
            .position(|z| z.zone_id == target_zone_id)
            .ok_or_else(|| SpaceCanvasError::ZoneNotFound(target_zone_id.to_string()))?;
        let item_idx = self
            .items
            .iter()
            .position(|i| i.item_id == item_id)
            .ok_or_else(|| SpaceCanvasError::ItemNotFound(item_id.to_string()))?;

        let item = &self.items[item_idx];
        if item.space_id != self.space.space_id {
            return Err(SpaceCanvasError::InvalidCanvas("cross-space item"));
        }
        if item.deleted {
            return Err(SpaceCanvasError::ItemDeleted(item_id.to_string()));
        }
        match item.zone_id.as_deref() {
            None => return Err(SpaceCanvasError::ItemNotInZone(item_id.to_string())),
            Some(actual) if actual != source_zone_id => {
                return Err(SpaceCanvasError::ZoneMembershipMismatch {
                    expected: source_zone_id.to_string(),
                    actual: actual.to_string(),
                });
            }
            Some(_) => {}
        }

        let template = item
            .board_position
            .as_ref()
            .filter(|p| valid_position(p))
            .ok_or(SpaceCanvasError::InvalidGeometry(
                "item has no valid board position",
            ))?;
        let origin = match target_world_origin {
            Some(pt) => pt,
            None => {
                let current_world =
                    self.world_position(item)
                        .ok_or(SpaceCanvasError::InvalidGeometry(
                            "invalid current position",
                        ))?;
                CanvasPoint {
                    x: current_world.x,
                    y: current_world.y,
                }
            }
        };
        let target_zone = &self.canvas.as_ref().unwrap().zones[dst_idx];
        let source_zone = &self.canvas.as_ref().unwrap().zones[src_idx];
        let (local, world) = to_local_position(origin, template, target_zone)?;
        let next_item_rev = item
            .revision
            .checked_add(1)
            .ok_or(SpaceCanvasError::RevisionOverflow)?;
        let next_src_rev = source_zone
            .revision
            .checked_add(1)
            .ok_or(SpaceCanvasError::RevisionOverflow)?;
        let next_dst_rev = target_zone
            .revision
            .checked_add(1)
            .ok_or(SpaceCanvasError::RevisionOverflow)?;

        let item = &mut self.items[item_idx];
        item.zone_id = Some(target_zone_id.to_string());
        item.board_position = Some(local.clone());
        item.revision = next_item_rev;
        if let Some(ts) = updated_at_ms {
            item.updated_at_ms = ts;
        }
        let zones_mut = &mut self.canvas.as_mut().unwrap().zones;
        zones_mut[src_idx].revision = next_src_rev;
        zones_mut[dst_idx].revision = next_dst_rev;

        Ok(CanvasItemPlacement {
            zone_id: Some(target_zone_id.to_string()),
            local_position: local,
            world_position: world,
            item_revision: next_item_rev,
        })
    }

    pub fn extract_item_from_zone(
        &mut self,
        item_id: &str,
        source_zone_id: &str,
        target_world_origin: Option<CanvasPoint>,
        updated_at_ms: Option<i64>,
    ) -> Result<CanvasItemPlacement, SpaceCanvasError> {
        self.validate_canvas().map_err(map_canvas_store_error)?;
        let src_idx = self
            .canvas
            .as_ref()
            .and_then(|c| c.zones.iter().position(|z| z.zone_id == source_zone_id))
            .ok_or_else(|| SpaceCanvasError::ZoneNotFound(source_zone_id.to_string()))?;
        let item_idx = self
            .items
            .iter()
            .position(|i| i.item_id == item_id)
            .ok_or_else(|| SpaceCanvasError::ItemNotFound(item_id.to_string()))?;

        let item = &self.items[item_idx];
        if item.space_id != self.space.space_id {
            return Err(SpaceCanvasError::InvalidCanvas("cross-space item"));
        }
        if item.deleted {
            return Err(SpaceCanvasError::ItemDeleted(item_id.to_string()));
        }
        match item.zone_id.as_deref() {
            None => return Err(SpaceCanvasError::ItemNotInZone(item_id.to_string())),
            Some(actual) if actual != source_zone_id => {
                return Err(SpaceCanvasError::ZoneMembershipMismatch {
                    expected: source_zone_id.to_string(),
                    actual: actual.to_string(),
                });
            }
            Some(_) => {}
        }

        let current_world = self
            .world_position(item)
            .ok_or(SpaceCanvasError::InvalidGeometry(
                "invalid current position",
            ))?;
        let new_world = match target_world_origin {
            Some(pt) => {
                if !valid_point(pt) {
                    return Err(SpaceCanvasError::InvalidGeometry("invalid target origin"));
                }
                let pos = SpaceBoardPosition {
                    x: pt.x,
                    y: pt.y,
                    ..current_world
                };
                if !valid_position(&pos) {
                    return Err(SpaceCanvasError::InvalidGeometry("invalid target position"));
                }
                pos
            }
            None => current_world,
        };
        let next_item_rev = item
            .revision
            .checked_add(1)
            .ok_or(SpaceCanvasError::RevisionOverflow)?;
        let next_src_rev = self.canvas.as_ref().unwrap().zones[src_idx]
            .revision
            .checked_add(1)
            .ok_or(SpaceCanvasError::RevisionOverflow)?;

        let item = &mut self.items[item_idx];
        item.zone_id = None;
        item.board_position = Some(new_world.clone());
        item.revision = next_item_rev;
        if let Some(ts) = updated_at_ms {
            item.updated_at_ms = ts;
        }
        self.canvas.as_mut().unwrap().zones[src_idx].revision = next_src_rev;

        Ok(CanvasItemPlacement {
            zone_id: None,
            local_position: new_world.clone(),
            world_position: new_world,
            item_revision: next_item_rev,
        })
    }

    pub fn move_canvas_item(
        &mut self,
        item_id: &str,
        target_world_origin: CanvasPoint,
        updated_at_ms: Option<i64>,
    ) -> Result<CanvasItemPlacement, SpaceCanvasError> {
        self.validate_canvas().map_err(map_canvas_store_error)?;
        if !valid_point(target_world_origin) {
            return Err(SpaceCanvasError::InvalidGeometry("invalid target origin"));
        }
        let item_idx = self
            .items
            .iter()
            .position(|i| i.item_id == item_id)
            .ok_or_else(|| SpaceCanvasError::ItemNotFound(item_id.to_string()))?;

        let item = &self.items[item_idx];
        if item.space_id != self.space.space_id {
            return Err(SpaceCanvasError::InvalidCanvas("cross-space item"));
        }
        if item.deleted {
            return Err(SpaceCanvasError::ItemDeleted(item_id.to_string()));
        }
        let old_pos = item
            .board_position
            .as_ref()
            .filter(|p| valid_position(p))
            .ok_or(SpaceCanvasError::InvalidGeometry(
                "item has no valid board position",
            ))?;
        let next_item_rev = item
            .revision
            .checked_add(1)
            .ok_or(SpaceCanvasError::RevisionOverflow)?;

        if let Some(zone_id) = item.zone_id.clone() {
            let zone_idx = self
                .canvas
                .as_ref()
                .and_then(|c| c.zones.iter().position(|z| z.zone_id == zone_id))
                .ok_or_else(|| SpaceCanvasError::ZoneNotFound(zone_id.clone()))?;
            let zone = &self.canvas.as_ref().unwrap().zones[zone_idx];
            let (local, world) = to_local_position(target_world_origin, old_pos, zone)?;
            let next_zone_rev = zone
                .revision
                .checked_add(1)
                .ok_or(SpaceCanvasError::RevisionOverflow)?;

            let item = &mut self.items[item_idx];
            item.board_position = Some(local.clone());
            item.revision = next_item_rev;
            if let Some(ts) = updated_at_ms {
                item.updated_at_ms = ts;
            }
            self.canvas.as_mut().unwrap().zones[zone_idx].revision = next_zone_rev;

            Ok(CanvasItemPlacement {
                zone_id: Some(zone_id),
                local_position: local,
                world_position: world,
                item_revision: next_item_rev,
            })
        } else {
            let world = SpaceBoardPosition {
                x: target_world_origin.x,
                y: target_world_origin.y,
                ..old_pos.clone()
            };
            if !valid_position(&world) {
                return Err(SpaceCanvasError::InvalidGeometry("invalid target position"));
            }

            let item = &mut self.items[item_idx];
            item.board_position = Some(world.clone());
            item.revision = next_item_rev;
            if let Some(ts) = updated_at_ms {
                item.updated_at_ms = ts;
            }

            Ok(CanvasItemPlacement {
                zone_id: None,
                local_position: world.clone(),
                world_position: world,
                item_revision: next_item_rev,
            })
        }
    }
}

fn bounds_for_arrange(placements: &[CanvasArrangeTarget]) -> Option<CanvasBounds> {
    let mut result: Option<CanvasBounds> = None;
    for placement in placements {
        let p = match placement {
            CanvasArrangeTarget::Item { position, .. }
            | CanvasArrangeTarget::Zone { position, .. } => position,
        };
        let right = p.x + p.width;
        let bottom = p.y + p.height;
        result = Some(match result {
            None => CanvasBounds {
                x: p.x,
                y: p.y,
                width: p.width,
                height: p.height,
            },
            Some(b) => {
                let x = b.x.min(p.x);
                let y = b.y.min(p.y);
                let r = (b.x + b.width).max(right);
                let bot = (b.y + b.height).max(bottom);
                CanvasBounds {
                    x,
                    y,
                    width: r - x,
                    height: bot - y,
                }
            }
        });
    }
    result
}
