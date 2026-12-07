use crate::{
    downloads::engine::{
        DownloadEngine, DownloadEngineProgress, DownloadExecutionOutcome, JobControl, ProgressSink,
    },
    media::{
        cookies::ensure_private_dir,
        metadata::{
            build_format_selector, is_valid_language_tag, FormatPlan, MediaAudioFormat,
            MediaDownloadMode, MediaExportOptions, MediaMetadata, MediaStreamFormat,
            MediaVideoContainer, MAX_LIVE_DURATION_SECONDS, MIN_LIVE_DURATION_SECONDS,
        },
        photo::download_photo_item,
        platforms::classify_media_url,
        service::{
            apply_no_window, build_hardened_ytdlp_args, classify_ytdlp_error, read_bounded,
            IsolatedYtdlpEnv, MediaProxyGuard, MediaService, MediaToolPaths, YtdlpArgsConfig,
        },
        MediaError,
    },
    models::download_job::{DownloadEngineKind, DownloadJob},
};
use async_trait::async_trait;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use sha2::{Digest, Sha256};
use std::{
    collections::HashSet,
    fs::{self, OpenOptions},
    io::Write,
    path::{Path, PathBuf},
    process::Stdio,
    sync::{Arc, Mutex},
    time::Duration,
};
use tokio::{
    io::{AsyncBufReadExt, BufReader},
    process::Command,
};
use unicode_normalization::UnicodeNormalization;
use uuid::Uuid;

pub const PROGRESS_TEMPLATE_DOWNLOAD: &str = "download:DDPROG %(progress.status)s|%(progress.downloaded_bytes)s|%(progress.total_bytes)s|%(progress.total_bytes_estimate)s|%(progress.speed)s|%(progress.eta)s";
pub const PROGRESS_TEMPLATE_POSTPROCESS: &str =
    "postprocess:DDPP %(progress.status)s|%(progress.postprocessor)s";
pub const PRINT_AFTER_MOVE: &str = "after_move:DDFILE %(filepath)s";

const FFPROBE_TIMEOUT: Duration = Duration::from_secs(60);
const FFPROBE_OUTPUT_LIMIT: usize = 4 * 1024 * 1024;
const MAX_SAFE_BASENAME_LEN: usize = 120;

/// Structured progress event parsed from `yt-dlp` stdout lines.
#[derive(Debug, Clone, PartialEq)]
pub struct MediaProgressEvent {
    pub stage: String,
    pub bytes_downloaded: i64,
    pub total_bytes: Option<i64>,
    pub speed: Option<f64>,
    pub eta: Option<f64>,
    pub indeterminate: bool,
}

/// Stateful line parser for structured `DDPROG`, `DDPP`, `DDFILE`, and post-processing lines.
#[derive(Debug, Default)]
pub struct MediaProgressParser {
    known_total: Option<i64>,
    completed_base: i64,
    current_stream_total: i64,
    current_stream_bytes: i64,
    in_postprocess: bool,
    reported_filepath: Option<PathBuf>,
}

impl MediaProgressParser {
    pub fn new(known_total: Option<u64>) -> Self {
        Self {
            known_total: known_total.and_then(|v| i64::try_from(v).ok()).filter(|&v| v > 0),
            ..Self::default()
        }
    }

    pub fn reported_filepath(&self) -> Option<&Path> {
        self.reported_filepath.as_deref()
    }

    pub fn is_postprocessing(&self) -> bool {
        self.in_postprocess
    }

    pub fn parse_line(&mut self, line: &str) -> Option<MediaProgressEvent> {
        let trimmed = line.trim();
        if trimmed.is_empty() {
            return None;
        }

        if let Some(rest) = trimmed.strip_prefix("DDFILE ") {
            let path = rest.trim();
            if !path.is_empty() {
                self.reported_filepath = Some(PathBuf::from(path));
                self.in_postprocess = true;
                return Some(MediaProgressEvent {
                    stage: "finishing".to_string(),
                    bytes_downloaded: self.completed_base + self.current_stream_bytes,
                    total_bytes: self.known_total,
                    speed: None,
                    eta: None,
                    indeterminate: true,
                });
            }
            return None;
        }

        if let Some(rest) = trimmed.strip_prefix("DDPROG ") {
            return self.parse_ddprog(rest);
        }

        if let Some(rest) = trimmed.strip_prefix("DDPP ") {
            return self.parse_ddpp(rest);
        }

        // Fallback detection for standard yt-dlp post-processor log prefixes.
        let lower = trimmed.to_ascii_lowercase();
        if lower.starts_with("[merger]") || lower.starts_with("[videoremuxer]") {
            self.in_postprocess = true;
            return Some(MediaProgressEvent {
                stage: "merging".to_string(),
                bytes_downloaded: 0,
                total_bytes: None,
                speed: None,
                eta: None,
                indeterminate: true,
            });
        }
        if lower.starts_with("[extractaudio]")
            || lower.starts_with("[ffmpegextractaudio]")
            || lower.starts_with("[ffmpegvideoconvertor]")
        {
            self.in_postprocess = true;
            return Some(MediaProgressEvent {
                stage: "converting".to_string(),
                bytes_downloaded: 0,
                total_bytes: None,
                speed: None,
                eta: None,
                indeterminate: true,
            });
        }
        if lower.starts_with("[ffmpeg") {
            self.in_postprocess = true;
            return Some(MediaProgressEvent {
                stage: "finishing".to_string(),
                bytes_downloaded: 0,
                total_bytes: None,
                speed: None,
                eta: None,
                indeterminate: true,
            });
        }

        None
    }

    fn parse_ddprog(&mut self, payload: &str) -> Option<MediaProgressEvent> {
        let fields: Vec<&str> = payload.split('|').collect();
        if fields.len() < 6 {
            return None;
        }

        let status = fields[0].trim().to_ascii_lowercase();
        let downloaded = parse_opt_i64(fields[1]).unwrap_or(0).max(0);
        let total_exact = parse_opt_i64(fields[2]).filter(|&v| v > 0);
        let total_est = parse_opt_i64(fields[3]).filter(|&v| v > 0);
        let stream_total = total_exact.or(total_est);
        let speed = parse_opt_f64(fields[4]).filter(|&v| v > 0.0);
        let eta = parse_opt_f64(fields[5]).filter(|&v| v >= 0.0);

        if let Some(t) = stream_total {
            if t > self.current_stream_total {
                self.current_stream_total = t;
            }
        }
        self.current_stream_bytes = downloaded;

        let overall_total = self.known_total.or_else(|| {
            if self.current_stream_total > 0 {
                Some(self.completed_base + self.current_stream_total)
            } else {
                None
            }
        });

        if status == "finished" {
            let finished_bytes = self.current_stream_total.max(self.current_stream_bytes);
            self.completed_base += finished_bytes;
            self.current_stream_total = 0;
            self.current_stream_bytes = 0;
            return Some(MediaProgressEvent {
                stage: "downloading".to_string(),
                bytes_downloaded: self.completed_base,
                total_bytes: overall_total.map(|t| t.max(self.completed_base)),
                speed,
                eta: Some(0.0),
                indeterminate: overall_total.is_none(),
            });
        }

        let overall_bytes = self.completed_base + self.current_stream_bytes;
        Some(MediaProgressEvent {
            stage: "downloading".to_string(),
            bytes_downloaded: overall_bytes,
            total_bytes: overall_total,
            speed,
            eta,
            indeterminate: overall_total.is_none(),
        })
    }

    fn parse_ddpp(&mut self, payload: &str) -> Option<MediaProgressEvent> {
        let fields: Vec<&str> = payload.split('|').collect();
        let pp = fields.get(1).copied().unwrap_or("").trim().to_ascii_lowercase();
        self.in_postprocess = true;
        let stage = if pp.contains("merger") || pp.contains("remux") {
            "merging"
        } else if pp.contains("extractaudio") || pp.contains("convert") || pp.contains("audio") {
            "converting"
        } else {
            "finishing"
        };
        Some(MediaProgressEvent {
            stage: stage.to_string(),
            bytes_downloaded: 0,
            total_bytes: None,
            speed: None,
            eta: None,
            indeterminate: true,
        })
    }
}

fn parse_opt_i64(raw: &str) -> Option<i64> {
    let trimmed = raw.trim();
    if trimmed.is_empty()
        || trimmed.eq_ignore_ascii_case("na")
        || trimmed.eq_ignore_ascii_case("none")
    {
        return None;
    }
    trimmed
        .parse::<i64>()
        .ok()
        .or_else(|| trimmed.parse::<f64>().ok().filter(|v| v.is_finite()).map(|v| v as i64))
}

fn parse_opt_f64(raw: &str) -> Option<f64> {
    let trimmed = raw.trim();
    if trimmed.is_empty()
        || trimmed.eq_ignore_ascii_case("na")
        || trimmed.eq_ignore_ascii_case("none")
    {
        return None;
    }
    trimmed.parse::<f64>().ok().filter(|v| v.is_finite())
}

// MARK: - Safe filenames & atomic delivery

pub fn safe_base_name(raw: &str) -> String {
    let normalized: String = raw.nfc().collect();
    let replaced: String = normalized
        .chars()
        .map(|c| {
            if c.is_control() || matches!(c, '/' | '\\' | ':' | '*' | '?' | '"' | '<' | '>' | '|') {
                ' '
            } else {
                c
            }
        })
        .collect();
    let collapsed = replaced.split_whitespace().collect::<Vec<_>>().join(" ");
    let mut trimmed = collapsed
        .trim_matches(|c: char| c.is_whitespace() || c == '.')
        .to_string();

    if trimmed.is_empty() || trimmed == "." || trimmed == ".." {
        trimmed = "video".to_string();
    }

    if trimmed.chars().count() > MAX_SAFE_BASENAME_LEN {
        trimmed = trimmed.chars().take(MAX_SAFE_BASENAME_LEN).collect();
        trimmed = trimmed
            .trim_matches(|c: char| c.is_whitespace() || c == '.')
            .to_string();
        if trimmed.is_empty() {
            trimmed = "video".to_string();
        }
    }

    let lower = trimmed.to_ascii_lowercase();
    let reserved = [
        "con", "prn", "aux", "nul", "com1", "com2", "com3", "com4", "com5", "com6", "com7", "com8",
        "com9", "lpt1", "lpt2", "lpt3", "lpt4", "lpt5", "lpt6", "lpt7", "lpt8", "lpt9",
    ];
    if reserved.contains(&lower.as_str()) {
        trimmed.insert(0, '_');
    }
    trimmed
}

