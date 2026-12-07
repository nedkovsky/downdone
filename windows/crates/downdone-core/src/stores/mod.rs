use crate::models::{account::AppAccountRecord, download_job::DownloadJob};
use serde::{de::DeserializeOwned, Serialize};
use std::{
    fs::{self, OpenOptions},
    io::{self, Write},
    path::{Path, PathBuf},
    time::{SystemTime, UNIX_EPOCH},
};
use uuid::Uuid;

#[derive(Debug, thiserror::Error)]
pub enum StoreError {
    #[error("store I/O error: {0}")]
    Io(#[from] io::Error),
    #[error("store JSON error: {0}")]
    Json(#[from] serde_json::Error),
}

fn load_array<T: DeserializeOwned>(path: &Path) -> Result<Vec<T>, StoreError> {
    let bytes = match fs::read(path) {
        Ok(bytes) => bytes,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(error) => return Err(error.into()),
    };
    match serde_json::from_slice::<serde_json::Value>(&bytes) {
        Ok(serde_json::Value::Array(items)) => Ok(items
            .into_iter()
            .filter_map(|item| serde_json::from_value(item).ok())
            .collect()),
        _ => {
            let timestamp = SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap_or_default()
                .as_secs();
            let stem = path.file_stem().and_then(|s| s.to_str()).unwrap_or("data");
            let mut backup = path.with_file_name(format!("{stem}.corrupt-{timestamp}.json"));
            let mut suffix = 1u64;
            while backup.exists() {
                backup = path.with_file_name(format!("{stem}.corrupt-{timestamp}-{suffix}.json"));
                suffix += 1;
            }
            fs::rename(path, backup)?;
            Ok(Vec::new())
        }
    }
}
pub(crate) fn save_json<T: Serialize + ?Sized>(path: &Path, data: &T) -> Result<(), StoreError> {
    let parent = path
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "missing parent directory"))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::DirBuilderExt;
        let mut builder = fs::DirBuilder::new();
        builder.recursive(true).mode(0o700).create(parent)?;
    }
    #[cfg(not(unix))]
    fs::create_dir_all(parent)?;
    // Serialize through Value so object keys are sorted recursively.
    let value = serde_json::to_value(data)?;
    let bytes = serde_json::to_vec_pretty(&value)?;
    let temp = parent.join(format!(".downdone-{}.tmp", Uuid::new_v4()));
    let result = (|| -> Result<(), StoreError> {
        let mut options = OpenOptions::new();
        options.write(true).create_new(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            options.mode(0o600);
        }
        let mut file = options.open(&temp)?;
        file.write_all(&bytes)?;
        file.flush()?;
        file.sync_all()?;
        drop(file);
        replace_file(&temp, path)?;
        #[cfg(unix)]
        fs::File::open(parent)?.sync_all()?;
        Ok(())
    })();
    if result.is_err() {
        let _ = fs::remove_file(&temp);
    }
    result
}
#[cfg(not(windows))]
pub fn replace_file(from: &Path, to: &Path) -> io::Result<()> {
    fs::rename(from, to)
}
#[cfg(windows)]
pub fn replace_file(from: &Path, to: &Path) -> io::Result<()> {
    use std::os::windows::ffi::OsStrExt;
    use windows_sys::Win32::Storage::FileSystem::{
        MoveFileExW, MOVEFILE_REPLACE_EXISTING, MOVEFILE_WRITE_THROUGH,
    };
    let from: Vec<u16> = from.as_os_str().encode_wide().chain(Some(0)).collect();
    let to: Vec<u16> = to.as_os_str().encode_wide().chain(Some(0)).collect();
    // Both paths are null-terminated and live for the duration of the call.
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

#[derive(Debug, Clone)]
pub struct AccountStore {
    path: PathBuf,
}
impl AccountStore {
    pub fn new(data_dir: impl AsRef<Path>) -> Self {
        Self {
            path: data_dir.as_ref().join("accounts.json"),
        }
    }
    pub fn load(&self) -> Result<Vec<AppAccountRecord>, StoreError> {
        load_array(&self.path)
    }
    pub fn save(&self, accounts: &[AppAccountRecord]) -> Result<(), StoreError> {
        let records: Vec<_> = accounts
            .iter()
            .cloned()
            .map(|mut a| {
                a.schema_version = 2;
                a
            })
            .collect();
        save_json(&self.path, &records)
    }
}
#[derive(Debug, Clone)]
pub struct DownloadHistoryStore {
    path: PathBuf,
}
impl DownloadHistoryStore {
    pub fn new(data_dir: impl AsRef<Path>) -> Self {
        Self {
            path: data_dir.as_ref().join("download-history.json"),
        }
    }
    pub fn load_raw(&self) -> Result<Vec<DownloadJob>, StoreError> {
        let records: Vec<crate::models::download_job::PersistedDownloadJob> =
            load_array(&self.path)?;
        Ok(records
            .into_iter()
            .map(|record| {
                let mut job = DownloadJob::from(record);
                job.speed = None;
                job.eta = None;
                job
            })
            .collect())
    }
    pub fn load(&self) -> Result<Vec<DownloadJob>, StoreError> {
        let mut jobs = self.load_raw()?;
        for job in &mut jobs {
            job.recover_at_launch();
        }
        Ok(jobs)
    }
    pub fn save(&self, jobs: &[DownloadJob]) -> Result<(), StoreError> {
        let records: Vec<_> = jobs
            .iter()
            .map(|job| {
                let mut record = job.persisted.clone();
                record.schema_version = 4;
                record
            })
            .collect();
        save_json(&self.path, &records)
    }
}
