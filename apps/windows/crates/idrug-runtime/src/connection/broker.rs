//! Per-connection elevated broker. Typed TUN requests only; caller PID, image and
//! SID checked on the OS pipe. No imported JSON is ever executed elevated.
use super::{plan::TunSpec, process::Process, ConnectionError, CoreBundle, Result};
use serde::{Deserialize, Serialize};
use std::{
    mem::{size_of, zeroed},
    os::windows::{ffi::OsStrExt, io::AsRawHandle},
    path::PathBuf,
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
    System::{Pipes::*, Threading::*},
    UI::{Shell::*, WindowsAndMessaging::SW_HIDE},
};
pub(super) fn already_elevated() -> bool {
    unsafe { IsUserAnAdmin() != 0 }
}
const DEADLINE: Duration = Duration::from_secs(25);
const PREFIX: &str = r"\\.\pipe\iDRUG.TUN.";
#[derive(Serialize, Deserialize)]
#[serde(tag = "op", deny_unknown_fields)]
enum Command {
    PrepareAdapter,
    Start { spec: Box<TunSpec> },
    Ping,
    StartupPing,
    Alive,
    Stop { reuse_adapter: bool },
    Shutdown,
}
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Reply {
    ok: bool,
    #[serde(default)]
    tun_signal: u8,
    #[serde(skip_serializing_if = "Option::is_none", default)]
    setup: Option<CorePreparation>,
    #[serde(skip_serializing_if = "Option::is_none", default)]
    start: Option<TunStartTiming>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    split: Option<SplitStats>,
}
#[derive(Serialize, Deserialize)]
struct SplitStats {
    wfp_drop_recorded: Option<bool>,
    wfp_query_error: Option<u32>,
    tcp_syn_seen: u64,
    tcp_syn_injected: u64,
    tcp_syn_ack_seen: u64,
    tcp_syn_ack_injected: u64,
    tcp_return_rst: u64,
    tcp_rewrite_failed: u64,
    tcp_injection_failed: u64,
    tcp_syn_checksum_repaired: u64,
    tcp_accept_errors: u64,
    tcp_accept_last_error: u64,
    received_bytes: u64,
    other_source_packets: u64,
    accepted_tcp: u64,
    no_windows_owner_tcp: u64,
    direct_bytes: u64,
    proxy_bytes: u64,
    dropped: u64,
    direct_dial_failed: u64,
    proxy_dial_failed: u64,
}
impl SplitStats {
    fn capture() -> Self {
        use std::sync::atomic::Ordering::Relaxed;
        use zeltun::ffi::*;
        Self {
            wfp_drop_recorded: None,
            wfp_query_error: None,
            tcp_syn_seen: TCP_SYN_SEEN.load(Relaxed),
            tcp_syn_injected: TCP_SYN_INJECTED.load(Relaxed),
            tcp_syn_ack_seen: TCP_SYN_ACK_SEEN.load(Relaxed),
            tcp_syn_ack_injected: TCP_SYN_ACK_INJECTED.load(Relaxed),
            tcp_return_rst: TCP_RETURN_RST.load(Relaxed),
            tcp_rewrite_failed: TCP_REWRITE_FAILED.load(Relaxed),
            tcp_injection_failed: TCP_INJECTION_FAILED.load(Relaxed),
            tcp_syn_checksum_repaired: TCP_SYN_CHECKSUM_REPAIRED.load(Relaxed),
            tcp_accept_errors: TCP_ACCEPT_ERRORS.load(Relaxed),
            tcp_accept_last_error: TCP_ACCEPT_LAST_ERROR.load(Relaxed),
            received_bytes: RX_BYTES.load(Relaxed),
            other_source_packets: OTHER_SOURCE_PACKETS.load(Relaxed),
            accepted_tcp: TCP_ACCEPTED.load(Relaxed),
            no_windows_owner_tcp: TCP_OWNER_ABSENT.load(Relaxed),
            direct_bytes: DIRECT_BYTES.load(Relaxed),
            proxy_bytes: PROXY_BYTES.load(Relaxed),
            dropped: DROPPED_PKTS.load(Relaxed),
            direct_dial_failed: TCP_DIRECT_DIAL_FAILED.load(Relaxed),
            proxy_dial_failed: TCP_PROXY_DIAL_FAILED.load(Relaxed),
        }
    }
}
#[derive(Serialize, Deserialize)]
struct CorePreparation {
    elapsed_ms: u64,
    reused: bool,
}
#[derive(Default, Serialize, Deserialize)]
struct TunStartTiming {
    #[serde(default)]
    split_mode: Option<super::plan::SplitMode>,
    stage_config_ms: u64,
    spawn_ms: u64,
    #[serde(default)]
    failure: Option<StartFailure>,
    #[serde(default)]
    adapter_error: Option<AdapterError>,
}
#[derive(Serialize, Deserialize)]
struct AdapterError {
    stage: AdapterStage,
    windows_code: i32,
}
#[derive(Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
enum AdapterStage {
    Create,
    Ipv4Interface,
    SplitService,
    SplitDriverLoad,
    SplitDeviceOpen,
    SplitDriverIoctl,
    SplitDriverState,
    SplitAppFilter,
    SplitProcessList,
}
impl AdapterError {
    fn from_error(e: ConnectionError) -> Option<Self> {
        let ConnectionError::WindowsStartup(name, windows_code) = e else {
            return None;
        };
        let stage = match name {
            "WintunCreateAdapter" => AdapterStage::Create,
            "GetIpInterfaceEntry" => AdapterStage::Ipv4Interface,
            "split_service" | "split_service_config" => AdapterStage::SplitService,
            "split_driver_load" => AdapterStage::SplitDriverLoad,
            "split_device_open" => AdapterStage::SplitDeviceOpen,
            "split_driver_ioctl" => AdapterStage::SplitDriverIoctl,
            "split_driver_state" => AdapterStage::SplitDriverState,
            "split_app_filter" => AdapterStage::SplitAppFilter,
            "split_process_list" => AdapterStage::SplitProcessList,
            _ => return None,
        };
        Some(Self {
            stage,
            windows_code,
        })
    }
}
#[derive(Serialize, Deserialize, Clone, Copy)]
#[serde(rename_all = "snake_case")]
enum StartFailure {
    SplitDriverIntegrity,
    SplitServiceIntegrity,
    SplitAppUnavailable,
    SplitAppAmbiguous,
    Busy,
    Policy,
    Config,
    Storage,
    Integrity,
    Tunnel,
    Process,
    Cleanup,
}
impl StartFailure {
    fn from_error(error: ConnectionError) -> Self {
        match error {
            ConnectionError::SplitAppUnavailable => Self::SplitAppUnavailable,
            ConnectionError::SplitAppAmbiguous => Self::SplitAppAmbiguous,
            ConnectionError::Busy => Self::Busy,
            ConnectionError::Policy => Self::Policy,
            ConnectionError::Config | ConnectionError::NativeConfig => Self::Config,
            ConnectionError::Storage => Self::Storage,
            ConnectionError::Integrity => Self::Integrity,
            ConnectionError::SplitDriverIntegrity => Self::SplitDriverIntegrity,
            ConnectionError::SplitServiceIntegrity => Self::SplitServiceIntegrity,
            ConnectionError::Cleanup => Self::Cleanup,
            ConnectionError::Process | ConnectionError::WindowsStartup(_, _) => Self::Process,
            _ => Self::Tunnel,
        }
    }
    fn error(self) -> ConnectionError {
        match self {
            Self::SplitAppUnavailable => ConnectionError::SplitAppUnavailable,
            Self::SplitAppAmbiguous => ConnectionError::SplitAppAmbiguous,
            Self::Busy => ConnectionError::Busy,
            Self::Policy => ConnectionError::Policy,
            Self::Config => ConnectionError::NativeConfig,
            Self::Storage => ConnectionError::Storage,
            Self::Integrity => ConnectionError::Integrity,
            Self::SplitDriverIntegrity => ConnectionError::SplitDriverIntegrity,
            Self::SplitServiceIntegrity => ConnectionError::SplitServiceIntegrity,
            Self::Tunnel => ConnectionError::TunUnavailable,
            Self::Process => ConnectionError::Process,
            Self::Cleanup => ConnectionError::Cleanup,
        }
    }
}
impl Reply {
    fn simple(ok: bool) -> Self {
        Self {
            ok,
            tun_signal: 0,
            setup: None,
            start: None,
            split: None,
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
    process: std::sync::Arc<Handle>,
    commands: tokio::sync::mpsc::Sender<(Command, tokio::sync::oneshot::Sender<Result<()>>)>,
}
impl Client {
    async fn open() -> Result<Self> {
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
        // A Windows elevation dialog can outlive the click that requested it.
        // Do not block the Tokio shutdown pool while the user is deciding.
        // At most one ShellExecuteEx call can be outstanding. Cancellation
        // drops our private pipe before any Configure/Start command is sent.
        static ELEVATION: tokio::sync::Semaphore = tokio::sync::Semaphore::const_new(1);
        let permit = ELEVATION
            .acquire()
            .await
            .map_err(|_| ConnectionError::Broker)?;
        let (ready, launched) = tokio::sync::oneshot::channel();
        std::thread::Builder::new()
            .name("iDRUG elevation".into())
            .spawn(move || {
                let _permit = permit;
                if !ready.is_closed() {
                    let _ = ready.send(launch(exe, parameters));
                }
            })
            .map_err(|_| ConnectionError::Broker)?;
        let process = launched.await.map_err(|_| ConnectionError::Broker)??;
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
        if let Some(timing) = ready.setup {
            crate::diagnostics::event(
                "info",
                "connection",
                "broker_core_preparation",
                serde_json::json!({"elapsed_ms":timing.elapsed_ms,"reused":timing.reused}),
            );
        }
        if !ready.ok {
            return Err(ConnectionError::Broker);
        }
        let (commands, mut rx) =
            tokio::sync::mpsc::channel::<(Command, tokio::sync::oneshot::Sender<Result<()>>)>(4);
        let process = std::sync::Arc::new(process);
        tokio::spawn(async move {
            let mut last_signal = 0;
            loop {
                let incoming = tokio::time::timeout(Duration::from_secs(5), rx.recv()).await;
                let (command, ack) = match incoming {
                    Ok(Some((c, a))) => (c, Some(a)),
                    Ok(None) => (Command::Shutdown, None),
                    Err(_) => (Command::Alive, None),
                };
                let stopping = matches!(command, Command::Shutdown);
                let result = async {
                    send(&mut pipe, &command).await?;
                    let reply: Reply = receive(&mut pipe).await?;
                    if let Some(sample) = &reply.split {
                        crate::diagnostics::event("info","connection","split_traffic",serde_json::json!(sample));
                    }
                    if reply.tun_signal != last_signal {
                        last_signal = reply.tun_signal;
                        if last_signal != 0 {
                            let operation = ["interface", "routes", "addresses", "mtu_metric", "dns"]
                                .get(usize::from(last_signal & 7)).unwrap_or(&"interface");
                            crate::diagnostics::event("warn", "connection", "tun_interface_retry",
                                serde_json::json!({"attempt":last_signal >> 3, "operation":operation}));
                        }
                    }
                    if matches!(command, Command::StartupPing) && reply.tun_signal >> 3 >= 2 {
                        return Ok(Err(ConnectionError::TunInterfaceRetry));
                    }
                    let failure = reply.start.as_ref().and_then(|t| t.failure);
                    if let Some(timing)=reply.start {
                        crate::diagnostics::event("info","connection","broker_tun_start",serde_json::json!({"split_mode": timing.split_mode,"stage_config_ms":timing.stage_config_ms,"spawn_ms":timing.spawn_ms,"ok":reply.ok,"failure":failure,"adapter_error":timing.adapter_error}));
                    }
                    Ok::<_, ConnectionError>(if reply.ok { Ok(()) } else { Err(failure.map_or(ConnectionError::Process, StartFailure::error)) })
                }
                .await;
                // A negative Ping means the child exited. The broker is still
                // reachable and must accept Stop and a subsequent Start.
                let failed = result.is_err();
                if let Some(ack) = ack {
                    let _ = ack.send(result.and_then(|outcome| outcome));
                }
                if failed || stopping {
                    break;
                }
            }
        });
        Ok(Self { commands, process })
    }
    pub fn available(&self) -> bool {
        !self.commands.is_closed()
            && unsafe { WaitForSingleObject(self.process.0 as HANDLE, 0) } == WAIT_TIMEOUT
    }
    pub async fn prepare(existing: Option<Self>, prepare_adapter: bool) -> Result<Self> {
        let client = match existing.filter(Self::available) {
            Some(client) => client,
            None => Self::open().await?,
        };
        if prepare_adapter {
            super::probe::measured(
                "adapter_ipv4_ready",
                client.request(Command::PrepareAdapter),
            )
            .await?;
        }
        Ok(client)
    }
    async fn request(&self, command: Command) -> Result<()> {
        let (tx, rx) = tokio::sync::oneshot::channel();
        self.commands
            .send((command, tx))
            .await
            .map_err(|_| ConnectionError::Broker)?;
        rx.await.map_err(|_| ConnectionError::Broker)?
    }
    pub async fn configure(&mut self, spec: TunSpec) -> Result<()> {
        self.request(Command::Start {
            spec: Box::new(spec),
        })
        .await
    }
    pub async fn startup_ping(&mut self, first_attempt: bool) -> Result<()> {
        self.request(if first_attempt {
            Command::StartupPing
        } else {
            Command::Ping
        })
        .await
    }
    pub async fn ping(&mut self) -> Result<()> {
        self.request(Command::Ping).await
    }
    pub async fn stop(&mut self, reuse_adapter: bool) -> Result<()> {
        let result = self.request(Command::Stop { reuse_adapter }).await;
        if result.is_ok() {
            return Ok(());
        }
        self.wait_for_release().await
    }

    /// Final exit also releases a cached passive adapter and its broker.
    pub(super) async fn shutdown(&self) -> Result<()> {
        if self.request(Command::Shutdown).await.is_ok() {
            return Ok(());
        }
        self.wait_for_release().await
    }

    async fn wait_for_release(&self) -> Result<()> {
        // A missing reply or a failed stop may be followed by a broker exit.
        // Never start a second owner while our authenticated helper is alive.
        let process = self.process.0;
        let deadline = tokio::time::Instant::now() + Duration::from_secs(8);
        loop {
            match unsafe { WaitForSingleObject(process as HANDLE, 0) } {
                WAIT_OBJECT_0 => break,
                WAIT_TIMEOUT if tokio::time::Instant::now() < deadline => {}
                _ => return Err(ConnectionError::Cleanup),
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        let mut code = 1;
        if unsafe { GetExitCodeProcess(process as HANDLE, &mut code) } == 0 {
            return Err(ConnectionError::Cleanup);
        }
        // A nonzero code alone is not proof of residual routes. Require a
        // stable readback after the dynamic filters and job have been released.
        super::windows_network::wait_for_route_release().await?;
        if code != 0 {
            tokio::time::sleep(Duration::from_millis(120)).await;
            super::windows_network::wait_for_route_release().await?;
            crate::diagnostics::event(
                "warn",
                "connection",
                "broker_exit_routes_released",
                serde_json::json!({"exit_code":code}),
            );
        }
        Ok(())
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
        let peer = peer.canonicalize().map_err(|_| ConnectionError::Broker)?;
        let expected = std::env::current_exe()
            .and_then(|p| p.canonicalize())
            .map_err(|_| ConnectionError::Broker)?;
        if peer != expected {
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
    tokio::time::timeout(DEADLINE, super::broker_frame::next(stream, DEADLINE))
        .await
        .map_err(|_| ConnectionError::Broker)?
}

pub(super) fn entry() -> Option<std::process::ExitCode> {
    let args = std::env::args().collect::<Vec<_>>();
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
        let runtime = crate::control_runtime().map_err(|_| ConnectionError::Broker)?;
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
/// A dynamic WFP session owns the block until full-tunnel teardown or broker exit.
struct Ipv6Guard(usize);
impl Drop for Ipv6Guard {
    fn drop(&mut self) {
        unsafe {
            windows_sys::Win32::NetworkManagement::WindowsFilteringPlatform::FwpmEngineClose0(
                self.0 as HANDLE,
            );
        }
    }
}
impl Ipv6Guard {
    fn open() -> Result<Self> {
        Self::install(true)
    }
    fn install(commit: bool) -> Result<Self> {
        use windows_sys::Win32::{
            NetworkManagement::WindowsFilteringPlatform::*, System::Rpc::RPC_C_AUTHN_WINNT,
        };
        let session = FWPM_SESSION0 {
            flags: FWPM_SESSION_FLAG_DYNAMIC,
            ..Default::default()
        };
        let mut handle = std::ptr::null_mut();
        let mut label: Vec<u16> = "iDrug tunnel IPv4 only"
            .encode_utf16()
            .chain(Some(0))
            .collect();
        let mut loopback = FWP_BYTE_ARRAY16 {
            byteArray16: std::net::Ipv6Addr::LOCALHOST.octets(),
        };
        let mut condition = FWPM_FILTER_CONDITION0 {
            fieldKey: FWPM_CONDITION_IP_REMOTE_ADDRESS,
            matchType: FWP_MATCH_NOT_EQUAL,
            conditionValue: FWP_CONDITION_VALUE0 {
                r#type: FWP_BYTE_ARRAY16_TYPE,
                Anonymous: FWP_CONDITION_VALUE0_0 {
                    byteArray16: &mut loopback,
                },
            },
        };
        let mut filter = FWPM_FILTER0 {
            layerKey: FWPM_LAYER_OUTBOUND_IPPACKET_V6,
            subLayerKey: FWPM_SUBLAYER_UNIVERSAL,
            numFilterConditions: 1,
            filterCondition: &mut condition,
            ..Default::default()
        };
        filter.displayData.name = label.as_mut_ptr();
        filter.action.r#type = FWP_ACTION_BLOCK;
        let check = |status| {
            if status == 0 {
                Ok(())
            } else {
                crate::diagnostics::event(
                    "error",
                    "connection",
                    "ipv6_guard_failed",
                    serde_json::json!({"windows_status":status}),
                );
                Err(ConnectionError::TunUnavailable)
            }
        };
        unsafe {
            check(FwpmEngineOpen0(
                std::ptr::null(),
                RPC_C_AUTHN_WINNT,
                std::ptr::null(),
                &session,
                &mut handle,
            ))?;
            let guard = Self(handle as usize);
            check(FwpmTransactionBegin0(handle, 0))?;
            for layer in [
                FWPM_LAYER_ALE_AUTH_CONNECT_V6,
                FWPM_LAYER_OUTBOUND_IPPACKET_V6,
            ] {
                filter.layerKey = layer;
                check(FwpmFilterAdd0(
                    handle,
                    &filter,
                    std::ptr::null_mut(),
                    std::ptr::null_mut(),
                ))?;
            }
            check(if commit {
                FwpmTransactionCommit0(handle)
            } else {
                FwpmTransactionAbort0(handle)
            })?;
            Ok(guard)
        }
    }
}
#[cfg(test)]
#[test]
#[ignore = "requires elevated Windows and Base Filtering Engine"]
fn validate_full_tunnel_filters_without_activating_them() {
    drop(Ipv6Guard::install(false).unwrap());
}

const SPLIT_GATEWAY: &str = "198.18.0.2";
mod physical;

pub(super) fn resolve_applications(apps: &[String]) -> Result<Vec<String>> {
    physical::resolve_applications(apps)
}
enum ActiveTun {
    Xray(
        super::bundle::WorkDir,
        Process,
        Ipv6Guard,
        super::tun_adapter::AdapterLease,
    ),
    Zeltun(
        Option<Ipv6Guard>,
        Option<physical::Binding>,
        super::tun_adapter::AdapterLease,
    ),
}
impl ActiveTun {
    async fn stop(self) -> Result<()> {
        self.stop_for_reuse(false).await.map(drop)
    }
    async fn stop_for_reuse(
        self,
        retain: bool,
    ) -> Result<Option<super::tun_adapter::AdapterLease>> {
        match self {
            Self::Xray(work, mut process, _guard, adapter) => {
                let result = process.stop().await;
                drop(process);
                drop(work);
                result?;
                let routes = [
                    (std::net::Ipv4Addr::UNSPECIFIED, 1),
                    (std::net::Ipv4Addr::new(128, 0, 0, 0), 1),
                ];
                if retain
                    && adapter.clear_ipv4(
                        super::plan::TUN_V4
                            .parse()
                            .map_err(|_| ConnectionError::Policy)?,
                        &routes,
                    )
                {
                    Ok(Some(adapter))
                } else {
                    Ok(None)
                }
            }
            Self::Zeltun(_guard, _binding, adapter) => {
                let stopped = zeltun::ffi::zeltun_stop();
                *zeltun::relay::AUTH
                    .lock()
                    .unwrap_or_else(|e| e.into_inner()) = None;
                drop(adapter);
                if stopped != 0 {
                    return Err(ConnectionError::Cleanup);
                }
                Ok(None)
            }
        }
    }
    fn alive(&mut self) -> bool {
        match self {
            Self::Xray(_, process, _, _) => process.alive().unwrap_or(false),
            Self::Zeltun(_, binding, _) => {
                zeltun::ffi::healthy() && binding.as_ref().is_none_or(|b| b.check_state().is_ok())
            }
        }
    }
}
fn start_split(
    spec: &TunSpec,
    bundle: &CoreBundle,
    adapter: super::tun_adapter::AdapterLease,
) -> Result<ActiveTun> {
    use super::plan::{SplitMode, TUN_NAME, TUN_V4};
    use std::ffi::CString;
    use zeltun::ffi::*;
    let c = |s: &str| CString::new(s).map_err(|_| ConnectionError::Policy);
    let mode = match spec.policy.split_mode {
        SplitMode::Only => 1,
        SplitMode::Exclude => 2,
        SplitMode::All => return Err(ConnectionError::Policy),
    };
    // OS_APP_BINDING applies the verified paths through the driver. Sending
    // them a second time as CSV would interpret commas inside real file names.
    let apps = c("")?;
    let socks = c(&format!("127.0.0.1:{}", spec.port))?;
    let dll = bundle.path("wintun.dll");
    if zeltun::driver::sys::VERIFIED_WINTUN.get_or_init(|| dll.clone()) != &dll {
        return Err(ConnectionError::Integrity);
    }
    let name = c(TUN_NAME)?;
    let ip = c(TUN_V4)?;
    let gateway = c(SPLIT_GATEWAY)?;
    let only = mode == 1;
    let (index, source, gateway_ip) = super::windows_network::split_uplink()?;
    zeltun::config::live_config().set_physical_if(
        index,
        Some(&gateway_ip.to_string()),
        Some(source.octets()),
    );
    let binding = if spec.policy.apps.is_empty() {
        None
    } else {
        Some(physical::Binding::configure(
            &spec.policy.apps,
            only,
            source.octets(),
            TUN_V4
                .parse::<std::net::Ipv4Addr>()
                .map_err(|_| ConnectionError::Config)?
                .octets(),
        )?)
    };
    // With exclusions the application-aware IPv6 filter lives in Binding.
    // The full-packet veto is valid only when there are no direct applications.
    let guard = if only || binding.is_some() {
        None
    } else {
        Some(Ipv6Guard::open()?)
    };

    use zeltun::config::{OPT_BLOCK_QUIC, OPT_BYPASS_LAN, OPT_OS_APP_BINDING, OPT_SCOPED_ROUTE};
    let flags = OPT_OS_APP_BINDING
        | if only { OPT_SCOPED_ROUTE } else { 0 }
        | if spec.policy.block_quic {
            OPT_BLOCK_QUIC
        } else {
            0
        }
        | if spec.policy.allow_lan {
            OPT_BYPASS_LAN
        } else {
            0
        };
    // WFP owns IPv6 protection for this session. Configure only IPv4 here.
    // All FFI pointers below borrow live CString values for each synchronous call.
    if unsafe { zeltun_configure_adapter(name.as_ptr(), ip.as_ptr(), gateway.as_ptr(), 1400) } != 0
        || zeltun_set_options(flags, 1360) != 0
        || zeltun_set_tun_behavior(1, 1, 60) != 0
        || unsafe { zeltun_set_rules(mode, apps.as_ptr()) } != 0
    {
        return Err(ConnectionError::Policy);
    }
    *zeltun::relay::AUTH
        .lock()
        .map_err(|_| ConnectionError::Process)? =
        Some((spec.username.clone(), spec.password.clone()));
    if unsafe { zeltun_start(socks.as_ptr(), index, 0x400000) } != 0 {
        *zeltun::relay::AUTH
            .lock()
            .unwrap_or_else(|e| e.into_inner()) = None;
        return Err(ConnectionError::TunUnavailable);
    }
    Ok(ActiveTun::Zeltun(guard, binding, adapter))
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
    let _lock = GlobalLock::acquire()?;
    let prepare_started = std::time::Instant::now();
    // The authenticated broker prepares its protected binaries while the profile
    // worker is starting. Adapter/route changes still require an explicit Start.
    let (config_root, bundle, reused) =
        super::privileged_storage::prepare_cores(&CoreBundle::discover()?)?;
    send(
        &mut pipe,
        &Reply {
            ok: true,
            tun_signal: 0,
            setup: Some(CorePreparation {
                elapsed_ms: prepare_started.elapsed().as_millis() as u64,
                reused,
            }),
            start: None,
            split: None,
        },
    )
    .await?;
    let mut prepared = None;
    let mut active: Option<ActiveTun> = None;
    let mut shutdown_requested = false;
    let result = loop {
        if unsafe { WaitForSingleObject(parent.0 as HANDLE, 0) } != WAIT_TIMEOUT {
            break Err(ConnectionError::Cancelled);
        }
        match super::broker_frame::next::<Command>(&mut pipe, DEADLINE).await {
            Ok(Command::PrepareAdapter) => {
                let result = async {
                    if prepared.is_some() {
                        return Ok(());
                    }
                    if active.is_some() || legacy_active().await? {
                        return Err(ConnectionError::Busy);
                    }
                    prepared = Some(super::tun_adapter::AdapterLease::prepare(&bundle).await?);
                    Ok(())
                }
                .await;
                let mut reply = Reply::simple(result.is_ok());
                if let Err(e) = result {
                    reply.start = Some(TunStartTiming {
                        failure: Some(StartFailure::from_error(e)),
                        adapter_error: AdapterError::from_error(e),
                        ..Default::default()
                    });
                }
                if send(&mut pipe, &reply).await.is_err() {
                    break Ok(());
                }
            }
            Ok(Command::Start { spec }) => {
                let mut timing = TunStartTiming {
                    split_mode: Some(spec.policy.split_mode.clone()),
                    ..Default::default()
                };
                let start = async {
                    if let Some(tun) = active.take() {
                        tun.stop().await?;
                    }
                    if legacy_active().await? {
                        return Err(ConnectionError::Busy);
                    }
                    spec.validate()?;
                    if spec.policy.split_mode != super::plan::SplitMode::All {
                        bundle.verify_tun_files()?;
                        // Retain the broker's exclusive adapter across the split
                        // session. Deleting and immediately reopening it races PnP.
                        let adapter = match prepared.take() {
                            Some(adapter) => adapter,
                            None => super::tun_adapter::AdapterLease::prepare(&bundle).await?,
                        };
                        active = Some(start_split(&spec, &bundle, adapter)?);
                        return Ok(());
                    }
                    let mut document = spec.document()?;
                    document["outbounds"][2]["streamSettings"]["sockopt"]["interface"] =
                        serde_json::json!(super::windows_network::uplink()?);
                    bundle.verify_tun_files()?;
                    let stage_started = std::time::Instant::now();
                    let (work, path) =
                        super::privileged_storage::stage_config(&config_root, &document)?;
                    let config = path.to_str().ok_or(ConnectionError::Storage)?;
                    let exe = bundle.path("xray.exe");
                    timing.stage_config_ms = stage_started.elapsed().as_millis() as u64;
                    let spawn_started = std::time::Instant::now();
                    let adapter = match prepared.take() {
                        Some(adapter) => adapter,
                        None => super::tun_adapter::AdapterLease::prepare(&bundle).await?,
                    };
                    let guard = Ipv6Guard::open()?;
                    let tun = Process::spawn(&exe, &["run", "-config", config], &bundle.root)?;
                    timing.spawn_ms = spawn_started.elapsed().as_millis() as u64;
                    active = Some(ActiveTun::Xray(work, tun, guard, adapter));
                    Ok(())
                }
                .await;
                if let Err(error) = start {
                    timing.failure = Some(StartFailure::from_error(error));
                    timing.adapter_error = AdapterError::from_error(error);
                }
                if send(
                    &mut pipe,
                    &Reply {
                        ok: start.is_ok(),
                        tun_signal: 0,
                        setup: None,
                        start: Some(timing),
                        split: None,
                    },
                )
                .await
                .is_err()
                {
                    break Ok(());
                }
            }
            Ok(Command::Ping | Command::StartupPing) => {
                let ok = active.as_mut().is_some_and(ActiveTun::alive);
                let mut reply = Reply::simple(ok);
                if let Some(ActiveTun::Zeltun(..)) = &active {
                    reply.split = Some(SplitStats::capture());
                }
                if let Some(ActiveTun::Xray(work, process, _, _)) = &active {
                    reply.tun_signal = process.tun_signal();
                    // A ping alone does not mean Xray has finished reading its
                    // config. Wait until both effective routes are confirmed.
                    if ok
                        && work.path.join("tun.json").exists()
                        && super::windows_network::verify().is_ok()
                    {
                        work.remove_config("tun.json");
                    }
                }
                if send(&mut pipe, &reply).await.is_err() {
                    break Ok(());
                }
            }
            Ok(Command::Alive) => {
                if send(&mut pipe, &Reply::simple(true)).await.is_err() {
                    break Ok(());
                }
            }
            Ok(Command::Stop { reuse_adapter }) => {
                drop(prepared.take());
                let warm_next = reuse_adapter
                    && matches!(active, Some(ActiveTun::Xray(..)))
                    && active.as_mut().is_some_and(ActiveTun::alive);
                let result = if let Some(tun) = active.take() {
                    let result = tun.stop_for_reuse(warm_next).await;
                    match result {
                        Ok(idle) => {
                            prepared = idle;
                            let released = super::windows_network::wait_for_route_release().await;
                            if released.is_err() && prepared.is_some() {
                                drop(prepared.take());
                                super::windows_network::wait_for_route_release().await
                            } else {
                                released
                            }
                        }
                        Err(e) => Err(e),
                    }
                } else {
                    Ok(())
                };
                let _ = send(&mut pipe, &Reply::simple(result.is_ok())).await;
                if result.is_err() {
                    break result;
                }
                if warm_next && prepared.is_none() {
                    prepared = super::tun_adapter::AdapterLease::prepare(&bundle)
                        .await
                        .ok();
                }
            }
            Ok(Command::Shutdown) => {
                shutdown_requested = true;
                break Ok(());
            }
            Err(_) => break Ok(()),
        }
    };
    finish_session(&mut pipe, active, prepared, result, shutdown_requested).await
}

async fn finish_session<S: AsyncWriteExt + Unpin>(
    pipe: &mut S,
    active: Option<ActiveTun>,
    prepared: Option<super::tun_adapter::AdapterLease>,
    result: Result<()>,
    shutdown_requested: bool,
) -> Result<()> {
    let cleanup = if let Some(tun) = active {
        tun.stop().await
    } else {
        Ok(())
    };
    drop(prepared);
    let result = cleanup.and(result);
    if shutdown_requested {
        // Acknowledge only after releasing the session and a passive lease.
        let _ = send(pipe, &Reply::simple(result.is_ok())).await;
    }
    result
}

#[cfg(test)]
#[tokio::test]
async fn closing_idle_broker_replies_once_and_preserves_a_failed_cleanup() {
    for expected in [Ok(()), Err(ConnectionError::Cleanup)] {
        let (mut client, mut broker) = tokio::io::duplex(8192);
        let result = finish_session(&mut broker, None, None, expected, true).await;
        assert_eq!(result, expected);
        drop(broker);
        let reply: Reply = receive(&mut client).await.unwrap();
        assert_eq!(reply.ok, expected.is_ok());
        let mut buf = [0; 1];
        assert_eq!(client.read(&mut buf).await.unwrap(), 0);
    }
    let (mut client, mut broker) = tokio::io::duplex(8192);
    finish_session(&mut broker, None, None, Ok(()), false)
        .await
        .unwrap();
    drop(broker);
    let mut buf = [0; 1];
    assert_eq!(client.read(&mut buf).await.unwrap(), 0);
}

async fn legacy_active() -> Result<bool> {
    let (adapters, _) = super::windows_network::snapshot()?;
    Ok(adapters.iter().any(|a| {
        a.up && [
            "iDRUG Connections VPN",
            "iDRUG Connections Gaming",
            "iDRUG Connections Amnezia",
        ]
        .contains(&a.name.as_str())
    }))
}
