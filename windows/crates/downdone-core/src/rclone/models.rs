use crate::models::download_job::DownloadEngineKind;
use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use std::cmp::Ordering;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RemoteFile {
    #[serde(rename = "Name", default)]
    pub name: String,
    #[serde(rename = "Path", default)]
    pub path: String,
    #[serde(rename = "Size", default)]
    pub size: i64,
    #[serde(rename = "MimeType", default)]
    pub mime_type: Option<String>,
    #[serde(rename = "ModTime", default)]
    pub mod_time: Option<DateTime<Utc>>,
    #[serde(rename = "IsDir", default)]
    pub is_dir: bool,
}
impl RemoteFile {
    pub fn item_path(&self) -> &str {
        if self.path.is_empty() {
            &self.name
        } else {
            &self.path
        }
    }
    pub fn to_storage_item(&self, connection_id: &str, parent: &str) -> StorageItem {
        let path = joined_remote_path(parent, self.item_path());
        StorageItem {
            id: format!("{connection_id}:{path}"),
            connection_id: connection_id.into(),
            name: self.name.clone(),
            path,
            parent_path: parent.trim_matches('/').into(),
            kind: if self.is_dir {
                StorageItemKind::Folder
            } else {
                StorageItemKind::File
            },
            size: (!self.is_dir).then_some(self.size),
            modified: self.mod_time,
            mime_type: self.mime_type.clone(),
            engine_id: DownloadEngineKind::Rclone,
        }
    }
}
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum StorageItemKind {
    Folder,
    File,
}
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct StorageItem {
    pub id: String,
    pub connection_id: String,
    pub name: String,
    pub path: String,
    pub parent_path: String,
    pub kind: StorageItemKind,
    pub size: Option<i64>,
    pub modified: Option<DateTime<Utc>>,
    pub mime_type: Option<String>,
    pub engine_id: DownloadEngineKind,
}
pub fn rclone_path(remote: &str, path: &str) -> String {
    format!(
        "{}:{}",
        remote.trim_end_matches(':'),
        path.trim_matches('/')
    )
}
pub fn joined_remote_path(parent: &str, child: &str) -> String {
    [parent.trim_matches('/'), child.trim_matches('/')]
        .into_iter()
        .filter(|s| !s.is_empty())
        .collect::<Vec<_>>()
        .join("/")
}
fn natural(a: &str, b: &str) -> Ordering {
    let a = a.to_lowercase();
    let b = b.to_lowercase();
    let mut x = a.chars().peekable();
    let mut y = b.chars().peekable();
    loop {
        match (x.peek().copied(), y.peek().copied()) {
            (None, None) => return Ordering::Equal,
            (None, _) => return Ordering::Less,
            (_, None) => return Ordering::Greater,
            (Some(c), Some(d)) if c.is_ascii_digit() && d.is_ascii_digit() => {
                let mut p = String::new();
                let mut q = String::new();
                while x.peek().is_some_and(char::is_ascii_digit) {
                    if let Some(c) = x.next() {
                        p.push(c);
                    }
                }
                while y.peek().is_some_and(char::is_ascii_digit) {
                    if let Some(c) = y.next() {
                        q.push(c);
                    }
                }
                let p = p.trim_start_matches('0');
                let q = q.trim_start_matches('0');
                let ord = p.len().cmp(&q.len()).then_with(|| p.cmp(q));
                if ord != Ordering::Equal {
                    return ord;
                }
            }
            (Some(c), Some(d)) => {
                let ord = c.cmp(&d);
                if ord != Ordering::Equal {
                    return ord;
                }
                x.next();
                y.next();
            }
        }
    }
}
pub fn sort_remote_files(files: &mut [RemoteFile]) {
    files.sort_by(|a, b| {
        b.is_dir
            .cmp(&a.is_dir)
            .then_with(|| natural(&a.name, &b.name))
    });
}
pub fn sort_storage_items(items: &mut [StorageItem]) {
    items.sort_by(|a, b| {
        (a.kind != StorageItemKind::Folder)
            .cmp(&(b.kind != StorageItemKind::Folder))
            .then_with(|| natural(&a.name, &b.name))
    });
}
