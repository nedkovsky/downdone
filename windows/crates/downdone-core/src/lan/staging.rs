use super::network::forbidden;
use std::{
    collections::HashMap,
    io::{self, ErrorKind},
};
use unicode_normalization::UnicodeNormalization;
fn invalid() -> io::Error {
    io::Error::new(ErrorKind::InvalidData, "invalid or conflicting LAN path")
}
pub fn validate_component(c: &str) -> io::Result<()> {
    if c.is_empty()
        || c.len() > 255
        || c.trim().is_empty()
        || matches!(c, "." | "..")
        || c.ends_with(['.', ' '])
        || c.chars().any(|x| forbidden(x) || "<>:\"|?*\\/".contains(x))
    {
        return Err(invalid());
    }
    let stem = c.split('.').next().unwrap().trim().to_uppercase();
    if matches!(
        stem.as_str(),
        "CON" | "PRN" | "AUX" | "NUL" | "CONIN$" | "CONOUT$"
    ) || ["COM", "LPT"].iter().any(|p| {
        stem.strip_prefix(p).is_some_and(|s| {
            matches!(
                s,
                "1" | "2" | "3" | "4" | "5" | "6" | "7" | "8" | "9" | "¹" | "²" | "³"
            )
        })
    }) {
        return Err(invalid());
    }
    Ok(())
}
pub fn validate_path(path: &str) -> io::Result<()> {
    if path.len() > 1024 || path.split('/').count() > 64 {
        return Err(invalid());
    }
    for c in path.split('/') {
        validate_component(c)?;
    }
    Ok(())
}
fn key(s: &str) -> String {
    s.nfc().collect::<String>().to_lowercase()
}
#[derive(Default)]
pub struct PathSet {
    files: HashMap<String, String>,
    dirs: HashMap<String, (String, bool)>,
}
impl PathSet {
    pub fn add_file(&mut self, path: &str) -> io::Result<()> {
        self.add(path, false)
    }
    pub fn add_dir(&mut self, path: &str) -> io::Result<()> {
        self.add(path, true)
    }
    fn add(&mut self, path: &str, dir: bool) -> io::Result<()> {
        validate_path(path)?;
        let parts: Vec<_> = path.split('/').collect();
        for i in 1..parts.len() {
            let p = parts[..i].join("/");
            let k = key(&p);
            if self.files.contains_key(&k) {
                return Err(invalid());
            }
            match self.dirs.get(&k) {
                Some((old, _)) if old != &p => return Err(invalid()),
                Some(_) => (),
                None => {
                    self.dirs.insert(k, (p, false));
                }
            }
        }
        let k = key(path);
        if self.files.contains_key(&k) {
            return Err(invalid());
        }
        if dir {
            match self.dirs.get_mut(&k) {
                Some((old, explicit)) if old == path && !*explicit => *explicit = true,
                Some(_) => return Err(invalid()),
                None => {
                    self.dirs.insert(k, (path.to_owned(), true));
                }
            }
        } else {
            if self.dirs.contains_key(&k) {
                return Err(invalid());
            }
            self.files.insert(k, path.to_owned());
        }
        if self.files.len() > 50_000 || self.dirs.len() > 50_000 {
            return Err(invalid());
        }
        Ok(())
    }
}

use std::path::{Path, PathBuf};
use uuid::Uuid;

/// A private staging directory on the destination filesystem.
pub struct Staging {
    root: PathBuf,
    files: PathBuf,
    destination: PathBuf,
}
impl Staging {
    pub fn new(destination: &Path) -> io::Result<Self> {
        let meta = std::fs::symlink_metadata(destination)?;
        if !meta.is_dir() || meta.file_type().is_symlink() {
            return Err(invalid());
        }
        let root = destination.join(format!(".downdone-lan-{}", Uuid::new_v4()));
        std::fs::create_dir(&root)?;
        let files = root.join("files");
        if let Err(e) = std::fs::create_dir(&files) {
            let _ = std::fs::remove_dir_all(&root);
            return Err(e);
        }
        Ok(Self {
            root,
            files,
            destination: destination.to_owned(),
        })
    }
    /// Hands the private staging tree to a resume record without deleting it.
    pub fn into_paths(self) -> (PathBuf, PathBuf, PathBuf) {
        let value = (self.root.clone(), self.files.clone(), self.destination.clone());
        std::mem::forget(self);
        value
    }

