//! Attribute IPv4 TCP by its original endpoint before applying executable rules.
//! A missing Windows socket and a failed or ambiguous lookup are distinct.
use super::tcp_table::fetch_ip_table;
use std::{
    collections::HashMap,
    sync::{LazyLock, Mutex},
    time::{Duration, Instant},
};
use windows_sys::Win32::Networking::WinSock::{AF_INET, AF_INET6};

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Owner {
    Process(u32),
    Absent,
    Unknown,
}

#[derive(Clone, Copy, Hash, PartialEq, Eq)]
enum Endpoint {
    Tcp(u16, [u8; 4], u16),
    Udp(u16),
}

#[derive(Default)]
struct Snapshot {
    entries: HashMap<Endpoint, Owner>,
    refreshed: Option<Instant>,
    complete: bool,
    buffer: Vec<u8>,
}

impl Snapshot {
    fn lookup(&mut self, key: Endpoint, tcp: bool, fresh: bool) -> Owner {
        if fresh
            || self
                .refreshed
                .is_none_or(|t| t.elapsed() >= Duration::from_millis(15))
        {
            self.entries.clear();
            self.complete = true;
            self.buffer.resize(self.buffer.len().max(4096), 0);
            for family in [AF_INET, AF_INET6] {
                if !fetch_ip_table(&mut self.buffer, tcp, family as u32)
                    || !parse_rows(&self.buffer, tcp, family == AF_INET6, &mut self.entries)
                {
                    self.complete = false;
                    break;
                }
            }
            self.refreshed = Some(Instant::now());
        }
        if self.complete {
            self.entries.get(&key).copied().unwrap_or(Owner::Absent)
        } else {
            Owner::Unknown
        }
    }
}

fn parse_rows(buf: &[u8], tcp: bool, v6: bool, entries: &mut HashMap<Endpoint, Owner>) -> bool {
    let stride = match (tcp, v6) {
        (true, false) => 24,
        (true, true) => 56,
        (false, false) => 12,
        (false, true) => 28,
    };
    let Some(header) = buf.get(..4) else {
        return false;
    };
    let count = u32::from_le_bytes(header.try_into().unwrap()) as usize;
    if count > (buf.len() - 4) / stride {
        return false;
    }
    for row in buf[4..].chunks_exact(stride).take(count) {
        let u32_at = |i: usize| u32::from_le_bytes(row[i..i + 4].try_into().unwrap());
        let port = |i: usize| u16::from_be_bytes([row[i], row[i + 1]]);
        let pid = u32_at(stride - 4);
        let key = if tcp {
            let (state, local, remote, dest_port) = if v6 {
                if row[24..36] != [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 255, 255] {
                    continue;
                }
                (u32_at(48), port(20), &row[36..40], port(44))
            } else {
                (u32_at(0), port(8), &row[12..16], port(16))
            };
            if matches!(state, 1 | 2 | 11 | 12) {
                continue;
            }
            Endpoint::Tcp(local, remote.try_into().unwrap(), dest_port)
        } else {
            if v6 && row[..16] != [0; 16] && row[..12] != [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 255, 255] {
                continue;
            }
            Endpoint::Udp(port(if v6 { 20 } else { 4 }))
        };
        let found = if pid == 0 {
            Owner::Unknown
        } else {
            Owner::Process(pid)
        };
        entries
            .entry(key)
            .and_modify(|v| {
                if *v != found {
                    *v = Owner::Unknown
                }
            })
            .or_insert(found);
    }
    true
}

static TCP: LazyLock<Mutex<Snapshot>> = LazyLock::new(Default::default);
static UDP: LazyLock<Mutex<Snapshot>> = LazyLock::new(Default::default);

pub fn tcp(port: u16, remote: [u8; 4], dest_port: u16) -> Owner {
    TCP.lock().map_or(Owner::Unknown, |mut s| {
        s.lookup(Endpoint::Tcp(port, remote, dest_port), true, false)
    })
}
pub fn udp(port: u16, fresh: bool) -> Owner {
    UDP.lock().map_or(Owner::Unknown, |mut s| {
        s.lookup(Endpoint::Udp(port), false, fresh)
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    fn row(port: u16, dst: [u8; 4], pid: u32) -> [u8; 24] {
        let mut r = [0; 24];
        r[..4].copy_from_slice(&5u32.to_le_bytes());
        r[8..10].copy_from_slice(&port.to_be_bytes());
        r[12..16].copy_from_slice(&dst);
        r[16..18].copy_from_slice(&443u16.to_be_bytes());
        r[20..].copy_from_slice(&pid.to_le_bytes());
        r
    }
    #[test]
    fn same_source_port_different_peers_have_independent_owners() {
        let mut owners = HashMap::new();
        let mut buf = 2u32.to_le_bytes().to_vec();
        buf.extend(row(40001, [192, 0, 2, 1], 11));
        buf.extend(row(40001, [192, 0, 2, 2], 22));
        assert!(parse_rows(&buf, true, false, &mut owners));
        assert_eq!(
            owners[&Endpoint::Tcp(40001, [192, 0, 2, 1], 443)],
            Owner::Process(11)
        );
        assert_eq!(
            owners[&Endpoint::Tcp(40001, [192, 0, 2, 2], 443)],
            Owner::Process(22)
        );
        let mut duplicate = 1u32.to_le_bytes().to_vec();
        duplicate.extend(row(40001, [192, 0, 2, 1], 33));
        assert!(parse_rows(&duplicate, true, false, &mut owners));
        assert_eq!(
            owners[&Endpoint::Tcp(40001, [192, 0, 2, 1], 443)],
            Owner::Unknown
        );
        assert!(!parse_rows(&buf[..buf.len() - 1], true, false, &mut owners));
    }
    #[test]
    fn no_windows_socket_uses_exclude_default_but_ambiguous_lookup_stays_closed() {
        use crate::router::{RouteAction, SplitMode, SplitRouter};
        let dst = [203, 0, 113, 9];
        let r = SplitRouter::new(SplitMode::Exclude, &["chrome.exe"]);
        assert_eq!(r.decide_owner(Owner::Absent, dst), RouteAction::Proxy);
        assert_eq!(r.decide_owner(Owner::Unknown, dst), RouteAction::Drop);
        assert_eq!(r.decide(87, b"chrome.exe", dst), RouteAction::Direct);
        r.set_rules(SplitMode::Include, "chrome.exe");
        assert_eq!(r.decide_owner(Owner::Absent, dst), RouteAction::Drop);
    }
}
