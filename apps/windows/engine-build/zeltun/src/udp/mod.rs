pub mod direct;
mod recovery;
pub mod session;
pub mod socks5;

#[cfg(test)]
mod tests;

pub use direct::*;
pub use session::*;
pub use socks5::*;

use recovery::ReplyWatch;
use std::collections::HashMap;
use std::net::SocketAddr;
use std::sync::atomic::{AtomicBool, AtomicI64, AtomicU64, Ordering};
use std::sync::{Arc, OnceLock, RwLock};
use std::time::{Duration, Instant};
use tokio::sync::{mpsc, Notify, Semaphore};

use crate::config::live_config;
use crate::driver::WintunSession;
use crate::ffi::{ACTIVE_UDP, DROPPED_PKTS, ROUTER};
use crate::router::RouteAction;

type Flow = ([u8; 4], u16, u32, [u8; 4], u16);
const MAX_SESSIONS: usize = 512;
const MAX_PENDING_BYTES: usize = 8 * 1024 * 1024;

pub struct UdpManager {
    sessions: Arc<RwLock<HashMap<Flow, Arc<UdpNatEntry>>>>,
    pending_bytes: Arc<Semaphore>,
    socks_addr: SocketAddr,
    phys_if_index: u32,
    lan_ip: [u8; 4],
    use_live: bool,
    handle: tokio::runtime::Handle,
    start_time: Instant,
}

impl UdpManager {
    pub fn new(
        socks_addr: SocketAddr,
        phys_if_index: u32,
        lan_ip: [u8; 4],
        tun_ip: [u8; 4],
        handle: tokio::runtime::Handle,
    ) -> Self {
        Self::new_inner(socks_addr, phys_if_index, lan_ip, tun_ip, false, handle)
    }

    pub fn new_live(handle: tokio::runtime::Handle) -> Self {
        let cfg = live_config();
        Self::new_inner(
            cfg.socks_addr(),
            cfg.phys_if_index(),
            cfg.phys_lan_ip(),
            cfg.tun_ip(),
            true,
            handle,
        )
    }

    fn new_inner(
        socks_addr: SocketAddr,
        phys_if_index: u32,
        lan_ip: [u8; 4],
        _tun_ip: [u8; 4],
        use_live: bool,
        handle: tokio::runtime::Handle,
    ) -> Self {
        let mgr = Self {
            sessions: Arc::new(RwLock::new(HashMap::new())),
            pending_bytes: Arc::new(Semaphore::new(MAX_PENDING_BYTES)),
            socks_addr,
            phys_if_index,
            lan_ip,
            use_live,
            handle,
            start_time: Instant::now(),
        };
        let weak_sessions = Arc::downgrade(&mgr.sessions);
        let start_time = mgr.start_time;
        mgr.handle.spawn(async move {
            let mut interval = tokio::time::interval(Duration::from_secs(5));
            interval.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
            loop {
                interval.tick().await;
                let Some(sessions_clean) = weak_sessions.upgrade() else {
                    break;
                };
                let now_ms = elapsed_ms(start_time);
                let idle_ms = if use_live {
                    live_config().udp_timeout_ms() as i64
                } else {
                    60_000
                };
                if let Ok(mut sessions) = sessions_clean.write() {
                    sessions.retain(|_, entry| {
                        let timeout = if entry.is_dns { 5_000 } else { idle_ms };
                        if now_ms.saturating_sub(entry.last_active.load(Ordering::Relaxed))
                            > timeout
                        {
                            entry.close();
                        }
                        !entry.closed.load(Ordering::Acquire)
                    });
                    if use_live {
                        ACTIVE_UDP.store(sessions.len() as u32, Ordering::Release);
                    }
                };
            }
        });
        mgr
    }

