//! Bounded structured diagnostics. No HTTP bodies, bearer tokens or raw configs.
use serde_json::{json, Value};
use std::{
    collections::VecDeque,
    io::Write,
    path::{Path, PathBuf},
    sync::{Arc, Mutex, OnceLock},
    time::{Instant, SystemTime, UNIX_EPOCH},
};
static LOGGER: OnceLock<Arc<Logger>> = OnceLock::new();
struct Logger {
    root: PathBuf,
    started: Instant,
    write: Mutex<VecDeque<String>>,
}
pub fn init(root: &Path) {
    if std::fs::create_dir_all(root).is_err() {
        return;
    }
    let logger = Arc::new(Logger {
        root: root.to_owned(),
        started: Instant::now(),
        write: Mutex::new(VecDeque::new()),
    });
    if LOGGER.set(logger).is_ok() {
        std::panic::set_hook(Box::new(|panic| {
            let location = panic.location();
            event(
                "error",
                "app",
                "panic",
                json!({"file":location.map(|p|p.file()),"line":location.map(|p|p.line()),"payload_omitted":true}),
            );
        }));
        event(
            "info",
            "app",
            "session_started",
            json!({"version":env!("CARGO_PKG_VERSION"),"os":std::env::consts::OS,"arch":std::env::consts::ARCH,"pid":std::process::id()}),
        );
    }
}
// Classification, never substring substitution. Arbitrary core text can
// include server addresses, file paths and credentials unknown to the app.
// Neither the logger nor the monitor needs a retained copy of any secret.
fn core_category(line: &str) -> &'static str {
    let line = line.to_ascii_lowercase();
    for (marker, category) in [
        ("connection refused", "connection refused"),
        ("address already in use", "bind_conflict"),
        ("interface configuration failed", "interface_configuration"),
        ("access is denied", "access_denied"),
        ("permission denied", "access_denied"),
        ("no such host", "resolution_failed"),
        ("timeout", "timeout"),
        ("timed out", "timeout"),
        ("failed to load config", "invalid_config"),
        ("failed to start", "startup_failed"),
        ("connection reset", "connection_reset"),
        ("network is unreachable", "unreachable"),
        ("handshake", "handshake"),
        ("oversized core line", "oversized"),
        ("started", "started"),
    ] {
        if line.contains(marker) {
            return category;
        }
    }
    "other"
}
/// One local sample per user action or settled connection, with no polling thread.
pub fn process_memory(stage: &'static str) {
    #[cfg(windows)]
    {
        use windows_sys::Win32::System::{
            ProcessStatus::{K32GetProcessMemoryInfo, PROCESS_MEMORY_COUNTERS_EX},
            Threading::GetCurrentProcess,
        };
        let mut counters = PROCESS_MEMORY_COUNTERS_EX::default();
        counters.cb = std::mem::size_of_val(&counters) as u32;
        if unsafe {
            K32GetProcessMemoryInfo(
                GetCurrentProcess(),
                (&mut counters as *mut PROCESS_MEMORY_COUNTERS_EX).cast(),
                counters.cb,
            )
        } != 0
        {
            event(
                "info",
                "gui",
                "process_memory",
                json!({"stage":stage,"working_set_bytes":counters.WorkingSetSize,"private_bytes":counters.PrivateUsage,"peak_working_set_bytes":counters.PeakWorkingSetSize}),
            );
        }
    }
    #[cfg(not(windows))]
    let _ = stage;
}

