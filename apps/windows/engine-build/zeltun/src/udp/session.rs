use super::recovery::ReplyWatch;
use std::net::SocketAddr;
use std::sync::atomic::{AtomicBool, AtomicI64, AtomicU64, Ordering};
use std::sync::{Arc, OnceLock};
use std::time::Instant;
use tokio::sync::{mpsc, Notify, OwnedSemaphorePermit, Semaphore};

use super::direct::DirectUdpSession;
use super::socks5::Socks5UdpClient;
use crate::config::{OPTIONS, OPT_STRICT_ANTI_LEAK};
use crate::driver::WintunSession;
use crate::ffi::{DIRECT_BYTES, DROPPED_PKTS, PROXY_BYTES, TX_BYTES};
use crate::packet::{build_udp_packet, build_udp_packet_into};
use crate::router::RouteAction;

#[inline(always)]
pub(super) fn elapsed_ms(start: Instant) -> i64 {
    (start.elapsed().as_millis() & 0x7fffffffffffffff) as i64
}

pub(super) struct QueuedPacket {
    ip: [u8; 4],
    port: u16,
    payload: Vec<u8>,
    _budget: OwnedSemaphorePermit,
}

pub struct UdpNatEntry {
    pub(super) sender: mpsc::Sender<QueuedPacket>,
    pub(super) pending_bytes: Arc<Semaphore>,
    pub(super) stopped: Notify,
    pub(super) replies: ReplyWatch,
    pub direct: Option<Arc<DirectUdpSession>>,
    pub proxy: OnceLock<Arc<Socks5UdpClient>>,
    pub last_dst: AtomicU64,
    pub last_active: AtomicI64,
    pub closed: AtomicBool,
    pub is_dns: bool,
    pub action: RouteAction,
}

#[inline(always)]
fn record_udp_bytes(action: RouteAction, bytes: usize) {
    let n = bytes as u64;
    if action == RouteAction::Direct {
        DIRECT_BYTES.fetch_add(n, Ordering::Relaxed);
    } else {
        PROXY_BYTES.fetch_add(n, Ordering::Relaxed);
    }
}

impl UdpNatEntry {
    pub(super) fn close(&self) {
        self.closed.store(true, Ordering::Release);
        self.stopped.notify_one();
    }

    pub(super) fn renewal(&self, now: i64) -> Option<u8> {
        if self.action != RouteAction::Proxy || self.is_dns || self.proxy.get().is_none() {
            return None;
        }
        self.replies.outbound(now)
    }

    fn enqueue(&self, ip: [u8; 4], port: u16, payload: &[u8]) -> Option<()> {
        // Reserve both limits before allocating, including during SOCKS startup.
        let slot = self.sender.try_reserve().ok()?;
        let size = u32::try_from(payload.len()).ok()?.max(1);
        let budget = self
            .pending_bytes
            .clone()
            .try_acquire_many_owned(size)
            .ok()?;
        slot.send(QueuedPacket {
            ip,
            port,
            payload: payload.to_vec(),
            _budget: budget,
        });
        Some(())
    }

    #[inline]
    pub fn touch_and_send(&self, now_ms: i64, dst_ip: [u8; 4], dst_port: u16, payload: &[u8]) {
        self.last_active.store(now_ms, Ordering::Relaxed);
        self.send_outbound(dst_ip, dst_port, payload);
    }

    #[inline]
    pub fn send_outbound(&self, dst_ip: [u8; 4], dst_port: u16, payload: &[u8]) {
        self.last_dst
            .store(pack_udp_dst(dst_ip, dst_port), Ordering::Relaxed);
        let sent = self
            .direct
            .as_ref()
            .is_some_and(|d| d.try_send_packet(dst_ip, dst_port, payload).is_ok())
            || self
                .proxy
                .get()
                .is_some_and(|p| p.try_send_packet(dst_ip, dst_port, payload).is_ok());
        if sent {
            record_udp_bytes(self.action, payload.len());
        } else if self.enqueue(dst_ip, dst_port, payload).is_none() {
            DROPPED_PKTS.fetch_add(1, Ordering::Relaxed);
        }
    }
}

#[inline(always)]
pub(crate) fn pack_udp_dst(ip: [u8; 4], port: u16) -> u64 {
    (u32::from_le_bytes(ip) as u64) | ((port as u64) << 32)
}

#[inline(always)]
pub(crate) fn unpack_udp_dst(val: u64) -> ([u8; 4], u16) {
    ((val as u32).to_le_bytes(), (val >> 32) as u16)
}

