//! Real authenticated SOCKS HTTPS and source-bound TUN DNS/UDP/HTTPS probes.
use super::{
    plan::{Plan, TUN_V4},
    ConnectionError, Result,
};
use serde::Serialize;
use std::{
    net::{IpAddr, Ipv4Addr, SocketAddr},
    time::Duration,
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{TcpStream, UdpSocket},
};

const TIMEOUT: Duration = Duration::from_secs(4);
const DNS_TIMEOUT: Duration = Duration::from_secs(2);
const TARGETS: [&str; 2] = ["www.gstatic.com", "cp.cloudflare.com"];
#[derive(Clone, Debug, Default, Serialize)]
pub struct Evidence {
    pub proxy_https: bool,
    pub adapter: bool,
    pub route: bool,
    pub dns_udp_v4: bool,
    pub https_v4: bool,
}
impl Evidence {
    pub fn complete(&self) -> bool {
        self.proxy_https && self.adapter && self.route && self.dns_udp_v4 && self.https_v4
    }
}

pub(crate) async fn proxy(plan: &Plan) -> Result<()> {
    let proxy = reqwest::Proxy::all(format!("socks5h://127.0.0.1:{}", plan.probe_port))
        .map_err(|_| ConnectionError::Probe)?
        .basic_auth(&plan.auth.username, &plan.auth.password);
    let client = reqwest::Client::builder()
        .no_proxy()
        .proxy(proxy)
        .redirect(reqwest::redirect::Policy::none())
        .timeout(TIMEOUT)
        .build()
        .map_err(|_| ConnectionError::Probe)?;
    for host in TARGETS {
        if let Ok(r) = client
            .get(format!("https://{host}/generate_204"))
            .send()
            .await
        {
            if r.status() == 204 && r.content_length().unwrap_or(0) == 0 {
                return Ok(());
            }
        }
    }
    Err(ConnectionError::ProxyUnavailable)
}

pub(crate) async fn socks_udp(plan: &Plan) -> Result<()> {
    tokio::time::timeout(DNS_TIMEOUT, async {
        let mut tcp = TcpStream::connect((Ipv4Addr::LOCALHOST, plan.probe_port))
            .await
            .map_err(|_| ConnectionError::Probe)?;
        tcp.write_all(&[5, 1, 2])
            .await
            .map_err(|_| ConnectionError::Probe)?;
        let mut h = [0; 2];
        tcp.read_exact(&mut h)
            .await
            .map_err(|_| ConnectionError::Probe)?;
        if h != [5, 2] {
            return Err(ConnectionError::Probe);
        }
        let mut auth = vec![1, plan.auth.username.len() as u8];
        auth.extend(plan.auth.username.as_bytes());
        auth.push(plan.auth.password.len() as u8);
        auth.extend(plan.auth.password.as_bytes());
        tcp.write_all(&auth)
            .await
            .map_err(|_| ConnectionError::Probe)?;
        tcp.read_exact(&mut h)
            .await
            .map_err(|_| ConnectionError::Probe)?;
        if h != [1, 0] {
            return Err(ConnectionError::Probe);
        }
        tcp.write_all(&[5, 3, 0, 1, 0, 0, 0, 0, 0, 0])
            .await
            .map_err(|_| ConnectionError::Probe)?;
        let mut r = [0; 4];
        tcp.read_exact(&mut r)
            .await
            .map_err(|_| ConnectionError::Probe)?;
        if r[..3] != [5, 0, 0] {
            return Err(ConnectionError::Probe);
        }
        let ip = match r[3] {
            1 => {
                let mut b = [0; 4];
                tcp.read_exact(&mut b)
                    .await
                    .map_err(|_| ConnectionError::Probe)?;
                IpAddr::V4(b.into())
            }
            4 => {
                let mut b = [0; 16];
                tcp.read_exact(&mut b)
                    .await
                    .map_err(|_| ConnectionError::Probe)?;
                IpAddr::V6(b.into())
            }
            _ => return Err(ConnectionError::Probe),
        };
        let port = tcp.read_u16().await.map_err(|_| ConnectionError::Probe)?;
        if !ip.is_loopback() && !ip.is_unspecified() {
            return Err(ConnectionError::Probe);
        }
        let ip = if ip.is_unspecified() {
            IpAddr::V4(Ipv4Addr::LOCALHOST)
        } else {
            ip
        };
        let socket = UdpSocket::bind((Ipv4Addr::LOCALHOST, 0))
            .await
            .map_err(|_| ConnectionError::Probe)?;
        socket
            .connect(SocketAddr::new(ip, port))
            .await
            .map_err(|_| ConnectionError::Probe)?;
        let (id, query) = dns_query("www.gstatic.com", 1)?;
        let mut packet = vec![0, 0, 0, 1, 1, 1, 1, 1, 0, 53];
        packet.extend(query);
        socket
            .send(&packet)
            .await
            .map_err(|_| ConnectionError::Probe)?;
        let mut buf = [0; 4096];
        let n = socket
            .recv(&mut buf)
            .await
            .map_err(|_| ConnectionError::Probe)?;
        if n < 10 || buf[..10] != [0, 0, 0, 1, 1, 1, 1, 1, 0, 53] {
            return Err(ConnectionError::Probe);
        }
        dns_answers(&buf[10..n], id, 1).map(|_| ())
    })
    .await
    .map_err(|_| ConnectionError::Timeout)?
}

