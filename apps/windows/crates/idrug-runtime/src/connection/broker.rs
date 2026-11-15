//! Per-connection elevated broker. Typed TUN requests only; caller PID, image and
//! SID checked on the OS pipe. No imported JSON is ever executed elevated.
use super::{
    plan::{TunSpec, TUN_NAME},
    process::Process,
    ConnectionError, CoreBundle, Result,
};
use serde::{Deserialize, Serialize};
use std::{
    mem::{size_of, zeroed},
    os::windows::{ffi::OsStrExt, io::AsRawHandle, process::CommandExt},
    path::{Path, PathBuf},
    ptr::{null, null_mut},
    time::Duration,
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::windows::named_pipe::{ClientOptions, NamedPipeServer, ServerOptions},
};
use windows_sys::Win32::{
    Foundation::*,
    Security::{Authorization::*, *},
    System::{LibraryLoader::*, Pipes::*, Threading::*},
    UI::{Shell::*, WindowsAndMessaging::SW_HIDE},
};
const DEADLINE: Duration = Duration::from_secs(25);
const PREFIX: &str = r"\\.\pipe\iDRUG.TUN.";
#[derive(Serialize, Deserialize)]
#[serde(tag = "op", deny_unknown_fields)]
enum Command {
    Start { spec: Box<TunSpec> },
    Ping,
    Alive,
    Stop,
    Shutdown,
}
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Reply {
    ok: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    error: Option<ConnectionError>,
}
impl Reply {
    fn success() -> Self {
        Self {
            ok: true,
            error: None,
        }
    }
    fn from_result(result: &Result<()>) -> Self {
        Self {
            ok: result.is_ok(),
            error: result.as_ref().err().copied(),
        }
    }
    fn into_result(self) -> Result<()> {
        if self.ok {
            Ok(())
        } else {
            Err(self.error.unwrap_or(ConnectionError::Broker))
        }
    }
}
struct Handle(isize);
impl Drop for Handle {
    fn drop(&mut self) {
        unsafe {
            CloseHandle(self.0 as HANDLE);
        }
    }
}

#[derive(Clone)]
pub(super) struct Client {
    commands: tokio::sync::mpsc::Sender<(Command, tokio::sync::oneshot::Sender<Result<()>>)>,
}
impl Client {
    pub async fn warmup() -> Result<Self> {
        let mut random = [0; 16];
        getrandom::fill(&mut random).map_err(|_| ConnectionError::Random)?;
        let name = format!(
            "{PREFIX}{}",
            random
                .iter()
                .map(|v| format!("{v:02x}"))
                .collect::<String>()
        );
        let sid = process_sid(unsafe { GetCurrentProcess() })?;
        let mut pipe = private_pipe(&name, &sid)?;
        let exe = std::env::current_exe().map_err(|_| ConnectionError::Broker)?;
        let parameters = format!("--tun-broker {} {}", name, std::process::id());
        let process = tokio::task::spawn_blocking(move || launch(exe, parameters))
            .await
            .map_err(|_| ConnectionError::Broker)??;
        tokio::time::timeout(Duration::from_secs(60), pipe.connect())
            .await
            .map_err(|_| ConnectionError::Broker)?
            .map_err(|_| ConnectionError::Broker)?;
        let mut pid = 0;
        if unsafe { GetNamedPipeClientProcessId(pipe.as_raw_handle(), &mut pid) } == 0
            || pid != unsafe { GetProcessId(process.0 as HANDLE) }
        {
            return Err(ConnectionError::Broker);
        }
        verify_peer(pid, true)?;
        let ready: Reply = receive(&mut pipe).await?;
        ready.into_result()?;
        let (commands, mut rx) =
            tokio::sync::mpsc::channel::<(Command, tokio::sync::oneshot::Sender<Result<()>>)>(4);
        tokio::spawn(async move {
            let _owned_process = process;
            loop {
                let incoming = tokio::time::timeout(Duration::from_secs(5), rx.recv()).await;
                let (command, ack) = match incoming {
                    Ok(Some((c, a))) => (c, Some(a)),
                    Ok(None) => (Command::Shutdown, None),
                    Err(_) => (Command::Alive, None),
                };
                let stopping = matches!(command, Command::Shutdown);
                let delivery: Result<Reply> = async {
                    send(&mut pipe, &command).await?;
                    receive(&mut pipe).await
                }
                .await;
                let io_failed = delivery.is_err();
                let result = delivery.and_then(Reply::into_result);
                if let Some(ack) = ack {
                    let _ = ack.send(result);
                }
                // An application-level negative Ping/Start ACK is NOT a broken
                // pipe. Keep the owned broker for a confirmed retry or Stop.
                if io_failed || stopping {
                    break;
                }
            }
        });
        Ok(Self { commands })
    }
    pub async fn start(spec: TunSpec) -> Result<Self> {
        spec.document()?;
        let mut client = Self::warmup().await?;
        client.configure(spec).await?;
        Ok(client)
    }
    async fn request(&self, command: Command) -> Result<()> {
        let (tx, rx) = tokio::sync::oneshot::channel();
        self.commands
            .send((command, tx))
            .await
            .map_err(|_| ConnectionError::Process)?;
        rx.await.map_err(|_| ConnectionError::Process)?
    }
    pub async fn configure(&mut self, spec: TunSpec) -> Result<()> {
        self.request(Command::Start {
            spec: Box::new(spec),
        })
        .await
    }
    pub async fn ping(&mut self) -> Result<()> {
        self.request(Command::Ping).await
    }
    pub async fn stop(&mut self) -> Result<()> {
        self.request(Command::Stop).await
    }
}
/// The privileged process only acknowledges a tunnel after Windows reports
/// the expected live adapter and address. A running sing-box PID is insufficient.
async fn wait_tun_ready(core: &mut Process) -> Result<()> {
    let deadline = tokio::time::Instant::now() + Duration::from_secs(15);
    loop {
        if !core.alive()? {
            crate::diagnostics::event(
                "error",
                "broker",
                "sing_box_exited_during_wait_tun_ready",
                serde_json::json!({}),
            );
            return Err(ConnectionError::Process);
        }
        if super::windows_network::tun_ready().unwrap_or(false) {
            crate::diagnostics::event(
                "info",
                "broker",
                "tun_ready_confirmed",
                serde_json::json!({}),
            );
            return Ok(());
        }
        if tokio::time::Instant::now() >= deadline {
            let snap = super::windows_network::adapters_snapshot().ok();
            crate::diagnostics::event(
                "error",
                "broker",
                "tun_ready_timeout",
                serde_json::json!({"adapters": snap}),
            );
            return Err(ConnectionError::TunUnavailable);
        }
        tokio::time::sleep(Duration::from_millis(80)).await;
    }
}

