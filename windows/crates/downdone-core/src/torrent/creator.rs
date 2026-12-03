//! Streaming BitTorrent v1 `.torrent` creator (BEP 3).
//! Streams files in fixed-size buffers without loading full files into RAM,
//! safely skips symlinks inside directories, and writes `.torrent` files atomically.

use super::{
    bencode::{self, BencodeValue},
    parser::{is_safe_tracker_url, percent_encode_query_value, MAX_TORRENT_FILES},
    path_policy,
    sha1::{self, Sha1},
    TorrentError,
};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, HashSet};
use std::fs::{self, File, OpenOptions};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};
use uuid::Uuid;

const READ_BUFFER_SIZE: usize = 64 * 1024;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CreatedTorrent {
    pub torrent_path: PathBuf,
    pub info_hash: String,
    pub magnet_uri: String,
    pub name: String,
    pub total_size_bytes: u64,
    pub file_count: usize,
}

/// Chooses an optimal BitTorrent piece length between 256 KiB and 4 MiB based on total size.
pub fn optimal_piece_length(total_size_bytes: u64) -> u64 {
    const MIB: u64 = 1024 * 1024;
    const GIB: u64 = 1024 * MIB;
    if total_size_bytes < 256 * MIB {
        256 * 1024
    } else if total_size_bytes < 512 * MIB {
        512 * 1024
    } else if total_size_bytes < GIB {
        MIB
    } else if total_size_bytes < 4 * GIB {
        2 * MIB
    } else {
        4 * MIB
    }
}

struct ScannedFile {
    disk_path: PathBuf,
    components: Vec<String>,
    size_bytes: u64,
}

/// Creates a BitTorrent v1 `.torrent` file from a single regular file or directory,
/// writing it atomically to `output_torrent_path`.
pub fn create_torrent_from_path(
    source_path: &Path,
    output_torrent_path: &Path,
    trackers: &[String],
    include_creator: bool,
) -> Result<CreatedTorrent, TorrentError> {
    let root_meta = fs::symlink_metadata(source_path)?;
    if root_meta.file_type().is_symlink() {
        return Err(TorrentError::UnsafePath(
            "source path cannot be a symbolic link".into(),
        ));
    }

    let root_name = source_path
        .file_name()
        .and_then(|n| n.to_str())
        .ok_or_else(|| TorrentError::UnsafePath("source path has invalid or missing name".into()))?
        .to_string();
    path_policy::validate_relative_path(std::slice::from_ref(&root_name))?;

    let mut files = Vec::new();
    let mut total_size_bytes: u64 = 0;
    let is_multi_file: bool;

    if root_meta.is_file() {
        is_multi_file = false;
        let size = root_meta.len();
        if size == 0 {
            return Err(TorrentError::EmptySource(
                "cannot create torrent from a 0-byte file".into(),
            ));
        }
        total_size_bytes = size;
        files.push(ScannedFile {
            disk_path: source_path.to_path_buf(),
            components: Vec::new(),
            size_bytes: size,
        });
    } else if root_meta.is_dir() {
        is_multi_file = true;
        let mut prefix = Vec::new();
        collect_directory(source_path, &mut prefix, &mut files, &mut total_size_bytes)?;
        if files.is_empty() {
            return Err(TorrentError::NoFiles);
        }
        if total_size_bytes == 0 {
            return Err(TorrentError::EmptySource(
                "cannot create torrent with 0 total bytes".into(),
            ));
        }
    } else {
        return Err(TorrentError::UnsafePath(
            "source path is neither a regular file nor a directory".into(),
        ));
    }

    let piece_length = optimal_piece_length(total_size_bytes);
    let pieces = hash_pieces_streaming(&files, piece_length)?;

    let mut info_dict = BTreeMap::new();
    info_dict.insert(b"name".to_vec(), BencodeValue::from_str(&root_name));
    info_dict.insert(
        b"piece length".to_vec(),
        BencodeValue::Int(piece_length as i64),
    );
    info_dict.insert(b"pieces".to_vec(), BencodeValue::Bytes(pieces));

    if is_multi_file {
        let mut file_entries = Vec::with_capacity(files.len());
        for f in &files {
            let mut entry = BTreeMap::new();
            entry.insert(b"length".to_vec(), BencodeValue::Int(f.size_bytes as i64));
            let path_list = f
                .components
                .iter()
                .map(|c| BencodeValue::from_str(c))
                .collect();
            entry.insert(b"path".to_vec(), BencodeValue::List(path_list));
            file_entries.push(BencodeValue::Dict(entry));
        }
        info_dict.insert(b"files".to_vec(), BencodeValue::List(file_entries));
    } else {
        info_dict.insert(
            b"length".to_vec(),
            BencodeValue::Int(total_size_bytes as i64),
        );
    }

    let info_val = BencodeValue::Dict(info_dict);
    let info_encoded = bencode::encode(&info_val);
    let info_hash = sha1::hex(&sha1::sha1_digest(&info_encoded));

    // Clean & deduplicate trackers (keep only safe public trackers).
    let mut cleaned_trackers = Vec::new();
    let mut seen = HashSet::new();
    for raw in trackers {
        let t = raw.trim();
        if is_safe_tracker_url(t) && seen.insert(t.to_string()) {
            cleaned_trackers.push(t.to_string());
        }
    }

    let now_secs = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0);

    let mut root_dict = BTreeMap::new();
    if include_creator {
        root_dict.insert(b"created by".to_vec(), BencodeValue::from_str("DownDone"));
    }
    root_dict.insert(b"creation date".to_vec(), BencodeValue::Int(now_secs));
    root_dict.insert(b"info".to_vec(), info_val);

    if let Some(first) = cleaned_trackers.first() {
        root_dict.insert(b"announce".to_vec(), BencodeValue::from_str(first));
        let announce_list = cleaned_trackers
            .iter()
            .map(|t| BencodeValue::List(vec![BencodeValue::from_str(t)]))
            .collect();
        root_dict.insert(
            b"announce-list".to_vec(),
            BencodeValue::List(announce_list),
        );
    }

    let torrent_bytes = bencode::encode(&BencodeValue::Dict(root_dict));
    write_atomic(output_torrent_path, &torrent_bytes)?;

    let magnet_uri = build_magnet_uri(&info_hash, &root_name, &cleaned_trackers);

    Ok(CreatedTorrent {
        torrent_path: output_torrent_path.to_path_buf(),
        info_hash,
        magnet_uri,
        name: root_name,
        total_size_bytes,
        file_count: files.len(),
    })
}

