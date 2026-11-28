use async_trait::async_trait;
use downdone_core::{
    dependencies::*,
    platform::{
        DependencyLocating, PlatformError, ProcessOutputHandler, ProcessResult, ProcessRunning,
    },
};
use sha2::{Digest, Sha256};
use std::{
    collections::HashMap,
    fs,
    path::{Path, PathBuf},
    sync::{Arc, Mutex},
    time::Duration,
};
use tempfile::tempdir;

fn pe(machine: u16, dll: bool) -> Vec<u8> {
    let mut b = vec![0; 152];
    b[..2].copy_from_slice(b"MZ");
    b[60..64].copy_from_slice(&128u32.to_le_bytes());
    b[128..132].copy_from_slice(b"PE\0\0");
    b[132..134].copy_from_slice(&machine.to_le_bytes());
    b[150..152].copy_from_slice(&(if dll { 0x2002u16 } else { 2u16 }).to_le_bytes());
    b
}
fn hash(b: &[u8]) -> String {
    format!("{:x}", Sha256::digest(b))
}
#[derive(Default)]
struct Runner {
    calls: Mutex<Vec<PathBuf>>,
    output: Mutex<String>,
}
#[async_trait]
impl ProcessRunning for Runner {
    async fn run(
        &self,
        path: &Path,
        _: &[String],
        _: Duration,
        _: Option<&HashMap<String, String>>,
        _: Option<ProcessOutputHandler>,
    ) -> Result<ProcessResult, PlatformError> {
        self.calls.lock().unwrap().push(path.to_owned());
        Ok(ProcessResult {
            exit_code: 0,
            stdout: self.output.lock().unwrap().as_bytes().to_vec(),
            stderr: vec![],
            timed_out: false,
        })
    }
}
#[derive(Default)]
struct Locator(Vec<PathBuf>);
impl DependencyLocating for Locator {
    fn system_candidate_paths(&self, _: &str) -> Vec<PathBuf> {
        self.0.clone()
    }
}
fn setup(
    root: &Path,
) -> (
    DependencyManager,
    Arc<Runner>,
    Arc<InMemoryUserPathStore>,
    PathBuf,
) {
    let runner = Arc::new(Runner::default());
    *runner.output.lock().unwrap() = "rclone v1.76.0".into();
    let paths = Arc::new(InMemoryUserPathStore::default());
    let mut manager = DependencyManager::new(
        root.into(),
        HostArch::X86_64,
        runner.clone(),
        Arc::new(Locator::default()),
        paths.clone(),
    );
    let bytes = pe(0x8664, false);
    let path = root.join("helpers/rclone.exe");
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    fs::write(&path, &bytes).unwrap();
    manager.descriptors[0].bundled_sha256 = Some(hash(&bytes));
    (manager, runner, paths, path)
}
#[test]
fn catalog_and_manifest() {
    let mut c = DependencyCatalog::default();
    assert_eq!(
        c.component_ids(),
        ["rclone", "aria2", "yt-dlp", "ffmpeg", "ffprobe", "quickjs"]
    );
    assert!(!c.component_ids().contains(&TORRENT_ENGINE_ID.to_string()));
    assert_eq!(
        c.descriptors
            .iter()
            .map(|d| d.pinned_version.as_str())
            .collect::<Vec<_>>(),
        ["1.76.0", "1.37.0", "2026.11.23", "8.0", "8.0", "0.18.0"]
    );
    assert_eq!(
        c.descriptors
            .iter()
            .map(|d| d.bundled_relative_path.as_str())
            .collect::<Vec<_>>(),
        [
            "helpers/rclone.exe",
            "helpers/aria2c.exe",
            "helpers/yt-dlp.exe",
            "helpers/ffmpeg.exe",
            "helpers/ffprobe.exe",
            "helpers/qjs.exe"
        ]
    );
    assert_eq!(
        c.descriptors
            .iter()
            .map(|d| d.user_path_key.as_str())
            .collect::<Vec<_>>(),
        [
            "rcloneCustomPath",
            "aria2CustomPath",
            "ytDlpCustomPath",
            "ffmpegCustomPath",
            "ffprobeCustomPath",
            "quickJSCustomPath"
        ]
    );
    let manifest = serde_json::from_str(
        r#"{"schemaVersion":1,"components":{"rclone":{"binarySHA256":"abc","version":"2.0"}}}"#,
    )
    .unwrap();
    c.apply_manifest(&manifest).unwrap();
    assert_eq!(c.descriptors[0].bundled_sha256.as_deref(), Some("abc"));
    assert_eq!(c.descriptors[0].pinned_version, "2.0");
}
#[test]
fn pe_and_versions() {
    assert_eq!(inspect_pe_bytes(&pe(0x8664, false)), [PeArch::X86_64]);
    assert_eq!(inspect_pe_bytes(&pe(0xaa64, false)), [PeArch::Arm64]);
    assert!(inspect_pe_bytes(&pe(0x8664, true)).is_empty());
    assert!(inspect_pe_bytes(b"MZ").is_empty());
    assert!(inspect_pe_bytes(b"script").is_empty());
    assert_eq!(
        is_compatible(HostArch::Arm64, &[PeArch::X86_64, PeArch::Arm64]),
        Some(PeArch::Arm64)
    );
    assert_eq!(
        is_compatible(HostArch::Arm64, &[PeArch::X86_64]),
        Some(PeArch::X86_64)
    );
    assert_eq!(is_compatible(HostArch::X86_64, &[PeArch::Arm64]), None);
    assert_eq!(
        first_semantic_version("v2026.11.23 x"),
        Some("2026.11.23".into())
    );
    assert_eq!(first_semantic_version("version 8.0"), Some("8.0".into()));
    assert_eq!(compare_versions("8.0", "8.0.0"), std::cmp::Ordering::Equal);
    assert_eq!(compare_versions("1.2", "1.10"), std::cmp::Ordering::Less);
}
#[tokio::test]
async fn bundled_and_tampered() {
    let dir = tempdir().unwrap();
    let (mut m, runner, _, path) = setup(dir.path());
    assert_eq!(m.sync_candidate_path("rclone"), Some(path.clone()));
    let s = m.validate("rclone").await;
    assert!(s.is_available && s.integrity_verified);
    assert_eq!(s.source, Some(DependencyComponentSource::Bundled));
    assert_eq!(s.version.as_deref(), Some("1.76.0"));
    assert_eq!(s.state, DependencyValidationState::Ready);
    runner.calls.lock().unwrap().clear();
    m.descriptors[0].bundled_sha256 = Some("wrong".into());
    let s = m.validate("rclone").await;
    assert!(!s.is_available);
    assert!(s.message.unwrap().contains("integrity"));
    assert_eq!(m.sync_candidate_path("rclone"), None);
    assert!(runner.calls.lock().unwrap().is_empty());
}
#[tokio::test]
async fn user_override_and_invalid() {
    let dir = tempdir().unwrap();
    let (m, runner, paths, bundled) = setup(dir.path());
    let custom = dir.path().join("custom.exe");
    fs::write(&custom, pe(0x8664, false)).unwrap();
    paths.set("rcloneCustomPath", Some(custom.clone()));
    *runner.output.lock().unwrap() = "rclone v1.75.0".into();
    let s = m.validate("rclone").await;
    assert_eq!(s.source, Some(DependencyComponentSource::User));
    assert!(!s.integrity_verified);
    let msg = s.message.unwrap();
    assert!(msg.contains("external") && msg.contains("older"));
    paths.set("rcloneCustomPath", None);
    *runner.output.lock().unwrap() = "rclone v1.76.0".into();
    let s = m.validate("rclone").await;
    assert_eq!(s.path, Some(bundled));
    assert_eq!(s.state, DependencyValidationState::Ready);
    fs::write(&custom, b"script").unwrap();
    paths.set("rcloneCustomPath", Some(custom.clone()));
    runner.calls.lock().unwrap().clear();
    let s = m.validate("rclone").await;
    assert!(matches!(s.state, DependencyValidationState::Warning(_)));
    assert!(!runner.calls.lock().unwrap().contains(&custom));
}
#[tokio::test]
async fn registration_and_update() {
    let dir = tempdir().unwrap();
    let (mut m, runner, _, _) = setup(dir.path());
    let mut desc = m.descriptors[0].clone();
    desc.id = "z-custom".into();
    desc.bundled_relative_path = "missing".into();
    m.register(desc);
    assert_eq!(m.component_ids().last().unwrap(), "z-custom");
    assert!(!m.validate("z-custom").await.is_available);
    let bytes = pe(0x8664, false);
    let path = dir.path().join("update.exe");
    fs::write(&path, &bytes).unwrap();
    m.verified_update = Some(VerifiedUpdateCandidate {
        path: path.clone(),
        version: "2027.1.1".into(),
        sha256: hash(&bytes),
        max_binary_size: 1000,
    });
    *runner.output.lock().unwrap() = "2027.1.1\n".into();
    let s = m.validate("yt-dlp").await;
    assert_eq!(s.source, Some(DependencyComponentSource::VerifiedUpdate));
    assert!(s.integrity_verified);
    #[cfg(unix)]
    {
        let link = dir.path().join("link.exe");
        std::os::unix::fs::symlink(&path, &link).unwrap();
        m.verified_update.as_mut().unwrap().path = link.clone();
        runner.calls.lock().unwrap().clear();
        assert!(!m.validate("yt-dlp").await.is_available);
        assert!(!runner.calls.lock().unwrap().contains(&link));
    }
}

