//! Persistent LAN shared notes with deterministic 2P-Set merge semantics.
use super::network;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    collections::{HashMap, HashSet},
    io::{self, ErrorKind},
    path::Path,
    time::{SystemTime, UNIX_EPOCH},
};
use uuid::Uuid;

pub const MAX_NOTES: usize = 5;
pub const MAX_MERGED_NOTES: usize = 20;
pub const MAX_CHARACTERS: usize = 5_000;
pub const MAX_UTF8_BYTES: usize = 20_000;
pub const MAX_TOMBSTONES: usize = 256;
pub const MAX_SYNC_PAYLOAD_BYTES: usize = 512 * 1024;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LanNote {
    pub id: String,
    pub text: String,
    #[serde(rename = "authorDeviceID")]
    pub author_device_id: String,
    pub author_name: String,
    pub created_at_ms: i64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LanNoteTombstone {
    pub id: String,
    pub deleted_at_ms: i64,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LanNotesPayload {
    pub notes: Vec<LanNote>,
    pub deleted: Vec<LanNoteTombstone>,
}

fn invalid(msg: &str) -> io::Error {
    io::Error::new(ErrorKind::InvalidData, msg)
}

fn is_forbidden_note_char(c: char) -> bool {
    if c == '\n' || c == '\t' {
        return false;
    }
    network::forbidden(c)
}

pub fn normalize_note_id(raw: &str) -> Option<String> {
    Uuid::parse_str(raw).ok().map(|id| id.to_string())
}

fn normalize_author_device_id(raw: &str) -> Option<String> {
    if raw == "mobile" {
        return Some("mobile".to_owned());
    }
    if let Ok(uuid) = Uuid::parse_str(raw) {
        return Some(uuid.to_string());
    }
    if (22..=64).contains(&raw.len())
        && raw
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
    {
        return Some(raw.to_owned());
    }
    None
}

pub fn normalize_and_validate_text(raw: &str) -> Result<String, String> {
    let normalized = raw.replace("\r\n", "\n").replace('\r', "\n");
    if normalized.trim().is_empty() {
        return Err("Note cannot be empty".into());
    }
    if normalized.chars().count() > MAX_CHARACTERS || normalized.len() > MAX_UTF8_BYTES {
        return Err(format!("Note exceeds {MAX_CHARACTERS} characters"));
    }
    if normalized.chars().any(is_forbidden_note_char) {
        return Err("Note contains unsupported control characters".into());
    }
    Ok(normalized)
}

pub fn validate_note(note: &LanNote) -> io::Result<LanNote> {
    let id = normalize_note_id(&note.id).ok_or_else(|| invalid("invalid note id"))?;
    let author_device_id = normalize_author_device_id(&note.author_device_id)
        .ok_or_else(|| invalid("invalid author device id"))?;
    let author_name = note.author_name.trim();
    if author_name.is_empty()
        || author_name.len() > 120
        || note.author_name.chars().any(network::forbidden)
        || note.created_at_ms < 0
    {
        return Err(invalid("invalid note metadata"));
    }
    let text = normalize_and_validate_text(&note.text).map_err(|e| invalid(&e))?;
    Ok(LanNote {
        id,
        text,
        author_device_id,
        author_name: author_name.to_owned(),
        created_at_ms: note.created_at_ms,
    })
}

pub fn validate_tombstone(tombstone: &LanNoteTombstone) -> io::Result<LanNoteTombstone> {
    let id = normalize_note_id(&tombstone.id).ok_or_else(|| invalid("invalid tombstone id"))?;
    if tombstone.deleted_at_ms < 0 {
        return Err(invalid("invalid tombstone timestamp"));
    }
    Ok(LanNoteTombstone {
        id,
        deleted_at_ms: tombstone.deleted_at_ms,
    })
}

pub fn validate_payload(payload: &LanNotesPayload) -> io::Result<LanNotesPayload> {
    if payload.notes.len() > MAX_MERGED_NOTES || payload.deleted.len() > MAX_TOMBSTONES {
        return Err(invalid("notes payload exceeds limits"));
    }
    let notes = payload
        .notes
        .iter()
        .map(validate_note)
        .collect::<io::Result<Vec<_>>>()?;
    let deleted = payload
        .deleted
        .iter()
        .map(validate_tombstone)
        .collect::<io::Result<Vec<_>>>()?;
    Ok(LanNotesPayload { notes, deleted })
}

pub fn compute_revision(payload: &LanNotesPayload) -> String {
    let mut note_ids: Vec<&str> = payload.notes.iter().map(|n| n.id.as_str()).collect();
    note_ids.sort_unstable();
    let mut deleted_ids: Vec<&str> = payload.deleted.iter().map(|d| d.id.as_str()).collect();
    deleted_ids.sort_unstable();

    let mut hasher = Sha256::new();
    for id in note_ids {
        hasher.update(b"N:");
        hasher.update(id.as_bytes());
        hasher.update(b"\n");
    }
    for id in deleted_ids {
        hasher.update(b"D:");
        hasher.update(id.as_bytes());
        hasher.update(b"\n");
    }
    let digest = hasher.finalize();
    digest[..4].iter().map(|b| format!("{b:02x}")).collect()
}

fn now_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis()
        .min(i64::MAX as u128) as i64
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct LanNotesState {
    notes: Vec<LanNote>,
    deleted: Vec<LanNoteTombstone>,
}

impl LanNotesState {
    pub fn from_payload(payload: LanNotesPayload) -> Self {
        let mut state = Self::default();
        state.merge(&payload);
        state
    }

    pub fn load(path: Option<&Path>) -> Self {
        let Some(path) = path else {
            return Self::default();
        };
        let Ok(bytes) = std::fs::read(path) else {
            return Self::default();
        };
        let Ok(payload) = serde_json::from_slice::<LanNotesPayload>(&bytes) else {
            return Self::default();
        };
        Self::from_payload(payload)
    }

    pub fn save(&self, path: Option<&Path>) {
        if let Some(path) = path {
            let _ = crate::stores::save_json(path, &self.payload());
        }
    }

    pub fn notes(&self) -> &[LanNote] {
        &self.notes
    }

    pub fn payload(&self) -> LanNotesPayload {
        LanNotesPayload {
            notes: self.notes.clone(),
            deleted: self.deleted.clone(),
        }
    }

    pub fn revision(&self) -> String {
        compute_revision(&self.payload())
    }

    pub fn add(
        &mut self,
        raw_text: &str,
        author_device_id: &str,
        author_name: &str,
    ) -> Result<LanNote, String> {
        self.add_with_time(raw_text, author_device_id, author_name, now_ms())
    }

    pub fn add_with_time(
        &mut self,
        raw_text: &str,
        author_device_id: &str,
        author_name: &str,
        timestamp_ms: i64,
    ) -> Result<LanNote, String> {
        if self.notes.len() >= MAX_NOTES {
            return Err(format!("Maximum of {MAX_NOTES} notes reached"));
        }
        let text = normalize_and_validate_text(raw_text)?;
        let safe_device_id =
            normalize_author_device_id(author_device_id).unwrap_or_else(|| "mobile".to_owned());
        let trimmed_author = author_name.trim();
        let safe_author = if trimmed_author.is_empty()
            || trimmed_author.len() > 120
            || trimmed_author.chars().any(network::forbidden)
        {
            "DownDone".to_owned()
        } else {
            trimmed_author.to_owned()
        };
        let note = LanNote {
            id: Uuid::new_v4().to_string(),
            text,
            author_device_id: safe_device_id,
            author_name: safe_author,
            created_at_ms: timestamp_ms.max(0),
        };
        self.merge(&LanNotesPayload {
            notes: vec![note.clone()],
            deleted: vec![],
        });
        Ok(note)
    }

    pub fn delete(&mut self, raw_id: &str) -> bool {
        self.delete_with_time(raw_id, now_ms())
    }

    pub fn delete_with_time(&mut self, raw_id: &str, timestamp_ms: i64) -> bool {
        let Some(id) = normalize_note_id(raw_id) else {
            return false;
        };
        let existed = self.notes.iter().any(|n| n.id == id);
        let changed = self.merge(&LanNotesPayload {
            notes: vec![],
            deleted: vec![LanNoteTombstone {
                id,
                deleted_at_ms: timestamp_ms.max(0),
            }],
        });
        existed || changed
    }

    pub fn merge(&mut self, incoming: &LanNotesPayload) -> bool {
        let prev_notes = self.notes.clone();
        let prev_deleted = self.deleted.clone();

        let mut tombstones_by_id: HashMap<String, i64> = HashMap::new();
        for item in self.deleted.iter().chain(incoming.deleted.iter()) {
            let Some(id) = normalize_note_id(&item.id) else {
                continue;
            };
            if item.deleted_at_ms < 0 {
                continue;
            }
            tombstones_by_id
                .entry(id)
                .and_modify(|ts| *ts = (*ts).max(item.deleted_at_ms))
                .or_insert(item.deleted_at_ms);
        }
        let mut tombstones: Vec<LanNoteTombstone> = tombstones_by_id
            .into_iter()
            .map(|(id, deleted_at_ms)| LanNoteTombstone { id, deleted_at_ms })
            .collect();
        tombstones.sort_by(|a, b| {
            b.deleted_at_ms
                .cmp(&a.deleted_at_ms)
                .then_with(|| a.id.cmp(&b.id))
        });
        tombstones.truncate(MAX_TOMBSTONES);
        let deleted_ids: HashSet<&str> = tombstones.iter().map(|t| t.id.as_str()).collect();

        let mut notes_by_id: HashMap<String, LanNote> = HashMap::new();
        for note in self.notes.iter().chain(incoming.notes.iter()) {
            let Ok(valid) = validate_note(note) else {
                continue;
            };
            if deleted_ids.contains(valid.id.as_str()) {
                continue;
            }
            notes_by_id.entry(valid.id.clone()).or_insert(valid);
        }
        let mut notes: Vec<LanNote> = notes_by_id.into_values().collect();
        notes.sort_by(|a, b| {
            b.created_at_ms
                .cmp(&a.created_at_ms)
                .then_with(|| a.id.cmp(&b.id))
        });
        notes.truncate(MAX_MERGED_NOTES);

        self.notes = notes;
        self.deleted = tombstones;

        self.notes != prev_notes || self.deleted != prev_deleted
    }
}
