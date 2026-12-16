use super::tcp_stack::start_tcp_stack;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::time::Duration;

use super::adapter::*;
use super::lifecycle::*;
use super::routes::*;
use super::session::{WintunAdapter, WintunSession};
use super::worker::start_packet_worker;
use crate::config::{fmt_ipv4, live_config, push_log, set_last_error, LOG_INFO};
use crate::dns::DnsResolver;
use crate::ffi::{ROUTER, RUNNING};
use crate::udp::UdpManager;

pub struct TunnelEngine {
    pub adapter_name: String,
    pub tun_ip: [u8; 4],
    pub tun_gw: [u8; 4],
    pub socks_addr: String,
    pub phys_if_index: u32,
    pub phys_gateway: String,
    pub phys_lan_ip: [u8; 4],
    pub ring_capacity: u32,
    pub running: Arc<AtomicBool>,
    adapter: Option<Arc<WintunAdapter>>,
    session: Option<Arc<WintunSession>>,
    capture_routes: OwnedRoutes,
    bypassed_routes: OwnedRoutes,
    worker: Option<std::thread::JoinHandle<()>>,
    tcp_finished: Option<std::sync::mpsc::Receiver<()>>,
}

impl TunnelEngine {
    pub fn new(socks_addr: &str, phys_if_index: u32, ring_capacity: u32) -> Self {
        let cfg = live_config();
        if let Ok(parsed) = socks_addr.parse() {
            cfg.set_socks_addr(parsed);
        }
        Self {
            adapter_name: cfg.adapter_name(),
            tun_ip: cfg.tun_ip(),
            tun_gw: cfg.tun_gw(),
            socks_addr: cfg.socks_addr().to_string(),
            phys_if_index: if phys_if_index > 0 {
                phys_if_index
            } else {
                cfg.phys_if_index()
            },
            phys_gateway: cfg.phys_gateway(),
            phys_lan_ip: cfg.phys_lan_ip(),
            ring_capacity: if ring_capacity == 0 {
                0x400000
            } else {
                ring_capacity.clamp(0x100000, 0x2000000)
            },
            running: Arc::new(AtomicBool::new(false)),
            adapter: None,
            session: None,
            capture_routes: OwnedRoutes::default(),
            bypassed_routes: OwnedRoutes::default(),
            worker: None,
            tcp_finished: None,
        }
    }

    pub fn start(&mut self) -> Result<(), String> {
        if self.running.load(Ordering::Acquire) {
            return Ok(());
        }

        self.running = Arc::new(AtomicBool::new(true));
        let cfg = live_config();
        let rt = crate::ffi::runtime()?;

        if let Some(r) = ROUTER.get() {
            r.set_tun_endpoints(self.tun_ip, self.tun_gw);
        }

        push_log(
            LOG_INFO,
            format!(
                "Opening Wintun adapter '{}' ({})",
                self.adapter_name,
                fmt_ipv4(self.tun_ip)
            ),
        );
        let adapter = WintunAdapter::create_or_open(&self.adapter_name, "Byp").map_err(|e| {
            self.running.store(false, Ordering::Release);
            set_last_error(e)
        })?;
        let adapter = Arc::new(adapter);
        let tun_if_index = adapter.if_index();
        cfg.set_tun_if_index(tun_if_index);

        let os_binding = crate::config::OPTIONS.is_enabled(crate::config::OPT_OS_APP_BINDING);
        if !os_binding
            && (is_virtual_adapter(self.phys_if_index)
                || self.phys_lan_ip == [0; 4]
                || self.phys_gateway.is_empty())
        {
            let path = detect_physical_adapter();
            self.phys_if_index = path.if_index;
            self.phys_gateway = path.gateway;
            self.phys_lan_ip = path.lan_ip;
        }
        if self.phys_if_index == 0
            || self.phys_if_index == tun_if_index
            || self.phys_lan_ip == [0; 4]
            || self.phys_gateway.parse::<std::net::Ipv4Addr>().is_err()
        {
            return Err(set_last_error("No usable physical interface".to_owned()));
        }
        cfg.set_physical_if(
            self.phys_if_index,
            Some(&self.phys_gateway),
            Some(self.phys_lan_ip),
        );

        let session = Arc::new(adapter.start_session(self.ring_capacity).map_err(|e| {
            self.running.store(false, Ordering::Release);
            set_last_error(e)
        })?);
        let luid = setup_adapter_interface(tun_if_index, self.tun_ip, cfg.mtu())
            .map_err(|code| set_last_error(format!("Configure Wintun IPv4: {code}")))?;
        if !os_binding {
            sync_proxy_pid(cfg.socks_addr().port());
        }
        let dns_resolver = Arc::new(DnsResolver::new_live(rt.handle().clone()));
        let udp_manager = Arc::new(UdpManager::new_live(rt.handle().clone()));

        let _guard = rt.enter();
        let output = session.clone();
        let (tcp, finished) = start_tcp_stack(
            move |packet| output.inject_packet(packet),
            cfg.mtu() as usize,
        )
        .map_err(|e| set_last_error(format!("Split TCP stack: {e}")))?;
        self.tcp_finished = Some(finished);
        self.worker = Some(
            start_packet_worker(
                session.clone(),
                self.running.clone(),
                self.tun_ip,
                self.tun_gw,
                tcp,
                dns_resolver,
                udp_manager,
            )
            .map_err(|e| set_last_error(format!("Start Wintun reader: {e}")))?,
        );

        self.session = Some(session);
        self.adapter = Some(adapter);
        let scoped = crate::config::OPTIONS.is_enabled(crate::config::OPT_SCOPED_ROUTE);
        let routes = captures(luid, self.tun_gw, scoped, cfg.ipv6_block());
        if let Err(code) = self.capture_routes.install(&routes) {
            self.stop();
            return Err(set_last_error(format!("Install Wintun routes: {code}")));
        }

        // OS binding already routes the worker. Skip the redundant system-wide
        // process/socket scan every two seconds in the iDrug path.
        if !os_binding {
            let running = self.running.clone();
            rt.spawn(async move {
                while running.load(Ordering::Acquire) {
                    sync_proxy_pid(live_config().socks_addr().port());
                    tokio::time::sleep(Duration::from_secs(2)).await;
                }
            });
        }
        RUNNING.store(true, Ordering::Release);
        push_log(
            LOG_INFO,
            format!(
                "Zeltun active on '{}' (MTU={}, Ring={}MB)",
                self.adapter_name,
                cfg.mtu(),
                self.ring_capacity / (1024 * 1024)
            ),
        );
        Ok(())
    }

