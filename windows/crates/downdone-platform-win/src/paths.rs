use downdone_core::platform::PlatformError;
use std::path::PathBuf;

pub fn resolve_data_dir(
    known_local_app_data: Option<PathBuf>,
    env_local_app_data: Option<PathBuf>,
) -> Result<PathBuf, PlatformError> {
    known_local_app_data
        .filter(|path| !path.as_os_str().is_empty())
        .or_else(|| env_local_app_data.filter(|path| !path.as_os_str().is_empty()))
        .map(|path| path.join("DownDone"))
        .ok_or_else(|| {
            PlatformError::Other("Local application data directory is unavailable".into())
        })
}

#[derive(Debug, Default, Clone, Copy)]
pub struct WindowsApplicationPaths;

#[cfg(windows)]
impl downdone_core::platform::ApplicationPathsProvider for WindowsApplicationPaths {
    fn application_support_directory(&self) -> Result<PathBuf, PlatformError> {
        use std::os::windows::ffi::OsStringExt;
        use windows_sys::Win32::System::Com::CoTaskMemFree;
        use windows_sys::Win32::UI::Shell::{FOLDERID_LocalAppData, SHGetKnownFolderPath};
        struct FolderPath(*mut u16);
        impl Drop for FolderPath {
            fn drop(&mut self) {
                // SAFETY: SHGetKnownFolderPath allocates this pointer with the COM allocator.
                unsafe { CoTaskMemFree(self.0.cast()) };
            }
        }
        let mut raw = std::ptr::null_mut();
        // SAFETY: the folder ID and output pointer are valid, with no token supplied.
        let result = unsafe {
            SHGetKnownFolderPath(&FOLDERID_LocalAppData, 0, std::ptr::null_mut(), &mut raw)
        };
        let known = if result >= 0 && !raw.is_null() {
            let guard = FolderPath(raw);
            let mut len = 0;
            // SAFETY: a successful call returns a NUL-terminated UTF-16 string.
            unsafe {
                while *guard.0.add(len) != 0 {
                    len += 1;
                }
            }
            // SAFETY: len counts initialized UTF-16 units before the terminator.
            let units = unsafe { std::slice::from_raw_parts(guard.0, len) };
            Some(PathBuf::from(std::ffi::OsString::from_wide(units)))
        } else {
            if !raw.is_null() {
                drop(FolderPath(raw));
            }
            None
        };
        resolve_data_dir(known, std::env::var_os("LOCALAPPDATA").map(PathBuf::from))
    }
    fn temporary_directory(&self) -> PathBuf {
        std::env::temp_dir()
    }
}
