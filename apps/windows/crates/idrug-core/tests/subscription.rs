use base64::{
    engine::general_purpose::{STANDARD, URL_SAFE_NO_PAD},
    Engine,
};
use idrug_core::subscription::*;
use serde_json::json;

fn uri(net: &str) -> String {
    format!("vless://11111111-1111-4111-8111-111111111111@vpn.example.com:443?type={net}&security=tls&sni=edge.example.com&path=%2Ftest#%D0%93%D0%B5%D1%80%D0%BC%D0%B0%D0%BD%D0%B8%D1%8F")
}
fn awg() -> String {
    let key = STANDARD.encode([1u8; 32]);
    format!("[Interface]\nPrivateKey = {key}\nAddress = 10.66.0.2/32\nDNS = 1.1.1.1\nJc = 4\nS3 = 64\nI1 = <b 0x1234>\n[Peer]\nPublicKey = {key}\nAllowedIPs = 0.0.0.0/0, ::/0\nEndpoint = vpn.example.com:443\nPersistentKeepalive = 25")
}

#[test]
fn all_original_vless_transports_are_preserved() {
    for (net, key) in [
        ("tcp", "rawSettings"),
        ("raw", "rawSettings"),
        ("xhttp", "xhttpSettings"),
        ("ws", "wsSettings"),
        ("grpc", "grpcSettings"),
        ("httpupgrade", "httpupgradeSettings"),
    ] {
        let p = parse_vless(&uri(net)).unwrap();
        assert_eq!(p.summary().name, "Германия");
        assert!(p.backend_document()["outbounds"][0]["streamSettings"]
            .get(key)
            .is_some());
        assert_eq!(
            p.backend_document()["outbounds"][0]["streamSettings"]["sockopt"]["tcpUserTimeout"],
            15000
        );
    }
}
#[test]
fn xhttp_extra_survives_without_flattening() {
    let mut url = url::Url::parse(&uri("xhttp")).unwrap();
    url.query_pairs_mut().append_pair("extra",&json!({"xmux":{"maxConcurrency":"16-32"},"downloadSettings":{"address":"download.example.com"}}).to_string());
    let p = parse_vless(url.as_str()).unwrap();
    assert_eq!(
        p.backend_document()["outbounds"][0]["streamSettings"]["xhttpSettings"]["extra"]["xmux"]
            ["maxConcurrency"],
        "16-32"
    );
}
#[test]
fn mixed_base64_subscription_preserves_awg_and_vless() {
    let awg_uri = format!("amneziawg://{}#Game", URL_SAFE_NO_PAD.encode(awg()));
    let body = format!("{}\n{awg_uri}\nbroken", uri("xhttp"));
    let parsed = parse_subscription(STANDARD.encode(body).as_bytes()).unwrap();
    assert_eq!(parsed.profiles.len(), 2);
    assert_eq!(parsed.rejected, 1);
    assert!(matches!(parsed.profiles[1], Profile::Awg(_)));
}
#[test]
fn awg_json_ini_and_uri_keep_extended_parameters() {
    let ini = awg();
    let parsed = parse_awg_ini(&ini, "Game").unwrap();
    assert!(parsed.backend_ini().contains("I1 = <b 0x1234>"));
    let body = json!({"type":"amneziawg","servers":[{"name":"Game","config":ini}]}).to_string();
    assert_eq!(
        parse_subscription(body.as_bytes()).unwrap().profiles.len(),
        1
    );
    let uri = format!("amneziawg://{}#Game", URL_SAFE_NO_PAD.encode(awg()));
    assert_eq!(parse_awg_uri(&uri).unwrap().port, 443);
}
#[test]
fn awg_rejects_commands_duplicates_missing_keys_and_bad_addresses() {
    for config in [
        format!("{}\nPostUp = powershell.exe", awg()),
        awg().replace("Jc = 4", "Jc = 4\nJc = 5"),
        awg().replace("DNS = 1.1.1.1", "DNS = example.com"),
        awg().replace("10.66.0.2/32", "10.66.0.2/99"),
    ] {
        assert!(parse_awg_ini(&config, "x").is_err());
    }
}
#[test]
fn full_json_array_does_not_become_individual_outbounds() {
    let p = parse_vless(&uri("xhttp")).unwrap();
    let mut document = p.backend_document().clone();
    let second = document["outbounds"][0].clone();
    document["outbounds"].as_array_mut().unwrap().push(second);
    let parsed = parse_subscription(json!([document]).to_string().as_bytes()).unwrap();
    assert_eq!(parsed.profiles.len(), 1);
    let Profile::Json(p) = &parsed.profiles[0] else {
        panic!("wrong profile kind")
    };
    assert_eq!(p.summary().endpoint_count, 2);
}
#[test]
fn malformed_uri_does_not_hide_neighbors_and_exact_duplicates_are_removed() {
    let body = format!("{}\nvless://invalid\n{}", uri("xhttp"), uri("xhttp"));
    let parsed = parse_subscription(body.as_bytes()).unwrap();
    assert_eq!(parsed.profiles.len(), 1);
    assert_eq!(parsed.rejected, 1);
}
#[test]
fn rejects_missing_reality_material_and_duplicate_uri_keys() {
    assert!(parse_vless(&uri("xhttp").replace("security=tls", "security=reality")).is_err());
    assert!(
        parse_vless(&uri("xhttp").replace("security=tls", "security=tls&security=none")).is_err()
    );
}
#[test]
fn uri_credentials_and_awg_keys_are_not_in_debug_output() {
    let p = parse_vless(&uri("xhttp")).unwrap();
    assert!(!format!("{p:?}").contains("11111111-1111"));
    let p = parse_awg_ini(&awg(), "game").unwrap();
    assert!(!format!("{p:?}").contains("AQEBAQE"));
}

