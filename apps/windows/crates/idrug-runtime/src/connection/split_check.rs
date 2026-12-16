//! Exercises the packaged Xray and the actual Zeltun SOCKS clients on loopback.
use super::{bundle::WorkDir, plan::ProxyAuth, CoreBundle, Process};
use serde_json::{json, Value};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{TcpListener, UdpSocket},
    time::{timeout, Duration},
};

pub async fn run() -> Result<Value, Box<dyn std::error::Error>> {
    let bundle = CoreBundle::discover()?;
    bundle.verify()?;
    let work = WorkDir::create(&std::env::temp_dir().join("idrug-split-check"))?;
    let reserve = TcpListener::bind("127.0.0.1:0").await?;
    let socks = reserve.local_addr()?;
    let auth = ProxyAuth::random()?;
    let config = work.write("core.json", &json!({
        "log":{"loglevel":"none"},
        "inbounds":[{"listen":"127.0.0.1","port":socks.port(),"protocol":"socks",
        "settings":{"auth":"password","accounts":[{"user":auth.username,"pass":auth.password.as_str()}],"udp":true,"ip":"127.0.0.1"}}],
        "outbounds":[{"protocol":"freedom"}]}))?;
    drop(reserve);
    let mut core = Process::spawn(
        &bundle.path("xray.exe"),
        &["run", "-config", config.to_str().ok_or("Invalid path")?],
        &bundle.root,
    )?;
    let test = timeout(Duration::from_secs(12), async {
        while tokio::net::TcpStream::connect(socks).await.is_err() {
            if !core.alive()? {
                return Err("Xray exited".into());
            }
            tokio::time::sleep(Duration::from_millis(25)).await;
        }
        *zeltun::relay::AUTH.lock().unwrap() =
            Some((auth.username.clone(), auth.password.to_string()));
        let tcp = TcpListener::bind("127.0.0.1:0").await?;
        let mut proxied = zeltun::relay::dial_socks5_tcp(
            socks,
            [127, 0, 0, 1],
            tcp.local_addr()?.port(),
            0,
            [0; 4],
        )
        .await?;
        let (mut origin, _) = tcp.accept().await?;
        proxied.write_all(b"tcp").await?;
        let mut buf = [0u8; 3];
        origin.read_exact(&mut buf).await?;
        if buf != *b"tcp" {
            return Err("TCP payload mismatch".into());
        }
        let udp = UdpSocket::bind("127.0.0.1:0").await?;
        let client = zeltun::udp::Socks5UdpClient::connect(socks, 0).await?;
        client
            .send_packet([127, 0, 0, 1], udp.local_addr()?.port(), b"udp")
            .await?;
        let (len, from) = udp.recv_from(&mut buf).await?;
        if len != 3 || buf != *b"udp" {
            return Err("UDP payload mismatch".into());
        }
        udp.send_to(b"ack", from).await?;
        let (len, _, _) = client.recv_packet(&mut buf).await?;
        if len != 3 || buf != *b"ack" {
            return Err("UDP reply mismatch".into());
        }
        Ok::<_, Box<dyn std::error::Error>>(())
    })
    .await;
    core.stop().await?;
    test??;
    Ok(
        json!({"zeltun_tcp":true,"zeltun_udp_roundtrip":true,"socks_auth":true,"windows_routes_changed":false}),
    )
}
