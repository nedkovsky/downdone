use serde::Serialize;
use std::fmt;

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct CommandError {
    pub code: String,
    pub message: String,
    pub retry_after_seconds: Option<u64>,
}
impl CommandError {
    pub fn new(code: impl Into<String>, message: impl AsRef<str>) -> Self {
        Self {
            code: code.into(),
            message: downdone_core::cloud::oauth::redact_secrets(message.as_ref()),
            retry_after_seconds: None,
        }
    }
}
impl fmt::Display for CommandError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.message)
    }
}
impl std::error::Error for CommandError {}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ComponentStatusDto {
    pub id: String,
    pub display_name: String,
    pub state: String,
    pub source: String,
    pub version: Option<String>,
    pub path: Option<String>,
    pub architecture: Option<String>,
    pub integrity: String,
    pub message: Option<String>,
    pub has_custom_path: bool,
}
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct AccountDto {
    pub id: String,
    pub display_name: String,
    pub provider: String,
    pub remote_name: String,
    pub source: String,
    pub is_deletable: bool,
    pub status: String,
    pub error_message: Option<String>,
    pub backoff_remaining_seconds: Option<u64>,
    pub needs_reconnect: bool,
}
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct StorageItemDto {
    pub id: String,
    pub name: String,
    pub remote_path: String,
    pub is_directory: bool,
    pub size_bytes: Option<u64>,
    pub modified_at: Option<String>,
}
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct DirectoryListingDto {
    pub account_id: String,
    pub remote_path: String,
    pub items: Vec<StorageItemDto>,
}
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct DownloadJobDto {
    pub id: String,
    pub name: String,
    pub remote_path: String,
    pub account_id: String,
    pub account_display_name: String,
    pub engine_kind: String,
    pub is_directory: bool,
    pub destination_path: String,
    pub status: String,
    pub downloaded_bytes: i64,
    pub total_bytes: Option<i64>,
    pub speed_bytes_per_sec: Option<f64>,
    pub eta_seconds: Option<f64>,
    pub error_message: Option<String>,
    pub created_at: String,
    pub finished_at: Option<String>,
    pub destination_exists: bool,
    pub can_retry: bool,
    pub can_redownload: bool,
    pub can_pause: bool,
    pub can_resume: bool,
    pub can_cancel: bool,
}
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct DownloadEventDto {
    pub kind: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub job_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub job: Option<DownloadJobDto>,
}
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct OAuthPendingResultDto {
    pub session_id: String,
    pub provider: String,
    pub suggested_display_name: String,
    pub drive_info_summary: Option<String>,
}
