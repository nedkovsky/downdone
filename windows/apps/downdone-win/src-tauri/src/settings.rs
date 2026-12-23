use downdone_core::models::download_job::TorrentSettings;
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
pub enum Language {
    #[default]
    #[serde(rename = "system")]
    System,
    #[serde(rename = "en")]
    En,
    #[serde(rename = "ru")]
    Ru,
    #[serde(rename = "zh-Hans")]
    ZhHans,
    #[serde(rename = "zh-Hant")]
    ZhHant,
    #[serde(rename = "es")]
    Es,
    #[serde(rename = "de")]
    De,
    #[serde(rename = "fr")]
    Fr,
    #[serde(rename = "ja")]
    Ja,
    #[serde(rename = "ko")]
    Ko,
    #[serde(rename = "pt-BR")]
    PtBr,
    #[serde(rename = "it")]
    It,
    #[serde(rename = "tr")]
    Tr,
    #[serde(rename = "pl")]
    Pl,
    #[serde(rename = "uk")]
    Uk,
    #[serde(rename = "nl")]
    Nl,
    #[serde(rename = "id")]
    Id,
    #[serde(rename = "vi")]
    Vi,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "lowercase")]
pub enum OverwriteBehavior {
    #[default]
    Ask,
    Skip,
    Replace,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum CloseBehavior {
    #[default]
    Ask,
    MinimizeToTray,
    Quit,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct P2pConnectivitySettings {
    pub enable_ice_tcp: bool,
    pub enable_extra_stun_servers: bool,
    pub enable_port_mapping: bool,
    pub enable_ipv6: bool,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct AppSettings {
    pub theme_preference: ThemePreference,
    pub language: Language,
    pub default_download_dir: Option<String>,
    pub max_concurrent_downloads: usize,
    pub overwrite_behavior: OverwriteBehavior,
    #[serde(default)]
    pub close_behavior: CloseBehavior,
    pub prevent_sleep: bool,
    #[serde(default)]
    pub quit_after_downloads: bool,
    pub automatically_check_for_updates: bool,
    pub lan_receiving_enabled: bool,
    pub lan_device_id: Option<String>,
    #[serde(default)]
    pub lan_device_name: Option<String>,
    #[serde(default)]
    pub torrent_settings: TorrentSettings,
    #[serde(default)]
    pub p2p_connectivity: P2pConnectivitySettings,
    #[serde(default)]
    pub torrent_notice_accepted: bool,
    #[serde(default)]
    pub torrent_association_prompt_dismissed: bool,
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
            close_behavior: CloseBehavior::Ask,
            prevent_sleep: true,
            quit_after_downloads: false,
            automatically_check_for_updates: true,
            lan_receiving_enabled: false,
            lan_device_id: None,
            lan_device_name: None,
            torrent_settings: TorrentSettings::default(),
            p2p_connectivity: P2pConnectivitySettings::default(),
            torrent_notice_accepted: false,
            torrent_association_prompt_dismissed: false,
            custom_component_paths: BTreeMap::new(),
        }
    }
}

impl AppSettings {
    pub fn clamp(&mut self) {
        self.max_concurrent_downloads = self.max_concurrent_downloads.clamp(1, 8);
        self.torrent_settings.max_concurrent_torrents =
            self.torrent_settings.max_concurrent_torrents.clamp(1, 8);
        if !self.torrent_settings.seed_ratio_limit.is_finite()
            || self.torrent_settings.seed_ratio_limit < 0.0
        {
            self.torrent_settings.seed_ratio_limit = 0.0;
        } else if self.torrent_settings.seed_ratio_limit > 100.0 {
            self.torrent_settings.seed_ratio_limit = 100.0;
        }
        if let Some(ref name) = self.lan_device_name {
            let trimmed = name.trim();
            if trimmed.is_empty() {
                self.lan_device_name = None;
            } else if trimmed.len() != name.len() {
                self.lan_device_name = Some(trimmed.to_string());
            }
        }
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

    #[test]
    fn legacy_settings_preserve_defaults_for_new_fields_and_roundtrip() {
        let dir = tempfile::tempdir().unwrap();
        fs::write(
            dir.path().join("settings.json"),
            br#"{"themePreference":"dark","maxConcurrentDownloads":3}"#,
        )
        .unwrap();
        let store = AppSettingsStore::new(dir.path());
        let mut settings = store.load();
        assert_eq!(settings.lan_device_name, None);
        assert_eq!(settings.torrent_settings, TorrentSettings::default());
        assert!(!settings.torrent_notice_accepted);

        settings.lan_device_name = Some("  Studio PC  ".into());
        settings.torrent_settings.max_concurrent_torrents = 99;
        settings.torrent_settings.seed_ratio_limit = 2.5;
        settings.torrent_notice_accepted = true;
        store.save(&settings).unwrap();

        let reloaded = store.load();
        assert_eq!(reloaded.lan_device_name.as_deref(), Some("Studio PC"));
        assert_eq!(reloaded.torrent_settings.max_concurrent_torrents, 8);
        assert_eq!(reloaded.torrent_settings.seed_ratio_limit, 2.5);
        assert!(reloaded.torrent_notice_accepted);
        assert!(!reloaded.torrent_association_prompt_dismissed);
    }

    #[test]
    fn all_17_languages_and_system_roundtrip_exact_bcp47_tags() {
        let expected = [
            (Language::System, "system"),
            (Language::En, "en"),
            (Language::Ru, "ru"),
            (Language::ZhHans, "zh-Hans"),
            (Language::ZhHant, "zh-Hant"),
            (Language::Es, "es"),
            (Language::De, "de"),
            (Language::Fr, "fr"),
            (Language::Ja, "ja"),
            (Language::Ko, "ko"),
            (Language::PtBr, "pt-BR"),
            (Language::It, "it"),
            (Language::Tr, "tr"),
            (Language::Pl, "pl"),
            (Language::Uk, "uk"),
            (Language::Nl, "nl"),
            (Language::Id, "id"),
            (Language::Vi, "vi"),
        ];
        assert_eq!(expected.len(), 18);
        for (variant, tag) in expected {
            let serialized = serde_json::to_string(&variant).unwrap();
            assert_eq!(serialized, format!("\"{tag}\""));
            let deserialized: Language = serde_json::from_str(&serialized).unwrap();
            assert_eq!(deserialized, variant);
        }
    }

    #[test]
    fn torrent_association_prompt_dismissed_defaults_false_and_roundtrips() {
        let dir = tempfile::tempdir().unwrap();
        fs::write(dir.path().join("settings.json"), br#"{"language":"pt-BR"}"#).unwrap();
        let store = AppSettingsStore::new(dir.path());
        let mut settings = store.load();
        assert_eq!(settings.language, Language::PtBr);
        assert!(!settings.torrent_association_prompt_dismissed);

        settings.torrent_association_prompt_dismissed = true;
        store.save(&settings).unwrap();
        let raw = fs::read_to_string(dir.path().join("settings.json")).unwrap();
        assert!(raw.contains("\"torrentAssociationPromptDismissed\": true"));
        assert!(store.load().torrent_association_prompt_dismissed);
    }

    #[test]
    fn close_behavior_defaults_to_ask_and_roundtrips_all_variants() {
        assert_eq!(CloseBehavior::default(), CloseBehavior::Ask);
        assert_eq!(AppSettings::default().close_behavior, CloseBehavior::Ask);

        let dir = tempfile::tempdir().unwrap();
        fs::write(dir.path().join("settings.json"), br#"{"language":"en"}"#).unwrap();
        let store = AppSettingsStore::new(dir.path());
        let mut settings = store.load();
        assert_eq!(settings.close_behavior, CloseBehavior::Ask);

        for (variant, expected_json) in [
            (CloseBehavior::Ask, "\"ask\""),
            (CloseBehavior::MinimizeToTray, "\"minimizeToTray\""),
            (CloseBehavior::Quit, "\"quit\""),
        ] {
            let serialized = serde_json::to_string(&variant).unwrap();
            assert_eq!(serialized, expected_json);
            let deserialized: CloseBehavior = serde_json::from_str(&serialized).unwrap();
            assert_eq!(deserialized, variant);

            settings.close_behavior = variant;
            store.save(&settings).unwrap();
            let raw = fs::read_to_string(dir.path().join("settings.json")).unwrap();
            assert!(raw.contains(&format!("\"closeBehavior\": {expected_json}")));
            assert_eq!(store.load().close_behavior, variant);
        }
    }

    #[test]
    fn quit_after_downloads_defaults_false_and_roundtrips() {
        assert!(!AppSettings::default().quit_after_downloads);

        let dir = tempfile::tempdir().unwrap();
        fs::write(dir.path().join("settings.json"), br#"{"language":"en"}"#).unwrap();
        let store = AppSettingsStore::new(dir.path());
        let mut settings = store.load();
        assert!(!settings.quit_after_downloads);

        settings.quit_after_downloads = true;
        store.save(&settings).unwrap();
        let raw = fs::read_to_string(dir.path().join("settings.json")).unwrap();
        assert!(raw.contains("\"quitAfterDownloads\": true"));
        assert!(store.load().quit_after_downloads);
    }
}
