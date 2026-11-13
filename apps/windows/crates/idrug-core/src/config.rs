use serde::{Deserialize, Serialize};
use serde_json::Value;
use sha2::{Digest, Sha256};
use std::fmt;
use thiserror::Error;

pub const MAX_IMPORT_BYTES: usize = 32 * 1024 * 1024;
pub const MAX_PROFILES: usize = 200;

#[derive(Clone, Copy, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Engine {
    Xray,
    SingBox,
    AmneziaWg,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize)]
pub struct ProfileSummary {
    pub id: String,
    pub name: String,
    pub engine: Engine,
    pub endpoint_count: usize,
    pub has_balancer: bool,
}

/// Backend-only document. Deliberately implements neither Serialize nor raw Debug.
/// Importing is NOT execution approval: service policy and native core checks
/// must validate the complete runtime plan before any process or route is changed.
#[derive(Clone)]
pub struct ImportedProfile {
    summary: ProfileSummary,
    document: Value,
    resources: Option<std::sync::Arc<Value>>,
}

impl fmt::Debug for ImportedProfile {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("ImportedProfile")
            .field("id", &self.summary.id)
            .field("engine", &self.summary.engine)
            .field("document", &"[redacted]")
            .finish()
    }
}

impl ImportedProfile {
    pub fn summary(&self) -> &ProfileSummary {
        &self.summary
    }

    pub fn backend_resources(&self) -> Option<&Value> {
        self.resources.as_deref()
    }
    pub fn with_resources(mut self, resources: std::sync::Arc<Value>) -> Self {
        self.resources = Some(resources);
        self
    }
    pub fn backend_document(&self) -> &Value {
        &self.document
    }

    pub fn primary_endpoint(&self) -> Option<(String, u16)> {
        let outbounds = self.document.get("outbounds")?.as_array()?;
        for o in outbounds {
            for key in ["vnext", "servers"] {
                if let Some(servers) = o
                    .pointer(&format!("/settings/{key}"))
                    .and_then(Value::as_array)
                {
                    for item in servers {
                        let addr = item.get("address").and_then(Value::as_str);
                        let port = item.get("port").and_then(Value::as_u64);
                        if let (Some(a), Some(p)) = (addr, port) {
                            if !a.is_empty() && p > 0 && p <= 65535 {
                                return Some((a.to_string(), p as u16));
                            }
                        }
                    }
                }
            }
            let server = o.get("server").and_then(Value::as_str);
            let port = o.get("server_port").and_then(Value::as_u64);
            if let (Some(s), Some(p)) = (server, port) {
                if !s.is_empty() && p > 0 && p <= 65535 {
                    return Some((s.to_string(), p as u16));
                }
            }
        }
        None
    }
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize)]
pub struct ImportIssue {
    pub index: usize,
    pub code: &'static str,
}

#[derive(Clone, Debug)]
pub struct ImportBatch {
    pub profiles: Vec<ImportedProfile>,
    pub issues: Vec<ImportIssue>,
}

#[derive(Debug, Error, Eq, PartialEq)]
pub enum ImportError {
    #[error("Конфигурация пуста")]
    Empty,
    #[error("Размер импорта превышает 32 MiB")]
    TooLarge,
    #[error("Некорректный JSON: строка {line}, столбец {column}")]
    Json { line: usize, column: usize },
    #[error("В одном импорте допускается не более 200 профилей")]
    TooManyProfiles,
}

