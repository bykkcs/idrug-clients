use idrug_core::config::*;
use serde_json::{json, Value};

fn automatic() -> Value {
    let mut outbounds: Vec<Value> = (0..6)
        .map(|i| {
            json!({
                "tag":format!("auto-entry-{i}"),"protocol":"vless",
                "settings":{"vnext":[{"address":"vpn.example.com","port":443,
                    "users":[{"id":"11111111-1111-4111-8111-111111111111","encryption":"none"}]}]},
                "streamSettings":{"network":"xhttp","security":"tls","xhttpSettings":{
                    "path":"/fixture","mode":"auto","extra":{"xmux":{"maxConcurrency":"16-32"}}}}
            })
        })
        .collect();
    outbounds.push(json!({"tag":"direct","protocol":"freedom"}));
    outbounds.push(json!({"tag":"block","protocol":"blackhole"}));
    json!({"remarks":"Лучший для вас","meta":{"fixture":true},"inbounds":[],"outbounds":outbounds,
        "dns":{"servers":["https://1.1.1.1/dns-query"]},
        "routing":{"rules":[{"domain":["domain:example.com"],"balancerTag":"auto-entry"}],
            "balancers":[{"tag":"auto-entry","selector":["auto-entry-"],"strategy":{"type":"leastPing"}}]},
        "policy":{"levels":{"0":{"connIdle":300}}},"stats":{},
        "observatory":{"subjectSelector":["auto-entry-"],"probeURL":"https://example.com/","probeInterval":"30s"}})
}

#[test]
fn keeps_full_automatic_config_as_one_profile() {
    let config = automatic();
    let batch = import_json(&serde_json::to_vec(&config).unwrap()).unwrap();
    assert!(batch.issues.is_empty());
    assert_eq!(batch.profiles.len(), 1);
    let profile = &batch.profiles[0];
    assert_eq!(profile.backend_document(), &config);
    assert_eq!(profile.summary().endpoint_count, 6);
    assert!(profile.summary().has_balancer);
    assert_eq!(profile.summary().engine, Engine::Xray);
}

#[test]
fn sing_box_selector_and_dns_survive() {
    let config = json!({"name":"sing-box","outbounds":[{"type":"selector","tag":"proxy","outbounds":["one"]},
        {"type":"vless","tag":"one","server":"vpn.example.com","server_port":443,"uuid":"secret-fixture"}],
        "dns":{"servers":[{"type":"https","tag":"dns","server":"1.1.1.1"}]},"route":{"final":"proxy"}});
    let batch = import_json(&serde_json::to_vec(&config).unwrap()).unwrap();
    let p = &batch.profiles[0];
    assert_eq!(p.summary().engine, Engine::SingBox);
    assert_eq!(p.summary().endpoint_count, 1);
    assert!(p.summary().has_balancer);
    assert_eq!(p.backend_document(), &config);
}

#[test]
fn malformed_entry_does_not_hide_valid_neighbors() {
    let config = json!([automatic(),{"outbounds":[{"type":"direct"}]},"not-a-profile"]);
    let batch = import_json(&serde_json::to_vec(&config).unwrap()).unwrap();
    assert_eq!(batch.profiles.len(), 1);
    assert_eq!(
        batch.issues.iter().map(|i| i.index).collect::<Vec<_>>(),
        vec![1, 2]
    );
}

#[test]
fn mixed_engines_are_reported_instead_of_guessed() {
    let mixed = json!({"outbounds":[{"protocol":"vless"},{"type":"direct"}]});
    let batch = import_json(&serde_json::to_vec(&mixed).unwrap()).unwrap();
    assert!(batch.profiles.is_empty());
    assert_eq!(batch.issues[0].code, "mixed_or_unknown_engine");
}

#[test]
fn duplicate_and_renamed_documents_share_identity() {
    let config = automatic();
    let mut renamed = config.clone();
    renamed["remarks"] = json!("Новое имя");
    let batch = import_json(&serde_json::to_vec(&json!([config, renamed])).unwrap()).unwrap();
    assert_eq!(batch.profiles.len(), 1);
}

#[test]
fn routing_changes_are_not_duplicates() {
    let config = automatic();
    let mut other = config.clone();
    other["routing"]["domainStrategy"] = json!("AsIs");
    let batch = import_json(&serde_json::to_vec(&json!([config, other])).unwrap()).unwrap();
    assert_eq!(batch.profiles.len(), 2);
}

#[test]
fn public_summary_and_debug_do_not_expose_configuration_secrets() {
    let config = automatic();
    let batch = import_json(&serde_json::to_vec(&config).unwrap()).unwrap();
    let summary = serde_json::to_string(batch.profiles[0].summary()).unwrap();
    let debug = format!("{:?}", batch);
    for text in [summary, debug] {
        for secret in [
            "11111111-1111-4111-8111-111111111111",
            "vpn.example.com",
            "/fixture",
            "vnext",
        ] {
            assert!(!text.contains(secret), "leaked {secret}");
        }
    }
}

#[test]
fn errors_never_echo_bad_secret_values() {
    let error = import_json(br#"{"token":"secret-do-not-echo", broken}"#).unwrap_err();
    assert!(!error.to_string().contains("secret-do-not-echo"));
}

#[test]
fn enforces_size_count_empty_and_recursion_limits() {
    assert_eq!(import_json(&[]).unwrap_err(), ImportError::Empty);
    assert_eq!(
        import_json(&vec![b' '; MAX_IMPORT_BYTES + 1]).unwrap_err(),
        ImportError::TooLarge
    );
    let entries = vec![automatic(); MAX_PROFILES + 1];
    assert_eq!(
        import_json(&serde_json::to_vec(&entries).unwrap()).unwrap_err(),
        ImportError::TooManyProfiles
    );
    assert!(import_json(format!("{}0{}", "[".repeat(200), "]".repeat(200)).as_bytes()).is_err());
}

#[test]
fn byte_order_mark_and_cyrillic_labels_work() {
    let mut bytes = vec![0xef, 0xbb, 0xbf];
    bytes.extend(serde_json::to_vec(&automatic()).unwrap());
    assert_eq!(
        import_json(&bytes).unwrap().profiles[0].summary().name,
        "Лучший для вас"
    );
}
