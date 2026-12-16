use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use windows_sys::Win32::Foundation::WAIT_FAILED;
use windows_sys::Win32::System::Threading::WaitForSingleObject;

use super::session::WintunSession;
use crate::config::{OPTIONS, OPT_BLOCK_QUIC, OPT_CLEAN_DNS, OPT_MSS_CLAMP};
use crate::dns::DnsResolver;
use crate::ffi::{RX_BYTES, TX_BYTES};
use crate::packet::{
    build_icmp_port_unreachable, calc_icmp_checksum, calc_ipv4_checksum, calc_tcp_checksum,
    clamp_tcp_mss, tcp_layout,
};
use crate::udp::UdpManager;

// In default-VPN mode Windows can forward a WSL NAT subnet into this
// adapter before rewriting its source. Replies must retain that guest address.
fn captured_source(src: [u8; 4], tun: [u8; 4], default_vpn: bool) -> bool {
    src == tun || (default_vpn && std::net::Ipv4Addr::from(src).is_private())
}

// The split bridge is not a fragment reassembler. Never interpret a
// continuation fragment as ports or relay an incomplete datagram.
fn ipv4_layout(packet: &[u8]) -> Option<(usize, usize)> {
    if packet.len() < 20 || packet[0] >> 4 != 4 {
        return None;
    }
    let header = usize::from(packet[0] & 15) * 4;
    let size = usize::from(u16::from_be_bytes([packet[2], packet[3]]));
    let fragments = u16::from_be_bytes([packet[6], packet[7]]);
    (header >= 20 && size >= header && size <= packet.len() && fragments & 0x3fff == 0)
        .then_some((header, size))
}

fn local_echo(pkt: &[u8], ihl: usize, gw: [u8; 4]) -> bool {
    pkt.len() >= ihl + 8 && pkt[16..20] == gw && pkt[ihl..ihl + 2] == [8, 0]
}

