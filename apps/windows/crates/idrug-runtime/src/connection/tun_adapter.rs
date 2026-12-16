//! The broker owns the adapter until the TUN worker is reaped. Creating it does
//! not start a packet session or install capture routes.
use super::{ConnectionError, CoreBundle, Result};
use std::{ffi::c_void, ptr, time::Duration};
use windows_sys::{
    core::GUID,
    Win32::{
        Foundation::{GetLastError, ERROR_NOT_FOUND},
        NetworkManagement::IpHelper::{GetIpInterfaceEntry, MIB_IPINTERFACE_ROW},
        Networking::WinSock::AF_INET,
    },
};
use zeltun::driver::sys::{WintunLib, VERIFIED_WINTUN};

pub(super) struct AdapterLease {
    lib: &'static WintunLib,
    handle: usize,
}

impl Drop for AdapterLease {
    fn drop(&mut self) {
        unsafe { (self.lib.close_adapter)(self.handle as *mut c_void) }
    }
}

impl AdapterLease {
    // Reset only the IPv4 settings installed by our own Xray config on our
    // exclusively owned Wintun LUID. A failed readback discards the adapter.
    pub fn clear_ipv4(
        &self,
        address: std::net::Ipv4Addr,
        prefixes: &[(std::net::Ipv4Addr, u8)],
    ) -> bool {
        use windows_sys::Win32::NetworkManagement::IpHelper::*;
        use windows_sys::Win32::Networking::WinSock::{SOCKADDR_IN, SOCKADDR_INET};
        let socket = |ip: std::net::Ipv4Addr| {
            let mut v4 = SOCKADDR_IN {
                sin_family: AF_INET,
                ..Default::default()
            };
            v4.sin_addr.S_un.S_addr = u32::from_ne_bytes(ip.octets());
            SOCKADDR_INET { Ipv4: v4 }
        };
        let mut luid = windows_sys::Win32::NetworkManagement::Ndis::NET_LUID_LH::default();
        unsafe {
            (self.lib.get_adapter_luid)(self.handle as *mut c_void, ptr::addr_of_mut!(luid).cast());
        }
        for &(ip, len) in prefixes {
            let mut route = MIB_IPFORWARD_ROW2::default();
            unsafe {
                InitializeIpForwardEntry(&mut route);
            }
            route.InterfaceLuid = luid;
            route.DestinationPrefix.Prefix = socket(ip);
            route.DestinationPrefix.PrefixLength = len;
            route.NextHop = socket(std::net::Ipv4Addr::UNSPECIFIED);
            let result = unsafe { DeleteIpForwardEntry2(&route) };
            if !matches!(result, 0 | ERROR_NOT_FOUND)
                || unsafe { GetIpForwardEntry2(&mut route) } != ERROR_NOT_FOUND
            {
                return false;
            }
        }
        let mut addr = MIB_UNICASTIPADDRESS_ROW::default();
        unsafe {
            InitializeUnicastIpAddressEntry(&mut addr);
        }
        addr.InterfaceLuid = luid;
        addr.Address = socket(address);
        let deleted = unsafe { DeleteUnicastIpAddressEntry(&addr) };
        if !matches!(deleted, 0 | ERROR_NOT_FOUND)
            || unsafe { GetUnicastIpAddressEntry(&mut addr) } != ERROR_NOT_FOUND
        {
            return false;
        }
        let mut guid = GUID::default();
        unsafe { ConvertInterfaceLuidToGuid(&luid, &mut guid) == 0 && clear_adapter_dns(guid) }
    }

    pub async fn prepare(bundle: &CoreBundle) -> Result<Self> {
        bundle.verify_tun_files()?;
        // Xray v26.11.9 treats the MD5 bytes of the adapter name as a Windows GUID.
        let id = GUID::from_u128(0xa733e33a_daca_7b78_19e3_77a46dc90cbc);
        Self::open(bundle, super::plan::TUN_NAME, Some(id)).await
    }

