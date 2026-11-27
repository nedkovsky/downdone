use super::{
    catalog::{DependencyCatalog, DependencyDescriptor},
    pe::{inspect_pe_file, is_compatible, HostArch},
    version::{compare_versions, first_semantic_version},
};
use crate::platform::{DependencyLocating, ProcessRunning};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    cmp::Ordering,
    collections::HashMap,
    fs::{self, File},
    io::Read,
    path::{Path, PathBuf},
    sync::{Arc, Mutex, RwLock},
    time::Duration,
};

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum DependencyComponentSource {
    Bundled,
    VerifiedUpdate,
    User,
    System,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum DependencyValidationState {
    Ready,
    Warning(String),
    Failed(String),
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ComponentStatus {
    pub id: String,
    pub display_name: String,
    pub version: Option<String>,
    pub path: Option<PathBuf>,
    pub architecture: Option<String>,
    pub source: Option<DependencyComponentSource>,
    pub is_available: bool,
    pub state: DependencyValidationState,
    pub integrity_verified: bool,
    pub message: Option<String>,
}
#[derive(Debug, Clone)]
pub struct VerifiedUpdateCandidate {
    pub path: PathBuf,
    pub version: String,
    pub sha256: String,
    pub max_binary_size: u64,
}
pub trait UserPathStore: Send + Sync {
    fn get(&self, key: &str) -> Option<PathBuf>;
    fn set(&self, key: &str, path: Option<PathBuf>);
}
#[derive(Default)]
pub struct InMemoryUserPathStore {
    paths: RwLock<HashMap<String, PathBuf>>,
}
impl UserPathStore for InMemoryUserPathStore {
    fn get(&self, key: &str) -> Option<PathBuf> {
        self.paths.read().ok()?.get(key).cloned()
    }
    fn set(&self, key: &str, path: Option<PathBuf>) {
        if let Ok(mut paths) = self.paths.write() {
            if let Some(path) = path {
                paths.insert(key.into(), path);
            } else {
                paths.remove(key);
            }
        }
    }
}
pub struct DependencyManager {
    pub descriptors: Vec<DependencyDescriptor>,
    pub app_dir: PathBuf,
    pub host_arch: HostArch,
    pub process_runner: Arc<dyn ProcessRunning>,
    pub locator: Arc<dyn DependencyLocating>,
    pub user_paths: Arc<dyn UserPathStore>,
    pub verified_update: Option<VerifiedUpdateCandidate>,
    outcomes: Mutex<HashMap<String, ComponentStatus>>,
    in_flight: Mutex<HashMap<String, Arc<tokio::sync::Mutex<()>>>>,
}
impl DependencyManager {
    pub fn new(
        app_dir: PathBuf,
        host_arch: HostArch,
        process_runner: Arc<dyn ProcessRunning>,
        locator: Arc<dyn DependencyLocating>,
        user_paths: Arc<dyn UserPathStore>,
    ) -> Self {
        Self {
            descriptors: DependencyCatalog::default().descriptors,
            app_dir,
            host_arch,
            process_runner,
            locator,
            user_paths,
            verified_update: None,
            outcomes: Mutex::new(HashMap::new()),
            in_flight: Mutex::new(HashMap::new()),
        }
    }
    pub fn register(&mut self, descriptor: DependencyDescriptor) {
        if let Some(existing) = self.descriptors.iter_mut().find(|d| d.id == descriptor.id) {
            *existing = descriptor;
        } else {
            self.descriptors.push(descriptor);
        }
        if let Ok(mut outcomes) = self.outcomes.lock() {
            outcomes.clear();
        }
    }
    pub fn component_ids(&self) -> Vec<String> {
        let defaults = DependencyCatalog::default().component_ids();
        let mut result: Vec<String> = defaults
            .iter()
            .filter(|id| self.descriptors.iter().any(|d| &d.id == *id))
            .cloned()
            .collect();
        let mut extra: Vec<String> = self
            .descriptors
            .iter()
            .filter(|d| !defaults.contains(&d.id))
            .map(|d| d.id.clone())
            .collect();
        extra.sort();
        result.extend(extra);
        result
    }
    pub async fn validate_all(&self) -> Vec<ComponentStatus> {
        let mut results = Vec::new();
        for id in self.component_ids() {
            results.push(self.validate(&id).await);
        }
        results
    }
    pub async fn validate(&self, id: &str) -> ComponentStatus {
        let lock = match self.in_flight.lock() {
            Ok(mut locks) => locks
                .entry(id.to_owned())
                .or_insert_with(|| Arc::new(tokio::sync::Mutex::new(())))
                .clone(),
            Err(_) => Arc::new(tokio::sync::Mutex::new(())),
        };
        let _guard = lock.lock().await;
        let result = self.validate_inner(id).await;
        if let Ok(mut outcomes) = self.outcomes.lock() {
            outcomes.insert(id.to_owned(), result.clone());
        }
        result
    }
    async fn validate_inner(&self, id: &str) -> ComponentStatus {
        struct Candidate {
            path: PathBuf,
            source: DependencyComponentSource,
            hash: Option<String>,
            expected: Option<String>,
            max_size: Option<u64>,
        }
        let Some(desc) = self.descriptors.iter().find(|d| d.id == id) else {
            let msg = format!("Unknown component: {id}.");
            return ComponentStatus {
                id: id.into(),
                display_name: id.into(),
                version: None,
                path: None,
                architecture: None,
                source: None,
                is_available: false,
                state: DependencyValidationState::Failed(msg.clone()),
                integrity_verified: false,
                message: Some(msg),
            };
        };
        let mut candidates: Vec<Candidate> = Vec::new();
        if let Some(path) = self
            .user_paths
            .get(&desc.user_path_key)
            .filter(|p| !p.as_os_str().is_empty())
        {
            candidates.push(Candidate {
                path,
                source: DependencyComponentSource::User,
                hash: None,
                expected: None,
                max_size: None,
            });
        }
        if id == "yt-dlp" {
            if let Some(c) = &self.verified_update {
                if compare_versions(&c.version, &desc.pinned_version) == Ordering::Greater {
                    candidates.push(Candidate {
                        path: c.path.clone(),
                        source: DependencyComponentSource::VerifiedUpdate,
                        hash: Some(c.sha256.clone()),
                        expected: Some(c.version.clone()),
                        max_size: Some(c.max_binary_size),
                    });
                }
            }
        }
        candidates.push(Candidate {
            path: self.app_dir.join(&desc.bundled_relative_path),
            source: DependencyComponentSource::Bundled,
            hash: desc.bundled_sha256.clone(),
            expected: None,
            max_size: None,
        });
        candidates.extend(
            self.locator
                .system_candidate_paths(&desc.executable_name)
                .into_iter()
                .map(|path| Candidate {
                    path,
                    source: DependencyComponentSource::System,
                    hash: None,
                    expected: None,
                    max_size: None,
                }),
        );
        let mut notes = Vec::new();
        for c in candidates {
            match self
                .check_candidate(
                    desc,
                    &c.path,
                    &c.source,
                    c.hash.as_deref(),
                    c.expected.as_deref(),
                    c.max_size,
                )
                .await
            {
                Ok((version, arch, mut warnings)) => {
                    notes.append(&mut warnings);
                    let message = if notes.is_empty() {
                        None
                    } else {
                        Some(notes.join(" "))
                    };
                    let state = message.clone().map_or(
                        DependencyValidationState::Ready,
                        DependencyValidationState::Warning,
                    );
                    return ComponentStatus {
                        id: id.into(),
                        display_name: desc.display_name.clone(),
                        version,
                        path: Some(c.path),
                        architecture: Some(arch),
                        integrity_verified: matches!(
                            c.source,
                            DependencyComponentSource::Bundled
                                | DependencyComponentSource::VerifiedUpdate
                        ),
                        source: Some(c.source),
                        is_available: true,
                        state,
                        message,
                    };
                }
                Err(note) => notes.push(note),
            }
        }
        let last = notes.last().map_or("No candidate found.", String::as_str);
        let message = format!("{} {}", desc.purpose, last);
        ComponentStatus {
            id: id.into(),
            display_name: desc.display_name.clone(),
            version: None,
            path: None,
            architecture: None,
            source: None,
            is_available: false,
            state: DependencyValidationState::Failed(message.clone()),
            integrity_verified: false,
            message: Some(message),
        }
    }
    async fn check_candidate(
        &self,
        desc: &DependencyDescriptor,
        path: &Path,
        source: &DependencyComponentSource,
        hash: Option<&str>,
        expected: Option<&str>,
        max_size: Option<u64>,
    ) -> Result<(Option<String>, String, Vec<String>), String> {
        let metadata = if matches!(source, DependencyComponentSource::VerifiedUpdate) {
            fs::symlink_metadata(path)
        } else {
            fs::metadata(path)
        }
        .map_err(|_| format!("File not found: {}.", path.display()))?;
        if !metadata.is_file() {
            return Err(format!("Not a regular file: {}.", path.display()));
        }
        if let Some(max) = max_size {
            if metadata.len() == 0 || metadata.len() > max {
                return Err("Verified update file size is invalid.".into());
            }
        }
        if matches!(
            source,
            DependencyComponentSource::Bundled | DependencyComponentSource::VerifiedUpdate
        ) {
            let valid = hash.is_some_and(|h| sha256_file(path).is_ok_and(|actual| actual == h));
            if !valid {
                return Err(if matches!(source, DependencyComponentSource::Bundled) {
                    "Bundled file integrity check failed (SHA-256 mismatch)."
                } else {
                    "Verified update integrity check failed (SHA-256 mismatch)."
                }
                .into());
            }
        }
        let arches =
            inspect_pe_file(path).map_err(|_| "File is not a PE executable.".to_string())?;
        if arches.is_empty() {
            return Err("File is not a PE executable.".into());
        }
        let arch = is_compatible(self.host_arch, &arches)
            .ok_or_else(|| "File has an incompatible architecture.".to_string())?;
        let args = if expected.is_some() {
            vec!["--ignore-config".into(), "--version".into()]
        } else {
            desc.version_args.clone()
        };
        let output = self
            .process_runner
            .run(path, &args, Duration::from_secs(15), None, None)
            .await
            .map_err(|e| format!("Version probe failed: {e}"))?;
        if output.timed_out || output.exit_code != 0 {
            return Err("Version probe failed.".into());
        }
        let stdout = String::from_utf8_lossy(&output.stdout);
        let stderr = String::from_utf8_lossy(&output.stderr);
        let combined = format!("{stdout}\n{stderr}");
        if let Some(expected) = expected {
            if combined
                .lines()
                .find(|line| !line.trim().is_empty())
                .map(str::trim)
                != Some(expected)
            {
                return Err("Verified update version does not match.".into());
            }
        } else if !combined
            .to_lowercase()
            .contains(&desc.version_output_needle.to_lowercase())
        {
            return Err(format!("File does not behave like {}.", desc.display_name));
        }
        let version = expected
            .map(str::to_owned)
            .or_else(|| first_semantic_version(&combined));
        let mut warnings = Vec::new();
        if matches!(
            source,
            DependencyComponentSource::User | DependencyComponentSource::System
        ) {
            warnings.push("Using an external executable. Make sure you trust its source.".into());
        }
        if expected.is_none() {
            if let Some(v) = &version {
                let order = compare_versions(v, &desc.pinned_version);
                if order != Ordering::Equal {
                    warnings.push(format!(
                        "Version {v} is {} than bundled {}.",
                        if order == Ordering::Less {
                            "older"
                        } else {
                            "newer"
                        },
                        desc.pinned_version
                    ));
                }
            }
        }
        Ok((version, arch.as_str().into(), warnings))
    }
    pub fn sync_candidate_path(&self, id: &str) -> Option<PathBuf> {
        if let Ok(outcomes) = self.outcomes.lock() {
            if let Some(status) = outcomes.get(id) {
                return if status.is_available {
                    status.path.clone()
                } else {
                    None
                };
            }
        }
        let desc = self.descriptors.iter().find(|d| d.id == id)?;
        let paths = self
            .user_paths
            .get(&desc.user_path_key)
            .into_iter()
            .filter(|p| !p.as_os_str().is_empty())
            .chain(std::iter::once(
                self.app_dir.join(&desc.bundled_relative_path),
            ))
            .chain(self.locator.system_candidate_paths(&desc.executable_name));
        paths
            .into_iter()
            .find(|p| fs::metadata(p).is_ok_and(|m| m.is_file()))
    }
}
fn sha256_file(path: &Path) -> std::io::Result<String> {
    let mut file = File::open(path)?;
    let mut hasher = Sha256::new();
    let mut buf = [0; 16384];
    loop {
        let n = file.read(&mut buf)?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
    }
    Ok(format!("{:x}", hasher.finalize()))
}
