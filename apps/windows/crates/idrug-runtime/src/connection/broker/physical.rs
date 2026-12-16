//! WFP binds the selected executables before Windows chooses an IP route.
//! The signed kernel image is embedded, never taken from a user-writable path.
use super::{wide, ConnectionError, Handle, Result};
use std::{
    collections::{BTreeSet, HashSet},
    ffi::OsStr,
    fs::{File, OpenOptions},
    io::Write,
    os::windows::{fs::OpenOptionsExt, io::AsRawHandle},
    path::{Path, PathBuf},
    ptr::{null, null_mut},
};
use windows_sys::Win32::{
    Foundation::*,
    System::{
        Diagnostics::ToolHelp::*, Services::*, SystemInformation::GetSystemDirectoryW,
        Threading::*, IO::DeviceIoControl,
    },
};
const IMAGE: &[u8] =
    include_bytes!("../../../../../resources/physical-split/ivpn-split-tunnel.sys");
const SERVICE: &str = "iDrugSplitWfp-2ba25968";
struct ServiceHandle(isize);
impl Drop for ServiceHandle {
    fn drop(&mut self) {
        unsafe {
            CloseServiceHandle(self.0 as _);
        }
    }
}
fn service_handle(h: SC_HANDLE) -> Result<ServiceHandle> {
    if h.is_null() {
        Err(os_error("split_service"))
    } else {
        Ok(ServiceHandle(h as isize))
    }
}
fn os_error(stage: &'static str) -> ConnectionError {
    ConnectionError::WindowsStartup(stage, unsafe { GetLastError() } as i32)
}
fn stage_image() -> Result<PathBuf> {
    let mut buf = [0u16; 260];
    let n = unsafe { GetSystemDirectoryW(buf.as_mut_ptr(), 260) } as usize;
    if n == 0 || n >= buf.len() {
        return Err(ConnectionError::SplitDriverIntegrity);
    }
    let path = PathBuf::from(String::from_utf16_lossy(&buf[..n]))
        .join("drivers")
        .join("iDrugSplit-2ba25968.sys");
    match OpenOptions::new().write(true).create_new(true).open(&path) {
        Ok(mut f) => {
            if f.write_all(IMAGE).and_then(|_| f.sync_all()).is_err() {
                drop(f);
                let _ = std::fs::remove_file(&path);
                return Err(ConnectionError::Storage);
            }
        }
        Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {}
        Err(_) => return Err(ConnectionError::Storage),
    }
    if std::fs::read(&path).map_err(|_| ConnectionError::SplitDriverIntegrity)? != IMAGE {
        return Err(ConnectionError::SplitDriverIntegrity);
    }
    Ok(path)
}

// SCM may return the same absolute DOS path in the NT object namespace.
// expected includes its terminating NUL. Never accept suffixes or other paths.
fn service_image_matches(stored: &[u16], expected: &[u16]) -> bool {
    const NT_DOS_PREFIX: &[u16] = &[92, 63, 63, 92]; // \??\
    stored
        .strip_prefix(NT_DOS_PREFIX)
        .unwrap_or(stored)
        .starts_with(expected)
}

