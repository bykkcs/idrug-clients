use super::Document;
use sha2::{Digest, Sha256};

/// Same grouping boundary as the mobile UI: source, protocol, smart/standard category, label, endpoint.
/// Complete Smart documents and Apple variants remain separate cards.
pub(super) fn metadata(
    source: &str,
    name: &str,
    document: &Document,
) -> (String, String, String, String) {
    let (protocol, address, transport, has_embedded_rules) = match document {
        Document::Awg { .. } => (
            "amneziawg".to_owned(),
            String::new(),
            "AmneziaWG".to_owned(),
            false,
        ),
        Document::Json(v) => {
            let has_balancer = v
                .pointer("/routing/balancers")
                .and_then(|b| b.as_array())
                .is_some_and(|b| !b.is_empty());
            let has_rules = has_balancer
                || v.pointer("/routing/rules")
                    .and_then(|r| r.as_array())
                    .is_some_and(|r| r.len() > 1);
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
                let network = if has_balancer {
                    "Auto"
                } else {
                    stream["network"]
                        .as_str()
                        .or(o["transport"]["type"].as_str())
                        .unwrap_or("tcp")
                };
                let security = stream["security"].as_str().unwrap_or("");
                let net_display = if network.eq_ignore_ascii_case("auto") {
                    "Auto".to_owned()
                } else if network.eq_ignore_ascii_case("raw") {
                    "TCP".to_owned()
                } else if network.eq_ignore_ascii_case("splithttp") {
                    "XHTTP".to_owned()
                } else {
                    network.to_uppercase()
                };
                let transport = if security.is_empty() || security == "none" {
                    net_display
                } else {
                    format!(
                        "{} · {}",
                        net_display,
                        if security == "reality" {
                            "Reality".into()
                        } else {
                            security.to_uppercase()
                        }
                    )
                };
                (protocol, address, transport, has_rules)
            } else {
                ("JSON".into(), String::new(), "JSON".into(), false)
            }
        }
    };

    let noise_words = [
        "xhttp",
        "splithttp",
        "tcp",
        "raw",
        "ws",
        "websocket",
        "grpc",
        "httpupgrade",
        "быстрый",
        "устойчивый",
        "reality",
        "tls",
        "vision",
    ];

    let base = name
        .split(" | ")
        .next()
        .unwrap_or(name)
        .split(" — ")
        .next()
        .unwrap_or(name)
        .split(" – ")
        .next()
        .unwrap_or(name);

    // Strip trailing " · <segment>" only if the segment consists of transport/security noise words,
    // preserving meaningful location qualifiers such as "Москва · Мультихоп".
    let mut parts = base.split(" · ").collect::<Vec<_>>();
    while parts.len() > 1 {
        let last = parts.last().copied().unwrap_or("").trim();
        let is_noise = last
            .split_whitespace()
            .all(|w| noise_words.contains(&w.to_lowercase().as_str()));
        if is_noise {
            parts.pop();
        } else {
            break;
        }
    }
    let joined = parts.join(" · ");

    let mut words = joined
        .split_whitespace()
        .filter(|w| {
            let trimmed = w.trim_matches(|c: char| !c.is_alphanumeric());
            !trimmed.is_empty() || *w == "·"
        })
        .collect::<Vec<_>>();
    while words.last().is_some_and(|w| {
        noise_words.contains(
            &w.trim_matches(|c: char| !c.is_alphanumeric())
                .to_lowercase()
                .as_str(),
        )
    }) {
        words.pop();
    }
    while words.last() == Some(&"·") {
        words.pop();
    }

    let cleaned = words.join(" ");
    let label = cleaned
        .trim_matches(|c: char| !c.is_alphanumeric())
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

    let lower_name = name.to_lowercase();
    let is_smart = name.contains('🧠')
        || name.contains('🛟')
        || name.contains('🔀')
        || lower_name.contains("лучший для вас")
        || lower_name.contains("best for you")
        || lower_name.contains("smart config")
        || lower_name.contains("smart edge");
    let has_apple = name.contains('🍏');

    let variant_discriminator = if is_smart || has_apple || has_embedded_rules {
        format!(
            "\0{}\0{}\0{}",
            if is_smart { "smart" } else { "std" },
            if has_apple { "apple" } else { "" },
            name.trim()
        )
    } else {
        String::new()
    };

    let key = format!(
        "{:x}",
        Sha256::digest(format!(
            "{source}\0{}\0{}\0{address}{variant_discriminator}",
            protocol.to_lowercase(),
            label.to_lowercase()
        ))
    );
    (protocol, label, key, transport)
}
