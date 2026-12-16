use std::ffi::{c_char, CStr};
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use tokio::runtime::Runtime;

use crate::driver::TunnelEngine;
use crate::router::{SplitMode, SplitRouter};

pub mod diag_hooks;
pub mod hooks;
#[cfg(test)]
mod tests;
pub use diag_hooks::*;
pub use hooks::*;

pub static RUNNING: AtomicBool = AtomicBool::new(false);
pub static OTHER_SOURCE_PACKETS: AtomicU64 = AtomicU64::new(0);
pub static TCP_ACCEPTED: AtomicU64 = AtomicU64::new(0);
pub static TCP_OWNER_ABSENT: AtomicU64 = AtomicU64::new(0);
pub static TCP_DIRECT_DIAL_FAILED: AtomicU64 = AtomicU64::new(0);
pub static TCP_PROXY_DIAL_FAILED: AtomicU64 = AtomicU64::new(0);
pub static TCP_RELAY_PORT: AtomicU32 = AtomicU32::new(0);
pub static TCP_SYN_SEEN: AtomicU64 = AtomicU64::new(0);
pub static TCP_SYN_INJECTED: AtomicU64 = AtomicU64::new(0);
pub static TCP_SYN_ACK_SEEN: AtomicU64 = AtomicU64::new(0);
pub static TCP_SYN_ACK_INJECTED: AtomicU64 = AtomicU64::new(0);
pub static TCP_RETURN_RST: AtomicU64 = AtomicU64::new(0);
pub static TCP_REWRITE_FAILED: AtomicU64 = AtomicU64::new(0);
pub static TCP_INJECTION_FAILED: AtomicU64 = AtomicU64::new(0);
pub static TCP_SYN_CHECKSUM_REPAIRED: AtomicU64 = AtomicU64::new(0);
pub static TCP_ACCEPT_ERRORS: AtomicU64 = AtomicU64::new(0);
pub static TCP_ACCEPT_LAST_ERROR: AtomicU64 = AtomicU64::new(0);
pub static RX_BYTES: AtomicU64 = AtomicU64::new(0);
pub static TX_BYTES: AtomicU64 = AtomicU64::new(0);
pub static PROXY_BYTES: AtomicU64 = AtomicU64::new(0);
pub static DIRECT_BYTES: AtomicU64 = AtomicU64::new(0);
pub static DROPPED_PKTS: AtomicU64 = AtomicU64::new(0);
pub static ACTIVE_CONNS: AtomicU32 = AtomicU32::new(0);
pub static ACTIVE_UDP: AtomicU32 = AtomicU32::new(0);

pub static ROUTER: OnceLock<Arc<SplitRouter>> = OnceLock::new();
pub static RUNTIME: OnceLock<Runtime> = OnceLock::new();
pub static ENGINE: Mutex<Option<TunnelEngine>> = Mutex::new(None);

pub(crate) fn runtime() -> Result<&'static Runtime, String> {
    if let Some(rt) = RUNTIME.get() {
        return Ok(rt);
    }
    let rt = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(std::thread::available_parallelism().map_or(2, |n| n.get().clamp(2, 4)))
        .enable_all()
        .build()
        .map_err(|e| format!("Split runtime: {e}"))?;
    let _ = RUNTIME.set(rt);
    RUNTIME.get().ok_or_else(|| "No split runtime".to_string())
}

pub fn healthy() -> bool {
    RUNNING.load(Ordering::Acquire)
        && ENGINE
            .lock()
            .is_ok_and(|engine| engine.as_ref().is_some_and(TunnelEngine::healthy))
}

