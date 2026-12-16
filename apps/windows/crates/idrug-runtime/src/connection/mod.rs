//! Shared executor used by the native desktop and CLI. No UI-owned core processes.

#[cfg(windows)]
mod broker;
#[cfg(any(windows, test))]
mod broker_frame;
mod bundle;
#[cfg(all(windows, test))]
mod dns_transport_tests;
mod health;
#[cfg(test)]
mod health_tests;
#[cfg(all(windows, test))]
mod local_transport_tests;
pub mod plan;
#[cfg(windows)]
mod privileged_storage;
mod probe;
mod process;
#[cfg(windows)]
pub mod split_check;
#[cfg(windows)]
mod tun_adapter;

#[cfg(windows)]
pub(crate) mod windows_network;

pub use bundle::CoreBundle;
use bundle::WorkDir;
pub use health::{Health, HealthIssue, HealthState};
use idrug_core::{config::Engine, subscription::Profile};
pub use plan::NetworkPolicy;

#[cfg(windows)]
pub(crate) async fn preflight_applications(policy: &mut NetworkPolicy) -> Result<()> {
    policy.validate()?;
    if policy.split_mode == plan::SplitMode::All || policy.apps.is_empty() {
        return Ok(());
    }
    let apps = policy.apps.clone();
    // Resolve before the actor receives the new intent. If it is ambiguous or
    // missing, a working VPN keeps its previous routing and no UAC is requested.
    policy.apps = tokio::task::spawn_blocking(move || broker::resolve_applications(&apps))
        .await
        .map_err(|_| ConnectionError::SplitAppUnavailable)??;
    Ok(())
}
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
    #[error("Распакуйте iDRUG на локальный диск Windows. Ядро нельзя запускать из сетевой папки.")]
    NetworkFolder,
    #[error("Проверка файла драйвера раздельного туннелирования не пройдена")]
    SplitDriverIntegrity,
    #[error("Настройки службы драйвера раздельного туннелирования не совпали с ожидаемыми")]
    SplitServiceIntegrity,
    #[error("Не удалось сохранить приватную конфигурацию")]
    Storage,
    #[error("Не удалось запустить или проверить процесс ядра")]
    Process,
    #[error("Windows повторно отклонила настройку интерфейса VPN")]
    TunInterfaceRetry,
    #[error("Не удалось запустить ядро ({0}, код Windows {1})")]
    WindowsStartup(&'static str, i32),
    #[error("Ядро отклонило конфигурацию")]
    NativeConfig,
    #[error("Проверка соединения не завершилась вовремя")]
    Timeout,
    #[error("Не удалось выполнить сетевую проверку")]
    Probe,
    #[error("Через выбранный прокси не проходит HTTPS/UDP")]
    ProxyUnavailable,
    #[error("Ожидаем подключения к сети Windows")]
    NetworkPending,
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
    #[error("Запустите выбранные приложения один раз и повторите подключение: Windows не нашла путь к программе")]
    SplitAppUnavailable,
    #[error("Есть несколько программ с таким именем. Уберите правило по имени и выберите нужную программу по пути к EXE.")]
    SplitAppAmbiguous,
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
    pub health: Health,
}
impl Status {
    pub fn traffic_ready(&self) -> bool {
        self.phase == Phase::Connected
            && self.health.state == HealthState::Healthy
            && self.health.last_success_unix_ms.is_some()
            && self.health.issues.is_empty()
            && self.evidence.as_ref().is_some_and(Evidence::complete)
    }
}