pub fn resolve_destination_path(
    dest_dir: &Path,
    base_name: &str,
    ext: &str,
    allow_overwrite: bool,
) -> PathBuf {
    let safe_base = safe_base_name(base_name);
    let safe_ext = ext
        .trim_matches(|c: char| c.is_whitespace() || c == '.')
        .to_ascii_lowercase();

    let make_path = |counter: usize| -> PathBuf {
        let stem = if counter == 1 {
            safe_base.clone()
        } else {
            format!("{safe_base} ({counter})")
        };
        let filename = if safe_ext.is_empty() {
            stem
        } else {
            format!("{stem}.{safe_ext}")
        };
        dest_dir.join(filename)
    };

    if allow_overwrite {
        return make_path(1);
    }

    let mut counter = 1usize;
    loop {
        let candidate = make_path(counter);
        if !candidate.exists() {
            return candidate;
        }
        counter += 1;
    }
}

pub fn verify_output_in_working_dir(
    reported: &Path,
    working_dir: &Path,
) -> Result<PathBuf, MediaError> {
    let canon_root = fs::canonicalize(working_dir).map_err(|_| MediaError::OutputMissing)?;
    let meta = fs::symlink_metadata(reported).map_err(|_| MediaError::OutputMissing)?;
    if meta.file_type().is_symlink() {
        return Err(MediaError::OutputOutsideWorkingDirectory);
    }
    if !meta.is_file() {
        return Err(MediaError::OutputMissing);
    }
    let canon_file = fs::canonicalize(reported).map_err(|_| MediaError::OutputMissing)?;
    if !canon_file.starts_with(&canon_root) {
        return Err(MediaError::OutputOutsideWorkingDirectory);
    }
    if meta.len() == 0 {
        return Err(MediaError::FileVerificationFailed(
            "the output file is empty.".into(),
        ));
    }
    Ok(canon_file)
}

fn find_output_file_in_working_dir(
    working_dir: &Path,
    reported: Option<&Path>,
) -> Result<PathBuf, MediaError> {
    if let Some(path) = reported {
        let candidate = if path.is_absolute() {
            path.to_path_buf()
        } else {
            working_dir.join(path)
        };
        return verify_output_in_working_dir(&candidate, working_dir);
    }

    let entries = fs::read_dir(working_dir).map_err(|_| MediaError::OutputMissing)?;
    let mut best: Option<(u64, PathBuf)> = None;
    for entry in entries.flatten() {
        let path = entry.path();
        let Some(name) = path.file_name().and_then(|s| s.to_str()) else {
            continue;
        };
        if name.starts_with("cookies-")
            || name.starts_with("captions.")
            || name.starts_with("cover.")
            || name == RESUME_FORMATS_FILENAME
            || is_temp_merge_file(name)
            || is_partial_file(name)
            || is_format_stream_file(name)
        {
            continue;
        }
        if let Ok(meta) = fs::symlink_metadata(&path) {
            if meta.is_file() && !meta.file_type().is_symlink() && meta.len() > 0 {
                if best.as_ref().is_none_or(|(sz, _)| meta.len() > *sz) {
                    best = Some((meta.len(), path));
                }
            }
        }
    }

    let (_, path) = best.ok_or(MediaError::OutputMissing)?;
    verify_output_in_working_dir(&path, working_dir)
}

fn move_file_atomically(
    source: &Path,
    dest: &Path,
    allow_overwrite: bool,
) -> Result<(), MediaError> {
    let parent = dest
        .parent()
        .ok_or_else(|| MediaError::Io("destination has no parent directory".into()))?;
    fs::create_dir_all(parent).map_err(|e| MediaError::Io(e.to_string()))?;

    if !allow_overwrite && dest.exists() {
        return Err(MediaError::DestinationExists(
            dest.to_string_lossy().into_owned(),
        ));
    }

    match fs::rename(source, dest) {
        Ok(()) => Ok(()),
        Err(_) => {
            // Cross-device fallback: copy into hidden staging file in dest dir, verify size, rename.
            let staging = parent.join(format!(".downdone-{}.tmp", Uuid::new_v4()));
            let copy_res = (|| -> Result<(), MediaError> {
                let src_len = fs::metadata(source)
                    .map_err(|e| MediaError::Io(e.to_string()))?
                    .len();
                let copied = fs::copy(source, &staging)
                    .map_err(|e| MediaError::Io(e.to_string()))?;
                if copied != src_len {
                    return Err(MediaError::FileVerificationFailed(
                        "copy verification failed.".into(),
                    ));
                }
                if !allow_overwrite && dest.exists() {
                    return Err(MediaError::DestinationExists(
                        dest.to_string_lossy().into_owned(),
                    ));
                }
                replace_file(&staging, dest).map_err(|e| MediaError::Io(e.to_string()))?;
                let _ = fs::remove_file(source);
                Ok(())
            })();
            if copy_res.is_err() {
                let _ = fs::remove_file(&staging);
            }
            copy_res
        }
    }
}

#[cfg(not(windows))]
fn replace_file(from: &Path, to: &Path) -> std::io::Result<()> {
    fs::rename(from, to)
}

#[cfg(windows)]
fn replace_file(from: &Path, to: &Path) -> std::io::Result<()> {
    use std::os::windows::ffi::OsStrExt;
    use windows_sys::Win32::Storage::FileSystem::{
        MoveFileExW, MOVEFILE_REPLACE_EXISTING, MOVEFILE_WRITE_THROUGH,
    };
    let from_w: Vec<u16> = from.as_os_str().encode_wide().chain(Some(0)).collect();
    let to_w: Vec<u16> = to.as_os_str().encode_wide().chain(Some(0)).collect();
    if unsafe {
        MoveFileExW(
            from_w.as_ptr(),
            to_w.as_ptr(),
            MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH,
        )
    } == 0
    {
        Err(std::io::Error::last_os_error())
    } else {
        Ok(())
    }
}

