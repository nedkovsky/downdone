//! Durable canvas data. Neither camera state nor transient drag events belong here.
use super::limits::SPACE_LIMITS;
use super::models::{SpaceBoardPosition, SpaceItem};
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
                || zone.title.trim().is_empty()
                || zone.title.len() > SPACE_LIMITS.max_title_bytes
                || zone.author_device_id.trim().is_empty()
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
}
