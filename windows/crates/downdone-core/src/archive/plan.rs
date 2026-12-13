use super::{
    models::{ArchiveEntry, ArchiveError, ArchiveFilenameEncoding},
    tree::ArchiveIndex,
};
use crate::preview::{RemoteFileTarget, RemoteVersionToken};
use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use std::{
    fs,
    path::{Path, PathBuf},
};
use url::Url;
use uuid::Uuid;

pub const EXTRACTION_TEMP_HEADROOM_BYTES: u64 = 16 * 1024 * 1024;

/// Secret-free persisted representation of an archive location.
/// Never stores OAuth access tokens, refresh tokens, HTTP headers, or ephemeral signed query URLs.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum PersistedArchiveTargetDescriptor {
    Cloud {
        account_id: String,
        provider_id: String,
        remote_name: String,
        path: String,
        item_id: Option<String>,
        known_size: Option<u64>,
        known_modified: Option<DateTime<Utc>>,
    },
    ICloud {
        account_id: String,
        root_dir: String,
        relative_path: String,
        known_size: Option<u64>,
        known_modified: Option<DateTime<Utc>>,
    },
    Local {
        path: String,
        account_id: String,
        known_size: Option<u64>,
        known_modified: Option<DateTime<Utc>>,
    },
    Http {
        url: String,
        account_id: String,
        allow_loopback_for_testing: bool,
    },
}

impl PersistedArchiveTargetDescriptor {
    pub fn from_target_sanitized(target: &RemoteFileTarget) -> Result<Self, ArchiveError> {
        match target {
            RemoteFileTarget::Cloud {
                account_id,
                provider_id,
                remote_name,
                path,
                item_id,
                known_size,
                known_modified,
            } => Ok(Self::Cloud {
                account_id: account_id.clone(),
                provider_id: provider_id.clone(),
                remote_name: remote_name.clone(),
                path: path.clone(),
                item_id: item_id.clone(),
                known_size: *known_size,
                known_modified: *known_modified,
            }),
            RemoteFileTarget::ICloud {
                account_id,
                root_dir,
                relative_path,
                known_size,
                known_modified,
            } => Ok(Self::ICloud {
                account_id: account_id.clone(),
                root_dir: root_dir.to_string_lossy().into_owned(),
                relative_path: relative_path.clone(),
                known_size: *known_size,
                known_modified: *known_modified,
            }),
            RemoteFileTarget::Local {
                path,
                account_id,
                known_size,
                known_modified,
            } => Ok(Self::Local {
                path: path.to_string_lossy().into_owned(),
                account_id: account_id.clone(),
                known_size: *known_size,
                known_modified: *known_modified,
            }),
            RemoteFileTarget::Http {
                url,
                account_id,
                headers,
                allow_loopback_for_testing,
            } => {
                if !headers.is_empty() {
                    return Err(ArchiveError::UnsupportedSource {
                        size: None,
                        reason: "Temporary authenticated HTTP links cannot be persisted for background extraction.".into(),
                    });
                }
                let parsed = Url::parse(url)
                    .map_err(|_| ArchiveError::CorruptedArchive("Invalid HTTP archive URL.".into()))?;
                let forbidden_keys = [
                    "token",
                    "access_token",
                    "auth",
                    "signature",
                    "sig",
                    "x-amz-signature",
                    "x-amz-credential",
                    "x-goog-signature",
                    "temp_url_sig",
                    "expires",
                    "hdnts",
                ];
                if parsed.query_pairs().any(|(k, _)| {
                    forbidden_keys.contains(&k.to_ascii_lowercase().as_str())
                }) {
                    return Err(ArchiveError::UnsupportedSource {
                        size: None,
                        reason: "Temporary pre-signed URLs cannot be persisted for background extraction.".into(),
                    });
                }
                Ok(Self::Http {
                    url: parsed.to_string(),
                    account_id: account_id.clone(),
                    allow_loopback_for_testing: *allow_loopback_for_testing,
                })
            }
        }
    }

