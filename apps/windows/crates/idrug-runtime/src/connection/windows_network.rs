//! Read-only IP Helper queries. No PowerShell/WMI in the connection health loop.
use super::{
    plan::{TUN_NAME, TUN_V4},
    ConnectionError, Result,
};
use serde::Serialize;
use std::{
    net::{IpAddr, Ipv4Addr, Ipv6Addr},
    ptr,
};
use windows_sys::Win32::{
    Foundation::ERROR_BUFFER_OVERFLOW,
    NetworkManagement::{IpHelper::*, Ndis::IfOperStatusUp},
    Networking::WinSock::*,
};
#[derive(Serialize)]
pub(crate) struct Adapter {
    pub name: String,
    pub index: u32,
    pub ipv6_index: u32,
    pub up: bool,
    pub addresses: Vec<IpAddr>,
}
#[derive(Serialize)]
pub(crate) struct Route {
    pub index: u32,
    pub address: IpAddr,
    pub prefix: u8,
    pub metric: u32,
}
pub(crate) fn adapters_snapshot() -> Result<Vec<Adapter>> {
    let mut bytes = 16_384u32;
    let mut buffer = Vec::<usize>::new();
    for _ in 0..4 {
        if bytes > 4 * 1024 * 1024 {
            return Err(ConnectionError::Probe);
        }
        buffer.resize((bytes as usize).div_ceil(std::mem::size_of::<usize>()), 0);
        let result = unsafe {
            GetAdaptersAddresses(
                AF_UNSPEC as u32,
                GAA_FLAG_SKIP_ANYCAST | GAA_FLAG_SKIP_MULTICAST | GAA_FLAG_SKIP_DNS_SERVER,
                ptr::null(),
                buffer.as_mut_ptr().cast(),
                &mut bytes,
            )
        };
        if result == ERROR_BUFFER_OVERFLOW {
            continue;
        }
        if result != 0 {
            return Err(ConnectionError::Probe);
        }
        let mut adapters = vec![];
        let mut current = buffer.as_ptr().cast::<IP_ADAPTER_ADDRESSES_LH>();
        let mut count = 0;
        while !current.is_null() {
            count += 1;
            if count > 4096 {
                return Err(ConnectionError::Probe);
            }
            let a = unsafe { &*current };
            let mut addresses = vec![];
            let mut address = a.FirstUnicastAddress;
            let mut n = 0;
            while !address.is_null() {
                n += 1;
                if n > 4096 {
                    return Err(ConnectionError::Probe);
                }
                let u = unsafe { &*address };
                if let Some(ip) =
                    unsafe { socket_ip(u.Address.lpSockaddr, u.Address.iSockaddrLength) }
                {
                    addresses.push(ip);
                }
                address = u.Next;
            }
            adapters.push(Adapter {
                name: unsafe { wide_name(a.FriendlyName) },
                index: unsafe { a.Anonymous1.Anonymous.IfIndex },
                ipv6_index: a.Ipv6IfIndex,
                up: a.OperStatus == IfOperStatusUp,
                addresses,
            });
            current = a.Next;
        }
        return Ok(adapters);
    }
    Err(ConnectionError::Probe)
}
pub(crate) fn snapshot() -> Result<(Vec<Adapter>, Vec<Route>)> {
    let adapters = adapters_snapshot()?;
    Ok((adapters, routes()?))
}
unsafe fn wide_name(p: *const u16) -> String {
    if p.is_null() {
        return String::new();
    }
    let mut size = 0;
    while size < 1024 && *p.add(size) != 0 {
        size += 1;
    }
    String::from_utf16_lossy(std::slice::from_raw_parts(p, size))
}
unsafe fn socket_ip(p: *const SOCKADDR, size: i32) -> Option<IpAddr> {
    if p.is_null() || size < std::mem::size_of::<SOCKADDR>() as i32 {
        return None;
    }
    match (*p).sa_family {
        AF_INET if size >= std::mem::size_of::<SOCKADDR_IN>() as i32 => Some(
            Ipv4Addr::from(
                (*(p.cast::<SOCKADDR_IN>()))
                    .sin_addr
                    .S_un
                    .S_addr
                    .to_ne_bytes(),
            )
            .into(),
        ),
        AF_INET6 if size >= std::mem::size_of::<SOCKADDR_IN6>() as i32 => {
            Some(Ipv6Addr::from((*(p.cast::<SOCKADDR_IN6>())).sin6_addr.u.Byte).into())
        }
        _ => None,
    }
}
fn routes() -> Result<Vec<Route>> {
    struct Table(*mut MIB_IPFORWARD_TABLE2);
    impl Drop for Table {
        fn drop(&mut self) {
            unsafe { FreeMibTable(self.0.cast()) }
        }
    }
    let mut raw = ptr::null_mut();
    if unsafe { GetIpForwardTable2(AF_UNSPEC, &mut raw) } != 0 || raw.is_null() {
        return Err(ConnectionError::Probe);
    }
    let table = Table(raw);
    let n = unsafe { (*table.0).NumEntries } as usize;
    if n > 1_000_000 {
        return Err(ConnectionError::Probe);
    }
    let rows = unsafe {
        std::slice::from_raw_parts(
            ptr::addr_of!((*table.0).Table).cast::<MIB_IPFORWARD_ROW2>(),
            n,
        )
    };
    Ok(rows
        .iter()
        .filter_map(|r| {
            let p = &r.DestinationPrefix;
            let address = unsafe {
                socket_ip(
                    ptr::addr_of!(p.Prefix).cast(),
                    std::mem::size_of::<SOCKADDR_INET>() as i32,
                )
            }?;
            Some(Route {
                index: r.InterfaceIndex,
                address,
                prefix: p.PrefixLength,
                metric: r.Metric,
            })
        })
        .collect())
}
fn is_tun_adapter(a: &Adapter, ip: IpAddr) -> bool {
    let lower = a.name.to_lowercase();
    let name_match = lower.contains("idrug")
        || lower.contains("wintun")
        || lower.starts_with("подключение по локальной сети")
        || lower.starts_with("беспроводная сеть")
        || lower.starts_with("сетевое подключение")
        || lower.starts_with("local area connection")
        || lower.starts_with("ethernet");
    (name_match || a.name == TUN_NAME || a.name.starts_with(TUN_NAME)) && a.addresses.contains(&ip)
}

