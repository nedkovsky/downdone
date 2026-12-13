//! Keep the path given to transfer engines on one Windows volume even if another
//! disk takes its former drive letter while the process is running.
use std::{
    io,
    path::{Path, PathBuf},
};

pub const VOLUME_KEY: &str = "destinationVolumeId";

pub struct BoundDestination {
    pub volume_id: String,
    pub label: Option<String>,
    pub path: PathBuf,
}

pub trait DestinationVolumes: Send + Sync {
    fn bind(&self, destination: &Path) -> io::Result<Option<BoundDestination>>;
    fn online(&self, volume_id: &str) -> bool;
}

pub struct SystemVolumes;

#[cfg(not(windows))]
impl DestinationVolumes for SystemVolumes {
    fn bind(&self, _: &Path) -> io::Result<Option<BoundDestination>> {
        Ok(None)
    }
    fn online(&self, _: &str) -> bool {
        false
    }
}

#[cfg(windows)]
mod windows {
    use super::*;
    use std::{
        ffi::{OsStr, OsString},
        fs::{File, OpenOptions},
        os::windows::{ffi::OsStringExt, fs::OpenOptionsExt, io::AsRawHandle},
        path::{Component, Prefix},
        sync::OnceLock,
    };
    use windows_sys::Win32::Storage::FileSystem::{
        GetDriveTypeW, GetFinalPathNameByHandleW, FILE_FLAG_BACKUP_SEMANTICS, VOLUME_NAME_GUID,
    };

    fn guid_component(value: &OsStr) -> Option<String> {
        let value = value.to_str()?;
        let digits = value.get(7..value.len().checked_sub(1)?)?;
        if !value.get(..7)?.eq_ignore_ascii_case("Volume{")
            || !value.ends_with('}')
            || digits.len() != 36
        {
            return None;
        }
        let id = uuid::Uuid::parse_str(digits).ok()?;
        Some(format!(r"\\?\Volume{{{id}}}\"))
    }

    pub(super) fn guid_root(path: &Path) -> Option<String> {
        let Component::Prefix(prefix) = path.components().next()? else {
            return None;
        };
        let Prefix::Verbatim(name) = prefix.kind() else {
            return None;
        };
        guid_component(name)
    }

    fn final_guid(file: &File) -> io::Result<PathBuf> {
        let mut buf = vec![0u16; 512];
        loop {
            let n = unsafe {
                GetFinalPathNameByHandleW(
                    file.as_raw_handle(),
                    buf.as_mut_ptr(),
                    buf.len() as u32,
                    VOLUME_NAME_GUID,
                )
            };
            if n == 0 {
                return Err(io::Error::last_os_error());
            }
            if n as usize >= buf.len() {
                buf.resize(n as usize + 1, 0);
                continue;
            }
            return Ok(PathBuf::from(OsString::from_wide(&buf[..n as usize])));
        }
    }

    pub(super) fn resolve_existing_parent(path: &Path) -> io::Result<PathBuf> {
        let mut parent = path;
        loop {
            match OpenOptions::new()
                .access_mode(0)
                .custom_flags(FILE_FLAG_BACKUP_SEMANTICS)
                .open(parent)
            {
                Ok(file) => {
                    let stable = final_guid(&file)?;
                    let suffix = path.strip_prefix(parent).expect("ancestor of destination");
                    return Ok(if suffix.as_os_str().is_empty() {
                        stable
                    } else {
                        stable.join(suffix)
                    });
                }
                Err(error) if error.kind() == io::ErrorKind::NotFound => {
                    parent = parent.parent().ok_or(error)?;
                }
                Err(error) => return Err(error),
            }
        }
    }

    fn disk_label(id: &str) -> Option<String> {
        use std::ptr::null_mut;
        use windows_sys::Win32::Storage::FileSystem::{
            GetVolumeInformationW, GetVolumePathNamesForVolumeNameW,
        };
        let root = id.encode_utf16().chain(Some(0)).collect::<Vec<_>>();
        let mut buf = [0u16; 261];
        let ok = unsafe {
            GetVolumeInformationW(
                root.as_ptr(),
                buf.as_mut_ptr(),
                buf.len() as u32,
                null_mut(),
                null_mut(),
                null_mut(),
                null_mut(),
                0,
            )
        };
        if ok == 0 || buf[0] == 0 {
            let mut count = 0;
            if unsafe {
                GetVolumePathNamesForVolumeNameW(
                    root.as_ptr(),
                    buf.as_mut_ptr(),
                    buf.len() as u32,
                    &mut count,
                )
            } == 0
            {
                return None;
            }
        }
        let end = buf.iter().position(|&c| c == 0)?;
        (end != 0).then(|| String::from_utf16_lossy(&buf[..end]))
    }

    fn system_volume() -> Option<&'static str> {
        static SYSTEM: OnceLock<Option<String>> = OnceLock::new();
        SYSTEM
            .get_or_init(|| {
                let folder = PathBuf::from(std::env::var_os("SystemRoot")?);
                guid_root(&resolve_existing_parent(&folder).ok()?)
            })
            .as_deref()
    }

    impl DestinationVolumes for SystemVolumes {
        fn bind(&self, path: &Path) -> io::Result<Option<BoundDestination>> {
            if let Some(id) = guid_root(path) {
                if path.components().any(|part| part == Component::ParentDir) {
                    return Err(io::Error::new(
                        io::ErrorKind::InvalidInput,
                        "Invalid disk destination",
                    ));
                }
                return Ok(Some(BoundDestination {
                    label: disk_label(&id),
                    volume_id: id,
                    path: path.to_owned(),
                }));
            }
            let Some(Component::Prefix(prefix)) = path.components().next() else {
                return Ok(None);
            };
            let drive = match prefix.kind() {
                Prefix::Disk(drive) | Prefix::VerbatimDisk(drive) if path.has_root() => drive,
                _ => return Ok(None),
            };
            let root: [u16; 4] = [drive as u16, b':' as u16, b'\\' as u16, 0];
            // A mapped network drive is managed by Windows' network redirector.
            if unsafe { GetDriveTypeW(root.as_ptr()) } == 4 {
                return Ok(None);
            }
            let stable = resolve_existing_parent(path)?;
            let id = guid_root(&stable).ok_or_else(|| {
                io::Error::new(io::ErrorKind::InvalidData, "Missing disk identity")
            })?;
            if system_volume() == Some(id.as_str()) {
                return Ok(None);
            }
            Ok(Some(BoundDestination {
                label: disk_label(&id),
                volume_id: id,
                path: stable,
            }))
        }

        fn online(&self, id: &str) -> bool {
            let root = Path::new(id);
            guid_root(root).is_some_and(|guid| guid.eq_ignore_ascii_case(id)) && root.is_dir()
        }
    }
}

/// Verify the resolved path while preserving an immutable volume GUID for writes.
pub(crate) fn canonical_destination(path: &Path) -> io::Result<PathBuf> {
    #[cfg(windows)]
    if windows::guid_root(path).is_some() {
        return windows::resolve_existing_parent(path);
    }
    dunce::canonicalize(path)
}