/// Avoid acknowledging Stop while the old adapter still carries an address.
/// Never tear down other applications' VPN interfaces.
async fn wait_tun_stopped() -> Result<()> {
    let deadline = tokio::time::Instant::now() + Duration::from_secs(12);
    loop {
        let ready = super::windows_network::tun_ready().unwrap_or(false);
        let exists = super::windows_network::tun_exists().unwrap_or(false);
        if !ready && !exists {
            tokio::time::sleep(Duration::from_millis(120)).await;
            return Ok(());
        }
        if !ready && tokio::time::Instant::now() + Duration::from_secs(6) >= deadline {
            // Tunnel address is already released; allow starting new tunnel safely
            tokio::time::sleep(Duration::from_millis(150)).await;
            return Ok(());
        }
        if tokio::time::Instant::now() >= deadline {
            return Err(ConnectionError::Cleanup);
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
}

fn wide(s: &std::ffi::OsStr) -> Vec<u16> {
    s.encode_wide().chain(Some(0)).collect()
}
fn launch(exe: PathBuf, args: String) -> Result<Handle> {
    let file = wide(exe.as_os_str());
    let verb = wide(std::ffi::OsStr::new("runas"));
    let parameters = wide(std::ffi::OsStr::new(&args));
    let mut info: SHELLEXECUTEINFOW = unsafe { zeroed() };
    info.cbSize = size_of::<SHELLEXECUTEINFOW>() as u32;
    info.fMask = SEE_MASK_NOCLOSEPROCESS | SEE_MASK_NOASYNC;
    info.lpVerb = verb.as_ptr();
    info.lpFile = file.as_ptr();
    info.lpParameters = parameters.as_ptr();
    info.nShow = SW_HIDE;
    if unsafe { ShellExecuteExW(&mut info) } == 0 || info.hProcess.is_null() {
        return Err(ConnectionError::Broker);
    }
    Ok(Handle(info.hProcess as isize))
}
fn private_pipe(name: &str, sid: &str) -> Result<NamedPipeServer> {
    let descriptor = format!("D:P(A;;GA;;;SY)(A;;GA;;;{sid})")
        .encode_utf16()
        .chain(Some(0))
        .collect::<Vec<_>>();
    unsafe {
        let mut sd = null_mut();
        if ConvertStringSecurityDescriptorToSecurityDescriptorW(
            descriptor.as_ptr(),
            SDDL_REVISION_1,
            &mut sd,
            null_mut(),
        ) == 0
        {
            return Err(ConnectionError::Broker);
        }
        let mut sa = SECURITY_ATTRIBUTES {
            nLength: size_of::<SECURITY_ATTRIBUTES>() as u32,
            lpSecurityDescriptor: sd,
            bInheritHandle: 0,
        };
        let result = ServerOptions::new()
            .first_pipe_instance(true)
            .reject_remote_clients(true)
            .create_with_security_attributes_raw(
                name,
                (&mut sa as *mut SECURITY_ATTRIBUTES).cast(),
            );
        LocalFree(sd);
        result.map_err(|_| ConnectionError::Broker)
    }
}
fn process_sid(process: HANDLE) -> Result<String> {
    unsafe {
        let mut token = null_mut();
        if OpenProcessToken(process, TOKEN_QUERY, &mut token) == 0 {
            return Err(ConnectionError::Broker);
        }
        let token = Handle(token as isize);
        let mut length = 0;
        GetTokenInformation(token.0 as HANDLE, TokenUser, null_mut(), 0, &mut length);
        let mut bytes = vec![0usize; (length as usize).div_ceil(size_of::<usize>())];
        if GetTokenInformation(
            token.0 as HANDLE,
            TokenUser,
            bytes.as_mut_ptr().cast(),
            length,
            &mut length,
        ) == 0
        {
            return Err(ConnectionError::Broker);
        }
        let user = &*bytes.as_ptr().cast::<TOKEN_USER>();
        let mut sid = null_mut();
        if ConvertSidToStringSidW(user.User.Sid, &mut sid) == 0 {
            return Err(ConnectionError::Broker);
        }
        let mut n = 0;
        while *sid.add(n) != 0 {
            n += 1;
        }
        let result = String::from_utf16_lossy(std::slice::from_raw_parts(sid, n));
        LocalFree(sid.cast());
        Ok(result)
    }
}
fn is_current_process_elevated() -> bool {
    unsafe {
        let mut token = null_mut();
        if OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &mut token) == 0 {
            return false;
        }
        let token = Handle(token as isize);
        let mut e: TOKEN_ELEVATION = zeroed();
        let mut n = 0;
        GetTokenInformation(
            token.0 as HANDLE,
            TokenElevation,
            (&mut e as *mut TOKEN_ELEVATION).cast(),
            size_of::<TOKEN_ELEVATION>() as u32,
            &mut n,
        ) != 0
            && e.TokenIsElevated != 0
    }
}
fn verify_peer(pid: u32, elevated: bool) -> Result<Handle> {
    unsafe {
        let h = OpenProcess(
            PROCESS_QUERY_LIMITED_INFORMATION | PROCESS_SYNCHRONIZE,
            0,
            pid,
        );
        if h.is_null() {
            return Err(ConnectionError::Broker);
        }
        let process = Handle(h as isize);
        if process_sid(h)? != process_sid(GetCurrentProcess())? {
            return Err(ConnectionError::Broker);
        }
        let mut buf = vec![0; 32768];
        let mut n = buf.len() as u32;
        if QueryFullProcessImageNameW(h, 0, buf.as_mut_ptr(), &mut n) == 0 {
            return Err(ConnectionError::Broker);
        }
        let peer = PathBuf::from(String::from_utf16_lossy(&buf[..n as usize]));
        if peer.canonicalize().ok()
            != std::env::current_exe()
                .ok()
                .and_then(|p| p.canonicalize().ok())
        {
            return Err(ConnectionError::Broker);
        }
        if elevated {
            let mut token = null_mut();
            if OpenProcessToken(h, TOKEN_QUERY, &mut token) == 0 {
                return Err(ConnectionError::Broker);
            }
            let token = Handle(token as isize);
            let mut e: TOKEN_ELEVATION = zeroed();
            let mut n = 0;
            if GetTokenInformation(
                token.0 as HANDLE,
                TokenElevation,
                (&mut e as *mut TOKEN_ELEVATION).cast(),
                size_of::<TOKEN_ELEVATION>() as u32,
                &mut n,
            ) == 0
                || e.TokenIsElevated == 0
            {
                return Err(ConnectionError::Broker);
            }
        }
        Ok(process)
    }
}
async fn send<S: AsyncWriteExt + Unpin, T: Serialize>(stream: &mut S, value: &T) -> Result<()> {
    let b =
        zeroize::Zeroizing::new(serde_json::to_vec(value).map_err(|_| ConnectionError::Broker)?);
    if b.len() > 16 * 1024 * 1024 {
        return Err(ConnectionError::Broker);
    }
    tokio::time::timeout(DEADLINE, async {
        stream.write_u32(b.len() as u32).await?;
        stream.write_all(&b).await?;
        stream.flush().await
    })
    .await
    .map_err(|_| ConnectionError::Broker)?
    .map_err(|_| ConnectionError::Broker)
}
async fn receive<S: AsyncReadExt + Unpin, T: serde::de::DeserializeOwned>(
    stream: &mut S,
) -> Result<T> {
    tokio::time::timeout(DEADLINE, async {
        let n = stream
            .read_u32()
            .await
            .map_err(|_| ConnectionError::Broker)?;
        if n == 0 || n > 16 * 1024 * 1024 {
            return Err(ConnectionError::Broker);
        }
        let mut b = zeroize::Zeroizing::new(vec![0; n as usize]);
        stream
            .read_exact(&mut b)
            .await
            .map_err(|_| ConnectionError::Broker)?;
        serde_json::from_slice(&b).map_err(|_| ConnectionError::Broker)
    })
    .await
    .map_err(|_| ConnectionError::Broker)?
}

fn ensure_firewall_rule(program: &Path) {
    let Some(prog_str) = program.to_str() else {
        return;
    };
    let clean = prog_str.strip_prefix(r"\\?\").unwrap_or(prog_str);
    let rule_name = format!(
        "iDRUG Connections ({})",
        program
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or("core")
    );
    let _ = std::process::Command::new("netsh.exe")
        .args([
            "advfirewall",
            "firewall",
            "delete",
            "rule",
            &format!("name={rule_name}"),
            &format!("program={clean}"),
        ])
        .creation_flags(CREATE_NO_WINDOW)
        .status();
    for dir in ["in", "out"] {
        let _ = std::process::Command::new("netsh.exe")
            .args([
                "advfirewall",
                "firewall",
                "add",
                "rule",
                &format!("name={rule_name}"),
                &format!("dir={dir}"),
                "action=allow",
                &format!("program={clean}"),
                "enable=yes",
                "profile=any",
            ])
            .creation_flags(CREATE_NO_WINDOW)
            .status();
    }
}

/// Pre-loads `wintun.dll` and briefly creates/closes the adapter when idle so
/// Windows PnP Device Manager registers the signed `wintun.sys` kernel driver
/// during installation or startup rather than stalling on the first Connect.
fn preinstall_wintun_driver(wintun_dll: &Path) {
    if super::windows_network::tun_exists().unwrap_or(false) {
        return;
    }
    unsafe {
        let dll = wide(wintun_dll.as_os_str());
        let module = LoadLibraryExW(dll.as_ptr(), null_mut(), LOAD_WITH_ALTERED_SEARCH_PATH);
        if module.is_null() {
            return;
        }
        type CreateAdapterFn =
            unsafe extern "system" fn(*const u16, *const u16, *const u128) -> isize;
        type CloseAdapterFn = unsafe extern "system" fn(isize);
        let create_fn = GetProcAddress(module, b"WintunCreateAdapter\0".as_ptr());
        let close_fn = GetProcAddress(module, b"WintunCloseAdapter\0".as_ptr());
        if let (Some(create_raw), Some(close_raw)) = (create_fn, close_fn) {
            let create_adapter: CreateAdapterFn = std::mem::transmute(create_raw);
            let close_adapter: CloseAdapterFn = std::mem::transmute(close_raw);
            let name = wide(std::ffi::OsStr::new(TUN_NAME));
            let pool = wide(std::ffi::OsStr::new("Wintun"));
            let adapter = create_adapter(name.as_ptr(), pool.as_ptr(), null());
            if adapter != 0 {
                close_adapter(adapter);
            }
        }
        FreeLibrary(module);
    }
}

fn prewarm_privileged_environment(source_bundle: &CoreBundle) -> Result<CoreBundle> {
    let protected = super::privileged_storage::prestage(source_bundle)?;
    for name in ["sing-box.exe", "xray.exe", "idrug-probe.exe"] {
        ensure_firewall_rule(&protected.path(name));
        ensure_firewall_rule(&source_bundle.path(name));
    }
    if let Ok(exe) = std::env::current_exe() {
        ensure_firewall_rule(&exe);
        if let Some(parent) = exe.parent() {
            ensure_firewall_rule(&parent.join("idrug-desktop.exe"));
            ensure_firewall_rule(&parent.join("idrug-runtime.exe"));
        }
    }
    preinstall_wintun_driver(&protected.path("wintun.dll"));
    Ok(protected)
}

pub fn install_setup() -> Result<()> {
    let bundle = CoreBundle::discover()?;
    bundle.verify()?;
    if is_current_process_elevated() {
        let _ = prewarm_privileged_environment(&bundle)?;
        return Ok(());
    }
    let exe = std::env::current_exe().map_err(|_| ConnectionError::Broker)?;
    if let Ok(handle) = launch(exe, "--install-setup-elevated".into()) {
        unsafe {
            WaitForSingleObject(handle.0 as HANDLE, 30_000);
        }
    }
    Ok(())
}

pub(super) fn entry() -> Option<std::process::ExitCode> {
    let args = std::env::args().collect::<Vec<_>>();
    if args.get(1).map(String::as_str) == Some("--install-setup-elevated") {
        let ok = CoreBundle::discover()
            .and_then(|b| {
                b.verify()?;
                prewarm_privileged_environment(&b)
            })
            .is_ok();
        return Some(if ok {
            std::process::ExitCode::SUCCESS
        } else {
            std::process::ExitCode::FAILURE
        });
    }
    if args.get(1).map(String::as_str) != Some("--tun-broker") {
        return None;
    }
    let run = || -> Result<()> {
        if args.len() != 4 || !args[2].starts_with(PREFIX) || args[2].len() != PREFIX.len() + 32 {
            return Err(ConnectionError::Broker);
        }
        let pid = args[3]
            .parse::<u32>()
            .map_err(|_| ConnectionError::Broker)?;
        let parent = verify_peer(pid, false)?;
        verify_peer(std::process::id(), true)?;
        if let Some(appdata) = std::env::var_os("APPDATA") {
            let root = std::path::PathBuf::from(appdata).join("idrug-connections-rust");
            let _ = std::fs::create_dir_all(&root);
            crate::diagnostics::init(&root);
        } else if let Ok(bundle) = CoreBundle::discover() {
            crate::diagnostics::init(&bundle.root.join("diagnostics"));
        }
        let runtime = tokio::runtime::Builder::new_multi_thread()
            .enable_all()
            .build()
            .map_err(|_| ConnectionError::Broker)?;
        runtime.block_on(serve(&args[2], pid, parent))
    };
    Some(if run().is_ok() {
        std::process::ExitCode::SUCCESS
    } else {
        std::process::ExitCode::FAILURE
    })
}
struct GlobalLock(Handle);
impl GlobalLock {
    fn acquire() -> Result<Self> {
        unsafe {
            let name = wide(std::ffi::OsStr::new("Global\\iDRUG.Connections.TUN.v1"));
            let h = CreateMutexW(null(), 0, name.as_ptr());
            if h.is_null() {
                return Err(ConnectionError::Busy);
            }
            let handle = Handle(h as isize);
            let r = WaitForSingleObject(h, 0);
            if r != WAIT_OBJECT_0 && r != WAIT_ABANDONED {
                return Err(ConnectionError::Busy);
            }
            Ok(Self(handle))
        }
    }
}
impl Drop for GlobalLock {
    fn drop(&mut self) {
        unsafe {
            ReleaseMutex(self.0 .0 as HANDLE);
        }
    }
}
async fn serve(name: &str, parent_pid: u32, parent: Handle) -> Result<()> {
    let mut pipe = ClientOptions::new()
        .open(name)
        .map_err(|_| ConnectionError::Broker)?;
    let mut server = 0;
    if unsafe { GetNamedPipeServerProcessId(pipe.as_raw_handle(), &mut server) } == 0
        || server != parent_pid
    {
        return Err(ConnectionError::Broker);
    }
    let lock = GlobalLock::acquire();
    if let Err(error) = &lock {
        let _ = send(&mut pipe, &Reply::from_result(&Err(*error))).await;
    }
    let _lock = lock?;
    // Verify privileged binaries and pre-stage ProgramData + firewall rules
    // before acknowledging broker readiness so Connect is instantaneous.
    let bundle = CoreBundle::discover().and_then(|bundle| {
        bundle.verify()?;
        let _ = prewarm_privileged_environment(&bundle);
        Ok(bundle)
    });
    if let Err(error) = &bundle {
        let _ = send(&mut pipe, &Reply::from_result(&Err(*error))).await;
    }
    let source_bundle = bundle?;
    send(&mut pipe, &Reply::success()).await?;
    let mut active: Option<(super::bundle::WorkDir, Process)> = None;
    let result = loop {
        if unsafe { WaitForSingleObject(parent.0 as HANDLE, 0) } != WAIT_TIMEOUT {
            break Err(ConnectionError::Cancelled);
        }
        match receive::<_, Command>(&mut pipe).await {
            Ok(Command::Start { spec }) => {
                let start = async {
                    if let Some((work, mut process)) = active.take() {
                        process.stop().await.map_err(|_| ConnectionError::Cleanup)?;
                        wait_tun_stopped().await?;
                        drop(process);
                        drop(work);
                    }
                    if legacy_active().await? {
                        return Err(ConnectionError::Busy);
                    }
                    // Reject a stale live adapter from an earlier crashed owner.
                    // Otherwise an old TUN could be mistaken for this new launch.
                    wait_tun_stopped().await?;
                    let document = spec.document()?;
                    let (work, bundle, path) =
                        super::privileged_storage::stage(&source_bundle, &document)?;
                    let config = path.to_str().ok_or(ConnectionError::Storage)?;
                    let exe = bundle.path("sing-box.exe");
                    let mut tun = Process::spawn(&exe, &["run", "-c", config], &bundle.root)?;
                    if let Err(start_error) = wait_tun_ready(&mut tun).await {
                        let cleanup = tun.stop().await;
                        if cleanup.is_err() || wait_tun_stopped().await.is_err() {
                            return Err(ConnectionError::Cleanup);
                        }
                        return Err(start_error);
                    }
                    active = Some((work, tun));
                    Ok(())
                }
                .await;
                if send(&mut pipe, &Reply::from_result(&start)).await.is_err() {
                    break Err(ConnectionError::Broker);
                }
                if start == Err(ConnectionError::Cleanup) {
                    break start;
                }
            }
            Ok(Command::Ping) => {
                let ok = active
                    .as_mut()
                    .is_some_and(|(_, p)| p.alive().unwrap_or(false))
                    && super::windows_network::tun_ready().unwrap_or(false);
                let health: Result<()> = if ok {
                    Ok(())
                } else {
                    Err(ConnectionError::TunUnavailable)
                };
                if send(&mut pipe, &Reply::from_result(&health)).await.is_err() {
                    break Err(ConnectionError::Broker);
                }
            }
            Ok(Command::Alive) => {
                if send(&mut pipe, &Reply::success()).await.is_err() {
                    break Err(ConnectionError::Broker);
                }
            }
            Ok(Command::Stop) => {
                let result = if let Some((work, mut process)) = active.take() {
                    let stopped = process.stop().await;
                    let result = if stopped.is_ok() {
                        wait_tun_stopped().await
                    } else {
                        Err(ConnectionError::Cleanup)
                    };
                    drop(process);
                    drop(work);
                    result
                } else {
                    wait_tun_stopped().await
                };
                let _ = send(&mut pipe, &Reply::from_result(&result)).await;
                if result.is_err() {
                    break result;
                }
            }
            Ok(Command::Shutdown) => {
                break Ok(());
            }
            _ => break Err(ConnectionError::Broker),
        }
    };
    let cleanup = if let Some((work, mut process)) = active.take() {
        let r = process.stop().await;
        drop(process);
        drop(work);
        r
    } else {
        Ok(())
    };
    cleanup.and(result)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ipc_preserves_tun_failure_instead_of_generic_uac_error() {
        let value = Reply::from_result(&Err(ConnectionError::TunUnavailable));
        let wire = serde_json::to_vec(&value).unwrap();
        let decoded: Reply = serde_json::from_slice(&wire).unwrap();
        assert_eq!(decoded.into_result(), Err(ConnectionError::TunUnavailable));
        assert!(Reply::success().into_result().is_ok());
    }
}

async fn legacy_active() -> Result<bool> {
    let adapters = super::windows_network::adapters_snapshot()?;
    Ok(adapters.iter().any(|a| {
        a.up && [
            "iDRUG Connections VPN",
            "iDRUG Connections Gaming",
            "iDRUG Connections Amnezia",
        ]
        .contains(&a.name.as_str())
    }))
}