// MARK: - FFprobe Verification

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ProbedMediaStream {
    pub codec_type: String,
    pub codec_name: Option<String>,
    pub width: Option<u32>,
    pub height: Option<u32>,
    pub rotation: i32,
    pub is_attached_pic: bool,
    pub sample_rate: Option<u32>,
    pub channels: Option<u8>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct ProbedMedia {
    pub format_name: String,
    pub duration: Option<f64>,
    pub streams: Vec<ProbedMediaStream>,
}

pub fn parse_ffprobe_json(raw: &[u8]) -> Result<ProbedMedia, MediaError> {
    let root: Value = serde_json::from_slice(raw)
        .map_err(|e| MediaError::FileVerificationFailed(format!("invalid FFprobe JSON: {e}")))?;
    let raw_streams = root
        .get("streams")
        .and_then(Value::as_array)
        .ok_or_else(|| {
            MediaError::FileVerificationFailed("FFprobe returned no streams.".into())
        })?;

    let streams = raw_streams
        .iter()
        .filter_map(|s| s.as_object())
        .map(|s| {
            let codec_type = s
                .get("codec_type")
                .and_then(Value::as_str)
                .map(|v| v.to_ascii_lowercase())
                .unwrap_or_default();
            let codec_name = s
                .get("codec_name")
                .and_then(Value::as_str)
                .map(|v| v.to_ascii_lowercase());
            let width = value_u32(s.get("width"));
            let height = value_u32(s.get("height"));
            let rotation = extract_rotation(s);
            let is_attached_pic = s
                .get("disposition")
                .and_then(|d| d.get("attached_pic"))
                .and_then(|v| value_u32(Some(v)))
                == Some(1);
            let sample_rate = value_u32(s.get("sample_rate"));
            let channels = value_u32(s.get("channels")).and_then(|v| u8::try_from(v).ok());

            ProbedMediaStream {
                codec_type,
                codec_name,
                width,
                height,
                rotation,
                is_attached_pic,
                sample_rate,
                channels,
            }
        })
        .collect();

    let format_obj = root.get("format");
    let format_name = format_obj
        .and_then(|f| f.get("format_name"))
        .and_then(Value::as_str)
        .map(|v| v.to_ascii_lowercase())
        .unwrap_or_default();
    let duration = value_f64(format_obj.and_then(|f| f.get("duration")));

    Ok(ProbedMedia {
        format_name,
        duration,
        streams,
    })
}

fn value_u32(v: Option<&Value>) -> Option<u32> {
    match v? {
        Value::Number(n) => n.as_u64().and_then(|x| u32::try_from(x).ok()),
        Value::String(s) => s.trim().parse::<u32>().ok(),
        _ => None,
    }
}

fn value_f64(v: Option<&Value>) -> Option<f64> {
    match v? {
        Value::Number(n) => n.as_f64().filter(|f| f.is_finite()),
        Value::String(s) => s.trim().parse::<f64>().ok().filter(|f| f.is_finite()),
        _ => None,
    }
}

fn extract_rotation(stream: &serde_json::Map<String, Value>) -> i32 {
    if let Some(side_data) = stream.get("side_data_list").and_then(Value::as_array) {
        for item in side_data {
            if let Some(rot) = item.get("rotation").and_then(|v| match v {
                Value::Number(n) => n.as_i64().map(|x| x as i32),
                Value::String(s) => s.trim().parse::<i32>().ok(),
                _ => None,
            }) {
                return rot;
            }
        }
    }
    if let Some(rot) = stream
        .get("tags")
        .and_then(|t| t.get("rotate"))
        .and_then(|v| match v {
            Value::Number(n) => n.as_i64().map(|x| x as i32),
            Value::String(s) => s.trim().parse::<i32>().ok(),
            _ => None,
        })
    {
        return rot;
    }
    0
}

pub fn verify_probed_duration(
    probed: &ProbedMedia,
    expected_duration: Option<f64>,
) -> Result<(), MediaError> {
    if let Some(actual) = probed.duration {
        if !actual.is_finite() || actual <= 0.0 {
            return Err(MediaError::FileVerificationFailed(
                "the output file has zero or invalid duration.".into(),
            ));
        }
    }
    let Some(expected) = expected_duration.filter(|e| e.is_finite() && *e >= 15.0) else {
        return Ok(());
    };
    let Some(actual) = probed.duration.filter(|a| a.is_finite() && *a > 0.0) else {
        return Err(MediaError::FileVerificationFailed(
            "FFprobe did not report a valid output duration.".into(),
        ));
    };
    let min_allowed = (expected * 0.90 - 3.0).max(0.0);
    if actual < min_allowed {
        return Err(MediaError::FileVerificationFailed(format!(
            "unexpected end of data ({actual:.1}s of {expected:.1}s)."
        )));
    }
    Ok(())
}

pub fn verify_probed_media(
    probed: &ProbedMedia,
    options: &MediaExportOptions,
    plan: &FormatPlan,
    actual_ext: &str,
) -> Result<(), MediaError> {
    verify_probed_media_with_duration(probed, options, plan, actual_ext, None)
}

pub fn verify_probed_media_with_duration(
    probed: &ProbedMedia,
    options: &MediaExportOptions,
    plan: &FormatPlan,
    actual_ext: &str,
    expected_duration: Option<f64>,
) -> Result<(), MediaError> {
    verify_probed_duration(probed, expected_duration)?;
    let ext = actual_ext
        .trim_matches(|c: char| c.is_whitespace() || c == '.')
        .to_ascii_lowercase();
    if probed.format_name.is_empty() {
        return Err(MediaError::FileVerificationFailed(
            "FFprobe did not detect a valid container format.".into(),
        ));
    }

    match options.mode {
        MediaDownloadMode::Video => {
            let video = probed
                .streams
                .iter()
                .find(|s| s.codec_type == "video" && !s.is_attached_pic)
                .ok_or_else(|| {
                    MediaError::FileVerificationFailed("no video stream found in output file.".into())
                })?;

            if plan.is_limited_metadata || plan.output_container.is_none() {
                let recognized = ["mp4", "mov", "matroska", "webm", "avi", "flv", "mpeg", "ogg", "3gp"]
                    .iter()
                    .any(|f| probed.format_name.contains(f));
                if !recognized {
                    return Err(MediaError::FileVerificationFailed(format!(
                        "unrecognized container format '{}'.",
                        probed.format_name
                    )));
                }
            } else if let Some(container) = plan.output_container {
                let ok = match container {
                    MediaVideoContainer::Mp4 => {
                        matches!(ext.as_str(), "mp4" | "mov" | "m4v")
                            && (probed.format_name.contains("mp4")
                                || probed.format_name.contains("mov"))
                    }
                    MediaVideoContainer::Mkv => {
                        ext == "mkv" && probed.format_name.contains("matroska")
                    }
                    MediaVideoContainer::Webm => {
                        ext == "webm" && probed.format_name.contains("webm")
                    }
                    MediaVideoContainer::Auto => true,
                };
                if !ok {
                    return Err(MediaError::FileVerificationFailed(format!(
                        "container '{}' ({ext}) does not match expected {}.",
                        probed.format_name,
                        container.as_str().to_ascii_uppercase()
                    )));
                }
            }

            let (Some(w), Some(h)) = (video.width.filter(|&x| x > 0), video.height.filter(|&x| x > 0))
            else {
                return Err(MediaError::FileVerificationFailed(
                    "FFprobe did not report valid video dimensions.".into(),
                ));
            };

            let norm_rot = ((video.rotation % 360) + 360) % 360;
            let (disp_w, disp_h) = if norm_rot == 90 || norm_rot == 270 {
                (h, w)
            } else {
                (w, h)
            };

            if let (Some(exp_w), Some(exp_h)) = (plan.expected_width, plan.expected_height) {
                let exp_short = exp_w.min(exp_h);
                let act_short = disp_w.min(disp_h);
                if exp_short.abs_diff(act_short) > 2 {
                    return Err(MediaError::FileVerificationFailed(format!(
                        "actual resolution {disp_w}x{disp_h} ({act_short}p) does not match selected {exp_w}x{exp_h} ({exp_short}p)."
                    )));
                }
            }

            if plan.expects_audio && !probed.streams.iter().any(|s| s.codec_type == "audio") {
                return Err(MediaError::FileVerificationFailed(
                    "output file is missing the expected audio stream.".into(),
                ));
            }
            Ok(())
        }
        MediaDownloadMode::Audio => {
            let audio = probed
                .streams
                .iter()
                .find(|s| s.codec_type == "audio")
                .ok_or_else(|| {
                    MediaError::FileVerificationFailed("no audio stream found in output file.".into())
                })?;

            let has_real_video = probed.streams.iter().any(|s| {
                s.codec_type == "video"
                    && !s.is_attached_pic
                    && !matches!(
                        s.codec_name.as_deref(),
                        Some("mjpeg" | "png" | "bmp" | "gif")
                    )
            });
            if has_real_video {
                return Err(MediaError::FileVerificationFailed(
                    "a video stream was unexpectedly present in the audio output file.".into(),
                ));
            }

            match options.audio_format {
                MediaAudioFormat::Mp3 => {
                    if audio.codec_name.as_deref() != Some("mp3") {
                        return Err(MediaError::FileVerificationFailed(format!(
                            "audio codec '{}' does not match MP3.",
                            audio.codec_name.as_deref().unwrap_or("unknown")
                        )));
                    }
                }
                MediaAudioFormat::M4a => {
                    if !matches!(audio.codec_name.as_deref(), Some("aac" | "alac")) {
                        return Err(MediaError::FileVerificationFailed(format!(
                            "audio codec '{}' does not match M4A/AAC.",
                            audio.codec_name.as_deref().unwrap_or("unknown")
                        )));
                    }
                }
                MediaAudioFormat::Flac => {
                    if audio.codec_name.as_deref() != Some("flac") {
                        return Err(MediaError::FileVerificationFailed(format!(
                            "audio codec '{}' does not match FLAC.",
                            audio.codec_name.as_deref().unwrap_or("unknown")
                        )));
                    }
                }
                MediaAudioFormat::Wav => {
                    if !audio
                        .codec_name
                        .as_deref()
                        .is_some_and(|c| c.starts_with("pcm_"))
                    {
                        return Err(MediaError::FileVerificationFailed(format!(
                            "audio codec '{}' does not match WAV PCM.",
                            audio.codec_name.as_deref().unwrap_or("unknown")
                        )));
                    }
                    if let Some(req_rate) = options.wav_sample_rate {
                        if audio.sample_rate != Some(req_rate) {
                            return Err(MediaError::FileVerificationFailed(format!(
                                "WAV sample rate {:?} does not match requested {req_rate}.",
                                audio.sample_rate
                            )));
                        }
                    }
                    if let Some(req_ch) = options.wav_channels {
                        if audio.channels != Some(req_ch) {
                            return Err(MediaError::FileVerificationFailed(format!(
                                "WAV channels {:?} does not match requested {req_ch}.",
                                audio.channels
                            )));
                        }
                    }
                }
                MediaAudioFormat::Original => {}
            }
            Ok(())
        }
    }
}

async fn run_ffprobe_raw(ffprobe_path: &Path, file_path: &Path) -> Result<ProbedMedia, MediaError> {
    let mut cmd = Command::new(ffprobe_path);
    cmd.args([
        "-v",
        "error",
        "-print_format",
        "json",
        "-show_format",
        "-show_streams",
        "-protocol_whitelist",
        "file",
        "--",
    ])
    .arg(file_path)
    .stdin(Stdio::null())
    .stdout(Stdio::piped())
    .stderr(Stdio::piped())
    .kill_on_drop(true);
    apply_no_window(&mut cmd);

    let mut child = cmd.spawn().map_err(|e| {
        MediaError::FileVerificationFailed(format!("FFprobe failed to start: {e}"))
    })?;

    let stdout_pipe = child
        .stdout
        .take()
        .ok_or_else(|| MediaError::FileVerificationFailed("failed to capture FFprobe stdout".into()))?;
    let stderr_pipe = child
        .stderr
        .take()
        .ok_or_else(|| MediaError::FileVerificationFailed("failed to capture FFprobe stderr".into()))?;

    let fut = async {
        let out_task = tokio::spawn(read_bounded(stdout_pipe, FFPROBE_OUTPUT_LIMIT));
        let err_task = tokio::spawn(read_bounded(stderr_pipe, 64 * 1024));
        let status = child
            .wait()
            .await
            .map_err(|e| MediaError::FileVerificationFailed(e.to_string()))?;
        let (stdout, _) = out_task
            .await
            .map_err(|e| MediaError::FileVerificationFailed(e.to_string()))?
            .map_err(|e| MediaError::FileVerificationFailed(e.to_string()))?;
        let (_stderr, _) = err_task
            .await
            .map_err(|e| MediaError::FileVerificationFailed(e.to_string()))?
            .map_err(|e| MediaError::FileVerificationFailed(e.to_string()))?;
        Ok::<_, MediaError>((status, stdout))
    };

    let (status, stdout) = match tokio::time::timeout(FFPROBE_TIMEOUT, fut).await {
        Ok(res) => res?,
        Err(_) => {
            let _ = child.kill().await;
            return Err(MediaError::FileVerificationFailed(
                "FFprobe timed out.".into(),
            ));
        }
    };

    if !status.success() {
        return Err(MediaError::FileVerificationFailed(
            "FFprobe could not read the output file.".into(),
        ));
    }

    parse_ffprobe_json(&stdout)
}

pub async fn run_ffprobe_verification(
    ffprobe_path: &Path,
    file_path: &Path,
    options: &MediaExportOptions,
    plan: &FormatPlan,
    actual_ext: &str,
) -> Result<ProbedMedia, MediaError> {
    run_ffprobe_verification_with_duration(ffprobe_path, file_path, options, plan, actual_ext, None)
        .await
}

pub async fn run_ffprobe_verification_with_duration(
    ffprobe_path: &Path,
    file_path: &Path,
    options: &MediaExportOptions,
    plan: &FormatPlan,
    actual_ext: &str,
    expected_duration: Option<f64>,
) -> Result<ProbedMedia, MediaError> {
    let probed = run_ffprobe_raw(ffprobe_path, file_path).await?;
    verify_probed_media_with_duration(&probed, options, plan, actual_ext, expected_duration)?;
    Ok(probed)
}

// MARK: - Format Pinning & Directory Sanitization

pub const RESUME_FORMATS_FILENAME: &str = "resume-formats.json";
const MAX_RESUME_FORMATS_BYTES: u64 = 64 * 1024;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MediaPinnedFormats {
    pub video_format_id: Option<String>,
    pub audio_format_id: Option<String>,
}

pub fn load_pinned_formats(working_dir: &Path) -> Option<MediaPinnedFormats> {
    let path = working_dir.join(RESUME_FORMATS_FILENAME);
    let meta = fs::symlink_metadata(&path).ok()?;
    if meta.file_type().is_symlink() || !meta.is_file() || meta.len() > MAX_RESUME_FORMATS_BYTES {
        return None;
    }
    let bytes = fs::read(&path).ok()?;
    let mut pinned: MediaPinnedFormats = serde_json::from_slice(&bytes).ok()?;
    pinned.video_format_id = pinned.video_format_id.filter(|s| !s.trim().is_empty());
    pinned.audio_format_id = pinned.audio_format_id.filter(|s| !s.trim().is_empty());
    if pinned.video_format_id.is_none() && pinned.audio_format_id.is_none() {
        return None;
    }
    Some(pinned)
}

pub fn save_pinned_formats(plan: &FormatPlan, working_dir: &Path) {
    let path = working_dir.join(RESUME_FORMATS_FILENAME);
    if plan.format_selector == "bv*+ba/b" {
        let _ = fs::remove_file(&path);
        return;
    }
    let pinned = MediaPinnedFormats {
        video_format_id: plan.video_format_id.clone(),
        audio_format_id: plan.audio_format_id.clone(),
    };
    if pinned.video_format_id.is_none() && pinned.audio_format_id.is_none() {
        return;
    }
    let Ok(json) = serde_json::to_vec(&pinned) else {
        return;
    };
    let staging = working_dir.join(format!(".resume-formats-{}.tmp", Uuid::new_v4()));
    let mut open = OpenOptions::new();
    open.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        open.mode(0o600);
    }
    let write_res = open.open(&staging).and_then(|mut file| {
        file.write_all(&json)?;
        file.flush()?;
        file.sync_all()
    });
    if write_res.is_ok() {
        if replace_file(&staging, &path).is_err() {
            let _ = fs::remove_file(&staging);
        }
    } else {
        let _ = fs::remove_file(&staging);
    }
}

