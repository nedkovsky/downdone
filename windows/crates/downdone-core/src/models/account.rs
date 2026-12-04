use chrono::{DateTime, SecondsFormat, Utc};
use serde::{Deserialize, Serialize, Serializer};
use uuid::Uuid;

pub const YANDEX_DISK: &str = "yandex-disk";
pub const GOOGLE_DRIVE: &str = "google-drive";
pub const DROPBOX: &str = "dropbox";
pub const ONEDRIVE: &str = "onedrive";
pub const ICLOUD_DRIVE: &str = "icloud-drive";
pub const HTTP: &str = "http";
pub const MEDIA: &str = "media";
pub const BROWSER: &str = "browser";
pub const TORRENT: &str = "torrent";
pub const P2P_SHARE: &str = "p2p-share";
pub type ProviderId = String;
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AccountSource {
    RcloneConfig,
    OAuthToken,
    LocalFolder,
}
pub(crate) fn default_provider() -> String {
    YANDEX_DISK.to_owned()
}
pub(crate) fn serialize_version_two<S: Serializer>(
    _: &i32,
    serializer: S,
) -> Result<S::Ok, S::Error> {
    serializer.serialize_i32(2)
}
pub(crate) fn serialize_version_four<S: Serializer>(
    _: &i32,
    serializer: S,
) -> Result<S::Ok, S::Error> {
    serializer.serialize_i32(4)
}
pub(crate) fn version_one() -> i32 {
    1
}
pub(crate) fn serialize_date<S: Serializer>(
    date: &DateTime<Utc>,
    serializer: S,
) -> Result<S::Ok, S::Error> {
    serializer.serialize_str(&date.to_rfc3339_opts(SecondsFormat::Secs, true))
}
pub(crate) fn serialize_optional_date<S: Serializer>(
    date: &Option<DateTime<Utc>>,
    serializer: S,
) -> Result<S::Ok, S::Error> {
    match date {
        Some(date) => serialize_date(date, serializer),
        None => serializer.serialize_none(),
    }
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AppAccountRecord {
    pub id: Uuid,
    pub display_name: String,
    pub remote_name: String,
    #[serde(serialize_with = "serialize_date")]
    pub created_at: DateTime<Utc>,
    #[serde(rename = "providerID", default = "default_provider")]
    pub provider_id: ProviderId,
    #[serde(default = "version_one", serialize_with = "serialize_version_two")]
    pub schema_version: i32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub folder_path: Option<std::path::PathBuf>,
}
