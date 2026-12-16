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
fn retired_profiles_are_rejected_without_losing_valid_entries() {
    let old = format!("amneziawg://{}", URL_SAFE_NO_PAD.encode(awg()));
    let body = format!("{}\n{old}", uri("xhttp"));
    let batch = parse_subscription(STANDARD.encode(body).as_bytes()).unwrap();
    assert_eq!((batch.profiles.len(), batch.rejected), (1, 1));
    assert!(parse_subscription(awg().as_bytes()).is_err());
}
#[test]
fn full_json_array_does_not_become_individual_outbounds() {
    let p = parse_vless(&uri("xhttp")).unwrap();
    let mut document = p.backend_document().clone();
    let second = document["outbounds"][0].clone();
    document["outbounds"].as_array_mut().unwrap().push(second);
    let parsed = parse_subscription(json!([document]).to_string().as_bytes()).unwrap();
    assert_eq!(parsed.profiles.len(), 1);
    let Profile::Json(p) = &parsed.profiles[0];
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
fn uri_credentials_are_not_in_debug_output() {
    let p = parse_vless(&uri("xhttp")).unwrap();
    assert!(!format!("{p:?}").contains("11111111-1111"));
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
    let idrug_core::subscription::Profile::Json(profile) = &batch.profiles[0];
    assert_eq!(
        profile.backend_resources().unwrap()["domain"]["ru"][0],
        "domain:example.ru"
    );
    assert_eq!(
        profile.backend_document()["routing"]["rules"][0]["domain"][0],
        "geosite:ru"
    );
}

#[test]
fn hy2_both_schemes_keep_order_and_auth_without_insecure_tls() {
    let lines = "hy2://id:p%40ss%3Aword@vpn.example.test/?sni=edge.example.test&insecure=0#First\nHYSTERIA2://token%40secret@vpn2.example.test:8443#Second";
    let batch = parse_subscription(STANDARD.encode(lines).as_bytes()).unwrap();
    assert_eq!((batch.profiles.len(), batch.rejected), (2, 0));
    for (index, (host, port, auth, sni, label)) in [
        (
            "vpn.example.test",
            443,
            "id:p@ss:word",
            "edge.example.test",
            "First",
        ),
        (
            "vpn2.example.test",
            8443,
            "token@secret",
            "vpn2.example.test",
            "Second",
        ),
    ]
    .into_iter()
    .enumerate()
    {
        let Profile::Json(p) = &batch.profiles[index];
        assert_eq!(p.primary_endpoint(), Some((host.to_owned(), port)));
        assert_eq!(p.summary().name, label);
        let outbound = &p.backend_document()["outbounds"][0];
        assert_eq!(outbound["protocol"], "hysteria");
        assert_eq!(outbound["settings"]["version"], 2);
        let stream = &outbound["streamSettings"];
        assert_eq!(stream["network"], "hysteria");
        assert_eq!(stream["security"], "tls");
        assert_eq!(stream["tlsSettings"], json!({"serverName":sni}));
        assert_eq!(stream["hysteriaSettings"], json!({"version":2,"auth":auth}));
        assert!(!format!("{p:?}").contains(auth));
    }
}

#[test]
fn unsupported_transport_and_tls_options_are_never_silently_removed() {
    for opts in [
        "insecure=1",
        "allowInsecure=true",
        "ALLOWINSECURE=1",
        "security=none",
        "pinSHA256=abc",
        "obfs=salamander",
        "ech=config",
        "sni=host&sni=other",
        "sni=bad%0Aname",
        "sni=",
    ] {
        assert!(
            parse_proxy_uri(&format!("hy2://pw@vpn.example.test/?{opts}")).is_err(),
            "{opts}"
        );
    }
    for raw in [
        "hy2://a%0Ab@vpn.example.test",
        "hy2://a@vpn.example.test:0",
        "hy2://a@vpn.example.test:123,5000-6000/",
        "hysteria2://pw@host.invalid/unknown",
    ] {
        assert!(parse_proxy_uri(raw).is_err());
    }
    for key in ["allowInsecure", "insecure", "InSecure", "skip-cert-verify"] {
        assert!(parse_vless(
            &uri("ws").replace("security=tls", &format!("security=tls&{key}=true"))
        )
        .is_err());
    }
}
