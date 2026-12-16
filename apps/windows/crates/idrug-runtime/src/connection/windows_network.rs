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
    pub ipv4_metric: u32,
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
pub(crate) fn snapshot() -> Result<(Vec<Adapter>, Vec<Route>)> {
    Ok((adapters()?, routes()?))
}
pub(super) fn adapters() -> Result<Vec<Adapter>> {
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
                    if u.DadState == IpDadStatePreferred || u.DadState == IpDadStateDeprecated {
                        addresses.push(ip);
                    }
                }
                address = u.Next;
            }
            adapters.push(Adapter {
                name: unsafe { wide_name(a.FriendlyName) },
                index: unsafe { a.Anonymous1.Anonymous.IfIndex },
                ipv6_index: a.Ipv6IfIndex,
                ipv4_metric: a.Ipv4Metric,
                up: a.OperStatus == IfOperStatusUp,
                addresses,
            });
            current = a.Next;
        }
        return Ok(adapters);
    }
    Err(ConnectionError::Probe)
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
#[derive(Clone, Debug, Eq, PartialEq)]
pub(super) struct Uplink {
    pub name: String,
    index: u32,
    source: Ipv4Addr,
    gateway: Ipv4Addr,
}

// Select the current physical path beneath our own capture routes. Neither
// this query nor the route checks send a probe to the lookup destination.
pub(super) fn uplink_path() -> Result<Uplink> {
    let target = ROUTE_PROBES[0];
    let best = best_interface(target.into())?;
    let adapters = adapters()?;
    let routes = if adapters
        .iter()
        .any(|a| a.index == best && a.name == TUN_NAME)
    {
        routes()?
    } else {
        Vec::new()
    };
    let adapter = select_uplink(best, &adapters, &routes).ok_or(ConnectionError::TunUnavailable)?;
    let (row, source) = ipv4_route(adapter.index, None, target)?;
    let gateway = unsafe { Ipv4Addr::from(row.NextHop.Ipv4.sin_addr.S_un.S_addr.to_ne_bytes()) };
    if source.is_unspecified()
        || source.is_loopback()
        || source.is_link_local()
        || adapter.name.is_empty()
    {
        return Err(ConnectionError::TunUnavailable);
    }
    Ok(Uplink {
        name: adapter.name.clone(),
        index: adapter.index,
        source,
        gateway,
    })
}

pub(crate) fn uplink() -> Result<String> {
    Ok(uplink_path()?.name)
}

fn select_uplink<'a>(best: u32, adapters: &'a [Adapter], routes: &[Route]) -> Option<&'a Adapter> {
    let current = adapters.iter().find(|a| a.index == best && a.up)?;
    if current.name != TUN_NAME {
        return Some(current);
    }
    // An active iDrug /1 takes precedence over the physical /0. Bind new
    // profile workers to the underlying default with the lowest effective cost.
    routes
        .iter()
        .filter(|r| r.prefix == 0 && r.address == IpAddr::V4(Ipv4Addr::UNSPECIFIED))
        .filter_map(|r| {
            adapters
                .iter()
                .find(|a| a.index == r.index && a.up && a.name != TUN_NAME)
                .map(|a| ((u64::from(r.metric) + u64::from(a.ipv4_metric), a.index), a))
        })
        .min_by_key(|(cost, _)| *cost)
        .map(|(_, a)| a)
}

/// Resolve endpoint exclusions through the Windows IPv4 resolver only.
pub(crate) fn endpoint_v4(host: String) -> Vec<IpAddr> {
    let Ok(host) = std::ffi::CString::new(host) else {
        return Vec::new();
    };
    let hints = ADDRINFOA {
        ai_family: AF_INET as i32,
        ai_socktype: SOCK_STREAM,
        ..Default::default()
    };
    let mut head = ptr::null_mut();
    let mut ips = Vec::new();
    unsafe {
        let mut data = WSADATA::default();
        if WSAStartup(0x0202, &mut data) != 0 {
            return ips;
        }
        if getaddrinfo(host.as_ptr().cast(), ptr::null(), &hints, &mut head) == 0 {
            let mut cursor = head;
            while let Some(entry) = cursor.as_ref() {
                if let Some(ip @ IpAddr::V4(_)) = socket_ip(entry.ai_addr, entry.ai_addrlen as i32)
                {
                    ips.push(ip);
                }
                cursor = entry.ai_next;
            }
            freeaddrinfo(head);
        }
        WSACleanup();
    }
    ips
}
fn profile_listeners(ports: [u16; 2]) -> Result<[Option<u32>; 2]> {
    use windows_sys::Win32::Foundation::ERROR_INSUFFICIENT_BUFFER;
    let mut bytes = 16384u32;
    for _ in 0..4 {
        if !(4..=16 * 1024 * 1024).contains(&bytes) {
            return Err(ConnectionError::Cleanup);
        }
        let mut storage = vec![0usize; (bytes as usize).div_ceil(size_of::<usize>())];
        let table = storage.as_mut_ptr().cast::<MIB_TCPTABLE2>();
        match unsafe { GetTcpTable2(table, &mut bytes, 0) } {
            ERROR_INSUFFICIENT_BUFFER => continue,
            0 => {}
            _ => return Err(ConnectionError::Cleanup),
        }
        let count = unsafe { (*table).dwNumEntries } as usize;
        let offset = std::mem::offset_of!(MIB_TCPTABLE2, table);
        if count > (std::mem::size_of_val(storage.as_slice()) - offset) / size_of::<MIB_TCPROW2>() {
            return Err(ConnectionError::Cleanup);
        }
        let rows = unsafe {
            std::slice::from_raw_parts(ptr::addr_of!((*table).table).cast::<MIB_TCPROW2>(), count)
        };
        return Ok(listener_owners(ports, rows));
    }
    Err(ConnectionError::Cleanup)
}

