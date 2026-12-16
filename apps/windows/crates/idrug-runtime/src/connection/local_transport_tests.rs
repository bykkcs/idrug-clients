//! Optional end-to-end checks for the packaged profile worker. Both Xray peers
//! bind only to loopback. A mock HTTP proxy consumes CONNECT and returns a
//! fixed response. It never dials the requested destination. No TUN, WFP, system trust store or user profiles.
use super::*;
use serde_json::json;
use std::net::Ipv4Addr;
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{TcpListener, UdpSocket},
};

#[tokio::test]
#[ignore = "requires assembled Windows cores and an ephemeral local test certificate"]
async fn vless_xhttp_tls_loopback() {
    check_transport(false).await;
}

#[tokio::test]
#[ignore = "requires assembled Windows cores and an ephemeral local test certificate"]
async fn hysteria2_tls_loopback() {
    check_transport(true).await;
}

async fn check_transport(hy2: bool) {
    let _ = rustls::crypto::ring::default_provider().install_default();
    let bundle = CoreBundle::new(std::env::var_os("IDRUG_TEST_CORE_DIR").unwrap().into()).unwrap();
    bundle.verify().unwrap();
    let work = WorkDir::create(&std::env::temp_dir()).unwrap();
    let tls = std::path::PathBuf::from(std::env::var_os("IDRUG_TEST_TLS_DIR").unwrap());
    let cert = std::fs::read_to_string(tls.join("test.crt")).unwrap();
    let key = zeroize::Zeroizing::new(std::fs::read_to_string(tls.join("test.key")).unwrap());
    let pin = std::fs::read_to_string(tls.join("test.sha256")).unwrap();
    let pin = pin.trim();
    assert!(pin.len() == 64 && pin.bytes().all(|c| c.is_ascii_hexdigit()));

    let host = Ipv4Addr::LOCALHOST;
    let service = TcpListener::bind((host, 0)).await.unwrap();
    let fixed = service.local_addr().unwrap();
    // A direct connection to the URL below can never return our response.
    let decoy = TcpListener::bind((host, 0)).await.unwrap();
    let url = format!("http://{}/offline", decoy.local_addr().unwrap());
    let port = if hy2 {
        UdpSocket::bind((host, 0))
            .await
            .unwrap()
            .local_addr()
            .unwrap()
            .port()
    } else {
        TcpListener::bind((host, 0))
            .await
            .unwrap()
            .local_addr()
            .unwrap()
            .port()
    };
    let id = "11111111-1111-4111-8111-111111111111";
    let (uri, mut inbound) = if hy2 {
        (
            format!(
                "hy2://local:p%40ss%3Aword@{host}:{port}/?sni=transport.example.test&insecure=0"
            ),
            json!({"protocol":"hysteria","settings":{"version":2,"users":[{"auth":"local:p@ss:word"}]},
                "streamSettings":{"network":"hysteria","security":"tls","hysteriaSettings":{"version":2}}}),
        )
    } else {
        (
            format!("vless://{id}@{host}:{port}?security=tls&sni=transport.example.test&type=xhttp&path=%2Foffline"),
            json!({"protocol":"vless","settings":{"decryption":"none","clients":[{"id":id}]},
                "streamSettings":{"network":"xhttp","security":"tls","xhttpSettings":{"path":"/offline"}}}),
        )
    };
    inbound["listen"] = json!(host);
    inbound["port"] = json!(port);
    inbound["streamSettings"]["tlsSettings"] = json!({"certificates":[{
        "certificate":cert.lines().collect::<Vec<_>>(),
        "key":key.lines().collect::<Vec<_>>()
    }]});
    let config = work
        .write(
            "core.json",
            &json!({
                "log":{"loglevel":"warning"}, "inbounds":[inbound],
                "outbounds":[{"protocol":"http","settings":{"servers":[{"address":host,"port":fixed.port()}]}}]
            }),
        )
        .unwrap();
    let mut server = Process::spawn(
        &bundle.path("xray.exe"),
        &["run", "-config", config.to_str().unwrap()],
        &bundle.root,
    )
    .unwrap();

    let mut input = idrug_core::subscription::parse_subscription(uri.as_bytes()).unwrap();
    assert_eq!((input.profiles.len(), input.rejected), (1, 0));
    let request = Request {
        profile: input.profiles.remove(0),
        policy: NetworkPolicy::default(),
    };
    let target = decoy.local_addr().unwrap();
    let worker = tokio::spawn(async move {
        // Exactly two successful HTTP requests, one per local SOCKS listener.
        for n in 1..=2 {
            let (mut io, peer) = service.accept().await.unwrap();
            assert!(peer.ip().is_loopback());
            for handshake in [true, false] {
                let mut buf = Vec::new();
                while !buf.ends_with(b"\r\n\r\n") && buf.len() < 4096 {
                    buf.push(io.read_u8().await.unwrap());
                }
                if handshake {
                    assert!(buf.starts_with(format!("CONNECT {target} ").as_bytes()));
                    io.write_all(b"HTTP/1.1 200 Connection Established\r\n\r\n")
                        .await
                        .unwrap();
                } else {
                    assert!(buf.starts_with(b"GET /offline HTTP/1.1\r\n"));
                }
            }
            let body = format!("loopback-{n}");
            io.write_all(
                format!(
                    "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                    body.len()
                )
                .as_bytes(),
            )
            .await
            .unwrap();
            io.shutdown().await.unwrap();
        }
        service
    });
    let mut run = Running::prepare(&bundle, &work.path, &request).unwrap();
    // Trust only this test's short-lived certificate, never change global trust.
    run.plan.core["outbounds"][0]["streamSettings"]["tlsSettings"]["pinnedPeerCertSha256"] =
        json!(pin);
    run.spawn_proxy().await.unwrap();
    assert!(server.alive().unwrap());
    for (i, port) in [run.plan.proxy_port, run.plan.probe_port]
        .into_iter()
        .enumerate()
    {
        let reply = fetch(&run, port, &url).await.unwrap();
        assert_eq!(reply, format!("loopback-{}", i + 1));
    }
    run.stop().await.unwrap();
    let service = worker.await.unwrap();

    let mut wrong = Running::prepare(&bundle, &work.path, &request).unwrap();
    wrong.plan.core["outbounds"][0]["streamSettings"]["tlsSettings"]["pinnedPeerCertSha256"] =
        json!("01".repeat(32));
    wrong.spawn_proxy().await.unwrap();
    assert!(fetch(&wrong, wrong.plan.proxy_port, &url).await.is_err());
    assert!(server.alive().unwrap() && wrong.alive());
    assert!(
        tokio::time::timeout(Duration::from_millis(100), service.accept())
            .await
            .is_err()
    );
    assert!(
        tokio::time::timeout(Duration::from_millis(100), decoy.accept())
            .await
            .is_err()
    );
    wrong.stop().await.unwrap();
    server.stop().await.unwrap();
    assert!(work.remove_config("core.json"));
}

async fn fetch(run: &Running, port: u16, url: &str) -> std::result::Result<String, reqwest::Error> {
    let proxy = reqwest::Proxy::all(format!("socks5h://127.0.0.1:{port}"))?
        .basic_auth(&run.plan.auth.username, &run.plan.auth.password);
    crate::http::client_builder()
        .no_proxy()
        .proxy(proxy)
        .timeout(Duration::from_secs(5))
        .build()?
        .get(url)
        .send()
        .await?
        .error_for_status()?
        .text()
        .await
}
