use serde::{Deserialize, Serialize};
use std::{
    collections::BTreeMap,
    fs::{self, OpenOptions},
    io::{self, Write},
    path::{Path, PathBuf},
};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "lowercase")]
pub enum ThemePreference {
    #[default]
    System,
    Light,
    Dark,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "lowercase")]
pub enum Language {
    #[default]
    System,
    En,
    Ru,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "lowercase")]
pub enum OverwriteBehavior {
    #[default]
    Ask,
    Skip,
    Replace,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct AppSettings {
    pub theme_preference: ThemePreference,
    pub language: Language,
    pub default_download_dir: Option<String>,
    pub max_concurrent_downloads: usize,
    pub overwrite_behavior: OverwriteBehavior,
    pub prevent_sleep: bool,
    pub automatically_check_for_updates: bool,
    pub lan_receiving_enabled: bool,
    pub lan_device_id: Option<String>,
    pub custom_component_paths: BTreeMap<String, String>,
}

impl Default for AppSettings {
    fn default() -> Self {
        Self {
            theme_preference: ThemePreference::System,
            language: Language::System,
            default_download_dir: None,
            max_concurrent_downloads: 1,
            overwrite_behavior: OverwriteBehavior::Ask,
            prevent_sleep: true,
            automatically_check_for_updates: true,
            lan_receiving_enabled: false,
            lan_device_id: None,
            custom_component_paths: BTreeMap::new(),
        }
    }
}

impl AppSettings {
    pub fn clamp(&mut self) {
        self.max_concurrent_downloads = self.max_concurrent_downloads.clamp(1, 8);
    }

    pub fn effective_download_dir(&self) -> PathBuf {
        if let Some(path) = self
            .default_download_dir
            .as_deref()
            .filter(|p| !p.is_empty())
        {
            return PathBuf::from(path);
        }
        let home = if cfg!(windows) { "USERPROFILE" } else { "HOME" };
        std::env::var_os(home)
            .filter(|p| !p.is_empty())
            .map(PathBuf::from)
            .unwrap_or_else(std::env::temp_dir)
            .join("Downloads")
    }
}

pub struct AppSettingsStore {
    path: PathBuf,
}

impl AppSettingsStore {
    pub fn new(data_dir: impl AsRef<Path>) -> Self {
        Self {
            path: data_dir.as_ref().join("settings.json"),
        }
    }

    pub fn load(&self) -> AppSettings {
        let mut settings: AppSettings = fs::read(&self.path)
            .ok()
            .and_then(|bytes| serde_json::from_slice(&bytes).ok())
            .unwrap_or_default();
        settings.clamp();
        settings
    }

    pub fn save(&self, settings: &AppSettings) -> io::Result<()> {
        let parent = self.path.parent().ok_or_else(|| {
            io::Error::new(io::ErrorKind::InvalidInput, "missing settings directory")
        })?;
        fs::create_dir_all(parent)?;
        let mut settings = settings.clone();
        settings.clamp();
        let value = serde_json::to_value(settings).map_err(io::Error::other)?;
        let bytes = serde_json::to_vec_pretty(&value).map_err(io::Error::other)?;
        let temp = parent.join(format!(".settings-{}.tmp", uuid::Uuid::new_v4()));
        let result = (|| {
            let mut file = OpenOptions::new()
                .write(true)
                .create_new(true)
                .open(&temp)?;
            file.write_all(&bytes)?;
            file.sync_all()?;
            drop(file);
            replace_file(&temp, &self.path)?;
            #[cfg(unix)]
            fs::File::open(parent)?.sync_all()?;
            Ok(())
        })();
        if result.is_err() {
            let _ = fs::remove_file(temp);
        }
        result
    }
}

#[cfg(not(windows))]
fn replace_file(from: &Path, to: &Path) -> io::Result<()> {
    fs::rename(from, to)
}

#[cfg(windows)]
fn replace_file(from: &Path, to: &Path) -> io::Result<()> {
    use std::os::windows::ffi::OsStrExt;
    use windows_sys::Win32::Storage::FileSystem::{
        MoveFileExW, MOVEFILE_REPLACE_EXISTING, MOVEFILE_WRITE_THROUGH,
    };
    let from: Vec<u16> = from.as_os_str().encode_wide().chain(Some(0)).collect();
    let to: Vec<u16> = to.as_os_str().encode_wide().chain(Some(0)).collect();
    // SAFETY: both buffers are valid NUL-terminated paths for the duration of the call.
    if unsafe {
        MoveFileExW(
            from.as_ptr(),
            to.as_ptr(),
            MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH,
        )
    } == 0
    {
        Err(io::Error::last_os_error())
    } else {
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn persistence_clamping_and_corrupt_recovery() {
        let dir = tempfile::tempdir().unwrap();
        let store = AppSettingsStore::new(dir.path());
        assert_eq!(store.load(), AppSettings::default());
        let mut settings = AppSettings {
            max_concurrent_downloads: 100,
            ..Default::default()
        };
        store.save(&settings).unwrap();
        assert_eq!(store.load().max_concurrent_downloads, 8);
        settings.max_concurrent_downloads = 0;
        store.save(&settings).unwrap();
        assert_eq!(store.load().max_concurrent_downloads, 1);
        fs::write(dir.path().join("settings.json"), b"{").unwrap();
        assert_eq!(store.load(), AppSettings::default());
    }

    #[test]
    fn legacy_settings_enable_updates_and_opt_out_persists() {
        let dir = tempfile::tempdir().unwrap();
        fs::write(dir.path().join("settings.json"), br#"{"language":"en","defaultDownloadDir":"custom"}"#).unwrap();
        let store = AppSettingsStore::new(dir.path());
        let mut settings = store.load();
        assert!(settings.automatically_check_for_updates);
        assert_eq!(settings.default_download_dir.as_deref(), Some("custom"));
        settings.automatically_check_for_updates = false;
        store.save(&settings).unwrap();
        assert!(!store.load().automatically_check_for_updates);
        assert_eq!(store.load().default_download_dir, settings.default_download_dir);
    }

    #[test]
    fn effective_directory_prefers_custom_path() {
        let settings = AppSettings {
            default_download_dir: Some("custom".into()),
            ..Default::default()
        };
        assert_eq!(settings.effective_download_dir(), PathBuf::from("custom"));
        assert!(AppSettings::default()
            .effective_download_dir()
            .ends_with("Downloads"));
    }
}
