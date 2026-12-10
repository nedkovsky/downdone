//! Store-only ZIP creation for the "Send as ZIP" LAN action.
use downdone_core::lan::transfer;
use std::{
    fs::{File, OpenOptions},
    io::{self, Read, Write},
    path::{Path, PathBuf},
};
use zip::{write::SimpleFileOptions, ZipWriter};

const BUFFER_SIZE: usize = 256 * 1024;
const SPACE_CHECK_INTERVAL: u64 = 8 * 1024 * 1024;
const MIN_FREE_SPACE_MARGIN: u64 = 64 * 1024 * 1024;

fn interrupted() -> io::Error {
    io::Error::new(io::ErrorKind::Interrupted, "ZIP preparation cancelled")
}

fn no_space(required: u64, available: u64) -> io::Error {
    io::Error::other(format!(
        "not enough free space for the ZIP archive: need {required} bytes, {available} available"
    ))
}

fn estimate_required_space(manifest: &transfer::Manifest) -> u64 {
    let path_bytes = manifest
        .files
        .iter()
        .map(|file| file.rel_path.len() as u64)
        .chain(
            manifest
                .directories
                .iter()
                .map(|directory| directory.len() as u64),
        )
        .sum::<u64>();
    // Local headers, central directory, ZIP64 extras, and the end record.
    let entry_overhead = (manifest.files.len() as u64).saturating_mul(512)
        + (manifest.directories.len() as u64).saturating_mul(256)
        + 1024 * 1024;
    manifest
        .offer
        .total_bytes
        .saturating_add(path_bytes.saturating_mul(2))
        .saturating_add(entry_overhead)
}

fn space_margin(required: u64) -> u64 {
    (required / 100).max(MIN_FREE_SPACE_MARGIN)
}

fn check_space(
    available: &mut impl FnMut(&Path) -> io::Result<u64>,
    directory: &Path,
    required: u64,
    written: u64,
    margin: u64,
) -> io::Result<()> {
    let remaining = required.saturating_sub(written);
    let free = available(directory)?;
    if free < remaining.saturating_add(margin) {
        return Err(no_space(remaining.saturating_add(margin), free));
    }
    Ok(())
}

/// Reports the available bytes on the volume containing `path`.
pub fn available_bytes(path: &Path) -> io::Result<u64> {
    #[cfg(windows)]
    {
        use std::os::windows::ffi::OsStrExt;
        use windows_sys::Win32::Storage::FileSystem::GetDiskFreeSpaceExW;
        let wide: Vec<u16> = path.as_os_str().encode_wide().chain(Some(0)).collect();
        let mut available = 0u64;
        let mut total = 0u64;
        let mut total_free = 0u64;
        let ok = unsafe {
            GetDiskFreeSpaceExW(wide.as_ptr(), &mut available, &mut total, &mut total_free)
        };
        if ok == 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(available)
    }
    #[cfg(not(windows))]
    {
        let _ = path;
        Ok(u64::MAX)
    }
}

/// A finished ZIP together with the temporary directory that owns it. The
/// directory is removed when this value is dropped unless the caller hands it to
/// the LAN transfer owner.
#[derive(Debug)]
pub struct PreparedZip {
    pub path: PathBuf,
    pub directory: tempfile::TempDir,
}

/// Builds a ZIP in a private managed temp directory. The directory is removed
/// on every error/cancel/panic path before the error reaches the caller.
pub fn create_owned(
    paths: &[PathBuf],
    cancelled: impl FnMut() -> bool,
    progress: impl FnMut(u64, u64, &str),
    available: impl FnMut(&Path) -> io::Result<u64>,
) -> io::Result<PreparedZip> {
    create_owned_in(&std::env::temp_dir(), paths, cancelled, progress, available)
}

fn create_owned_in(
    parent: &Path,
    paths: &[PathBuf],
    cancelled: impl FnMut() -> bool,
    progress: impl FnMut(u64, u64, &str),
    available: impl FnMut(&Path) -> io::Result<u64>,
) -> io::Result<PreparedZip> {
    let directory = tempfile::Builder::new()
        .prefix("downdone-lan-")
        .tempdir_in(parent)?;
    let path = create_in(paths, directory.path(), cancelled, progress, available)?;
    Ok(PreparedZip { path, directory })
}

/// Builds a ZIP inside `directory` and returns its path. The caller owns the
/// directory and must remove it after the final consumer closes the archive.
fn create_in(
    paths: &[PathBuf],
    directory: &Path,
    mut cancelled: impl FnMut() -> bool,
    mut progress: impl FnMut(u64, u64, &str),
    mut available: impl FnMut(&Path) -> io::Result<u64>,
) -> io::Result<PathBuf> {
    if cancelled() {
        return Err(interrupted());
    }
    let manifest = transfer::build_manifest(paths, "lan".into(), "DownDone".into())
        .map_err(|error| io::Error::other(error.to_string()))?;
    if cancelled() {
        return Err(interrupted());
    }
    let total = manifest.offer.total_bytes;
    let required = estimate_required_space(&manifest);
    let margin = space_margin(required);
    check_space(&mut available, directory, required, 0, margin)?;
    progress(0, total, "");
    let archive = directory.join(format!("{}.zip", manifest.offer.share_name));
    let output = OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(&archive)?;
    write_archive(
        output,
        manifest,
        directory,
        required,
        margin,
        &mut cancelled,
        &mut progress,
        &mut available,
    )?;
    Ok(archive)
}

