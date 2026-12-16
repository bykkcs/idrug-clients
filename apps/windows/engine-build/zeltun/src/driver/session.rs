use std::os::windows::ffi::OsStrExt;
use std::sync::Mutex;
use windows_sys::Win32::Foundation::{HANDLE, LUID};

use super::sys::{
    ConvertInterfaceLuidToIndex, WintunAdapterHandle, WintunLib, WintunSessionHandle,
};

pub struct WintunAdapter {
    handle: WintunAdapterHandle,
    name: String,
    if_index: u32,
}

unsafe impl Send for WintunAdapter {}
unsafe impl Sync for WintunAdapter {}

impl WintunAdapter {
    pub fn create_or_open(name: &str, tunnel_type: &str) -> Result<Self, String> {
        let lib = WintunLib::get()?;

        let mut name_u16: Vec<u16> = std::ffi::OsStr::new(name).encode_wide().collect();
        name_u16.push(0);

        let mut tunnel_u16: Vec<u16> = std::ffi::OsStr::new(tunnel_type).encode_wide().collect();
        tunnel_u16.push(0);

        // 1. Try to open existing
        let mut handle = unsafe { (lib.open_adapter)(name_u16.as_ptr()) };
        if handle.is_null() {
            // 2. Create if not found
            handle = unsafe {
                (lib.create_adapter)(name_u16.as_ptr(), tunnel_u16.as_ptr(), std::ptr::null())
            };
        }

        if handle.is_null() {
            return Err(format!(
                "Failed to create or open Wintun adapter '{}'",
                name
            ));
        }

        // Query LUID and Convert to ifIndex
        let mut luid: LUID = unsafe { std::mem::zeroed() };
        let mut if_index = 0u32;
        unsafe {
            (lib.get_adapter_luid)(handle, &mut luid);
        }
        if unsafe { ConvertInterfaceLuidToIndex(&luid, &mut if_index) } != 0 || if_index == 0 {
            unsafe {
                (lib.close_adapter)(handle);
            }
            return Err("Could not resolve the Wintun interface index".into());
        }

        Ok(Self {
            handle,
            name: name.to_string(),
            if_index,
        })
    }

    pub fn if_index(&self) -> u32 {
        self.if_index
    }

    pub fn name(&self) -> &str {
        &self.name
    }

    pub fn start_session(
        self: &std::sync::Arc<Self>,
        capacity: u32,
    ) -> Result<WintunSession, String> {
        let lib = WintunLib::get()?;
        let session = unsafe { (lib.start_session)(self.handle, capacity) };
        if session.is_null() {
            return Err("WintunStartSession failed".to_string());
        }
        let read_event = unsafe { (lib.get_read_wait_event)(session) };
        if read_event.is_null()
            || read_event == windows_sys::Win32::Foundation::INVALID_HANDLE_VALUE
        {
            unsafe { (lib.end_session)(session) };
            return Err("Missing Wintun receive event".into());
        }
        Ok(WintunSession {
            _adapter: self.clone(),
            handle: session,
            read_event,
            send_mu: Mutex::new(()),
        })
    }

    pub fn close(&mut self) {
        if !self.handle.is_null() {
            if let Ok(lib) = WintunLib::get() {
                unsafe {
                    (lib.close_adapter)(self.handle);
                }
            }
            self.handle = std::ptr::null_mut();
        }
    }
}

impl Drop for WintunAdapter {
    fn drop(&mut self) {
        self.close();
    }
}

pub struct WintunSession {
    _adapter: std::sync::Arc<WintunAdapter>,
    handle: WintunSessionHandle,
    read_event: HANDLE,
    send_mu: Mutex<()>,
}

unsafe impl Send for WintunSession {}
unsafe impl Sync for WintunSession {}

pub(super) struct ReceivedPacket<'a> {
    session: &'a WintunSession,
    bytes: &'a mut [u8],
    release: super::sys::FnWintunReleaseReceivePacket,
}

impl ReceivedPacket<'_> {
    pub fn data(&mut self) -> &mut [u8] {
        self.bytes
    }
}

impl Drop for ReceivedPacket<'_> {
    fn drop(&mut self) {
        unsafe { (self.release)(self.session.handle, self.bytes.as_ptr()) };
    }
}

impl WintunSession {
    pub fn read_event(&self) -> HANDLE {
        self.read_event
    }

    pub(super) fn receive_packet(&self) -> Result<Option<ReceivedPacket<'_>>, u32> {
        use windows_sys::Win32::Foundation::{
            GetLastError, ERROR_INVALID_DATA, ERROR_NO_MORE_ITEMS,
        };
        let lib = WintunLib::get().map_err(|_| ERROR_INVALID_DATA)?;
        let mut size = 0u32;
        let ptr = unsafe { (lib.receive_packet)(self.handle, &mut size) };
        if ptr.is_null() {
            return match unsafe { GetLastError() } {
                ERROR_NO_MORE_ITEMS => Ok(None),
                code => Err(code),
            };
        }
        if size == 0 || size > u16::MAX as u32 {
            unsafe { (lib.release_receive_packet)(self.handle, ptr) };
            return Err(ERROR_INVALID_DATA);
        }
        // Wintun exclusively loans this ring slot to this call until release.
        Ok(Some(ReceivedPacket {
            session: self,
            bytes: unsafe { std::slice::from_raw_parts_mut(ptr, size as usize) },
            release: lib.release_receive_packet,
        }))
    }

    pub fn inject_packet(&self, pkt: &[u8]) -> bool {
        if pkt.is_empty() || pkt.len() > u16::MAX as usize {
            return false;
        }
        let Ok(lib) = WintunLib::get() else {
            return false;
        };
        let _guard = self.send_mu.lock().unwrap_or_else(|e| e.into_inner());
        // Send the exact pointer returned for this allocation. No ring
        // buffer reference can escape a call or outlive the session.
        unsafe {
            let buffer = (lib.allocate_send_packet)(self.handle, pkt.len() as u32);
            if buffer.is_null() {
                return false;
            }
            std::ptr::copy_nonoverlapping(pkt.as_ptr(), buffer, pkt.len());
            (lib.send_packet)(self.handle, buffer);
        }
        true
    }

    pub fn end(&mut self) {
        if !self.handle.is_null() {
            if let Ok(lib) = WintunLib::get() {
                unsafe {
                    (lib.end_session)(self.handle);
                }
            }
            self.handle = std::ptr::null_mut();
        }
    }
}

impl Drop for WintunSession {
    fn drop(&mut self) {
        self.end();
    }
}