    fn resolve_action(
        &self,
        src_ip: [u8; 4],
        src_port: u16,
        dst_ip: [u8; 4],
        dst_port: u16,
    ) -> (u32, RouteAction) {
        if crate::config::OPTIONS.is_enabled(crate::config::OPT_OS_APP_BINDING) {
            return (0, RouteAction::Proxy);
        }
        use crate::proc::flow_owner::{self, Owner};
        let mut owner = flow_owner::udp(src_port, false);
        if owner == Owner::Absent {
            let existing = self.sessions.read().is_ok_and(|sessions| {
                sessions.contains_key(&(src_ip, src_port, 0, dst_ip, dst_port))
            });
            if !existing {
                // A new native socket can have been opened since the cached snapshot.
                owner = flow_owner::udp(src_port, true);
            }
        }
        let pid = if let Owner::Process(pid) = owner {
            pid
        } else {
            0
        };
        let action = ROUTER.get().map_or(RouteAction::Proxy, |router| {
            router.decide_owner(owner, dst_ip)
        });
        (pid, action)
    }

    pub fn handle_outbound(
        &self,
        session_pkt: &Arc<WintunSession>,
        src_ip: [u8; 4],
        src_port: u16,
        dst_ip: [u8; 4],
        dst_port: u16,
        payload: &[u8],
    ) {
        let now_ms = elapsed_ms(self.start_time);
        let is_dns = dst_port == 53;
        let (pid, action) = self.resolve_action(src_ip, src_port, dst_ip, dst_port);
        if action == RouteAction::Drop {
            DROPPED_PKTS.fetch_add(1, Ordering::Relaxed);
            return;
        }

        // A single game or browser socket may talk to both LAN and VPN destinations.
        let key = (src_ip, src_port, pid, dst_ip, dst_port);
        let mut backoff = 0;
        if let Some(entry) = self.sessions.read().ok().and_then(|g| g.get(&key).cloned()) {
            if entry.action == action && !entry.closed.load(Ordering::Acquire) {
                if let Some(retry) = entry.renewal(now_ms) {
                    // Only replace this SOCKS association. The originating socket,
                    // Wintun, other flows and their routing policies stay untouched.
                    backoff = retry;
                } else {
                    entry.touch_and_send(now_ms, dst_ip, dst_port, payload);
                    return;
                }
            }
            entry.close();
        }

        let (socks_addr, phys_if, lan_ip) = if self.use_live {
            let cfg = live_config();
            (cfg.socks_addr(), cfg.phys_if_index(), cfg.phys_lan_ip())
        } else {
            (self.socks_addr, self.phys_if_index, self.lan_ip)
        };

        let direct = if action == RouteAction::Direct {
            let _guard = self.handle.enter();
            DirectUdpSession::new(phys_if, lan_ip).ok().map(Arc::new)
        } else {
            None
        };

        let (tx, rx) = mpsc::channel(128);
        let entry = Arc::new(UdpNatEntry {
            sender: tx,
            pending_bytes: self.pending_bytes.clone(),
            stopped: Notify::new(),
            replies: ReplyWatch::new(now_ms, backoff),
            direct,
            proxy: OnceLock::new(),
            last_dst: AtomicU64::new(pack_udp_dst(dst_ip, dst_port)),
            last_active: AtomicI64::new(now_ms),
            closed: AtomicBool::new(false),
            is_dns,
            action,
        });

        if let Ok(mut g) = self.sessions.write() {
            if g.len() >= MAX_SESSIONS && !g.contains_key(&key) {
                if let Some(p) = g
                    .iter()
                    .min_by_key(|(_, e)| {
                        (
                            !e.closed.load(Ordering::Acquire),
                            e.last_active.load(Ordering::Relaxed),
                        )
                    })
                    .map(|(&p, _)| p)
                {
                    if let Some(old) = g.remove(&p) {
                        old.close();
                    }
                }
            }
            if let Some(previous) = g.insert(key, entry.clone()) {
                previous.close();
            }
            if self.use_live {
                ACTIVE_UDP.store(g.len() as u32, Ordering::Release);
            }
        } else {
            DROPPED_PKTS.fetch_add(1, Ordering::Relaxed);
            return;
        }

        entry.send_outbound(dst_ip, dst_port, payload);
        spawn_udp_session_worker(
            &self.handle,
            entry,
            rx,
            UdpPath {
                socks_addr,
                phys_if,
                lan_ip,
                client: (src_ip, src_port),
            },
            session_pkt.clone(),
            self.start_time,
        );
    }
}

impl Drop for UdpManager {
    fn drop(&mut self) {
        if let Ok(entries) = self.sessions.write() {
            for entry in entries.values() {
                entry.close();
            }
        }
    }
}
