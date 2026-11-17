//! Shared executor used by the native desktop and CLI. No UI-owned core processes.
#[cfg(windows)]
mod broker;
mod bundle;
mod health;
#[cfg(test)]
mod health_tests;
pub mod plan;
#[cfg(windows)]
mod privileged_storage;
mod probe;
mod process;
#[cfg(windows)]
pub(crate) mod windows_network;
pub use bundle::CoreBundle;
use bundle::WorkDir;
pub use health::{Health, HealthIssue, HealthState};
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
#[derive(Clone, Copy, Debug, Error, PartialEq, Eq, Serialize, serde::Deserialize)]
#[serde(rename_all = "snake_case")]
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
fn requires_user_action(error: ConnectionError) -> bool {
    matches!(
        error,
        ConnectionError::Integrity
            | ConnectionError::Policy
            | ConnectionError::NativeConfig
            | ConnectionError::Broker
            | ConnectionError::WindowsRequired
            | ConnectionError::Busy
            | ConnectionError::Cleanup
    )
}

#[cfg(test)]
mod retry_policy_tests {
    use super::*;

    #[test]
    fn transient_tun_and_timeout_failures_are_retried() {
        for issue in [
            ConnectionError::TunUnavailable,
            ConnectionError::Timeout,
            ConnectionError::ProxyUnavailable,
            ConnectionError::Process,
        ] {
            assert!(!requires_user_action(issue));
        }
    }

    #[test]
    fn uac_integrity_and_unconfirmed_cleanup_are_terminal() {
        for issue in [
            ConnectionError::Broker,
            ConnectionError::Integrity,
            ConnectionError::NativeConfig,
            ConnectionError::Cleanup,
            ConnectionError::Busy,
        ] {
            assert!(requires_user_action(issue));
        }
    }
}

fn startup_exit_error(engine: Engine, code: Option<u32>) -> ConnectionError {
    // Xray's command runner uses 23 for configuration/build failures. Retrying
    // the same rejected GeoSite/config document cannot repair it. Other exits
    // remain process failures: do not mislabel crashes as invalid profiles.
    if engine == Engine::Xray && code == Some(23) {
        ConnectionError::NativeConfig
    } else {
        ConnectionError::Process
    }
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
    log_receipts: watch::Receiver<Option<LogReceipt>>,
}

#[derive(Clone, Copy)]
struct LogReceipt {
    generation: u64,
    phase: Phase,
    written: bool,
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
        let (log_done, log_receipts) = watch::channel(None);
        let log_root = state_root.parent().unwrap_or(&state_root).to_owned();
        tokio::spawn(async move {
            while logs.changed().await.is_ok() {
                let snapshot = logs.borrow_and_update().clone();
                let written = write_log(&log_root, &snapshot).await.is_ok();
                log_done.send_replace(Some(LogReceipt {
                    generation: snapshot.generation,
                    phase: snapshot.phase,
                    written,
                }));
            }
        });
        tokio::spawn(run(bundle, state_root, rx, status));
        Self {
            intents: Arc::new(Mutex::new(tx)),
            status: view,
            log_receipts,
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
        let phase = tokio::time::timeout(Duration::from_secs(40), async {
            loop {
                let s = view.borrow_and_update().clone();
                if s.generation > generation {
                    return Err(ConnectionError::Cancelled);
                }
                if s.generation == generation {
                    match s.phase {
                        Phase::Idle | Phase::Failed => return Ok(s.phase),
                        _ => {}
                    }
                }
                view.changed().await.map_err(|_| ConnectionError::Cleanup)?;
            }
        })
        .await
        .map_err(|_| ConnectionError::Cleanup)??;
        // Log flushing has its own bounded budget, outside the network cleanup
        // deadline: slow diagnostics cannot invalidate completed cleanup.
        self.flush_terminal_log(generation, phase).await;
        if self.status.borrow().generation > generation {
            return Err(ConnectionError::Cancelled);
        }
        if phase == Phase::Idle {
            Ok(())
        } else {
            Err(ConnectionError::Cleanup)
        }
    }

