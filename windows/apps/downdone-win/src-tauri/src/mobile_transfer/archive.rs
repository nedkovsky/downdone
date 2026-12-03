use downdone_core::lan::transfer;
use std::{
    fs::{self, File, OpenOptions},
    io::{self, Read, Write},
    path::{Path, PathBuf},
};
use tokio_util::sync::CancellationToken;
use uuid::Uuid;
use zip::{write::SimpleFileOptions, ZipWriter};

pub(super) const MAX_PREVIEW_BYTES: u64 = 24 * 1024 * 1024;

pub(super) struct SharedFile {
    pub path: PathBuf,
    pub name: String,
    pub size: u64,
    pub image_type: Option<&'static str>,
    archive: Option<TempArchive>,
}

struct TempArchive(PathBuf);

impl Drop for TempArchive {
    fn drop(&mut self) {
        let _ = fs::remove_file(&self.0);
    }
}

pub(super) fn prepare(
    paths: &[PathBuf],
    temporary: &Path,
    shutdown: &CancellationToken,
) -> io::Result<SharedFile> {
    let manifest = transfer::build_manifest(paths, "mobile".into(), "DownDone".into())?;
    if !manifest.offer.is_multi_file {
        let path = paths[0].clone();
        let image_type = match path.extension().and_then(|s| s.to_str()) {
            Some(ext) if ext.eq_ignore_ascii_case("png") => Some("image/png"),
            Some(ext) if ext.eq_ignore_ascii_case("jpeg") || ext.eq_ignore_ascii_case("jpg") => {
                Some("image/jpeg")
            }
            Some(ext) if ext.eq_ignore_ascii_case("gif") => Some("image/gif"),
            Some(ext) if ext.eq_ignore_ascii_case("webp") => Some("image/webp"),
            Some(ext) if ext.eq_ignore_ascii_case("heic") => Some("image/heic"),
            Some(ext) if ext.eq_ignore_ascii_case("heif") => Some("image/heif"),
            Some(ext) if ext.eq_ignore_ascii_case("avif") => Some("image/avif"),
            _ => None,
        };
        return Ok(SharedFile {
            path,
            name: manifest.offer.share_name,
            size: manifest.offer.total_bytes,
            image_type,
            archive: None,
        });
    }

    fs::create_dir_all(temporary)?;
    let path = temporary.join(format!("mobile-{}.zip", Uuid::new_v4()));
    let output = OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(&path)?;
    let archive = TempArchive(path.clone());
    let mut zip = ZipWriter::new(output);
    let options = SimpleFileOptions::default().compression_method(zip::CompressionMethod::Stored);
    for directory in &manifest.directories {
        zip.add_directory(directory, options)?;
    }
    let mut buffer = vec![0u8; 256 * 1024];
    for (entry, source) in manifest.source_paths() {
        let mut input = File::open(source)?.take(entry.size);
        zip.start_file(
            &entry.rel_path,
            options.large_file(entry.size >= u32::MAX as u64),
        )?;
        let mut written = 0;
        loop {
            if shutdown.is_cancelled() {
                return Err(io::Error::new(
                    io::ErrorKind::Interrupted,
                    "phone disconnected",
                ));
            }
            let len = input.read(&mut buffer)?;
            if len == 0 {
                break;
            }
            zip.write_all(&buffer[..len])?;
            written += len as u64;
        }
        if written != entry.size {
            return Err(io::Error::new(
                io::ErrorKind::UnexpectedEof,
                "a shared file changed",
            ));
        }
    }
    let size = zip.finish()?.metadata()?.len();
    Ok(SharedFile {
        path,
        name: format!("{}.zip", manifest.offer.share_name),
        size,
        image_type: None,
        archive: Some(archive),
    })
}

impl SharedFile {
    // Keep the owner alive throughout streaming, including after the session closes.
    pub(super) fn is_archive(&self) -> bool {
        self.archive.is_some()
    }
}
