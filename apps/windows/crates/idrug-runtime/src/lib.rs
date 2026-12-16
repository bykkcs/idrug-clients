pub mod account;
pub mod api;
pub mod application;
pub mod auth;
pub mod connection;
pub mod diagnostics;
pub mod http;
pub mod latency;
pub mod library;
pub mod payment;
pub mod preferences;
pub mod public_profile;
pub mod session;
pub mod store;
pub mod subscription_fetch;
pub mod support;
pub mod system;
pub mod tray;
pub mod updater;

pub mod public_ip;

pub mod proxy_recovery;

/// The GUI, CLI and elevated controller only coordinate I/O. Packet processing
/// and Xray have separate workers. Do not start a full logical CPU pool in
/// every controller process, particularly on high-core-count PCs.
pub fn control_runtime() -> std::io::Result<tokio::runtime::Runtime> {
    let n = std::thread::available_parallelism().map_or(2, |n| n.get());
    tokio::runtime::Builder::new_multi_thread()
        .worker_threads(n.clamp(2, 4))
        .thread_name("iDRUG control")
        .enable_all()
        .build()
}
