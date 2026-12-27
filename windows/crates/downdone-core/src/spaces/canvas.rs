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
    let world = translated(local.clone(), zone).ok_or(SpaceCanvasError::InvalidGeometry(
        "world position overflow",
    ))?;
    Ok((local, world))
}

impl SharedSpaceDocument {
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

        let current_world =
            self.world_position(item)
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
