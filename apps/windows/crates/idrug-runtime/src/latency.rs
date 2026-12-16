//! Apply a small resource budget to real per-profile HTTPS measurements.
use crate::{
    application::Application,
    connection::{self, ConnectionError, NetworkPolicy},
};
use serde_json::json;
use std::{collections::BTreeMap, sync::Arc};

pub type Results = BTreeMap<String, Option<u64>>;

fn concurrency(cpus: usize, available_mb: Option<u64>) -> usize {
    if cpus < 4 || available_mb.is_some_and(|mb| mb < 1536) {
        1
    } else {
        2
    }
}

fn available_mb() -> Option<u64> {
    #[cfg(windows)]
    {
        use windows_sys::Win32::System::SystemInformation::{GlobalMemoryStatusEx, MEMORYSTATUSEX};
        let mut status = MEMORYSTATUSEX {
            dwLength: std::mem::size_of::<MEMORYSTATUSEX>() as u32,
            ..Default::default()
        };
        (unsafe { GlobalMemoryStatusEx(&mut status) } != 0)
            .then_some(status.ullAvailPhys / 1_048_576)
    }
    #[cfg(not(windows))]
    None
}

fn label(error: ConnectionError) -> &'static str {
    match error {
        ConnectionError::Timeout => "Тайм-аут",
        ConnectionError::ProxyUnavailable | ConnectionError::Probe => "Нет HTTPS",
        ConnectionError::NetworkPending => "Нет сети",
        ConnectionError::Config | ConnectionError::NativeConfig | ConnectionError::Policy => {
            "Ошибка профиля"
        }
        ConnectionError::Busy => "Порт занят",
        ConnectionError::Storage => "Файл недоступен",
        _ => "Ошибка ядра",
    }
}

pub async fn measure_latencies(app: Arc<Application>) -> Result<Results, String> {
    measure_with_progress(app, |_, _, _| {}).await
}

pub async fn measure_with_progress(
    app: Arc<Application>,
    mut progress: impl FnMut(&str, Option<u64>, Option<&'static str>),
) -> Result<Results, String> {
    let entries = app.library.entries().map_err(|e| e.to_string())?;
    if entries.is_empty() {
        return Err("Нет серверов для проверки задержки".into());
    }
    let bundle = app.connection.core_bundle();
    let verified = bundle.clone();
    tokio::task::spawn_blocking(move || verified.verify())
        .await
        .map_err(|_| "Не удалось проверить файлы ядра")?
        .map_err(|e| e.to_string())?;

    let mut pending = entries.into_iter();
    let mut tasks = tokio::task::JoinSet::new();
    let mut latencies = Results::new();
    let cpus = std::thread::available_parallelism().map_or(1, |n| n.get());
    loop {
        let limit = concurrency(cpus, available_mb());
        while tasks.len() < limit {
            let Some(entry) = pending.next() else { break };
            let id = entry.id;
            let root = app.root.join("latency-tests");
            let bundle = bundle.clone();
            let app = Arc::clone(&app);
            tasks.spawn(async move {
                let profile = app.library.profile(&id);
                let result = match profile {
                    Ok(profile) => {
                        connection::latency_profile(
                            bundle,
                            root,
                            connection::Request {
                                profile,
                                policy: NetworkPolicy::default(),
                            },
                        )
                        .await
                    }
                    Err(_) => Err(ConnectionError::Config),
                };
                if let Err(error) = result {
                    crate::diagnostics::event(
                        "warn",
                        "gui",
                        "latency_check_failed",
                        json!({"error":error.to_string()}),
                    );
                }
                (id, result)
            });
        }
        match tasks.join_next().await {
            Some(Ok((id, result))) => {
                progress(&id, result.ok(), result.err().map(label));
                latencies.insert(id, result.ok());
            }
            Some(Err(_)) => return Err("Проверка задержки прервана".into()),
            None => return Ok(latencies),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn memory_pressure_and_small_machines_use_one_worker() {
        assert_eq!(concurrency(32, Some(700)), 1);
        assert_eq!(concurrency(2, None), 1);
        assert_eq!(concurrency(8, Some(32000)), 2);
        assert_ne!(
            label(ConnectionError::Timeout),
            label(ConnectionError::Policy)
        );
        assert_ne!(
            label(ConnectionError::Process),
            label(ConnectionError::ProxyUnavailable)
        );
    }
}
