use super::adapter::assign_ip_to_adapter;
use super::routes::interface_luid;
use crate::ffi::ROUTER;
use crate::proc::RESOLVER;
use std::time::{Duration, Instant};
use windows_sys::Win32::{
    Foundation::{ERROR_INVALID_DATA, ERROR_NOT_FOUND, ERROR_TIMEOUT},
    NetworkManagement::IpHelper::*,
    Networking::WinSock::{IpDadStatePreferred, IpDadStateTentative, AF_INET},
};

fn prepare_ipv4(row: &mut MIB_IPINTERFACE_ROW, mtu: u32) {
    // SetIpInterfaceEntry requires this field to be zero for AF_INET.
    row.SitePrefixLength = 0;
    row.UseAutomaticMetric = 0;
    row.Metric = 1;
    row.DadTransmits = 0;
    row.NlMtu = mtu;
}

/// The broker owns this temporary Wintun adapter exclusively. Leave physical
/// interfaces, DNS and persistent interface settings untouched.
pub(super) fn setup_adapter_interface(index: u32, ip: [u8; 4], mtu: u32) -> Result<u64, u32> {
    let luid = interface_luid(index)?;
    let deadline = Instant::now() + Duration::from_secs(3);
    let mut row: MIB_IPINTERFACE_ROW = unsafe { std::mem::zeroed() };
    row.Family = AF_INET;
    row.InterfaceLuid.Value = luid;
    loop {
        match unsafe { GetIpInterfaceEntry(&mut row) } {
            0 => break,
            ERROR_NOT_FOUND if Instant::now() < deadline => {
                std::thread::sleep(Duration::from_millis(15))
            }
            code => return Err(code),
        }
    }
    prepare_ipv4(&mut row, mtu);
    let code = unsafe { SetIpInterfaceEntry(&mut row) };
    if code != 0 {
        return Err(code);
    }
    let code = unsafe { GetIpInterfaceEntry(&mut row) };
    if code != 0 {
        return Err(code);
    }
    if row.Metric != 1
        || row.UseAutomaticMetric != 0
        || row.NlMtu != mtu
        || row.InterfaceIndex != index
        || unsafe { row.InterfaceLuid.Value } != luid
    {
        return Err(ERROR_INVALID_DATA);
    }

    assign_ip_to_adapter(index, ip, 16)?;
    let mut addr: MIB_UNICASTIPADDRESS_ROW = unsafe { std::mem::zeroed() };
    unsafe { InitializeUnicastIpAddressEntry(&mut addr) };
    addr.InterfaceLuid.Value = luid;
    addr.Address.Ipv4.sin_family = AF_INET;
    addr.Address.Ipv4.sin_addr.S_un.S_addr = u32::from_ne_bytes(ip);
    loop {
        match unsafe { GetUnicastIpAddressEntry(&mut addr) } {
            0 if addr.DadState == IpDadStatePreferred && addr.OnLinkPrefixLength == 16 => {
                return Ok(luid)
            }
            0 if addr.DadState != IpDadStateTentative => return Err(ERROR_INVALID_DATA),
            0 | ERROR_NOT_FOUND => (),
            code => return Err(code),
        }
        if Instant::now() >= deadline {
            return Err(ERROR_TIMEOUT);
        }
        std::thread::sleep(Duration::from_millis(15));
    }
}

// The iDrug broker binds Xray sockets to the physical NIC. Never turn
// automatically discovered peer addresses into host-wide /32 exclusions.
pub(super) fn sync_proxy_pid(socks_port: u16) {
    if let Some((pid, _, _)) = RESOLVER.resolve_process_by_port(socks_port) {
        if let Some(router) = ROUTER.get() {
            router.set_proxy_pid(pid);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn metric_and_mtu_keep_the_original_luid_and_other_settings() {
        let mut row: MIB_IPINTERFACE_ROW = unsafe { std::mem::zeroed() };
        row.Family = AF_INET;
        row.InterfaceLuid.Value = 12;
        row.SitePrefixLength = 32;
        row.UseAutomaticMetric = 1;
        row.BaseReachableTime = 5000;
        prepare_ipv4(&mut row, 1400);
        assert_eq!(
            (
                row.UseAutomaticMetric,
                row.Metric,
                row.NlMtu,
                row.SitePrefixLength
            ),
            (0, 1, 1400, 0)
        );
        assert_eq!(unsafe { row.InterfaceLuid.Value }, 12);
        assert_eq!(row.BaseReachableTime, 5000);
    }
}