#[derive(Clone)]
pub struct Request {
    pub profile: Profile,
    pub policy: NetworkPolicy,
}
#[derive(Clone)]
struct Intent {
    generation: u64,
    shutdown: bool,
    request: Option<Arc<Request>>,
}
// The same lock orders connect, disconnect and application shutdown. A late
// async subscription or policy result must never reconnect after Quit.
struct Control {
    tx: watch::Sender<Intent>,
    closing: bool,
}
impl Control {
    fn new(tx: watch::Sender<Intent>) -> Self {
        Self { tx, closing: false }
    }
}
#[derive(Clone)]
pub struct Connection {
    bundle: CoreBundle,
    intents: Arc<Mutex<Control>>,
    status: watch::Receiver<Status>,
}
impl Connection {
    /// Called inside a Tokio runtime. Dropping the last handle cancels the actor.
    pub fn new(bundle: CoreBundle, state_root: PathBuf) -> Self {
        Self::with_adapter_preparation(bundle, state_root, false)
    }
    pub(crate) fn with_adapter_preparation(
        bundle: CoreBundle,
        state_root: PathBuf,
        prepare_adapter: bool,
    ) -> Self {
        let _ = rustls::crypto::ring::default_provider().install_default();
        crate::diagnostics::init(state_root.parent().unwrap_or(&state_root));
        let (tx, rx) = watch::channel(Intent {
            generation: 0,
            shutdown: false,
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
        // Reclaim only marked, abandoned sessions outside the startup path.
        let sessions = state_root.clone();
        tokio::task::spawn_blocking(move || {
            WorkDir::prune(&sessions, |_| true);
            if let Some(parent) = sessions.parent() {
                WorkDir::prune(&parent.join("latency-tests"), |_| true);
            }
        });
        // Warm the digest cache while the UI is idle. Connect still checks the bundle.
        let warm_bundle = bundle.clone();
        tokio::task::spawn_blocking(move || {
            let _ = warm_bundle.verify();
        });
        tokio::spawn(run(bundle.clone(), state_root, rx, status, prepare_adapter));
        Self {
            bundle,
            intents: Arc::new(Mutex::new(Control::new(tx))),
            status: view,
        }
    }
    pub(crate) fn core_bundle(&self) -> CoreBundle {
        self.bundle.clone()
    }
    pub fn status(&self) -> Status {
        self.status.borrow().clone()
    }
    pub fn subscribe(&self) -> watch::Receiver<Status> {
        self.status.clone()
    }
    pub fn connect(&self, request: Request) -> Result<u64> {
        request.policy.validate()?;
        // Reject unsupported side effects before sending a replacement intent,
        // so an already verified tunnel keeps its routing.
        let Profile::Json(profile) = &request.profile;
        plan::validate_execution_fields(profile.summary().engine, profile.backend_document())?;
        let control = self
            .intents
            .lock()
            .map_err(|_| ConnectionError::Cancelled)?;
        if control.closing {
            return Err(ConnectionError::Cancelled);
        }
        let tx = &control.tx;
        let generation = tx
            .borrow()
            .generation
            .checked_add(1)
            .ok_or(ConnectionError::Cancelled)?;
        tx.send(Intent {
            generation,
            shutdown: false,
            request: Some(Arc::new(request)),
        })
        .map_err(|_| ConnectionError::Cleanup)?;
        Ok(generation)
    }
    pub async fn disconnect(&self) -> Result<()> {
        self.request_stop(false).await
    }

    /// Reject new connection requests, including those from other clones, and
    /// wait for the connection actor to confirm cleanup before the GUI leaves.
    pub async fn shutdown(&self) -> Result<()> {
        self.request_stop(true).await
    }

    /// Called only when the user explicitly returns after unconfirmed cleanup.
    pub fn cancel_shutdown(&self) {
        if let Ok(mut control) = self.intents.lock() {
            control.closing = false;
        }
    }

    async fn request_stop(&self, shutdown: bool) -> Result<()> {
        let generation = {
            let mut control = self
                .intents
                .lock()
                .map_err(|_| ConnectionError::Cancelled)?;
            let previous = control.tx.borrow().generation;
            if control.closing && !shutdown {
                // A concurrent account logout can join this shutdown, but
                // cannot supersede the generation awaited by the GUI.
                previous
            } else {
                let generation = previous.checked_add(1).ok_or(ConnectionError::Cancelled)?;
                control.closing |= shutdown;
                control
                    .tx
                    .send(Intent {
                        generation,
                        shutdown,
                        request: None,
                    })
                    .map_err(|_| ConnectionError::Cleanup)?;
                generation
            }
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
        health: Health::default(),
        evidence,
    });
}

fn unix_ms() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis()
        .min(u64::MAX as u128) as u64
}

fn publish_monitor(
    tx: &watch::Sender<Status>,
    generation: u64,
    attempt: u32,
    report: probe::MonitoringReport,
    state: HealthState,
) {
    let previous = tx.borrow().clone();
    let previously_verified =
        previous.generation == generation && previous.health.last_success_unix_ms.is_some();
    // Monitoring cannot accidentally bypass the initial full-verification gate
    // if a new generation or a future caller supplies only partial evidence.
    let state = match state {
        HealthState::Healthy if !report.complete() => HealthState::Checking,
        HealthState::Degraded if !previously_verified || !report.fresh_tun_working() => {
            HealthState::Checking
        }
        _ => state,
    };
    let now = unix_ms();
    let health = Health {
        state,
        checked_at_unix_ms: Some(now),
        last_success_unix_ms: if report.complete() {
            Some(now)
        } else if previous.generation == generation {
            previous.health.last_success_unix_ms
        } else {
            None
        },
        issues: report
            .failures
            .iter()
            .map(|f| HealthIssue {
                stage: f.stage.into(),
                error: f.error.to_string(),
            })
            .collect(),
    };
    // A prepared interface alone cannot establish initial connectivity.
    // Once verified, keep ownership during transient diagnostic failures.
    let phase = if report.complete()
        || (previously_verified
            && !report.local_check_failed()
            && (previous.phase == Phase::Connected || report.fresh_tun_working()))
    {
        Phase::Connected
    } else {
        Phase::Verifying
    };
    let error = if phase == Phase::Connected {
        None
    } else {
        report.error().map(|e| e.to_string())
    };
    crate::diagnostics::event(
        if state == HealthState::Healthy {
            "info"
        } else {
            "warn"
        },
        "connection",
        "health",
        serde_json::json!({"generation":generation,"phase":phase,"attempt":attempt,
            "health":health,"error":error,"evidence":report.evidence}),
    );
    tx.send_replace(Status {
        generation,
        phase,
        attempt,
        error,
        evidence: Some(report.evidence),
        health,
    });
}

fn publish_stale(tx: &watch::Sender<Status>, generation: u64, attempt: u32) {
    let previous = tx.borrow().clone();
    let mut health = if previous.generation == generation {
        previous.health
    } else {
        Health::default()
    };
    health.state = HealthState::Stale;
    crate::diagnostics::event(
        "warn",
        "connection",
        "monitor_resume",
        serde_json::json!({"generation":generation,"health":health}),
    );
    tx.send_replace(Status {
        generation,
        phase: Phase::Verifying,
        attempt,
        error: None,
        evidence: None,
        health,
    });
}

fn can_prepare_transport(previous: Engine, next: Engine) -> bool {
    previous == next
}

// Keep ownership after a failed cleanup. Only a new user intent retries it.
async fn wait_for_cleanup_retry(
    intents: &mut watch::Receiver<Intent>,
    status: &watch::Sender<Status>,
    generation: u64,
    attempts: u32,
) -> bool {
    publish(
        status,
        generation,
        Phase::Failed,
        attempts,
        Some(ConnectionError::Cleanup),
        None,
    );
    if intents.borrow().generation != generation {
        return true;
    }
    intents.changed().await.is_ok()
}

async fn run(
    bundle: CoreBundle,
    root: PathBuf,
    mut intents: watch::Receiver<Intent>,
    status: watch::Sender<Status>,
    prepare_adapter: bool,
) {
    #[cfg(windows)]
    let mut idle_broker = if prepare_adapter && broker::already_elevated() {
        // No UAC at application startup. A passive adapter has no capture routes
        // or profile worker. The ordinary unelevated path starts on Connect.
        Some(tokio::spawn(broker::Client::prepare(None, true)))
    } else {
        None
    };
    #[cfg(not(windows))]
    let _ = prepare_adapter;
    let mut running: Option<Running> = None;
    let mut unfinished_switch: Option<Running> = None;
    let mut attempts = 0;
    #[cfg(windows)]
    let mut reusable_broker: Option<broker::Client> = None;
    'connection: loop {
        let intent = intents.borrow_and_update().clone();
        if let Some(mut pending) = unfinished_switch.take() {
            if pending.stop().await.is_err() {
                unfinished_switch = Some(pending);
                if wait_for_cleanup_retry(&mut intents, &status, intent.generation, attempts).await
                {
                    continue;
                }
                if let Some(mut previous) = running {
                    let _ = previous.stop().await;
                }
                return;
            }
        }
        let mut prepared = None;
        if let Some(mut previous) = running.take() {
            // While switching, keep the previous verified route up during local
            // core initialization. Only reuse the old bypass for the same executable.
            if let Some(request) = intent
                .request
                .as_ref()
                .filter(|_| attempts == 0 && status.borrow().phase == Phase::Connected)
            {
                publish(
                    &status,
                    intent.generation,
                    Phase::Preparing,
                    attempts,
                    None,
                    None,
                );
                if let Ok(mut next) = Running::prepare(&bundle, &root, request) {
                    // On AWG -> Xray, initialize Xray only after removing
                    // the old routes. Its DNS and balancer start before SOCKS
                    // is ready and may otherwise start on the old path.
                    if can_prepare_transport(previous.plan.engine, next.plan.engine) {
                        let warm = tokio::select! {
                            biased;
                            changed = intents.changed() => {
                                if next.stop().await.is_err() {
                                    unfinished_switch = Some(next);
                                }
                                if changed.is_err() {
                                    let _ = previous.stop().await;
                                    return;
                                }
                                running = Some(previous);
                                continue 'connection;
                            }
                            result = probe::measured("switch_prepare_core", next.spawn_proxy()) => result
                        };
                        if warm.is_err() {
                            // The previous network policy may prevent initialization.
                            // Restart on the new route in that case.
                            if next.stop().await.is_err() {
                                unfinished_switch = Some(next);
                                running = Some(previous);
                                if wait_for_cleanup_retry(
                                    &mut intents,
                                    &status,
                                    intent.generation,
                                    attempts,
                                )
                                .await
                                {
                                    attempts = 0;
                                    continue 'connection;
                                }
                                if let Some(mut previous) = running {
                                    let _ = previous.stop().await;
                                }
                                return;
                            }
                        }
                    }
                    prepared = Some(next);
                }
            }
            publish(
                &status,
                intent.generation,
                Phase::Stopping,
                attempts,
                None,
                None,
            );
            if previous.stop_with_reuse(!intent.shutdown).await.is_err() {
                running = Some(previous);
                if let Some(mut next) = prepared.take() {
                    if next.stop().await.is_err() {
                        unfinished_switch = Some(next);
                    }
                }
                if wait_for_cleanup_retry(&mut intents, &status, intent.generation, attempts).await
                {
                    attempts = 0;
                    continue;
                }
                return;
            }
            if attempts > 0 && intent.request.is_some() {
                publish(
                    &status,
                    intent.generation,
                    Phase::Recovering,
                    attempts,
                    None,
                    None,
                );
                let delay = Duration::from_secs((1u64 << attempts.min(5)).min(30));
                tokio::select! {
                    biased;
                    change = intents.changed() => {
                        if change.is_err() { return; }
                        attempts = 0;
                        continue;
                    }
                    _ = tokio::time::sleep(delay) => {}
                }
            }
        }
        if intents.borrow().generation != intent.generation {
            attempts = 0;
            continue;
        }
        let Some(request) = intent.request else {
            attempts = 0;
            #[cfg(windows)]
            if intent.shutdown {
                if let Some(task) = idle_broker.take() {
                    task.abort();
                    if let Ok(Ok(client)) = task.await {
                        reusable_broker = Some(client);
                    }
                }
                if let Some(client) = &reusable_broker {
                    if client.shutdown().await.is_err() {
                        if wait_for_cleanup_retry(
                            &mut intents,
                            &status,
                            intent.generation,
                            attempts,
                        )
                        .await
                        {
                            continue;
                        }
                        return;
                    }
                }
                reusable_broker = None;
            }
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
        let mut current = match prepared
            .map_or_else(|| Running::prepare(&bundle, &root, &request), Ok)
        {
            Ok(r) => r,
            Err(ConnectionError::NetworkPending) => {
                // After wake Windows can report no default interface for
                // several seconds. Wait for a route without launching a
                // worker or requesting elevation in a retry loop.
                attempts = attempts.saturating_add(1);
                publish(
                    &status,
                    intent.generation,
                    Phase::Recovering,
                    attempts,
                    Some(ConnectionError::NetworkPending),
                    None,
                );
                tokio::select! {
                    biased;
                    change = intents.changed() => {
                        if change.is_err() { return; }
                        attempts = 0;
                    }
                    _ = tokio::time::sleep(Duration::from_secs(u64::from(attempts.min(5)))) => {}
                }
                continue;
            }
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
            current.tun = reusable_broker
                .as_ref()
                .filter(|client| client.available())
                .cloned();
            if let Some(idle) = idle_broker.take() {
                current.pending_broker = Some(tokio::spawn(async move {
                    match idle.await {
                        Ok(Ok(client)) => Ok(client),
                        _ => broker::Client::prepare(None, true).await,
                    }
                }));
            }
        }
        let result = tokio::select! { biased; change=intents.changed()=>{
        #[cfg(windows)]
        if let Some(client) = &current.tun { reusable_broker = Some(client.clone()); }
        let generation = intents.borrow().generation;
        if current.stop().await.is_err() {
            running = Some(current);
            if change.is_ok() && wait_for_cleanup_retry(&mut intents, &status, generation, attempts).await {
                attempts = 0;
                continue;
            }
            return;
        }
        if change.is_err(){return;}attempts=0;continue;}, result=current.start(&status,intent.generation,attempts)=>result};
        #[cfg(windows)]
        {
            reusable_broker = current.tun.clone();
        }
        if intents.borrow().generation != intent.generation {
            attempts = 0;
            running = Some(current);
            continue;
        }
        match result {
            Ok(evidence) => publish(
                &status,
                intent.generation,
                Phase::Verifying,
                attempts,
                None,
                Some(evidence),
            ),
            Err(error) => {
                if current.stop().await.is_err() {
                    running = Some(current);
                    if wait_for_cleanup_retry(&mut intents, &status, intent.generation, attempts)
                        .await
                    {
                        attempts = 0;
                        continue;
                    }
                    return;
                }
                // Integrity/policy/UAC failures require explicit user action.
                if matches!(
                    error,
                    ConnectionError::Integrity
                        | ConnectionError::NetworkFolder
                        | ConnectionError::SplitDriverIntegrity
                        | ConnectionError::SplitServiceIntegrity
                        | ConnectionError::SplitAppUnavailable
                        | ConnectionError::SplitAppAmbiguous
                        | ConnectionError::Config
                        | ConnectionError::Storage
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
                // A confirmed interface race gets one immediate retry after verified teardown.
                let delay = if error == ConnectionError::TunInterfaceRetry && attempts == 1 {
                    Duration::ZERO
                } else {
                    Duration::from_secs((1u64 << attempts.min(5)).min(30))
                };
                tokio::select! {change=intents.changed()=>{if change.is_err(){return;}attempts=0;},_=tokio::time::sleep(delay)=>{}}
                continue;
            }
        }
        let mut policy = health::Policy::default();
        #[cfg(windows)]
        let mut recovery = health::WorkerRecovery::default();
        #[cfg(windows)]
        let mut pending_path = None;
        let mut next_check = Duration::ZERO;
        loop {
            let wait_started = tokio::time::Instant::now();
            let waited = tokio::select! {
                biased;
                change = intents.changed() => {
                    if change.is_err() { let _ = current.stop().await; return; }
                    attempts = 0;
                    break;
                }
                result = current.wait_for_next_check(next_check) => result
            };
            if intents.borrow().generation != intent.generation {
                attempts = 0;
                running = Some(current);
                continue 'connection;
            }
            if let Err(error) = waited {
                attempts = attempts.saturating_add(1);
                publish(
                    &status,
                    intent.generation,
                    Phase::Recovering,
                    attempts,
                    Some(error),
                    None,
                );
                #[cfg(windows)]
                if error == ConnectionError::Process && current.local_ready {
                    // Keep the binding and per-app guards active throughout a worker outage.
                    // A failure to dial the provider is never a reason to release them.
                    let mut retry = 0u32;
                    let broker_lost = loop {
                        let repair = async {
                            let delay = Duration::from_millis((350u64 << retry.min(6)).min(15000));
                            tokio::time::sleep(delay).await;
                            let tun = current.tun.as_mut().ok_or(ConnectionError::Broker)?;
                            // A negative ping means the TUN itself died. Clear
                            // the broker instead of retrying a dead owner.
                            tun.ping().await.map_err(|_| ConnectionError::Broker)?;
                            current.release_profile().await?;
                            current.spawn_proxy().await
                        };
                        tokio::select! {
                            biased;
                            change = intents.changed() => {
                                if change.is_err() { let _ = current.stop().await; return; }
                                running = Some(current); attempts = 0; continue 'connection;
                            }
                            result = repair => match result {
                                Ok(()) => break false,
                                Err(ConnectionError::Broker | ConnectionError::Integrity | ConnectionError::Busy | ConnectionError::Storage) => break true,
                                Err(_) => retry = retry.saturating_add(1),
                            }
                        }
                    };
                    if broker_lost {
                        break;
                    }
                    current.probe_monitor.invalidate();
                    next_check = Duration::ZERO;
                    continue;
                }
                break;
            }

            if health::delayed_wake(wait_started.elapsed(), next_check) {
                current.probe_monitor.invalidate();
                policy.reset_after_resume();
                publish_stale(&status, intent.generation, attempts);
            }
            #[cfg(windows)]
            {
                // A sleep transition or one transient route observation must
                // never tear down a working connection. Reconfigure bound
                // sockets and driver only after the new path is stable.
                let observed = windows_network::uplink_path().ok();
                match health::path_change(&current.uplink, &mut pending_path, observed) {
                    health::PathChange::Unchanged => {}
                    health::PathChange::Pending => {
                        current.probe_monitor.invalidate();
                        publish_stale(&status, intent.generation, attempts);
                        next_check = health::CONFIRM_INTERVAL;
                        continue;
                    }
                    health::PathChange::Confirmed => {
                        crate::diagnostics::event(
                            "info",
                            "connection",
                            "uplink_changed",
                            serde_json::json!({"generation":intent.generation}),
                        );
                        attempts = attempts.saturating_add(1);
                        publish(
                            &status,
                            intent.generation,
                            Phase::Recovering,
                            attempts,
                            None,
                            None,
                        );
                        break;
                    }
                }
            }
            let check_started = tokio::time::Instant::now();
            let result = tokio::select! {
                biased;
                change = intents.changed() => {
                    if change.is_err() { let _ = current.stop().await; return; }
                    attempts = 0;
                    break;
                }
                result = current.monitoring() => result
            };
            crate::diagnostics::event(
                "info",
                "connection",
                "monitor_cycle_finished",
                serde_json::json!({"generation":intent.generation,
                    "elapsed_ms":check_started.elapsed().as_millis(),
                    "complete":result.as_ref().is_ok_and(|r| r.complete()),
                    "fresh_tun_working":result.as_ref().is_ok_and(|r| r.fresh_tun_working())}),
            );
            if intents.borrow().generation != intent.generation {
                attempts = 0;
                running = Some(current);
                continue 'connection;
            }
            if !current.alive() {
                // A death during a probe follows the same worker-only recovery as a death between checks.
                next_check = Duration::ZERO;
                continue;
            }
            match result {
                Ok(report) => {
                    let decision = policy.observe(&report);
                    let error = report.error().unwrap_or(ConnectionError::TunUnavailable);
                    #[cfg(windows)]
                    let repair = recovery.observe(&report);
                    publish_monitor(&status, intent.generation, attempts, report, decision.state);
                    #[cfg(windows)]
                    if repair {
                        crate::diagnostics::event(
                            "warn",
                            "connection",
                            "restart_profile_only",
                            serde_json::json!({"generation":intent.generation}),
                        );
                        if current.release_profile().await.is_ok() {
                            // The normal process recovery branch relaunches the
                            // worker with the same ports and credentials.
                            next_check = Duration::ZERO;
                            continue;
                        }
                    }
                    if decision.reconnect {
                        attempts = attempts.saturating_add(1);
                        publish(
                            &status,
                            intent.generation,
                            Phase::Recovering,
                            attempts,
                            Some(error),
                            None,
                        );
                        break;
                    }
                    next_check = decision.retry_after;
                }
                // These errors indicate a confirmed process/channel failure, not
                // a single lost UDP packet. No twelve-second sampling wait.
                Err(error @ (ConnectionError::Process | ConnectionError::Broker)) => {
                    attempts = attempts.saturating_add(1);
                    publish(
                        &status,
                        intent.generation,
                        Phase::Recovering,
                        attempts,
                        Some(error),
                        None,
                    );
                    break;
                }
                Err(error) => {
                    let report = probe::MonitoringReport {
                        evidence: Evidence::default(),
                        failures: vec![probe::StageFailure {
                            stage: "monitor",
                            error,
                        }],
                    };
                    let decision = policy.observe(&report);
                    publish_monitor(&status, intent.generation, attempts, report, decision.state);
                    if decision.reconnect {
                        attempts = attempts.saturating_add(1);
                        publish(
                            &status,
                            intent.generation,
                            Phase::Recovering,
                            attempts,
                            Some(error),
                            None,
                        );
                        break;
                    }
                    next_check = decision.retry_after;
                }
            }
        }
        running = Some(current);
    }
}

#[cfg(any(windows, test))]
type EndpointAnswers = std::collections::BTreeMap<String, Vec<std::net::IpAddr>>;

/// Bootstrap only VPN peers. Imported DNS policy continues to resolve user destinations.
#[cfg(any(windows, test))]
fn pin_endpoint_answers(
    document: &mut serde_json::Value,
    answers: EndpointAnswers,
) -> Result<Vec<std::net::IpAddr>> {
    let hosts = document["dns"]
        .as_object_mut()
        .ok_or(ConnectionError::Config)?
        .entry("hosts")
        .or_insert_with(|| serde_json::json!({}))
        .as_object_mut()
        .ok_or(ConnectionError::Config)?;
    let mut routes = std::collections::BTreeSet::new();
    for (host, addresses) in answers {
        let addresses: Vec<_> = addresses
            .into_iter()
            .filter(std::net::IpAddr::is_ipv4)
            .collect();
        routes.extend(addresses.iter().copied());
        if !addresses.is_empty()
            && host.parse::<std::net::IpAddr>().is_err()
            && !hosts.contains_key(&host)
            && !hosts.contains_key(&format!("full:{host}"))
        {
            hosts.insert(host, serde_json::json!(addresses));
        }
    }
    Ok(routes.into_iter().collect())
}

#[test]
fn bootstrap_pins_only_peer_ipv4_and_preserves_profile_overrides() {
    let mut doc = serde_json::json!({"dns":{"hosts":{"full:custom.test":"alias.test","other.test":"192.0.2.9"}}});
    let answers = [
        (
            "peer.test".to_owned(),
            vec!["192.0.2.1".parse().unwrap(), "::1".parse().unwrap()],
        ),
        ("custom.test".to_owned(), vec!["192.0.2.2".parse().unwrap()]),
    ]
    .into_iter()
    .collect();
    assert_eq!(pin_endpoint_answers(&mut doc, answers).unwrap().len(), 2);
    assert_eq!(
        doc["dns"]["hosts"],
        serde_json::json!({"full:custom.test":"alias.test","other.test":"192.0.2.9","peer.test":["192.0.2.1"]})
    );
}

struct Running {
    bundle: CoreBundle,
    plan: Plan,
    #[cfg(windows)]
    bootstrap: Option<(zeroize::Zeroizing<Vec<u8>>, Vec<std::net::IpAddr>)>,
    #[cfg(windows)]
    listener_pid: Option<u32>,
    #[cfg(windows)]
    uplink: windows_network::Uplink,
    core: Option<Process>,
    probe_monitor: probe::Monitor,
    #[cfg(windows)]
    tun: Option<broker::Client>,
    #[cfg(windows)]
    local_ready: bool,
    #[cfg(windows)]
    pending_broker: Option<tokio::task::JoinHandle<Result<broker::Client>>>,
    // Drop the job and its processes before removing a temporary config
    // even when a pending measurement future is cancelled by the GUI.
    work: WorkDir,
}
impl Running {
    fn plan(request: &Request) -> Result<Plan> {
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
        };
        plan.tun_spec(vec![]).validate()?;
        Ok(plan)
    }

    fn prepare(bundle: &CoreBundle, root: &std::path::Path, request: &Request) -> Result<Self> {
        let plan = Self::plan(request)?;
        let _endpoints = &plan.endpoints;
        let work = WorkDir::create(root)?;
        #[cfg(windows)]
        let uplink = windows_network::uplink_path().map_err(|_| ConnectionError::NetworkPending)?;
        #[cfg(windows)]
        let plan = {
            let mut plan = plan;
            let name = &uplink.name;
            for outbound in plan.core["outbounds"]
                .as_array_mut()
                .ok_or(ConnectionError::Config)?
            {
                let settings = &outbound["settings"];
                let remote_addrs: Vec<&str> = settings
                    .get("address")
                    .and_then(|v| v.as_str())
                    .into_iter()
                    .chain(["vnext", "servers"].into_iter().flat_map(|key| {
                        settings[key]
                            .as_array()
                            .into_iter()
                            .flatten()
                            .filter_map(|v| v["address"].as_str())
                    }))
                    .collect();
                let loopback_only = !remote_addrs.is_empty()
                    && remote_addrs.iter().all(|addr| {
                        addr.eq_ignore_ascii_case("localhost")
                            || addr
                                .parse::<std::net::IpAddr>()
                                .is_ok_and(|ip| ip.is_loopback())
                    });
                if loopback_only {
                    continue;
                }
                if !matches!(
                    outbound["protocol"].as_str(),
                    Some("blackhole" | "dns" | "loopback")
                ) && outbound.pointer("/proxySettings/tag").is_none()
                    && outbound
                        .pointer("/streamSettings/sockopt/dialerProxy")
                        .is_none()
                {
                    let sock = &mut outbound["streamSettings"]["sockopt"];
                    if sock.get("interface").is_none() {
                        sock["interface"] = serde_json::json!(name);
                    }
                }
            }
            plan
        };
        Ok(Self {
            bundle: bundle.clone(),
            work,
            plan,
            #[cfg(windows)]
            listener_pid: None,
            #[cfg(windows)]
            uplink,
            #[cfg(windows)]
            bootstrap: None,
            core: None,
            probe_monitor: probe::Monitor::default(),
            #[cfg(windows)]
            tun: None,
            #[cfg(windows)]
            local_ready: false,
            #[cfg(windows)]
            pending_broker: None,
        })
    }
    async fn launch_proxy(&mut self) -> Result<()> {
        if self.core.is_some() {
            return Ok(());
        }
        if self.plan.engine != Engine::Xray {
            return Err(ConnectionError::Config);
        }
        let bundle = self.bundle.clone();
        let verify = probe::measured("verify_core_files", async move {
            tokio::task::spawn_blocking(move || bundle.verify())
                .await
                .map_err(|_| ConnectionError::Integrity)?
        });
        #[cfg(windows)]
        let file = {
            if self.bootstrap.is_none() {
                let (_, answers) = tokio::try_join!(
                    verify,
                    probe::measured(
                        "endpoint_dns",
                        Self::resolve_tunnel_endpoints(&self.plan.endpoints)
                    )
                )?;
                let addresses = pin_endpoint_answers(&mut self.plan.core, answers)?;
                let bytes = zeroize::Zeroizing::new(
                    serde_json::to_vec(&self.plan.core).map_err(|_| ConnectionError::Config)?,
                );
                // Keep one compact zeroizing restart image, not two expanded
                // JSON trees and two persistent files per live profile.
                self.plan.core = serde_json::Value::Null;
                self.bootstrap = Some((bytes, addresses));
            } else {
                verify.await?;
                if !self.work.remove_config("profile.json") {
                    return Err(ConnectionError::Storage);
                }
            }
            self.listener_pid = None;
            let (bytes, _) = self.bootstrap.as_ref().ok_or(ConnectionError::Config)?;
            self.work.write_bytes("profile.json", bytes)?
        };
        #[cfg(not(windows))]
        let file = {
            verify.await?;
            if !self.work.remove_config("profile.json") {
                return Err(ConnectionError::Storage);
            }
            self.work.write("profile.json", &self.plan.core)?
        };
        let path = file.to_str().ok_or(ConnectionError::Storage)?;
        let exe = self.bundle.path("VpnBroker.exe");
        self.core = Some(Process::spawn(
            &exe,
            &["--profile-worker", path],
            &self.bundle.root,
        )?);
        Ok(())
    }

    async fn wait_proxy(&mut self) -> Result<()> {
        let deadline = tokio::time::Instant::now() + Duration::from_secs(25);
        let local_probe = (std::net::Ipv4Addr::LOCALHOST, self.plan.probe_port);
        loop {
            if !self.alive() {
                #[cfg(windows)]
                if self.core.as_ref().is_some_and(Process::rejected_profile) {
                    return Err(ConnectionError::NativeConfig);
                }
                return Err(ConnectionError::Process);
            }
            if tokio::time::Instant::now() >= deadline {
                return Err(ConnectionError::ProxyUnavailable);
            }
            #[cfg(windows)]
            {
                let ports = [self.plan.proxy_port, self.plan.probe_port];
                if let Some(pid) = windows_network::profile_owner(ports)? {
                    let child = self.core.as_ref().ok_or(ConnectionError::Process)?;
                    if !child.owns_child(pid) {
                        return Err(ConnectionError::Busy);
                    }
                    if self.listener_pid != Some(pid) {
                        let handshake = async {
                            let mut tcp = tokio::net::TcpStream::connect(local_probe)
                                .await
                                .map_err(|_| ConnectionError::ProxyUnavailable)?;
                            if windows_network::profile_owner(ports)? != Some(pid)
                                || !child.owns_child(pid)
                            {
                                return Err(ConnectionError::Busy);
                            }
                            probe::authenticate(
                                &mut tcp,
                                &self.plan.auth.username,
                                &self.plan.auth.password,
                            )
                            .await
                        };
                        tokio::time::timeout_at(
                            deadline.min(tokio::time::Instant::now() + Duration::from_secs(2)),
                            handshake,
                        )
                        .await
                        .map_err(|_| ConnectionError::ProxyUnavailable)??;
                        self.listener_pid = Some(pid);
                        if !self.work.remove_config("profile.json") {
                            crate::diagnostics::event(
                                "warn",
                                "connection",
                                "profile_removal_deferred",
                                serde_json::json!({}),
                            );
                        }
                    }
                    return Ok(());
                }
            }
            #[cfg(not(windows))]
            if matches!(
                tokio::time::timeout(
                    Duration::from_millis(40),
                    tokio::net::TcpStream::connect(local_probe)
                )
                .await,
                Ok(Ok(_))
            ) {
                return Ok(());
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    }
    async fn spawn_proxy(&mut self) -> Result<()> {
        self.launch_proxy().await?;
        self.wait_proxy().await
    }
    async fn first_proxy_response(&mut self) -> Result<u64> {
        let started = std::time::Instant::now();
        let first = probe::measured("proxy_https", probe::proxy(&self.plan)).await;
        if matches!(first, Err(ConnectionError::ProxyUnavailable)) && self.alive() {
            // A listening local socket can precede the first usable remote connection.
            probe::measured("proxy_https_retry", probe::proxy(&self.plan)).await?;
        } else {
            first?;
        }
        Ok(started.elapsed().as_millis().clamp(1, u64::MAX as u128) as u64)
    }
    async fn start_proxy(&mut self) -> Result<()> {
        self.spawn_proxy().await?;
        self.first_proxy_response().await?;
        probe::measured("proxy_dns_udp", probe::socks_udp(&self.plan)).await?;
        Ok(())
    }
    #[cfg(windows)]
    async fn resolve_tunnel_endpoints(endpoints: &[String]) -> Result<EndpointAnswers> {
        // A single imported document must not exhaust the blocking pool.
        // The resolver can outlive a timeout, so permits stay with the native call.
        static DNS_LIMIT: tokio::sync::Semaphore = tokio::sync::Semaphore::const_new(8);
        if endpoints.len() > 256 {
            return Err(ConnectionError::Config);
        }
        let mut answers = EndpointAnswers::new();
        let mut lookups = tokio::task::JoinSet::new();
        let deadline = tokio::time::Instant::now() + Duration::from_secs(3);
        for name in endpoints {
            if let Ok(ip) = name.parse::<std::net::Ipv4Addr>() {
                answers.insert(name.clone(), vec![ip.into()]);
                continue;
            }
            let host = name.clone();
            lookups.spawn(async move {
                let permit = DNS_LIMIT
                    .acquire()
                    .await
                    .map_err(|_| ConnectionError::Probe)?;
                tokio::task::spawn_blocking(move || {
                    let _permit = permit;
                    let ips = windows_network::endpoint_v4(host.clone());
                    (host, ips)
                })
                .await
                .map_err(|_| ConnectionError::Probe)
            });
        }
        while let Ok(Some(task)) = tokio::time::timeout_at(deadline, lookups.join_next()).await {
            let (name, ips) = task.map_err(|_| ConnectionError::Probe)??;
            answers.insert(name, ips);
        }
        Ok(answers)
    }
    async fn start(
        &mut self,
        status: &watch::Sender<Status>,
        generation: u64,
        attempt: u32,
    ) -> Result<Evidence> {
        #[cfg(windows)]
        let startup = std::time::Instant::now();
        publish(status, generation, Phase::Verifying, attempt, None, None);
        #[cfg(windows)]
        let endpoint_ips = {
            // Opening the authenticated broker may involve UAC and protected file
            // verification. Overlap it with DNS and worker startup; Configure is
            // still sent only after the local profile listener becomes ready.
            if self.pending_broker.is_none() {
                let bundle = self.bundle.clone();
                let previous = self.tun.clone();
                self.pending_broker =
                    Some(tokio::spawn(probe::measured("broker_ready", async move {
                        // Do not request elevation for an incomplete package.
                        tokio::task::spawn_blocking(move || bundle.verify())
                            .await
                            .map_err(|_| ConnectionError::Integrity)??;
                        broker::Client::prepare(previous, true).await
                    })));
            }
            probe::measured("launch_core", self.launch_proxy()).await?;
            self.bootstrap
                .as_ref()
                .ok_or(ConnectionError::Config)?
                .1
                .clone()
        };
        #[cfg(not(windows))]
        self.spawn_proxy().await?;
        #[cfg(windows)]
        {
            // The Xray core starts its own resolvers and balancer at launch.
            // Let them initialize on the physical network before installing TUN.
            if self.plan.engine == Engine::Xray {
                probe::measured("xray_listener", self.wait_proxy()).await?;
            }
            let spec = self.plan.tun_spec(endpoint_ips);
            if let Some(pending) = self.pending_broker.as_mut() {
                let result = pending.await.map_err(|_| ConnectionError::Broker)?;
                self.pending_broker = None;
                self.tun = Some(result?);
            }
            let client = self.tun.as_mut().ok_or(ConnectionError::Broker)?;
            probe::measured("configure_tun", client.configure(spec)).await?;
            let deadline = tokio::time::Instant::now() + Duration::from_secs(25);
            // Wait for Windows to select the TUN before doing external checks.
            probe::measured("wait_tun_route", async {
                let mut next_ping = tokio::time::Instant::now();
                loop {
                    if !self.alive() {
                        return Err(ConnectionError::Process);
                    }
                    if matches!(
                        windows_network::verify_mode(
                            self.plan.policy.split_mode == plan::SplitMode::Only
                        ),
                        Ok((true, true))
                    ) {
                        let client = self.tun.as_mut().ok_or(ConnectionError::Broker)?;
                        tokio::time::timeout_at(deadline, client.startup_ping(attempt == 0))
                            .await
                            .map_err(|_| ConnectionError::Timeout)??;
                        return tokio::time::timeout_at(deadline, self.wait_proxy())
                            .await
                            .map_err(|_| ConnectionError::Timeout)?;
                    }
                    let now = tokio::time::Instant::now();
                    if now >= deadline {
                        return Err(ConnectionError::TunUnavailable);
                    }
                    if now >= next_ping {
                        let tun = self.tun.as_mut().ok_or(ConnectionError::Broker)?;
                        tokio::time::timeout_at(
                            deadline.min(now + Duration::from_secs(3)),
                            tun.startup_ping(attempt == 0),
                        )
                        .await
                        .map_err(|_| ConnectionError::Timeout)??;
                        next_ping = now + Duration::from_millis(250);
                    }
                    tokio::time::sleep(Duration::from_millis(25)).await;
                }
            })
            .await?;
            self.local_ready = true;
            crate::diagnostics::event(
                "info",
                "connection",
                "local_tun_ready",
                serde_json::json!({"generation":generation,"elapsed_ms":startup.elapsed().as_millis()}),
            );
            Ok(Evidence {
                adapter: true,
                route: true,
                ..Evidence::default()
            })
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
    async fn wait_for_next_check(&mut self, delay: Duration) -> Result<()> {
        let deadline = tokio::time::Instant::now() + delay;
        loop {
            if !self.alive() {
                return Err(ConnectionError::Process);
            }
            let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
            if remaining.is_zero() {
                return Ok(());
            }
            tokio::time::sleep(remaining.min(Duration::from_secs(1))).await;
        }
    }
    async fn monitoring(&mut self) -> Result<probe::MonitoringReport> {
        if !self.alive() {
            return Err(ConnectionError::Process);
        }
        #[cfg(windows)]
        if let Some(tun) = &mut self.tun {
            // IPC timeout alone does not prove the broker died. The monitoring
            // policy confirms transient failures before rebuilding a tunnel.
            let ping = probe::measured("broker_ping", async {
                tokio::time::timeout(Duration::from_secs(3), tun.ping())
                    .await
                    .map_err(|_| ConnectionError::Timeout)?
            })
            .await;
            match ping {
                Ok(()) => {}
                Err(error @ (ConnectionError::Broker | ConnectionError::Process)) => {
                    return Err(error)
                }
                Err(error) => {
                    return Ok(probe::MonitoringReport {
                        evidence: Evidence::default(),
                        failures: vec![probe::StageFailure {
                            stage: "broker_ping",
                            error,
                        }],
                    })
                }
            }
        } else {
            return Err(ConnectionError::Broker);
        }
        // Probe monitor has an eight-second cap and retains completed stages.
        // An extra second lets its own deadline return the partial report first.
        match tokio::time::timeout(Duration::from_secs(9), self.probe_monitor.check(&self.plan))
            .await
        {
            Ok(report) => Ok(report),
            Err(_) => Ok(probe::MonitoringReport {
                evidence: Evidence::default(),
                failures: vec![probe::StageFailure {
                    stage: "monitor_deadline",
                    error: ConnectionError::Timeout,
                }],
            }),
        }
    }

    async fn release_profile(&mut self) -> Result<()> {
        if let Some(core) = self.core.as_mut() {
            probe::measured("stop_profile_worker", core.stop()).await?;
            #[cfg(windows)]
            probe::measured(
                "release_profile_ports",
                windows_network::wait_for_profile_ports(
                    [self.plan.proxy_port, self.plan.probe_port],
                    self.listener_pid,
                ),
            )
            .await?;
            self.core.take();
        }
        Ok(())
    }

    async fn stop(&mut self) -> Result<()> {
        self.stop_with_reuse(true).await
    }
    async fn stop_with_reuse(&mut self, reuse_adapter: bool) -> Result<()> {
        #[cfg(not(windows))]
        let _ = reuse_adapter;
        let mut failed = false;
        #[cfg(windows)]
        if let Some(pending) = self.pending_broker.take() {
            // An unopened channel has never received Configure. Dropping it
            // closes the pipe even if Windows is still displaying the UAC prompt.
            pending.abort();
            let _ = pending.await;
        }
        #[cfg(windows)]
        if let Some(tun) = self.tun.as_mut() {
            let result = probe::measured(
                "stop_tun_and_routes",
                tun.stop(self.local_ready && reuse_adapter),
            )
            .await;
            if result.is_err() {
                tokio::time::sleep(Duration::from_millis(150)).await;
            }
            if result.is_ok()
                || probe::measured("retry_stop_tun_and_routes", tun.stop(false))
                    .await
                    .is_ok()
            {
                self.tun.take();
            } else {
                failed = true;
            }
        }
        failed |= self.release_profile().await.is_err();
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
    let result = tokio::time::timeout(Duration::from_secs(15), async {
        running.spawn_proxy().await?;
        running.first_proxy_response().await
    })
    .await
    .unwrap_or(Err(ConnectionError::Timeout));
    let cleanup = running.stop().await;
    cleanup.and(result)
}

/// Native core syntax checks only: no TUN process, driver or routes are started.
pub async fn validate(bundle: CoreBundle, root: PathBuf, request: Request) -> Result<()> {
    // Validation is offline even when Windows currently has no uplink.
    let plan = Running::plan(&request)?;
    if plan.engine != Engine::Xray {
        return Err(ConnectionError::Config);
    }
    let verified = bundle.clone();
    tokio::task::spawn_blocking(move || verified.verify())
        .await
        .map_err(|_| ConnectionError::Integrity)??;
    let work = WorkDir::create(&root)?;
    let exe = bundle.path("xray.exe");
    let tun = plan.tun_spec(vec![]).document()?;
    for (name, doc) in [("core.json", &plan.core), ("tun.json", &tun)] {
        let file = work.write(name, doc)?;
        let path = file.to_str().ok_or(ConnectionError::Storage)?;
        let mut child = Process::spawn(&exe, &["run", "-test", "-config", path], &bundle.root)?;
        let accepted = child.wait(Duration::from_secs(15)).await?;
        drop(child);
        if !work.remove_config(name) {
            return Err(ConnectionError::Storage);
        }
        if !accepted {
            return Err(ConnectionError::NativeConfig);
        }
    }
    Ok(())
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

#[cfg(all(windows, test))]
mod official_worker_tests {
    use super::*;
    use crate::{
        library::{Library, STORAGE_KEY},
        store::{Dpapi, Store},
    };
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    fn loopback_fixture(domain_count: usize) -> Request {
        let domains: Vec<_> = (0..domain_count)
            .map(|n| format!("full:service-{n}.synthetic.example.test"))
            .collect();
        let mut doc = serde_json::json!({
            "outbounds":[{"tag":"fixture","protocol":"socks","settings":{"servers":[{"address":"127.0.0.1","port":9}]}},
                         {"tag":"deny","protocol":"blackhole"}]
        });
        if domain_count > 0 {
            doc["routing"] = serde_json::json!({"domainStrategy":"AsIs","rules":[
                {"type":"field","domain":domains,"outboundTag":"deny"}
            ]});
        }
        let bytes = serde_json::to_vec(&doc).unwrap();
        Request {
            profile: idrug_core::subscription::parse_subscription(&bytes)
                .unwrap()
                .profiles
                .remove(0),
            policy: NetworkPolicy::default(),
        }
    }

    #[tokio::test]
    #[ignore = "uses the packaged Windows Xray and a local-only synthetic profile"]
    async fn worker_rejects_bad_profile_without_restarting_it_forever() {
        let bundle =
            CoreBundle::new(std::env::var_os("IDRUG_TEST_CORE_DIR").unwrap().into()).unwrap();
        let temp = WorkDir::create(&std::env::temp_dir()).unwrap();
        let mut run = Running::prepare(&bundle, &temp.path, &loopback_fixture(0)).unwrap();
        run.plan.core["outbounds"][0]["protocol"] = serde_json::json!("unsupported-test-protocol");
        assert_eq!(run.spawn_proxy().await, Err(ConnectionError::NativeConfig));
        run.stop().await.unwrap();
        let dir = run.work.path.clone();
        drop(run);
        assert!(!dir.exists());
    }

    #[tokio::test]
    #[ignore = "uses the packaged Windows Xray and a local-only synthetic profile"]
    async fn worker_restart_reuses_ports_and_removes_plaintext_before_stop() {
        let bundle =
            CoreBundle::new(std::env::var_os("IDRUG_TEST_CORE_DIR").unwrap().into()).unwrap();
        let temp = WorkDir::create(&std::env::temp_dir()).unwrap();
        let mut run = Running::prepare(&bundle, &temp.path, &loopback_fixture(500)).unwrap();
        let ports = [run.plan.proxy_port, run.plan.probe_port];
        let unrelated = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let peer = tokio::net::TcpStream::connect(unrelated.local_addr().unwrap())
            .await
            .unwrap();
        let (mut client, _) = unrelated.accept().await.unwrap();
        for round in 1..=3u8 {
            run.spawn_proxy().await.unwrap();
            assert!(run.plan.core.is_null());
            assert!(!run.work.path.join("core.json").exists());
            assert!(!run.work.path.join("profile.json").exists());
            let owner = windows_network::profile_owner(ports).unwrap().unwrap();
            let process = run.core.as_ref().unwrap();
            assert!(process.owns_child(owner));
            assert!(!process.owns_child(std::process::id()));
            run.release_profile().await.unwrap();
            assert_eq!(windows_network::profile_owner(ports).unwrap(), None);
            peer.writable().await.unwrap();
            assert_eq!(peer.try_write(&[round]).unwrap(), 1);
            assert_eq!(client.read_u8().await.unwrap(), round);
        }
        run.stop().await.unwrap();
        let dir = run.work.path.clone();
        drop(run);
        assert!(!dir.exists());
    }

    #[tokio::test]
    #[ignore = "local release measurement only, no TUN and no upstream requests"]
    async fn benchmark_profile_listener() {
        let bundle =
            CoreBundle::new(std::env::var_os("IDRUG_TEST_CORE_DIR").unwrap().into()).unwrap();
        let temp = WorkDir::create(&std::env::temp_dir()).unwrap();
        let clock = std::time::Instant::now();
        bundle.verify().unwrap();
        println!("initial_verify_ms={}", clock.elapsed().as_millis());
        let rounds = std::env::var("IDRUG_TEST_ROUNDS")
            .ok()
            .and_then(|v| v.parse::<usize>().ok())
            .unwrap_or(3)
            .clamp(1, 30);
        for round in 0..rounds {
            let mut cases = [0, 5000, 50_000];
            if round % 2 == 1 {
                cases.reverse();
            }
            for rules in cases {
                let request = loopback_fixture(rules);
                let start = std::time::Instant::now();
                let mut run = Running::prepare(&bundle, &temp.path, &request).unwrap();
                let prepared = start.elapsed().as_micros();
                run.launch_proxy().await.unwrap();
                let launched = start.elapsed().as_micros();
                run.wait_proxy().await.unwrap();
                let accepted = start.elapsed().as_micros();
                run.stop().await.unwrap();
                let stop = start.elapsed().as_micros();
                println!("listener_sample,{round},{rules},{prepared},{launched},{accepted},{stop}");
            }
        }
    }

    #[tokio::test]
    #[ignore = "requires the assembled Windows runtime directory"]
    async fn mixed_routes_send_main_and_probe_to_the_expected_loopback_peer() {
        use tokio::io::{AsyncBufReadExt, BufReader};
        use tokio::net::TcpListener;
        async fn upstream(label: &'static str) -> u16 {
            let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let port = listener.local_addr().unwrap().port();
            tokio::spawn(async move {
                loop {
                    let (stream, _) = listener.accept().await.unwrap();
                    tokio::spawn(async move {
                        let mut stream = BufReader::new(stream);
                        for handshake in [true, false] {
                            let mut line = String::new();
                            if stream.read_line(&mut line).await.unwrap() == 0 {
                                return;
                            }
                            if handshake {
                                assert!(line.starts_with("CONNECT "));
                            } else {
                                assert!(line.starts_with("GET "));
                            }
                            loop {
                                line.clear();
                                if stream.read_line(&mut line).await.unwrap() == 0 {
                                    return;
                                }
                                if line == "\r\n" {
                                    break;
                                }
                            }
                            if handshake {
                                stream
                                    .get_mut()
                                    .write_all(b"HTTP/1.1 200 Connection Established\r\n\r\n")
                                    .await
                                    .unwrap();
                            } else {
                                let response = format!("HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}", label.len(), label);
                                stream
                                    .get_mut()
                                    .write_all(response.as_bytes())
                                    .await
                                    .unwrap();
                            }
                        }
                    });
                }
            });
            port
        }
        let first = upstream("default").await;
        let second = upstream("service").await;
        let fixture = serde_json::json!({
            "outbounds":[
                {"protocol":"http","tag":"a","settings":{"servers":[{"address":"127.0.0.1","port":first}]}},
                {"protocol":"http","tag":"b","settings":{"servers":[{"address":"127.0.0.1","port":second}]}}
            ],
            "routing":{"domainStrategy":"AsIs","rules":[
                {"type":"field","domain":["full:shared.example"],"outboundTag":"a"},
                {"type":"field","domain":["full:shared.example","full:service.example"],"outboundTag":"b"},
                {"type":"field","domain":["full:tail.example"],"outboundTag":"a"}
            ]}
        });
        let mut batch =
            idrug_core::subscription::parse_subscription(&serde_json::to_vec(&fixture).unwrap())
                .unwrap();
        let bundle =
            CoreBundle::new(std::env::var_os("IDRUG_TEST_CORE_DIR").unwrap().into()).unwrap();
        let temp = WorkDir::create(&std::env::temp_dir()).unwrap();
        let mut run = Running::prepare(
            &bundle,
            &temp.path,
            &Request {
                profile: batch.profiles.pop().unwrap(),
                policy: NetworkPolicy::default(),
            },
        )
        .unwrap();
        run.spawn_proxy().await.unwrap();
        let _ = rustls::crypto::ring::default_provider().install_default();
        for port in [run.plan.proxy_port, run.plan.probe_port] {
            let proxy = reqwest::Proxy::all(format!("socks5h://127.0.0.1:{port}"))
                .unwrap()
                .basic_auth(&run.plan.auth.username, &run.plan.auth.password);
            let client = crate::http::client_builder()
                .no_proxy()
                .proxy(proxy)
                .timeout(Duration::from_secs(4))
                .build()
                .unwrap();
            for (domain, expected) in [
                ("shared", "default"),
                ("service", "service"),
                ("tail", "default"),
                ("other", "default"),
            ] {
                let response = client
                    .get(format!("http://{domain}.example/"))
                    .send()
                    .await
                    .unwrap();
                assert_eq!(response.text().await.unwrap(), expected, "{domain}");
            }
        }
        run.stop().await.unwrap();
    }

    #[tokio::test]
    #[ignore = "requires the assembled Windows runtime directory"]
    async fn selected_library_profile_starts_authenticated_official_worker() {
        let bundle =
            CoreBundle::new(std::env::var_os("IDRUG_TEST_CORE_DIR").unwrap().into()).unwrap();
        let temp = WorkDir::create(&std::env::temp_dir()).unwrap();
        let store = Store::load(
            temp.path.join("state.json"),
            Arc::new(Dpapi),
            [STORAGE_KEY.to_owned()],
        )
        .unwrap();
        let library = Library::new(Arc::new(std::sync::Mutex::new(store))).unwrap();
        library.import("Offline fixture",br#"{"outbounds":[{"tag":"test","protocol":"socks","settings":{"servers":[{"address":"127.0.0.1","port":9}]}}]}"#).unwrap();
        let id = library.entries().unwrap()[0].id.clone();
        library.select(&id).unwrap();
        let profile = library
            .profile(&library.selected().unwrap().unwrap())
            .unwrap();
        let mut run = Running::prepare(
            &bundle,
            &temp.path,
            &Request {
                profile,
                policy: NetworkPolicy::default(),
            },
        )
        .unwrap();
        run.spawn_proxy().await.unwrap();
        let addr = (std::net::Ipv4Addr::LOCALHOST, run.plan.probe_port);
        let mut s = tokio::net::TcpStream::connect(addr).await.unwrap();
        s.write_all(&[5, 1, 2]).await.unwrap();
        let mut reply = [0; 2];
        s.read_exact(&mut reply).await.unwrap();
        assert_eq!(reply, [5, 2]);
        drop(s);
        run.stop().await.unwrap();
        assert!(tokio::net::TcpStream::connect(addr).await.is_err());
    }
}

#[cfg(test)]
mod cleanup_tests {
    use super::*;

    #[tokio::test(start_paused = true)]
    async fn shutdown_rejects_late_connect_and_shares_an_ongoing_disconnect() {
        let (tx, mut inbox) = watch::channel(Intent {
            generation: 0,
            shutdown: false,
            request: None,
        });
        let (status, view) = watch::channel(Status::default());
        let client = Connection {
            bundle: CoreBundle::new(std::env::temp_dir()).unwrap(),
            intents: Arc::new(Mutex::new(Control::new(tx))),
            status: view,
        };
        let request = Request {
            profile: idrug_core::subscription::parse_subscription(
                br#"{"outbounds":[{"protocol":"socks","settings":{"servers":[{"address":"127.0.0.1","port":9}]}}]}"#
            ).unwrap().profiles.remove(0),
            policy: NetworkPolicy::default(),
        };
        let exiting = client.clone();
        let result = tokio::spawn(async move { exiting.shutdown().await });
        inbox.changed().await.unwrap();
        let stop = inbox.borrow_and_update().generation;
        assert!(inbox.borrow().shutdown);
        assert_eq!(
            client.connect(request.clone()),
            Err(ConnectionError::Cancelled)
        );
        let other = client.clone();
        let account = tokio::spawn(async move { other.disconnect().await });
        tokio::task::yield_now().await;
        assert_eq!(inbox.borrow().generation, stop);
        publish(&status, stop, Phase::Idle, 0, None, None);
        assert_eq!(result.await.unwrap(), Ok(()));
        assert_eq!(account.await.unwrap(), Ok(()));
        assert_eq!(
            client.connect(request.clone()),
            Err(ConnectionError::Cancelled)
        );
        client.cancel_shutdown();
        assert_eq!(client.connect(request), Ok(stop + 1));
    }

    #[tokio::test(start_paused = true)]
    async fn disconnect_can_retry_after_an_unconfirmed_stop() {
        let (intents, mut inbox) = watch::channel(Intent {
            generation: 0,
            shutdown: false,
            request: None,
        });
        let (status, view) = watch::channel(Status::default());
        let client = Connection {
            bundle: CoreBundle::new(std::env::temp_dir()).unwrap(),
            intents: Arc::new(Mutex::new(Control::new(intents))),
            status: view,
        };
        let actor = tokio::spawn(async move {
            inbox.changed().await.unwrap();
            let first = inbox.borrow_and_update().generation;
            assert!(wait_for_cleanup_retry(&mut inbox, &status, first, 0).await);
            let retry = inbox.borrow_and_update().generation;
            assert!(retry > first);
            publish(&status, retry, Phase::Idle, 0, None, None);
        });
        assert_eq!(client.disconnect().await, Err(ConnectionError::Cleanup));
        assert_eq!(client.disconnect().await, Ok(()));
        actor.await.unwrap();
    }
}