struct DriverService {
    handle: ServiceHandle,
    started: bool,
}
impl DriverService {
    fn start() -> Result<Self> {
        let path = stage_image()?;
        let image = wide(path.as_os_str());
        let name = wide(OsStr::new(SERVICE));
        unsafe {
            let manager = service_handle(OpenSCManagerW(
                null(),
                null(),
                SC_MANAGER_CONNECT | SC_MANAGER_CREATE_SERVICE,
            ))?;
            let rights = SERVICE_START
                | SERVICE_STOP
                | SERVICE_QUERY_CONFIG
                | SERVICE_QUERY_STATUS
                | 0x10000;
            let h = CreateServiceW(
                manager.0 as _,
                name.as_ptr(),
                name.as_ptr(),
                rights,
                SERVICE_KERNEL_DRIVER,
                SERVICE_DEMAND_START,
                SERVICE_ERROR_NORMAL,
                image.as_ptr(),
                null(),
                null_mut(),
                null(),
                null(),
                null(),
            );
            let newly_created = !h.is_null();
            let handle = if h.is_null() && GetLastError() == ERROR_SERVICE_EXISTS {
                let handle = service_handle(OpenServiceW(manager.0 as _, name.as_ptr(), rights))?;
                let mut buf = [0usize; 1024];
                let mut size = 0;
                if QueryServiceConfigW(
                    handle.0 as _,
                    buf.as_mut_ptr().cast(),
                    std::mem::size_of_val(&buf) as u32,
                    &mut size,
                ) == 0
                {
                    return Err(os_error("split_service_config"));
                }
                let cfg = &*buf.as_ptr().cast::<QUERY_SERVICE_CONFIGW>();
                if cfg.dwServiceType != SERVICE_KERNEL_DRIVER || cfg.lpBinaryPathName.is_null() {
                    return Err(ConnectionError::SplitServiceIntegrity);
                }
                // QueryServiceConfigW stores the terminated image path within buf.
                let end = buf.as_ptr().add(buf.len()) as usize;
                let units = (end - cfg.lpBinaryPathName as usize) / size_of::<u16>();
                let stored = std::slice::from_raw_parts(cfg.lpBinaryPathName, units);
                if !service_image_matches(stored, &image) {
                    return Err(ConnectionError::SplitServiceIntegrity);
                }
                handle
            } else {
                service_handle(h)?
            };
            let mut service = Self {
                handle,
                started: false,
            };
            if StartServiceW(service.handle.0 as _, 0, null()) == 0 {
                let code = GetLastError();
                if code != ERROR_SERVICE_ALREADY_RUNNING {
                    if newly_created {
                        DeleteService(service.handle.0 as _);
                    }
                    return Err(ConnectionError::WindowsStartup(
                        "split_driver_load",
                        code as i32,
                    ));
                }
            } else {
                service.started = true;
            }
            Ok(service)
        }
    }
}
impl Drop for DriverService {
    fn drop(&mut self) {
        unsafe {
            if !self.started {
                return;
            }
            let mut status = std::mem::zeroed();
            ControlService(self.handle.0 as _, SERVICE_CONTROL_STOP, &mut status);
            DeleteService(self.handle.0 as _);
        }
    }
}

struct ProcessImage {
    pid: u32,
    parent: u32,
    created: u64,
    path: Option<String>,
}
fn processes() -> Result<Vec<ProcessImage>> {
    unsafe {
        let h = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
        if h == INVALID_HANDLE_VALUE {
            return Err(os_error("split_process_list"));
        }
        let _snapshot = Handle(h as isize);
        let mut row: PROCESSENTRY32W = std::mem::zeroed();
        row.dwSize = std::mem::size_of::<PROCESSENTRY32W>() as _;
        let mut ok = Process32FirstW(h, &mut row);
        let mut entries = Vec::new();
        while ok != 0 {
            let p = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, row.th32ProcessID);
            let mut created = 0;
            let path = if p.is_null() {
                None
            } else {
                let _handle = Handle(p as isize);
                let (mut birth, mut end, mut kernel, mut user) = (
                    std::mem::zeroed(),
                    std::mem::zeroed(),
                    std::mem::zeroed(),
                    std::mem::zeroed(),
                );
                if GetProcessTimes(p, &mut birth, &mut end, &mut kernel, &mut user) != 0 {
                    created =
                        (u64::from(birth.dwHighDateTime) << 32) | u64::from(birth.dwLowDateTime);
                }
                let mut buf = [0u16; 1024];
                let mut len = buf.len() as u32;
                (QueryFullProcessImageNameW(p, 0, buf.as_mut_ptr(), &mut len) != 0)
                    .then(|| String::from_utf16_lossy(&buf[..len as usize]))
            };
            entries.push(ProcessImage {
                pid: row.th32ProcessID,
                parent: row.th32ParentProcessID,
                created,
                path,
            });
            ok = Process32NextW(h, &mut row);
        }
        if GetLastError() != ERROR_NO_MORE_FILES {
            return Err(os_error("split_process_list"));
        }
        Ok(entries)
    }
}
fn same_executable(a: &str, b: &str) -> bool {
    if a.is_ascii() && b.is_ascii() {
        return a.eq_ignore_ascii_case(b);
    }
    let a: Vec<_> = a.encode_utf16().collect();
    let b: Vec<_> = b.encode_utf16().collect();
    use windows_sys::Win32::Globalization::{CompareStringOrdinal, CSTR_EQUAL};
    unsafe {
        CompareStringOrdinal(a.as_ptr(), a.len() as i32, b.as_ptr(), b.len() as i32, 1)
            == CSTR_EQUAL
    }
}

