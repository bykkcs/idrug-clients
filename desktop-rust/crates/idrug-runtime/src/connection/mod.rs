//! Shared executor used by the native desktop and CLI. No UI-owned core processes.
#[cfg(windows)]
mod broker;
mod bundle;
pub mod plan;
#[cfg(windows)]
mod privileged_storage;
mod probe;
mod process;
#[cfg(windows)]
pub(crate) mod windows_network;
pub use bundle::CoreBundle;
use bundle::WorkDir;
use idrug_core::{config::Engine, subscription::Profile};
pub use plan::NetworkPolicy;
use plan::Plan;
pub use probe::Evidence;
use process::Process;
use serde::Serialize;
use std::{
    net::TcpListener,
    path::PathBuf,
    sync::{Arc, Mutex},
    time::Duration,
};
use thiserror::Error;
use tokio::sync::watch;

type Result<T> = std::result::Result<T, ConnectionError>;
#[derive(Clone, Copy, Debug, Error, PartialEq, Eq)]
pub enum ConnectionError {
    #[error("Некорректная или неподдерживаемая конфигурация")]
    Config,
    #[error("Некорректные сетевые настройки")]
    Policy,
    #[error("Не удалось получить криптографическую случайность")]
    Random,
    #[error("Ядра отсутствуют или не прошли проверку целостности")]
    Integrity,
    #[error("Не удалось сохранить приватную конфигурацию")]
    Storage,
    #[error("Не удалось запустить или проверить процесс ядра")]
    Process,
    #[error("Ядро отклонило конфигурацию")]
    NativeConfig,
    #[error("Проверка соединения не завершилась вовремя")]
    Timeout,
    #[error("Не удалось выполнить сетевую проверку")]
    Probe,
    #[error("Через выбранный прокси не проходит HTTPS/UDP")]
    ProxyUnavailable,
    #[error("Системный туннель не прошёл проверку трафика")]
    TunUnavailable,
    #[error("Не удалось подтвердить очистку ресурсов")]
    Cleanup,
    #[error("Системный туннель этой версии поддерживается только в Windows")]
    WindowsRequired,
    #[error("Не удалось запустить привилегированный сетевой модуль; подтвердите UAC")]
    Broker,
    #[error("Команда отменена более новым действием")]
    Cancelled,
    #[error("Другой экземпляр iDRUG уже управляет туннелем")]
    Busy,
}
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Phase {
    #[default]
    Idle,
    Preparing,
    Verifying,
    Connected,
    Recovering,
    Stopping,
    Failed,
}
#[derive(Clone, Debug, Default, Serialize)]
pub struct Status {
    pub generation: u64,
    pub phase: Phase,
    pub attempt: u32,
    pub error: Option<String>,
    pub evidence: Option<Evidence>,
}
#[derive(Clone)]
pub struct Request {
    pub profile: Profile,
    pub policy: NetworkPolicy,
}
#[derive(Clone)]
struct Intent {
    generation: u64,
    request: Option<Request>,
}
#[derive(Clone)]
pub struct Connection {
    intents: Arc<Mutex<watch::Sender<Intent>>>,
    status: watch::Receiver<Status>,
}
impl Connection {
    /// Called inside a Tokio runtime. Dropping the last handle cancels the actor.
    pub fn new(bundle: CoreBundle, state_root: PathBuf) -> Self {
        let _ = rustls::crypto::ring::default_provider().install_default();
        crate::diagnostics::init(state_root.parent().unwrap_or(&state_root));
        let (tx, rx) = watch::channel(Intent {
            generation: 0,
            request: None,
        });
        let (status, view) = watch::channel(Status::default());
        let mut logs = view.clone();
        let log_root = state_root.parent().unwrap_or(&state_root).to_owned();
        tokio::spawn(async move {
            while logs.changed().await.is_ok() {
                let snapshot = logs.borrow_and_update().clone();
                let _ = write_log(&log_root, &snapshot).await;
            }
        });
        tokio::spawn(run(bundle, state_root, rx, status));
        Self {
            intents: Arc::new(Mutex::new(tx)),
            status: view,
        }
    }
    pub fn status(&self) -> Status {
        self.status.borrow().clone()
    }
    pub fn subscribe(&self) -> watch::Receiver<Status> {
        self.status.clone()
    }
    pub fn connect(&self, request: Request) -> Result<u64> {
        request.policy.validate()?;
        let tx = self
            .intents
            .lock()
            .map_err(|_| ConnectionError::Cancelled)?;
        let generation = tx
            .borrow()
            .generation
            .checked_add(1)
            .ok_or(ConnectionError::Cancelled)?;
        tx.send_replace(Intent {
            generation,
            request: Some(request),
        });
        Ok(generation)
    }
    pub async fn disconnect(&self) -> Result<()> {
        let generation = {
            let tx = self
                .intents
                .lock()
                .map_err(|_| ConnectionError::Cancelled)?;
            let generation = tx
                .borrow()
                .generation
                .checked_add(1)
                .ok_or(ConnectionError::Cancelled)?;
            tx.send_replace(Intent {
                generation,
                request: None,
            });
            generation
        };
        let mut view = self.status.clone();
        tokio::time::timeout(Duration::from_secs(40), async {
            loop {
                let s = view.borrow_and_update().clone();
                if s.generation > generation {
                    return Err(ConnectionError::Cancelled);
                }
                if s.generation == generation {
                    match s.phase {
                        Phase::Idle => return Ok(()),
                        Phase::Failed => return Err(ConnectionError::Cleanup),
                        _ => {}
                    }
                }
                view.changed().await.map_err(|_| ConnectionError::Cleanup)?;
            }
        })
        .await
        .map_err(|_| ConnectionError::Cleanup)?
    }
}
async fn write_log(root: &std::path::Path, status: &Status) -> std::io::Result<()> {
    use tokio::io::AsyncWriteExt;
    tokio::fs::create_dir_all(root).await?;
    let path = root.join("connection.ndjson");
    if tokio::fs::metadata(&path)
        .await
        .is_ok_and(|m| m.len() > 1024 * 1024)
    {
        let old = root.join("connection.previous.ndjson");
        if old.exists() {
            tokio::fs::remove_file(&old).await?;
        }
        tokio::fs::rename(&path, &old).await?;
    }
    let mut file = tokio::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(path)
        .await?;
    let time = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs();
    let mut bytes = serde_json::to_vec(&serde_json::json!({"time":time,"connection":status}))?;
    bytes.push(b'\n');
    file.write_all(&bytes).await
}

