use super::CloudConfigError;
use std::{
    fs::{self, OpenOptions},
    io::{self, Write},
    path::{Path, PathBuf},
    time::{Duration, SystemTime},
};
use uuid::Uuid;

#[cfg_attr(unix, allow(dead_code))]
const STALE_SESSION_MAX_AGE: Duration = Duration::from_secs(60 * 60);

#[cfg_attr(unix, allow(dead_code))]
fn is_older_than(path: &Path, max_age: Duration) -> bool {
    fs::metadata(path)
        .and_then(|m| m.modified())
        .ok()
        .and_then(|modified| SystemTime::now().duration_since(modified).ok())
        .is_some_and(|elapsed| elapsed >= max_age)
}

pub trait SessionLivenessChecker: Send + Sync {
    fn is_pid_alive(&self, pid: u32) -> bool;
    fn is_path_in_use(&self, session_dir: &Path) -> bool;
}
#[derive(Default)]
pub struct DefaultLivenessChecker;
impl SessionLivenessChecker for DefaultLivenessChecker {
    fn is_pid_alive(&self, pid: u32) -> bool {
        #[cfg(unix)]
        {
            if pid == 0 || pid > i32::MAX as u32 {
                return false;
            }
            unsafe extern "C" {
                fn kill(pid: i32, signal: i32) -> i32;
            }
            // Signal zero only checks existence and permissions; errors other than ESRCH are conservative.
            unsafe {
                kill(pid as i32, 0) == 0 || io::Error::last_os_error().raw_os_error() != Some(3)
            }
        }
        #[cfg(not(unix))]
        {
            pid == std::process::id()
        }
    }
    fn is_path_in_use(&self, _session_dir: &Path) -> bool {
        false
    }
}
fn private_dir(path: &Path) -> io::Result<()> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::DirBuilderExt;
        let mut builder = fs::DirBuilder::new();
        builder.mode(0o700);
        builder.create(path)
    }
    #[cfg(not(unix))]
    {
        fs::create_dir(path)
    }
}
fn private_file(path: &Path, contents: &str) -> io::Result<()> {
    let mut opts = OpenOptions::new();
    opts.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(0o600);
    }
    let mut file = opts.open(path)?;
    file.write_all(contents.as_bytes())
}
pub struct RcloneRuntimeSession {
    pub base_dir: PathBuf,
    pub session_dir: PathBuf,
    pub current_session_name: String,
}
impl RcloneRuntimeSession {
    pub fn new(data_dir: &Path) -> Result<Self, CloudConfigError> {
        fs::create_dir_all(data_dir)?;
        let base_dir = data_dir.join("RuntimeConfigs");
        match private_dir(&base_dir) {
            Ok(()) => (),
            Err(e) if e.kind() == io::ErrorKind::AlreadyExists && base_dir.is_dir() => (),
            Err(e) => return Err(e.into()),
        }
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            fs::set_permissions(&base_dir, fs::Permissions::from_mode(0o700))?;
        }
        let current_session_name = format!("session-{}", Uuid::new_v4());
        let session_dir = base_dir.join(&current_session_name);
        private_dir(&session_dir)?;
        if let Err(e) = private_file(
            &session_dir.join("owner.pid"),
            &format!("{}\n", std::process::id()),
        ) {
            let _ = fs::remove_dir_all(&session_dir);
            return Err(e.into());
        }
        Ok(Self {
            base_dir,
            session_dir,
            current_session_name,
        })
    }
    pub fn create_ephemeral_config(
        &self,
        ini_contents: &str,
    ) -> Result<EphemeralRcloneConfig, CloudConfigError> {
        let dir = self.session_dir.join(Uuid::new_v4().to_string());
        private_dir(&dir)?;
        let path = dir.join("rclone.conf");
        if let Err(e) = private_file(&path, ini_contents) {
            let _ = fs::remove_dir_all(&dir);
            return Err(e.into());
        }
        Ok(EphemeralRcloneConfig { dir, path })
    }
    pub fn cleanup_stale_sessions(&self, liveness: &dyn SessionLivenessChecker) -> usize {
        let Ok(entries) = fs::read_dir(&self.base_dir) else {
            return 0;
        };
        let mut removed = 0;
        for entry in entries.flatten() {
            let name = entry.file_name();
            let name = name.to_string_lossy();
            if name == self.current_session_name
                || !(name.starts_with("session-") || Uuid::parse_str(&name).is_ok())
            {
                continue;
            }
            if !entry.file_type().is_ok_and(|t| t.is_dir()) {
                continue;
            }
            let path = entry.path();
            if liveness.is_path_in_use(&path) {
                continue;
            }
            let owner_pid: Option<u32> = fs::read_to_string(path.join("owner.pid"))
                .ok()
                .and_then(|s| s.trim().parse().ok());
            #[cfg(unix)]
            let is_live = owner_pid.is_some_and(|pid| liveness.is_pid_alive(pid));
            #[cfg(not(unix))]
            let is_live = owner_pid.is_some_and(|pid| {
                pid == std::process::id()
                    || liveness.is_pid_alive(pid)
                    || !is_older_than(&path, STALE_SESSION_MAX_AGE)
            });
            if is_live {
                continue;
            }
            if fs::remove_dir_all(path).is_ok() {
                removed += 1;
            }
        }
        removed
    }
}
pub struct EphemeralRcloneConfig {
    dir: PathBuf,
    path: PathBuf,
}
impl EphemeralRcloneConfig {
    pub fn config_path(&self) -> &Path {
        &self.path
    }
    pub fn read_contents(&self) -> io::Result<String> {
        fs::read_to_string(&self.path)
    }
    pub fn cleanup(&self) -> io::Result<()> {
        match fs::remove_dir_all(&self.dir) {
            Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(()),
            result => result,
        }
    }
}
impl Drop for EphemeralRcloneConfig {
    fn drop(&mut self) {
        let _ = self.cleanup();
    }
}