fn collect_directory(
    dir_path: &Path,
    prefix: &mut Vec<String>,
    files: &mut Vec<ScannedFile>,
    total_size: &mut u64,
) -> Result<(), TorrentError> {
    if prefix.len() >= path_policy::MAX_PATH_DEPTH {
        return Err(TorrentError::UnsafePath(format!(
            "directory nesting exceeds maximum depth {}",
            path_policy::MAX_PATH_DEPTH
        )));
    }

    let mut entries = Vec::new();
    for entry in fs::read_dir(dir_path)? {
        let entry = entry?;
        let name = entry.file_name().to_str().map(str::to_string);
        if let Some(name) = name {
            entries.push((name, entry.path()));
        } else {
            return Err(TorrentError::UnsafePath(
                "directory contains non-UTF-8 filename".into(),
            ));
        }
    }

    // Deterministic lexicographical UTF-8 byte order.
    entries.sort_by(|a, b| a.0.as_bytes().cmp(b.0.as_bytes()));

    for (name, child_path) in entries {
        let meta = fs::symlink_metadata(&child_path)?;
        if meta.file_type().is_symlink() {
            // Safely skip symbolic links inside directories.
            continue;
        }

        if meta.is_dir() {
            path_policy::validate_component(&name)?;
            prefix.push(name);
            collect_directory(&child_path, prefix, files, total_size)?;
            prefix.pop();
        } else if meta.is_file() {
            if files.len() >= MAX_TORRENT_FILES {
                return Err(TorrentError::TooManyFiles {
                    limit: MAX_TORRENT_FILES,
                });
            }
            let mut components = prefix.clone();
            components.push(name);
            path_policy::validate_relative_path(&components)?;

            let size = meta.len();
            *total_size = total_size
                .checked_add(size)
                .ok_or(TorrentError::SizeOverflow)?;

            files.push(ScannedFile {
                disk_path: child_path,
                components,
                size_bytes: size,
            });
        }
    }

    Ok(())
}

