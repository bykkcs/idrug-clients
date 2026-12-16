pub mod checksum;
pub mod icmp;
pub mod mss;
pub mod sessions;

#[cfg(test)]
mod tests;

pub use checksum::*;
pub use icmp::*;
pub use mss::*;
pub use sessions::*;

pub fn build_udp_packet_into(
    src_ip: [u8; 4],
    dst_ip: [u8; 4],
    src_port: u16,
    dst_port: u16,
    payload: &[u8],
    pkt: &mut [u8],
) -> usize {
    let tot_len = 20 + 8 + payload.len();
    if pkt.len() < tot_len || tot_len > u16::MAX as usize {
        return 0;
    }
    pkt[..28].fill(0);

    // IPv4 Header (20 bytes)
    pkt[0] = 0x45;
    pkt[2..4].copy_from_slice(&(tot_len as u16).to_be_bytes());
    pkt[6..8].copy_from_slice(&0x4000u16.to_be_bytes()); // DF flag
    pkt[8] = 64; // TTL
    pkt[9] = 17; // Protocol UDP
    pkt[12..16].copy_from_slice(&src_ip);
    pkt[16..20].copy_from_slice(&dst_ip);
    let ip_csum = calc_ipv4_checksum(&pkt[0..20]);
    pkt[10..12].copy_from_slice(&ip_csum.to_be_bytes());

    // UDP Header (8 bytes)
    pkt[20..22].copy_from_slice(&src_port.to_be_bytes());
    pkt[22..24].copy_from_slice(&dst_port.to_be_bytes());
    let udp_len = (8 + payload.len()) as u16;
    pkt[24..26].copy_from_slice(&udp_len.to_be_bytes());
    pkt[28..tot_len].copy_from_slice(payload);

    let udp_csum = calc_udp_checksum(src_ip, dst_ip, &pkt[20..tot_len]);
    pkt[26..28].copy_from_slice(&udp_csum.to_be_bytes());

    tot_len
}

pub fn build_udp_packet(
    src_ip: [u8; 4],
    dst_ip: [u8; 4],
    src_port: u16,
    dst_port: u16,
    payload: &[u8],
) -> Vec<u8> {
    let mut pkt = vec![0u8; 20 + 8 + payload.len()];
    build_udp_packet_into(src_ip, dst_ip, src_port, dst_port, payload, &mut pkt);
    pkt
}

// Incremental updates require a complete input checksum. Wintun injection
// needs a valid wire checksum regardless of the state of the captured header.
pub(crate) fn tcp_layout(pkt: &[u8]) -> Option<(usize, usize)> {
    if pkt.len() < 40 || pkt[0] >> 4 != 4 || pkt[9] != 6 {
        return None;
    }
    let header = usize::from(pkt[0] & 15) * 4;
    let total = usize::from(u16::from_be_bytes([pkt[2], pkt[3]]));
    let fragments = u16::from_be_bytes([pkt[6], pkt[7]]) & 0x3fff;
    if header < 20 || total > pkt.len() || header + 20 > total || fragments != 0 {
        return None;
    }
    let tcp_header = usize::from(pkt[header + 12] >> 4) * 4;
    (tcp_header >= 20 && header + tcp_header <= total).then_some((header, total))
}

fn write_redirect_headers(
    pkt: &mut [u8],
    header: usize,
    total: usize,
    src: [u8; 4],
    dst: [u8; 4],
    port_offset: usize,
    port: u16,
) {
    if pkt[header + 13] & 2 != 0 {
        let orig_src = pkt[12..16].try_into().unwrap();
        let orig_dst = pkt[16..20].try_into().unwrap();
        let checksum = calc_tcp_checksum(orig_src, orig_dst, &pkt[header..total]);
        if u16::from_be_bytes([pkt[header + 16], pkt[header + 17]]) != checksum {
            crate::ffi::TCP_SYN_CHECKSUM_REPAIRED
                .fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        }
    }
    pkt[12..16].copy_from_slice(&src);
    pkt[16..20].copy_from_slice(&dst);
    pkt[header + port_offset..header + port_offset + 2].copy_from_slice(&port.to_be_bytes());
    let tcp = calc_tcp_checksum(src, dst, &pkt[header..total]);
    pkt[header + 16..header + 18].copy_from_slice(&tcp.to_be_bytes());
    let ip = calc_ipv4_checksum(&pkt[..header]);
    pkt[10..12].copy_from_slice(&ip.to_be_bytes());
}

/// Redirect an outgoing TCP segment to the local listener.
pub fn rewrite_outbound_tcp(
    pkt: &mut [u8],
    tun_ip: [u8; 4],
    tun_gw: [u8; 4],
    listen_port: u16,
) -> bool {
    let Some((header, total)) = tcp_layout(pkt) else {
        return false;
    };
    let dst: [u8; 4] = pkt[16..20].try_into().unwrap();
    if pkt[12..16] != tun_ip || dst == tun_ip || dst == tun_gw {
        return false;
    }
    let src_port = u16::from_be_bytes([pkt[header], pkt[header + 1]]);
    let dst_port = u16::from_be_bytes([pkt[header + 2], pkt[header + 3]]);
    SESSIONS.store(src_port, dst, dst_port);
    write_redirect_headers(pkt, header, total, tun_gw, tun_ip, 2, listen_port);
    true
}

/// Return a listener segment to the original local socket.
pub fn rewrite_inbound_tcp(
    pkt: &mut [u8],
    tun_ip: [u8; 4],
    tun_gw: [u8; 4],
    listen_port: u16,
) -> bool {
    let Some((header, total)) = tcp_layout(pkt) else {
        return false;
    };
    if pkt[12..16] != tun_ip
        || pkt[16..20] != tun_gw
        || pkt[header..header + 2] != listen_port.to_be_bytes()
    {
        return false;
    }
    let dst_port = u16::from_be_bytes([pkt[header + 2], pkt[header + 3]]);
    let Some((remote, remote_port)) = SESSIONS.load(dst_port) else {
        return false;
    };
    write_redirect_headers(pkt, header, total, remote, tun_ip, 0, remote_port);
    true
}