pub fn event(level: &str, subsystem: &str, name: &str, fields: Value) {
    let Some(logger) = LOGGER.get() else {
        return;
    };
    let record = json!({"utc_ms":SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_millis(),"session_ms":logger.started.elapsed().as_millis(),"pid":std::process::id(),"level":level,"subsystem":subsystem,"event":name,"fields":fields});
    let Ok(mut line) = serde_json::to_string(&record) else {
        return;
    };
    if line.len() > 8192 {
        line = serde_json::to_string(&json!({"event":"oversized_diagnostic_omitted"}))
            .unwrap_or_default();
    }
    let Ok(mut recent) = logger.write.lock() else {
        return;
    };
    recent.push_back(line.clone());
    while recent.len() > 200 {
        recent.pop_front();
    }
    let path = logger.root.join("runtime.ndjson");
    if path.metadata().is_ok_and(|m| m.len() > 2 * 1024 * 1024) {
        let previous = logger.root.join("runtime.previous.ndjson");
        if previous.exists() {
            let _ = std::fs::remove_file(&previous);
        }
        let _ = std::fs::rename(&path, &previous);
    }
    if let Ok(mut file) = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(path)
    {
        let _ = writeln!(file, "{line}");
    }
}
pub fn core_output(component: &str, pid: u32, line: &str) {
    let safe = core_category(line);
    event(
        "info",
        component,
        "core_output",
        json!({"core_pid":pid,"category":safe}),
    );
}
// Only this bounded classification crosses the elevated broker pipe. Never forward
// a child's raw stderr to another process.
#[cfg(any(windows, test))]
fn tun_retry_signal(line: &str) -> Option<u8> {
    if line.contains("Xray ") && line.trim_end().ends_with(" started") {
        return Some(0);
    }
    let (_, suffix) = line.split_once("Interface configuration failed, retrying attempt ")?;
    let (count, _) = suffix.split_once("/15")?;
    let count = count.parse::<u8>().ok().filter(|v| (1..=15).contains(v))?;
    let operation = [
        "unable to set routes",
        "unable to set ips",
        "unable to set metric and MTU",
        "unable to set DNS",
    ]
    .iter()
    .position(|name| line.contains(name))
    .map_or(0, |i| i as u8 + 1);
    Some((count << 3) | operation)
}

#[cfg(test)]
#[test]
fn pinned_tun_retry_reports_only_known_operations() {
    let line = "Interface configuration failed, retrying attempt 2/15 > unable to set DNS > Element not found.";
    assert_eq!(tun_retry_signal(line), Some(20));
    assert_eq!(tun_retry_signal(&line.replace("2/15", "99/15")), None);
    assert_eq!(tun_retry_signal("Xray 26.11.9 started"), Some(0));
    assert_eq!(tun_retry_signal("unrelated error"), None);
}

#[cfg(windows)]
pub(crate) fn capture(
    mut stream: impl std::io::Read + Send + 'static,
    component: String,
    pid: u32,
    state: std::sync::Arc<std::sync::atomic::AtomicU8>,
) {
    std::thread::spawn(move || {
        let record = |text: &str| {
            if let Some(signal) = tun_retry_signal(text) {
                state.store(signal, std::sync::atomic::Ordering::Relaxed);
            }
            core_output(&component, pid, text);
        };
        let mut bytes = [0; 4096];
        let mut pending = vec![];
        let mut overflow = false;
        loop {
            let n = match stream.read(&mut bytes) {
                Ok(0) | Err(_) => break,
                Ok(n) => n,
            };
            for b in &bytes[..n] {
                if *b == b'\n' {
                    if overflow {
                        core_output(&component, pid, "[oversized core line suppressed]");
                    } else {
                        record(&String::from_utf8_lossy(&pending));
                    }
                    pending.clear();
                    overflow = false;
                } else if pending.len() < 4096 {
                    pending.push(*b);
                } else {
                    overflow = true;
                }
            }
        }
        if !pending.is_empty() && !overflow {
            record(&String::from_utf8_lossy(&pending));
        }
    });
}
pub fn recent() -> Vec<String> {
    LOGGER
        .get()
        .and_then(|l| {
            l.write
                .lock()
                .ok()
                .map(|v| v.iter().rev().take(12).cloned().collect())
        })
        .unwrap_or_default()
}

