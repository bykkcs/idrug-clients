use super::*;
use crate::packet::{calc_ipv4_checksum, calc_tcp_checksum};
use crate::relay::test_proxy;
use std::net::SocketAddrV4;

const SOURCE: [u8; 4] = [198, 18, 0, 1];
fn segment(
    source: [u8; 4],
    dst: SocketAddrV4,
    seq: u32,
    ack: u32,
    flags: u8,
    payload: &[u8],
) -> Vec<u8> {
    let mut p = vec![0; 40 + payload.len()];
    let len = p.len() as u16;
    p[0] = 0x45;
    p[2..4].copy_from_slice(&len.to_be_bytes());
    p[8] = 64;
    p[9] = 6;
    p[12..16].copy_from_slice(&source);
    p[16..20].copy_from_slice(&dst.ip().octets());
    p[20..22].copy_from_slice(&51001u16.to_be_bytes());
    p[22..24].copy_from_slice(&dst.port().to_be_bytes());
    p[24..28].copy_from_slice(&seq.to_be_bytes());
    p[28..32].copy_from_slice(&ack.to_be_bytes());
    p[32] = 0x50;
    p[33] = flags;
    p[34..36].copy_from_slice(&32768u16.to_be_bytes());
    p[40..].copy_from_slice(payload);
    let ip = calc_ipv4_checksum(&p[..20]);
    p[10..12].copy_from_slice(&ip.to_be_bytes());
    let tcp = calc_tcp_checksum(source, dst.ip().octets(), &p[20..]);
    p[36..38].copy_from_slice(&tcp.to_be_bytes());
    p
}

async fn roundtrip(source: [u8; 4], proxy: bool, real_socks: Option<SocketAddr>) {
    let server = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let local = server.local_addr().unwrap();
    let SocketAddr::V4(dst) = (if proxy && real_socks.is_none() {
        "203.0.113.42:443".parse().unwrap()
    } else {
        local
    }) else {
        panic!()
    };
    let previous = live_config().socks_addr();
    if proxy {
        test_proxy::configure();
        live_config().set_socks_addr(real_socks.unwrap_or(local));
    }
    let echo = tokio::spawn(async move {
        let (mut s, _) = server.accept().await.unwrap();
        if proxy && real_socks.is_none() {
            test_proxy::authenticate(&mut s).await.unwrap();
            let mut req = [0; 10];
            s.read_exact(&mut req).await.unwrap();
            assert_eq!(req, [5, 1, 0, 1, 203, 0, 113, 42, 1, 187]);
            s.write_all(&[5, 0, 0, 1, 127, 0, 0, 1, 0, 80])
                .await
                .unwrap();
        }
        let mut buf = [0; 5];
        s.read_exact(&mut buf).await.unwrap();
        assert_eq!(&buf, b"hello");
        s.write_all(b"reply").await.unwrap();
    });
    let (mut stack, runner, _, listener) = stack(1400).build().unwrap();
    let task = tokio::spawn(runner.unwrap());
    let mut listener = listener.unwrap();
    stack
        .send(segment(source, dst, 100, 0, 2, &[]))
        .await
        .unwrap();
    let p = stack.next().await.unwrap().unwrap();
    let h = usize::from(p[0] & 15) * 4;
    assert_eq!(&p[12..16], &dst.ip().octets());
    assert_eq!(&p[16..20], &source);
    assert_eq!(p[h + 13] & 0x12, 0x12);
    assert_eq!(
        u32::from_be_bytes(p[h + 8..h + 12].try_into().unwrap()),
        101
    );
    let ack = u32::from_be_bytes(p[h + 4..h + 8].try_into().unwrap()).wrapping_add(1);
    stack
        .send(segment(source, dst, 101, ack, 16, &[]))
        .await
        .unwrap();
    let (client, src, remote) = listener.next().await.unwrap();
    assert_eq!(src.port(), 51001);
    assert_eq!(remote, SocketAddr::V4(dst));
    let relay = tokio::spawn(forward(
        client,
        remote,
        if proxy {
            RouteAction::Proxy
        } else {
            RouteAction::Direct
        },
    ));
    stack
        .send(segment(source, dst, 101, ack, 24, b"hello"))
        .await
        .unwrap();
    loop {
        let p = stack.next().await.unwrap().unwrap();
        let h = usize::from(p[0] & 15) * 4;
        let off = h + usize::from(p[h + 12] >> 4) * 4;
        if p.len() > off {
            assert_eq!(&p[off..], b"reply");
            assert_eq!(&p[16..20], &source);
            break;
        }
    }
    echo.await.unwrap();
    relay.abort();
    task.abort();
    live_config().set_socks_addr(previous);
}

#[tokio::test]
async fn tcp_handshake_and_payload_without_windows_inbound_socket() {
    tokio::time::timeout(Duration::from_secs(6), roundtrip(SOURCE, false, None))
        .await
        .expect("direct roundtrip");
    tokio::time::timeout(Duration::from_secs(6), roundtrip(SOURCE, true, None))
        .await
        .expect("proxy roundtrip");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn successive_sessions_return_syn_ack_and_release_output() {
    let dst = "203.0.113.7:80".parse().unwrap();
    let endpoint = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    // A stalled local proxy must not hold the packet path or a stopped session.
    let previous = live_config().socks_addr();
    live_config().set_socks_addr(endpoint.local_addr().unwrap());
    for _ in 0..50 {
        let (output, mut packets) = mpsc::channel(16);
        let (send, done) =
            start_tcp_stack(move |p| output.try_send(p.to_vec()).is_ok(), 1400).unwrap();
        send.send(segment(SOURCE, dst, 100, 0, 2, &[]))
            .await
            .unwrap();
        let p = tokio::time::timeout(Duration::from_secs(1), packets.recv())
            .await
            .unwrap()
            .unwrap();
        let h = usize::from(p[0] & 15) * 4;
        assert_eq!(p[h + 13] & 0x12, 0x12);
        drop(send);
        tokio::task::spawn_blocking(move || done.recv_timeout(Duration::from_secs(1)))
            .await
            .unwrap()
            .unwrap();
        assert!(packets.recv().await.is_none());
    }
    live_config().set_socks_addr(previous);
}

#[tokio::test]
#[ignore = "requires the packaged Xray with an isolated loopback SOCKS test account"]
async fn roundtrip_packaged_xray() {
    let port = std::env::var("IDRUG_TEST_SOCKS_PORT")
        .unwrap()
        .parse::<u16>()
        .unwrap();
    let addr = SocketAddr::from(([127, 0, 0, 1], port));
    for source in [SOURCE, [172, 24, 1, 7]] {
        tokio::time::timeout(Duration::from_secs(6), roundtrip(source, true, Some(addr)))
            .await
            .unwrap();
    }
}
