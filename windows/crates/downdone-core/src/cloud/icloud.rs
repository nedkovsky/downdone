use crate::{
    downloads::{
        DownloadEngine, DownloadEngineProgress, DownloadExecutionOutcome, JobControl, ProgressSink,
    },
    lan::staging::rename_exclusive,
    models::{
        account::ICLOUD_DRIVE,
        download_job::{DownloadEngineKind, DownloadJob},
    },
    rclone::{StorageItem, StorageItemKind},
    stores::AccountStore,
};
use async_trait::async_trait;
use std::{
    fs::{self, File},
    io::{self, ErrorKind, Read, Write},
    path::{Component, Path, PathBuf},
    time::{Duration, Instant},
};

pub fn checked_root(folder: &Path) -> io::Result<PathBuf> {
    let canonical = dunce::canonicalize(folder)?;
    if canonical == folder && fs::metadata(&canonical)?.is_dir() {
        Ok(canonical)
    } else {
        Err(io::Error::new(
            ErrorKind::NotFound,
            "The iCloud Drive folder is unavailable",
        ))
    }
}

fn resolve(root: &Path, relative: &str) -> io::Result<PathBuf> {
    let mut path = root.to_owned();
    if !relative.is_empty() {
        for part in relative.split('/') {
            if !matches!(
                Path::new(part).components().next(),
                Some(Component::Normal(_))
            ) || part.contains(['\\', ':', '\0'])
            {
                return Err(io::Error::new(
                    ErrorKind::InvalidInput,
                    "Invalid iCloud Drive path",
                ));
            }
            path.push(part);
        }
    }
    ensure_direct_path(&path)?;
    Ok(path)
}

fn ensure_direct_path(path: &Path) -> io::Result<()> {
    if crate::downloads::volume::canonical_destination(path)? == path {
        Ok(())
    } else {
        Err(io::Error::new(
            ErrorKind::PermissionDenied,
            "The iCloud Drive path points to a different location",
        ))
    }
}

pub fn list_directory(
    folder: &Path,
    relative: &str,
    account_id: &str,
) -> io::Result<Vec<StorageItem>> {
    let root = checked_root(folder)?;
    let directory = resolve(&root, relative)?;
    let mut items = Vec::new();
    for entry in fs::read_dir(directory)? {
        let entry = entry?;
        let name = entry.file_name().into_string().map_err(|_| {
            io::Error::new(ErrorKind::InvalidData, "Invalid iCloud Drive item name")
        })?;
        if name.starts_with('.') || name.eq_ignore_ascii_case("desktop.ini") {
            continue;
        }
        let metadata = match entry.metadata() {
            Ok(value) => value,
            Err(error) if error.kind() == ErrorKind::NotFound => continue,
            Err(error) => return Err(error),
        };
        let kind = if metadata.is_dir() {
            StorageItemKind::Folder
        } else if metadata.is_file() {
            StorageItemKind::File
        } else {
            continue;
        };
        let path = if relative.is_empty() {
            name.clone()
        } else {
            format!("{relative}/{name}")
        };
        items.push(StorageItem {
            id: format!("{account_id}:{path}"),
            connection_id: account_id.into(),
            name,
            path,
            parent_path: relative.into(),
            kind,
            size: if metadata.is_file() {
                i64::try_from(metadata.len()).ok()
            } else {
                None
            },
            modified: metadata.modified().ok().map(Into::into),
            mime_type: None,
            engine_id: DownloadEngineKind::IcloudDrive,
        });
    }
    Ok(items)
}

pub struct ICloudDownloadEngine(pub AccountStore);

#[async_trait]
impl DownloadEngine for ICloudDownloadEngine {
    fn kind(&self) -> DownloadEngineKind {
        DownloadEngineKind::IcloudDrive
    }

