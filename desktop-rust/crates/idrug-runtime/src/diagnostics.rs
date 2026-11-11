//! Bounded structured diagnostics. No HTTP bodies, bearer tokens or raw configs.
use serde_json::{json, Value};
use std::{
    collections::VecDeque,
    io::Write,
    path::{Path, PathBuf},
    sync::{Arc, Mutex, OnceLock, RwLock},
    time::{Instant, SystemTime, UNIX_EPOCH},
};
use zeroize::Zeroizing;
static LOGGER: OnceLock<Arc<Logger>> = OnceLock::new();
struct Logger {
    root: PathBuf,
    started: Instant,
    write: Mutex<VecDeque<String>>,
    secrets: RwLock<Vec<Zeroizing<String>>>,
}
pub fn init(root: &Path) {
    if std::fs::create_dir_all(root).is_err() {
        return;
    }
    let logger = Arc::new(Logger {
        root: root.to_owned(),
        started: Instant::now(),
        write: Mutex::new(VecDeque::new()),
        secrets: RwLock::new(vec![]),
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
pub fn register_config(value: &Value) {
    fn visit(v: &Value, out: &mut Vec<String>) {
        match v {
            Value::Object(o) => {
                for (k, v) in o {
                    let k = k.to_lowercase();
                    if [
                        "id",
                        "uuid",
                        "user",
                        "username",
                        "pass",
                        "password",
                        "token",
                        "jwt",
                        "key",
                        "privatekey",
                        "publickey",
                        "shortid",
                        "short_id",
                        "private_key",
                        "preshared_key",
                        "private-key",
                        "pre_shared_key",
                        "subscriptionurl",
                        "url",
                        "path",
                    ]
                    .contains(&k.as_str())
                    {
                        if let Some(s) = v.as_str() {
                            if !s.is_empty() && s != "/" && s.len() <= 32768 {
                                out.push(s.into());
                            }
                        }
                    }
                    visit(v, out);
                }
            }
            Value::Array(a) => {
                for v in a {
                    visit(v, out);
                }
            }
            Value::String(s) => {
                if s.contains("[Interface]") {
                    for line in s.lines() {
                        if let Some((k, v)) = line.split_once('=') {
                            if k.to_lowercase().contains("key") {
                                out.push(v.trim().to_owned());
                            }
                        }
                    }
                }
            }
            _ => {}
        }
    }
    if let Some(logger) = LOGGER.get() {
        let mut values = vec![];
        visit(value, &mut values);
        values.sort_by_key(|v| std::cmp::Reverse(v.len()));
        values.dedup();
        if let Ok(mut secrets) = logger.secrets.write() {
            for v in values {
                if secrets.len() < 512 && !secrets.iter().any(|s| s.as_str() == v) {
                    secrets.push(Zeroizing::new(v));
                }
            }
        }
    }
}
pub fn secret(value: &str) {
    if !value.is_empty() {
        if let Some(logger) = LOGGER.get() {
            if let Ok(mut secrets) = logger.secrets.write() {
                if secrets.len() < 512 {
                    secrets.push(Zeroizing::new(value.into()));
                }
            }
        }
    }
}
fn scrub(raw: &str, secrets: &[Zeroizing<String>]) -> String {
    let mut text = raw
        .chars()
        .filter(|c| !c.is_control() || *c == '\t')
        .collect::<String>();
    let lower = text.to_lowercase();
    if [
        "authorization:",
        "\"outbounds\"",
        "\"vnext\"",
        "\"accounts\"",
        "private_key=",
        "privatekey =",
        "password=",
        "password:",
        "\"password\"",
        "bearer ",
    ]
    .iter()
    .any(|s| lower.contains(s))
    {
        return "[sensitive diagnostic output suppressed]".into();
    }
    for value in secrets {
        if !value.is_empty() {
            text = text.replace(value.as_str(), "[redacted]");
        }
    }
    let mut result = String::new();
    let mut token = String::new();
    fn flush(token: &mut String, result: &mut String) {
        if token.is_empty() {
            return;
        }
        let opaque = token.contains("://")
            || token.len() >= 24
                && (token
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b"-_+/=.".contains(&b)))
            || token.len() >= 32 && token.bytes().all(|b| b.is_ascii_hexdigit() || b == b'-');
        result.push_str(if opaque { "[redacted]" } else { token });
        token.clear();
    }
    for c in text.chars() {
        if c.is_whitespace() || matches!(c, '"' | '\'' | '<' | '>' | '{' | '}' | '[' | ']' | ',') {
            flush(&mut token, &mut result);
            result.push(c);
        } else {
            token.push(c);
        }
    }
    flush(&mut token, &mut result);
    result.chars().take(2048).collect()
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
    let safe = if let Some(logger) = LOGGER.get() {
        match logger.secrets.read() {
            Ok(secrets) => scrub(line, &secrets),
            Err(_) => "[diagnostic unavailable]".into(),
        }
    } else {
        scrub(line, &[])
    };
    event(
        "info",
        component,
        "core_output",
        json!({"core_pid":pid,"message":safe}),
    );
}
#[cfg(windows)]
pub(crate) fn capture(
    mut stream: impl std::io::Read + Send + 'static,
    component: String,
    pid: u32,
) {
    std::thread::spawn(move || {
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
                        core_output(&component, pid, &String::from_utf8_lossy(&pending));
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
            core_output(&component, pid, &String::from_utf8_lossy(&pending));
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

pub async fn export(app: &crate::application::Application) -> Result<PathBuf, String> {
    event("info", "diagnostics", "export_started", json!({}));
    let policy = app
        .store
        .lock()
        .map_err(|_| "Хранилище занято")?
        .get("networkPolicy")
        .unwrap_or(Value::Null);
    let report = json!({"version":env!("CARGO_PKG_VERSION"),"platform":std::env::consts::OS,"arch":std::env::consts::ARCH,"connection":app.connection.status(),"profile_count":app.library.entries().map_err(|e|e.to_string())?.len(),"sources_count":app.library.sources().map_err(|e|e.to_string())?.len(),"policy":{"allow_lan":policy["allow_lan"],"split_mode":policy["split_mode"],"website_mode":policy["website_mode"],"apps_count":policy["apps"].as_array().map(Vec::len)},"system":system_snapshot().await,"secrets_included":false,"tun_tested_by_export":false});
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
        if path.metadata().is_ok_and(|m| m.len() <= 3 * 1024 * 1024) {
            if let Ok(bytes) = tokio::fs::read(path).await {
                entries.push((name.into(), bytes));
            }
        }
    }
    let folder = app.root.join("diagnostics");
    tokio::fs::create_dir_all(&folder)
        .await
        .map_err(|_| "Не удалось создать папку диагностики")?;
    let time = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs();
    let path = folder.join(format!("iDRUG-Rust-Diagnostics-{time}.zip"));
    let bytes = zip_store(entries)?;
    tokio::fs::write(&path, bytes)
        .await
        .map_err(|_| "Не удалось записать диагностику")?;
    Ok(path)
}
#[cfg(windows)]
async fn system_snapshot() -> Value {
    let started = Instant::now();
    match crate::connection::windows_network::snapshot() {
        Ok((adapters, routes)) => {
            json!({"os":"windows","interfaces":adapters,"routes":routes,"method":"ip_helper","elapsed_ms":started.elapsed().as_millis()})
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
        let secrets = vec![Zeroizing::new("short-password".into())];
        for raw in [
            "connect short-password failed",
            "failed vless://some-user@example.com/path",
            "id 00112233-4455-6677-8899-aabbccddeeff",
            "private_key=abcdefgh",
            "Authorization: Bearer test",
            "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0In0.signature-example",
        ] {
            let safe = scrub(raw, &secrets);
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
            scrub("dial tcp 1.1.1.1:443: connect: connection refused", &[])
                .contains("connection refused")
        );
    }
    #[test]
    fn zip_contains_only_allowlisted_paths() {
        let bytes = zip_store(vec![("report.json".into(), b"{}".to_vec())]).unwrap();
        assert_eq!(&bytes[..4], b"PK\x03\x04");
        assert_eq!(&bytes[bytes.len() - 22..bytes.len() - 18], b"PK\x05\x06");
        assert!(zip_store(vec![("../state.json".into(), vec![])]).is_err());
    }
}
