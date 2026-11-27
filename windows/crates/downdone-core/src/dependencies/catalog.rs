use serde::{Deserialize, Serialize};
use std::{collections::HashMap, fs, io, path::Path};

pub const TORRENT_ENGINE_ID: &str = "torrent-engine";
pub type DependencyComponentId = String;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DependencyDescriptor {
    pub id: DependencyComponentId,
    pub display_name: String,
    pub executable_name: String,
    pub bundled_relative_path: String,
    pub pinned_version: String,
    pub bundled_sha256: Option<String>,
    pub version_args: Vec<String>,
    pub version_output_needle: String,
    pub user_path_key: String,
    pub purpose: String,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DependencyManifest {
    pub schema_version: u32,
    pub components: HashMap<String, ManifestComponent>,
}
#[derive(Debug, Clone, Deserialize)]
pub struct ManifestComponent {
    #[serde(rename = "binarySHA256")]
    pub binary_sha256: Option<String>,
    pub version: Option<String>,
}

#[derive(Debug, Clone)]
pub struct DependencyCatalog {
    pub descriptors: Vec<DependencyDescriptor>,
}
impl Default for DependencyCatalog {
    fn default() -> Self {
        let entries = [
            (
                "rclone",
                "rclone",
                "rclone.exe",
                "1.76.0",
                "--version",
                "rclone v",
                "rcloneCustomPath",
                "Cloud storage transfers (rclone).",
            ),
            (
                "aria2",
                "aria2",
                "aria2c.exe",
                "1.37.0",
                "--version",
                "aria2 version",
                "aria2CustomPath",
                "HTTP & BitTorrent downloads (aria2).",
            ),
            (
                "yt-dlp",
                "yt-dlp",
                "yt-dlp.exe",
                "2026.11.23",
                "--version",
                "2026.11.23",
                "ytDlpCustomPath",
                "Video and audio downloads (yt-dlp).",
            ),
            (
                "ffmpeg",
                "FFmpeg",
                "ffmpeg.exe",
                "8.0",
                "-version",
                "ffmpeg version",
                "ffmpegCustomPath",
                "Media muxing and conversion (FFmpeg).",
            ),
            (
                "ffprobe",
                "FFprobe",
                "ffprobe.exe",
                "8.0",
                "-version",
                "ffprobe version",
                "ffprobeCustomPath",
                "Media stream verification (FFprobe).",
            ),
            (
                "quickjs",
                "QuickJS",
                "qjs.exe",
                "0.18.0",
                "--help",
                "QuickJS",
                "quickJSCustomPath",
                "JavaScript runtime for yt-dlp (QuickJS).",
            ),
        ];
        Self {
            descriptors: entries
                .into_iter()
                .map(
                    |(id, name, exe, version, arg, needle, key, purpose)| DependencyDescriptor {
                        id: id.into(),
                        display_name: name.into(),
                        executable_name: exe.into(),
                        bundled_relative_path: format!("helpers/{exe}"),
                        pinned_version: version.into(),
                        bundled_sha256: None,
                        version_args: vec![arg.into()],
                        version_output_needle: needle.into(),
                        user_path_key: key.into(),
                        purpose: purpose.into(),
                    },
                )
                .collect(),
        }
    }
}
impl DependencyCatalog {
    pub fn component_ids(&self) -> Vec<String> {
        self.descriptors.iter().map(|d| d.id.clone()).collect()
    }
    pub fn apply_manifest(&mut self, manifest: &DependencyManifest) -> Result<(), String> {
        if manifest.schema_version != 1 {
            return Err(format!(
                "Unsupported manifest schema version: {}",
                manifest.schema_version
            ));
        }
        for desc in &mut self.descriptors {
            if let Some(entry) = manifest.components.get(&desc.id) {
                desc.bundled_sha256.clone_from(&entry.binary_sha256);
                if let Some(version) = &entry.version {
                    desc.pinned_version.clone_from(version);
                }
            }
        }
        Ok(())
    }
    pub fn load_manifest(&mut self, path: &Path) -> io::Result<()> {
        let manifest: DependencyManifest = serde_json::from_slice(&fs::read(path)?)
            .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e))?;
        self.apply_manifest(&manifest)
            .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e))
    }
}