    /// The writer remains asynchronous during connection transitions. Only
    /// shutdown waits briefly for its final snapshot; diagnostics cannot turn
    /// successful route cleanup into a false cleanup failure.
    async fn flush_terminal_log(&self, generation: u64, phase: Phase) {
        let mut receipts = self.log_receipts.clone();
        let completed = tokio::time::timeout(Duration::from_secs(2), async {
            loop {
                let receipt = *receipts.borrow_and_update();
                if let Some(receipt) = receipt {
                    if receipt.generation > generation
                        || (receipt.generation == generation && receipt.phase == phase)
                    {
                        return receipt.written;
                    }
                }
                if receipts.changed().await.is_err() {
                    return false;
                }
            }
        })
        .await;
        if completed != Ok(true) {
            crate::diagnostics::event(
                "warn",
                "connection",
                "log_flush_incomplete",
                serde_json::json!({"generation":generation,"phase":phase}),
            );
        }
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
    file.write_all(&bytes).await?;
    file.flush().await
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
        health: if phase == Phase::Connected {
            let now = unix_ms();
            Health {
                state: HealthState::Healthy,
                checked_at_unix_ms: Some(now),
                last_success_unix_ms: Some(now),
                issues: Vec::new(),
            }
        } else {
            Health::default()
        },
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
    // A lifecycle that remains Connected still requires fresh proof of the
    // actual TUN data path. A successful local SOCKS probe alone is insufficient.
    let phase = if matches!(state, HealthState::Healthy | HealthState::Degraded)
        && report.fresh_tun_working()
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
    #[cfg(windows)]
    let mut warmup_task: Option<tokio::task::JoinHandle<Result<broker::Client>>> =
        if bundle.path("wintun.dll").is_file() {
            Some(tokio::spawn(broker::Client::warmup()))
        } else {
            None
        };
    'connection: loop {
        #[cfg(windows)]
        if reusable_broker.is_none() {
            if let Some(task) = &warmup_task {
                if task.is_finished() {
                    if let Some(task) = warmup_task.take() {
                        if let Ok(Ok(client)) = task.await {
                            reusable_broker = Some(client);
                        }
                    }
                }
            }
        }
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
            // Stop the elevated TUN and the local proxy core concurrently, and
            // keep the verified broker across AWG/VLESS switches and disconnects.
            #[cfg(windows)]
            let stop_result = match previous.stop_preserving_broker().await {
                Ok(broker) => {
                    if broker.is_some() {
                        reusable_broker = broker;
                    }
                    Ok(())
                }
                Err(e) => Err(e),
            };
            #[cfg(not(windows))]
            let stop_result = previous.stop().await;
            if let Err(e) = stop_result {
                crate::diagnostics::event(
                    "error",
                    "connection",
                    "previous_stop_failed",
                    serde_json::json!({"error": e.to_string()}),
                );
                #[cfg(windows)]
                {
                    reusable_broker = None;
                }
                // Fail closed on uncertain cleanup; do not overlap TUN owners.
                publish(
                    &status,
                    intent.generation,
                    Phase::Failed,
                    attempts,
                    Some(ConnectionError::Cleanup),
                    None,
                );
                if intents.changed().await.is_err() {
                    return;
                }
                attempts = 0;
                continue;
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
            if reusable_broker.is_none() {
                if let Some(task) = warmup_task.take() {
                    if let Ok(Ok(client)) = task.await {
                        reusable_broker = Some(client);
                    }
                }
            }
            current.tun = reusable_broker.take();
        }
        let result = tokio::select! {
            biased;
            change = intents.changed() => {
                #[cfg(windows)]
                let stopped = match current.stop_preserving_broker().await {
                    Ok(broker) => {
                        if broker.is_some() {
                            reusable_broker = broker;
                        }
                        Ok(())
                    }
                    Err(e) => Err(e),
                };
                #[cfg(not(windows))]
                let stopped = current.stop().await;
                if stopped.is_err() {
                    #[cfg(windows)]
                    {
                        reusable_broker = None;
                    }
                    publish(
                        &status,
                        intents.borrow().generation,
                        Phase::Failed,
                        attempts,
                        Some(ConnectionError::Cleanup),
                        None,
                    );
                    if change.is_err() { return; }
                    attempts = 0;
                    continue;
                }
                if change.is_err() { return; }
                attempts = 0;
                continue;
            },
            result = current.start(&status, intent.generation, attempts) => result
        };
        if intents.borrow().generation != intent.generation {
            attempts = 0;
            running = Some(current);
            continue;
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
                #[cfg(windows)]
                let cleanup_res = match current.stop_preserving_broker().await {
                    Ok(broker) => {
                        if !requires_user_action(error) && broker.is_some() {
                            reusable_broker = broker;
                        }
                        Ok(())
                    }
                    Err(e) => Err(e),
                };
                #[cfg(not(windows))]
                let cleanup_res = current.stop().await;
                if let Err(cleanup_err) = cleanup_res {
                    #[cfg(windows)]
                    {
                        reusable_broker = None;
                    }
                    crate::diagnostics::event(
                        "error",
                        "connection",
                        "cleanup_after_start_failed",
                        serde_json::json!({
                            "cleanup_error": cleanup_err.to_string(),
                            "original_error": error.to_string()
                        }),
                    );
                    publish(
                        &status,
                        intent.generation,
                        Phase::Failed,
                        attempts,
                        Some(ConnectionError::Cleanup),
                        None,
                    );
                    if intents.changed().await.is_err() {
                        return;
                    }
                    attempts = 0;
                    continue;
                }
                // Do not repeat cancelled UAC, bad imports or integrity failures.
                // Transient TUN/verification timeouts are safe to retry after
                // confirmed cleanup, with exponential backoff.
                if requires_user_action(error) {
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
        let mut policy = health::Policy::with_startup_grace(health::STARTUP_GRACE);
        let mut next_check = health::NORMAL_INTERVAL;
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
                break;
            }
            if health::delayed_wake(wait_started.elapsed(), next_check) {
                current.probe_monitor.invalidate();
                policy.reset_after_resume();
                publish_stale(&status, intent.generation, attempts);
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
            match result {
                Ok(report) => {
                    let decision = policy.observe(&report);
                    let error = report.error().unwrap_or(ConnectionError::TunUnavailable);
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

struct Running {
    bundle: CoreBundle,
    work: WorkDir,
    plan: Plan,
    core_path: PathBuf,
    core: Option<Process>,
    probe_monitor: probe::Monitor,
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
            probe_monitor: probe::Monitor::default(),
            #[cfg(windows)]
            tun: None,
            #[cfg(windows)]
            active_spec: None,
            #[cfg(windows)]
            pending_broker: None,
        })
    }
    fn spawn_core(&mut self) -> Result<()> {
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
        Ok(())
    }
    async fn start_proxy(&mut self) -> Result<()> {
        let bundle = self.bundle.clone();
        tokio::task::spawn_blocking(move || bundle.verify())
            .await
            .map_err(|_| ConnectionError::Integrity)??;
        self.spawn_core()?;
        let deadline = tokio::time::Instant::now() + Duration::from_secs(25);
        let local_probe = (std::net::Ipv4Addr::LOCALHOST, self.plan.probe_port);
        loop {
            if !self.alive() {
                let code = self
                    .core
                    .as_mut()
                    .and_then(|process| process.exit_code().ok().flatten());
                return Err(startup_exit_error(self.plan.engine, code));
            }
            if tokio::net::TcpStream::connect(local_probe).await.is_ok() {
                break;
            }
            if tokio::time::Instant::now() >= deadline {
                return Err(ConnectionError::ProxyUnavailable);
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        let (https_res, _udp_res) = tokio::join!(
            probe::measured("proxy_https", probe::proxy(&self.plan)),
            probe::measured("proxy_dns_udp", probe::socks_udp(&self.plan)),
        );
        if https_res.is_err() {
            tokio::time::sleep(Duration::from_millis(40)).await;
            probe::measured("proxy_https", probe::proxy(&self.plan)).await?;
        }
        Ok(())
    }
    async fn start(
        &mut self,
        status: &watch::Sender<Status>,
        generation: u64,
        attempt: u32,
    ) -> Result<Evidence> {
        publish(status, generation, Phase::Verifying, attempt, None, None);
        #[cfg(windows)]
        {
            let bundle = self.bundle.clone();
            tokio::task::spawn_blocking(move || bundle.verify())
                .await
                .map_err(|_| ConnectionError::Integrity)??;
            self.spawn_core()?;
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

            // Bring up the local core listener and the elevated Wintun interface
            // concurrently so connection establishment does not pay both startup
            // latencies sequentially.
            let core = &mut self.core;
            let tun = &mut self.tun;
            let pending_broker = &mut self.pending_broker;
            let plan = &self.plan;
            let probe_monitor = &mut self.probe_monitor;
            let tun_done = std::sync::atomic::AtomicBool::new(false);

            let core_fut = async {
                let deadline = tokio::time::Instant::now() + Duration::from_secs(25);
                let local_probe = (std::net::Ipv4Addr::LOCALHOST, plan.probe_port);
                loop {
                    let alive = core.as_mut().is_some_and(|p| p.alive().unwrap_or(false));
                    if !alive {
                        let code = core
                            .as_mut()
                            .and_then(|process| process.exit_code().ok().flatten());
                        return Err(startup_exit_error(plan.engine, code));
                    }
                    if tokio::net::TcpStream::connect(local_probe).await.is_ok() {
                        break;
                    }
                    if tokio::time::Instant::now() >= deadline {
                        return Err(ConnectionError::ProxyUnavailable);
                    }
                    tokio::time::sleep(Duration::from_millis(10)).await;
                }
                // If the core is ready before Wintun finishes coming up (e.g. AWG),
                // pre-populate the DNS cache over SOCKS so the first TUN check runs
                // DNS and HTTPS concurrently.
                if !tun_done.load(std::sync::atomic::Ordering::Acquire) {
                    if let Ok(Ok(answer)) = tokio::time::timeout(
                        Duration::from_millis(220),
                        probe::socks_dns_answer(plan),
                    )
                    .await
                    {
                        probe_monitor.remember_answer(answer);
                    }
                }
                Ok::<(), ConnectionError>(())
            };

            let tun_fut = async {
                let res: Result<()> = if let Some(client) = tun.as_mut() {
                    match client.configure(spec.clone()).await {
                        Ok(()) => Ok(()),
                        Err(ConnectionError::Broker | ConnectionError::Process) => {
                            *tun = None;
                            *pending_broker = Some(tokio::spawn(broker::Client::start(spec)));
                            let result = pending_broker
                                .as_mut()
                                .ok_or(ConnectionError::Broker)?
                                .await
                                .map_err(|_| ConnectionError::Broker)?;
                            *pending_broker = None;
                            *tun = Some(result?);
                            Ok(())
                        }
                        Err(e) => Err(e),
                    }
                } else {
                    *pending_broker = Some(tokio::spawn(broker::Client::start(spec)));
                    let result = pending_broker
                        .as_mut()
                        .ok_or(ConnectionError::Broker)?
                        .await
                        .map_err(|_| ConnectionError::Broker)?;
                    *pending_broker = None;
                    *tun = Some(result?);
                    Ok(())
                };
                tun_done.store(true, std::sync::atomic::Ordering::Release);
                res
            };

            let (core_res, tun_res) = tokio::join!(core_fut, tun_fut);
            core_res?;
            tun_res?;

            let deadline = tokio::time::Instant::now() + Duration::from_secs(45);
            loop {
                let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
                if remaining.is_zero() {
                    return Err(ConnectionError::Timeout);
                }
                match tokio::time::timeout(remaining, self.health()).await {
                    Ok(Ok(e)) => return Ok(e),
                    Ok(Err(e)) => {
                        if tokio::time::Instant::now() >= deadline {
                            return Err(e);
                        }
                        tokio::time::sleep(Duration::from_millis(60)).await;
                    }
                    Err(_) => return Err(ConnectionError::Timeout),
                }
            }
        }
        #[cfg(not(windows))]
        {
            self.start_proxy().await?;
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
                tokio::time::timeout(Duration::from_secs(5), tun.ping())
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

    #[cfg(windows)]
    async fn health(&mut self) -> Result<Evidence> {
        let report = self.monitoring().await?;
        if report.complete() {
            Ok(report.evidence)
        } else {
            Err(report.error().unwrap_or(ConnectionError::TunUnavailable))
        }
    }
    #[cfg(windows)]
    async fn stop_preserving_broker(&mut self) -> Result<Option<broker::Client>> {
        let mut failed = false;
        if let Some(pending) = self.pending_broker.take() {
            match pending.await {
                Ok(Ok(client)) => self.tun = Some(client),
                Ok(Err(ConnectionError::Cleanup)) | Err(_) => failed = true,
                Ok(Err(_)) => {}
            }
        }
        let mut tun = self.tun.take();
        let mut core = self.core.take();
        let (tun_res, core_res) = tokio::join!(
            async {
                if let Some(client) = &mut tun {
                    client.stop().await
                } else {
                    Ok(())
                }
            },
            async {
                if let Some(process) = &mut core {
                    process.stop().await
                } else {
                    Ok(())
                }
            }
        );
        if tun_res.is_err() {
            failed = true;
            tun = None;
        }
        if core_res.is_err() {
            failed = true;
        }
        if failed {
            return Err(ConnectionError::Cleanup);
        }
        let _ = &self.work;
        Ok(tun)
    }
    async fn stop(&mut self) -> Result<()> {
        #[cfg(windows)]
        {
            let _ = self.stop_preserving_broker().await?;
            Ok(())
        }
        #[cfg(not(windows))]
        {
            let mut failed = false;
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
        // An actual elapsed HTTP probe is not ICMP ping; report raw milliseconds.
        Ok(raw.max(1))
    }
    .await;
    let cleanup = running.stop().await;
    cleanup.and(result)
}

pub(crate) async fn require_tun_route() -> Result<()> {
    probe::require_route().await
}

pub async fn probe_active_tunnel() -> Option<u64> {
    // A physical-interface fallback must never be mistaken for a live VPN.
    probe::tun().await.ok()?;
    let source: std::net::IpAddr = plan::TUN_V4.parse().ok()?;
    let client = reqwest::Client::builder()
        .timeout(Duration::from_millis(2500))
        .no_proxy()
        .local_address(source)
        .build()
        .ok()?;
    let started = std::time::Instant::now();
    let resp = client
        .get("https://www.gstatic.com/generate_204")
        .send()
        .await
        .ok()?;
    if resp.status().as_u16() == 204 {
        let raw = started.elapsed().as_millis().clamp(1, 9999) as u64;
        Some(raw)
    } else {
        None
    }
}

/// Native core syntax checks only: no TUN process, driver or routes are started.
pub async fn validate(bundle: CoreBundle, root: PathBuf, request: Request) -> Result<()> {
    // CLI validation has no actor to initialize redacted diagnostics.
    crate::diagnostics::init(&root.join("diagnostics"));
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

/// Pre-stages cores, configures Windows Firewall rules and pre-registers Wintun.
pub fn install_setup() -> Result<()> {
    #[cfg(windows)]
    {
        broker::install_setup()
    }
    #[cfg(not(windows))]
    {
        Ok(())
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

#[cfg(test)]
mod startup_tests {
    use super::*;

    fn log_fixture() -> (PathBuf, CoreBundle) {
        let mut random = [0; 8];
        getrandom::fill(&mut random).unwrap();
        let path =
            std::env::temp_dir().join(format!("idrug-log-flush-{:x}", u64::from_ne_bytes(random)));
        std::fs::create_dir_all(&path).unwrap();
        let bundle = CoreBundle::new(path.clone()).unwrap();
        (path, bundle)
    }

    #[tokio::test]
    async fn disconnect_waits_for_terminal_diagnostic_record() {
        let (root, bundle) = log_fixture();
        let connection = Connection::new(bundle, root.join("sessions"));
        connection.disconnect().await.unwrap();
        let records = std::fs::read_to_string(root.join("connection.ndjson")).unwrap();
        let last: serde_json::Value =
            serde_json::from_str(records.lines().last().unwrap()).unwrap();
        assert_eq!(last["connection"]["phase"], "idle");
        assert_eq!(
            last["connection"]["generation"],
            connection.status().generation
        );
        drop(connection);
        let _ = std::fs::remove_dir_all(root);
    }

    #[tokio::test]
    async fn log_io_failure_does_not_turn_disconnection_into_cleanup_failure() {
        let (root, bundle) = log_fixture();
        std::fs::create_dir(root.join("connection.ndjson")).unwrap();
        let connection = Connection::new(bundle, root.join("sessions"));
        connection.disconnect().await.unwrap();
        assert_eq!(connection.status().phase, Phase::Idle);
        drop(connection);
        let _ = std::fs::remove_dir_all(root);
    }

    #[test]
    fn only_known_xray_config_exit_stops_automatic_startup_retries() {
        assert_eq!(
            startup_exit_error(Engine::Xray, Some(23)),
            ConnectionError::NativeConfig
        );
        for code in [None, Some(0), Some(1), Some(0xc0000005)] {
            assert_eq!(
                startup_exit_error(Engine::Xray, code),
                ConnectionError::Process
            );
        }
        for engine in [Engine::SingBox, Engine::AmneziaWg] {
            assert_eq!(
                startup_exit_error(engine, Some(23)),
                ConnectionError::Process
            );
        }
    }
}
