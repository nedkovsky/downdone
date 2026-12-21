use super::resolvers::{is_html_expected_file, looks_like_html_payload};
use std::{
    fs,
    io::{self, Read},
    path::{Path, PathBuf},
};
use tempfile::{TempDir, TempPath};

/// WebView owns the write. Keep an unpublished sibling until Finished succeeds.
pub struct BrowserOutput {
    target: PathBuf,
    replace: bool,
    staging: PathBuf,
    _directory: TempDir,
}

impl BrowserOutput {
    pub fn new(target: PathBuf, replace: bool) -> io::Result<Self> {
        let parent = target.parent().ok_or(io::ErrorKind::InvalidInput)?;
        let directory = tempfile::Builder::new()
            .prefix(".downdone-browser-")
            .tempdir_in(parent)?;
        let staging = directory.path().join("payload.tmp");
        Ok(Self {
            target,
            replace,
            staging,
            _directory: directory,
        })
    }

    pub fn target(&self) -> &Path {
        &self.target
    }
    pub fn staging_path(&self) -> &Path {
        &self.staging
    }

    pub fn finish(self, success: bool, reported_path: Option<&Path>) -> io::Result<u64> {
        if !success {
            return Err(io::Error::new(
                io::ErrorKind::Interrupted,
                "Browser download failed or was cancelled.",
            ));
        }
        if reported_path.is_some_and(|p| p != self.staging)
            || !fs::symlink_metadata(&self.staging)?.is_file()
        {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "Unexpected browser download path.",
            ));
        }
        let file = fs::File::open(&self.staging)?;
        let size = file.metadata()?.len();
        let mut prefix = Vec::new();
        file.take(512).read_to_end(&mut prefix)?;
        if !is_html_expected_file(&self.target.to_string_lossy())
            && looks_like_html_payload(&prefix)
        {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "The site returned a web page instead of a file.",
            ));
        }
        let staged = TempPath::try_from_path(self.staging)?;
        if self.replace {
            staged.persist(&self.target)
        } else {
            staged.persist_noclobber(&self.target)
        }
        .map_err(|e| e.error)?;
        Ok(size)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use std::path::{Path, PathBuf};

    fn output_for(target: &Path, replace: bool) -> BrowserOutput {
        BrowserOutput::new(target.to_path_buf(), replace).expect("create BrowserOutput")
    }

    fn write_staging(output: &BrowserOutput, bytes: &[u8]) -> PathBuf {
        let staging = output.staging_path().to_path_buf();
        fs::write(&staging, bytes).expect("write staging file");
        staging
    }

    #[test]
    fn cancellation_keeps_existing_target() {
        let dir = tempfile::tempdir().unwrap();
        let target = dir.path().join("download.bin");
        fs::write(&target, b"original contents").unwrap();

        let output = output_for(&target, true);
        let staging = write_staging(&output, b"partial download");

        assert!(output.finish(false, None).is_err());
        assert!(!staging.exists());

        assert_eq!(fs::read(&target).unwrap(), b"original contents");
    }

    #[test]
    fn success_without_staging_file_fails() {
        let dir = tempfile::tempdir().unwrap();
        let target = dir.path().join("missing.bin");
        fs::write(&target, b"original contents").unwrap();

        let output = output_for(&target, true);
        let staging = output.staging_path().to_path_buf();

        assert!(output.finish(true, Some(&staging)).is_err());
        assert_eq!(fs::read(&target).unwrap(), b"original contents");
    }

    #[test]
    fn unexpected_reported_path_is_rejected() {
        let dir = tempfile::tempdir().unwrap();
        let target = dir.path().join("unexpected.bin");
        fs::write(&target, b"original contents").unwrap();

        let output = output_for(&target, true);
        write_staging(&output, b"staged contents");

        let elsewhere = dir.path().join("elsewhere.bin");
        fs::write(&elsewhere, b"reported contents").unwrap();

        assert!(output.finish(true, Some(&elsewhere)).is_err());
        assert_eq!(fs::read(&target).unwrap(), b"original contents");
        assert_eq!(fs::read(&elsewhere).unwrap(), b"reported contents");
    }

    #[test]
    fn html_login_page_is_rejected_for_binary_target() {
        let dir = tempfile::tempdir().unwrap();
        let target = dir.path().join("invoice.pdf");
        fs::write(&target, b"original pdf contents").unwrap();

        let output = output_for(&target, true);
        let staging = write_staging(
            &output,
            b"<!DOCTYPE html><html><body>Please sign in to continue</body></html>",
        );

        assert!(output.finish(true, Some(&staging)).is_err());
        assert_eq!(fs::read(&target).unwrap(), b"original pdf contents");
    }

    #[test]
    fn no_clobber_is_enforced_when_target_appears_after_creation() {
        let dir = tempfile::tempdir().unwrap();
        let target = dir.path().join("race.bin");

        let output = output_for(&target, false);
        let staging = write_staging(&output, b"staged contents");

        fs::write(&target, b"winner contents").unwrap();

        assert!(output.finish(true, Some(&staging)).is_err());
        assert_eq!(fs::read(&target).unwrap(), b"winner contents");
    }

    #[test]
    fn successful_finish_replaces_existing_target() {
        let dir = tempfile::tempdir().unwrap();
        let target = dir.path().join("replace.bin");
        fs::write(&target, b"old contents").unwrap();

        let output = output_for(&target, true);
        let replacement = b"\x7fELF\x02\x01\x01\x00replacement contents";
        let staging = write_staging(&output, replacement);

        let written = output
            .finish(true, Some(&staging))
            .expect("replacement should succeed");

        assert_eq!(written, replacement.len() as u64);
        assert_eq!(fs::read(&target).unwrap(), replacement);
    }

    #[test]
    fn html_target_accepts_html_document() {
        let dir = tempfile::tempdir().unwrap();
        let target = dir.path().join("receipt.html");
        let html = b"<!DOCTYPE html><html><body>Receipt</body></html>";

        let output = output_for(&target, false);
        let staging = write_staging(&output, html);

        let written = output
            .finish(true, Some(&staging))
            .expect("html target should accept html");

        assert_eq!(written, html.len() as u64);
        assert_eq!(fs::read(&target).unwrap(), html);
    }

    #[test]
    fn abandoned_before_binding_drops_only_staging() {
        let dir = tempfile::tempdir().unwrap();
        let target = dir.path().join("old.bin");
        fs::write(&target, b"old").unwrap();
        let output = output_for(&target, true);
        let staging = write_staging(&output, b"partial");
        drop(output);
        assert!(!staging.parent().unwrap().exists());
        assert_eq!(fs::read(target).unwrap(), b"old");
    }

    #[test]
    fn failed_commit_preserves_destination() {
        let dir = tempfile::tempdir().unwrap();
        let target = dir.path().join("occupied");
        fs::create_dir(&target).unwrap();
        let output = output_for(&target, true);
        let staging = write_staging(&output, b"new");
        assert!(output.finish(true, None).is_err());
        assert!(target.is_dir());
        assert!(!staging.exists());
    }
}