    pub fn to_remote_target(&self) -> Result<RemoteFileTarget, ArchiveError> {
        match self {
            Self::Cloud {
                account_id,
                provider_id,
                remote_name,
                path,
                item_id,
                known_size,
                known_modified,
            } => Ok(RemoteFileTarget::Cloud {
                account_id: account_id.clone(),
                provider_id: provider_id.clone(),
                remote_name: remote_name.clone(),
                path: path.clone(),
                item_id: item_id.clone(),
                known_size: *known_size,
                known_modified: *known_modified,
            }),
            Self::ICloud {
                account_id,
                root_dir,
                relative_path,
                known_size,
                known_modified,
            } => Ok(RemoteFileTarget::ICloud {
                account_id: account_id.clone(),
                root_dir: PathBuf::from(root_dir),
                relative_path: relative_path.clone(),
                known_size: *known_size,
                known_modified: *known_modified,
            }),
            Self::Local {
                path,
                account_id,
                known_size,
                known_modified,
            } => Ok(RemoteFileTarget::Local {
                path: PathBuf::from(path),
                account_id: account_id.clone(),
                known_size: *known_size,
                known_modified: *known_modified,
            }),
            Self::Http {
                url,
                account_id,
                allow_loopback_for_testing,
            } => Ok(RemoteFileTarget::Http {
                url: url.clone(),
                account_id: account_id.clone(),
                headers: Vec::new(),
                allow_loopback_for_testing: *allow_loopback_for_testing,
            }),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ArchiveExtractionPlan {
    pub job_id: Uuid,
    pub archive_name: String,
    pub archive_parent_path: String,
    pub target_descriptor: PersistedArchiveTargetDescriptor,
    pub version_token: RemoteVersionToken,
    pub file_size: u64,
    pub encoding: ArchiveFilenameEncoding,
    pub comment: String,
    pub central_directory_offset: u64,
    pub central_directory_size: u64,
    pub is_zip64: bool,
    pub entries: Vec<ArchiveEntry>,
    pub total_compressed_bytes: u64,
    pub total_uncompressed_bytes: u64,
    pub allow_overwrite: bool,
}

impl ArchiveExtractionPlan {
    pub fn make(
        job_id: Uuid,
        index: &ArchiveIndex,
        entries: Vec<ArchiveEntry>,
        target: &RemoteFileTarget,
        archive_parent_path: impl Into<String>,
        allow_overwrite: bool,
    ) -> Result<Self, ArchiveError> {
        let descriptor = PersistedArchiveTargetDescriptor::from_target_sanitized(target)?;
        let total_compressed_bytes = entries
            .iter()
            .filter(|e| !e.is_directory)
            .fold(0u64, |acc, e| acc.saturating_add(e.compressed_size));
        let total_uncompressed_bytes = entries
            .iter()
            .filter(|e| !e.is_directory)
            .fold(0u64, |acc, e| acc.saturating_add(e.uncompressed_size));
        Ok(Self {
            job_id,
            archive_name: index.archive_name.clone(),
            archive_parent_path: archive_parent_path.into(),
            target_descriptor: descriptor,
            version_token: index.version_token.clone(),
            file_size: index.file_size,
            encoding: index.encoding,
            comment: index.comment.clone(),
            central_directory_offset: index.central_directory_offset,
            central_directory_size: index.central_directory_size,
            is_zip64: index.is_zip64,
            entries,
            total_compressed_bytes,
            total_uncompressed_bytes,
            allow_overwrite,
        })
    }

    pub fn file_entries(&self) -> Vec<&ArchiveEntry> {
        self.entries.iter().filter(|e| !e.is_directory).collect()
    }

    pub fn to_archive_index(&self) -> ArchiveIndex {
        ArchiveIndex::new(
            super::models::ArchiveFormat::Zip,
            self.archive_name.clone(),
            self.file_size,
            self.is_zip64,
            self.version_token.clone(),
            self.encoding,
            self.comment.clone(),
            self.central_directory_offset,
            self.central_directory_size,
            self.entries.clone(),
        )
    }
}

#[derive(Debug, Clone)]
pub struct ArchiveExtractionPlanStore {
    root_dir: PathBuf,
}

impl ArchiveExtractionPlanStore {
    pub fn new(base_dir: impl AsRef<Path>) -> Self {
        Self {
            root_dir: base_dir.as_ref().join("archive-extractions"),
        }
    }

    fn plan_path(&self, job_id: Uuid) -> PathBuf {
        self.root_dir.join(format!("{job_id}.json"))
    }

    pub fn save(&self, plan: &ArchiveExtractionPlan) -> std::io::Result<()> {
        fs::create_dir_all(&self.root_dir)?;
        let path = self.plan_path(plan.job_id);
        let tmp = self.root_dir.join(format!(".tmp-{}.json", Uuid::new_v4()));
        let data = serde_json::to_vec(plan)
            .map_err(|e| std::io::Error::new(std::io::ErrorKind::InvalidData, e))?;
        fs::write(&tmp, data)?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = fs::set_permissions(&tmp, fs::Permissions::from_mode(0o600));
        }
        if path.exists() {
            let _ = fs::remove_file(&path);
        }
        fs::rename(tmp, path)
    }

    pub fn load(&self, job_id: Uuid) -> Option<ArchiveExtractionPlan> {
        let data = fs::read(self.plan_path(job_id)).ok()?;
        serde_json::from_slice(&data).ok()
    }

    pub fn has_plan(&self, job_id: Uuid) -> bool {
        self.plan_path(job_id).exists()
    }

    pub fn remove(&self, job_id: Uuid) {
        let _ = fs::remove_file(self.plan_path(job_id));
    }
}
