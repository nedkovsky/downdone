use super::CloudConfigError;
use std::collections::BTreeMap;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RcloneRemoteConfig {
    pub remote_name: String,
    pub backend_type: String,
    pub token_json: String,
    pub options: BTreeMap<String, String>,
}
impl RcloneRemoteConfig {
    pub fn render_ini(&self) -> Result<String, CloudConfigError> {
        let name = self.remote_name.trim();
        let backend = self.backend_type.trim();
        let token = self.token_json.trim();
        if name.is_empty() || self.remote_name.contains(['[', ']', ':', '\n', '\r']) {
            return Err(CloudConfigError::Invalid("invalid remote name".into()));
        }
        if backend.is_empty() || backend.contains(|c: char| c.is_whitespace() || c == '=') {
            return Err(CloudConfigError::Invalid("invalid backend".into()));
        }
        if token.is_empty() || self.token_json.contains(['\n', '\r']) || !token.starts_with('{') {
            return Err(CloudConfigError::Invalid("invalid token".into()));
        }
        let mut out = format!("[{name}]\ntype = {backend}\n");
        for (raw_key, raw_value) in &self.options {
            let key = raw_key.trim();
            let value = raw_value.trim();
            if key.is_empty()
                || key.contains('=')
                || raw_key.contains(['\n', '\r'])
                || raw_value.contains(['\n', '\r'])
            {
                return Err(CloudConfigError::Invalid("invalid option".into()));
            }
            out.push_str(&format!("{key} = {value}\n"));
        }
        out.push_str(&format!("token = {token}\n"));
        Ok(out)
    }
}
fn entries(contents: &str) -> impl Iterator<Item = (String, String, String)> + '_ {
    let mut section = String::new();
    contents.lines().filter_map(move |line| {
        let line = line.trim();
        if line.is_empty() || line.starts_with('#') || line.starts_with(';') {
            return None;
        }
        if let Some(s) = line.strip_prefix('[').and_then(|s| s.strip_suffix(']')) {
            section = s.trim().to_owned();
            return None;
        }
        let (key, value) = line.split_once('=')?;
        if section.is_empty() {
            return None;
        }
        Some((
            section.clone(),
            key.trim().to_owned(),
            value.trim().to_owned(),
        ))
    })
}
pub fn extract_token_json_from_config(contents: &str, remote_name: &str) -> Option<String> {
    entries(contents).find_map(|(section, key, value)| {
        (section == remote_name && key == "token").then_some(value)
    })
}
pub fn parse_redacted_remote_types(output: &str) -> BTreeMap<String, String> {
    entries(output)
        .filter_map(|(section, key, value)| {
            (key == "type" && !value.is_empty()).then_some((section, value))
        })
        .collect()
}
