use base64::{engine::general_purpose::STANDARD, Engine};
use ring::signature::{UnparsedPublicKey, ED25519};
use serde::{Deserialize, Serialize};
use std::{
    collections::HashMap,
    fs,
    path::{Path, PathBuf},
    time::{SystemTime, UNIX_EPOCH},
};

pub const MANIFEST_URL: &str =
    "https://github.com/nedkovsky/downdone/releases/download/components-manifest/components-manifest.json";
pub const SIGNATURE_URL: &str =
    "https://github.com/nedkovsky/downdone/releases/download/components-manifest/components-manifest.json.sig";
pub const PUBLIC_KEY_B64: &str = "HGmaOWmur8eYfHwmWUHesLdf/6luBF92cTuHYpHCHV0=";
pub const DOMAIN_PREFIX: &[u8] = b"DownDone-Components-Manifest-v1\n";
pub const PLATFORM_KEY: &str = "windows-x64";
pub const MAX_MANIFEST_BYTES: u64 = 256 * 1024;
pub const MAX_SIGNATURE_BYTES: u64 = 1024;
pub const MAX_COMPONENT_SIZE_LIMIT: u64 = 300 * 1024 * 1024;
pub const CHECK_INTERVAL_MS: u64 = 24 * 60 * 60 * 1000;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ComponentManifestEntry {
    pub version: String,
    pub url: String,
    pub archive_sha256: String,
    pub binary_sha256: Option<String>,
    pub archive_member: Option<String>,
    pub size_limit: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ComponentsManifest {
    pub schema_version: u32,
    pub revision: u64,
    pub published_at: String,
    pub platforms: HashMap<String, HashMap<String, ComponentManifestEntry>>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ComponentUpdateOfferDto {
    pub id: String,
    pub current_version: Option<String>,
    pub available_version: String,
    pub source: String,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ComponentUpdatesCheckDto {
    pub checked: bool,
    pub offers: Vec<ComponentUpdateOfferDto>,
    pub error: Option<String>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ManifestCheckState {
    pub last_revision: u64,
    pub last_checked_at_ms: u64,
}

impl ManifestCheckState {
    pub fn state_path(data_dir: &Path) -> PathBuf {
        data_dir.join("components-manifest-state.json")
    }

    pub fn load(data_dir: &Path) -> Self {
        fs::read(Self::state_path(data_dir))
            .ok()
            .and_then(|bytes| serde_json::from_slice(&bytes).ok())
            .unwrap_or_default()
    }

    pub fn save(&self, data_dir: &Path) {
        let path = Self::state_path(data_dir);
        if let Ok(bytes) = serde_json::to_vec_pretty(self) {
            let _ = fs::write(path, bytes);
        }
    }

    pub fn is_due(&self, now_ms: u64) -> bool {
        self.last_checked_at_ms == 0 || now_ms.saturating_sub(self.last_checked_at_ms) >= CHECK_INTERVAL_MS
    }
}

pub fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as u64
}

fn is_hex64(value: &str) -> bool {
    value.len() == 64 && value.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
}

pub fn validate_entry(entry: &ComponentManifestEntry) -> Result<(), String> {
    let trimmed = entry.version.trim();
    if trimmed.is_empty() || trimmed.len() > 64 {
        return Err("Invalid component version in manifest".into());
    }
    let parsed = reqwest::Url::parse(&entry.url).map_err(|_| "Invalid component URL in manifest")?;
    if !super::allowed(&parsed) {
        return Err("Untrusted component URL in manifest".into());
    }
    if !is_hex64(&entry.archive_sha256) {
        return Err("Invalid archive SHA-256 in manifest".into());
    }
    if let Some(bin_sha) = &entry.binary_sha256 {
        if !is_hex64(bin_sha) {
            return Err("Invalid binary SHA-256 in manifest".into());
        }
    }
    if let Some(member) = &entry.archive_member {
        if member.is_empty()
            || member.starts_with('/')
            || member.contains('\\')
            || member.split('/').any(|p| p == "..")
        {
            return Err("Invalid archive member in manifest".into());
        }
    }
    if entry.size_limit < 1024 || entry.size_limit > MAX_COMPONENT_SIZE_LIMIT {
        return Err("Invalid size limit in manifest".into());
    }
    Ok(())
}

pub fn verify_and_decode(
    manifest_bytes: &[u8],
    signature_b64: &str,
    public_key_b64: &str,
    minimum_revision: u64,
) -> Result<ComponentsManifest, String> {
    if manifest_bytes.is_empty() || manifest_bytes.len() as u64 > MAX_MANIFEST_BYTES {
        return Err("Component manifest size is invalid".into());
    }
    let pub_bytes = STANDARD
        .decode(public_key_b64.trim())
        .map_err(|_| "Invalid public key")?;
    if pub_bytes.len() != 32 {
        return Err("Public key must be 32 bytes".into());
    }
    let sig_bytes = STANDARD
        .decode(signature_b64.trim())
        .map_err(|_| "Invalid manifest signature encoding")?;
    if sig_bytes.len() != 64 {
        return Err("Manifest signature must be 64 bytes".into());
    }
    let mut payload = Vec::with_capacity(DOMAIN_PREFIX.len() + manifest_bytes.len());
    payload.extend_from_slice(DOMAIN_PREFIX);
    payload.extend_from_slice(manifest_bytes);
    UnparsedPublicKey::new(&ED25519, &pub_bytes)
        .verify(&payload, &sig_bytes)
        .map_err(|_| "Component manifest Ed25519 signature verification failed".to_owned())?;

    let manifest: ComponentsManifest =
        serde_json::from_slice(manifest_bytes).map_err(|_| "Component manifest JSON is invalid")?;
    if manifest.schema_version != 1
        || manifest.revision < 1
        || manifest.published_at.trim().is_empty()
    {
        return Err("Unsupported component manifest metadata".into());
    }
    if manifest.revision < minimum_revision {
        return Err("Ignored outdated component manifest revision".into());
    }
    let platform = manifest
        .platforms
        .get(PLATFORM_KEY)
        .ok_or("Component manifest missing windows-x64 platform")?;
    for entry in platform.values() {
        validate_entry(entry)?;
    }
    Ok(manifest)
}

pub fn is_newer_version(installed: &str, candidate: &str) -> bool {
    let parse = |raw: &str| -> Vec<u64> {
        let mut parts = Vec::new();
        let mut cur = String::new();
        for ch in raw.chars() {
            if ch.is_ascii_digit() {
                cur.push(ch);
            } else if !cur.is_empty() {
                if let Ok(v) = cur.parse::<u64>() {
                    parts.push(v);
                }
                cur.clear();
            }
        }
        if !cur.is_empty() {
            if let Ok(v) = cur.parse::<u64>() {
                parts.push(v);
            }
        }
        if parts.is_empty() {
            vec![0]
        } else {
            parts
        }
    };
    let a = parse(installed);
    let b = parse(candidate);
    let len = a.len().max(b.len());
    for i in 0..len {
        let av = a.get(i).copied().unwrap_or(0);
        let bv = b.get(i).copied().unwrap_or(0);
        if bv != av {
            return bv > av;
        }
    }
    false
}

#[cfg(test)]
mod tests {
    use super::*;
    use ring::signature::{Ed25519KeyPair, KeyPair};

    #[test]
    fn verifies_signed_manifest_and_blocks_tampering_and_rollback() {
        let seed = [0x42u8; 32];
        let key_pair = Ed25519KeyPair::from_seed_unchecked(&seed).unwrap();
        let pub_b64 = STANDARD.encode(key_pair.public_key().as_ref());
        let manifest_json = br#"{
          "schemaVersion": 1,
          "revision": 3,
          "publishedAt": "2026-12-07T00:00:00Z",
          "platforms": {
            "windows-x64": {
              "rclone": {
                "version": "1.77.0",
                "url": "https://downloads.rclone.org/v1.77.0/rclone-v1.77.0-windows-amd64.zip",
                "archiveSha256": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
                "binarySha256": null,
                "archiveMember": "rclone.exe",
                "sizeLimit": 100663296
              }
            }
          }
        }"#;
        let mut signed = Vec::from(DOMAIN_PREFIX);
        signed.extend_from_slice(manifest_json);
        let sig_b64 = STANDARD.encode(key_pair.sign(&signed).as_ref());

        let decoded = verify_and_decode(manifest_json, &sig_b64, &pub_b64, 1).unwrap();
        assert_eq!(decoded.revision, 3);
        assert_eq!(decoded.platforms["windows-x64"]["rclone"].version, "1.77.0");

        // Rollback rejected
        assert!(verify_and_decode(manifest_json, &sig_b64, &pub_b64, 4).is_err());

        // Tampered payload rejected
        let mut tampered = manifest_json.to_vec();
        tampered[10] ^= 0x01;
        assert!(verify_and_decode(&tampered, &sig_b64, &pub_b64, 1).is_err());
    }

    #[test]
    fn compares_semver_and_calendar_versions() {
        assert!(is_newer_version("1.76.0", "1.77.0"));
        assert!(is_newer_version("8.0", "9.1"));
        assert!(is_newer_version("2026.11.23", "2026.12.01"));
        assert!(!is_newer_version("1.77.0", "1.76.0"));
        assert!(!is_newer_version("1.76.0", "1.76.0"));
    }
}
