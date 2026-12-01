use crate::{
    downloads::engine::{
        DownloadEngine, DownloadEngineProgress, DownloadExecutionOutcome, JobControl, ProgressSink,
    },
    media::{
        cookies::ensure_private_dir,
        metadata::{
            build_format_selector, is_valid_language_tag, FormatPlan, MediaAudioFormat,
            MediaDownloadMode, MediaExportOptions, MediaVideoContainer, MAX_LIVE_DURATION_SECONDS,
            MIN_LIVE_DURATION_SECONDS,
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
use serde_json::Value;
use std::{
    collections::HashSet,
    fs,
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
            || name.ends_with(".part")
            || name.ends_with(".ytdl")
            || name.ends_with(".temp")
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

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ProbedMedia {
    pub format_name: String,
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

    let format_name = root
        .get("format")
        .and_then(|f| f.get("format_name"))
        .and_then(Value::as_str)
        .map(|v| v.to_ascii_lowercase())
        .unwrap_or_default();

    Ok(ProbedMedia {
        format_name,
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

pub fn verify_probed_media(
    probed: &ProbedMedia,
    options: &MediaExportOptions,
    plan: &FormatPlan,
    actual_ext: &str,
) -> Result<(), MediaError> {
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

pub async fn run_ffprobe_verification(
    ffprobe_path: &Path,
    file_path: &Path,
    options: &MediaExportOptions,
    plan: &FormatPlan,
    actual_ext: &str,
) -> Result<ProbedMedia, MediaError> {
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

    let probed = parse_ffprobe_json(&stdout)?;
    verify_probed_media(&probed, options, plan, actual_ext)?;
    Ok(probed)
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

    if options.include_subtitles {
        let chosen_sub = options
            .subtitle_language
            .as_deref()
            .filter(|s| is_valid_language_tag(s))
            .or_else(|| {
                available_subtitles
                    .iter()
                    .find(|l| l.eq_ignore_ascii_case("en"))
                    .or_else(|| available_subtitles.first())
                    .map(String::as_str)
            });
        if let Some(lang) = chosen_sub {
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
}

impl YtdlpDownloadEngine {
    /// Creates a new `YtdlpDownloadEngine` storing per-job partial files under `<app_support>/MediaWork`.
    pub fn new(service: Arc<MediaService>, app_support_dir: impl AsRef<Path>) -> Self {
        Self {
            service,
            work_root: app_support_dir.as_ref().join("MediaWork"),
            non_pausable_jobs: Mutex::new(HashSet::new()),
        }
    }

    pub fn job_work_dir(&self, job_id: Uuid) -> PathBuf {
        self.work_root.join(job_id.to_string())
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
        if control.is_paused() && !requested_live {
            return Ok(DownloadExecutionOutcome::Paused);
        }

        on_progress(DownloadEngineProgress {
            bytes_downloaded: 0,
            total_bytes: job.persisted.expected_size,
            stage: Some("preparing".to_string()),
            indeterminate: true,
            ..Default::default()
        });

        let had_cached = !requested_live
            && self
                .service
                .cache()
                .get(&matched.normalized_url, matched.platform)
                .is_some();

        let mut metadata = if requested_live {
            self.service
                .probe_metadata_uncached(&matched.normalized_url)
                .await?
        } else {
            self.service.probe_metadata(&matched.normalized_url).await?
        };

        if requested_live && !metadata.is_live {
            return Err(MediaError::Unavailable(
                "This live broadcast has ended.".into(),
            ));
        }

        let mut plan = match build_format_selector(&metadata, &options) {
            Ok(p) => p,
            Err(_) if had_cached => {
                self.service
                    .cache()
                    .invalidate_url(&matched.normalized_url, matched.platform);
                metadata = self
                    .service
                    .probe_metadata_uncached(&matched.normalized_url)
                    .await?;
                build_format_selector(&metadata, &options)?
            }
            Err(e) => return Err(e),
        };

        if control.is_cancelled() {
            return Ok(DownloadExecutionOutcome::Cancelled);
        }
        if control.is_paused() && !metadata.is_live {
            return Ok(DownloadExecutionOutcome::Paused);
        }

        let work_dir = self.job_work_dir(job.persisted.id);
        ensure_private_dir(&work_dir)?;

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
            Err(err) if had_cached && err.is_format_unavailable() => {
                // Single fresh re-probe and retry when cached format IDs expired.
                self.service
                    .cache()
                    .invalidate_url(&matched.normalized_url, matched.platform);
                on_progress(DownloadEngineProgress {
                    bytes_downloaded: 0,
                    total_bytes: job.persisted.expected_size,
                    stage: Some("preparing".to_string()),
                    indeterminate: true,
                    ..Default::default()
                });
                metadata = self
                    .service
                    .probe_metadata_uncached(&matched.normalized_url)
                    .await?;
                plan = build_format_selector(&metadata, &options)?;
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

        if let Some(ffprobe) = &self.service.tools().ffprobe {
            run_ffprobe_verification(ffprobe, &source_file, &options, &plan, &actual_ext).await?;
        }

        if control.is_cancelled() {
            return Ok(DownloadExecutionOutcome::Cancelled);
        }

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
                metadata.title.clone()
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
                        metadata.title.clone()
                    }
                });
            (parent, stem)
        };

        let destination = resolve_destination_path(
            &dest_dir,
            &base_name,
            &actual_ext,
            job.persisted.allow_overwrite,
        );

        move_file_atomically(&source_file, &destination, job.persisted.allow_overwrite)?;
        move_companion_files(&work_dir, &destination, job.persisted.allow_overwrite);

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

        // Clean up working directory on successful delivery.
        let _ = fs::remove_dir_all(&work_dir);
        Ok(DownloadExecutionOutcome::Completed)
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
        let _ = fs::remove_dir_all(self.job_work_dir(job_id));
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
                } else {
                    DownloadExecutionOutcome::Failed(err.to_string())
                }
            }
        }
    }
}
