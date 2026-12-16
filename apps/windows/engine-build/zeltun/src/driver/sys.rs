use std::ffi::c_void;
use std::os::windows::ffi::OsStrExt;
use std::path::PathBuf;
use std::sync::OnceLock;
use windows_sys::Win32::Foundation::{HANDLE, LUID};
use windows_sys::Win32::System::LibraryLoader::{
    GetProcAddress, LoadLibraryExW, LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR, LOAD_LIBRARY_SEARCH_SYSTEM32,
};

#[link(name = "iphlpapi")]
extern "system" {
    pub fn ConvertInterfaceLuidToIndex(
        interface_luid: *const LUID,
        interface_index: *mut u32,
    ) -> u32;
}

pub type WintunAdapterHandle = *mut c_void;
pub type WintunSessionHandle = *mut c_void;

pub type FnWintunCreateAdapter = unsafe extern "system" fn(
    name: *const u16,
    tunnel_type: *const u16,
    requested_guid: *const c_void,
) -> WintunAdapterHandle;
pub type FnWintunOpenAdapter = unsafe extern "system" fn(name: *const u16) -> WintunAdapterHandle;
pub type FnWintunCloseAdapter = unsafe extern "system" fn(adapter: WintunAdapterHandle);
pub type FnWintunGetAdapterLUID =
    unsafe extern "system" fn(adapter: WintunAdapterHandle, luid: *mut LUID);
pub type FnWintunStartSession =
    unsafe extern "system" fn(adapter: WintunAdapterHandle, capacity: u32) -> WintunSessionHandle;
pub type FnWintunEndSession = unsafe extern "system" fn(session: WintunSessionHandle);
pub type FnWintunGetReadWaitEvent =
    unsafe extern "system" fn(session: WintunSessionHandle) -> HANDLE;
pub type FnWintunReceivePacket =
    unsafe extern "system" fn(session: WintunSessionHandle, packet_size: *mut u32) -> *mut u8;
pub type FnWintunReleaseReceivePacket =
    unsafe extern "system" fn(session: WintunSessionHandle, packet: *const u8);
pub type FnWintunAllocateSendPacket =
    unsafe extern "system" fn(session: WintunSessionHandle, packet_size: u32) -> *mut u8;
pub type FnWintunSendPacket =
    unsafe extern "system" fn(session: WintunSessionHandle, packet: *const u8);

pub struct WintunLib {
    pub create_adapter: FnWintunCreateAdapter,
    pub open_adapter: FnWintunOpenAdapter,
    pub close_adapter: FnWintunCloseAdapter,
    pub get_adapter_luid: FnWintunGetAdapterLUID,
    pub start_session: FnWintunStartSession,
    pub end_session: FnWintunEndSession,
    pub get_read_wait_event: FnWintunGetReadWaitEvent,
    pub receive_packet: FnWintunReceivePacket,
    pub release_receive_packet: FnWintunReleaseReceivePacket,
    pub allocate_send_packet: FnWintunAllocateSendPacket,
    pub send_packet: FnWintunSendPacket,
}

static WINTUN_LIB: OnceLock<Result<WintunLib, String>> = OnceLock::new();
pub static VERIFIED_WINTUN: OnceLock<PathBuf> = OnceLock::new();

impl WintunLib {
    pub fn get() -> Result<&'static WintunLib, String> {
        let path = VERIFIED_WINTUN
            .get()
            .filter(|path| path.is_absolute())
            .ok_or_else(|| "No verified Wintun library".to_owned())?;
        WINTUN_LIB
            .get_or_init(|| Self::load(path))
            .as_ref()
            .map_err(Clone::clone)
    }

    fn load(path: &std::path::Path) -> Result<WintunLib, String> {
        let mut wide_path: Vec<u16> = path.as_os_str().encode_wide().collect();
        wide_path.push(0);

        let h_mod = unsafe {
            LoadLibraryExW(
                wide_path.as_ptr(),
                std::ptr::null_mut(),
                LOAD_LIBRARY_SEARCH_SYSTEM32 | LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR,
            )
        };
        if h_mod.is_null() {
            return Err("Failed to load verified Wintun DLL".to_owned());
        }

        macro_rules! get_proc {
            ($h:expr, $fn_type:ty, $name:expr) => {{
                let p = unsafe { GetProcAddress($h, concat!($name, "\0").as_ptr()) };
                if p.is_none() {
                    unsafe {
                        windows_sys::Win32::Foundation::FreeLibrary(h_mod);
                    }
                    return Err(format!("Missing symbol in wintun.dll: {}", $name));
                }
                unsafe {
                    std::mem::transmute::<unsafe extern "system" fn() -> isize, $fn_type>(
                        p.unwrap(),
                    )
                }
            }};
        }

        Ok(WintunLib {
            create_adapter: get_proc!(h_mod, FnWintunCreateAdapter, "WintunCreateAdapter"),
            open_adapter: get_proc!(h_mod, FnWintunOpenAdapter, "WintunOpenAdapter"),
            close_adapter: get_proc!(h_mod, FnWintunCloseAdapter, "WintunCloseAdapter"),
            get_adapter_luid: get_proc!(h_mod, FnWintunGetAdapterLUID, "WintunGetAdapterLUID"),
            start_session: get_proc!(h_mod, FnWintunStartSession, "WintunStartSession"),
            end_session: get_proc!(h_mod, FnWintunEndSession, "WintunEndSession"),
            get_read_wait_event: get_proc!(
                h_mod,
                FnWintunGetReadWaitEvent,
                "WintunGetReadWaitEvent"
            ),
            receive_packet: get_proc!(h_mod, FnWintunReceivePacket, "WintunReceivePacket"),
            release_receive_packet: get_proc!(
                h_mod,
                FnWintunReleaseReceivePacket,
                "WintunReleaseReceivePacket"
            ),
            allocate_send_packet: get_proc!(
                h_mod,
                FnWintunAllocateSendPacket,
                "WintunAllocateSendPacket"
            ),
            send_packet: get_proc!(h_mod, FnWintunSendPacket, "WintunSendPacket"),
        })
    }
}