pub fn clear_pinned_formats(working_dir: &Path) {
    let _ = fs::remove_file(working_dir.join(RESUME_FORMATS_FILENAME));
}

pub fn select_and_persist_format_plan(
    metadata: &MediaMetadata,
    options: &MediaExportOptions,
    working_dir: &Path,
) -> Result<FormatPlan, MediaError> {
    if metadata.is_live {
        return build_format_selector(metadata, options);
    }

    if let Some(pinned) = load_pinned_formats(working_dir) {
        if let Some(pinned_plan) = try_pinned_selection(&pinned, metadata, options) {
            return Ok(pinned_plan);
        }
    }

    let selected = build_format_selector(metadata, options)?;
    save_pinned_formats(&selected, working_dir);
    Ok(selected)
}

fn try_pinned_selection(
    pinned: &MediaPinnedFormats,
    metadata: &MediaMetadata,
    options: &MediaExportOptions,
) -> Option<FormatPlan> {
    let mut pinned_formats: Vec<MediaStreamFormat> = Vec::new();
    match options.mode {
        MediaDownloadMode::Video => {
            let video_id = pinned.video_format_id.as_deref()?;
            let video = metadata
                .formats
                .iter()
                .find(|f| f.format_id == video_id && !f.has_drm && f.has_video())?;
            pinned_formats.push(video.clone());
            if let Some(audio_id) = pinned.audio_format_id.as_deref() {
                let audio = metadata
                    .formats
                    .iter()
                    .find(|f| f.format_id == audio_id && !f.has_drm && f.has_audio())?;
                if audio.format_id != video.format_id {
                    pinned_formats.push(audio.clone());
                }
            }
        }
        MediaDownloadMode::Audio => {
            if pinned.video_format_id.is_some() {
                return None;
            }
            let audio_id = pinned.audio_format_id.as_deref()?;
            let audio = metadata
                .formats
                .iter()
                .find(|f| f.format_id == audio_id && !f.has_drm && f.has_audio())?;
            pinned_formats.push(audio.clone());
        }
    }

    let mut pinned_metadata = metadata.clone();
    pinned_metadata.formats = pinned_formats;
    let plan = build_format_selector(&pinned_metadata, options).ok()?;
    if plan.format_selector == "bv*+ba/b"
        || plan.video_format_id != pinned.video_format_id
        || plan.audio_format_id != pinned.audio_format_id
    {
        return None;
    }
    Some(plan)
}

pub fn unique_directory_key(url: &str, options: &MediaExportOptions) -> String {
    let mode_str = match options.mode {
        MediaDownloadMode::Video => "video",
        MediaDownloadMode::Audio => "audio",
    };
    let mut parts = vec![
        url.to_string(),
        mode_str.to_string(),
        options.quality_id.clone(),
        options.video_container.as_str().to_string(),
        options.audio_format.as_str().to_string(),
        options.mp3_bitrate_kbps.to_string(),
    ];
    for (k, v) in options.to_job_metadata() {
        parts.push(format!("{k}={v}"));
    }
    let raw = parts.join("|");
    let digest = Sha256::digest(raw.as_bytes());
    digest[..8].iter().map(|b| format!("{b:02x}")).collect()
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RecoveredMediaFile {
    pub source: PathBuf,
    pub actual_extension: String,
}

fn is_temp_merge_file(name: &str) -> bool {
    name == "source.temp" || name.starts_with("source.temp.")
}

fn is_partial_file(name: &str) -> bool {
    name.ends_with(".part") || name.ends_with(".ytdl") || name.contains(".part-Frag")
}

fn is_format_stream_file(name: &str) -> bool {
    let Some(rest) = name.strip_prefix("source.") else {
        return false;
    };
    rest.strip_prefix('f')
        .is_some_and(|after_f| after_f.contains('.'))
}

fn is_ignored_helper_file(name: &str) -> bool {
    (name.starts_with("cookies-") && name.ends_with(".txt")) || name == RESUME_FORMATS_FILENAME
}

fn is_finalized_source_candidate(name: &str) -> bool {
    name.starts_with("source.")
        && !is_temp_merge_file(name)
        && !is_partial_file(name)
        && !is_format_stream_file(name)
        && !is_ignored_helper_file(name)
}

fn normalize_ext(raw: &str) -> String {
    raw.trim_matches(|c: char| c.is_whitespace() || c == '.')
        .to_ascii_lowercase()
}

fn chosen_subtitle_language<'a>(
    options: &'a MediaExportOptions,
    available_subtitles: &'a [String],
) -> Option<&'a str> {
    if !options.include_subtitles {
        return None;
    }
    options
        .subtitle_language
        .as_deref()
        .filter(|s| is_valid_language_tag(s))
        .or_else(|| {
            available_subtitles
                .iter()
                .find(|l| l.eq_ignore_ascii_case("en"))
                .or_else(|| available_subtitles.first())
                .map(String::as_str)
        })
}

fn verify_jpg_companion(path: &Path) -> Result<(), MediaError> {
    let mut buf = [0u8; 4];
    let mut file = fs::File::open(path)
        .map_err(|_| MediaError::FileVerificationFailed("cover.jpg".into()))?;
    let n = std::io::Read::read(&mut file, &mut buf)
        .map_err(|_| MediaError::FileVerificationFailed("cover.jpg".into()))?;
    if n < 3 || buf[..3] != [0xFF, 0xD8, 0xFF] {
        return Err(MediaError::FileVerificationFailed("cover.jpg".into()));
    }
    Ok(())
}

fn is_srt_timestamp(raw: &str) -> bool {
    let Some((hms, millis)) = raw.split_once(',') else {
        return false;
    };
    if millis.len() != 3 || !millis.bytes().all(|b| b.is_ascii_digit()) {
        return false;
    }
    let parts: Vec<&str> = hms.split(':').collect();
    parts.len() == 3
        && parts[0].len() >= 2
        && parts[0].bytes().all(|b| b.is_ascii_digit())
        && parts[1].len() == 2
        && parts[1].bytes().all(|b| b.is_ascii_digit())
        && parts[2].len() == 2
        && parts[2].bytes().all(|b| b.is_ascii_digit())
}

