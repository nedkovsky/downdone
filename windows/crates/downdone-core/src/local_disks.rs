use serde::Serialize;
use std::{
    fs, io,
    path::{Component, Path, PathBuf},
};

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct LocalDisk {
    pub id: String,
    pub mount: PathBuf,
    pub label: String,
    pub available_bytes: Option<u64>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct DirectoryEntry {
    pub name: String,
    pub directory: bool,
    pub bytes: Option<u64>,
}

#[cfg(windows)]
mod native {
    use super::*;
    use std::{
        ffi::{OsStr, OsString},
        os::windows::ffi::{OsStrExt, OsStringExt},
        ptr,
    };
    use windows_sys::Win32::{
        Foundation::{ERROR_MORE_DATA, ERROR_NO_MORE_FILES, INVALID_HANDLE_VALUE},
        Storage::FileSystem::{
            FindFirstVolumeW, FindNextVolumeW, FindVolumeClose, GetDiskFreeSpaceExW, GetDriveTypeW,
            GetVolumeInformationW, GetVolumePathNamesForVolumeNameW,
        },
    };

    fn wide(path: &OsStr) -> Vec<u16> {
        path.encode_wide().chain(Some(0)).collect()
    }

    pub fn available_bytes(path: &Path) -> io::Result<u64> {
        let mut bytes = 0;
        let path = wide(path.as_os_str());
        if unsafe {
            GetDiskFreeSpaceExW(path.as_ptr(), &mut bytes, ptr::null_mut(), ptr::null_mut())
        } == 0
        {
            return Err(io::Error::last_os_error());
        }
        Ok(bytes)
    }

    fn describe(guid: &[u16]) -> Option<LocalDisk> {
        // DRIVE_REMOVABLE, DRIVE_FIXED and DRIVE_RAMDISK. USB SSDs often report FIXED.
        if !matches!(unsafe { GetDriveTypeW(guid.as_ptr()) }, 2 | 3 | 6) {
            return None;
        }
        let mut mounts = vec![0u16; 260];
        let mut needed = 0;
        loop {
            let ok = unsafe {
                GetVolumePathNamesForVolumeNameW(
                    guid.as_ptr(),
                    mounts.as_mut_ptr(),
                    mounts.len() as u32,
                    &mut needed,
                )
            };
            if ok != 0 {
                break;
            }
            if io::Error::last_os_error().raw_os_error() != Some(ERROR_MORE_DATA as i32)
                || needed as usize <= mounts.len()
            {
                return None;
            }
            mounts.resize(needed as usize, 0);
        }
        let mount = mounts
            .split(|&unit| unit == 0)
            .take_while(|p| !p.is_empty())
            .min_by_key(|p| p.len())?;
        let mount = PathBuf::from(OsString::from_wide(mount));
        let end = guid.iter().position(|&unit| unit == 0)?;
        let id = String::from_utf16(&guid[..end]).ok()?;
        let mut name = [0u16; 261];
        let ok = unsafe {
            GetVolumeInformationW(
                guid.as_ptr(),
                name.as_mut_ptr(),
                name.len() as u32,
                ptr::null_mut(),
                ptr::null_mut(),
                ptr::null_mut(),
                ptr::null_mut(),
                0,
            )
        };
        let label = if ok != 0 {
            String::from_utf16_lossy(
                &name[..name
                    .iter()
                    .position(|&unit| unit == 0)
                    .unwrap_or(name.len())],
            )
        } else {
            String::new()
        };
        Some(LocalDisk {
            available_bytes: available_bytes(Path::new(&id)).ok(),
            id,
            mount,
            label,
        })
    }

    pub fn mounted_disks() -> io::Result<Vec<LocalDisk>> {
        let mut name = [0u16; 100];
        let handle = unsafe { FindFirstVolumeW(name.as_mut_ptr(), name.len() as u32) };
        if handle == INVALID_HANDLE_VALUE {
            return Err(io::Error::last_os_error());
        }
        let mut disks = Vec::new();
        loop {
            if let Some(disk) = describe(&name) {
                disks.push(disk);
            }
            if unsafe { FindNextVolumeW(handle, name.as_mut_ptr(), name.len() as u32) } == 0 {
                let error = io::Error::last_os_error();
                unsafe {
                    FindVolumeClose(handle);
                }
                if error.raw_os_error() != Some(ERROR_NO_MORE_FILES as i32) {
                    return Err(error);
                }
                break;
            }
        }
        disks.sort_by(|a, b| a.mount.cmp(&b.mount));
        Ok(disks)
    }
}
#[cfg(windows)]
pub use native::mounted_disks;

#[cfg(not(windows))]
pub fn mounted_disks() -> io::Result<Vec<LocalDisk>> {
    Err(io::Error::new(
        io::ErrorKind::Unsupported,
        "Windows volumes unavailable",
    ))
}

/// Resolve a picker path against the enumerated local mounts. Network paths,
/// mapped network drives and paths through junctions must not probe remote hosts.
pub fn available_bytes(path: &Path) -> io::Result<u64> {
    let disks = mounted_disks()?;
    let disk = disks
        .iter()
        .filter(|disk| path.starts_with(&disk.mount) || path.starts_with(&disk.id))
        .max_by_key(|disk| disk.mount.components().count())
        .ok_or_else(|| io::Error::new(io::ErrorKind::NotFound, "Local disk unavailable"))?;
    let relative = path
        .strip_prefix(&disk.id)
        .or_else(|_| path.strip_prefix(&disk.mount))
        .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "Invalid folder"))?;
    let mut parts = Vec::new();
    for part in relative.components() {
        let Component::Normal(name) = part else {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "Invalid folder",
            ));
        };
        parts.push(
            name.to_str()
                .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "Invalid folder name"))?
                .to_owned(),
        );
    }
    resolve_under(Path::new(&disk.id), &parts)?;
    disk.available_bytes
        .ok_or_else(|| io::Error::new(io::ErrorKind::NotFound, "Disk capacity unavailable"))
}

