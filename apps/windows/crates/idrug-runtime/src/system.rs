//! Fixed-scope OS integration, never arbitrary commands received from the UI.
use crate::api::ApiError;
#[cfg(windows)]
fn registry_string(
    root: windows_sys::Win32::System::Registry::HKEY,
    path: &str,
    name: &str,
) -> Option<String> {
    use windows_sys::Win32::System::Registry::*;
    let path = path.encode_utf16().chain(Some(0)).collect::<Vec<_>>();
    let name = name.encode_utf16().chain(Some(0)).collect::<Vec<_>>();
    let mut n = 0;
    unsafe {
        if RegGetValueW(
            root,
            path.as_ptr(),
            name.as_ptr(),
            RRF_RT_REG_SZ | RRF_SUBKEY_WOW6464KEY,
            std::ptr::null_mut(),
            std::ptr::null_mut(),
            &mut n,
        ) != 0
            || n > 8192
        {
            return None;
        }
        let mut b = vec![0u16; (n as usize).div_ceil(2)];
        if RegGetValueW(
            root,
            path.as_ptr(),
            name.as_ptr(),
            RRF_RT_REG_SZ | RRF_SUBKEY_WOW6464KEY,
            std::ptr::null_mut(),
            b.as_mut_ptr().cast(),
            &mut n,
        ) != 0
        {
            return None;
        }
        let end = b.iter().position(|v| *v == 0).unwrap_or(b.len());
        Some(String::from_utf16_lossy(&b[..end]))
    }
}
pub fn machine_device_id() -> Option<String> {
    #[cfg(windows)]
    {
        use base64::Engine;
        use sha2::{Digest, Sha256};
        let guid = registry_string(
            windows_sys::Win32::System::Registry::HKEY_LOCAL_MACHINE,
            "SOFTWARE\\Microsoft\\Cryptography",
            "MachineGuid",
        )?;
        let guid = guid.trim().to_lowercase();
        if guid.is_empty() {
            return None;
        }
        let hash = Sha256::digest(format!("idrug-device-v1\0{guid}"));
        let encoded = base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(hash);
        Some(format!("win-{}", &encoded[..43]))
    }
    #[cfg(not(windows))]
    {
        None
    }
}
pub fn set_startup(enabled: bool) -> Result<(), ApiError> {
    #[cfg(windows)]
    {
        use windows_sys::Win32::System::Registry::*;
        let path = "Software\\Microsoft\\Windows\\CurrentVersion\\Run"
            .encode_utf16()
            .chain(Some(0))
            .collect::<Vec<_>>();
        let name = "iDRUG Connections"
            .encode_utf16()
            .chain(Some(0))
            .collect::<Vec<_>>();
        let mut key = std::ptr::null_mut();
        unsafe {
            if RegCreateKeyExW(
                HKEY_CURRENT_USER,
                path.as_ptr(),
                0,
                std::ptr::null(),
                0,
                KEY_SET_VALUE,
                std::ptr::null(),
                &mut key,
                std::ptr::null_mut(),
            ) != 0
            {
                return Err(ApiError::IdentityUnavailable);
            }
            let result = if enabled {
                let exe = std::env::current_exe().map_err(|_| ApiError::IdentityUnavailable)?;
                let exe = exe.to_str().ok_or(ApiError::IdentityUnavailable)?;
                if exe.contains(['"', '\r', '\n']) {
                    RegCloseKey(key);
                    return Err(ApiError::InvalidInput);
                }
                let value = format!("\"{exe}\" --startup")
                    .encode_utf16()
                    .chain(Some(0))
                    .collect::<Vec<_>>();
                RegSetValueExW(
                    key,
                    name.as_ptr(),
                    0,
                    REG_SZ,
                    value.as_ptr().cast(),
                    (value.len() * 2) as u32,
                )
            } else {
                RegDeleteValueW(key, name.as_ptr())
            };
            RegCloseKey(key);
            if result != 0 && (result != 2 || enabled) {
                return Err(ApiError::IdentityUnavailable);
            }
            Ok(())
        }
    }
    #[cfg(not(windows))]
    {
        let _ = enabled;
        Err(ApiError::InvalidInput)
    }
}
/// Return actual selectable images. Do not silently widen access to every
/// other program named e.g. "launcher.exe" on this computer.
pub fn running_apps() -> Result<Vec<String>, ApiError> {
    #[cfg(windows)]
    {
        use crate::connection::NetworkPolicy;
        use windows_sys::Win32::{
            Foundation::{CloseHandle, GetLastError, ERROR_NO_MORE_FILES, INVALID_HANDLE_VALUE},
            System::{
                Diagnostics::ToolHelp::*,
                Threading::{
                    OpenProcess, QueryFullProcessImageNameW, PROCESS_QUERY_LIMITED_INFORMATION,
                },
            },
        };
        let mut apps = std::collections::BTreeMap::new();
        unsafe {
            let snapshot = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
            if snapshot == INVALID_HANDLE_VALUE {
                return Err(ApiError::IdentityUnavailable);
            }
            let mut process: PROCESSENTRY32W = std::mem::zeroed();
            process.dwSize = std::mem::size_of::<PROCESSENTRY32W>() as u32;
            let mut valid = Process32FirstW(snapshot, &mut process);
            let mut buffer = [0u16; 4096];
            while valid != 0 {
                let handle =
                    OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, process.th32ProcessID);
                if !handle.is_null() {
                    let mut size = buffer.len() as u32;
                    let ok = QueryFullProcessImageNameW(handle, 0, buffer.as_mut_ptr(), &mut size);
                    CloseHandle(handle);
                    if ok != 0 {
                        if let Ok(path) = String::from_utf16(&buffer[..size as usize]) {
                            if NetworkPolicy::valid_application(&path) && path.contains('\\') {
                                apps.entry(path.to_lowercase()).or_insert(path);
                            }
                        }
                    }
                }
                valid = Process32NextW(snapshot, &mut process);
            }
            let end = GetLastError();
            CloseHandle(snapshot);
            if end != ERROR_NO_MORE_FILES {
                return Err(ApiError::IdentityUnavailable);
            }
        }
        Ok(apps.into_values().collect())
    }
    #[cfg(not(windows))]
    {
        Err(ApiError::InvalidInput)
    }
}

/// Logical Windows work area: startup dimensions must fit a scaled display.
pub fn window_work_area() -> Option<(f32, f32)> {
    #[cfg(windows)]
    {
        unsafe {
            use windows_sys::Win32::{
                Foundation::RECT,
                UI::{
                    HiDpi::GetDpiForSystem,
                    WindowsAndMessaging::{SystemParametersInfoW, SPI_GETWORKAREA},
                },
            };
            let mut rect: RECT = std::mem::zeroed();
            if SystemParametersInfoW(SPI_GETWORKAREA, 0, (&mut rect as *mut RECT).cast(), 0) == 0 {
                return None;
            }
            let scale = (GetDpiForSystem().max(96) as f32) / 96.;
            Some((
                (rect.right - rect.left) as f32 / scale,
                (rect.bottom - rect.top) as f32 / scale,
            ))
        }
    }
    #[cfg(not(windows))]
    {
        None
    }
}