#[tokio::test]
async fn discovery_reports_real_failure_or_clean_missing_message() {
    let dir = tempdir().unwrap();
    let (mut manager, _, _, bundled) = setup(dir.path());
    manager.locator = Arc::new(Locator(vec![dir.path().join("missing-system.exe")]));
    manager.descriptors[0].bundled_sha256 = Some("wrong".into());
    let message = manager.validate("rclone").await.message.unwrap();
    assert!(message.contains("SHA-256 mismatch"), "{message}");
    fs::remove_file(bundled).unwrap();
    let message = manager.validate("rclone").await.message.unwrap();
    assert!(
        message.ends_with(
            "Executable not found in bundled helpers, PATH, or standard install folders."
        ),
        "{message}"
    );
    assert!(!message.contains("missing-system.exe"));
}

#[tokio::test]
async fn ytdlp_accepts_other_versions_but_requires_a_version() {
    let dir = tempdir().unwrap();
    let (mut manager, runner, _, _) = setup(dir.path());
    let system = dir.path().join("yt-dlp.exe");
    fs::write(&system, pe(0x8664, false)).unwrap();
    manager.locator = Arc::new(Locator(vec![system]));
    for version in ["2025.03.31", "2027.01.01"] {
        *runner.output.lock().unwrap() = version.into();
        let status = manager.validate("yt-dlp").await;
        assert!(status.is_available, "{:?}", status.message);
        assert_eq!(status.version.as_deref(), Some(version));
    }
    *runner.output.lock().unwrap() = "not a version".into();
    let status = manager.validate("yt-dlp").await;
    assert!(!status.is_available);
    assert!(status
        .message
        .unwrap()
        .contains("File does not behave like yt-dlp."));
}

