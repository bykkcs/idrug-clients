//! Offline wire test for the packaged Xray. No adapter, routes or external DNS.
use super::*;
use serde_json::json;
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{TcpListener, UdpSocket},
};

#[tokio::test]
#[ignore = "requires the packaged Windows runtime"]
async fn adapter_dns_crosses_authenticated_socks_as_tcp() {
    let fixture = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let entry = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let entry_addr = entry.local_addr().unwrap();
    let health_port = fixture.local_addr().unwrap().port();
    let profile = idrug_core::subscription::parse_proxy_uri("socks5://127.0.0.1:9").unwrap();
    let main_port = if health_port == 9 { 10 } else { 9 };
    let plan = Plan::prepare(&profile, NetworkPolicy::default(), main_port, health_port).unwrap();
    let mut document = plan.tun_spec(vec![]).document().unwrap();
    let route = document["routing"]["rules"]
        .as_array_mut()
        .unwrap()
        .iter_mut()
        .find(|r| r["outboundTag"] == "tunnel-dns-tcp")
        .unwrap();
    assert_eq!(route["ip"], json!(["1.1.1.1"]));
    route["ip"] = json!(["127.0.0.2"]);
    document["inbounds"] = json!([{"listen":"127.0.0.1","port":entry_addr.port(),"protocol":"dokodemo-door","settings":{"address":"127.0.0.2","port":53,"network":"udp"}}]);
    let bundle = CoreBundle::new(std::env::var_os("IDRUG_TEST_CORE_DIR").unwrap().into()).unwrap();
    bundle.verify().unwrap();
    let work = WorkDir::create(&std::env::temp_dir()).unwrap();
    let path = work.write("core.json", &document).unwrap();
    drop(entry);
    let mut worker = Process::spawn(
        &bundle.path("VpnBroker.exe"),
        &["--profile-worker", path.to_str().unwrap()],
        &bundle.root,
    )
    .unwrap();
    // Real DNS query, TXT type exercises the non-A/AAAA forwarding path as well.
    let query =
        b"\x01\x02\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x04test\x07example\x00\x00\x10\x00\x01";
    let mut answer = query.to_vec();
    answer[2] = 0x81;
    answer[3] = 0x83; // NXDOMAIN should survive unchanged.
    let upstream = async {
        let (mut s, _) = fixture.accept().await.unwrap();
        assert_eq!(s.read_u8().await.unwrap(), 5);
        let mut methods = vec![0; s.read_u8().await.unwrap() as usize];
        s.read_exact(&mut methods).await.unwrap();
        assert!(methods.contains(&2));
        s.write_all(&[5, 2]).await.unwrap();
        assert_eq!(s.read_u8().await.unwrap(), 1);
        for expected in [plan.auth.username.as_bytes(), plan.auth.password.as_bytes()] {
            let mut field = vec![0; s.read_u8().await.unwrap() as usize];
            s.read_exact(&mut field).await.unwrap();
            assert_eq!(field, expected);
        }
        s.write_all(&[1, 0]).await.unwrap();
        let mut connect = [0; 10];
        s.read_exact(&mut connect).await.unwrap();
        assert_eq!(connect, [5, 1, 0, 1, 127, 0, 0, 2, 0, 53]);
        s.write_all(&[5, 0, 0, 1, 127, 0, 0, 1, 0, 0])
            .await
            .unwrap();
        let mut wire = vec![0; s.read_u16().await.unwrap() as usize];
        s.read_exact(&mut wire).await.unwrap();
        assert_eq!(wire, query);
        s.write_u16(answer.len() as u16).await.unwrap();
        s.write_all(&answer).await.unwrap();
        // Keep the upstream alive while the Xray pumps forward its response.
        let mut end = [0; 1];
        let _ = s.read(&mut end).await;
    };
    let application = async {
        let socket = UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let mut buf = [0; 512];
        // AAAA must receive an empty NOERROR answer locally, without touching SOCKS.
        let mut aaaa = query.to_vec();
        let type_byte = aaaa.len() - 3;
        aaaa[type_byte] = 28;
        loop {
            socket.send_to(&aaaa, entry_addr).await.unwrap();
            if let Ok(Ok((n, _))) =
                tokio::time::timeout(Duration::from_millis(100), socket.recv_from(&mut buf)).await
            {
                assert!(n >= 12);
                assert_eq!(buf[3] & 15, 0);
                assert_eq!(&buf[6..8], &[0, 0]);
                break;
            }
        }
        loop {
            socket.send_to(query, entry_addr).await.unwrap();
            if let Ok(Ok((n, peer))) =
                tokio::time::timeout(Duration::from_millis(150), socket.recv_from(&mut buf)).await
            {
                assert_eq!(peer, entry_addr);
                assert_eq!(&buf[..n], answer);
                break;
            }
        }
    };
    tokio::time::timeout(Duration::from_secs(10), async {
        tokio::select! {_ = upstream => panic!("SOCKS closed early"), _ = application => {}}
    })
    .await
    .unwrap();
    worker.stop().await.unwrap();
}