// Rebuild the export even for previous client versions. Never zip an
// original log line. Unknown fields and free-form text stay on this PC.
fn export_fields(value: &Value, depth: usize) -> Value {
    let mut result = serde_json::Map::new();
    if depth > 4 {
        return Value::Null;
    }
    let Some(map) = value.as_object() else {
        return Value::Null;
    };
    for (key, field) in map {
        let safe = match key.as_str() {
            "time"
            | "utc_ms"
            | "session_ms"
            | "generation"
            | "attempt"
            | "elapsed_ms"
            | "lifetime_ms"
            | "stage_config_ms"
            | "spawn_ms"
            | "operation"
            | "exit_code"
            | "working_set_bytes"
            | "private_bytes"
            | "peak_working_set_bytes"
            | "checked_at_unix_ms"
            | "last_success_unix_ms"
            | "wfp_query_error"
            | "tcp_syn_seen"
            | "tcp_syn_injected"
            | "tcp_syn_ack_seen"
            | "tcp_syn_ack_injected"
            | "tcp_return_rst"
            | "tcp_rewrite_failed"
            | "tcp_injection_failed"
            | "tcp_syn_checksum_repaired"
            | "tcp_accept_errors"
            | "tcp_accept_last_error"
            | "received_bytes"
            | "other_source_packets"
            | "accepted_tcp"
            | "no_windows_owner_tcp"
            | "direct_bytes"
            | "proxy_bytes"
            | "dropped"
            | "direct_dial_failed"
            | "proxy_dial_failed"
                if field.is_u64() =>
            {
                field.clone()
            }
            "ok" | "complete" | "fresh_tun_working" | "adapter" | "route" | "proxy_https"
            | "dns_udp_v4" | "https_v4" | "job_owned" | "reused" | "wfp_drop_recorded"
            | "upper_half" | "allow_lan" | "confirmed"
                if field.is_boolean() =>
            {
                field.clone()
            }
            "fields" | "connection" | "health" | "evidence" if field.is_object() => {
                export_fields(field, depth + 1)
            }
            "issues" if field.is_array() => Value::Array(
                field
                    .as_array()
                    .into_iter()
                    .flatten()
                    .take(16)
                    .map(|issue| export_fields(issue, depth + 1))
                    .collect(),
            ),
            "event" | "stage" | "level" | "phase" | "state" | "split_mode" | "website_mode"
            | "category" | "subsystem"
                if matches!(
                    field.as_str(),
                    Some(
                        "health"
                            | "phase"
                            | "connection"
                            | "gui"
                            | "app"
                            | "info"
                            | "warn"
                            | "error"
                            | "probe"
                            | "process"
                            | "core_output"
                            | "session_started"
                            | "renderer_selected"
                            | "idle"
                            | "preparing"
                            | "verifying"
                            | "connected"
                            | "recovering"
                            | "stopping"
                            | "failed"
                            | "healthy"
                            | "checking"
                            | "degraded"
                            | "stale"
                            | "unknown"
                            | "all"
                            | "exclude"
                            | "only"
                            | "global"
                            | "smart"
                            | "connect_requested"
                            | "check_started"
                            | "check_finished"
                            | "spawned"
                            | "quit_requested"
                            | "quit_network_cleaned"
                            | "quit_network_unconfirmed"
                            | "tray_unavailable"
                            | "tray_stopped"
                            | "exited"
                            | "reaped"
                            | "process_memory"
                            | "broker_ready"
                            | "broker_ping"
                            | "broker_core_preparation"
                            | "broker_tun_start"
                            | "local_tun_ready"
                            | "monitor_cycle_finished"
                            | "monitor_deadline"
                            | "switch_prepare_core"
                            | "tun_interface_retry"
                            | "split_traffic"
                            | "verify_core_files"
                            | "wait_tun_route"
                            | "xray_listener"
                            | "configure_tun"
                            | "endpoint_dns"
                            | "launch_core"
                            | "adapter_ipv4_ready"
                            | "adapter_route"
                            | "proxy_dns_udp"
                            | "proxy_https"
                            | "proxy_https_retry"
                            | "release_profile_ports"
                            | "retry_stop_tun_and_routes"
                            | "stop_profile_worker"
                            | "stop_tun_and_routes"
                            | "tun_dns_tcp_v4"
                            | "tun_alternate_dns"
                            | "tun_alternate_https"
                            | "tun_deadline"
                            | "tun_dns_udp_v4"
                            | "tun_https_v4"
                            | "uplink_changed"
                            | "restart_profile_only"
                            | "panic"
                            | "route_interface_mismatch"
                            | "profile_removal_deferred"
                            | "latency_check_failed"
                            | "connection refused"
                            | "bind_conflict"
                            | "interface_configuration"
                            | "access_denied"
                            | "resolution_failed"
                            | "timeout"
                            | "invalid_config"
                            | "startup_failed"
                            | "connection_reset"
                            | "unreachable"
                            | "handshake"
                            | "oversized"
                            | "started"
                            | "other"
                    )
                ) =>
            {
                field.clone()
            }
            _ => continue,
        };
        result.insert(key.to_owned(), safe);
    }
    Value::Object(result)
}

fn export_log(input: &[u8]) -> Vec<u8> {
    let mut output = Vec::new();
    for line in input
        .split(|&ch| ch == b'\n')
        .filter(|l| !l.is_empty() && l.len() <= 8192)
    {
        let Ok(raw) = serde_json::from_slice::<Value>(line) else {
            continue;
        };
        let filtered = export_fields(&raw, 0);
        if filtered.get("event").is_none() && filtered.get("connection").is_none() {
            continue;
        }
        if let Ok(bytes) = serde_json::to_vec(&filtered) {
            output.extend_from_slice(&bytes);
            output.push(b'\n');
        }
    }
    output
}

