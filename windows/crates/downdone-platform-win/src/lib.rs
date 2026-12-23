pub mod associations;
pub mod locator;
pub mod paths;
#[cfg(windows)]
pub mod process;
#[cfg(windows)]
pub mod secrets;
#[cfg(windows)]
pub mod sleep;
pub mod util;

pub use associations::{
    get_torrent_association_status, parse_reg_query_value, register_torrent_and_protocol,
    TorrentAssociationStatus, PROTOCOL_SCHEME, TORRENT_PROG_ID,
};
pub use locator::WindowsDependencyLocator;
pub use paths::WindowsApplicationPaths;
#[cfg(windows)]
pub use process::WindowsProcessRunner;
#[cfg(windows)]
pub use secrets::WindowsSecretStore;
#[cfg(windows)]
pub use sleep::{suspend_system, WindowsSleepProtector};