fn verify_srt_companion(path: &Path) -> Result<(), MediaError> {
    let mut file = fs::File::open(path)
        .map_err(|_| MediaError::FileVerificationFailed("captions.srt".into()))?;
    let mut buf = vec![0u8; 8192];
    let n = std::io::Read::read(&mut file, &mut buf)
        .map_err(|_| MediaError::FileVerificationFailed("captions.srt".into()))?;
    buf.truncate(n);
    let text = String::from_utf8_lossy(&buf);
    let has_cue = text.lines().any(|line| {
        let trimmed = line.trim();
        let Some((left, right)) = trimmed.split_once(" --> ") else {
            return false;
        };
        let end_ts = right.split_whitespace().next().unwrap_or("");
        is_srt_timestamp(left.trim()) && is_srt_timestamp(end_ts)
    });
    if !has_cue {
        return Err(MediaError::FileVerificationFailed("captions.srt".into()));
    }
    Ok(())
}

async fn verify_raw_source_stream(
    path: &Path,
    tools: &MediaToolPaths,
    options: &MediaExportOptions,
    expected_duration: Option<f64>,
) -> Result<(), MediaError> {
    let meta = fs::symlink_metadata(path)
        .map_err(|_| MediaError::FileVerificationFailed("raw source stream missing.".into()))?;
    if meta.file_type().is_symlink() || !meta.is_file() || meta.len() == 0 {
        return Err(MediaError::FileVerificationFailed(
            "the raw source stream is empty.".into(),
        ));
    }
    if let Some(ffprobe) = &tools.ffprobe {
        let probed = run_ffprobe_raw(ffprobe, path).await?;
        verify_probed_duration(&probed, expected_duration)?;
        match options.mode {
            MediaDownloadMode::Audio => {
                if !probed.streams.iter().any(|s| s.codec_type == "audio") {
                    return Err(MediaError::FileVerificationFailed(
                        "no audio stream found in raw source.".into(),
                    ));
                }
            }
            MediaDownloadMode::Video => {
                if !probed
                    .streams
                    .iter()
                    .any(|s| s.codec_type == "video" && !s.is_attached_pic)
                {
                    return Err(MediaError::FileVerificationFailed(
                        "no video stream found in raw source.".into(),
                    ));
                }
            }
        }
    }
    Ok(())
}

/// Cleans up leftover temporary/truncated files from interrupted post-processing
/// before relaunching `yt-dlp`, or recovers an already-verified output ready for publishing.
pub async fn sanitize_working_directory(
    working_dir: &Path,
    tools: &MediaToolPaths,
    metadata: &MediaMetadata,
    options: &MediaExportOptions,
    plan: &FormatPlan,
) -> Result<Option<RecoveredMediaFile>, MediaError> {
    let Ok(dir_entries) = fs::read_dir(working_dir) else {
        return Ok(None);
    };

    let mut regular_files = Vec::new();
    for entry in dir_entries.flatten() {
        let path = entry.path();
        let Some(name) = path.file_name().and_then(|s| s.to_str()) else {
            continue;
        };
        if name.starts_with('.') {
            continue;
        }
        if is_temp_merge_file(name) {
            if let Ok(temp_meta) = fs::symlink_metadata(&path) {
                if temp_meta.file_type().is_symlink() {
                    if fs::remove_file(&path).is_err() {
                        let _ = fs::remove_dir(&path);
                    }
                } else if !temp_meta.is_dir() {
                    let _ = fs::remove_file(&path);
                } else {
                    let _ = fs::remove_dir_all(&path);
                }
            }
            continue;
        }
        let Ok(meta) = fs::symlink_metadata(&path) else {
            continue;
        };
        if meta.file_type().is_symlink() {
            if fs::remove_file(&path).is_err() {
                let _ = fs::remove_dir(&path);
            }
            continue;
        }
        if meta.is_file() {
            regular_files.push(path);
        }
    }

    let has_partial_or_stream_files = regular_files.iter().any(|path| {
        path.file_name()
            .and_then(|s| s.to_str())
            .is_some_and(|name| is_partial_file(name) || is_format_stream_file(name))
    });
    let final_candidates: Vec<PathBuf> = regular_files
        .into_iter()
        .filter(|path| {
            path.file_name()
                .and_then(|s| s.to_str())
                .is_some_and(is_finalized_source_candidate)
        })
        .collect();

    if has_partial_or_stream_files {
        for candidate in final_candidates {
            let _ = fs::remove_file(candidate);
        }
        return Ok(None);
    }

    if final_candidates.is_empty() {
        return Ok(None);
    }

    let expected_duration = if metadata.is_live {
        None
    } else {
        metadata.duration_seconds
    };
    let target_ext = normalize_ext(&plan.expected_extension);
    let raw_source_ext: Option<String> = if options.mode == MediaDownloadMode::Audio
        && plan.extract_audio
    {
        plan.audio_format_id
            .as_deref()
            .and_then(|id| metadata.formats.iter().find(|f| f.format_id == id))
            .map(|f| normalize_ext(&f.ext))
    } else if options.mode == MediaDownloadMode::Video
        && plan.remux_video.is_some()
        && plan.audio_format_id.is_none()
    {
        plan.video_format_id
            .as_deref()
            .and_then(|id| metadata.formats.iter().find(|f| f.format_id == id))
            .map(|f| normalize_ext(&f.ext))
    } else {
        None
    };

    if final_candidates.len() > 1 {
        if let Some(ref raw_ext) = raw_source_ext {
            if !raw_ext.is_empty() && *raw_ext != target_ext {
                let raw_matches: Vec<&PathBuf> = final_candidates
                    .iter()
                    .filter(|p| {
                        p.extension()
                            .and_then(|e| e.to_str())
                            .is_some_and(|e| normalize_ext(e) == *raw_ext)
                    })
                    .collect();
                if raw_matches.len() == 1 {
                    let preserved = raw_matches[0].clone();
                    for candidate in &final_candidates {
                        if candidate != &preserved {
                            let _ = fs::remove_file(candidate);
                        }
                    }
                    if verify_raw_source_stream(&preserved, tools, options, expected_duration)
                        .await
                        .is_err()
                    {
                        let _ = fs::remove_file(&preserved);
                    }
                    return Ok(None);
                }
            }
        }
        for candidate in final_candidates {
            let _ = fs::remove_file(candidate);
        }
        return Ok(None);
    }

    let candidate = &final_candidates[0];
    let candidate_ext = candidate
        .extension()
        .and_then(|e| e.to_str())
        .map(normalize_ext)
        .unwrap_or_default();

    if let Some(ref raw_ext) = raw_source_ext {
        if !raw_ext.is_empty() && candidate_ext == *raw_ext && candidate_ext != target_ext {
            if verify_raw_source_stream(candidate, tools, options, expected_duration)
                .await
                .is_err()
            {
                let _ = fs::remove_file(candidate);
            }
            return Ok(None);
        }
    }

    let candidate_ok = fs::symlink_metadata(candidate)
        .is_ok_and(|m| m.is_file() && !m.file_type().is_symlink() && m.len() > 0);
    if !candidate_ok {
        let _ = fs::remove_file(candidate);
        return Ok(None);
    }

    let verify_res = if let Some(ffprobe) = &tools.ffprobe {
        run_ffprobe_verification_with_duration(
            ffprobe,
            candidate,
            options,
            plan,
            &candidate_ext,
            expected_duration,
        )
        .await
        .map(|_| ())
    } else if target_ext.is_empty()
        || plan.is_limited_metadata
        || candidate_ext == target_ext
        || (target_ext == "m4a" && candidate_ext == "mp4")
    {
        Ok(())
    } else {
        Err(MediaError::FileVerificationFailed(
            "output extension does not match expected format.".into(),
        ))
    };

    if verify_res.is_err() {
        let _ = fs::remove_file(candidate);
        return Ok(None);
    }

    if let Some(lang) = chosen_subtitle_language(options, &metadata.subtitle_languages) {
        let sub_path = working_dir.join(format!("captions.{lang}.srt"));
        let sub_ok = verify_output_in_working_dir(&sub_path, working_dir)
            .and_then(|verified| verify_srt_companion(&verified));
        if sub_ok.is_err() {
            let _ = fs::remove_file(&sub_path);
            let _ = fs::remove_file(candidate);
            return Ok(None);
        }
    }

    if options.include_thumbnail {
        let cover_path = working_dir.join("cover.jpg");
        if cover_path.exists() || metadata.thumbnail_url.is_some() {
            let cover_ok = verify_output_in_working_dir(&cover_path, working_dir)
                .and_then(|verified| verify_jpg_companion(&verified));
            if cover_ok.is_err() {
                let _ = fs::remove_file(&cover_path);
                let _ = fs::remove_file(candidate);
                return Ok(None);
            }
        }
    }

    Ok(Some(RecoveredMediaFile {
        source: candidate.clone(),
        actual_extension: if candidate_ext.is_empty() {
            target_ext
        } else {
            candidate_ext
        },
    }))
}

// MARK: - Download arguments builder