fn listener_owners(ports: [u16; 2], rows: &[MIB_TCPROW2]) -> [Option<u32>; 2] {
    let mut owners = [None; 2];
    for r in rows
        .iter()
        .filter(|r| r.dwState == MIB_TCP_STATE_LISTEN as u32)
    {
        let local = Ipv4Addr::from(r.dwLocalAddr.to_ne_bytes());
        if local != Ipv4Addr::LOCALHOST && !local.is_unspecified() {
            continue;
        }
        let Some(slot) = ports
            .iter()
            .position(|&p| p == u16::from_be(r.dwLocalPort as u16))
        else {
            continue;
        };
        let pid = r.dwOwningPid;
        // A wildcard, duplicate or ambiguous listener is never acceptable.
        owners[slot] = Some(if local.is_unspecified() || owners[slot].is_some() {
            0
        } else {
            pid
        });
    }
    owners
}

pub(super) fn profile_owner(ports: [u16; 2]) -> Result<Option<u32>> {
    match profile_listeners(ports).map_err(|_| ConnectionError::Probe)? {
        [Some(a), Some(b)] if a == b && a != 0 => Ok(Some(a)),
        [Some(_), Some(_)] | [Some(0), _] | [_, Some(0)] => Err(ConnectionError::Busy),
        _ => Ok(None),
    }
}
pub(super) async fn wait_for_profile_ports(ports: [u16; 2], previous: Option<u32>) -> Result<()> {
    let deadline = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
    while profile_listeners(ports)?
        .iter()
        .flatten()
        .any(|pid| previous.is_none_or(|old| old == *pid))
    {
        if tokio::time::Instant::now() >= deadline {
            return Err(ConnectionError::Cleanup);
        }
        tokio::time::sleep(std::time::Duration::from_millis(20)).await;
    }
    Ok(())
}
/// Terminating the child does not acknowledge removal of its Windows routes.
pub(super) async fn wait_for_route_release() -> Result<()> {
    let deadline = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
    loop {
        let (adapters, routes) = snapshot()?;
        if !owns_capture_routes(&adapters, &routes) {
            return Ok(());
        }
        if tokio::time::Instant::now() >= deadline {
            return Err(ConnectionError::Cleanup);
        }
        tokio::time::sleep(std::time::Duration::from_millis(25)).await;
    }
}
fn owns_capture_routes(adapters: &[Adapter], routes: &[Route]) -> bool {
    adapters.iter().filter(|a| a.name == TUN_NAME).any(|a| {
        routes.iter().any(|r| {
            r.prefix <= 1
                && r.index != 0
                && r.index
                    == if r.address.is_ipv4() {
                        a.index
                    } else {
                        a.ipv6_index
                    }
        })
    })
}
/// Query IP Helper with an explicit interface, including the source address
/// Windows would put on the packet. This lookup never sends a probe.
fn ipv4_route(
    index: u32,
    source: Option<Ipv4Addr>,
    target: Ipv4Addr,
) -> Result<(MIB_IPFORWARD_ROW2, Ipv4Addr)> {
    let addr = |ip: Ipv4Addr| {
        let mut sock: SOCKADDR_INET = unsafe { std::mem::zeroed() };
        sock.Ipv4.sin_family = AF_INET;
        sock.Ipv4.sin_addr.S_un.S_addr = u32::from_ne_bytes(ip.octets());
        sock
    };
    let src = source.map(addr);
    unsafe {
        let mut row = std::mem::zeroed();
        let mut chosen: SOCKADDR_INET = std::mem::zeroed();
        let err = GetBestRoute2(
            ptr::null(),
            index,
            src.as_ref().map_or(ptr::null(), std::ptr::from_ref),
            &addr(target),
            0,
            &mut row,
            &mut chosen,
        );
        if err != 0 || chosen.si_family != AF_INET || row.InterfaceIndex != index {
            return Err(ConnectionError::TunUnavailable);
        }
        Ok((
            row,
            Ipv4Addr::from(chosen.Ipv4.sin_addr.S_un.S_addr.to_ne_bytes()),
        ))
    }
}
fn link_row(index: u32) -> Option<MIB_IF_ROW2> {
    let mut row: MIB_IF_ROW2 = unsafe { std::mem::zeroed() };
    row.InterfaceIndex = index;
    (unsafe { GetIfEntry2(&mut row) } == 0 && row.OperStatus == IfOperStatusUp).then_some(row)
}

