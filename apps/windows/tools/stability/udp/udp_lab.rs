// Loopback only. No driver loading. The udp module is compiled directly from
// engine-build/zeltun/src/udp. Its Wintun output is redirected to an in-process queue.
pub use zeltun::{config, ffi, packet, proc, relay, router};
mod driver {
    pub struct WintunSession(pub tokio::sync::mpsc::UnboundedSender<Vec<u8>>);
    impl WintunSession {
        pub fn inject_packet(&self, data: &[u8]) -> bool {
            self.0.send(data.to_vec()).is_ok()
        }
    }
}
#[path = "../../../engine-build/zeltun/src/udp/mod.rs"]
pub mod udp;
use std::{
    net::SocketAddr,
    process::{Child, Command, Stdio},
    sync::Arc,
    time::Duration,
};
use tokio::{
    net::{TcpStream, UdpSocket},
    time::{sleep, sleep_until, timeout_at, Instant},
};
struct Owned(Child);
impl Drop for Owned {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}
fn own(mut cmd: Command) -> Owned {
    Owned(
        cmd.stderr(Stdio::null())
            .stdout(Stdio::null())
            .stdin(Stdio::null())
            .spawn()
            .unwrap(),
    )
}
fn launch_origin(port: u16) -> Owned {
    let mut c = Command::new(std::env::current_dir().unwrap().join("origin.exe"));
    c.arg(port.to_string());
    if std::env::args().nth(1).as_deref() == Some("silence") {
        c.arg("silence");
    }
    own(c)
}
fn launch_xray() -> Owned {
    let mut c = Command::new(
        std::path::PathBuf::from(std::env::var_os("IDRUG_TEST_CORE_DIR").unwrap()).join("xray.exe"),
    );
    c.args(["run", "-config", "lab.json"]);
    own(c)
}
async fn ready(addr: SocketAddr) {
    for _ in 0..50 {
        if TcpStream::connect(addr).await.is_ok() {
            return;
        }
        sleep(Duration::from_millis(50)).await;
    }
    panic!("listener not ready");
}
async fn local() -> UdpSocket {
    UdpSocket::bind("127.0.0.1:0").await.unwrap()
}
#[tokio::main(flavor = "multi_thread", worker_threads = 2)]
async fn main() {
    let silent = std::env::args().nth(1).as_deref() == Some("silence");
    let recycle = std::env::args().nth(1).as_deref() == Some("restart-core");
    let port = || std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let (a, b) = (port(), port());
    let (front, upstream) = (a.local_addr().unwrap(), b.local_addr().unwrap());
    drop((a, b));
    let cfg = serde_json::json!({
        "log":{"loglevel":"none"},
        "inbounds":[{"tag":"main","listen":"127.0.0.1","port":front.port(),"protocol":"socks","settings":{"auth":"password","accounts":[{"user":"qa","pass":"test"}],"ip":"127.0.0.1","udp":true}}],
        "outbounds":[{"tag":"test","protocol":"socks","settings":{"servers":[{"address":"127.0.0.1","port":upstream.port()}]},"streamSettings":{"sockopt":{"domainStrategy":"ForceIPv4"}}}],
        "dns":{"queryStrategy":"UseIPv4"}
    });
    std::fs::write("lab.json", cfg.to_string()).unwrap();
    let mut origin = Some(launch_origin(upstream.port()));
    ready(upstream).await;
    let mut core = Some(launch_xray());
    ready(front).await;
    zeltun::config::OPTIONS.set_options(
        config::OPT_OS_APP_BINDING | config::OPT_SCOPED_ROUTE | config::OPT_STRICT_ANTI_LEAK,
        1360,
    );
    *relay::AUTH.lock().unwrap() = Some(("qa".into(), "test".into()));
    config::live_config().set_socks_addr(front);
    assert_eq!(ffi::zeltun_set_tun_behavior(1, 1, 60), 0);
    assert_eq!(config::live_config().udp_timeout_ms(), 60_000);
    let udp = udp::UdpManager::new_live(tokio::runtime::Handle::current());
    let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel();
    let sink = Arc::new(driver::WintunSession(tx));
    let input = local().await;
    let lab = input.local_addr().unwrap();
    let echo = local().await;
    let direct = local().await;
    let echo_addr = echo.local_addr().unwrap();
    let old = local().await;
    let fresh = local().await;
    let old_port = old.local_addr().unwrap().port();
    let new_port = fresh.local_addr().unwrap().port();
    tokio::spawn(async move {
        let mut b = [0; 32];
        while let Ok((n, r)) = echo.recv_from(&mut b).await {
            echo.send_to(&b[..n], r).await.unwrap();
        }
    });
    println!("phase,sample,relative_ms,old,fresh,loopback_control");
    let start = Instant::now();
    for i in 0..(if silent {
        38
    } else if recycle {
        60
    } else {
        164
    }) {
        if !silent && i == 10 {
            drop(origin.take());
        }
        if !silent && i == 18 {
            origin = Some(launch_origin(upstream.port()));
            ready(upstream).await;
        }
        if recycle && i == 38 {
            drop(core.take());
            sleep(Duration::from_millis(350)).await;
            core = Some(launch_xray());
            ready(front).await;
        }
        if !recycle && i == 154 {
            sleep(Duration::from_secs(67)).await;
        }
        let phase = match i {
            0..=9 => "before",
            10..=17 if silent => "silent",
            10..=17 => "down",
            _ if silent => "replies_resumed",
            38.. if recycle => "core_restarted",
            154.. => "after_idle",
            _ => "restored",
        };
        let tick = Instant::now();
        let data = [b'G', b'A', b'M', b'E', (i >> 8) as u8, i as u8];
        let mut b = [0; 32];
        direct.send_to(&data, echo_addr).await.unwrap();
        let control = timeout_at(tick + Duration::from_millis(200), direct.recv(&mut b))
            .await
            .is_ok_and(|r| r.is_ok_and(|n| b[..n] == data));
        let count = if i >= 18 { 2 } else { 1 };
        for sock in [&old, &fresh].iter().take(count) {
            sock.send_to(&data, lab).await.unwrap();
            let (n, from) = tokio::time::timeout(Duration::from_secs(1), input.recv_from(&mut b))
                .await
                .unwrap()
                .unwrap();
            assert_eq!(sock.local_addr().unwrap().port(), from.port());
            udp.handle_outbound(
                &sink,
                [198, 18, 0, 1],
                from.port(),
                [192, 0, 2, 1],
                19000,
                &b[..n],
            );
        }
        let mut got = [false; 2];
        while let Ok(Some(pkt)) = timeout_at(tick + Duration::from_millis(380), rx.recv()).await {
            if pkt.len() != 36 || pkt[28..34] != data {
                continue;
            }
            let outport = u16::from_be_bytes([pkt[22], pkt[23]]);
            let idx = if outport == old_port {
                0
            } else if outport == new_port {
                1
            } else {
                continue;
            };
            let client = if idx == 0 { &old } else { &fresh };
            input
                .send_to(&pkt[28..], client.local_addr().unwrap())
                .await
                .unwrap();
            got[idx] = timeout_at(tick + Duration::from_millis(430), client.recv(&mut b))
                .await
                .is_ok_and(|r| matches!(r, Ok(8)) && b[..6] == data);
            if got[..count].iter().all(|v| *v) {
                break;
            }
        }
        println!(
            "{},{},{},{},{},{}",
            phase,
            i,
            tick.duration_since(start).as_millis(),
            got[0] as u8,
            if i < 18 {
                "-"
            } else if got[1] {
                "1"
            } else {
                "0"
            },
            control as u8
        );
        sleep_until(tick + Duration::from_millis(500)).await;
    }
    drop((core, origin));
}