fn hash_pieces_streaming(
    files: &[ScannedFile],
    piece_length: u64,
) -> Result<Vec<u8>, TorrentError> {
    let mut pieces = Vec::new();
    let mut hasher = Sha1::new();
    let mut in_piece: u64 = 0;
    let mut buf = vec![0u8; READ_BUFFER_SIZE];

    for file in files {
        let mut reader = open_regular_nofollow(&file.disk_path)?;
        let mut remaining = file.size_bytes;

        while remaining > 0 {
            let to_read = (buf.len() as u64).min(remaining) as usize;
            let n = reader.read(&mut buf[..to_read])?;
            if n == 0 {
                return Err(TorrentError::Io(std::io::Error::new(
                    std::io::ErrorKind::UnexpectedEof,
                    format!(
                        "file '{}' changed size while hashing",
                        file.disk_path.display()
                    ),
                )));
            }

            let mut offset = 0usize;
            while offset < n {
                let space = (piece_length - in_piece) as usize;
                let take = space.min(n - offset);
                hasher.update(&buf[offset..offset + take]);
                offset += take;
                in_piece += take as u64;

                if in_piece == piece_length {
                    let digest = hasher.finalize();
                    pieces.extend_from_slice(&digest);
                    hasher = Sha1::new();
                    in_piece = 0;
                }
            }

            remaining -= n as u64;
        }
    }

    if in_piece > 0 {
        let digest = hasher.finalize();
        pieces.extend_from_slice(&digest);
    }

    Ok(pieces)
}

fn open_regular_nofollow(path: &Path) -> Result<File, TorrentError> {
    let meta = fs::symlink_metadata(path)?;
    if meta.file_type().is_symlink() || !meta.is_file() {
        return Err(TorrentError::UnsafePath(format!(
            "refusing to read non-regular or symlink path: {}",
            path.display()
        )));
    }

    let mut opts = OpenOptions::new();
    opts.read(true);

    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        // O_NOFOLLOW prevents TOCTOU symlink swaps on Unix.
        #[cfg(target_os = "macos")]
        const O_NOFOLLOW: i32 = 0x0100;
        #[cfg(target_os = "linux")]
        const O_NOFOLLOW: i32 = 0o400_000;
        #[cfg(any(target_os = "macos", target_os = "linux"))]
        opts.custom_flags(O_NOFOLLOW);
    }

    let file = opts.open(path)?;
    if !file.metadata()?.is_file() {
        return Err(TorrentError::UnsafePath(format!(
            "opened handle is not a regular file: {}",
            path.display()
        )));
    }
    Ok(file)
}

fn write_atomic(dest: &Path, data: &[u8]) -> Result<(), TorrentError> {
    let parent = dest
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or_else(|| Path::new("."));
    fs::create_dir_all(parent)?;

    let tmp_name = format!(".downdone-torrent-{}.tmp", Uuid::new_v4());
    let tmp_path = parent.join(tmp_name);

    let write_res = (|| -> std::io::Result<()> {
        let mut f = OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&tmp_path)?;
        f.write_all(data)?;
        f.sync_all()?;
        Ok(())
    })();

    if let Err(e) = write_res {
        let _ = fs::remove_file(&tmp_path);
        return Err(TorrentError::Io(e));
    }

    if let Err(e) = fs::rename(&tmp_path, dest) {
        let _ = fs::remove_file(&tmp_path);
        return Err(TorrentError::Io(e));
    }

    Ok(())
}

fn build_magnet_uri(info_hash: &str, name: &str, trackers: &[String]) -> String {
    let mut parts = vec![
        format!("xt=urn:btih:{info_hash}"),
        format!("dn={}", percent_encode_query_value(name)),
    ];
    for tr in trackers {
        parts.push(format!("tr={}", percent_encode_query_value(tr)));
    }
    format!("magnet:?{}", parts.join("&"))
}