#[allow(clippy::too_many_arguments)]
pub fn build_download_args(
    tools: &MediaToolPaths,
    url: &str,
    working_dir: &Path,
    plan: &FormatPlan,
    options: &MediaExportOptions,
    proxy_url: Option<&str>,
    cookie_file: Option<&Path>,
    is_live: bool,
    available_subtitles: &[String],
) -> Vec<String> {
    let mut extra = vec![
        "--no-quiet".to_string(),
        "--newline".to_string(),
        "--no-colors".to_string(),
        "--no-simulate".to_string(),
        "--no-overwrites".to_string(),
        if is_live {
            "--no-continue".to_string()
        } else {
            "--continue".to_string()
        },
        "--paths".to_string(),
        working_dir.to_string_lossy().into_owned(),
        "--output".to_string(),
        "source.%(ext)s".to_string(),
        "-f".to_string(),
        plan.format_selector.clone(),
        "--progress-template".to_string(),
        PROGRESS_TEMPLATE_DOWNLOAD.to_string(),
        "--progress-template".to_string(),
        PROGRESS_TEMPLATE_POSTPROCESS.to_string(),
        "--print".to_string(),
        PRINT_AFTER_MOVE.to_string(),
    ];

    if is_live {
        let secs = options
            .live_duration_seconds
            .unwrap_or(1800)
            .clamp(MIN_LIVE_DURATION_SECONDS, MAX_LIVE_DURATION_SECONDS);
        extra.extend([
            "--no-live-from-start".to_string(),
            "--no-hls-use-mpegts".to_string(),
            "--downloader-args".to_string(),
            format!("ffmpeg_o:-t {secs}"),
        ]);
        if plan.is_hls {
            extra.extend([
                "--downloader-args".to_string(),
                "ffmpeg_i:-live_start_index -2 -dts_delta_threshold 1".to_string(),
            ]);
        }
    }

    if let Some(lang) = chosen_subtitle_language(options, available_subtitles) {
        extra.extend([
            "--write-subs".to_string(),
            "--write-auto-subs".to_string(),
            "--sub-langs".to_string(),
            lang.to_string(),
            "--sub-format".to_string(),
            "srt/vtt/ass/ttml".to_string(),
            "--convert-subs".to_string(),
            "srt".to_string(),
            "--output".to_string(),
            "subtitle:captions.%(ext)s".to_string(),
        ]);
    }

    if options.include_thumbnail {
        extra.extend([
            "--write-thumbnail".to_string(),
            "--convert-thumbnails".to_string(),
            "jpg".to_string(),
            "--output".to_string(),
            "thumbnail:cover.%(ext)s".to_string(),
        ]);
    }

    if let Some(merge_fmt) = &plan.merge_output_format {
        extra.push("--merge-output-format".to_string());
        extra.push(merge_fmt.clone());
    }
    if let Some(remux_fmt) = &plan.remux_video {
        extra.push("--remux-video".to_string());
        extra.push(remux_fmt.clone());
    }
    if plan.extract_audio {
        extra.push("-x".to_string());
        if let Some(audio_fmt) = &plan.audio_format {
            extra.push("--audio-format".to_string());
            extra.push(audio_fmt.clone());
        }
        if let Some(audio_q) = &plan.audio_quality {
            extra.push("--audio-quality".to_string());
            extra.push(audio_q.clone());
        }
    }
    for ppa in &plan.postprocessor_args {
        extra.push("--postprocessor-args".to_string());
        extra.push(ppa.clone());
    }

    build_hardened_ytdlp_args(&YtdlpArgsConfig {
        tools,
        proxy_url,
        cookie_file,
        is_live,
        no_playlist: true,
        extra_args: &extra,
        url,
    })
}

// MARK: - YtdlpDownloadEngine

/// Media download engine executing `yt-dlp`, `FFmpeg`, and post-download `FFprobe` verification.
pub struct YtdlpDownloadEngine {
    service: Arc<MediaService>,
    work_root: PathBuf,
    non_pausable_jobs: Mutex<HashSet<Uuid>>,
    active_directories: Mutex<HashSet<PathBuf>>,
}

struct ActiveDirGuard<'a> {
    active: &'a Mutex<HashSet<PathBuf>>,
    dir: PathBuf,
    temporary: bool,
}

impl Drop for ActiveDirGuard<'_> {
    fn drop(&mut self) {
        self.active
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(&self.dir);
        if self.temporary {
            let _ = fs::remove_dir_all(&self.dir);
        }
    }
}

impl YtdlpDownloadEngine {
    /// Creates a new `YtdlpDownloadEngine` storing per-job partial files under `<app_support>/MediaWork`.
    pub fn new(service: Arc<MediaService>, app_support_dir: impl AsRef<Path>) -> Self {
        Self {
            service,
            work_root: app_support_dir.as_ref().join("MediaWork"),
            non_pausable_jobs: Mutex::new(HashSet::new()),
            active_directories: Mutex::new(HashSet::new()),
        }
    }

    pub fn work_root(&self) -> &Path {
        &self.work_root
    }

    pub fn job_work_dir(&self, job_id: Uuid) -> PathBuf {
        self.work_root.join(job_id.to_string())
    }

    fn resolve_resume_dir(
        &self,
        job: &DownloadJob,
        normalized_url: &str,
        options: &MediaExportOptions,
    ) -> PathBuf {
        if let Some(tid) = job
            .persisted
            .metadata
            .get("mediaTransferID")
            .and_then(|raw| Uuid::parse_str(raw.trim()).ok())
        {
            return self.work_root.join(tid.to_string());
        }
        let id_dir = self.job_work_dir(job.persisted.id);
        let legacy_dir = self
            .work_root
            .join(unique_directory_key(normalized_url, options));
        if !id_dir.exists() && legacy_dir.is_dir() {
            legacy_dir
        } else {
            id_dir
        }
    }

    fn mark_non_pausable(&self, job_id: Uuid) {
        self.non_pausable_jobs
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(job_id);
    }

    fn clear_non_pausable(&self, job_id: Uuid) {
        self.non_pausable_jobs
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(&job_id);
    }

    fn is_non_pausable(&self, job_id: Uuid) -> bool {
        self.non_pausable_jobs
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .contains(&job_id)
    }

    async fn run_ytdlp_download(
        &self,
        job_id: Uuid,
        url: &str,
        platform: crate::media::platforms::MediaPlatform,
        working_dir: &Path,
        plan: &FormatPlan,
        options: &MediaExportOptions,
        is_live: bool,
        available_subtitles: &[String],
        control: &JobControl,
        on_progress: &ProgressSink,
    ) -> Result<RunOutcome, MediaError> {
        let proxy_guard = self.service.acquire_proxy().await?;
        let env = IsolatedYtdlpEnv::create(self.service.temp_root())?;
        let temp_cookie = self
            .service
            .cookies()
            .materialize_temp_cookie_file(platform.family(), env.root())?;

        let args = build_download_args(
            self.service.tools(),
            url,
            working_dir,
            plan,
            options,
            proxy_guard.as_ref().map(MediaProxyGuard::proxy_url),
            temp_cookie.as_ref().map(|c| c.path()),
            is_live,
            available_subtitles,
        );

        let mut cmd = Command::new(&self.service.tools().yt_dlp);
        cmd.args(&args)
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .kill_on_drop(true);
        apply_no_window(&mut cmd);
        env.apply(
            &mut cmd,
            self.service.tools(),
            proxy_guard.as_ref().map(MediaProxyGuard::proxy_url),
        );

        let mut child = cmd
            .spawn()
            .map_err(|e| MediaError::ToolUnavailable(format!("failed to start yt-dlp: {e}")))?;

        let stdout_pipe = child
            .stdout
            .take()
            .ok_or_else(|| MediaError::Io("failed to capture yt-dlp stdout".into()))?;
        let stderr_pipe = child
            .stderr
            .take()
            .ok_or_else(|| MediaError::Io("failed to capture yt-dlp stderr".into()))?;

        let stderr_task = tokio::spawn(read_bounded(stderr_pipe, 512 * 1024));
        let mut stdout_lines = BufReader::new(stdout_pipe).lines();
        let mut parser = MediaProgressParser::new(if is_live { None } else { plan.estimated_size_bytes });
        let mut stdout_tail = Vec::<String>::new();

        loop {
            tokio::select! {
                _ = control.cancelled() => {
                    let _ = child.kill().await;
                    let _ = child.wait().await;
                    return Ok(RunOutcome::Cancelled);
                }
                _ = control.terminated() => {
                    let _ = child.kill().await;
                    let _ = child.wait().await;
                    return Ok(RunOutcome::Paused);
                }
                _ = control.paused(), if !parser.is_postprocessing() && !is_live => {
                    let _ = child.kill().await;
                    let _ = child.wait().await;
                    return Ok(RunOutcome::Paused);
                }
                line_res = stdout_lines.next_line() => {
                    match line_res {
                        Ok(Some(line)) => {
                            if stdout_tail.len() >= 32 {
                                stdout_tail.remove(0);
                            }
                            stdout_tail.push(line.clone());

                            if let Some(ev) = parser.parse_line(&line) {
                                if matches!(ev.stage.as_str(), "merging" | "converting" | "verifying" | "finishing") {
                                    self.mark_non_pausable(job_id);
                                }
                                on_progress(DownloadEngineProgress {
                                    bytes_downloaded: ev.bytes_downloaded,
                                    total_bytes: ev.total_bytes,
                                    speed: ev.speed,
                                    eta: ev.eta,
                                    stage: Some(ev.stage),
                                    indeterminate: ev.indeterminate,
                                    ..Default::default()
                                });
                            }
                        }
                        Ok(None) => break,
                        Err(e) => {
                            let _ = child.kill().await;
                            return Err(MediaError::Io(e.to_string()));
                        }
                    }
                }
            }
        }

        let status = tokio::select! {
            res = child.wait() => res.map_err(|e| MediaError::Io(e.to_string()))?,
            _ = control.cancelled() => {
                let _ = child.kill().await;
                let _ = child.wait().await;
                return Ok(RunOutcome::Cancelled);
            }
            _ = control.terminated() => {
                let _ = child.kill().await;
                let _ = child.wait().await;
                return Ok(RunOutcome::Paused);
            }
            _ = control.paused(), if !parser.is_postprocessing() && !is_live => {
                let _ = child.kill().await;
                let _ = child.wait().await;
                return Ok(RunOutcome::Paused);
            }
        };

        let (stderr_bytes, _) = stderr_task
            .await
            .map_err(|e| MediaError::Io(e.to_string()))?
            .map_err(|e| MediaError::Io(e.to_string()))?;

        if !status.success() {
            if control.is_cancelled() {
                return Ok(RunOutcome::Cancelled);
            }
            if control.is_terminating() {
                return Ok(RunOutcome::Paused);
            }
            if control.is_paused() && !parser.is_postprocessing() && !is_live {
                return Ok(RunOutcome::Paused);
            }
            let stderr_str = String::from_utf8_lossy(&stderr_bytes);
            let stdout_str = stdout_tail.join("\n");
            return Err(classify_ytdlp_error(&stderr_str, &stdout_str, platform));
        }

        Ok(RunOutcome::Finished {
            reported_filepath: parser.reported_filepath().map(Path::to_path_buf),
        })
    }

