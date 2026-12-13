use base64::{
    engine::general_purpose::{STANDARD_NO_PAD, URL_SAFE_NO_PAD},
    Engine as _,
};
use chrono::{TimeZone, Utc};
use downdone_core::cloud::{
    oauth::{
        classify_oauth_error, parse_authorize_token, parse_onedrive_drive_info, redact_secrets,
        CloudOAuthError,
    },
    providers::{
        encode_authorize_blob, is_access_token_valid, normalized_yandex_token_json,
        CloudAccountCredentials, CloudProviderKind,
    },
    rclone_config::{
        extract_token_json_from_config, parse_redacted_remote_types, RcloneRemoteConfig,
    },
    runtime_session::{RcloneRuntimeSession, SessionLivenessChecker},
};
use std::{collections::BTreeMap, fs, path::Path, time::Duration};

#[test]
fn profiles_and_blob() {
    let google = CloudProviderKind::GoogleDrive.profile();
    assert_eq!(
        (google.id, google.backend_type, google.prefix),
        ("google-drive", "drive", "GD")
    );
    assert!(google.requires_client_credentials);
    assert_eq!(google.default_options["scope"], "drive");
    let dropbox = CloudProviderKind::Dropbox.profile();
    assert!(!dropbox.requires_client_credentials && dropbox.default_options.is_empty());
    let one = CloudProviderKind::Onedrive.profile();
    assert!(one.offers_drive_type_choice);
    assert_eq!(one.default_options["drive_type"], "personal");
    assert_eq!(
        one.default_options["access_scopes"],
        "Files.ReadWrite Files.ReadWrite.All Sites.Read.All offline_access"
    );
    let options = BTreeMap::from([("z".into(), "2".into()), ("a".into(), "1".into())]);
    let blob = encode_authorize_blob(&options).unwrap();
    assert!(!blob.contains('='));
    assert_eq!(
        STANDARD_NO_PAD.decode(blob).unwrap(),
        br#"{"a":"1","z":"2"}"#
    );
}
#[test]
fn credentials_and_expiry() {
    let credentials = CloudAccountCredentials {
        client_id: Some("id".into()),
        client_secret: None,
        options: BTreeMap::new(),
        token: "{}".into(),
    };
    let json = serde_json::to_string(&credentials).unwrap();
    assert_eq!(
        json,
        r#"{"client_id":"id","client_secret":null,"options":{},"token":"{}"}"#
    );
    assert_eq!(
        serde_json::from_str::<CloudAccountCredentials>(&json).unwrap(),
        credentials
    );
    assert!(serde_json::from_str::<CloudAccountCredentials>(
        r#"{"client_id":null,"client_secret":null}"#
    )
    .is_err());
    assert!(serde_json::from_str::<CloudAccountCredentials>(r#"{"token":"  "}"#).is_err());
    assert!(
        serde_json::from_str::<CloudAccountCredentials>(r#"{"token":"x"}"#)
            .unwrap()
            .options
            .is_empty()
    );
    let now = Utc.with_ymd_and_hms(2025, 1, 1, 0, 0, 0).unwrap();
    for expiry in ["2025-01-01T00:01:31Z", "2025-01-01T00:01:30.001Z"] {
        assert!(is_access_token_valid(
            &format!(r#"{{"access_token":"x","expiry":"{expiry}"}}"#),
            Duration::from_secs(90),
            now
        ));
    }
    assert!(!is_access_token_valid(
        r#"{"access_token":"x","expiry":"2025-01-01T00:01:30Z"}"#,
        Duration::from_secs(90),
        now
    ));
    assert!(!is_access_token_valid(
        r#"{"access_token":"x"}"#,
        Duration::ZERO,
        now
    ));
}
#[test]
fn yandex_normalization() {
    let expected = r#"{"access_token":"abc","refresh_token":"unavailable","token_type":"OAuth"}"#;
    assert_eq!(normalized_yandex_token_json("abc").unwrap(), expected);
    assert_eq!(
        normalized_yandex_token_json(" bEaReR abc ").unwrap(),
        expected
    );
    assert_eq!(
        normalized_yandex_token_json(r#"{"access_token":"abc"}"#).unwrap(),
        expected
    );
    for value in ["", "Bearer ", "{", r#"{"access_token":" "}"#] {
        assert!(normalized_yandex_token_json(value).is_err());
    }
}
#[test]
fn ini_and_parsing() {
    let mut config = RcloneRemoteConfig {
        remote_name: " remote ".into(),
        backend_type: "drive".into(),
        token_json: "{}".into(),
        options: BTreeMap::from([("z".into(), "2".into()), ("a".into(), "1".into())]),
    };
    assert_eq!(
        config.render_ini().unwrap(),
        "[remote]\ntype = drive\na = 1\nz = 2\ntoken = {}\n"
    );
    for name in ["[bad", "bad]", "a:b", "a\nb", "a\rb"] {
        config.remote_name = name.into();
        assert!(config.render_ini().is_err());
    }
    config.remote_name = "remote".into();
    config.backend_type = "x=y".into();
    assert!(config.render_ini().is_err());
    config.backend_type = "drive".into();
    config.token_json = "x".into();
    assert!(config.render_ini().is_err());
    config.token_json = "{}".into();
    config.options.insert("x=y".into(), "v".into());
    assert!(config.render_ini().is_err());
    let ini = "# token = wrong\n[other]\ntoken = wrong\ntype = dropbox\n[target]\n; token = wrong\ntype = drive\ntoken = {\"a\":1}\n";
    assert_eq!(
        extract_token_json_from_config(ini, "target").as_deref(),
        Some(r#"{"a":1}"#)
    );
    assert_eq!(
        parse_redacted_remote_types(ini),
        BTreeMap::from([
            ("other".into(), "dropbox".into()),
            ("target".into(), "drive".into())
        ])
    );
}
struct Checker;
impl SessionLivenessChecker for Checker {
    fn is_pid_alive(&self, pid: u32) -> bool {
        pid == 42
    }
    fn is_path_in_use(&self, path: &Path) -> bool {
        path.file_name().is_some_and(|s| s == "session-used")
    }
}
#[test]
fn sessions_cleanup() {
    let temp = tempfile::tempdir().unwrap();
    let session = RcloneRuntimeSession::new(temp.path()).unwrap();
    assert_eq!(
        fs::read_to_string(session.session_dir.join("owner.pid")).unwrap(),
        format!("{}\n", std::process::id())
    );
    let op = session.create_ephemeral_config("secret").unwrap();
    let path = op.config_path().to_owned();
    assert_eq!(op.read_contents().unwrap(), "secret");
    drop(op);
    assert!(!path.exists());
    for name in [
        "session-dead",
        "session-live",
        "session-used",
        "unrelated",
        "9b8dbfb6-2971-4be2-bd20-41d537ae1e9a",
    ] {
        fs::create_dir(session.base_dir.join(name)).unwrap();
    }
    fs::write(session.base_dir.join("session-live/owner.pid"), "42\n").unwrap();
    assert_eq!(session.cleanup_stale_sessions(&Checker), 2);
    for name in [
        &session.current_session_name[..],
        "session-live",
        "session-used",
        "unrelated",
    ] {
        assert!(session.base_dir.join(name).exists());
    }
}
#[test]
fn oauth_parsing_and_redaction() {
    let token = r#"{"access_token":"yes"}"#;
    let map = serde_json::json!({"token": token}).to_string();
    let encoded = URL_SAFE_NO_PAD.encode(map);
    let output = format!("--->\n{{}}\n<---End paste\n--->\n{encoded}\n<---End paste");
    assert_eq!(parse_authorize_token(&output).unwrap(), token);
    assert_eq!(
        parse_authorize_token(&format!("--->{token}<---End paste")).unwrap(),
        token
    );
    assert!(parse_authorize_token("no markers").is_err());
    assert!(parse_authorize_token("--->{} ").is_err());
    assert_eq!(
        classify_oauth_error("access_denied", "", false, false),
        CloudOAuthError::AccessDenied
    );
    assert_eq!(
        classify_oauth_error("invalid_grant", "", false, false),
        CloudOAuthError::TokenRefreshFailed
    );
    assert_eq!(
        classify_oauth_error("429", "", false, false),
        CloudOAuthError::RateLimited
    );
    assert_eq!(
        classify_oauth_error("", "", true, false),
        CloudOAuthError::TimedOut
    );
    assert_eq!(
        classify_oauth_error("", "", false, true),
        CloudOAuthError::Cancelled
    );
    let redacted = redact_secrets(
        r#"{"access_token":"abc","refresh_token":"def","client_secret":"ghi"} token=jkl secret=mno"#,
    );
    for secret in ["abc", "def", "ghi", "jkl", "mno"] {
        assert!(!redacted.contains(secret));
    }
    assert!(redact_secrets(&"é".repeat(400)).chars().count() <= 300);
    assert_eq!(
        parse_onedrive_drive_info(br#"{"id":"123","driveType":"documentLibrary"}"#)
            .unwrap()
            .drive_type,
        "business"
    );
    assert_eq!(
        parse_onedrive_drive_info(br#"{"id":"123","driveType":"personal"}"#)
            .unwrap()
            .drive_type,
        "personal"
    );
}

struct Runner;
#[async_trait::async_trait]
impl downdone_core::platform::ProcessRunning for Runner {
    async fn run(
        &self,
        executable: &Path,
        args: &[String],
        timeout: Duration,
        env: Option<&std::collections::HashMap<String, String>>,
        _handler: Option<downdone_core::platform::ProcessOutputHandler>,
    ) -> Result<downdone_core::platform::ProcessResult, downdone_core::platform::PlatformError>
    {
        assert_eq!(executable, Path::new("rclone"));
        assert_eq!(&args[..2], ["authorize", "drive"]);
        assert_eq!(timeout, Duration::from_secs(600));
        assert!(env.is_none());
        assert!(!args[2].contains('='));
        Ok(downdone_core::platform::ProcessResult {
            exit_code: 0,
            stdout: br#"--->{"access_token":"yes"}<---End paste"#.to_vec(),
            stderr: vec![],
            timed_out: false,
        })
    }
}
#[tokio::test]
async fn authorize_uses_runner() {
    let profile = CloudProviderKind::GoogleDrive.profile();
    let token = downdone_core::cloud::oauth::CloudOAuthService
        .authorize(
            Path::new("rclone"),
            &profile,
            &profile.default_options,
            &Runner,
        )
        .await
        .unwrap();
    assert_eq!(token, r#"{"access_token":"yes"}"#);
}
