//! Native Windows notification icon. No browser process and no external tray host.
#[derive(Clone, Copy, Debug)]
pub enum Event {
    Show,
    Toggle,
    Quit,
}
pub struct Tray {
    #[cfg(windows)]
    window: isize,
}
impl Tray {
    pub fn create() -> Result<(Self, std::sync::mpsc::Receiver<Event>), &'static str> {
        #[cfg(windows)]
        {
            native::create()
        }
        #[cfg(not(windows))]
        {
            Err("Трей доступен в Windows")
        }
    }
}
impl Drop for Tray {
    fn drop(&mut self) {
        #[cfg(windows)]
        unsafe {
            windows_sys::Win32::UI::WindowsAndMessaging::PostMessageW(
                self.window as _,
                0x0010,
                0,
                0,
            );
        }
    }
}
#[cfg(windows)]
mod native {
    use super::*;
    use std::{
        mem::{size_of, zeroed},
        ptr::{null, null_mut},
        sync::mpsc,
    };
    use windows_sys::Win32::{
        Foundation::*,
        System::LibraryLoader::GetModuleHandleW,
        UI::{Shell::*, WindowsAndMessaging::*},
    };
    const CALLBACK: u32 = WM_APP + 17;
    struct State {
        sender: mpsc::Sender<Event>,
        icon: HICON,
        restart: u32,
    }
    fn text(s: &str) -> Vec<u16> {
        s.encode_utf16().chain(Some(0)).collect()
    }
    unsafe fn notify(window: HWND, icon: HICON, op: u32) -> bool {
        let mut data: NOTIFYICONDATAW = zeroed();
        data.cbSize = size_of::<NOTIFYICONDATAW>() as u32;
        data.hWnd = window;
        data.uID = 1;
        data.uFlags = NIF_ICON | NIF_MESSAGE | NIF_TIP;
        data.hIcon = icon;
        data.uCallbackMessage = CALLBACK;
        let tip = text("iDRUG Connections");
        data.szTip[..tip.len()].copy_from_slice(&tip);
        Shell_NotifyIconW(op, &data) != 0
    }
    unsafe extern "system" fn procedure(
        window: HWND,
        message: u32,
        w: WPARAM,
        l: LPARAM,
    ) -> LRESULT {
        let pointer = GetWindowLongPtrW(window, GWLP_USERDATA) as *mut State;
        if !pointer.is_null() {
            let state = &*pointer;
            if message == state.restart {
                notify(window, state.icon, NIM_ADD);
                return 0;
            }
            match message {
                CALLBACK => {
                    match l as u32 {
                        WM_LBUTTONUP | WM_LBUTTONDBLCLK => {
                            let _ = state.sender.send(Event::Show);
                        }
                        WM_RBUTTONUP => {
                            let menu = CreatePopupMenu();
                            if !menu.is_null() {
                                for (id, label) in [
                                    (1, "Открыть iDRUG"),
                                    (2, "Подключить / отключить"),
                                    (3, "Выход"),
                                ] {
                                    let label = text(label);
                                    AppendMenuW(menu, MF_STRING, id, label.as_ptr());
                                }
                                let mut point: POINT = zeroed();
                                GetCursorPos(&mut point);
                                SetForegroundWindow(window);
                                let choice = TrackPopupMenu(
                                    menu,
                                    TPM_RETURNCMD | TPM_RIGHTBUTTON,
                                    point.x,
                                    point.y,
                                    0,
                                    window,
                                    null(),
                                );
                                let event = match choice {
                                    1 => Some(Event::Show),
                                    2 => Some(Event::Toggle),
                                    3 => Some(Event::Quit),
                                    _ => None,
                                };
                                if let Some(event) = event {
                                    let _ = state.sender.send(event);
                                }
                                DestroyMenu(menu);
                                PostMessageW(window, WM_NULL, 0, 0);
                            }
                        }
                        _ => {}
                    }
                    return 0;
                }
                WM_CLOSE => {
                    DestroyWindow(window);
                    return 0;
                }
                WM_DESTROY => {
                    notify(window, state.icon, NIM_DELETE);
                    SetWindowLongPtrW(window, GWLP_USERDATA, 0);
                    let state = Box::from_raw(pointer);
                    DestroyIcon(state.icon);
                    drop(state);
                    PostQuitMessage(0);
                    return 0;
                }
                _ => {}
            }
        }
        DefWindowProcW(window, message, w, l)
    }
    unsafe fn icon() -> HICON {
        let bytes = include_bytes!("../../../assets/icons/idrug.ico");
        if bytes.len() < 22 {
            return null_mut();
        }
        let count = u16::from_le_bytes([bytes[4], bytes[5]]) as usize;
        let entry = (0..count)
            .map(|i| 6 + i * 16)
            .find(|offset| bytes.get(*offset) == Some(&32))
            .unwrap_or(6);
        if bytes.len() < entry + 16 {
            return null_mut();
        }
        let length = u32::from_le_bytes(bytes[entry + 8..entry + 12].try_into().unwrap()) as usize;
        let offset = u32::from_le_bytes(bytes[entry + 12..entry + 16].try_into().unwrap()) as usize;
        let Some(data) = offset
            .checked_add(length)
            .and_then(|end| bytes.get(offset..end))
        else {
            return null_mut();
        };
        let mut data = data.to_vec();
        CreateIconFromResourceEx(
            data.as_mut_ptr(),
            data.len() as u32,
            1,
            0x00030000,
            32,
            32,
            LR_DEFAULTCOLOR,
        )
    }
    pub fn create() -> Result<(Tray, mpsc::Receiver<Event>), &'static str> {
        let (sender, receiver) = mpsc::channel();
        let (ready, wait) = mpsc::sync_channel(1);
        std::thread::spawn(move || unsafe {
            let class = text("iDRUG.Rust.NativeTray.v1");
            let instance = GetModuleHandleW(null());
            let mut wc: WNDCLASSW = zeroed();
            wc.hInstance = instance;
            wc.lpszClassName = class.as_ptr();
            wc.lpfnWndProc = Some(procedure);
            if RegisterClassW(&wc) == 0 && GetLastError() != ERROR_CLASS_ALREADY_EXISTS {
                let _ = ready.send(Err("Не удалось создать трей"));
                return;
            }
            let window = CreateWindowExW(
                0,
                class.as_ptr(),
                class.as_ptr(),
                0,
                0,
                0,
                0,
                0,
                null_mut(),
                null_mut(),
                instance,
                null(),
            );
            if window.is_null() {
                let _ = ready.send(Err("Не удалось создать окно трея"));
                return;
            }
            let icon = icon();
            if icon.is_null() {
                DestroyWindow(window);
                let _ = ready.send(Err("Не удалось загрузить значок трея"));
                return;
            }
            let restart = RegisterWindowMessageW(text("TaskbarCreated").as_ptr());
            let state = Box::into_raw(Box::new(State {
                sender,
                icon,
                restart,
            }));
            SetWindowLongPtrW(window, GWLP_USERDATA, state as isize);
            if !notify(window, icon, NIM_ADD) {
                DestroyWindow(window);
                let _ = ready.send(Err("Windows не принял значок трея"));
                return;
            }
            let _ = ready.send(Ok(window as isize));
            let mut message: MSG = zeroed();
            while GetMessageW(&mut message, null_mut(), 0, 0) > 0 {
                TranslateMessage(&message);
                DispatchMessageW(&message);
            }
        });
        let window = wait
            .recv_timeout(std::time::Duration::from_secs(5))
            .map_err(|_| "Истекло время создания трея")??;
        Ok((Tray { window }, receiver))
    }
}