    async fn open(bundle: &CoreBundle, name: &str, id: Option<GUID>) -> Result<Self> {
        let dll = bundle.path("wintun.dll");
        if VERIFIED_WINTUN.get_or_init(|| dll.clone()) != &dll {
            return Err(ConnectionError::Integrity);
        }
        let lib = WintunLib::get().map_err(|_| ConnectionError::TunUnavailable)?;
        if super::windows_network::adapters()?
            .iter()
            .any(|a| a.name == name && a.up)
        {
            return Err(ConnectionError::Busy);
        }
        let name: Vec<_> = name.encode_utf16().chain(Some(0)).collect();
        let kind: Vec<_> = "Xray".encode_utf16().chain(Some(0)).collect();
        // Opening a PnP instance that is being removed can block inside Wintun
        // for 15 seconds. Only the broker creates this adapter, under GlobalLock.
        // Windows can retain a GUID-to-alias mapping after the device is gone.
        let handle = unsafe {
            (lib.create_adapter)(
                name.as_ptr(),
                kind.as_ptr(),
                id.as_ref().map_or(ptr::null(), |g| ptr::from_ref(g).cast()),
            )
        };
        if handle.is_null() {
            return Err(ConnectionError::WindowsStartup(
                "WintunCreateAdapter",
                unsafe { GetLastError() } as i32,
            ));
        }
        let lease = Self {
            lib,
            handle: handle as usize,
        };
        let mut row = MIB_IPINTERFACE_ROW {
            Family: AF_INET,
            ..Default::default()
        };
        unsafe { (lib.get_adapter_luid)(handle, ptr::addr_of_mut!(row.InterfaceLuid).cast()) };
        let until = tokio::time::Instant::now() + Duration::from_secs(3);
        loop {
            let code = unsafe { GetIpInterfaceEntry(&mut row) };
            if code == 0 {
                return Ok(lease);
            }
            if code != ERROR_NOT_FOUND || tokio::time::Instant::now() >= until {
                return Err(ConnectionError::WindowsStartup(
                    "GetIpInterfaceEntry",
                    code as i32,
                ));
            }
            tokio::time::sleep(Duration::from_millis(12)).await;
        }
    }
}

