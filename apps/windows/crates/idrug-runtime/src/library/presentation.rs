use super::Document;
use sha2::{Digest, Sha256};
/// Same grouping boundary as the legacy UI: source, protocol, label, endpoint.
/// Complete documents remain separate, including variants within a location.
pub(super) fn metadata(
    source: &str,
    name: &str,
    document: &Document,
) -> (String, String, String, String) {
    let (protocol, address, transport) = match document {
        Document::Awg { .. } => (
            "amneziawg".to_owned(),
            String::new(),
            "AmneziaWG".to_owned(),
        ),
        Document::Json(v) => {
            let outbound = v["outbounds"].as_array().and_then(|list| {
                list.iter().find(|o| {
                    !matches!(
                        o["protocol"].as_str().or(o["type"].as_str()),
                        Some("freedom" | "blackhole" | "dns" | "direct" | "block")
                    )
                })
            });
            if let Some(o) = outbound {
                let protocol = o["protocol"]
                    .as_str()
                    .or(o["type"].as_str())
                    .unwrap_or("JSON")
                    .to_owned();
                let address = o["settings"]["vnext"][0]["address"]
                    .as_str()
                    .or(o["settings"]["servers"][0]["address"].as_str())
                    .or(o["server"].as_str())
                    .unwrap_or("")
                    .to_lowercase();
                let stream = &o["streamSettings"];
                let network = stream["network"]
                    .as_str()
                    .or(o["transport"]["type"].as_str())
                    .unwrap_or("tcp");
                let security = stream["security"].as_str().unwrap_or("");
                let transport = if security.is_empty() || security == "none" {
                    network.to_uppercase()
                } else {
                    format!(
                        "{} · {}",
                        network.to_uppercase(),
                        if security == "reality" {
                            "Reality".into()
                        } else {
                            security.to_uppercase()
                        }
                    )
                };
                (protocol, address, transport)
            } else {
                ("JSON".into(), String::new(), "JSON".into())
            }
        }
    };
    let first = name
        .split(" · ")
        .next()
        .unwrap_or(name)
        .split(" | ")
        .next()
        .unwrap_or(name)
        .split(" — ")
        .next()
        .unwrap_or(name)
        .split(" – ")
        .next()
        .unwrap_or(name);
    let mut words = first.split_whitespace().collect::<Vec<_>>();
    while words.last().is_some_and(|w| {
        [
            "xhttp",
            "splithttp",
            "tcp",
            "raw",
            "ws",
            "grpc",
            "httpupgrade",
            "быстрый",
            "устойчивый",
            "reality",
            "tls",
            "vision",
        ]
        .contains(&w.to_lowercase().as_str())
    }) {
        words.pop();
    }
    let label = words.join(" ");
    let label = label
        .trim_start_matches(|c: char| !c.is_alphanumeric())
        .trim();
    let label = if name.to_lowercase().contains("smart config")
        || name.to_lowercase().contains("smart edge")
    {
        "Smart"
    } else if label.is_empty() {
        name
    } else {
        label
    }
    .to_owned();
    let key = format!(
        "{:x}",
        Sha256::digest(format!(
            "{source}\0{}\0{}\0{address}",
            protocol.to_lowercase(),
            label.to_lowercase()
        ))
    );
    (protocol, label, key, transport)
}