#[inline]
fn inject_udp_reply(
    session_pkt: &Arc<WintunSession>,
    entry: &UdpNatEntry,
    (mut r_ip, mut r_port): ([u8; 4], u16),
    (tun_ip, src_port): ([u8; 4], u16),
    payload: &[u8],
    start_time: Instant,
) {
    if entry.closed.load(Ordering::Acquire) {
        return;
    }
    let now = elapsed_ms(start_time);
    entry.last_active.store(now, Ordering::Relaxed);
    entry.replies.reply(now);
    if r_ip == [0, 0, 0, 0] || r_port == 0 {
        let (fb_ip, fb_port) = unpack_udp_dst(entry.last_dst.load(Ordering::Relaxed));
        if r_ip == [0, 0, 0, 0] {
            r_ip = fb_ip;
        }
        if r_port == 0 {
            r_port = fb_port;
        }
    }
    let mut pkt_buf = [0u8; 4096];
    let pkt_len = build_udp_packet_into(r_ip, tun_ip, r_port, src_port, payload, &mut pkt_buf);
    let ok = if pkt_len > 0 {
        session_pkt
            .inject_packet(&pkt_buf[..pkt_len])
            .then(|| TX_BYTES.fetch_add(pkt_len as u64, Ordering::Relaxed))
            .is_some()
    } else {
        let resp = build_udp_packet(r_ip, tun_ip, r_port, src_port, payload);
        session_pkt
            .inject_packet(&resp)
            .then(|| TX_BYTES.fetch_add(resp.len() as u64, Ordering::Relaxed))
            .is_some()
    };
    if ok {
        record_udp_bytes(entry.action, payload.len());
    } else {
        DROPPED_PKTS.fetch_add(1, Ordering::Relaxed);
    }
}

fn account_queued_send(action: RouteAction, result: std::io::Result<()>, len: usize) {
    if result.is_ok() {
        record_udp_bytes(action, len);
    } else {
        DROPPED_PKTS.fetch_add(1, Ordering::Relaxed);
    }
}

pub(super) struct UdpPath {
    pub socks_addr: SocketAddr,
    pub phys_if: u32,
    pub lan_ip: [u8; 4],
    pub client: ([u8; 4], u16),
}

pub(super) fn spawn_udp_session_worker(
    handle: &tokio::runtime::Handle,
    entry: Arc<UdpNatEntry>,
    mut rx: mpsc::Receiver<QueuedPacket>,
    UdpPath {
        socks_addr,
        phys_if,
        lan_ip,
        client,
    }: UdpPath,
    session_pkt: Arc<WintunSession>,
    start_time: Instant,
) {
    handle.spawn(async move {
        // Cancel a pending handshake, send or receive immediately on eviction.
        // No detached sender and no four wakeups/second per idle socket.
        let transfer = async {
            if entry.action == RouteAction::Proxy {
                match Socks5UdpClient::connect(socks_addr, phys_if).await {
                    Ok(proxy) => {
                        let proxy = Arc::new(proxy);
                        while let Ok(packet) = rx.try_recv() {
                            if entry.closed.load(Ordering::Acquire) {
                                return;
                            }
                            let res = proxy
                                .send_packet(packet.ip, packet.port, &packet.payload)
                                .await;
                            account_queued_send(entry.action, res, packet.payload.len());
                        }
                        let _ = entry.proxy.set(proxy.clone());
                        let sender = async {
                            while let Some(packet) = rx.recv().await {
                                let res = proxy
                                    .send_packet(packet.ip, packet.port, &packet.payload)
                                    .await;
                                account_queued_send(entry.action, res, packet.payload.len());
                            }
                        };
                        let receiver = async {
                            let mut buf = [0u8; 4096];
                            while let Ok((n, ip, port)) = proxy.recv_packet(&mut buf).await {
                                inject_udp_reply(
                                    &session_pkt,
                                    &entry,
                                    (ip, port),
                                    client,
                                    &buf[..n],
                                    start_time,
                                );
                            }
                        };
                        tokio::select! {
                            _ = proxy.wait_tcp_closed() => (),
                            _ = sender => (),
                            _ = receiver => (),
                        };
                        return;
                    }
                    Err(e) => {
                        crate::config::push_log(
                            crate::config::LOG_WARN,
                            format!("SOCKS5 UDP Associate failed: {}", e),
                        );
                        if !entry.is_dns || OPTIONS.is_enabled(OPT_STRICT_ANTI_LEAK) {
                            DROPPED_PKTS.fetch_add(rx.len() as u64, Ordering::Relaxed);
                            return;
                        }
                    }
                }
            } else if entry.action != RouteAction::Direct {
                return;
            }

            let direct = match &entry.direct {
                Some(d) => d.clone(),
                None => match DirectUdpSession::new(phys_if, lan_ip) {
                    Ok(d) => Arc::new(d),
                    Err(_) => {
                        DROPPED_PKTS.fetch_add(rx.len() as u64, Ordering::Relaxed);
                        return;
                    }
                },
            };
            let sender = async {
                while let Some(packet) = rx.recv().await {
                    let res = direct
                        .send_packet(packet.ip, packet.port, &packet.payload)
                        .await;
                    account_queued_send(RouteAction::Direct, res, packet.payload.len());
                }
            };
            let receiver = async {
                let mut buf = [0u8; 4096];
                while let Ok((n, ip, port)) = direct.recv_packet(&mut buf).await {
                    inject_udp_reply(
                        &session_pkt,
                        &entry,
                        (ip, port),
                        client,
                        &buf[..n],
                        start_time,
                    );
                }
            };
            tokio::select! {
                _ = sender => (),
                _ = receiver => (),
            };
        };
        tokio::select! {
            biased;
            _ = entry.stopped.notified() => (),
            _ = transfer => (),
        }
        entry.closed.store(true, Ordering::Release);
    });
}