pub async fn export(app: &crate::application::Application) -> Result<PathBuf, String> {
    event("info", "diagnostics", "export_started", json!({}));
    let policy = app
        .store
        .lock()
        .map_err(|_| "Хранилище занято")?
        .get("networkPolicy")
        .unwrap_or(Value::Null);
    let apps_count = policy["apps"].as_array().map(Vec::len);
    let policy = export_fields(&policy, 0);
    let status = export_fields(&json!(app.connection.status()), 0);
    let report = json!({"version":env!("CARGO_PKG_VERSION"),"platform":std::env::consts::OS,"arch":std::env::consts::ARCH,"connection":status,"profile_count":app.library.entries().map_err(|e|e.to_string())?.len(),"sources_count":app.library.sources().map_err(|e|e.to_string())?.len(),"policy":{"allow_lan":policy["allow_lan"],"split_mode":policy["split_mode"],"website_mode":policy["website_mode"],"apps_count":apps_count},"system":system_snapshot().await,"secrets_included":false,"tun_tested_by_export":false});
    let mut entries = vec![(
        "report.json".to_owned(),
        serde_json::to_vec_pretty(&report).map_err(|_| "Не удалось собрать отчёт")?,
    )];
    for name in [
        "runtime.ndjson",
        "runtime.previous.ndjson",
        "connection.ndjson",
        "connection.previous.ndjson",
    ] {
        let path = app.root.join(name);
        let sanitized = tokio::task::spawn_blocking(move || {
            use std::io::Read;
            const LIMIT: u64 = 3 * 1024 * 1024;
            if !path
                .symlink_metadata()
                .is_ok_and(|m| m.is_file() && m.len() <= LIMIT)
            {
                return None;
            }
            let mut raw = Vec::new();
            std::fs::File::open(path)
                .ok()?
                .take(LIMIT + 1)
                .read_to_end(&mut raw)
                .ok()?;
            (raw.len() as u64 <= LIMIT).then(|| export_log(&raw))
        })
        .await
        .ok()
        .flatten();
        if let Some(bytes) = sanitized {
            entries.push((name.into(), bytes));
        }
    }
    let folder = app.root.join("diagnostics");
    tokio::fs::create_dir_all(&folder)
        .await
        .map_err(|_| "Не удалось создать папку диагностики")?;
    let time = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis();
    let path = folder.join(format!("iDRUG-Diagnostics-{time}.zip"));
    let bytes = tokio::task::spawn_blocking(move || zip_store(entries))
        .await
        .map_err(|_| "Не удалось собрать диагностику")??;
    use tokio::io::AsyncWriteExt;
    let mut file = tokio::fs::OpenOptions::new()
        .create_new(true)
        .write(true)
        .open(&path)
        .await
        .map_err(|_| "Не удалось создать файл диагностики")?;
    if file.write_all(&bytes).await.is_err() || file.flush().await.is_err() {
        drop(file);
        let _ = tokio::fs::remove_file(&path).await;
        return Err("Не удалось записать диагностику".into());
    }
    Ok(path)
}
#[cfg(windows)]
async fn system_snapshot() -> Value {
    let started = Instant::now();
    match crate::connection::windows_network::snapshot() {
        Ok((adapters, routes)) => {
            let tun = adapters
                .iter()
                .find(|a| a.name == crate::connection::plan::TUN_NAME);
            json!({"os":"windows","interface_count":adapters.len(),"active_count":adapters.iter().filter(|a|a.up).count(),
                "tun_up":tun.is_some_and(|a|a.up),"tun_routes":routes.iter().filter(|r|tun.is_some_and(|a|r.index==a.index)).count(),
                "v4_route_count":routes.iter().filter(|r|r.address.is_ipv4()).count(),
                "v6_route_count":routes.iter().filter(|r|r.address.is_ipv6()).count(),
                "method":"ip_helper","elapsed_ms":started.elapsed().as_millis()})
        }
        Err(error) => {
            json!({"error":error.to_string(),"method":"ip_helper","elapsed_ms":started.elapsed().as_millis()})
        }
    }
}
#[cfg(not(windows))]
async fn system_snapshot() -> Value {
    json!({"os":std::env::consts::OS,"windows_tun_available":false})
}
fn zip_store(entries: Vec<(String, Vec<u8>)>) -> Result<Vec<u8>, String> {
    fn u16le(v: u16, out: &mut Vec<u8>) {
        out.extend(v.to_le_bytes());
    }
    fn u32le(v: u32, out: &mut Vec<u8>) {
        out.extend(v.to_le_bytes());
    }
    fn crc(bytes: &[u8]) -> u32 {
        let mut crc = !0u32;
        for b in bytes {
            crc ^= *b as u32;
            for _ in 0..8 {
                crc = (crc >> 1) ^ (0xEDB88320u32.wrapping_mul(crc & 1));
            }
        }
        !crc
    }
    let mut out = vec![];
    let mut central = vec![];
    let count = entries.len() as u16;
    for (name, bytes) in entries {
        if !name
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b".-_".contains(&b))
            || bytes.len() > 4 * 1024 * 1024
        {
            return Err("Неверный элемент диагностики".into());
        }
        let offset = out.len() as u32;
        let checksum = crc(&bytes);
        u32le(0x04034b50, &mut out);
        for value in [20, 0, 0, 0, 0x21] {
            u16le(value, &mut out);
        }
        u32le(checksum, &mut out);
        u32le(bytes.len() as u32, &mut out);
        u32le(bytes.len() as u32, &mut out);
        u16le(name.len() as u16, &mut out);
        u16le(0, &mut out);
        out.extend(name.as_bytes());
        out.extend(&bytes);
        u32le(0x02014b50, &mut central);
        for value in [20, 20, 0, 0, 0, 0x21] {
            u16le(value, &mut central);
        }
        u32le(checksum, &mut central);
        u32le(bytes.len() as u32, &mut central);
        u32le(bytes.len() as u32, &mut central);
        u16le(name.len() as u16, &mut central);
        for _ in 0..4 {
            u16le(0, &mut central);
        }
        u32le(0, &mut central);
        u32le(offset, &mut central);
        central.extend(name.as_bytes());
    }
    let offset = out.len() as u32;
    let size = central.len() as u32;
    out.extend(central);
    u32le(0x06054b50, &mut out);
    u16le(0, &mut out);
    u16le(0, &mut out);
    u16le(count, &mut out);
    u16le(count, &mut out);
    u32le(size, &mut out);
    u32le(offset, &mut out);
    u16le(0, &mut out);
    Ok(out)
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn secrets_and_uris_never_survive_sanitizing() {
        for raw in [
            "connect short-password failed",
            "failed vless://some-user@example.com/path",
            "id 00112233-4455-6677-8899-aabbccddeeff",
            "private_key=abcdefgh",
            "xray failed to start: masked? short-password 203.0.113.1",
            "Authorization: Bearer test",
            "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0In0.signature-example",
        ] {
            let safe = core_category(raw);
            assert!(
                !safe.contains("short-password")
                    && !safe.contains("vless://")
                    && !safe.contains("00112233")
                    && !safe.contains("abcdefgh")
                    && !safe.contains("eyJhbGci"),
                "{safe}"
            );
        }
    }
    #[test]
    fn normal_network_errors_remain_useful() {
        assert!(
            core_category("dial tcp 1.1.1.1:443: connect: connection refused")
                .contains("connection refused")
        );
    }
    #[test]
    fn export_keeps_timings_and_discards_previous_sensitive_fields() {
        let bytes = br#"{"event":"check_finished","fields":{"elapsed_ms":82,"stage":"tun_https_v4","ok":true,"message":"secret","pid":14,"server":"secret"}}
{"connection":{"phase":"connected","health":{"state":"healthy","issues":[{"stage":"proxy_https","error":"secret"}]}}}
{"event":"secret","fields":{"stage":"secret"}}
not json
"#;
        let output = String::from_utf8(export_log(bytes)).unwrap();
        assert_eq!(output.lines().count(), 2);
        for keep in ["82", "tun_https_v4", "healthy", "proxy_https"] {
            assert!(output.contains(keep));
        }
        for omit in ["secret", "server", "message", "pid", "not json"] {
            assert!(!output.contains(omit));
        }
    }

    #[test]
    fn zip_contains_only_allowlisted_paths() {
        let bytes = zip_store(vec![("report.json".into(), b"{}".to_vec())]).unwrap();
        assert_eq!(&bytes[..4], b"PK\x03\x04");
        assert_eq!(&bytes[bytes.len() - 22..bytes.len() - 18], b"PK\x05\x06");
        assert!(zip_store(vec![("../state.json".into(), vec![])]).is_err());
    }
}