#[test]
fn trojan_shadowsocks_and_socks_keep_credentials_and_tls() {
    use idrug_core::subscription::parse_proxy_uri;
    for (uri, protocol) in [
        (
            "trojan://secret@example.com:443?sni=cdn.example.com#TLS",
            "trojan",
        ),
        (
            "ss://YWVzLTEyOC1nY206c2VjcmV0@example.com:8388#SS",
            "shadowsocks",
        ),
        ("socks5://user:secret@example.com:1080#SOCKS", "socks"),
    ] {
        let p = parse_proxy_uri(uri).unwrap();
        assert_eq!(p.backend_document()["outbounds"][0]["protocol"], protocol);
        assert!(!format!("{p:?}").contains("secret"));
        if protocol == "trojan" {
            assert_eq!(
                p.backend_document()["outbounds"][0]["streamSettings"]["tlsSettings"]["serverName"],
                "cdn.example.com"
            );
        }
    }
    assert!(parse_proxy_uri("trojan://secret@example.com?allowInsecure=1").is_err());
    assert!(parse_proxy_uri("ss://YWVzLTEyOC1nY206c2VjcmV0@example.com?plugin=arbitrary").is_err());
}

#[test]
fn shared_full_profile_envelope_retains_resources_and_complete_documents() {
    let body = serde_json::json!({"type":"idrug-full-profiles","version":1,"resources":{"domain":{"ru":["domain:example.ru"]},"ip":{"ru":["203.0.113.0/24"]}},"profiles":[{"remarks":"Automatic","outbounds":[{"tag":"p","protocol":"socks","settings":{"servers":[{"address":"example.com","port":1080}]}}],"routing":{"rules":[{"type":"field","domain":["geosite:ru"],"outboundTag":"p"}]}}]});
    let batch =
        idrug_core::subscription::parse_subscription(&serde_json::to_vec(&body).unwrap()).unwrap();
    let idrug_core::subscription::Profile::Json(profile) = &batch.profiles[0] else {
        panic!("JSON expected")
    };
    assert_eq!(
        profile.backend_resources().unwrap()["domain"]["ru"][0],
        "domain:example.ru"
    );
    assert_eq!(
        profile.backend_document()["routing"]["rules"][0]["domain"][0],
        "geosite:ru"
    );
}
