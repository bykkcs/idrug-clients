//! Native Windows notification icon. No browser process and no external tray host.
#[derive(Clone, Copy, Debug)]
pub enum Event {
    Show,
    Toggle,
    Quit,
}
#[derive(Debug)]
pub struct Tray {
    #[cfg(windows)]
    window: isize,
    #[cfg(windows)]
    thread_id: u32,
    #[cfg(windows)]
    closing: std::sync::atomic::AtomicBool,
    #[cfg(windows)]
    stopped: tokio::sync::watch::Receiver<bool>,
}
impl Tray {
    pub async fn create() -> Result<(Self, tokio::sync::mpsc::Receiver<Event>), &'static str> {
        #[cfg(windows)]
        {
            native::create().await
        }
        #[cfg(not(windows))]
        {
            Err("Трей доступен в Windows")
        }
    }

    /// The UI has already confirmed VPN cleanup. The shell can be restarting
    /// or serving a context menu. Never join its thread on the UI executor.
    pub async fn shutdown(&self) -> bool {
        #[cfg(windows)]
        {
            self.request_close();
            let mut stopped = self.stopped.clone();
            tokio::time::timeout(std::time::Duration::from_millis(450), async move {
                if !*stopped.borrow_and_update() {
                    let _ = stopped.changed().await;
                }
                let removed = *stopped.borrow();
                removed
            })
            .await
            .unwrap_or(false)
        }
        #[cfg(not(windows))]
        true
    }

    #[cfg(windows)]
    fn request_close(&self) {
        use windows_sys::Win32::UI::WindowsAndMessaging::{GetWindowThreadProcessId, PostMessageW};
        if self.closing.swap(true, std::sync::atomic::Ordering::AcqRel) || *self.stopped.borrow() {
            return;
        }
        unsafe {
            let mut pid = 0;
            let window = self.window as _;
            if GetWindowThreadProcessId(window, &mut pid) == self.thread_id
                && pid == std::process::id()
            {
                PostMessageW(window, native::CLOSE, 0, 0);
            }
        }
    }
}
impl Drop for Tray {
    fn drop(&mut self) {
        #[cfg(windows)]
        self.request_close();
    }
}
#[cfg(windows)]
mod native {
    use super::*;
    use std::{
        mem::{size_of, zeroed},
        ptr::{null, null_mut},
    };
    use tokio::sync::{mpsc, oneshot, watch};
    use windows_sys::Win32::{
        Foundation::*,
        System::LibraryLoader::GetModuleHandleW,
        UI::{Shell::*, WindowsAndMessaging::*},
    };
    const CALLBACK: u32 = WM_APP + 17;
    pub(super) const CLOSE: u32 = WM_APP + 18;
    struct State {
        sender: mpsc::Sender<Event>,
        icon: HICON,
        restart: u32,
        removed: std::cell::Cell<bool>,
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
            if state.restart != 0 && message == state.restart {
                if !notify(window, state.icon, NIM_ADD) && !notify(window, state.icon, NIM_MODIFY) {
                    // The UI will be restored if the icon cannot be registered again.
                    DestroyWindow(window);
                }
                return 0;
            }
            match message {
                CALLBACK => {
                    match l as u32 {
                        WM_LBUTTONUP | WM_LBUTTONDBLCLK => {
                            let _ = state.sender.try_send(Event::Show);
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
                                    let _ = state.sender.try_send(event);
                                }
                                DestroyMenu(menu);
                                PostMessageW(window, WM_NULL, 0, 0);
                            }
                        }
                        _ => {}
                    }
                    return 0;
                }
                WM_CLOSE | CLOSE => {
                    DestroyWindow(window);
                    return 0;
                }
                WM_DESTROY => {
                    SetWindowLongPtrW(window, GWLP_USERDATA, 0);
                    state.removed.set(notify(window, state.icon, NIM_DELETE));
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
    pub async fn create() -> Result<(Tray, mpsc::Receiver<Event>), &'static str> {
        let (sender, receiver) = mpsc::channel(32);
        let (ready, wait) = oneshot::channel();
        let (stopped, done) = watch::channel(false);
        std::thread::Builder::new()
            .name("iDRUG tray".into())
            .spawn(move || unsafe {
                let class = text("iDRUG.NativeTray.v1");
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
                // Keep the state alive for the entire message pump. Windows may
                // call WM_DESTROY reentrantly while TrackPopupMenu is on the stack.
                let state = Box::new(State {
                    sender,
                    icon,
                    restart,
                    removed: false.into(),
                });
                SetWindowLongPtrW(window, GWLP_USERDATA, std::ptr::from_ref(&*state) as isize);
                if GetWindowLongPtrW(window, GWLP_USERDATA) == 0 || !notify(window, icon, NIM_ADD) {
                    DestroyWindow(window);
                    DestroyIcon(icon);
                    let _ = ready.send(Err("Windows не принял значок трея"));
                    return;
                }
                let tray = Tray {
                    window: window as isize,
                    thread_id: windows_sys::Win32::System::Threading::GetCurrentThreadId(),
                    closing: false.into(),
                    stopped: done,
                };
                // If startup timed out or the user already exited, destroy the
                // window here even if no receiver ever took ownership of the tray.
                if ready.send(Ok(tray)).is_ok() {
                    let mut message: MSG = zeroed();
                    while GetMessageW(&mut message, null_mut(), 0, 0) > 0 {
                        TranslateMessage(&message);
                        DispatchMessageW(&message);
                    }
                }
                if GetWindowLongPtrW(window, GWLP_USERDATA) == std::ptr::from_ref(&*state) as isize
                {
                    DestroyWindow(window);
                }
                DestroyIcon(icon);
                let removed = state.removed.get();
                drop(state);
                stopped.send_replace(removed);
            })
            .map_err(|_| "Не удалось создать поток трея")?;
        let tray = tokio::time::timeout(std::time::Duration::from_secs(5), wait)
            .await
            .map_err(|_| "Истекло время создания трея")?
            .map_err(|_| "Поток трея остановлен")??;
        Ok((tray, receiver))
    }
}