fn physical_interface(index: u32) -> bool {
    let Some(top) = link_row(index) else {
        return false;
    };
    if top.InterfaceAndOperStatusFlags._bitfield & 1 != 0 {
        return true;
    }
    // A bridged Ethernet interface may sit above a real NIC (e.g. Hyper-V).
    // Follow Windows' interface-stack relationships. Do not guess by alias.
    if top.Type != IF_TYPE_ETHERNET_CSMACD || top.TunnelType != 0 {
        return false;
    }
    unsafe {
        let mut table = ptr::null_mut();
        if GetIfStackTable(&mut table) != 0 || table.is_null() {
            return false;
        }
        let n = (*table).NumEntries as usize;
        let result = if n <= 65_536 {
            let rows = std::slice::from_raw_parts(
                ptr::addr_of!((*table).Table).cast::<MIB_IFSTACK_ROW>(),
                n,
            );
            let mut todo = vec![index];
            let mut seen = std::collections::HashSet::new();
            let mut found = false;
            while let Some(parent) = todo.pop() {
                if !seen.insert(parent) {
                    continue;
                }
                for lower in rows
                    .iter()
                    .filter(|r| r.HigherLayerInterfaceIndex == parent)
                    .map(|r| r.LowerLayerInterfaceIndex)
                    .filter(|i| *i != 0)
                {
                    if let Some(link) = link_row(lower) {
                        if link.InterfaceAndOperStatusFlags._bitfield & 1 != 0 {
                            found = true;
                            break;
                        }
                        if link.Type == IF_TYPE_ETHERNET_CSMACD && link.TunnelType == 0 {
                            todo.push(lower);
                        }
                    }
                }
                if found {
                    break;
                }
            }
            found
        } else {
            false
        };
        FreeMibTable(table.cast());
        result
    }
}

pub(super) fn split_uplink() -> Result<(u32, Ipv4Addr, Ipv4Addr)> {
    let target = Ipv4Addr::new(1, 1, 1, 1);
    let index = best_interface(target.into())?;
    if !physical_interface(index) {
        return Err(ConnectionError::TunUnavailable);
    }
    let (row, source) = ipv4_route(index, None, target)?;
    let gateway = unsafe { Ipv4Addr::from(row.NextHop.Ipv4.sin_addr.S_un.S_addr.to_ne_bytes()) };
    Ok((index, source, gateway))
}

// Route lookups do not send packets. Exercise both halves even when the
// policy consists of narrower prefixes or an app-scoped default.
const ROUTE_PROBES: [Ipv4Addr; 2] = [Ipv4Addr::new(1, 1, 1, 1), Ipv4Addr::new(208, 67, 222, 222)];

