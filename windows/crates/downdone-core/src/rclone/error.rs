use crate::cloud::{
    coordinator::{CloudCredentialUnavailableError, PreflightFailure},
    CloudConfigError,
};
use serde_json::Value;
use std::path::PathBuf;
#[derive(Debug, thiserror::Error)]
pub enum RcloneError {
    #[error("rclone not found")]
    NotFound,
    #[error("rclone launch failed: {0}")]
    LaunchFailed(String),
    #[error("rclone timed out after {seconds} seconds")]
    TimedOut { seconds: u64 },
    #[error("rclone failed ({exit_code}): {message}")]
    CommandFailed { message: String, exit_code: i32 },
    #[error("invalid rclone output: {0}")]
    InvalidOutput(String),
    #[error("no Yandex remotes")]
    NoYandexRemotes,
    #[error("cancelled")]
    Cancelled,
    #[error("upload permission denied")]
    UploadPermissionDenied,
    #[error("destination exists: {}", .0.display())]
    DestinationExists(PathBuf),
    #[error("missing parent directory: {}", .0.display())]
    MissingParentDirectory(PathBuf),
    #[error(transparent)]
    Config(#[from] CloudConfigError),
    #[error(transparent)]
    Credentials(#[from] CloudCredentialUnavailableError),
}
impl RcloneError {
    pub fn is_authorization_failure(&self) -> bool {
        crate::cloud::account_manager::is_authorization_failure(&self.to_string())
    }
    pub fn classify_preflight_failure(&self) -> PreflightFailure {
        let s = self.to_string().to_lowercase();
        if self.is_authorization_failure() {
            PreflightFailure::InvalidGrant
        } else if matches!(self, Self::TimedOut { .. })
            || s.contains("timeout")
            || s.contains("timed out")
        {
            PreflightFailure::Timeout
        } else if s.contains("429") || s.contains("rate limit") {
            PreflightFailure::RateLimit
        } else {
            PreflightFailure::Network
        }
    }
}
pub fn sanitized_error_message(raw: &str) -> String {
    let mut s = raw.trim().to_string();
    if s.len() >= 20
        && s.as_bytes().get(4) == Some(&b'/')
        && s.as_bytes().get(7) == Some(&b'/')
        && s.as_bytes().get(10) == Some(&b' ')
    {
        s = s.get(20..).unwrap_or("").to_string();
    }
    for level in ["ERROR", "CRITICAL", "FATAL", "NOTICE", "WARNING", "INFO"] {
        if let Some(rest) = s
            .strip_prefix(level)
            .and_then(|r| r.trim_start().strip_prefix(':'))
        {
            s = rest.trim_start().to_string();
            break;
        }
    }
    if let Some(i) = s.to_ascii_lowercase().rfind("last error was: ") {
        s = s.get(i + 16..).unwrap_or("").to_string();
    }
    // Redact both JSON and key=value log formats, preserving delimiters.
    let mut out = String::new();
    let mut i = 0;
    while i < s.len() {
        let tail = &s[i..];
        let lower = tail.to_ascii_lowercase();
        if lower.starts_with("bearer ") {
            out.push_str(&tail[..7]);
            out.push_str("***");
            i += 7;
            while i < s.len() {
                let c = s[i..].chars().next().unwrap_or(' ');
                if c.is_whitespace() || matches!(c, '"' | '\'' | ',' | '}' | '&') {
                    break;
                }
                i += c.len_utf8();
            }
            continue;
        }
        let mut matched = false;
        for key in [
            "refresh_token",
            "access_token",
            "client_secret",
            "password",
            "token",
            "secret",
        ] {
            if lower.starts_with(key)
                && (i == 0
                    || !s[..i]
                        .chars()
                        .next_back()
                        .is_some_and(|c| c.is_alphanumeric() || c == '_'))
            {
                let mut n = key.len();
                if tail[n..].starts_with('"') || tail[n..].starts_with('\'') {
                    n += 1;
                }
                while tail[n..].starts_with(' ') {
                    n += 1;
                }
                if tail[n..].starts_with(':') || tail[n..].starts_with('=') {
                    n += 1;
                    while tail[n..].starts_with(' ') {
                        n += 1;
                    }
                    let quote = tail[n..].chars().next().filter(|c| *c == '"' || *c == '\'');
                    if quote.is_some() {
                        n += 1;
                    }
                    out.push_str(&tail[..n]);
                    out.push_str("***");
                    i += n;
                    while i < s.len() {
                        let c = s[i..].chars().next().unwrap_or(' ');
                        if quote.is_some_and(|q| c == q)
                            || (quote.is_none()
                                && (c.is_whitespace() || matches!(c, ',' | '}' | '&')))
                        {
                            break;
                        }
                        i += c.len_utf8();
                    }
                    matched = true;
                    break;
                }
            }
        }
        if matched {
            continue;
        }
        if let Some(c) = tail.chars().next() {
            out.push(c);
            i += c.len_utf8();
        } else {
            break;
        }
    }
    if out.chars().count() > 1500 {
        format!("{}…", out.chars().take(1500).collect::<String>())
    } else {
        out
    }
}
pub fn extract_json_log_error(stderr: &str) -> String {
    let messages: Vec<String> = stderr
        .lines()
        .filter_map(|line| {
            let v: Value = serde_json::from_str(line).ok()?;
            if !v.get("stats").is_none_or(Value::is_null) {
                return None;
            }
            let level = v.get("level")?.as_str()?.to_lowercase();
            let msg = v.get("msg")?.as_str()?.trim();
            (matches!(
                level.as_str(),
                "error" | "critical" | "fatal" | "notice" | "warning"
            ) && !msg.is_empty())
            .then(|| msg.to_string())
        })
        .collect();
    if messages.is_empty() {
        sanitized_error_message(stderr)
    } else {
        sanitized_error_message(&messages[messages.len().saturating_sub(3)..].join("\n"))
    }
}
#[derive(Debug, Clone, PartialEq)]
pub struct RcloneStatsSnapshot {
    pub bytes: i64,
    pub total_bytes: Option<i64>,
    pub speed: Option<f64>,
    pub eta: Option<f64>,
}
impl RcloneStatsSnapshot {
    pub fn from_json(v: &Value) -> Option<Self> {
        let obj = v.as_object()?;
        Some(Self {
            bytes: obj.get("bytes").and_then(Value::as_i64).unwrap_or(0).max(0),
            total_bytes: obj
                .get("totalBytes")
                .and_then(Value::as_i64)
                .filter(|v| *v > 0),
            speed: obj
                .get("speed")
                .and_then(Value::as_f64)
                .filter(|v| *v > 0.0),
            eta: obj.get("eta").and_then(Value::as_f64).filter(|v| *v >= 0.0),
        })
    }
}
#[derive(Default)]
pub struct JsonLogLineBuffer {
    pending: Vec<u8>,
}
impl JsonLogLineBuffer {
    pub fn new() -> Self {
        Self::default()
    }
    pub fn push(&mut self, bytes: &[u8]) -> Vec<RcloneStatsSnapshot> {
        self.pending.extend_from_slice(bytes);
        let mut result = Vec::new();
        while let Some(i) = self.pending.iter().position(|b| *b == b'\n') {
            let line: Vec<_> = self.pending.drain(..=i).collect();
            if let Some(s) = parse_line(&line) {
                result.push(s);
            }
        }
        result
    }
    pub fn flush(&mut self) -> Vec<RcloneStatsSnapshot> {
        let line = std::mem::take(&mut self.pending);
        parse_line(&line).into_iter().collect()
    }
}
fn parse_line(line: &[u8]) -> Option<RcloneStatsSnapshot> {
    let v: Value = serde_json::from_slice(line).ok()?;
    RcloneStatsSnapshot::from_json(v.get("stats")?)
}
