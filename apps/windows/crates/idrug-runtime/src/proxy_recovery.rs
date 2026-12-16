//! Repair Windows default LAN proxy flags. Never rewrite proxy addresses or bypass lists.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Conflict {
    fingerprint: [u8; 32],
    pub abandoned: bool,
    mask: u32,
}

#[cfg(any(windows, test))]
mod policy {
    use std::{collections::BTreeSet, net::IpAddr};
    use url::Url;

    pub const MANUAL: u32 = 2;
    pub const PAC: u32 = 4;

    #[derive(Default, PartialEq, Eq)]
    pub struct Settings {
        pub flags: u32,
        pub proxy: String,
        pub pac: String,
    }

    fn local_port(value: &str, pac: bool) -> Option<u16> {
        let url = if value.contains("://") {
            Url::parse(value).ok()?
        } else if !pac {
            Url::parse(&format!("http://{value}")).ok()?
        } else {
            return None;
        };
        if !matches!(
            url.scheme(),
            "http" | "https" | "socks" | "socks4" | "socks5"
        ) || !url.username().is_empty()
            || url.password().is_some()
        {
            return None;
        }
        let local = match url.host()? {
            url::Host::Domain(name) => name.eq_ignore_ascii_case("localhost"),
            url::Host::Ipv4(ip) => IpAddr::V4(ip).is_loopback(),
            url::Host::Ipv6(ip) => IpAddr::V6(ip).is_loopback(),
        };
        if local {
            url.port_or_known_default().filter(|p| *p != 0)
        } else {
            None
        }
    }

    pub fn conflict(
        settings: &Settings,
        listening: &BTreeSet<u16>,
        include_active: bool,
    ) -> Option<super::Conflict> {
        use sha2::{Digest, Sha256};
        let stale = disable_mask(settings, listening, false);
        let mask = if stale != 0 {
            stale
        } else if include_active {
            settings.flags & (MANUAL | PAC)
        } else {
            0
        };
        if mask == 0 {
            return None;
        }
        let mut hash = Sha256::new();
        hash.update(settings.flags.to_le_bytes());
        hash.update(settings.proxy.as_bytes());
        hash.update([0]);
        hash.update(settings.pac.as_bytes());
        Some(super::Conflict {
            fingerprint: hash.finalize().into(),
            abandoned: stale != 0,
            mask,
        })
    }

    pub fn disable_mask(settings: &Settings, listening: &BTreeSet<u16>, explicit: bool) -> u32 {
        if explicit {
            return settings.flags & (MANUAL | PAC);
        }
        let mut mask = 0;
        let mut endpoints = settings
            .proxy
            .split(';')
            .map(str::trim)
            .filter(|v| !v.is_empty())
            .peekable();
        if settings.flags & MANUAL != 0
            && endpoints.peek().is_some()
            && endpoints.all(|entry| {
                let address = entry.split_once('=').map_or(entry, |(_, addr)| addr).trim();
                local_port(address, false).is_some_and(|port| !listening.contains(&port))
            })
        {
            mask |= MANUAL;
        }
        if settings.flags & PAC != 0
            && local_port(&settings.pac, true).is_some_and(|port| !listening.contains(&port))
        {
            mask |= PAC;
        }
        mask
    }
}

#[cfg(windows)]
mod native {
    use super::policy::{conflict, Settings, MANUAL, PAC};
    use std::{collections::BTreeSet, io, mem::size_of, ptr, sync::Mutex};
    use windows_sys::Win32::{
        Foundation::{GlobalFree, ERROR_INSUFFICIENT_BUFFER},
        NetworkManagement::IpHelper::{
            GetExtendedTcpTable, MIB_TCP6ROW_OWNER_PID, MIB_TCPROW_OWNER_PID,
            TCP_TABLE_OWNER_PID_LISTENER,
        },
        Networking::{
            WinInet::*,
            WinSock::{AF_INET, AF_INET6},
        },
    };

    static CHANGE: Mutex<()> = Mutex::new(());

    fn option(kind: u32) -> INTERNET_PER_CONN_OPTIONW {
        INTERNET_PER_CONN_OPTIONW {
            dwOption: kind,
            ..Default::default()
        }
    }