pub(crate) async fn tun() -> Result<Evidence> {
    let (adapter, route) = measured("adapter_route", platform_route()).await?;
    let mut evidence = Evidence {
        proxy_https: true,
        adapter,
        route,
        ..Evidence::default()
    };
    let v4 = TUN_V4.parse().map_err(|_| ConnectionError::Probe)?;
    let ips = measured("tun_dns_udp_v4", dns_bound(v4, "www.gstatic.com", 1)).await?;
    evidence.dns_udp_v4 = true;
    measured("tun_https_v4", bound_https(v4, "www.gstatic.com", &ips)).await?;
    evidence.https_v4 = true;
    if !evidence.complete() {
        return Err(ConnectionError::TunUnavailable);
    }
    Ok(evidence)
}
async fn bound_https(source: IpAddr, host: &str, ips: &[IpAddr]) -> Result<()> {
    let addresses = ips
        .iter()
        .map(|ip| SocketAddr::new(*ip, 443))
        .collect::<Vec<_>>();
    let client = reqwest::Client::builder()
        .no_proxy()
        .local_address(source)
        .resolve_to_addrs(host, &addresses)
        .timeout(TIMEOUT)
        .redirect(reqwest::redirect::Policy::none())
        .build()
        .map_err(|_| ConnectionError::Probe)?;
    let response = client
        .get(format!("https://{host}/generate_204"))
        .send()
        .await
        .map_err(|_| ConnectionError::TunUnavailable)?;
    if response.status() != 204 || response.content_length().unwrap_or(0) != 0 {
        return Err(ConnectionError::TunUnavailable);
    }
    Ok(())
}
async fn dns_bound(source: IpAddr, host: &str, kind: u16) -> Result<Vec<IpAddr>> {
    tokio::time::timeout(DNS_TIMEOUT, async {
        let socket = UdpSocket::bind(SocketAddr::new(source, 0))
            .await
            .map_err(|_| ConnectionError::TunUnavailable)?;
        let server: IpAddr = Ipv4Addr::new(1, 1, 1, 1).into();
        socket
            .connect(SocketAddr::new(server, 53))
            .await
            .map_err(|_| ConnectionError::Probe)?;
        let (id, packet) = dns_query(host, kind)?;
        socket
            .send(&packet)
            .await
            .map_err(|_| ConnectionError::Probe)?;
        let mut b = [0; 4096];
        let n = socket
            .recv(&mut b)
            .await
            .map_err(|_| ConnectionError::Probe)?;
        dns_answers(&b[..n], id, kind)
    })
    .await
    .map_err(|_| ConnectionError::Timeout)?
}
fn dns_query(host: &str, kind: u16) -> Result<(u16, Vec<u8>)> {
    let mut random = [0; 2];
    getrandom::fill(&mut random).map_err(|_| ConnectionError::Random)?;
    let id = u16::from_be_bytes(random);
    let mut b = vec![random[0], random[1], 1, 0, 0, 1, 0, 0, 0, 0, 0, 0];
    for label in host.split('.') {
        if label.is_empty() || label.len() > 63 {
            return Err(ConnectionError::Probe);
        }
        b.push(label.len() as u8);
        b.extend(label.as_bytes());
    }
    b.push(0);
    b.extend(kind.to_be_bytes());
    b.extend([0, 1]);
    Ok((id, b))
}
fn skip_name(b: &[u8], offset: &mut usize) -> Result<()> {
    for _ in 0..128 {
        let n = *b.get(*offset).ok_or(ConnectionError::Probe)?;
        *offset += 1;
        if n == 0 {
            return Ok(());
        }
        if n & 0xc0 == 0xc0 {
            if *offset >= b.len() {
                return Err(ConnectionError::Probe);
            }
            *offset += 1;
            return Ok(());
        }
        if n > 63 {
            return Err(ConnectionError::Probe);
        }
        *offset = offset
            .checked_add(n as usize)
            .filter(|v| *v <= b.len())
            .ok_or(ConnectionError::Probe)?;
    }
    Err(ConnectionError::Probe)
}
fn dns_answers(b: &[u8], id: u16, kind: u16) -> Result<Vec<IpAddr>> {
    if b.len() < 12
        || b[..2] != id.to_be_bytes()
        || b[2] & 0x80 == 0
        || b[2] & 2 != 0
        || b[3] & 15 != 0
        || b[4..6] != [0, 1]
    {
        return Err(ConnectionError::Probe);
    }
    let mut pos = 12;
    skip_name(b, &mut pos)?;
    if b.get(pos..pos + 4) != Some([kind.to_be_bytes().as_slice(), &[0, 1]].concat().as_slice()) {
        return Err(ConnectionError::Probe);
    }
    pos += 4;
    let count = u16::from_be_bytes([b[6], b[7]]) as usize;
    let mut ips = vec![];
    for _ in 0..count.min(128) {
        skip_name(b, &mut pos)?;
        let h = b.get(pos..pos + 10).ok_or(ConnectionError::Probe)?;
        let k = u16::from_be_bytes([h[0], h[1]]);
        let len = u16::from_be_bytes([h[8], h[9]]) as usize;
        pos += 10;
        let data = b.get(pos..pos + len).ok_or(ConnectionError::Probe)?;
        if h[2..4] == [0, 1] && k == kind {
            match (kind, len) {
                (1, 4) => ips.push(IpAddr::V4(Ipv4Addr::new(
                    data[0], data[1], data[2], data[3],
                ))),
                (28, 16) => {
                    let mut ip = [0; 16];
                    ip.copy_from_slice(data);
                    ips.push(IpAddr::V6(ip.into()));
                }
                _ => {}
            }
        }
        pos += len;
    }
    if ips.is_empty() {
        return Err(ConnectionError::Probe);
    }
    Ok(ips)
}
#[cfg(windows)]
async fn platform_route() -> Result<(bool, bool)> {
    let started = std::time::Instant::now();
    let result = super::windows_network::verify();
    crate::diagnostics::event(
        if result.is_ok() { "info" } else { "warn" },
        "probe",
        "adapter_route",
        serde_json::json!({"elapsed_ms":started.elapsed().as_millis(),"ok":result.is_ok()}),
    );
    result
}
#[cfg(not(windows))]
async fn platform_route() -> Result<(bool, bool)> {
    Err(ConnectionError::WindowsRequired)
}

pub(super) async fn measured<T>(
    stage: &'static str,
    future: impl std::future::Future<Output = Result<T>>,
) -> Result<T> {
    let started = std::time::Instant::now();
    crate::diagnostics::event(
        "info",
        "probe",
        "check_started",
        serde_json::json!({"stage":stage}),
    );
    let result = future.await;
    crate::diagnostics::event(
        if result.is_ok() { "info" } else { "warn" },
        "probe",
        "check_finished",
        serde_json::json!({"stage":stage,"elapsed_ms":started.elapsed().as_millis(),"ok":result.is_ok(),"error":result.as_ref().err().map(|e|e.to_string())}),
    );
    result
}