fn write_archive(
    output: File,
    manifest: transfer::Manifest,
    directory: &Path,
    required: u64,
    margin: u64,
    cancelled: &mut impl FnMut() -> bool,
    progress: &mut impl FnMut(u64, u64, &str),
    available: &mut impl FnMut(&Path) -> io::Result<u64>,
) -> io::Result<()> {
    let total = manifest.offer.total_bytes;
    let mut zip = ZipWriter::new(output);
    let options = SimpleFileOptions::default().compression_method(zip::CompressionMethod::Stored);
    for directory_entry in &manifest.directories {
        if cancelled() {
            return Err(interrupted());
        }
        zip.add_directory(directory_entry, options)?;
    }
    let mut buffer = vec![0u8; BUFFER_SIZE];
    let mut written = 0u64;
    let mut next_space_check = 0u64;
    for (entry, source) in manifest.source_paths() {
        if cancelled() {
            return Err(interrupted());
        }
        check_space(available, directory, required, written, margin)?;
        let mut input = File::open(source)?.take(entry.size);
        let start_written = written;
        zip.start_file(
            &entry.rel_path,
            options.large_file(entry.size >= u32::MAX as u64),
        )?;
        loop {
            if cancelled() {
                return Err(interrupted());
            }
            let len = input.read(&mut buffer)?;
            if len == 0 {
                break;
            }
            if cancelled() {
                return Err(interrupted());
            }
            zip.write_all(&buffer[..len])?;
            written += len as u64;
            if written >= next_space_check {
                check_space(available, directory, required, written, margin)?;
                next_space_check = written.saturating_add(SPACE_CHECK_INTERVAL);
            }
            progress(written, total, &entry.rel_path);
        }
        if written - start_written != entry.size {
            return Err(io::Error::new(
                io::ErrorKind::UnexpectedEof,
                "a shared file changed",
            ));
        }
    }
    if cancelled() {
        return Err(interrupted());
    }
    check_space(available, directory, required, written, margin)?;
    zip.finish()?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use std::io::Read;
    use std::sync::{
        atomic::{AtomicBool, AtomicU64},
        Arc, Barrier,
    };
    use zip::ZipArchive;

    fn fixture() -> (tempfile::TempDir, PathBuf) {
        let source = tempfile::tempdir().unwrap();
        let shared = source.path().join("shared");
        fs::create_dir_all(shared.join("nested")).unwrap();
        fs::create_dir(shared.join("empty")).unwrap();
        fs::create_dir(shared.join("nested/empty")).unwrap();
        fs::write(shared.join("alpha.txt"), b"hello zip").unwrap();
        fs::write(shared.join("nested/data.bin"), [0u8, 1, 2, 255]).unwrap();
        (source, shared)
    }

    #[test]
    fn create_writes_a_readable_archive_with_files_and_empty_directories() {
        let (source, shared) = fixture();
        let output = tempfile::tempdir().unwrap();
        let prepared = create_owned_in(
            output.path(),
            std::slice::from_ref(&shared),
            || false,
            |_, _, _| {},
            |_| Ok(u64::MAX),
        )
        .unwrap();
        let archive = prepared.path.clone();
        assert_eq!(
            archive.file_name().and_then(|name| name.to_str()),
            Some("shared.zip")
        );

        let mut zip = ZipArchive::new(File::open(&archive).unwrap()).unwrap();
        let names: Vec<String> = zip
            .file_names()
            .map(|name| name.unwrap().into_owned())
            .collect();
        for directory in ["empty/", "nested/", "nested/empty/"] {
            assert!(
                names.iter().any(|name| name == directory),
                "missing {directory}"
            );
        }
        let mut text = String::new();
        zip.by_name("alpha.txt")
            .unwrap()
            .read_to_string(&mut text)
            .unwrap();
        assert_eq!(text, "hello zip");
        let mut bytes = Vec::new();
        zip.by_name("nested/data.bin")
            .unwrap()
            .read_to_end(&mut bytes)
            .unwrap();
        assert_eq!(bytes, [0u8, 1, 2, 255]);
        drop(zip);
        drop(prepared);
        assert!(fs::read_dir(output.path()).unwrap().next().is_none());
        drop(source);
    }

    #[test]
    fn background_worker_cancel_stops_writing_and_removes_owned_temp() {
        let (_source, shared) = fixture();
        fs::write(shared.join("large.bin"), vec![7u8; 2 * 1024 * 1024]).unwrap();
        let output = tempfile::tempdir().unwrap();
        let output_root = output.path().to_owned();
        let cancel = Arc::new(AtomicBool::new(false));
        let progress = Arc::new(AtomicU64::new(0));
        let reached = Arc::new(Barrier::new(2));
        let proceed = Arc::new(Barrier::new(2));
        let paused = Arc::new(AtomicBool::new(false));
        let worker_shared = shared.clone();
        let worker_cancel = Arc::clone(&cancel);
        let worker_progress = Arc::clone(&progress);
        let worker_reached = Arc::clone(&reached);
        let worker_proceed = Arc::clone(&proceed);
        let worker_paused = Arc::clone(&paused);
        let worker = std::thread::spawn(move || {
            let result = create_owned_in(
                &output_root,
                std::slice::from_ref(&worker_shared),
                || worker_cancel.load(std::sync::atomic::Ordering::SeqCst),
                |bytes, _, _| {
                    worker_progress.store(bytes, std::sync::atomic::Ordering::SeqCst);
                    if bytes >= 512 * 1024
                        && !worker_paused.swap(true, std::sync::atomic::Ordering::SeqCst)
                    {
                        worker_reached.wait();
                        worker_proceed.wait();
                    }
                },
                |_| Ok(u64::MAX),
            );
            (result, worker_progress)
        });
        reached.wait();
        let bytes_at_pause = progress.load(std::sync::atomic::Ordering::SeqCst);
        cancel.store(true, std::sync::atomic::Ordering::SeqCst);
        proceed.wait();
        let (result, worker_progress) = worker.join().unwrap();
        assert_eq!(result.unwrap_err().kind(), io::ErrorKind::Interrupted);
        assert_eq!(
            worker_progress.load(std::sync::atomic::Ordering::SeqCst),
            bytes_at_pause
        );
        assert!(fs::read_dir(output.path()).unwrap().next().is_none());
    }

    #[test]
    fn writer_panic_removes_the_owned_temp_directory() {
        let (_source, shared) = fixture();
        let output = tempfile::tempdir().unwrap();
        let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            create_owned_in(
                output.path(),
                std::slice::from_ref(&shared),
                || false,
                |_, _, _| panic!("worker panic"),
                |_| Ok(u64::MAX),
            )
        }));
        assert!(result.is_err());
        assert!(fs::read_dir(output.path()).unwrap().next().is_none());
    }

    #[test]
    fn write_stage_error_leaves_no_archive_after_cleanup() {
        let (_source, shared) = fixture();
        let output = tempfile::tempdir().unwrap();
        let mut calls = 0;
        let result = create_owned_in(
            output.path(),
            std::slice::from_ref(&shared),
            || false,
            |_, _, _| {},
            move |_| {
                calls += 1;
                if calls == 1 {
                    Ok(u64::MAX)
                } else {
                    Err(io::Error::other("disk error"))
                }
            },
        );
        assert!(result.is_err());
        assert!(fs::read_dir(output.path()).unwrap().next().is_none());
    }

    #[test]
    fn insufficient_space_fails_before_and_during_writing_then_cleans_up() {
        let (_source, shared) = fixture();
        fs::write(shared.join("large.bin"), vec![9u8; 512 * 1024]).unwrap();
        let required = estimate_required_space(
            &transfer::build_manifest(
                std::slice::from_ref(&shared),
                "lan".into(),
                "DownDone".into(),
            )
            .unwrap(),
        );
        let output = tempfile::tempdir().unwrap();
        let mut calls = 0;
        let result = create_owned_in(
            output.path(),
            std::slice::from_ref(&shared),
            || false,
            |_, _, _| {},
            move |_| {
                calls += 1;
                Ok(if calls <= 2 { u64::MAX } else { 0 })
            },
        );
        assert!(result.is_err(), "required space: {required}");
        assert!(fs::read_dir(output.path()).unwrap().next().is_none());
    }

    #[test]
    fn estimate_uses_actual_path_bytes_and_zip_overhead() {
        let (_source, shared) = fixture();
        let long_name = format!("{}.bin", "a".repeat(180));
        fs::write(shared.join(&long_name), vec![1u8; 1024]).unwrap();
        let manifest = transfer::build_manifest(
            std::slice::from_ref(&shared),
            "lan".into(),
            "DownDone".into(),
        )
        .unwrap();
        let path_bytes = manifest
            .files
            .iter()
            .map(|file| file.rel_path.len() as u64)
            .chain(
                manifest
                    .directories
                    .iter()
                    .map(|directory| directory.len() as u64),
            )
            .sum::<u64>();
        let estimate = estimate_required_space(&manifest);
        assert!(estimate >= manifest.offer.total_bytes + path_bytes.saturating_mul(2));
    }

    #[test]
    fn missing_input_does_not_leave_an_archive() {
        let output = tempfile::tempdir().unwrap();
        let missing =
            std::env::temp_dir().join(format!("downdone-missing-{}", uuid::Uuid::new_v4()));
        let result = create_owned_in(
            output.path(),
            &[missing],
            || false,
            |_, _, _| {},
            |_| Ok(u64::MAX),
        );
        assert!(result.is_err());
        assert!(fs::read_dir(output.path()).unwrap().next().is_none());
    }
}