fn registered_app(name: &str) -> Option<String> {
    use windows_sys::Win32::System::Registry::*;
    let key = wide(OsStr::new(&format!(
        "Software\\Microsoft\\Windows\\CurrentVersion\\App Paths\\{name}"
    )));
    for hive in [HKEY_CURRENT_USER, HKEY_LOCAL_MACHINE] {
        let mut data = [0u16; 1024];
        let mut bytes = std::mem::size_of_val(&data) as u32;
        if unsafe {
            RegGetValueW(
                hive,
                key.as_ptr(),
                null(),
                RRF_RT_REG_SZ,
                null_mut(),
                data.as_mut_ptr().cast(),
                &mut bytes,
            )
        } == 0
        {
            let n = data.iter().position(|c| *c == 0)?;
            let path = String::from_utf16_lossy(&data[..n])
                .trim_matches('"')
                .to_owned();
            if same_executable(basename(&path), name) {
                if let Some(path) = local_image(&path) {
                    return Some(path);
                }
            }
        }
    }
    None
}
fn basename(p: &str) -> &str {
    p.rsplit(['\\', '/']).next().unwrap_or(p)
}
fn local_image(selection: &str) -> Option<String> {
    use crate::connection::NetworkPolicy;
    use windows_sys::Win32::Storage::FileSystem::GetDriveTypeW;
    if !NetworkPolicy::valid_application(selection) || !selection.contains('\\') {
        return None;
    }
    let drive = wide(OsStr::new(&selection[..3]));
    // Unknown, unavailable, and mapped network drives never qualify.
    if !matches!(unsafe { GetDriveTypeW(drive.as_ptr()) }, 2 | 3 | 6) {
        return None;
    }
    let file = Path::new(selection);
    if !file.is_file() {
        return None;
    }
    let resolved = file.canonicalize().ok()?;
    let path = resolved.to_str()?;
    let path = path.strip_prefix(r"\\?\").unwrap_or(path);
    (NetworkPolicy::valid_application(path) && path.contains('\\')).then(|| path.to_owned())
}

fn choose_unique(paths: impl Iterator<Item = String>) -> Result<String> {
    let mut found: Option<String> = None;
    for path in paths {
        if let Some(selected) = found.as_deref() {
            if !same_executable(selected, &path) {
                return Err(ConnectionError::SplitAppAmbiguous);
            }
        } else {
            found = Some(path);
        }
    }
    found.ok_or(ConnectionError::SplitAppUnavailable)
}

fn image_table(names: &[String], entries: &[ProcessImage]) -> Result<BTreeSet<String>> {
    let mut paths = BTreeSet::new();
    for name in names {
        if !crate::connection::NetworkPolicy::valid_application(name) {
            return Err(ConnectionError::Policy);
        }
        let image = if name.contains('\\') {
            local_image(name).ok_or(ConnectionError::SplitAppUnavailable)?
        } else {
            let candidates: BTreeSet<_> = entries
                .iter()
                .filter_map(|p| p.path.as_deref())
                .filter(|p| same_executable(basename(p), name))
                .collect();
            choose_unique(
                candidates
                    .into_iter()
                    .filter_map(local_image)
                    .chain(registered_app(name)),
            )?
        };
        paths.insert(image.to_lowercase());
    }
    Ok(paths)
}

pub(super) fn resolve_applications(names: &[String]) -> Result<Vec<String>> {
    let entries = if names.iter().any(|name| !name.contains('\\')) {
        processes()?
    } else {
        vec![]
    };
    Ok(image_table(names, &entries)?.into_iter().collect())
}
fn image_message(paths: &BTreeSet<String>) -> Result<Vec<u8>> {
    let strings: Vec<Vec<u16>> = paths
        .iter()
        .map(|p| format!(r"\??\{p}").encode_utf16().collect())
        .collect();
    let size = 8 + strings.iter().map(|s| 4 + s.len() * 2).sum::<usize>();
    if strings.is_empty() || size > 1024 * 1024 {
        return Err(ConnectionError::Policy);
    }
    let mut msg = Vec::with_capacity(size);
    msg.extend((size as u32).to_le_bytes());
    msg.extend((strings.len() as u32).to_le_bytes());
    for s in &strings {
        msg.extend((s.len() as u32).to_le_bytes());
    }
    for s in strings {
        for c in s {
            msg.extend(c.to_le_bytes());
        }
    }
    Ok(msg)
}
fn pid_message(paths: &BTreeSet<String>, entries: &[ProcessImage]) -> Vec<u8> {
    let mut selected: HashSet<u32> = entries
        .iter()
        .filter(|p| {
            p.pid != 0
                && p.path
                    .as_ref()
                    .is_some_and(|s| paths.contains(&s.to_lowercase()))
        })
        .map(|p| p.pid)
        .collect();
    let births: std::collections::HashMap<_, _> =
        entries.iter().map(|p| (p.pid, p.created)).collect();
    loop {
        let n = selected.len();
        for p in entries {
            if p.pid != 0
                && selected.contains(&p.parent)
                && births
                    .get(&p.parent)
                    .is_some_and(|t| *t > 0 && p.created >= *t)
            {
                selected.insert(p.pid);
            }
        }
        if selected.len() == n {
            break;
        }
    }
    let mut msg = Vec::new();
    for p in entries.iter().filter(|p| selected.contains(&p.pid)) {
        msg.extend(p.pid.to_le_bytes());
        msg.extend(p.parent.to_le_bytes());
    }
    msg
}
pub(super) struct Binding {
    device: File,
    _service: DriverService,
    _guard: super::Ipv6Guard,
}
impl Binding {
    pub fn configure(
        names: &[String],
        only: bool,
        physical: [u8; 4],
        tun: [u8; 4],
    ) -> Result<Self> {
        let entries = if names.iter().any(|name| !name.contains('\\')) {
            processes()?
        } else {
            vec![]
        };
        let paths = image_table(names, &entries)?;
        let guard = app_guard(&paths, only, tun, true)?;
        let mut service = DriverService::start()?;
        let device = OpenOptions::new()
            .read(true)
            .write(true)
            .share_mode(0)
            .open(r"\\.\IVPNSPLITTUNNEL")
            .map_err(|e| {
                ConnectionError::WindowsStartup("split_device_open", e.raw_os_error().unwrap_or(0))
            })?;
        // An exclusive device handle also permits reclaiming our own orphaned service.
        service.started = true;
        let b = Self {
            device,
            _service: service,
            _guard: guard,
        };
        b.send(0x100, &[])?;
        let mut addr = [0; 40];
        let (public, tunnel) = if only {
            (tun, physical)
        } else {
            (physical, tun)
        };
        addr[..4].copy_from_slice(&public);
        addr[4..8].copy_from_slice(&tunnel);
        b.send(0x500, &addr)?;
        b.send(0x600, &image_message(&paths)?)?;
        b.send(0x400, &[])?;
        let pids = pid_message(&paths, &processes()?);
        if !pids.is_empty() {
            b.send(0x302, &pids)?;
        }
        b.check_state()?;
        Ok(b)
    }
    pub(super) fn check_state(&self) -> Result<()> {
        let mut state = [0u8; 3];
        let mut bytes = 0;
        if unsafe {
            DeviceIoControl(
                self.device.as_raw_handle(),
                0x200,
                null(),
                0,
                state.as_mut_ptr().cast(),
                3,
                &mut bytes,
                null_mut(),
            )
        } == 0
        {
            return Err(os_error("split_driver_state"));
        }
        if bytes != 3 || state.contains(&0) {
            return Err(ConnectionError::Policy);
        }
        Ok(())
    }
    fn send(&self, code: u32, input: &[u8]) -> Result<()> {
        let mut bytes = 0;
        if unsafe {
            DeviceIoControl(
                self.device.as_raw_handle(),
                code,
                input.as_ptr().cast(),
                input.len() as _,
                null_mut(),
                0,
                &mut bytes,
                null_mut(),
            )
        } == 0
        {
            return Err(os_error("split_driver_ioctl"));
        }
        Ok(())
    }
}
impl Drop for Binding {
    fn drop(&mut self) {
        let _ = self.send(0x100, &[]);
    }
}

use windows_sys::Win32::NetworkManagement::WindowsFilteringPlatform::{
    FWPM_FILTER_CONDITION0, FWP_ACTION_BLOCK, FWP_ACTION_PERMIT, FWP_ACTION_TYPE, FWP_UINT8,
    FWP_VALUE0, FWP_VALUE0_0,
};

fn ipv6_app_action(only: bool) -> FWP_ACTION_TYPE {
    if only {
        FWP_ACTION_BLOCK
    } else {
        FWP_ACTION_PERMIT
    }
}

fn filter_weight(priority: u8) -> FWP_VALUE0 {
    FWP_VALUE0 {
        r#type: FWP_UINT8,
        Anonymous: FWP_VALUE0_0 { uint8: priority },
    }
}

fn non_loopback_condition() -> FWPM_FILTER_CONDITION0 {
    use windows_sys::Win32::NetworkManagement::WindowsFilteringPlatform::*;
    FWPM_FILTER_CONDITION0 {
        fieldKey: FWPM_CONDITION_FLAGS,
        matchType: FWP_MATCH_FLAGS_NONE_SET,
        conditionValue: FWP_CONDITION_VALUE0 {
            r#type: FWP_UINT32,
            Anonymous: FWP_CONDITION_VALUE0_0 {
                uint32: FWP_CONDITION_FLAG_IS_LOOPBACK,
            },
        },
    }
}

// Independent veto for a selected executable that explicitly binds a different NIC.
fn app_guard(
    paths: &BTreeSet<String>,
    only: bool,
    tun: [u8; 4],
    commit: bool,
) -> Result<super::Ipv6Guard> {
    use windows_sys::Win32::{
        NetworkManagement::WindowsFilteringPlatform::*, System::Rpc::RPC_C_AUTHN_WINNT,
    };
    let check = |status: u32| {
        if status == 0 {
            Ok(())
        } else {
            Err(ConnectionError::WindowsStartup(
                "split_app_filter",
                status as i32,
            ))
        }
    };
    let mut handle = null_mut();
    let session = FWPM_SESSION0 {
        flags: FWPM_SESSION_FLAG_DYNAMIC,
        ..Default::default()
    };
    unsafe {
        check(FwpmEngineOpen0(
            null(),
            RPC_C_AUTHN_WINNT,
            null(),
            &session,
            &mut handle,
        ))?;
        let guard = super::Ipv6Guard(handle as usize);
        check(FwpmTransactionBegin0(handle, 0))?;
        // A separate dynamic sublayer is essential. Only our own low-weight
        // IPv6 block can be superseded by a per-image soft permit. A firewall
        // or other provider can still veto the connection independently.
        let sublayer_key =
            windows_sys::core::GUID::from_u128(0xa6cdbc31_4ac4_412f_ba7b_c00a1a1d1b32);
        let mut layer_name = wide(OsStr::new("iDrug application routing"));
        let mut sublayer = FWPM_SUBLAYER0 {
            subLayerKey: sublayer_key,
            weight: 0x7000,
            ..Default::default()
        };
        sublayer.displayData.name = layer_name.as_mut_ptr();
        check(FwpmSubLayerAdd0(handle, &sublayer, null_mut()))?;
        if !only {
            let mut nonlocal = non_loopback_condition();
            let mut fallback = FWPM_FILTER0 {
                layerKey: FWPM_LAYER_ALE_AUTH_CONNECT_V6,
                subLayerKey: sublayer_key,
                numFilterConditions: 1,
                filterCondition: &mut nonlocal,
                weight: filter_weight(1),
                ..Default::default()
            };
            fallback.displayData.name = layer_name.as_mut_ptr();
            fallback.action.r#type = FWP_ACTION_BLOCK;
            check(FwpmFilterAdd0(handle, &fallback, null_mut(), null_mut()))?;
            // Forwarded traffic has no host AppId, so never exempt a guest by
            // accident when the default route is through the VPN.
            fallback.layerKey = FWPM_LAYER_IPFORWARD_V6;
            fallback.numFilterConditions = 0;
            fallback.filterCondition = null_mut();
            check(FwpmFilterAdd0(handle, &fallback, null_mut(), null_mut()))?;
        }
        for path in paths {
            let name = wide(OsStr::new(path));
            let mut blob = null_mut();
            check(FwpmGetAppIdFromFileName0(name.as_ptr(), &mut blob))?;
            let mut conditions = [
                FWPM_FILTER_CONDITION0 {
                    fieldKey: FWPM_CONDITION_ALE_APP_ID,
                    matchType: FWP_MATCH_EQUAL,
                    conditionValue: FWP_CONDITION_VALUE0 {
                        r#type: FWP_BYTE_BLOB_TYPE,
                        Anonymous: FWP_CONDITION_VALUE0_0 { byteBlob: blob },
                    },
                },
                FWPM_FILTER_CONDITION0 {
                    fieldKey: FWPM_CONDITION_IP_LOCAL_ADDRESS,
                    matchType: if only {
                        FWP_MATCH_NOT_EQUAL
                    } else {
                        FWP_MATCH_EQUAL
                    },
                    conditionValue: FWP_CONDITION_VALUE0 {
                        r#type: FWP_UINT32,
                        Anonymous: FWP_CONDITION_VALUE0_0 {
                            uint32: u32::from_be_bytes(tun),
                        },
                    },
                },
                non_loopback_condition(),
            ];
            let mut label = wide(OsStr::new("iDrug application route"));
            let mut f = FWPM_FILTER0 {
                layerKey: FWPM_LAYER_ALE_AUTH_CONNECT_V4,
                subLayerKey: sublayer_key,
                weight: filter_weight(14),
                numFilterConditions: 3,
                filterCondition: conditions.as_mut_ptr(),
                ..Default::default()
            };
            f.displayData.name = label.as_mut_ptr();
            f.action.r#type = FWP_ACTION_BLOCK;
            let mut result = FwpmFilterAdd0(handle, &f, null_mut(), null_mut());
            if result == 0 {
                f.layerKey = FWPM_LAYER_ALE_AUTH_CONNECT_V6;
                f.action.r#type = ipv6_app_action(only);
                conditions.swap(1, 2);
                f.numFilterConditions = 2;
                result = FwpmFilterAdd0(handle, &f, null_mut(), null_mut());
            }
            FwpmFreeMemory0((&mut blob as *mut *mut FWP_BYTE_BLOB).cast());
            check(result)?;
        }
        check(if commit {
            FwpmTransactionCommit0(handle)
        } else {
            FwpmTransactionAbort0(handle)
        })?;
        Ok(guard)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn driver_image_is_pinned() {
        use sha2::{Digest, Sha256};
        assert_eq!(
            format!("{:x}", Sha256::digest(IMAGE)),
            "2ba259683e68bd8387f2704dd0bc52dc6bcf7008e94a616336ed9e15ea5187b8"
        );
    }

    #[test]
    fn never_extend_a_legacy_rule_to_a_second_unrelated_executable() {
        let left = r"C:\Игры\GAME.EXE".to_string();
        let same = r"c:\игры\game.exe".to_string();
        let other = r"D:\Игры\game.exe".to_string();
        assert_eq!(
            choose_unique([left.clone(), same].into_iter()),
            Ok(left.clone())
        );
        assert_eq!(
            choose_unique([left, other].into_iter()),
            Err(ConnectionError::SplitAppAmbiguous)
        );
        assert_eq!(
            choose_unique(std::iter::empty()),
            Err(ConnectionError::SplitAppUnavailable)
        );
    }

    #[test]
    fn selected_local_image_is_stable_without_a_running_process_lookup() {
        let path = std::env::current_exe().unwrap();
        let text = path.to_str().unwrap();
        let name = text.strip_prefix(r"\\?\").unwrap_or(text).to_owned();
        assert!(resolve_applications(&[name]).is_ok());
    }

    #[test]
    fn image_table_uses_native_paths_and_utf16_lengths() {
        let paths = BTreeSet::from([
            r"C:\Games\🎲.exe".to_string(),
            r"D:\Tools\app.exe".to_string(),
        ]);
        let msg = image_message(&paths).unwrap();
        let word = |n: usize| u32::from_le_bytes(msg[n..n + 4].try_into().unwrap()) as usize;
        assert_eq!(word(0), msg.len());
        assert_eq!(word(4), paths.len());
        let mut offset = 16;
        for (i, path) in paths.iter().enumerate() {
            let expected: Vec<u16> = format!(r"\??\{path}").encode_utf16().collect();
            assert_eq!(expected.len(), word(8 + 4 * i));
            let end = offset + expected.len() * 2;
            assert_eq!(
                msg[offset..end],
                expected
                    .into_iter()
                    .flat_map(u16::to_le_bytes)
                    .collect::<Vec<_>>()
            );
            offset = end;
        }
        assert_eq!(offset, msg.len());
    }

    #[test]
    fn descendants_respect_reused_parent_pids() {
        let entry = |pid, parent, created, path: Option<&str>| ProcessImage {
            pid,
            parent,
            created,
            path: path.map(str::to_owned),
        };
        let entries = [
            entry(4, 3, 43, None),
            entry(3, 2, 42, None),
            entry(2, 1, 40, Some("A.EXE")),
            entry(1, 0, 10, None),
            entry(5, 2, 33, None),
        ];
        let msg = pid_message(&BTreeSet::from(["a.exe".into()]), &entries);
        assert_eq!(
            msg.chunks_exact(8)
                .map(|p| u32::from_le_bytes(p[..4].try_into().unwrap()))
                .collect::<BTreeSet<_>>(),
            BTreeSet::from([2, 3, 4])
        );
    }

    #[test]
    fn scm_image_path_requires_the_exact_pinned_driver() {
        let path = r"C:\Windows\System32\drivers\iDrugSplit-2ba25968.sys";
        let encode = |s: &str| s.encode_utf16().chain(Some(0)).collect::<Vec<_>>();
        let expected = encode(path);
        assert!(service_image_matches(&expected, &expected));
        assert!(service_image_matches(
            &encode(&format!(r"\??\{path}")),
            &expected
        ));
        for other in [
            format!("{path}.old"),
            format!(r"\??\{path}.old"),
            path.replace("System32", "Temp"),
            format!(r"\\server\{path}"),
        ] {
            assert!(!service_image_matches(&encode(&other), &expected));
        }
        assert!(!service_image_matches(
            &expected[..expected.len() - 1],
            &expected
        ));
    }

    #[test]
    fn running_executable_resolves_missing_application_is_rejected() {
        let name = std::env::current_exe()
            .unwrap()
            .file_name()
            .unwrap()
            .to_string_lossy()
            .into_owned();
        let entries = processes().unwrap();
        assert!(!image_table(&[name], &entries).unwrap().is_empty());
        assert!(matches!(
            image_table(&["uninstalled-idrug-test-6847.exe".into()], &entries),
            Err(ConnectionError::SplitAppUnavailable)
        ));
    }

    #[test]
    fn international_executable_names_use_windows_case_matching() {
        assert!(same_executable("ИгРа.EXE", "игра.exe"));
        assert!(!same_executable("игра.exe", "другая.exe"));
    }

    #[test]
    fn direct_exception_is_scoped_to_its_image_and_own_sublayer() {
        assert_eq!(ipv6_app_action(true), FWP_ACTION_BLOCK);
        assert_eq!(ipv6_app_action(false), FWP_ACTION_PERMIT);
        assert!(unsafe { filter_weight(14).Anonymous.uint8 > filter_weight(1).Anonymous.uint8 });
        let condition = non_loopback_condition();
        assert_eq!(condition.matchType, windows_sys::Win32::NetworkManagement::WindowsFilteringPlatform::FWP_MATCH_FLAGS_NONE_SET);
    }

    #[test]
    #[ignore = "opens a WFP transaction on an elevated Windows host, owner only"]
    fn windows_accepts_both_filter_sets_inside_aborted_transactions() {
        let paths = BTreeSet::from([std::env::current_exe()
            .unwrap()
            .to_string_lossy()
            .into_owned()]);
        for only in [true, false] {
            drop(app_guard(&paths, only, [198, 18, 0, 1], false).unwrap());
        }
    }
}
