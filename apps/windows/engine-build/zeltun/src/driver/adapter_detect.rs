use std::net::Ipv4Addr;
use windows_sys::Win32::{
    NetworkManagement::IpHelper::*,
    Networking::WinSock::{AF_INET, SOCKADDR_INET},
};

use super::adapter::{get_adapter_details, is_virtual_adapter, PhysicalAdapterInfo};

pub fn find_interface_by_ip(target_ip: [u8; 4]) -> Option<u32> {
    let mut table_ptr: *mut MIB_UNICASTIPADDRESS_TABLE = std::ptr::null_mut();
    let res = unsafe { GetUnicastIpAddressTable(AF_INET, &mut table_ptr) };
    if res == 0 && !table_ptr.is_null() {
        let count = unsafe { (*table_ptr).NumEntries };
        let entries =
            unsafe { std::slice::from_raw_parts((*table_ptr).Table.as_ptr(), count as usize) };
        let mut found = None;
        for entry in entries {
            let addr_u32 = unsafe { entry.Address.Ipv4.sin_addr.S_un.S_addr };
            if addr_u32.to_ne_bytes() == target_ip {
                found = Some(entry.InterfaceIndex);
                break;
            }
        }
        unsafe { FreeMibTable(table_ptr as *const _) };
        return found;
    }
    None
}

pub fn find_ip_by_interface(if_index: u32) -> Option<[u8; 4]> {
    let mut table_ptr: *mut MIB_UNICASTIPADDRESS_TABLE = std::ptr::null_mut();
    let res = unsafe { GetUnicastIpAddressTable(AF_INET, &mut table_ptr) };
    if res == 0 && !table_ptr.is_null() {
        let count = unsafe { (*table_ptr).NumEntries };
        let entries =
            unsafe { std::slice::from_raw_parts((*table_ptr).Table.as_ptr(), count as usize) };
        let mut found = None;
        for entry in entries {
            if entry.InterfaceIndex == if_index {
                let addr_u32 = unsafe { entry.Address.Ipv4.sin_addr.S_un.S_addr };
                let ip = addr_u32.to_ne_bytes();
                if ip[0] != 127 && ip[0] != 0 && !(ip[0] == 169 && ip[1] == 254) {
                    found = Some(ip);
                    break;
                }
            }
        }
        unsafe { FreeMibTable(table_ptr as *const _) };
        return found;
    }
    None
}

// Standalone fallback only. iDRUG supplies the verified physical route,
// including the interface index and address, via the broker before Start.
// Never infer network topology from localized aliases or route.exe text.
pub fn detect_physical_adapter() -> PhysicalAdapterInfo {
    let mut raw = std::ptr::null_mut();
    if unsafe { GetIpForwardTable2(AF_INET, &mut raw) } != 0 || raw.is_null() {
        return PhysicalAdapterInfo::default();
    }
    struct Table(*mut MIB_IPFORWARD_TABLE2);
    impl Drop for Table {
        fn drop(&mut self) {
            unsafe { FreeMibTable(self.0.cast()) }
        }
    }
    let table = Table(raw);
    let count = unsafe { (*table.0).NumEntries } as usize;
    if count > 1_000_000 {
        return PhysicalAdapterInfo::default();
    }
    let entries = unsafe {
        std::slice::from_raw_parts(
            std::ptr::addr_of!((*table.0).Table).cast::<MIB_IPFORWARD_ROW2>(),
            count,
        )
    };
    entries
        .iter()
        .filter(|row| row.DestinationPrefix.PrefixLength == 0)
        .filter_map(|row| physical_default(row.InterfaceIndex))
        .min_by_key(|path| (path.metric, path.if_index))
        .unwrap_or_default()
}

fn physical_default(index: u32) -> Option<PhysicalAdapterInfo> {
    if is_virtual_adapter(index) {
        return None;
    }
    let (alias, description) = get_adapter_details(index)?;
    // A best-route lookup is local. Use the actual source picked by Windows
    // on multi-address interfaces, with both route and interface metrics.
    unsafe {
        let mut iface: MIB_IPINTERFACE_ROW = std::mem::zeroed();
        iface.Family = AF_INET;
        iface.InterfaceIndex = index;
        if GetIpInterfaceEntry(&mut iface) != 0 || iface.Connected == 0 {
            return None;
        }
        let mut destination: SOCKADDR_INET = std::mem::zeroed();
        destination.Ipv4.sin_family = AF_INET;
        destination.Ipv4.sin_addr.S_un.S_addr = u32::from_ne_bytes([1, 1, 1, 1]);
        let mut route = std::mem::zeroed();
        let mut source = std::mem::zeroed();
        if GetBestRoute2(
            std::ptr::null(),
            index,
            std::ptr::null(),
            &destination,
            0,
            &mut route,
            &mut source,
        ) != 0
            || route.InterfaceIndex != index
            || source.si_family != AF_INET
            || route.NextHop.si_family != AF_INET
        {
            return None;
        }
        let ip = Ipv4Addr::from(source.Ipv4.sin_addr.S_un.S_addr.to_ne_bytes());
        if ip.is_unspecified() || ip.is_loopback() || ip.is_link_local() {
            return None;
        }
        Some(PhysicalAdapterInfo {
            adapter_name: if alias.is_empty() { description } else { alias },
            gateway: Ipv4Addr::from(route.NextHop.Ipv4.sin_addr.S_un.S_addr.to_ne_bytes())
                .to_string(),
            lan_ip: ip.octets(),
            if_index: index,
            metric: route.Metric.saturating_add(iface.Metric),
        })
    }
}