/// Observe readiness independently of the routing policy. This is the prerequisite
/// for acknowledging an elevated TUN start; traffic checks remain separate.
pub(crate) fn tun_ready() -> Result<bool> {
    let adapters = adapters_snapshot()?;
    Ok(tun_ready_snapshot(&adapters))
}

/// Confirms both the live Wintun address and the active IPv4 route table entry
/// without emitting intermediate mismatch warnings while sing-box is still
/// committing auto-route prefixes.
pub(crate) fn tun_and_route_ready() -> Result<bool> {
    let adapters = adapters_snapshot()?;
    let Ok(ip) = TUN_V4.parse::<IpAddr>() else {
        return Ok(false);
    };
    let Some(adapter) = adapters.iter().find(|a| is_tun_adapter(a, ip) && a.up) else {
        return Ok(false);
    };
    Ok(best_interface(Ipv4Addr::new(1, 1, 1, 1).into()).is_ok_and(|v4| v4 == adapter.index))
}

fn tun_ready_snapshot(adapters: &[Adapter]) -> bool {
    let Ok(ip) = TUN_V4.parse::<IpAddr>() else {
        return false;
    };
    adapters
        .iter()
        .any(|a| is_tun_adapter(a, ip) && a.up)
}

pub(crate) fn tun_exists() -> Result<bool> {
    let adapters = adapters_snapshot()?;
    let Ok(ip) = TUN_V4.parse::<IpAddr>() else {
        return Ok(false);
    };
    Ok(adapters.iter().any(|a| {
        a.name == TUN_NAME || a.name.starts_with(TUN_NAME) || is_tun_adapter(a, ip)
    }))
}