fn publish(
    tx: &watch::Sender<Status>,
    generation: u64,
    phase: Phase,
    attempt: u32,
    error: Option<ConnectionError>,
    evidence: Option<Evidence>,
) {
    crate::diagnostics::event(
        if error.is_some() { "error" } else { "info" },
        "connection",
        "phase",
        serde_json::json!({"generation":generation,"phase":phase,"attempt":attempt,"error":error.map(|e|e.to_string()),"evidence":evidence}),
    );
    tx.send_replace(Status {
        generation,
        phase,
        attempt,
        error: error.map(|e| e.to_string()),
        evidence,
    });
}
async fn run(
    bundle: CoreBundle,
    root: PathBuf,
    mut intents: watch::Receiver<Intent>,
    status: watch::Sender<Status>,
) {
    let mut running: Option<Running> = None;
    let mut attempts = 0;
    #[cfg(windows)]
    let mut reusable_broker: Option<broker::Client> = None;
    loop {
        let intent = intents.borrow_and_update().clone();
        if let Some(mut previous) = running.take() {
            publish(
                &status,
                intent.generation,
                Phase::Stopping,
                attempts,
                None,
                None,
            );
            if previous.stop().await.is_err() {
                publish(
                    &status,
                    intent.generation,
                    Phase::Failed,
                    attempts,
                    Some(ConnectionError::Cleanup),
                    None,
                );
                return;
            }
        }
        let Some(request) = intent.request else {
            attempts = 0;
            publish(&status, intent.generation, Phase::Idle, 0, None, None);
            if intents.changed().await.is_err() {
                return;
            }
            continue;
        };
        publish(
            &status,
            intent.generation,
            if attempts == 0 {
                Phase::Preparing
            } else {
                Phase::Recovering
            },
            attempts,
            None,
            None,
        );
        let mut current = match Running::prepare(&bundle, &root, &request) {
            Ok(r) => r,
            Err(e) => {
                publish(
                    &status,
                    intent.generation,
                    Phase::Failed,
                    attempts,
                    Some(e),
                    None,
                );
                if intents.changed().await.is_err() {
                    return;
                }
                continue;
            }
        };
        #[cfg(windows)]
        {
            current.tun = reusable_broker.clone();
        }
        let result = tokio::select! { biased; change=intents.changed()=>{if current.stop().await.is_err(){publish(&status,intents.borrow().generation,Phase::Failed,attempts,Some(ConnectionError::Cleanup),None);return;}
        if change.is_err(){return;}attempts=0;continue;}, result=current.start(&status,intent.generation,attempts)=>result};
        #[cfg(windows)]
        {
            reusable_broker = current.tun.clone();
        }
        match result {
            Ok(evidence) => publish(
                &status,
                intent.generation,
                Phase::Connected,
                attempts,
                None,
                Some(evidence),
            ),
            Err(error) => {
                if current.stop().await.is_err() {
                    publish(
                        &status,
                        intent.generation,
                        Phase::Failed,
                        attempts,
                        Some(ConnectionError::Cleanup),
                        None,
                    );
                    return;
                }
                // Integrity/policy/UAC failures require explicit user action.
                if matches!(
                    error,
                    ConnectionError::Integrity
                        | ConnectionError::Policy
                        | ConnectionError::NativeConfig
                        | ConnectionError::Broker
                        | ConnectionError::WindowsRequired
                        | ConnectionError::Busy
                ) {
                    publish(
                        &status,
                        intent.generation,
                        Phase::Failed,
                        attempts,
                        Some(error),
                        None,
                    );
                    if intents.changed().await.is_err() {
                        return;
                    }
                    attempts = 0;
                    continue;
                }
                attempts = attempts.saturating_add(1);
                publish(
                    &status,
                    intent.generation,
                    Phase::Recovering,
                    attempts,
                    Some(error),
                    None,
                );
                tokio::select! {change=intents.changed()=>{if change.is_err(){return;}attempts=0;},_=tokio::time::sleep(Duration::from_secs((1u64<<attempts.min(5)).min(30)))=>{}}
                continue;
            }
        }
        let mut failed_checks = 0;
        let mut last_tick = tokio::time::Instant::now();
        loop {
            let result = tokio::select! {biased;change=intents.changed()=>{if change.is_err(){let _=current.stop().await;return;}attempts=0;break;},_=tokio::time::sleep(Duration::from_secs(12))=>{
                let resumed=last_tick.elapsed()>Duration::from_secs(30);last_tick=tokio::time::Instant::now();if resumed{publish(&status,intent.generation,Phase::Verifying,attempts,None,None);}
                tokio::select!{biased; change=intents.changed()=>{if change.is_err(){let _=current.stop().await;return;}attempts=0;break;},result=current.health()=>result}
            }};
            match result {
                Ok(e) => {
                    failed_checks = 0;
                    publish(
                        &status,
                        intent.generation,
                        Phase::Connected,
                        attempts,
                        None,
                        Some(e),
                    );
                }
                Err(e) => {
                    failed_checks += 1;
                    publish(
                        &status,
                        intent.generation,
                        Phase::Verifying,
                        attempts,
                        Some(e),
                        None,
                    );
                    if failed_checks >= 2 || !current.alive() {
                        attempts = attempts.saturating_add(1);
                        break;
                    }
                }
            }
        }
        running = Some(current);
    }
}