    fn list(options: &mut [INTERNET_PER_CONN_OPTIONW]) -> INTERNET_PER_CONN_OPTION_LISTW {
        INTERNET_PER_CONN_OPTION_LISTW {
            dwSize: size_of::<INTERNET_PER_CONN_OPTION_LISTW>() as u32,
            dwOptionCount: options.len() as u32,
            pOptions: options.as_mut_ptr(),
            ..Default::default()
        }
    }

    // WinINet returns GlobalAlloc'd null-terminated UTF-16 strings for these options.
    unsafe fn take_text(p: *mut u16) -> String {
        if p.is_null() {
            return String::new();
        }
        unsafe {
            let mut len = 0;
            while *p.add(len) != 0 {
                len += 1;
            }
            let result = String::from_utf16_lossy(std::slice::from_raw_parts(p, len));
            GlobalFree(p.cast());
            result
        }
    }

    fn read() -> io::Result<Settings> {
        let mut opts = [
            option(INTERNET_PER_CONN_FLAGS_UI),
            option(INTERNET_PER_CONN_PROXY_SERVER),
            option(INTERNET_PER_CONN_AUTOCONFIG_URL),
        ];
        let mut query = list(&mut opts);
        let mut size = query.dwSize;
        unsafe {
            let ok = InternetQueryOptionW(
                ptr::null(),
                INTERNET_OPTION_PER_CONNECTION_OPTION,
                (&mut query as *mut INTERNET_PER_CONN_OPTION_LISTW).cast(),
                &mut size,
            );
            let err = io::Error::last_os_error();
            let proxy = take_text(opts[1].Value.pszValue);
            let pac = take_text(opts[2].Value.pszValue);
            if ok == 0 {
                return Err(err);
            }
            Ok(Settings {
                flags: opts[0].Value.dwValue,
                proxy,
                pac,
            })
        }
    }

    fn ports() -> io::Result<BTreeSet<u16>> {
        let mut ports = BTreeSet::new();
        for family in [AF_INET, AF_INET6] {
            let mut words = vec![0u32; 256];
            loop {
                let mut bytes = (words.len() * 4) as u32;
                let result = unsafe {
                    GetExtendedTcpTable(
                        words.as_mut_ptr().cast(),
                        &mut bytes,
                        0,
                        family as u32,
                        TCP_TABLE_OWNER_PID_LISTENER,
                        0,
                    )
                };
                if result == ERROR_INSUFFICIENT_BUFFER {
                    words.resize((bytes as usize).div_ceil(4), 0);
                    continue;
                }
                if result != 0 {
                    return Err(io::Error::from_raw_os_error(result as i32));
                }
                let stride = if family == AF_INET {
                    size_of::<MIB_TCPROW_OWNER_PID>()
                } else {
                    size_of::<MIB_TCP6ROW_OWNER_PID>()
                };
                let n = words[0] as usize;
                if n > (words.len() - 1) * 4 / stride {
                    return Err(io::ErrorKind::InvalidData.into());
                }
                for i in 0..n {
                    let row = unsafe { words.as_ptr().add(1).cast::<u8>().add(i * stride) };
                    let port = unsafe {
                        if family == AF_INET {
                            (*row.cast::<MIB_TCPROW_OWNER_PID>()).dwLocalPort
                        } else {
                            (*row.cast::<MIB_TCP6ROW_OWNER_PID>()).dwLocalPort
                        }
                    };
                    ports.insert(u16::from_be(port as u16));
                }
                break;
            }
        }
        Ok(ports)
    }

    pub fn inspect(include_active: bool) -> io::Result<Option<super::Conflict>> {
        let settings = read()?;
        if settings.flags & (MANUAL | PAC) == 0 {
            return Ok(None);
        }
        Ok(conflict(&settings, &ports()?, include_active))
    }