    fn finalize_downloaded_media(
        &self,
        source_file: &Path,
        actual_ext: &str,
        work_dir: &Path,
        job: &DownloadJob,
        fallback_title: &str,
        on_progress: &ProgressSink,
    ) -> Result<(), MediaError> {
        self.mark_non_pausable(job.persisted.id);
        on_progress(DownloadEngineProgress {
            bytes_downloaded: 0,
            total_bytes: None,
            stage: Some("finishing".to_string()),
            indeterminate: true,
            ..Default::default()
        });

        let local_target = PathBuf::from(&job.persisted.local_path);
        let (dest_dir, base_name) = if local_target.is_dir() || job.persisted.is_directory {
            let name = if !job.persisted.name.trim().is_empty() {
                job.persisted.name.clone()
            } else {
                fallback_title.to_string()
            };
            (local_target, name)
        } else {
            let parent = local_target
                .parent()
                .filter(|p| !p.as_os_str().is_empty())
                .map(Path::to_path_buf)
                .unwrap_or_else(|| PathBuf::from("."));
            let stem = local_target
                .file_stem()
                .and_then(|s| s.to_str())
                .filter(|s| !s.is_empty())
                .map(ToOwned::to_owned)
                .unwrap_or_else(|| {
                    if !job.persisted.name.trim().is_empty() {
                        job.persisted.name.clone()
                    } else {
                        fallback_title.to_string()
                    }
                });
            (parent, stem)
        };

        let destination = resolve_destination_path(
            &dest_dir,
            &base_name,
            actual_ext,
            job.persisted.allow_overwrite,
        );

        move_file_atomically(source_file, &destination, job.persisted.allow_overwrite)?;
        move_companion_files(work_dir, &destination, job.persisted.allow_overwrite);

        let final_size = fs::metadata(&destination)
            .map_err(|e| MediaError::FileVerificationFailed(e.to_string()))?
            .len();
        if final_size == 0 {
            return Err(MediaError::FileVerificationFailed(
                "final file is empty after moving.".into(),
            ));
        }

        let delivered_name = destination
            .file_name()
            .and_then(|s| s.to_str())
            .map(ToOwned::to_owned);
        on_progress(DownloadEngineProgress {
            bytes_downloaded: i64::try_from(final_size).unwrap_or(i64::MAX),
            total_bytes: Some(i64::try_from(final_size).unwrap_or(i64::MAX)),
            stage: Some("finishing".to_string()),
            indeterminate: false,
            delivered_name,
            delivered_destination: Some(destination),
            delivered_is_directory: Some(false),
            ..Default::default()
        });

        let _ = fs::remove_dir_all(work_dir);
        Ok(())
    }

    async fn execute_inner(
        &self,
        job: &DownloadJob,
        control: JobControl,
        on_progress: ProgressSink,
    ) -> Result<DownloadExecutionOutcome, MediaError> {
        let matched = classify_media_url(&job.persisted.source_path)
            .ok_or(MediaError::UnsupportedPlatform)?;
        let options = job
            .persisted
            .media_options_json
            .as_deref()
            .and_then(|raw| serde_json::from_str::<MediaExportOptions>(raw).ok())
            .unwrap_or_else(|| MediaExportOptions::from_job_metadata(&job.persisted.metadata));
        if let Some(photo_index) = options.photo_index {
            if control.is_cancelled() {
                return Ok(DownloadExecutionOutcome::Cancelled);
            }
            if control.is_terminating() {
                return Ok(DownloadExecutionOutcome::Paused);
            }
            self.mark_non_pausable(job.persisted.id);
            on_progress(DownloadEngineProgress {
                bytes_downloaded: 0,
                total_bytes: job.persisted.expected_size,
                stage: Some("downloading".to_string()),
                indeterminate: true,
                ..Default::default()
            });

            let local_target = PathBuf::from(&job.persisted.local_path);
            let (dest_dir, base_name) = if local_target.is_dir() || job.persisted.is_directory {
                (local_target, job.persisted.name.clone())
            } else {
                let parent = local_target
                    .parent()
                    .filter(|p| !p.as_os_str().is_empty())
                    .map(Path::to_path_buf)
                    .unwrap_or_else(|| PathBuf::from("."));
                let stem = local_target
                    .file_stem()
                    .and_then(|s| s.to_str())
                    .filter(|s| !s.is_empty())
                    .map(ToOwned::to_owned)
                    .unwrap_or_else(|| job.persisted.name.clone());
                (parent, stem)
            };

            let (destination, final_size) = tokio::select! {
                _ = control.cancelled() => return Ok(DownloadExecutionOutcome::Cancelled),
                _ = control.terminated() => return Ok(DownloadExecutionOutcome::Paused),
                res = download_photo_item(
                    &matched.normalized_url,
                    photo_index,
                    &dest_dir,
                    &base_name,
                    job.persisted.allow_overwrite,
                ) => res?,
            };

            if control.is_cancelled() {
                return Ok(DownloadExecutionOutcome::Cancelled);
            }

            let delivered_name = destination
                .file_name()
                .and_then(|s| s.to_str())
                .map(ToOwned::to_owned);
            let final_i64 = i64::try_from(final_size).unwrap_or(i64::MAX);
            on_progress(DownloadEngineProgress {
                bytes_downloaded: final_i64,
                total_bytes: Some(final_i64),
                stage: Some("finishing".to_string()),
                indeterminate: false,
                delivered_name,
                delivered_destination: Some(destination),
                delivered_is_directory: Some(false),
                ..Default::default()
            });
            return Ok(DownloadExecutionOutcome::Completed);
        }

        let requested_live = options.live_duration_seconds.is_some();

        if control.is_cancelled() {
            return Ok(DownloadExecutionOutcome::Cancelled);
        }
        if control.is_terminating() || (control.is_paused() && !requested_live) {
            return Ok(DownloadExecutionOutcome::Paused);
        }

        on_progress(DownloadEngineProgress {
            bytes_downloaded: 0,
            total_bytes: job.persisted.expected_size,
            stage: Some("preparing".to_string()),
            indeterminate: true,
            ..Default::default()
        });

        let mut used_cache = !requested_live
            && self
                .service
                .cache()
                .get(&matched.normalized_url, matched.platform)
                .is_some();

        let mut metadata = tokio::select! {
            biased;
            _ = control.cancelled() => return Ok(DownloadExecutionOutcome::Cancelled),
            _ = control.terminated() => return Ok(DownloadExecutionOutcome::Paused),
            res = async {
                if requested_live {
                    self.service
                        .probe_metadata_uncached(&matched.normalized_url)
                        .await
                } else {
                    self.service.probe_metadata(&matched.normalized_url).await
                }
            } => res?,
        };

        if requested_live && !metadata.is_live {
            return Err(MediaError::Unavailable(
                "This live broadcast has ended.".into(),
            ));
        }

        let mut plan = match build_format_selector(&metadata, &options) {
            Ok(p) => p,
            Err(_) if used_cache => {
                used_cache = false;
                self.service
                    .cache()
                    .invalidate_url(&matched.normalized_url, matched.platform);
                metadata = tokio::select! {
                    biased;
                    _ = control.cancelled() => return Ok(DownloadExecutionOutcome::Cancelled),
                    _ = control.terminated() => return Ok(DownloadExecutionOutcome::Paused),
                    res = self.service.probe_metadata_uncached(&matched.normalized_url) => res?,
                };
                build_format_selector(&metadata, &options)?
            }
            Err(e) => return Err(e),
        };

        if control.is_cancelled() {
            return Ok(DownloadExecutionOutcome::Cancelled);
        }
        if control.is_terminating() || (control.is_paused() && !metadata.is_live) {
            return Ok(DownloadExecutionOutcome::Paused);
        }

        let resume_dir = self.resolve_resume_dir(job, &matched.normalized_url, &options);
        let (work_dir, temporary) = {
            let mut active = self
                .active_directories
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            let temp = metadata.is_live || active.contains(&resume_dir);
            let dir = if temp {
                self.work_root.join(Uuid::new_v4().to_string())
            } else {
                resume_dir
            };
            active.insert(dir.clone());
            (dir, temp)
        };
        let _active_guard = ActiveDirGuard {
            active: &self.active_directories,
            dir: work_dir.clone(),
            temporary,
        };
        ensure_private_dir(&work_dir)?;

        if !metadata.is_live {
            plan = select_and_persist_format_plan(&metadata, &options, &work_dir)?;
            if !temporary {
                if let Some(recovered) = sanitize_working_directory(
                    &work_dir,
                    self.service.tools(),
                    &metadata,
                    &options,
                    &plan,
                )
                .await?
                {
                    if control.is_cancelled() {
                        return Ok(DownloadExecutionOutcome::Cancelled);
                    }
                    if control.is_terminating() {
                        return Ok(DownloadExecutionOutcome::Paused);
                    }
                    self.finalize_downloaded_media(
                        &recovered.source,
                        &recovered.actual_extension,
                        &work_dir,
                        job,
                        &metadata.title,
                        &on_progress,
                    )?;
                    return Ok(DownloadExecutionOutcome::Completed);
                }
            }
        }

        let run_result = self
            .run_ytdlp_download(
                job.persisted.id,
                &matched.normalized_url,
                matched.platform,
                &work_dir,
                &plan,
                &options,
                metadata.is_live,
                &metadata.subtitle_languages,
                &control,
                &on_progress,
            )
            .await;

        let reported_filepath = match run_result {
            Ok(RunOutcome::Cancelled) => return Ok(DownloadExecutionOutcome::Cancelled),
            Ok(RunOutcome::Paused) => return Ok(DownloadExecutionOutcome::Paused),
            Ok(RunOutcome::Finished { reported_filepath }) => reported_filepath,
            Err(err) if used_cache && err.is_format_unavailable() => {
                // Single fresh re-probe and retry when cached format IDs expired.
                self.service
                    .cache()
                    .invalidate_url(&matched.normalized_url, matched.platform);
                if !metadata.is_live {
                    clear_pinned_formats(&work_dir);
                }
                on_progress(DownloadEngineProgress {
                    bytes_downloaded: 0,
                    total_bytes: job.persisted.expected_size,
                    stage: Some("preparing".to_string()),
                    indeterminate: true,
                    ..Default::default()
                });
                metadata = tokio::select! {
                    biased;
                    _ = control.cancelled() => return Ok(DownloadExecutionOutcome::Cancelled),
                    _ = control.terminated() => return Ok(DownloadExecutionOutcome::Paused),
                    res = self.service.probe_metadata_uncached(&matched.normalized_url) => res?,
                };
                plan = if metadata.is_live {
                    build_format_selector(&metadata, &options)?
                } else {
                    select_and_persist_format_plan(&metadata, &options, &work_dir)?
                };
                if !metadata.is_live && !temporary {
                    let _ = sanitize_working_directory(
                        &work_dir,
                        self.service.tools(),
                        &metadata,
                        &options,
                        &plan,
                    )
                    .await?;
                }
                match self
                    .run_ytdlp_download(
                        job.persisted.id,
                        &matched.normalized_url,
                        matched.platform,
                        &work_dir,
                        &plan,
                        &options,
                        metadata.is_live,
                        &metadata.subtitle_languages,
                        &control,
                        &on_progress,
                    )
                    .await?
                {
                    RunOutcome::Cancelled => return Ok(DownloadExecutionOutcome::Cancelled),
                    RunOutcome::Paused => return Ok(DownloadExecutionOutcome::Paused),
                    RunOutcome::Finished { reported_filepath } => reported_filepath,
                }
            }
            Err(err) => return Err(err),
        };

        if control.is_cancelled() {
            return Ok(DownloadExecutionOutcome::Cancelled);
        }
        if control.is_terminating() {
            return Ok(DownloadExecutionOutcome::Paused);
        }

        let source_file = find_output_file_in_working_dir(&work_dir, reported_filepath.as_deref())?;
        let actual_ext = source_file
            .extension()
            .and_then(|e| e.to_str())
            .filter(|e| !e.is_empty())
            .unwrap_or(&plan.expected_extension)
            .to_ascii_lowercase();

        // Post-download FFprobe verification when ffprobe binary is available.
        self.mark_non_pausable(job.persisted.id);
        on_progress(DownloadEngineProgress {
            bytes_downloaded: 0,
            total_bytes: None,
            stage: Some("verifying".to_string()),
            indeterminate: true,
            ..Default::default()
        });

        let expected_duration = if metadata.is_live {
            None
        } else {
            metadata.duration_seconds
        };
        if let Some(ffprobe) = &self.service.tools().ffprobe {
            run_ffprobe_verification_with_duration(
                ffprobe,
                &source_file,
                &options,
                &plan,
                &actual_ext,
                expected_duration,
            )
            .await?;
        }

        if control.is_cancelled() {
            return Ok(DownloadExecutionOutcome::Cancelled);
        }
        if control.is_terminating() {
            return Ok(DownloadExecutionOutcome::Paused);
        }

        self.finalize_downloaded_media(
            &source_file,
            &actual_ext,
            &work_dir,
            job,
            &metadata.title,
            &on_progress,
        )?;
        Ok(DownloadExecutionOutcome::Completed)
    }
    fn remove_work_dirs_safely(&self, dir_names: &[String]) {
        let Ok(root_meta) = fs::symlink_metadata(&self.work_root) else {
            return;
        };
        if root_meta.file_type().is_symlink() || !root_meta.is_dir() {
            return;
        }
        let Ok(canon_root) = fs::canonicalize(&self.work_root) else {
            return;
        };

        let (active_paths, active_canon): (HashSet<PathBuf>, HashSet<PathBuf>) = {
            let guard = self
                .active_directories
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            let paths = guard.iter().cloned().collect();
            let canons = guard.iter().filter_map(|p| fs::canonicalize(p).ok()).collect();
            (paths, canons)
        };

        for dir_name in dir_names {
            if dir_name.is_empty()
                || dir_name == "."
                || dir_name == ".."
                || dir_name.contains('/')
                || dir_name.contains('\\')
                || dir_name.contains('\0')
            {
                continue;
            }
            let candidate = self.work_root.join(dir_name);
            if candidate.parent() != Some(self.work_root.as_path()) || candidate == self.work_root {
                continue;
            }
            if active_paths.contains(&candidate) {
                continue;
            }
            let Ok(cand_meta) = fs::symlink_metadata(&candidate) else {
                continue;
            };
            if cand_meta.file_type().is_symlink() || !cand_meta.is_dir() {
                continue;
            }
            let Ok(canon_cand) = fs::canonicalize(&candidate) else {
                continue;
            };
            if canon_cand.parent() != Some(canon_root.as_path()) || canon_cand == canon_root {
                continue;
            }
            if active_canon.contains(&canon_cand) {
                continue;
            }
            let _ = fs::remove_dir_all(&candidate);
        }
    }
}

