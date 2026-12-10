//! Store-only ZIP creation for the "Send as ZIP" LAN action.
use downdone_core::lan::transfer;
use std::{
    fs::{self, File, OpenOptions},
    io::{self, Read, Write},
    path::PathBuf,
};
use uuid::Uuid;
use zip::{write::SimpleFileOptions, ZipWriter};

/// Builds a ZIP in the system temp directory and returns its path. The caller
/// sends the archive through the LAN manager; the file stays available while
/// the transfer is running and is left for the OS temp cleanup afterwards.
pub fn create(paths: &[PathBuf]) -> Result<PathBuf, String> {
    let manifest = transfer::build_manifest(paths, "lan".into(), "DownDone".into())
        .map_err(|e| e.to_string())?;
    let directory = std::env::temp_dir().join(format!("downdone-lan-{}", Uuid::new_v4()));
    fs::create_dir_all(&directory).map_err(|e| e.to_string())?;
    let archive = directory.join(format!("{}.zip", manifest.offer.share_name));
    let output = OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(&archive)
        .map_err(|e| e.to_string())?;
    write_archive(output, manifest)
        .map_err(|e| format!("could not prepare the ZIP archive: {e}"))?;
    Ok(archive)
}

fn write_archive(output: File, manifest: transfer::Manifest) -> io::Result<()> {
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
        let mut written = 0u64;
        loop {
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
    zip.finish()?;
    Ok(())
}
