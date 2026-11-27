use super::{
    providers::{encode_authorize_blob, has_valid_access_token, CloudProviderProfile},
    CloudConfigError,
};
use crate::platform::ProcessRunning;
use base64::{
    engine::general_purpose::{STANDARD, STANDARD_NO_PAD, URL_SAFE, URL_SAFE_NO_PAD},
    Engine as _,
};
use std::{collections::BTreeMap, path::Path, time::Duration};

#[derive(Debug, thiserror::Error, PartialEq, Eq)]
pub enum CloudOAuthError {
    #[error("access denied")]
    AccessDenied,
    #[error("cancelled")]
    Cancelled,
    #[error("token refresh failed")]
    TokenRefreshFailed,
    #[error("rate limited")]
    RateLimited,
    #[error("timed out")]
    TimedOut,
    #[error("protocol error: {0}")]
    ProtocolError(String),
    #[error("no token received")]
    NoTokenReceived,
    #[error("process failed: {0}")]
    ProcessFailed(String),
}
/// Redact recognized assignments before truncation, including JSON string values.
pub fn redact_secrets(text: &str) -> String {
    let mut out = String::new();
    let mut pos = 0;
    while pos < text.len() {
        let rest = &text[pos..];
        let lower = rest.to_ascii_lowercase();
        let found = [
            "\"access_token\"",
            "\"refresh_token\"",
            "\"client_secret\"",
            "token=",
            "secret=",
        ]
        .iter()
        .filter_map(|p| lower.find(p).map(|i| (i, *p)))
        .min_by_key(|(i, _)| *i);
        let Some((i, pattern)) = found else {
            out.push_str(rest);
            break;
        };
        let start = pos + i;
        let mut value = start + pattern.len();
        if pattern.starts_with('"') {
            while text[value..].starts_with(char::is_whitespace) {
                value += text[value..].chars().next().map_or(0, char::len_utf8);
            }
            if !text[value..].starts_with(':') {
                out.push_str(&text[pos..value]);
                pos = value;
                continue;
            }
            value += 1;
            while text[value..].starts_with(char::is_whitespace) {
                value += text[value..].chars().next().map_or(0, char::len_utf8);
            }
        }
        out.push_str(&text[pos..value]);
        let quoted = text[value..].starts_with('"');
        if quoted {
            out.push('"');
            value += 1;
        }
        let mut end = value;
        let mut escaped = false;
        for c in text[value..].chars() {
            if quoted {
                if !escaped && c == '"' {
                    break;
                }
                escaped = !escaped && c == '\\';
            } else if c.is_whitespace() || matches!(c, ',' | '}' | '&' | ';') {
                break;
            }
            end += c.len_utf8();
        }
        out.push_str("[REDACTED]");
        if quoted && text[end..].starts_with('"') {
            out.push('"');
            end += 1;
        }
        pos = end;
    }
    out.chars().take(300).collect()
}
pub fn parse_authorize_token(stdout: &str) -> Result<String, CloudOAuthError> {
    let start = stdout
        .rfind("--->")
        .ok_or(CloudOAuthError::NoTokenReceived)?
        + 4;
    let block = &stdout[start..];
    let end = block
        .find("<---End paste")
        .ok_or(CloudOAuthError::NoTokenReceived)?;
    let payload = block[..end].trim();
    if has_valid_access_token(payload) {
        return Ok(payload.to_owned());
    }
    for engine in [&STANDARD, &STANDARD_NO_PAD, &URL_SAFE, &URL_SAFE_NO_PAD] {
        if let Ok(bytes) = engine.decode(payload) {
            if let Ok(map) = serde_json::from_slice::<BTreeMap<String, serde_json::Value>>(&bytes) {
                if let Some(token) = map
                    .get("token")
                    .and_then(|v| v.as_str())
                    .filter(|s| has_valid_access_token(s))
                {
                    return Ok(token.to_owned());
                }
            }
        }
    }
    Err(CloudOAuthError::NoTokenReceived)
}
pub fn classify_oauth_error(
    stderr: &str,
    stdout: &str,
    timed_out: bool,
    cancelled: bool,
) -> CloudOAuthError {
    if cancelled {
        return CloudOAuthError::Cancelled;
    }
    if timed_out {
        return CloudOAuthError::TimedOut;
    }
    let combined = format!("{stderr}\n{stdout}");
    let lower = combined.to_ascii_lowercase();
    if lower.contains("access_denied") {
        CloudOAuthError::AccessDenied
    } else if lower.contains("cancelled") || lower.contains("canceled") {
        CloudOAuthError::Cancelled
    } else if lower.contains("invalid_grant") {
        CloudOAuthError::TokenRefreshFailed
    } else if lower.contains("429") || lower.contains("rate limit") {
        CloudOAuthError::RateLimited
    } else {
        CloudOAuthError::ProtocolError(redact_secrets(&combined))
    }
}
#[derive(Default)]
pub struct CloudOAuthService;
impl CloudOAuthService {
    pub async fn authorize(
        &self,
        rclone_path: &Path,
        profile: &CloudProviderProfile,
        options: &BTreeMap<String, String>,
        runner: &dyn ProcessRunning,
    ) -> Result<String, CloudOAuthError> {
        let mut args = vec!["authorize".into(), profile.backend_type.into()];
        if !options.is_empty() {
            args.push(
                encode_authorize_blob(options)
                    .map_err(|_| CloudOAuthError::ProtocolError("invalid options".into()))?,
            );
        }
        let result = runner
            .run(rclone_path, &args, Duration::from_secs(600), None, None)
            .await
            .map_err(|_| CloudOAuthError::ProcessFailed("unable to run rclone".into()))?;
        let stdout = String::from_utf8_lossy(&result.stdout);
        let stderr = String::from_utf8_lossy(&result.stderr);
        if result.timed_out || result.exit_code != 0 {
            return Err(classify_oauth_error(
                &stderr,
                &stdout,
                result.timed_out,
                false,
            ));
        }
        parse_authorize_token(&stdout)
    }
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OneDriveDriveInfo {
    pub id: String,
    pub drive_type: String,
}
pub fn parse_onedrive_drive_info(json_bytes: &[u8]) -> Result<OneDriveDriveInfo, CloudConfigError> {
    let value: serde_json::Value = serde_json::from_slice(json_bytes)?;
    let id = value
        .get("id")
        .and_then(|v| v.as_str())
        .filter(|s| !s.trim().is_empty())
        .ok_or_else(|| CloudConfigError::Invalid("missing drive id".into()))?;
    let kind = value
        .get("driveType")
        .and_then(|v| v.as_str())
        .ok_or_else(|| CloudConfigError::Invalid("missing drive type".into()))?;
    Ok(OneDriveDriveInfo {
        id: id.into(),
        drive_type: if kind.eq_ignore_ascii_case("business")
            || kind.eq_ignore_ascii_case("documentLibrary")
        {
            "business"
        } else {
            "personal"
        }
        .into(),
    })
}