    pub fn update_physical_if(&mut self, if_idx: u32, gw: &str, lan_ip: [u8; 4]) {
        let old_index = self.phys_if_index;
        let old_gw = self.phys_gateway.clone();
        let target_gw = if gw.is_empty() {
            old_gw.clone()
        } else {
            gw.to_string()
        };
        let target_idx = if if_idx > 0 {
            if_idx
        } else {
            self.phys_if_index
        };
        let target_ip = if lan_ip != [0, 0, 0, 0] {
            lan_ip
        } else {
            self.phys_lan_ip
        };
        live_config().set_physical_if(target_idx, Some(&target_gw), Some(target_ip));
        self.phys_if_index = target_idx;
        self.phys_gateway = target_gw.clone();
        self.phys_lan_ip = target_ip;
        if (old_gw != target_gw || old_index != target_idx) && self.clear_bypass_routes() {
            for ip in live_config().custom_bypass_ips() {
                if !self.add_bypass_ip_runtime(ip) {
                    set_last_error("Unable to migrate an explicitly configured route");
                }
            }
        }
    }

    pub fn add_bypass_ip_runtime(&mut self, ip: [u8; 4]) -> bool {
        let Ok(luid) = interface_luid(self.phys_if_index) else {
            return false;
        };
        let Ok(gw) = self.phys_gateway.parse() else {
            return false;
        };
        if self
            .bypassed_routes
            .install(&[Route::bypass(luid, ip, gw)])
            .is_err()
        {
            return false;
        }
        if let Some(r) = ROUTER.get() {
            r.add_bypassed_ip(ip);
        }
        true
    }

    pub fn clear_bypass_routes(&mut self) -> bool {
        self.bypassed_routes.clear()
    }

    pub fn healthy(&self) -> bool {
        self.running.load(Ordering::Acquire)
            && self
                .worker
                .as_ref()
                .is_some_and(|thread| !thread.is_finished())
            && self.tcp_finished.as_ref().is_some_and(|done| {
                matches!(done.try_recv(), Err(std::sync::mpsc::TryRecvError::Empty))
            })
    }

    pub fn stop(&mut self) -> bool {
        if !self.running.swap(false, Ordering::SeqCst) {
            return self.capture_routes.clear() & self.clear_bypass_routes();
        }
        let mut clean = self.capture_routes.clear() & self.clear_bypass_routes();
        live_config().set_tun_if_index(0);
        if let Some(worker) = self.worker.take() {
            let _ = worker.join();
        }
        if let Some(done) = self.tcp_finished.take() {
            let _ = done.recv_timeout(Duration::from_secs(1));
        }
        self.session.take();
        self.adapter.take();
        RUNNING.store(false, Ordering::Release);
        if !clean {
            clean = self.capture_routes.clear() & self.clear_bypass_routes();
        }
        push_log(LOG_INFO, "Zeltun tunnel engine stopped.");
        clean
    }
}

impl Drop for TunnelEngine {
    fn drop(&mut self) {
        if self.running.load(Ordering::Acquire) {
            self.stop();
        }
    }
}
