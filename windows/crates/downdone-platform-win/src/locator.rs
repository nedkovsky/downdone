use crate::util::known_windows_candidate_paths_with_path;
use downdone_core::platform::DependencyLocating;
use std::path::PathBuf;

#[derive(Debug, Default, Clone, Copy)]
pub struct WindowsDependencyLocator;

impl DependencyLocating for WindowsDependencyLocator {
    fn system_candidate_paths(&self, executable_name: &str) -> Vec<PathBuf> {
        let pf = std::env::var_os("ProgramFiles").map(PathBuf::from);
        let pf86 = std::env::var_os("ProgramFiles(x86)").map(PathBuf::from);
        let local = std::env::var_os("LOCALAPPDATA").map(PathBuf::from);
        let user = std::env::var_os("USERPROFILE").map(PathBuf::from);
        let data = std::env::var_os("ProgramData").map(PathBuf::from);
        let path = std::env::var_os("PATH");
        known_windows_candidate_paths_with_path(
            executable_name,
            pf.as_deref(),
            pf86.as_deref(),
            local.as_deref(),
            user.as_deref(),
            data.as_deref(),
            path.as_deref(),
        )
    }
}