    pub fn repair(expected: &super::Conflict) -> io::Result<bool> {
        let _lock = CHANGE.lock().map_err(|_| io::ErrorKind::Other)?;
        let before = read()?;
        if before.flags & (MANUAL | PAC) == 0 {
            return Ok(false);
        }
        let clear = expected.mask;
        if conflict(&before, &ports()?, !expected.abandoned).as_ref() != Some(expected)
            || read()? != before
        {
            return Ok(false);
        }
        let mut flag = option(INTERNET_PER_CONN_FLAGS);
        flag.Value.dwValue = (before.flags & !clear) | PROXY_TYPE_DIRECT;
        let change = list(std::slice::from_mut(&mut flag));
        unsafe {
            if InternetSetOptionW(
                ptr::null(),
                INTERNET_OPTION_PER_CONNECTION_OPTION,
                (&change as *const INTERNET_PER_CONN_OPTION_LISTW).cast(),
                change.dwSize,
            ) == 0
            {
                return Err(io::Error::last_os_error());
            }
            for opt in [INTERNET_OPTION_SETTINGS_CHANGED, INTERNET_OPTION_REFRESH] {
                if InternetSetOptionW(ptr::null(), opt, ptr::null(), 0) == 0 {
                    return Err(io::Error::last_os_error());
                }
            }
        }
        if read()?.flags & clear != 0 {
            return Err(io::ErrorKind::PermissionDenied.into());
        }
        Ok(true)
    }
}

pub async fn inspect(include_active: bool) -> Result<Option<Conflict>, String> {
    #[cfg(windows)]
    {
        tokio::task::spawn_blocking(move || native::inspect(include_active))
            .await
            .map_err(|_| "Проверка прокси прервана".to_owned())?
            .map_err(|_| "Не удалось прочитать настройки прокси Windows".to_owned())
    }
    #[cfg(not(windows))]
    {
        let _ = include_active;
        Ok(None)
    }
}

pub async fn repair(expected: Conflict) -> Result<bool, String> {
    #[cfg(windows)]
    {
        tokio::task::spawn_blocking(move || native::repair(&expected))
            .await
            .map_err(|_| "Проверка прокси прервана".to_owned())?
            .map_err(|e| format!("Не удалось проверить или изменить прокси Windows: {e}"))
    }
    #[cfg(not(windows))]
    {
        let _ = expected;
        Ok(false)
    }
}

#[cfg(test)]
mod tests {
    use super::policy::*;
    use std::collections::BTreeSet;
    #[test]
    fn automatic_repair_only_disables_abandoned_local_settings() {
        let listening = BTreeSet::from([1080]);
        for (proxy, pac, expected) in [
            (
                "http=127.0.0.1:2080;https=[::1]:2081",
                "https://office.example/proxy.pac",
                MANUAL,
            ),
            ("127.0.0.1:1080", "http://localhost:2090/pac", PAC),
            ("http=localhost:2080;https=office.example:8080", "", 0),
            ("localhost:2080;localhost:1080", "file:///proxy.pac", 0),
            ("invalid", "http://127.0.0.1:1080/pac", 0),
        ] {
            let settings = Settings {
                flags: 15,
                proxy: proxy.into(),
                pac: pac.into(),
            };
            assert_eq!(disable_mask(&settings, &listening, false), expected);
            assert_eq!(disable_mask(&settings, &listening, true), MANUAL | PAC);
        }
        assert_eq!(disable_mask(&Settings::default(), &listening, true), 0);
    }
}

#[cfg(test)]
mod consent_tests {
    use super::policy::{conflict, Settings, MANUAL, PAC};
    use std::collections::BTreeSet;
    #[test]
    fn confirmation_cannot_disable_replaced_or_recovered_proxy() {
        let mut settings = Settings {
            flags: MANUAL | PAC,
            proxy: "localhost:8080".into(),
            pac: "https://office.example/p.pac".into(),
        };
        let unavailable = conflict(&settings, &BTreeSet::new(), false).unwrap();
        assert_eq!(unavailable.mask, MANUAL);
        assert!(conflict(&settings, &BTreeSet::from([8080]), false).is_none());
        settings.proxy = "localhost:8090".into();
        assert_ne!(
            conflict(&settings, &BTreeSet::new(), false),
            Some(unavailable)
        );
        let active = conflict(&settings, &BTreeSet::from([8090]), true).unwrap();
        assert!(!active.abandoned);
        assert_eq!(active.mask, MANUAL | PAC);
    }
}