pub(crate) fn verify() -> Result<(bool, bool)> {
    let adapters = adapters_snapshot()?;
    verify_snapshot(&adapters, best_interface)
}
// Auto-route minus exclusions is a set of smaller prefixes, not necessarily /0
// or /1. Ask Windows which interface actually carries each probe destination.
fn verify_snapshot(
    adapters: &[Adapter],
    mut route: impl FnMut(IpAddr) -> Result<u32>,
) -> Result<(bool, bool)> {
    let Ok(ip) = TUN_V4.parse::<IpAddr>() else {
        return Err(ConnectionError::Probe);
    };
    let adapter = adapters
        .iter()
        .find(|a| is_tun_adapter(a, ip) && a.up)
        .ok_or(ConnectionError::TunUnavailable)?;
    let v4 = route(Ipv4Addr::new(1, 1, 1, 1).into())?;
    if v4 != adapter.index {
        crate::diagnostics::event(
            "warn",
            "probe",
            "route_interface_mismatch",
            serde_json::json!({"family":4,"expected":adapter.index,"actual":v4}),
        );
        return Err(ConnectionError::TunUnavailable);
    }
    Ok((true, true))
}
fn best_interface(ip: IpAddr) -> Result<u32> {
    let mut address: SOCKADDR_INET = unsafe { std::mem::zeroed() };
    match ip {
        IpAddr::V4(ip) => {
            let mut v4: SOCKADDR_IN = unsafe { std::mem::zeroed() };
            v4.sin_family = AF_INET;
            v4.sin_addr.S_un.S_addr = u32::from_ne_bytes(ip.octets());
            address.Ipv4 = v4;
        }
        IpAddr::V6(ip) => {
            let mut v6: SOCKADDR_IN6 = unsafe { std::mem::zeroed() };
            v6.sin6_family = AF_INET6;
            v6.sin6_addr.u.Byte = ip.octets();
            address.Ipv6 = v6;
        }
    }
    let mut index = 0;
    let error = unsafe { GetBestInterfaceEx(ptr::addr_of!(address).cast(), &mut index) };
    if error != 0 {
        crate::diagnostics::event(
            "warn",
            "probe",
            "route_lookup_failed",
            serde_json::json!({"windows_error":error,"ipv6":ip.is_ipv6()}),
        );
        return Err(ConnectionError::TunUnavailable);
    }
    Ok(index)
}
#[cfg(test)]
mod tests {
    use super::*;
    fn adapter() -> Adapter {
        Adapter {
            name: TUN_NAME.into(),
            index: 42,
            ipv6_index: 43,
            up: true,
            addresses: vec![TUN_V4.parse().unwrap()],
        }
    }
    #[test]
    fn effective_routes_work_without_a_default_prefix() {
        let adapters = [adapter()];
        assert_eq!(
            verify_snapshot(&adapters, |_| Ok(42)).unwrap(),
            (true, true)
        );
        assert!(verify_snapshot(&adapters, |_| Ok(7)).is_err());
    }
    #[test]
    fn readiness_requires_live_named_adapter_and_expected_address() {
        assert!(tun_ready_snapshot(&[adapter()]));
        let mut down = adapter();
        down.up = false;
        assert!(!tun_ready_snapshot(&[down]));
        let mut wrong = adapter();
        wrong.addresses.clear();
        assert!(!tun_ready_snapshot(&[wrong]));
        let mut other = adapter();
        other.name = "Foreign VPN".into();
        assert!(!tun_ready_snapshot(&[other]));
    }

    #[test]
    fn matching_route_does_not_hide_wrong_or_inactive_adapter() {
        let mut a = adapter();
        a.up = false;
        assert!(verify_snapshot(&[a], |_| Ok(42)).is_err());
        let mut a = adapter();
        a.addresses.clear();
        assert!(verify_snapshot(&[a], |_| Ok(42)).is_err());
    }
}
