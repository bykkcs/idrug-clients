//! Run explicitly on Windows with a mirrored WSL distro and Python 3 installed.
//! No adapter, global proxy, system routes or DNS settings are changed.
use std::{
    process::Command,
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc,
    },
    time::Duration,
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::TcpListener,
};
use zeltun::{proc::flow_owner, RouteAction, SplitMode, SplitRouter};

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
#[ignore = "requires a mirrored WSL instance"]
async fn wsl_stream_uses_except_default() {
    tokio::time::timeout(Duration::from_secs(20), async {
        // The external-core variant places an authenticated Xray SOCKS inbound
        // between the redirect and our controlled SOCKS destination.
        let mock_port = std::env::var("IDRUG_TEST_MOCK_PORT")
            .map(|s| s.parse::<u16>().unwrap())
            .unwrap_or(0);
        let socks = TcpListener::bind((std::net::Ipv4Addr::LOCALHOST, mock_port))
            .await
            .unwrap();
        let front_port = std::env::var("IDRUG_TEST_XRAY_PORT")
            .map(|s| s.parse::<u16>().unwrap())
            .unwrap_or(socks.local_addr().unwrap().port());
        let redirect = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let control = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let ports = [
            control.local_addr().unwrap().port(),
            redirect.local_addr().unwrap().port(),
        ];
        let dst = [203, 0, 113, 9];
        let router = Arc::new(SplitRouter::new(SplitMode::Exclude, &["chrome.exe"]));
        assert!(zeltun::ffi::ROUTER.set(router.clone()).is_ok());
        *zeltun::relay::AUTH.lock().unwrap() = Some(("u".into(), "p".into()));
        zeltun::driver::start_tcp_redirect_router(
            redirect,
            Arc::new(AtomicBool::new(true)),
            format!("127.0.0.1:{front_port}"),
            0,
            [0; 4],
        );
        let echo = tokio::spawn(async move {
            let (mut s, _) = socks.accept().await.unwrap();
            let mut buf = [0; 10];
            s.read_exact(&mut buf[..3]).await.unwrap();
            assert_eq!(&buf[..3], &[5, 1, 2]);
            s.write_all(&[5, 2]).await.unwrap();
            s.read_exact(&mut buf[..5]).await.unwrap();
            assert_eq!(&buf[..5], &[1, 1, b'u', 1, b'p']);
            s.write_all(&[1, 0]).await.unwrap();
            s.read_exact(&mut buf).await.unwrap();
            assert_eq!(buf, [5, 1, 0, 1, 203, 0, 113, 9, 1, 187]);
            s.write_all(&[5, 0, 0, 1, 127, 0, 0, 1, 0, 0])
                .await
                .unwrap();
            s.read_exact(&mut buf[..6]).await.unwrap();
            assert_eq!(&buf[..6], b"WSL_OK");
            s.write_all(&buf[..6]).await.unwrap();
        });
        let guest = tokio::task::spawn_blocking(move || {
            Command::new("wsl.exe")
                .args([
                    "--exec",
                    "python3",
                    "-c",
                    r#"
import socket,struct,sys
s=socket.socket()
s.settimeout(8)
s.bind(('127.0.0.1',0))
u=socket.socket(type=socket.SOCK_DGRAM)
u.bind(('127.0.0.1',0))
with socket.create_connection(('127.0.0.1',int(sys.argv[1])),8) as c:
    c.sendall(struct.pack('!HH',s.getsockname()[1],u.getsockname()[1]))
    assert c.recv(1)==b'!'
    s.connect(('127.0.0.1',int(sys.argv[2])))
    s.sendall(b'WSL_OK')
    assert s.makefile('rb').read(6)==b'WSL_OK'
"#,
                    &ports[0].to_string(),
                    &ports[1].to_string(),
                ])
                .status()
                .unwrap()
        });
        let (mut ctl, _) = control.accept().await.unwrap();
        let tp = ctl.read_u16().await.unwrap();
        let up = ctl.read_u16().await.unwrap();
        let owner = flow_owner::udp(up, true);
        assert_eq!(owner, flow_owner::Owner::Absent);
        assert_eq!(router.decide_owner(owner, dst), RouteAction::Proxy);
        zeltun::SESSIONS.store(tp, dst, 443);
        ctl.write_all(b"!").await.unwrap();
        assert!(guest.await.unwrap().success());
        echo.await.unwrap();
        assert_eq!(zeltun::ffi::TCP_OWNER_ABSENT.load(Ordering::Relaxed), 1);
    })
    .await
    .expect("WSL relay timeout");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
#[ignore = "requires installed Google Chrome"]
async fn chrome_socket_matches_exact_peer_and_exception() {
    use std::process::Stdio;
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let endpoint = listener.local_addr().unwrap();
    let profile = std::env::temp_dir().join(format!(
        "idrug-split-test-{}-{}",
        std::process::id(),
        endpoint.port()
    ));
    let exe = std::path::Path::new(&std::env::var_os("ProgramFiles").unwrap())
        .join("Google/Chrome/Application/chrome.exe");
    let mut child = Command::new(exe)
        .args([
            "--headless",
            "--disable-gpu",
            "--disable-extensions",
            "--disable-background-networking",
            "--no-first-run",
            "--no-proxy-server",
            "--dump-dom",
        ])
        .arg(format!("--user-data-dir={}", profile.display()))
        .arg(format!("http://{endpoint}"))
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .unwrap();
    let check = tokio::time::timeout(Duration::from_secs(15), async {
        let (mut stream, peer) = listener.accept().await.unwrap();
        let mut buf = [0u8; 2048];
        let size = stream.read(&mut buf).await.unwrap();
        let owner = flow_owner::tcp(peer.port(), [127, 0, 0, 1], endpoint.port());
        let dst = [203, 0, 113, 9];
        let router = SplitRouter::new(SplitMode::Exclude, &["chrome.exe"]);
        let except = router.decide_owner(owner, dst);
        router.set_rules(SplitMode::Include, "chrome.exe");
        let only = router.decide_owner(owner, dst);
        stream
            .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nOK")
            .await
            .unwrap();
        (owner, except, only, size)
    })
    .await;
    for _ in 0..30 {
        if child.try_wait().unwrap().is_some() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    let _ = child.kill();
    let _ = child.wait();
    let _ = std::fs::remove_dir_all(profile);
    let (owner, except, only, size) = check.expect("Chrome loopback HTTP timeout");
    assert!(size > 0 && matches!(owner, flow_owner::Owner::Process(_)));
    assert_eq!(except, RouteAction::Direct);
    assert_eq!(only, RouteAction::Proxy);
}
