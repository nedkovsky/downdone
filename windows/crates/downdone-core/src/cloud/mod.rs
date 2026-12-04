pub mod account_manager;
pub mod coordinator;
pub mod icloud;
pub mod oauth;
pub mod providers;
pub mod rclone_config;
pub mod runtime_session;

#[derive(Debug, thiserror::Error)]
pub enum CloudConfigError {
    #[error("invalid cloud configuration: {0}")]
    Invalid(String),
    #[error("cloud configuration JSON error: {0}")]
    Json(#[from] serde_json::Error),
    #[error("cloud configuration I/O error: {0}")]
    Io(#[from] std::io::Error),
}