/// An Xray config with six outbounds remains ONE profile, never six rewritten
/// VLESS URIs. Unknown fields survive for validation by the pinned native core.
pub fn import_json(bytes: &[u8]) -> Result<ImportBatch, ImportError> {
    if bytes.len() > MAX_IMPORT_BYTES {
        return Err(ImportError::TooLarge);
    }
    let bytes = bytes.strip_prefix(&[0xef, 0xbb, 0xbf]).unwrap_or(bytes);
    if bytes.iter().all(u8::is_ascii_whitespace) {
        return Err(ImportError::Empty);
    }
    let root: Value = serde_json::from_slice(bytes).map_err(|e| ImportError::Json {
        line: e.line(),
        column: e.column(),
    })?;
    let entries = match root {
        Value::Array(entries) => entries,
        document => vec![document],
    };
    if entries.len() > MAX_PROFILES {
        return Err(ImportError::TooManyProfiles);
    }
    let mut batch = ImportBatch {
        profiles: vec![],
        issues: vec![],
    };
    let mut ids = std::collections::HashSet::new();
    for (index, document) in entries.into_iter().enumerate() {
        match inspect(document, index) {
            Ok(profile) => {
                if ids.insert(profile.summary.id.clone()) {
                    batch.profiles.push(profile);
                }
            }
            Err(code) => batch.issues.push(ImportIssue { index, code }),
        }
    }
    Ok(batch)
}

fn inspect(document: Value, index: usize) -> Result<ImportedProfile, &'static str> {
    let object = document.as_object().ok_or("profile_not_object")?;
    let outbounds = object
        .get("outbounds")
        .and_then(Value::as_array)
        .filter(|o| !o.is_empty())
        .ok_or("missing_outbounds")?;
    let xray = outbounds
        .iter()
        .all(|o| o.get("protocol").and_then(Value::as_str).is_some() && o.get("type").is_none());
    let sing_box = outbounds
        .iter()
        .all(|o| o.get("type").and_then(Value::as_str).is_some() && o.get("protocol").is_none());
    let engine = match (xray, sing_box) {
        (true, false) => Engine::Xray,
        (false, true) => Engine::SingBox,
        _ => return Err("mixed_or_unknown_engine"),
    };
    if (engine == Engine::Xray && object.contains_key("route"))
        || (engine == Engine::SingBox && object.contains_key("routing"))
    {
        return Err("mixed_engine_fields");
    }
    let endpoint_count = outbounds
        .iter()
        .filter(|o| match engine {
            Engine::Xray => !matches!(
                o["protocol"].as_str(),
                Some("freedom" | "blackhole" | "loopback" | "dns")
            ),
            Engine::AmneziaWg => false,
            Engine::SingBox => !matches!(
                o["type"].as_str(),
                Some("direct" | "block" | "dns" | "selector" | "urltest")
            ),
        })
        .count();
    if endpoint_count == 0 {
        return Err("no_proxy_outbound");
    }
    let has_balancer = match engine {
        Engine::Xray => document
            .pointer("/routing/balancers")
            .and_then(Value::as_array)
            .is_some_and(|b| !b.is_empty()),
        Engine::AmneziaWg => false,
        Engine::SingBox => outbounds
            .iter()
            .any(|o| matches!(o["type"].as_str(), Some("selector" | "urltest"))),
    };
    let name = object
        .get("remarks")
        .or_else(|| object.get("name"))
        .and_then(Value::as_str)
        .map(clean_label)
        .filter(|v| !v.is_empty())
        .unwrap_or_else(|| {
            format!(
                "{} · {}",
                if engine == Engine::Xray {
                    "Xray"
                } else {
                    "sing-box"
                },
                index + 1
            )
        });
    let mut identity = document.clone();
    if let Some(object) = identity.as_object_mut() {
        object.remove("remarks");
        object.remove("name");
    }
    // serde_json's default map is ordered, so JSON whitespace/key order does
    // not duplicate a connection. Runtime routing/credentials ARE in the hash.
    let canonical = serde_json::to_vec(&identity).expect("JSON Value is serializable");
    let id = format!("json:{:x}", Sha256::digest(canonical));
    Ok(ImportedProfile {
        summary: ProfileSummary {
            id,
            name,
            engine,
            endpoint_count,
            has_balancer,
        },
        document,
        resources: None,
    })
}

fn clean_label(text: &str) -> String {
    text.chars()
        .filter(|c| {
            !c.is_control() && !matches!(*c, '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}')
        })
        .take(120)
        .collect::<String>()
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
}