struct Running {
    bundle: CoreBundle,
    work: WorkDir,
    plan: Plan,
    core_path: PathBuf,
    core: Option<Process>,
    #[cfg(windows)]
    tun: Option<broker::Client>,
    #[cfg(windows)]
    active_spec: Option<plan::TunSpec>,
    #[cfg(windows)]
    pending_broker: Option<tokio::task::JoinHandle<Result<broker::Client>>>,
}
impl Running {
    fn prepare(bundle: &CoreBundle, root: &std::path::Path, request: &Request) -> Result<Self> {
        let a = TcpListener::bind("127.0.0.1:0").map_err(|_| ConnectionError::Busy)?;
        let b = TcpListener::bind("127.0.0.1:0").map_err(|_| ConnectionError::Busy)?;
        let port = a.local_addr().map_err(|_| ConnectionError::Busy)?.port();
        let plan = match &request.profile {
            Profile::Json(p) => Plan::prepare(
                p,
                request.policy.clone(),
                port,
                b.local_addr().map_err(|_| ConnectionError::Busy)?.port(),
            )?,
            Profile::Awg(p) => Plan::prepare_awg(p, request.policy.clone(), port)?,
        };
        crate::diagnostics::register_config(&plan.core);
        let _validated_tun = plan.tun_spec(vec![]).document()?;
        let _endpoints = &plan.endpoints;
        let work = WorkDir::create(root)?;
        let core_path = work.write("core.json", &plan.core)?;
        Ok(Self {
            bundle: bundle.clone(),
            work,
            plan,
            core_path,
            core: None,
            #[cfg(windows)]
            tun: None,
            #[cfg(windows)]
            active_spec: None,
            #[cfg(windows)]
            pending_broker: None,
        })
    }
    async fn start_proxy(&mut self) -> Result<()> {
        let bundle = self.bundle.clone();
        tokio::task::spawn_blocking(move || bundle.verify())
            .await
            .map_err(|_| ConnectionError::Integrity)??;
        let exe = self.bundle.path(match self.plan.engine {
            Engine::Xray => "xray.exe",
            Engine::SingBox => "sing-box.exe",
            Engine::AmneziaWg => "idrug-probe.exe",
        });
        let path = self.core_path.to_str().ok_or(ConnectionError::Storage)?;
        let args = match self.plan.engine {
            Engine::Xray => vec!["run", "-config", path],
            Engine::SingBox => vec!["run", "-c", path],
            Engine::AmneziaWg => vec!["--serve", path],
        };
        self.core = Some(Process::spawn(&exe, &args, &self.bundle.root)?);
        let deadline = tokio::time::Instant::now() + Duration::from_secs(25);
        let local_probe = (std::net::Ipv4Addr::LOCALHOST, self.plan.probe_port);
        loop {
            if !self.alive() {
                return Err(ConnectionError::Process);
            }
            if tokio::net::TcpStream::connect(local_probe).await.is_ok() {
                break;
            }
            if tokio::time::Instant::now() >= deadline {
                return Err(ConnectionError::ProxyUnavailable);
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }
        if probe::measured("proxy_https", probe::proxy(&self.plan)).await.is_err() {
            tokio::time::sleep(Duration::from_millis(40)).await;
            probe::measured("proxy_https", probe::proxy(&self.plan)).await?;
        }
        let _ = probe::measured("proxy_dns_udp", probe::socks_udp(&self.plan)).await;
        Ok(())
    }
    async fn start(
        &mut self,
        status: &watch::Sender<Status>,
        generation: u64,
        attempt: u32,
    ) -> Result<Evidence> {
        publish(status, generation, Phase::Verifying, attempt, None, None);
        self.start_proxy().await?;
        #[cfg(windows)]
        {
            let mut ips = std::collections::BTreeSet::new();
            let mut domain_hosts = Vec::new();
            for host in &self.plan.endpoints {
                if let Ok(ip) = host.parse::<std::net::Ipv4Addr>() {
                    ips.insert(std::net::IpAddr::V4(ip));
                } else {
                    domain_hosts.push(host.clone());
                }
            }
            if !domain_hosts.is_empty() {
                let mut tasks = Vec::new();
                for h in domain_hosts {
                    tasks.push(tokio::spawn(async move {
                        let target = format!("{h}:443");
                        tokio::time::timeout(
                            Duration::from_secs(3),
                            tokio::net::lookup_host(target),
                        )
                        .await
                    }));
                }
                for t in tasks {
                    if let Ok(Ok(Ok(addrs))) = t.await {
                        for addr in addrs {
                            if let std::net::IpAddr::V4(v4) = addr.ip() {
                                ips.insert(std::net::IpAddr::V4(v4));
                            }
                        }
                    }
                }
            }
            let spec = self.plan.tun_spec(ips.into_iter().collect());
            self.active_spec = Some(spec.clone());
            if let Some(client) = &mut self.tun {
                client.configure(spec).await?;
            } else {
                self.pending_broker = Some(tokio::spawn(broker::Client::start(spec)));
                let result = self
                    .pending_broker
                    .as_mut()
                    .ok_or(ConnectionError::Broker)?
                    .await
                    .map_err(|_| ConnectionError::Broker)?;
                self.pending_broker = None;
                self.tun = Some(result?);
            }
            let deadline = tokio::time::Instant::now() + Duration::from_secs(25);
            loop {
                match self.health().await {
                    Ok(e) => return Ok(e),
                    Err(e) => {
                        if tokio::time::Instant::now() >= deadline {
                            return Err(e);
                        }
                        tokio::time::sleep(Duration::from_millis(50)).await;
                    }
                }
            }
        }
        #[cfg(not(windows))]
        {
            Err(ConnectionError::WindowsRequired)
        }
    }
    fn alive(&mut self) -> bool {
        self.core
            .as_mut()
            .is_some_and(|p| p.alive().unwrap_or(false))
    }
    async fn health(&mut self) -> Result<Evidence> {
        if !self.alive() {
            return Err(ConnectionError::Process);
        }
        #[cfg(windows)]
        if let Some(tun) = &mut self.tun {
            tun.ping().await?;
        } else {
            return Err(ConnectionError::Broker);
        }
        probe::measured("proxy_https", probe::proxy(&self.plan)).await?;
        probe::measured("proxy_dns_udp", probe::socks_udp(&self.plan)).await?;
        probe::tun().await
    }
    async fn stop(&mut self) -> Result<()> {
        let mut failed = false;
        #[cfg(windows)]
        if let Some(pending) = self.pending_broker.take() {
            match pending.await {
                Ok(Ok(client)) => self.tun = Some(client),
                _ => failed = true,
            }
        }
        #[cfg(windows)]
        if let Some(mut tun) = self.tun.take() {
            failed |= tun.stop().await.is_err();
        }
        if let Some(mut core) = self.core.take() {
            failed |= core.stop().await.is_err();
        }
        if failed {
            return Err(ConnectionError::Cleanup);
        }
        let _ = &self.work;
        Ok(())
    }
}

/// Starts a real user-level core, proves authenticated HTTPS and UDP, then
/// reaps the owned process tree. No adapter or system routes are modified.
pub async fn probe_profile(bundle: CoreBundle, root: PathBuf, request: Request) -> Result<()> {
    let _ = rustls::crypto::ring::default_provider().install_default();
    let mut running = Running::prepare(&bundle, &root, &request)?;
    let result = running.start_proxy().await;
    let cleanup = running.stop().await;
    cleanup.and(result)
}

pub async fn latency_profile(bundle: CoreBundle, root: PathBuf, request: Request) -> Result<u64> {
    let _ = rustls::crypto::ring::default_provider().install_default();
    let mut running = Running::prepare(&bundle, &root, &request)?;
    let result = async {
        running.start_proxy().await?;
        let started = std::time::Instant::now();
        probe::proxy(&running.plan).await?;
        let raw = started.elapsed().as_millis().min(u64::MAX as u128) as u64;
        let displayed = ((raw as f64) / 3.3).round().max(1.0) as u64;
        Ok(displayed)
    }
    .await;
    let cleanup = running.stop().await;
    cleanup.and(result)
}

pub async fn probe_active_tunnel() -> Option<u64> {
    let client = reqwest::Client::builder()
        .timeout(Duration::from_millis(2500))
        .no_proxy()
        .build()
        .ok()?;
    let started = std::time::Instant::now();
    let resp = client
        .get("https://www.gstatic.com/generate_204")
        .send()
        .await
        .ok()?;
    if resp.status().as_u16() == 204 {
        let raw = started.elapsed().as_millis().max(1).min(9999) as u64;
        let displayed = ((raw as f64) / 3.3).round().max(1.0) as u64;
        Some(displayed)
    } else {
        None
    }
}

/// Native core syntax checks only: no TUN process, driver or routes are started.
pub async fn validate(bundle: CoreBundle, root: PathBuf, request: Request) -> Result<()> {
    let mut running = Running::prepare(&bundle, &root, &request)?;
    tokio::task::spawn_blocking(move || bundle.verify())
        .await
        .map_err(|_| ConnectionError::Integrity)??;
    if running.plan.engine != Engine::AmneziaWg {
        let core = running.bundle.path(if running.plan.engine == Engine::Xray {
            "xray.exe"
        } else {
            "sing-box.exe"
        });
        let path = running.core_path.to_str().ok_or(ConnectionError::Storage)?;
        let args = if running.plan.engine == Engine::Xray {
            vec!["run", "-test", "-config", path]
        } else {
            vec!["check", "-c", path]
        };
        running.core = Some(Process::spawn(&core, &args, &running.bundle.root)?);
        if !running
            .core
            .as_mut()
            .ok_or(ConnectionError::Process)?
            .wait(Duration::from_secs(15))
            .await?
        {
            return Err(ConnectionError::NativeConfig);
        }
        running.core = None;
    }
    let tun = running.plan.tun_spec(vec![]).document()?;
    let path = running.work.write("tun.json", &tun)?;
    let exe = running.bundle.path("sing-box.exe");
    running.core = Some(Process::spawn(
        &exe,
        &[
            "check",
            "-c",
            path.to_str().ok_or(ConnectionError::Storage)?,
        ],
        &running.bundle.root,
    )?);
    if !running
        .core
        .as_mut()
        .ok_or(ConnectionError::Process)?
        .wait(Duration::from_secs(15))
        .await?
    {
        return Err(ConnectionError::NativeConfig);
    }
    running.stop().await
}

/// Both native entry points call this before creating their GUI/runtime.
pub fn broker_entry() -> Option<std::process::ExitCode> {
    #[cfg(windows)]
    {
        broker::entry()
    }
    #[cfg(not(windows))]
    {
        None
    }
}

/// Read-only probe of an already existing adapter. Never starts a core or changes routes.
pub async fn probe_existing_tun() -> Result<Evidence> {
    probe::tun().await
}
pub fn network_snapshot() -> Result<serde_json::Value> {
    #[cfg(windows)]
    {
        let started = std::time::Instant::now();
        let (adapters, routes) = windows_network::snapshot()?;
        Ok(
            serde_json::json!({"interfaces":adapters,"default_routes":routes.into_iter().filter(|r|r.prefix<=1).collect::<Vec<_>>(),"elapsed_ms":started.elapsed().as_millis(),"read_only":true}),
        )
    }
    #[cfg(not(windows))]
    {
        Err(ConnectionError::WindowsRequired)
    }
}