    /// Reopens a retained staging tree for a resumed transfer.
    pub fn adopt(root: PathBuf, files: PathBuf, destination: PathBuf) -> io::Result<Self> {
        for path in [&root, &files, &destination] {
            let meta = std::fs::symlink_metadata(path)?;
            if !meta.is_dir() || meta.file_type().is_symlink() {
                return Err(invalid());
            }
        }
        Ok(Self { root, files, destination })
    }

    /// Absolute path inside the staging tree for a relative entry.
    pub fn file_path(&self, path: &str) -> io::Result<PathBuf> {
        validate_path(path)?;
        Ok(self.files.join(path))
    }
    pub fn create_dir(&self, path: &str) -> io::Result<()> {
        validate_path(path)?;
        std::fs::create_dir_all(self.files.join(path))
    }
    pub fn create_file(&self, path: &str) -> io::Result<std::fs::File> {
        validate_path(path)?;
        let target = self.files.join(path);
        if let Some(parent) = target.parent() {
            std::fs::create_dir_all(parent)?;
        }
        std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(target)
    }
    pub fn publish(&self, name: &str, multi: bool) -> io::Result<PathBuf> {
        validate_component(name)?;
        let source = if multi {
            self.files.clone()
        } else {
            self.files.join(name)
        };
        for attempt in 0..=10_000 {
            let candidate = if attempt == 0 {
                name.to_owned()
            } else {
                suffix(name, multi, attempt)
            };
            let target = self.destination.join(candidate);
            match rename_exclusive(&source, &target) {
                Ok(()) => return Ok(target),
                Err(e) if e.kind() == ErrorKind::AlreadyExists => continue,
                Err(e) => return Err(e),
            }
        }
        Err(io::Error::new(
            ErrorKind::AlreadyExists,
            "LAN publish name limit reached",
        ))
    }
}
impl Drop for Staging {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.root);
    }
}
fn suffix(name: &str, directory: bool, attempt: usize) -> String {
    let addition = format!(" ({attempt})");
    let (mut stem, mut ext) = if directory {
        (name, "")
    } else {
        match name.rfind('.') {
            Some(i) if i > 0 => (&name[..i], &name[i..]),
            _ => (name, ""),
        }
    };
    if ext.len() + addition.len() > 255 {
        stem = name;
        ext = "";
    }
    let max = 255 - addition.len() - ext.len();
    let mut end = stem.len().min(max);
    while !stem.is_char_boundary(end) {
        end -= 1;
    }
    format!("{}{}{}", &stem[..end], addition, ext)
}
#[cfg(windows)]
pub(crate) fn rename_exclusive(from: &Path, to: &Path) -> io::Result<()> {
    use std::os::windows::ffi::OsStrExt;
    use windows_sys::Win32::Storage::FileSystem::MoveFileW;
    let a: Vec<u16> = from.as_os_str().encode_wide().chain(Some(0)).collect();
    let b: Vec<u16> = to.as_os_str().encode_wide().chain(Some(0)).collect();
    if unsafe { MoveFileW(a.as_ptr(), b.as_ptr()) } == 0 {
        Err(io::Error::last_os_error())
    } else {
        Ok(())
    }
}
#[cfg(any(target_os = "linux", target_os = "macos"))]
pub(crate) fn rename_exclusive(from: &Path, to: &Path) -> io::Result<()> {
    use std::{ffi::CString, os::unix::ffi::OsStrExt};
    let a = CString::new(from.as_os_str().as_bytes()).map_err(|_| invalid())?;
    let b = CString::new(to.as_os_str().as_bytes()).map_err(|_| invalid())?;
    #[cfg(target_os = "linux")]
    let result = {
        unsafe extern "C" {
            fn renameat2(
                olddirfd: i32,
                oldpath: *const i8,
                newdirfd: i32,
                newpath: *const i8,
                flags: u32,
            ) -> i32;
        }
        unsafe { renameat2(-100, a.as_ptr(), -100, b.as_ptr(), 1) }
    };
    #[cfg(target_os = "macos")]
    let result = {
        unsafe extern "C" {
            fn renamex_np(old: *const i8, new: *const i8, flags: u32) -> i32;
        }
        unsafe { renamex_np(a.as_ptr(), b.as_ptr(), 4) }
    };
    if result == 0 {
        Ok(())
    } else {
        Err(io::Error::last_os_error())
    }
}
#[cfg(not(any(windows, target_os = "linux", target_os = "macos")))]
pub(crate) fn rename_exclusive(_from: &Path, _to: &Path) -> io::Result<()> {
    Err(io::Error::new(
        ErrorKind::Unsupported,
        "exclusive rename unavailable",
    ))
}