fn is_link(metadata: &fs::Metadata) -> bool {
    #[cfg(windows)]
    {
        use std::os::windows::fs::MetadataExt;
        // Mount points and symlinks can resolve outside the volume selected in the browser.
        if metadata.file_attributes()
            & windows_sys::Win32::Storage::FileSystem::FILE_ATTRIBUTE_REPARSE_POINT
            != 0
        {
            return true;
        }
    }
    metadata.file_type().is_symlink()
}

fn resolve_under(root: &Path, parts: &[String]) -> io::Result<PathBuf> {
    let mut path = root.to_owned();
    for part in parts {
        let mut components = Path::new(part).components();
        if part.contains(['/', '\\', ':', '\0'])
            || !matches!(components.next(), Some(Component::Normal(_)))
            || components.next().is_some()
        {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "Invalid file name",
            ));
        }
        path.push(part);
        if is_link(&fs::symlink_metadata(&path)?) {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "Link is outside the disk browser",
            ));
        }
    }
    Ok(path)
}

pub fn path_on_disk(id: &str, parts: &[String]) -> io::Result<PathBuf> {
    let disk = mounted_disks()?
        .into_iter()
        .find(|disk| disk.id == id)
        .ok_or_else(|| io::Error::new(io::ErrorKind::NotFound, "Disk disconnected"))?;
    resolve_under(Path::new(&disk.id), parts)
}

pub fn list_directory(path: &Path) -> io::Result<Vec<DirectoryEntry>> {
    let mut rows = Vec::new();
    for result in fs::read_dir(path)? {
        let entry = result?;
        let Ok(metadata) = fs::symlink_metadata(entry.path()) else {
            continue;
        };
        if is_link(&metadata) || !(metadata.is_file() || metadata.is_dir()) {
            continue;
        }
        let Ok(name) = entry.file_name().into_string() else {
            continue;
        };
        rows.push(DirectoryEntry {
            name,
            directory: metadata.is_dir(),
            bytes: metadata.is_file().then_some(metadata.len()),
        });
    }
    Ok(rows)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn browsing_is_read_only_and_confined_to_selected_volume() {
        let temp = tempfile::tempdir().unwrap();
        fs::write(temp.path().join("Тест.txt"), b"abc").unwrap();
        fs::create_dir(temp.path().join("Client")).unwrap();
        let rows = list_directory(temp.path()).unwrap();
        assert_eq!(rows.len(), 2);
        assert!(rows
            .iter()
            .any(|r| r.name == "Тест.txt" && r.bytes == Some(3)));
        assert!(rows.iter().any(|r| r.name == "Client" && r.directory));
        assert_eq!(
            resolve_under(temp.path(), &["Client".into()]).unwrap(),
            temp.path().join("Client")
        );
        for invalid in ["..", ".", "/tmp", "C:", "name:stream", "a/b", "a\\b", ""] {
            assert!(resolve_under(temp.path(), &[invalid.into()]).is_err());
        }
    }
}