    async fn execute(
        &self,
        job: &DownloadJob,
        control: JobControl,
        progress: ProgressSink,
    ) -> DownloadExecutionOutcome {
        let job = job.persisted.clone();
        let accounts = self.0.clone();
        let cancellation = control.clone();
        let result = tokio::task::spawn_blocking(move || -> io::Result<()> {
            let account = accounts
                .load()
                .map_err(io::Error::other)?
                .into_iter()
                .find(|record| {
                    record.provider_id == ICLOUD_DRIVE && record.id.to_string() == job.account_id
                });
            let folder = account
                .and_then(|record| record.folder_path)
                .ok_or_else(|| {
                    io::Error::new(
                        ErrorKind::NotFound,
                        "The iCloud Drive connection is unavailable",
                    )
                })?;
            let mut copy = FolderCopy {
                control,
                progress,
                total: job.expected_size,
                bytes: 0,
                last_report: Instant::now(),
            };
            copy.run(
                &folder,
                &job.source_path,
                Path::new(&job.local_path),
                job.is_directory,
                job.allow_overwrite,
            )
        })
        .await;
        match result {
            Ok(Ok(())) => DownloadExecutionOutcome::Completed,
            Ok(Err(_)) if cancellation.is_cancelled() => {
                DownloadExecutionOutcome::Cancelled
            }
            Ok(Err(error)) => DownloadExecutionOutcome::Failed(error.to_string()),
            Err(error) => DownloadExecutionOutcome::Failed(error.to_string()),
        }
    }
}

struct FolderCopy {
    control: JobControl,
    progress: ProgressSink,
    total: Option<i64>,
    bytes: i64,
    last_report: Instant,
}

impl FolderCopy {
    fn run(
        &mut self,
        folder: &Path,
        relative: &str,
        output: &Path,
        is_directory: bool,
        allow_overwrite: bool,
    ) -> io::Result<()> {
        let root = checked_root(folder)?;
        let source = resolve(&root, relative)?;
        let name = output.file_name().ok_or(ErrorKind::InvalidInput)?;
        let selected_parent = output.parent().ok_or(ErrorKind::InvalidInput)?;
        let parent = crate::downloads::volume::canonical_destination(selected_parent)?;
        let target = parent.join(name);
        let existing_target = dunce::canonicalize(&target)
            .unwrap_or(dunce::canonicalize(&parent)?.join(name));
        if relative.is_empty()
            || existing_target.starts_with(&root)
            || root.starts_with(&existing_target)
        {
            return Err(io::Error::new(
                ErrorKind::InvalidInput,
                "Choose a destination outside the connected iCloud Drive folder",
            ));
        }
        if fs::symlink_metadata(&source)?.is_dir() != is_directory {
            return Err(io::Error::new(
                ErrorKind::InvalidData,
                "The iCloud Drive item has changed",
            ));
        }

        let staging = tempfile::Builder::new()
            .prefix(".downdone-icloud-")
            .tempdir_in(&parent)?;
        let staged_item = staging.path().join("item");
        let mut buffer = vec![0; 256 * 1024];
        self.report();
        self.copy_item(&source, &staged_item, &mut buffer)?;
        self.check_cancellation()?;
        publish(&staged_item, &target, allow_overwrite)?;
        self.report();
        Ok(())
    }

    fn copy_item(&mut self, source: &Path, output: &Path, buffer: &mut [u8]) -> io::Result<()> {
        self.check_cancellation()?;
        ensure_direct_path(source)?;
        let metadata = fs::symlink_metadata(source)?;
        if metadata.is_dir() {
            fs::create_dir(output)?;
            for entry in fs::read_dir(source)? {
                let entry = entry?;
                self.copy_item(&entry.path(), &output.join(entry.file_name()), buffer)?;
            }
        } else if metadata.is_file() {
            // Reading the bytes lets Windows hydrate the placeholder and produces a regular local file.
            let mut input = File::open(source)?;
            let mut output = File::create_new(output)?;
            loop {
                self.check_cancellation()?;
                let count = input.read(buffer)?;
                if count == 0 {
                    break;
                }
                output.write_all(&buffer[..count])?;
                self.bytes += count as i64;
                if self.last_report.elapsed() >= Duration::from_millis(150) {
                    self.report();
                }
            }
            if let Ok(time) = metadata.modified() {
                output.set_modified(time)?;
            }
        } else {
            return Err(io::Error::new(
                ErrorKind::InvalidData,
                "Unsupported iCloud Drive item",
            ));
        }
        Ok(())
    }

    fn check_cancellation(&self) -> io::Result<()> {
        if self.control.is_cancelled() {
            Err(ErrorKind::Interrupted.into())
        } else {
            Ok(())
        }
    }