#[tokio::test]
async fn downloaded_activation_tamper_and_removal() {
    let dir = tempdir().unwrap();
    let (manager, _, _, bundled) = setup(dir.path());
    let components = dir.path().join("Components");
    let manager = manager.with_components_dir(components.clone());
    let bytes = pe(0x8664, false);
    let record = DownloadedComponentRecord {
        version: "1.76.0".into(),
        sha256: hash(&bytes),
        executable_name: "rclone.exe".into(),
        installed_at: "2026-01-01T00:00:00Z".into(),
    };
    let binary = components
        .join("rclone")
        .join(&record.sha256)
        .join("rclone.exe");
    fs::create_dir_all(binary.parent().unwrap()).unwrap();
    fs::write(&binary, bytes).unwrap();
    let store = DownloadedComponentStore::new(components);
    store.write("rclone", &record).unwrap();
    assert_eq!(manager.sync_candidate_path("rclone"), Some(binary.clone()));
    let status = manager.validate("rclone").await;
    assert_eq!(status.source, Some(DependencyComponentSource::Downloaded));
    assert!(status.integrity_verified);
    assert_eq!(status.state, DependencyValidationState::Ready);
    fs::write(&binary, b"tampered").unwrap();
    assert!(store.resolve("rclone").is_none());
    assert_eq!(manager.validate("rclone").await.path, Some(bundled.clone()));
    store.remove("rclone").unwrap();
    assert!(!binary.exists());
    assert_eq!(manager.validate("rclone").await.path, Some(bundled));
}