fn move_companion_files(work_dir: &Path, destination: &Path, allow_overwrite: bool) {
    let Some(dest_dir) = destination.parent() else {
        return;
    };
    let Some(stem) = destination.file_stem().and_then(|s| s.to_str()) else {
        return;
    };
    let Ok(entries) = fs::read_dir(work_dir) else {
        return;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        let Some(name) = path.file_name().and_then(|s| s.to_str()) else {
            continue;
        };
        let target_name = if let Some(rest) = name.strip_prefix("captions.") {
            if rest.ends_with(".srt") {
                Some(format!("{stem}.{rest}"))
            } else {
                None
            }
        } else if name == "cover.jpg" {
            Some(format!("{stem}.cover.jpg"))
        } else {
            None
        };
        if let Some(target_name) = target_name {
            if verify_output_in_working_dir(&path, work_dir).is_ok() {
                let target = dest_dir.join(target_name);
                let _ = move_file_atomically(&path, &target, allow_overwrite);
            }
        }
    }
}

enum RunOutcome {
    Finished { reported_filepath: Option<PathBuf> },
    Paused,
    Cancelled,
}

#[async_trait]
impl DownloadEngine for YtdlpDownloadEngine {
    fn kind(&self) -> DownloadEngineKind {
        DownloadEngineKind::Ytdlp
    }

    fn supports_pause(&self, job: &DownloadJob) -> bool {
        let meta = &job.persisted.metadata;
        if meta.contains_key("mediaLiveMinutes")
            || meta.contains_key("mediaLiveDurationSeconds")
            || meta.contains_key("mediaPhotoIndex")
        {
            return false;
        }
        if job
            .persisted
            .media_options_json
            .as_deref()
            .and_then(|raw| serde_json::from_str::<MediaExportOptions>(raw).ok())
            .is_some_and(|opts| opts.photo_index.is_some())
        {
            return false;
        }
        if matches!(
            job.stage.as_deref(),
            Some("merging" | "converting" | "verifying" | "finishing")
        ) {
            return false;
        }
        !self.is_non_pausable(job.persisted.id)
    }

    fn has_resumable_state(&self, job_id: Uuid) -> bool {
        let dir = self.job_work_dir(job_id);
        let Ok(entries) = fs::read_dir(dir) else {
            return false;
        };
        entries.flatten().any(|entry| {
            entry
                .file_name()
                .to_str()
                .is_some_and(|n| n.ends_with(".part") || n.ends_with(".ytdl"))
        })
    }

    fn cleanup_private_metadata(&self, job_id: Uuid) {
        self.clear_non_pausable(job_id);
        self.remove_work_dirs_safely(&[job_id.to_string()]);
    }

    fn cleanup_removed_job(&self, job: &DownloadJob) {
        if job.persisted.engine_id != DownloadEngineKind::Ytdlp {
            return;
        }
        let mut dir_names = Vec::new();
        if let Some(tid) = job
            .persisted
            .metadata
            .get("mediaTransferID")
            .and_then(|raw| Uuid::parse_str(raw.trim()).ok())
        {
            dir_names.push(tid.to_string());
        } else {
            let options = job
                .persisted
                .media_options_json
                .as_deref()
                .and_then(|raw| serde_json::from_str::<MediaExportOptions>(raw).ok())
                .unwrap_or_else(|| MediaExportOptions::from_job_metadata(&job.persisted.metadata));
            let normalized = classify_media_url(&job.persisted.source_path)
                .map(|m| m.normalized_url)
                .unwrap_or_else(|| job.persisted.source_path.trim().to_string());
            if !normalized.is_empty() {
                dir_names.push(unique_directory_key(&normalized, &options));
            }
        }
        let job_id_str = job.persisted.id.to_string();
        if !dir_names.contains(&job_id_str) {
            dir_names.push(job_id_str);
        }
        self.remove_work_dirs_safely(&dir_names);
    }

    async fn execute(
        &self,
        job: &DownloadJob,
        control: JobControl,
        on_progress: ProgressSink,
    ) -> DownloadExecutionOutcome {
        self.clear_non_pausable(job.persisted.id);
        let result = self.execute_inner(job, control.clone(), on_progress).await;
        self.clear_non_pausable(job.persisted.id);
        match result {
            Ok(outcome) => outcome,
            Err(err) => {
                if control.is_cancelled() {
                    DownloadExecutionOutcome::Cancelled
                } else if control.is_terminating() {
                    DownloadExecutionOutcome::Paused
                } else {
                    DownloadExecutionOutcome::Failed(err.to_string())
                }
            }
        }
    }
}