pub(super) fn verify_mode(only: bool) -> Result<(bool, bool)> {
    if !only {
        return verify();
    }
    let local: Ipv4Addr = TUN_V4.parse().map_err(|_| ConnectionError::Config)?;
    let live = adapters()?;
    let tunnel = live
        .iter()
        .find(|a| a.name == TUN_NAME && a.up && a.addresses.contains(&IpAddr::V4(local)))
        .ok_or(ConnectionError::TunUnavailable)?;
    for target in ROUTE_PROBES {
        let unbound = best_interface(target.into())?;
        if unbound == tunnel.index
            || !physical_interface(unbound)
            || ipv4_route(tunnel.index, Some(local), target)?.1 != local
        {
            return Err(ConnectionError::TunUnavailable);
        }
    }
    Ok((true, true))
}
pub(crate) fn verify() -> Result<(bool, bool)> {
    verify_snapshot(&adapters()?, best_interface)
}
// Auto-route minus exclusions is a set of smaller prefixes, not necessarily /0
// or /1. Ask Windows which interface actually carries each probe destination.
fn verify_snapshot(
    adapters: &[Adapter],
    mut route: impl FnMut(IpAddr) -> Result<u32>,
) -> Result<(bool, bool)> {
    let adapter = adapters
        .iter()
        .find(|a| a.name == TUN_NAME && a.up)
        .ok_or(ConnectionError::TunUnavailable)?;
    if !adapter
        .addresses
        .contains(&TUN_V4.parse().map_err(|_| ConnectionError::Probe)?)
    {
        return Err(ConnectionError::TunUnavailable);
    }
    for target in ROUTE_PROBES {
        let v4 = route(target.into())?;
        if v4 != adapter.index {
            crate::diagnostics::event(
                "warn",
                "probe",
                "route_interface_mismatch",
                serde_json::json!({"family":4,"upper_half":target.octets()[0]>=128,
                    "expected":adapter.index,"actual":v4}),
            );
            return Err(ConnectionError::TunUnavailable);
        }
    }
    Ok((true, true))
}
pub(super) fn best_interface(ip: IpAddr) -> Result<u32> {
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
            ipv4_metric: 0,
            up: true,
            addresses: vec![TUN_V4.parse().unwrap()],
        }
    }
    #[test]
    fn loopback_listeners_must_have_one_unambiguous_owner() {
        let listener = |port: u16, pid: u32| MIB_TCPROW2 {
            dwLocalAddr: u32::from_ne_bytes(Ipv4Addr::LOCALHOST.octets()),
            dwLocalPort: u32::from(port.to_be()),
            dwState: MIB_TCP_STATE_LISTEN as u32,
            dwOwningPid: pid,
            ..Default::default()
        };
        let ports = [20000, 21000];
        let first = listener(ports[0], 74);
        let mut second = listener(ports[1], 74);
        assert_eq!(listener_owners(ports, &[first]), [Some(74), None]);
        assert_eq!(
            listener_owners(ports, &[first, second]),
            [Some(74), Some(74)]
        );
        assert_eq!(
            listener_owners(ports, &[first, second, listener(ports[1], 80)]),
            [Some(74), Some(0)]
        );
        second.dwLocalAddr = 0;
        assert_eq!(
            listener_owners(ports, &[first, second]),
            [Some(74), Some(0)]
        );
    }
    #[test]
    fn probes_use_the_underlying_default_while_our_tunnel_owns_the_best_route() {
        let wifi = Adapter {
            index: 4,
            name: "wifi".into(),
            ipv4_metric: 20,
            ..adapter()
        };
        let wired = Adapter {
            index: 5,
            name: "wired".into(),
            ipv4_metric: 5,
            ..adapter()
        };
        let adapters = [adapter(), wifi, wired];
        let default = |index, metric| Route {
            index,
            metric,
            address: Ipv4Addr::UNSPECIFIED.into(),
            prefix: 0,
        };
        let routes = [default(4, 1), default(5, 5), default(42, 0)];
        assert_eq!(select_uplink(42, &adapters, &routes).unwrap().index, 5);
        assert_eq!(select_uplink(4, &adapters, &routes).unwrap().index, 4);
        assert!(select_uplink(42, &adapters, &[]).is_none());
    }
    #[test]
    fn stop_waits_for_owned_capture_routes_only() {
        let mut tun = adapter();
        tun.up = false;
        let mut route = Route {
            index: 43,
            address: "8000::".parse().unwrap(),
            prefix: 1,
            metric: 0,
        };
        assert!(owns_capture_routes(
            std::slice::from_ref(&tun),
            std::slice::from_ref(&route)
        ));
        route.index = 8;
        assert!(!owns_capture_routes(
            std::slice::from_ref(&tun),
            std::slice::from_ref(&route)
        ));
        route.index = 42;
        route.address = "128.0.0.0".parse().unwrap();
        assert!(owns_capture_routes(
            std::slice::from_ref(&tun),
            std::slice::from_ref(&route)
        ));
        route.prefix = 32;
        assert!(!owns_capture_routes(&[tun], &[route]));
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
    fn either_missing_ipv4_half_prevents_readiness() {
        for missing in ROUTE_PROBES {
            assert!(verify_snapshot(&[adapter()], |ip| {
                Ok(if ip == missing { 7 } else { 42 })
            })
            .is_err());
            assert!(verify_snapshot(&[adapter()], |ip| {
                if ip == missing {
                    Err(ConnectionError::TunUnavailable)
                } else {
                    Ok(42)
                }
            })
            .is_err());
        }
        let mut probes = Vec::new();
        verify_snapshot(&[adapter()], |ip| {
            probes.push(ip);
            Ok(42)
        })
        .unwrap();
        assert_eq!(probes, ROUTE_PROBES.map(IpAddr::V4));
    }
    #[test]
    fn ipv4_readiness_never_queries_ipv6_routes() {
        let mut physical = adapter();
        physical.name = "Ethernet".into();
        physical.index = 7;
        physical.ipv6_index = 8;
        physical.addresses = vec!["2001:db8::2".parse().unwrap()];
        let both = [adapter(), physical];
        assert!(verify_snapshot(&both, |ip| {
            assert!(ip.is_ipv4());
            Ok(42)
        })
        .is_ok());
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