// These exports were added in Windows 10 build 19041. Older Windows builds
// retain the original close-and-recreate fallback.
unsafe fn clear_adapter_dns(guid: GUID) -> bool {
    use windows_sys::Win32::{
        NetworkManagement::IpHelper::{
            DNS_INTERFACE_SETTINGS, DNS_INTERFACE_SETTINGS_VERSION1, DNS_SETTING_NAMESERVER,
        },
        System::LibraryLoader::{GetModuleHandleW, GetProcAddress},
    };
    let name: Vec<_> = "iphlpapi.dll".encode_utf16().chain(Some(0)).collect();
    let dll = GetModuleHandleW(name.as_ptr());
    if dll.is_null() {
        return false;
    }
    let (Some(set), Some(get), Some(free)) = (
        GetProcAddress(dll, c"SetInterfaceDnsSettings".as_ptr().cast()),
        GetProcAddress(dll, c"GetInterfaceDnsSettings".as_ptr().cast()),
        GetProcAddress(dll, c"FreeInterfaceDnsSettings".as_ptr().cast()),
    ) else {
        return false;
    };
    let set: unsafe extern "system" fn(GUID, *const DNS_INTERFACE_SETTINGS) -> u32 =
        std::mem::transmute(set);
    let get: unsafe extern "system" fn(GUID, *mut DNS_INTERFACE_SETTINGS) -> u32 =
        std::mem::transmute(get);
    let free: unsafe extern "system" fn(*mut DNS_INTERFACE_SETTINGS) = std::mem::transmute(free);
    let mut empty = 0u16;
    let settings = DNS_INTERFACE_SETTINGS {
        Version: DNS_INTERFACE_SETTINGS_VERSION1,
        Flags: DNS_SETTING_NAMESERVER as u64,
        NameServer: &mut empty,
        ..Default::default()
    };
    if set(guid, &settings) != 0 {
        return false;
    }
    let mut actual = DNS_INTERFACE_SETTINGS {
        Version: DNS_INTERFACE_SETTINGS_VERSION1,
        ..Default::default()
    };
    if get(guid, &mut actual) != 0 {
        return false;
    }
    let cleared = actual.NameServer.is_null() || *actual.NameServer == 0;
    free(&mut actual);
    cleared
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::connection::{bundle::WorkDir, process::Process, windows_network::snapshot};
    use serde_json::json;
    use tokio::{
        io::{AsyncReadExt, AsyncWriteExt},
        net::{TcpListener, TcpStream},
    };

    // An elevated, opt-in Windows measurement. Route only one documentation address.
    #[tokio::test]
    #[ignore = "requires an elevated Windows host and official pinned cores"]
    async fn isolated_route_startup() {
        let bundle =
            CoreBundle::new(std::env::var_os("IDRUG_TEST_CORE_DIR").unwrap().into()).unwrap();
        bundle.verify_tun_files().unwrap();
        let reuse = std::env::var_os("IDRUG_REUSE_ADAPTER").is_some();
        let (name, test_guid, ip, local) = if reuse {
            (
                "iDrug Warm QA",
                GUID::from_u128(0x490d48d78d6867f6512c7871757e2a89),
                "192.0.2.242",
                std::net::Ipv4Addr::new(198, 19, 253, 1),
            )
        } else {
            (
                "iDrug Startup QA",
                GUID::from_u128(0x143987b142ef39190d9c82dbf09cb2b6),
                "192.0.2.241",
                std::net::Ipv4Addr::new(198, 19, 252, 1),
            )
        };
        let ip: std::net::Ipv4Addr = ip.parse().unwrap();
        let has_route = || {
            snapshot()
                .unwrap()
                .1
                .iter()
                .any(|r| r.prefix == 32 && r.address == std::net::IpAddr::V4(ip))
        };
        assert!(!has_route(), "test route in use");
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let target = listener.local_addr().unwrap().to_string();
        let work = WorkDir::create(&std::env::temp_dir()).unwrap();
        let config = json!({"log":{"loglevel":"warning"},"inbounds":[{"protocol":"tun","settings":{
            "name":name,"mtu":1400,"gateway":[format!("{local}/30")],"autoSystemRoutingTable":[format!("{ip}/32")]
        }}],"outbounds":[{"protocol":"freedom","settings":{"redirect":target}}]});
        let path = work.write("tun.json", &config).unwrap();
        let cycles = std::env::var("IDRUG_TUN_BENCH_PAIRS")
            .ok()
            .and_then(|v| v.parse().ok())
            .unwrap_or(5usize);
        let only_prepared = std::env::var_os("IDRUG_PREPARED_ONLY").is_some();
        let mut idle = None;
        for cycle in 0..cycles {
            for prepared in [cycle % 2 == 0, cycle % 2 != 0] {
                if only_prepared && !prepared {
                    continue;
                }
                let start = std::time::Instant::now();
                let mut lease = if idle.is_some() {
                    idle.take()
                } else if prepared {
                    Some(
                        AdapterLease::open(&bundle, name, Some(test_guid))
                            .await
                            .unwrap(),
                    )
                } else {
                    None
                };
                let adapter_ms = start.elapsed().as_millis();
                let mut worker = Process::spawn(
                    &bundle.path("xray.exe"),
                    &["run", "-config", path.to_str().unwrap()],
                    &bundle.root,
                )
                .unwrap();
                let result = tokio::time::timeout(Duration::from_secs(20), async {
                    loop {
                        assert!(worker.alive().unwrap(), "worker exited");
                        let (adapters, routes) = snapshot().unwrap();
                        if adapters.iter().any(|a| {
                            a.name == name
                                && a.up
                                && a.addresses.contains(&std::net::IpAddr::V4(local))
                                && super::super::windows_network::best_interface(ip.into()).ok()
                                    == Some(a.index)
                                && routes.iter().any(|r| {
                                    r.index == a.index
                                        && r.prefix == 32
                                        && r.address == std::net::IpAddr::V4(ip)
                                })
                        }) {
                            break;
                        }
                        tokio::time::sleep(Duration::from_millis(10)).await;
                    }
                    let route_ms = start.elapsed().as_millis();
                    let client = async {
                        let mut stream = loop {
                            match TcpStream::connect((ip, 80)).await {
                                Ok(stream) => break stream,
                                Err(e)
                                    if matches!(e.raw_os_error(), Some(10065 | 10051 | 10049)) =>
                                {
                                    tokio::time::sleep(Duration::from_millis(10)).await
                                }
                                Err(e) => panic!("TCP exchange failed: {e}"),
                            }
                        };
                        stream.write_u8(29).await.unwrap();
                        assert_eq!(stream.read_u8().await.unwrap(), 31);
                    };
                    let server = async {
                        let (mut stream, _) = listener.accept().await.unwrap();
                        assert_eq!(stream.read_u8().await.unwrap(), 29);
                        stream.write_u8(31).await.unwrap();
                    };
                    tokio::join!(client, server);
                    (route_ms, start.elapsed().as_millis())
                })
                .await;
                worker.stop().await.unwrap();
                drop(worker);
                if reuse && prepared {
                    let adapter = lease.take().unwrap();
                    assert!(
                        adapter.clear_ipv4(local, &[(ip, 32)]),
                        "adapter reset failed"
                    );
                    idle = Some(adapter);
                }
                drop(lease);
                tokio::time::timeout(Duration::from_secs(8), async {
                    while has_route() {
                        tokio::time::sleep(Duration::from_millis(20)).await;
                    }
                })
                .await
                .unwrap();
                let (route_ms, data_ms) = result.unwrap();
                println!("cycle={cycle} prepared={prepared} adapter_ms={adapter_ms} route_ms={route_ms} data_ms={data_ms}");
            }
        }
    }
}
