use super::CloudConfigError;
use base64::{engine::general_purpose::STANDARD_NO_PAD, Engine as _};
use chrono::{DateTime, Utc};
use serde::{Deserialize, Deserializer, Serialize};
use std::{collections::BTreeMap, time::Duration};

pub const YANDEX_BACKEND: &str = "yandex";
pub const YANDEX_PREFIX: &str = "YD";

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum CloudProviderKind {
    GoogleDrive,
    Dropbox,
    Onedrive,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CloudProviderProfile {
    pub kind: CloudProviderKind,
    pub id: &'static str,
    pub backend_type: &'static str,
    pub prefix: &'static str,
    pub requires_client_credentials: bool,
    pub offers_drive_type_choice: bool,
    pub default_options: BTreeMap<String, String>,
}
impl CloudProviderKind {
    pub fn profile(self) -> CloudProviderProfile {
        let (id, backend_type, prefix, required, choice, options) = match self {
            Self::GoogleDrive => (
                "google-drive",
                "drive",
                "GD",
                true,
                false,
                vec![("scope", "drive")],
            ),
            Self::Dropbox => ("dropbox", "dropbox", "DBX", false, false, vec![]),
            Self::Onedrive => (
                "onedrive",
                "onedrive",
                "OD",
                false,
                true,
                vec![
                    ("drive_type", "personal"),
                    (
                        "access_scopes",
                        "Files.ReadWrite Files.ReadWrite.All Sites.Read.All offline_access",
                    ),
                ],
            ),
        };
        CloudProviderProfile {
            kind: self,
            id,
            backend_type,
            prefix,
            requires_client_credentials: required,
            offers_drive_type_choice: choice,
            default_options: options
                .into_iter()
                .map(|(k, v)| (k.into(), v.into()))
                .collect(),
        }
    }
}
impl CloudProviderProfile {
    pub fn new(kind: CloudProviderKind) -> Self {
        kind.profile()
    }
}
pub fn encode_authorize_blob(
    options: &BTreeMap<String, String>,
) -> Result<String, CloudConfigError> {
    Ok(STANDARD_NO_PAD.encode(serde_json::to_vec(options)?))
}
fn nonempty_token<'de, D: Deserializer<'de>>(deserializer: D) -> Result<String, D::Error> {
    let token = String::deserialize(deserializer)?;
    if token.trim().is_empty() {
        return Err(serde::de::Error::custom("token must not be empty"));
    }
    Ok(token)
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CloudAccountCredentials {
    pub client_id: Option<String>,
    pub client_secret: Option<String>,
    #[serde(default)]
    pub options: BTreeMap<String, String>,
    #[serde(deserialize_with = "nonempty_token")]
    pub token: String,
}
pub fn has_valid_access_token(token_json: &str) -> bool {
    serde_json::from_str::<serde_json::Value>(token_json)
        .ok()
        .and_then(|v| {
            v.get("access_token")
                .and_then(|x| x.as_str())
                .map(|s| !s.trim().is_empty())
        })
        .unwrap_or(false)
}
pub fn parse_token_expiry(token_json: &str) -> Option<DateTime<Utc>> {
    let value: serde_json::Value = serde_json::from_str(token_json).ok()?;
    Some(
        DateTime::parse_from_rfc3339(value.get("expiry")?.as_str()?)
            .ok()?
            .with_timezone(&Utc),
    )
}
pub fn is_access_token_valid(token_json: &str, margin: Duration, now: DateTime<Utc>) -> bool {
    has_valid_access_token(token_json)
        && chrono::Duration::from_std(margin)
            .ok()
            .and_then(|m| now.checked_add_signed(m))
            .is_some_and(|deadline| {
                parse_token_expiry(token_json).is_some_and(|expiry| expiry > deadline)
            })
}
pub fn normalized_yandex_token_json(raw_input: &str) -> Result<String, CloudConfigError> {
    let mut input = raw_input.trim();
    if input.eq_ignore_ascii_case("bearer") {
        input = "";
    } else if input
        .get(..7)
        .is_some_and(|s| s.eq_ignore_ascii_case("bearer "))
    {
        input = input[7..].trim();
    }
    if input.is_empty() {
        return Err(CloudConfigError::Invalid("empty token".into()));
    }
    let mut obj: BTreeMap<String, serde_json::Value> = if input.starts_with('{') {
        serde_json::from_str(input)?
    } else {
        BTreeMap::from([("access_token".into(), input.into())])
    };
    if !obj
        .get("access_token")
        .and_then(|v| v.as_str())
        .is_some_and(|s| !s.trim().is_empty())
    {
        return Err(CloudConfigError::Invalid("missing access token".into()));
    }
    for (key, default) in [("token_type", "OAuth"), ("refresh_token", "unavailable")] {
        if !obj
            .get(key)
            .and_then(|v| v.as_str())
            .is_some_and(|s| !s.trim().is_empty())
        {
            obj.insert(key.into(), default.into());
        }
    }
    Ok(serde_json::to_string(&obj)?)
}