/// # Safety
/// All non-null strings must remain readable and NUL-terminated for the call.
#[no_mangle]
pub unsafe extern "C" fn byptun_start(
    socks_addr: *const c_char,
    phys_if_index: u32,
    ring_capacity: u32,
) -> i32 {
    if RUNNING.swap(true, Ordering::SeqCst) {
        return 0; // Already running
    }

    let socks_str = if !socks_addr.is_null() {
        unsafe {
            CStr::from_ptr(socks_addr)
                .to_str()
                .unwrap_or("127.0.0.1:10808")
        }
    } else {
        "127.0.0.1:10808"
    };

    let _ = ROUTER.get_or_init(|| Arc::new(SplitRouter::new(SplitMode::Global, &[])));

    crate::config::clear_last_error();
    for counter in [
        &TCP_SYN_SEEN,
        &TCP_SYN_INJECTED,
        &TCP_SYN_ACK_SEEN,
        &TCP_SYN_ACK_INJECTED,
        &TCP_RETURN_RST,
        &TCP_REWRITE_FAILED,
        &TCP_INJECTION_FAILED,
        &TCP_SYN_CHECKSUM_REPAIRED,
        &TCP_ACCEPT_ERRORS,
        &TCP_ACCEPT_LAST_ERROR,
        &OTHER_SOURCE_PACKETS,
        &TCP_ACCEPTED,
        &TCP_OWNER_ABSENT,
        &TCP_DIRECT_DIAL_FAILED,
        &TCP_PROXY_DIAL_FAILED,
    ] {
        counter.store(0, Ordering::Release);
    }
    RX_BYTES.store(0, Ordering::Release);
    TX_BYTES.store(0, Ordering::Release);
    PROXY_BYTES.store(0, Ordering::Release);
    DIRECT_BYTES.store(0, Ordering::Release);
    DROPPED_PKTS.store(0, Ordering::Release);
    ACTIVE_CONNS.store(0, Ordering::Release);
    ACTIVE_UDP.store(0, Ordering::Release);

    let mut engine = TunnelEngine::new(socks_str, phys_if_index, ring_capacity);
    if let Err(e) = engine.start() {
        crate::config::set_last_error(format!("TunnelEngine start failed: {e}"));
        RUNNING.store(false, Ordering::SeqCst);
        return -1;
    }

    let mut lock = ENGINE.lock().unwrap_or_else(|e| e.into_inner());
    *lock = Some(engine);

    0
}

/// # Safety
/// All non-null strings must remain readable and NUL-terminated for the call.
#[no_mangle]
pub unsafe extern "C" fn byptun_set_rules(mode: u8, apps_csv: *const c_char) -> i32 {
    let router = ROUTER.get_or_init(|| Arc::new(SplitRouter::new(SplitMode::Global, &[])));

    let csv_str = if !apps_csv.is_null() {
        unsafe { CStr::from_ptr(apps_csv).to_str().unwrap_or("") }
    } else {
        ""
    };

    router.set_rules(SplitMode::from(mode), csv_str);
    0
}

#[no_mangle]
pub extern "C" fn byptun_set_options(opt_flags: u32, tcp_mss: u16) -> i32 {
    crate::config::OPTIONS.set_options(opt_flags, tcp_mss);
    0
}

/// # Safety
/// Non-null outputs must be aligned, writable, and not aliased for the call.
#[no_mangle]
pub unsafe extern "C" fn byptun_get_stats(
    out_rx_bytes: *mut u64,
    out_tx_bytes: *mut u64,
    out_active_conns: *mut u32,
) -> i32 {
    if !out_rx_bytes.is_null() {
        unsafe { *out_rx_bytes = RX_BYTES.load(Ordering::Acquire) };
    }
    if !out_tx_bytes.is_null() {
        unsafe { *out_tx_bytes = TX_BYTES.load(Ordering::Acquire) };
    }
    if !out_active_conns.is_null() {
        unsafe { *out_active_conns = ACTIVE_CONNS.load(Ordering::Acquire) };
    }
    0
}

#[no_mangle]
pub extern "C" fn byptun_stop() -> i32 {
    let mut lock = ENGINE.lock().unwrap_or_else(|e| e.into_inner());
    let clean = lock.take().is_none_or(|mut engine| engine.stop());
    RUNNING.store(false, Ordering::SeqCst);
    if clean {
        0
    } else {
        -1
    }
}

/// # Safety
/// All non-null strings must remain readable and NUL-terminated for the call.
#[no_mangle]
pub unsafe extern "C" fn zeltun_start(
    socks_addr: *const c_char,
    phys_if_index: u32,
    ring_capacity: u32,
) -> i32 {
    unsafe { byptun_start(socks_addr, phys_if_index, ring_capacity) }
}

/// # Safety
/// All non-null strings must remain readable and NUL-terminated for the call.
#[no_mangle]
pub unsafe extern "C" fn zeltun_set_rules(mode: u8, apps_csv: *const c_char) -> i32 {
    unsafe { byptun_set_rules(mode, apps_csv) }
}

#[no_mangle]
pub extern "C" fn zeltun_set_options(opt_flags: u32, tcp_mss: u16) -> i32 {
    byptun_set_options(opt_flags, tcp_mss)
}

/// # Safety
/// Non-null outputs must be aligned, writable, and not aliased for the call.
#[no_mangle]
pub unsafe extern "C" fn zeltun_get_stats(
    out_rx_bytes: *mut u64,
    out_tx_bytes: *mut u64,
    out_active_conns: *mut u32,
) -> i32 {
    unsafe { byptun_get_stats(out_rx_bytes, out_tx_bytes, out_active_conns) }
}

#[no_mangle]
pub extern "C" fn zeltun_stop() -> i32 {
    byptun_stop()
}