pub fn start_packet_worker(
    session: Arc<WintunSession>,
    running: Arc<AtomicBool>,
    tun_ip: [u8; 4],
    tun_gw: [u8; 4],
    tcp: tokio::sync::mpsc::Sender<Vec<u8>>,
    dns_resolver: Arc<DnsResolver>,
    udp_manager: Arc<UdpManager>,
) -> std::io::Result<std::thread::JoinHandle<()>> {
    std::thread::Builder::new()
        .name("idrug-wintun".into())
        .spawn(move || {
            let read_event = session.read_event();
            let default_vpn = OPTIONS.is_enabled(crate::config::OPT_OS_APP_BINDING)
                && !OPTIONS.is_enabled(crate::config::OPT_SCOPED_ROUTE);

            while running.load(Ordering::Acquire) {
                let mut processed = false;
                for _ in 0..64 {
                    let mut packet = match session.receive_packet() {
                        Ok(Some(packet)) => packet,
                        Ok(None) => break,
                        Err(code) => {
                            crate::config::set_last_error(format!("Wintun receive error {code}"));
                            return;
                        }
                    };
                    processed = true;
                    let pkt = packet.data();
                    RX_BYTES.fetch_add(pkt.len() as u64, Ordering::Relaxed);

                    if let Some((ihl, pkt_len)) = ipv4_layout(pkt) {
                        let pkt = &mut pkt[..pkt_len];
                        let proto = pkt[9];

                        if matches!(proto, 6 | 17) && pkt[12..16] != tun_ip {
                            crate::ffi::OTHER_SOURCE_PACKETS.fetch_add(1, Ordering::Relaxed);
                        }
                        if proto == 6 && ihl >= 20 && pkt_len >= ihl + 20 {
                            let src: [u8; 4] = pkt[12..16].try_into().unwrap();
                            let dst: [u8; 4] = pkt[16..20].try_into().unwrap();
                            if captured_source(src, tun_ip, default_vpn)
                                && dst != tun_ip
                                && dst != tun_gw
                            {
                                if let Some((header, total)) = tcp_layout(pkt) {
                                    let syn = pkt[header + 13] & 0x12 == 2;
                                    if syn {
                                        crate::ffi::TCP_SYN_SEEN.fetch_add(1, Ordering::Relaxed);
                                        if OPTIONS.is_enabled(OPT_MSS_CLAMP) {
                                            clamp_tcp_mss(pkt, OPTIONS.get_mss());
                                        }
                                    }
                                    // Windows may deliver an outbound offload placeholder.
                                    let sum = calc_tcp_checksum(src, dst, &pkt[header..total]);
                                    pkt[header + 16..header + 18]
                                        .copy_from_slice(&sum.to_be_bytes());
                                    let sum = calc_ipv4_checksum(&pkt[..header]);
                                    pkt[10..12].copy_from_slice(&sum.to_be_bytes());
                                    if tcp.try_send(pkt[..total].to_vec()).is_err() {
                                        crate::ffi::DROPPED_PKTS.fetch_add(1, Ordering::Relaxed);
                                    } else if syn {
                                        crate::ffi::TCP_SYN_INJECTED
                                            .fetch_add(1, Ordering::Relaxed);
                                    }
                                }
                            }
                        } else if proto == 17 && ihl >= 20 && pkt_len >= ihl + 8 {
                            let src_ip: [u8; 4] = pkt[12..16].try_into().unwrap();
                            let dst_ip: [u8; 4] = pkt[16..20].try_into().unwrap();
                            let src_port = u16::from_be_bytes([pkt[ihl], pkt[ihl + 1]]);
                            let dst_port = u16::from_be_bytes([pkt[ihl + 2], pkt[ihl + 3]]);
                            let udp_len = u16::from_be_bytes([pkt[ihl + 4], pkt[ihl + 5]]) as usize;

                            if captured_source(src_ip, tun_ip, default_vpn)
                                && udp_len >= 8
                                && pkt_len == ihl + udp_len
                            {
                                let payload = &pkt[ihl + 8..ihl + udp_len];
                                let is_quic_long = dst_port == 443
                                    && payload.len() >= 64
                                    && (payload[0] & 0xc0) == 0xc0
                                    && OPTIONS.is_enabled(OPT_BLOCK_QUIC);
                                if is_quic_long {
                                    let mut icmp_buf = [0u8; 64];
                                    if let Some(icmp_len) =
                                        build_icmp_port_unreachable(pkt, &mut icmp_buf)
                                    {
                                        if session.inject_packet(&icmp_buf[..icmp_len]) {
                                            TX_BYTES.fetch_add(icmp_len as u64, Ordering::Relaxed);
                                        }
                                    }
                                } else if dst_port == 53 && OPTIONS.is_enabled(OPT_CLEAN_DNS) {
                                    dns_resolver.handle_and_respond(
                                        &session, src_ip, dst_ip, src_port, dst_port, payload,
                                    );
                                } else {
                                    udp_manager.handle_outbound(
                                        &session, src_ip, src_port, dst_ip, dst_port, payload,
                                    );
                                }
                            }
                        } else if proto == 1 && local_echo(pkt, ihl, tun_gw) {
                            // Only the local virtual gateway can answer locally.
                            // A remote ICMP success cannot be inferred from SOCKS.
                            let orig_src: [u8; 4] = pkt[12..16].try_into().unwrap();
                            pkt.copy_within(16..20, 12);
                            pkt[16..20].copy_from_slice(&orig_src);
                            pkt[10..12].copy_from_slice(&[0, 0]);
                            let ip_csum = calc_ipv4_checksum(&pkt[..ihl]);
                            pkt[10..12].copy_from_slice(&ip_csum.to_be_bytes());
                            pkt[ihl] = 0;
                            pkt[ihl + 2..ihl + 4].copy_from_slice(&[0, 0]);
                            let icmp_csum = calc_icmp_checksum(&pkt[ihl..pkt_len]);
                            pkt[ihl + 2..ihl + 4].copy_from_slice(&icmp_csum.to_be_bytes());
                            if session.inject_packet(pkt) {
                                TX_BYTES.fetch_add(pkt_len as u64, Ordering::Relaxed);
                            }
                        }
                    } else {
                        crate::ffi::DROPPED_PKTS.fetch_add(1, Ordering::Relaxed);
                    }
                }

                if !processed && unsafe { WaitForSingleObject(read_event, 100) } == WAIT_FAILED {
                    crate::config::set_last_error("Wintun read event failed".to_owned());
                    return;
                }
            }
        })
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn rejects_invalid_lengths_and_partial_ipv4_and_never_fakes_remote_ping() {
        let mut p = [0; 32];
        p[0] = 0x45;
        p[3] = 28;
        p[6] = 0x40; // Don't Fragment is valid.
        p[20] = 8;
        let gw = [198, 18, 0, 2];
        assert_eq!(ipv4_layout(&p), Some((20, 28)));
        assert!(!local_echo(&p, 20, gw));
        p[16..20].copy_from_slice(&gw);
        assert!(local_echo(&p, 20, gw));
        p[7] = 1;
        assert!(ipv4_layout(&p).is_none());
        p[7] = 0;
        p[6] = 0x20;
        assert!(ipv4_layout(&p).is_none());
        p[6] = 0;
        for total in [0, 19, 33, 255] {
            p[3] = total;
            assert!(ipv4_layout(&p).is_none());
        }
        for len in 0..28 {
            p[3] = 28;
            assert!(ipv4_layout(&p[..len]).is_none());
        }
        for header in [0x44, 0x4f, 0x65] {
            p[0] = header;
            assert!(ipv4_layout(&p).is_none());
        }
    }

    #[test]
    fn forwarded_wsl_subnet_uses_only_the_default_vpn_policy() {
        let tun = [198, 18, 0, 1];
        for default_vpn in [true, false] {
            assert!(captured_source(tun, tun, default_vpn));
            assert_eq!(
                captured_source([172, 24, 1, 7], tun, default_vpn),
                default_vpn
            );
            assert!(!captured_source([8, 8, 8, 8], tun, default_vpn));
        }
    }
}