    fn report(&mut self) {
        (self.progress)(DownloadEngineProgress {
            bytes_downloaded: self.bytes,
            total_bytes: self.total,
            indeterminate: self.total.is_none(),
            ..Default::default()
        });
        self.last_report = Instant::now();
    }
}

fn publish(source: &Path, target: &Path, allow_overwrite: bool) -> io::Result<()> {
    match rename_exclusive(source, target) {
        Ok(()) => return Ok(()),
        Err(error) if !allow_overwrite || fs::symlink_metadata(target).is_err() => {
            return Err(error)
        }
        Err(_) => {}
    }
    ensure_direct_path(target)?;
    let from = fs::symlink_metadata(source)?;
    let to = fs::symlink_metadata(target)?;
    if from.is_dir() && to.is_dir() {
        for entry in fs::read_dir(source)? {
            let entry = entry?;
            publish(&entry.path(), &target.join(entry.file_name()), true)?;
        }
        Ok(())
    } else if from.is_file() && to.is_file() {
        fs::rename(source, target)
    } else {
        Err(io::Error::new(
            ErrorKind::AlreadyExists,
            "An item of a different type already exists at the destination",
        ))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Arc;

    fn copy() -> FolderCopy {
        FolderCopy {
            control: JobControl::default(),
            progress: Arc::new(|_| {}),
            total: None,
            bytes: 0,
            last_report: Instant::now(),
        }
    }

    #[test]
    fn lists_nested_items_and_copies_without_removing_unrelated_files() {
        let temp = tempfile::tempdir().unwrap();
        let root = dunce::canonicalize(temp.path())
            .unwrap()
            .join("iCloudDrive");
        let album = root.join("Album");
        let output = root.with_file_name("Album copy");
        fs::create_dir_all(album.join("Empty folder")).unwrap();
        fs::write(album.join("image.jpg"), b"new image").unwrap();
        fs::create_dir(&output).unwrap();
        fs::write(output.join("image.jpg"), b"old image").unwrap();
        fs::write(output.join("notes.txt"), b"keep").unwrap();

        let items = list_directory(&root, "Album", "test").unwrap();
        assert!(items
            .iter()
            .any(|item| item.path == "Album/image.jpg" && item.size == Some(9)));
        assert!(items
            .iter()
            .any(|item| item.path == "Album/Empty folder" && item.kind == StorageItemKind::Folder));

        assert!(copy().run(&root, "Album", &output, true, false).is_err());
        assert_eq!(fs::read(output.join("image.jpg")).unwrap(), b"old image");
        copy().run(&root, "Album", &output, true, true).unwrap();
        assert_eq!(fs::read(output.join("image.jpg")).unwrap(), b"new image");
        assert_eq!(fs::read(album.join("image.jpg")).unwrap(), b"new image");
        assert_eq!(fs::read(output.join("notes.txt")).unwrap(), b"keep");
        assert!(output.join("Empty folder").is_dir());
        assert_eq!(fs::read_dir(temp.path()).unwrap().count(), 2);
    }

    #[test]
    fn rejects_source_traversal_and_cancelled_writes() {
        let temp = tempfile::tempdir().unwrap();
        let parent = dunce::canonicalize(temp.path()).unwrap();
        let root = parent.join("iCloudDrive");
        fs::create_dir(&root).unwrap();
        fs::write(parent.join("outside.txt"), b"outside").unwrap();
        fs::write(root.join("inside.txt"), b"inside").unwrap();

        assert!(list_directory(&root, "../", "test").is_err());
        assert!(copy()
            .run(
                &root,
                "../outside.txt",
                &parent.join("copy.txt"),
                false,
                false
            )
            .is_err());
        assert!(copy()
            .run(&root, "inside.txt", &root.join("copy.txt"), false, false)
            .is_err());

        let mut copy = copy();
        copy.control.cancel();
        let result = copy.run(&root, "inside.txt", &parent.join("copy.txt"), false, false);
        assert_eq!(result.unwrap_err().kind(), ErrorKind::Interrupted);
        assert!(!parent.join("copy.txt").exists());
        assert_eq!(fs::read_dir(&parent).unwrap().count(), 2);
    }
}
