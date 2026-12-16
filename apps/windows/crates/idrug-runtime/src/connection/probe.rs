//! Bounded authenticated SOCKS and source-bound TUN health checks.
//!
//! Current stage results are independent. A failed synthetic UDP DNS request
//! never fabricates healthy evidence, nor prevents a fresh TUN HTTPS check when
//! a TTL-valid DNS answer (or the same diagnostic resolver over TCP) is usable.
use super::{
    plan::{Plan, TUN_DNS_PRIMARY, TUN_DNS_SECONDARY, TUN_V4},
    ConnectionError, Result,
};
use serde::Serialize;
use std::{
    net::{IpAddr, Ipv4Addr, SocketAddr},
    time::Duration,
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{TcpSocket, TcpStream, UdpSocket},
    time::Instant,
};

const TIMEOUT: Duration = Duration::from_secs(3);
const DNS_TIMEOUT: Duration = Duration::from_secs(3);
const DNS_TCP_TIMEOUT: Duration = Duration::from_secs(2);
const DNS_RETRY_AFTER: Duration = Duration::from_millis(300);
const MONITOR_TIMEOUT: Duration = Duration::from_secs(8);
const MAX_CACHE_TTL: Duration = Duration::from_secs(300);
const TARGETS: [&str; 2] = ["www.gstatic.com", "cp.cloudflare.com"];
const DNS_HOST: &str = "www.gstatic.com";
const SOCKS_DNS_HEADER: [u8; 10] = [0, 0, 0, 1, 1, 1, 1, 1, 0, 53];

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

#[derive(Clone, Debug)]
pub(crate) struct StageFailure {
    pub stage: &'static str,
    pub error: ConnectionError,
}

#[derive(Clone, Debug, Default)]
pub(crate) struct MonitoringReport {
    pub evidence: Evidence,
    pub failures: Vec<StageFailure>,
}
impl MonitoringReport {
    pub fn complete(&self) -> bool {
        self.evidence.complete() && self.failures.is_empty()
    }
    /// Requires a fresh source-bound HTTPS response and current route evidence.
    /// A successful loopback SOCKS check alone is deliberately insufficient.
    pub fn fresh_tun_working(&self) -> bool {
        self.evidence.adapter && self.evidence.route && self.evidence.https_v4
    }
    pub fn local_check_failed(&self) -> bool {
        self.failures
            .iter()
            .any(|f| matches!(f.stage, "adapter_route" | "broker_ping"))
    }
    pub fn error(&self) -> Option<ConnectionError> {
        self.failures.first().map(|failure| failure.error)
    }
    fn fail(&mut self, stage: &'static str, error: ConnectionError) {
        self.failures.push(StageFailure { stage, error });
    }
}

#[derive(Clone, Debug)]
struct DnsAnswer {
    ips: Vec<IpAddr>,
    ttl: Duration,
}
#[derive(Debug)]
struct CachedAnswer {
    ips: Vec<IpAddr>,
    expires: Instant,
}

/// Cache belongs to one connection generation and must be cleared on wake.
#[derive(Default)]
pub(crate) struct Monitor {
    addresses: Option<CachedAnswer>,
}
impl Monitor {
    pub fn invalidate(&mut self) {
        self.addresses = None;
    }
    fn cached_addresses(&self) -> Option<Vec<IpAddr>> {
        self.addresses
            .as_ref()
            .filter(|entry| Instant::now() < entry.expires)
            .map(|entry| entry.ips.clone())
    }
    fn remember(&mut self, answer: &DnsAnswer) {
        let ttl = answer.ttl.min(MAX_CACHE_TTL);
        self.addresses = (!ttl.is_zero()).then(|| CachedAnswer {
            ips: answer.ips.clone(),
            expires: Instant::now() + ttl,
        });
    }
    pub async fn check(&mut self, plan: &Plan) -> MonitoringReport {
        let (https, udp, mut report) = tokio::join!(
            measured("proxy_https", proxy(plan)),
            measured("proxy_dns_udp", socks_udp(plan)),
            self.tun_report(plan.policy.split_mode == super::plan::SplitMode::Only),
        );
        report.evidence.proxy_https = https.is_ok();
        if let Err(error) = https {
            report.fail("proxy_https", error);
        }
        if let Err(error) = udp {
            report.fail("proxy_dns_udp", error);
        }
        report
    }
    async fn tun_report(&mut self, only: bool) -> MonitoringReport {
        let mut report = MonitoringReport::default();
        // The future borrows the report. Cancellation drops only unfinished work;
        // stage evidence already collected remains available to the actor.
        if tokio::time::timeout(MONITOR_TIMEOUT, self.check_tun(&mut report, only))
            .await
            .is_err()
        {
            report.fail("tun_deadline", ConnectionError::Timeout);
        }
        report
    }
    async fn check_tun(&mut self, report: &mut MonitoringReport, only: bool) {
        match measured("adapter_route", platform_route(only)).await {
            Ok((adapter, route)) => {
                report.evidence.adapter = adapter;
                report.evidence.route = route;
                if !adapter || !route {
                    report.fail("adapter_route", ConnectionError::TunUnavailable);
                    return;
                }
            }
            Err(error) => {
                report.fail("adapter_route", error);
                return;
            }
        }
        // No source-bound traffic is sent before actual interface/route checks.
        let Ok(source) = TUN_V4.parse::<IpAddr>() else {
            report.fail("adapter_route", ConnectionError::Probe);
            return;
        };
        let mut primary_report = MonitoringReport::default();
        let primary = async {
            self.check_primary_target(source, &mut primary_report).await;
            primary_report.evidence.dns_udp_v4 && primary_report.evidence.https_v4
        };
        // Some networks impair one connectivity-check site. Require a complete
        // DNS + HTTPS exchange on the same TUN source for the alternative too.
        let alternate = async {
            tokio::time::sleep(Duration::from_millis(250)).await;
            let host = TARGETS[1];
            let Ok(answer) = measured(
                "tun_alternate_dns",
                dns_bound(source, TUN_DNS_SECONDARY, host, 1),
            )
            .await
            else {
                return false;
            };
            measured(
                "tun_alternate_https",
                bound_https(source, host, &answer.ips),
            )
            .await
            .is_ok()
        };
        if either_target(primary, alternate).await {
            report.evidence.dns_udp_v4 = true;
            report.evidence.https_v4 = true;
        } else {
            report.evidence.dns_udp_v4 = primary_report.evidence.dns_udp_v4;
            report.evidence.https_v4 = primary_report.evidence.https_v4;
            report.failures.extend(primary_report.failures);
        }
    }

    async fn check_primary_target(&mut self, source: IpAddr, report: &mut MonitoringReport) {
        if let Some(ips) = self.cached_addresses() {
            let (dns, https) = tokio::join!(
                measured(
                    "tun_dns_udp_v4",
                    dns_bound(source, TUN_DNS_PRIMARY, DNS_HOST, 1)
                ),
                measured("tun_https_v4", bound_https(source, DNS_HOST, &ips)),
            );
            match dns {
                Ok(answer) => {
                    report.evidence.dns_udp_v4 = true;
                    self.remember(&answer);
                }
                Err(error) => report.fail("tun_dns_udp_v4", error),
            }
            match https {
                Ok(()) => report.evidence.https_v4 = true,
                Err(error) => report.fail("tun_https_v4", error),
            }
            return;
        }
        let answer = match measured(
            "tun_dns_udp_v4",
            dns_bound(source, TUN_DNS_PRIMARY, DNS_HOST, 1),
        )
        .await
        {
            Ok(answer) => {
                report.evidence.dns_udp_v4 = true;
                answer
            }
            Err(error) => {
                report.fail("tun_dns_udp_v4", error);
                // This is diagnostic-only TCP to the SAME existing resolver,
                // bound to TUN. It never changes the user's DNS configuration or
                // falls back to the physical interface/system resolver.
                match measured("tun_dns_tcp_v4", dns_tcp_bound(source, DNS_HOST, 1)).await {
                    Ok(answer) => answer,
                    Err(error) => {
                        report.fail("tun_dns_tcp_v4", error);
                        return;
                    }
                }
            }
        };
        self.remember(&answer);
        match measured("tun_https_v4", bound_https(source, DNS_HOST, &answer.ips)).await {
            Ok(()) => report.evidence.https_v4 = true,
            Err(error) => report.fail("tun_https_v4", error),
        }
    }
}

async fn either_target(
    primary: impl std::future::Future<Output = bool>,
    alternate: impl std::future::Future<Output = bool>,
) -> bool {
    tokio::pin!(primary, alternate);
    tokio::select! {
        ok = &mut primary => ok || alternate.await,
        ok = &mut alternate => ok || primary.await,
    }
}

pub(crate) async fn proxy(plan: &Plan) -> Result<()> {
    let proxy = reqwest::Proxy::all(format!("socks5h://127.0.0.1:{}", plan.probe_port))
        .map_err(|_| ConnectionError::Probe)?
        .basic_auth(&plan.auth.username, &plan.auth.password);
    let client = crate::http::client_builder()
        .no_proxy()
        .proxy(proxy)
        .redirect(reqwest::redirect::Policy::none())
        .timeout(TIMEOUT)
        .build()
        .map_err(|_| ConnectionError::Probe)?;
    let first = proxy_https_target(&client, TARGETS[0]);
    let second = proxy_https_target(&client, TARGETS[1]);
    let ok = either_target(first, second).await;
    ok.then_some(()).ok_or(ConnectionError::ProxyUnavailable)
}

async fn proxy_https_target(client: &reqwest::Client, host: &str) -> bool {
    client
        .get(format!("https://{host}/generate_204"))
        .send()
        .await
        .is_ok_and(|response| {
            response.status() == 204 && response.content_length().unwrap_or(0) == 0
        })
}

pub(super) async fn authenticate(
    tcp: &mut TcpStream,
    username: &str,
    password: &str,
) -> Result<()> {
    if username.len() > 255 || password.len() > 255 {
        return Err(ConnectionError::Probe);
    }
    tcp.set_nodelay(true).map_err(|_| ConnectionError::Probe)?;
    tcp.write_all(&[5, 1, 2])
        .await
        .map_err(|_| ConnectionError::Probe)?;
    let mut header = [0; 2];
    tcp.read_exact(&mut header)
        .await
        .map_err(|_| ConnectionError::Probe)?;
    if header != [5, 2] {
        return Err(ConnectionError::Probe);
    }
    let mut auth = zeroize::Zeroizing::new(vec![1, username.len() as u8]);
    auth.extend(username.as_bytes());
    auth.push(password.len() as u8);
    auth.extend(password.as_bytes());
    tcp.write_all(&auth)
        .await
        .map_err(|_| ConnectionError::Probe)?;
    tcp.read_exact(&mut header)
        .await
        .map_err(|_| ConnectionError::Probe)?;
    if header != [1, 0] {
        return Err(ConnectionError::Probe);
    }
    Ok(())
}

pub(crate) async fn socks_udp(plan: &Plan) -> Result<()> {
    socks_udp_at(plan.probe_port, &plan.auth.username, &plan.auth.password).await
}
async fn socks_udp_at(port: u16, username: &str, password: &str) -> Result<()> {
    let deadline = Instant::now() + DNS_TIMEOUT;
    tokio::time::timeout_at(deadline, async {
        if username.len() > 255 || password.len() > 255 {
            return Err(ConnectionError::Probe);
        }
        let mut tcp = TcpStream::connect((Ipv4Addr::LOCALHOST, port))
            .await
            .map_err(|_| ConnectionError::Probe)?;
        authenticate(&mut tcp, username, password).await?;
        tcp.write_all(&[5, 3, 0, 1, 0, 0, 0, 0, 0, 0])
            .await
            .map_err(|_| ConnectionError::Probe)?;
        let mut reply = [0; 4];
        tcp.read_exact(&mut reply)
            .await
            .map_err(|_| ConnectionError::Probe)?;
        if reply[..3] != [5, 0, 0] {
            return Err(ConnectionError::Probe);
        }
        let ip = match reply[3] {
            1 => {
                let mut bytes = [0; 4];
                tcp.read_exact(&mut bytes)
                    .await
                    .map_err(|_| ConnectionError::Probe)?;
                IpAddr::V4(bytes.into())
            }
            4 => {
                let mut bytes = [0; 16];
                tcp.read_exact(&mut bytes)
                    .await
                    .map_err(|_| ConnectionError::Probe)?;
                IpAddr::V6(bytes.into())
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
        let (id, query) = dns_query(DNS_HOST, 1)?;
        let mut packet = SOCKS_DNS_HEADER.to_vec();
        packet.extend(query);
        // Keep `tcp` alive until UDP exchange completes: it owns the association.
        let result = udp_exchange(&socket, &packet, true, id, DNS_HOST, 1, deadline).await;
        drop(tcp);
        result.map(|_| ())
    })
    .await
    .map_err(|_| ConnectionError::Timeout)?
}

pub(crate) async fn tun() -> Result<Evidence> {
    let mut monitor = Monitor::default();
    let mut report = monitor.tun_report(false).await;
    // Compatibility for this standalone strict TUN helper: its own HTTPS probe
    // traverses the configured TUN path. Main monitoring records SOCKS separately.
    report.evidence.proxy_https = report.evidence.https_v4;
    if report.complete() {
        Ok(report.evidence)
    } else {
        Err(report.error().unwrap_or(ConnectionError::TunUnavailable))
    }
}
async fn bound_https(source: IpAddr, host: &str, ips: &[IpAddr]) -> Result<()> {
    if ips.is_empty() {
        return Err(ConnectionError::Probe);
    }
    let addresses = ips
        .iter()
        .map(|ip| SocketAddr::new(*ip, 443))
        .collect::<Vec<_>>();
    let client = crate::http::client_builder()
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
async fn dns_bound(source: IpAddr, resolver: Ipv4Addr, host: &str, kind: u16) -> Result<DnsAnswer> {
    let deadline = Instant::now() + DNS_TIMEOUT;
    tokio::time::timeout_at(deadline, async {
        let socket = UdpSocket::bind(SocketAddr::new(source, 0))
            .await
            .map_err(|_| ConnectionError::TunUnavailable)?;
        socket
            .connect((resolver, 53))
            .await
            .map_err(|_| ConnectionError::Probe)?;
        let (id, packet) = dns_query(host, kind)?;
        udp_exchange(&socket, &packet, false, id, host, kind, deadline).await
    })
    .await
    .map_err(|_| ConnectionError::Timeout)?
}
async fn dns_tcp_bound(source: IpAddr, host: &str, kind: u16) -> Result<DnsAnswer> {
    dns_tcp_from(
        source,
        SocketAddr::new(Ipv4Addr::new(1, 1, 1, 1).into(), 53),
        host,
        kind,
    )
    .await
}
async fn dns_tcp_from(
    source: IpAddr,
    server: SocketAddr,
    host: &str,
    kind: u16,
) -> Result<DnsAnswer> {
    tokio::time::timeout(DNS_TCP_TIMEOUT, async {
        let socket = match source {
            IpAddr::V4(_) => TcpSocket::new_v4(),
            IpAddr::V6(_) => TcpSocket::new_v6(),
        }
        .map_err(|_| ConnectionError::Probe)?;
        socket
            .bind(SocketAddr::new(source, 0))
            .map_err(|_| ConnectionError::TunUnavailable)?;
        let mut stream = socket
            .connect(server)
            .await
            .map_err(|_| ConnectionError::Probe)?;
        let (id, packet) = dns_query(host, kind)?;
        stream
            .write_u16(packet.len() as u16)
            .await
            .map_err(|_| ConnectionError::Probe)?;
        stream
            .write_all(&packet)
            .await
            .map_err(|_| ConnectionError::Probe)?;
        let len = stream
            .read_u16()
            .await
            .map_err(|_| ConnectionError::Probe)? as usize;
        if !(12..=4096).contains(&len) {
            return Err(ConnectionError::Probe);
        }
        let mut response = vec![0; len];
        stream
            .read_exact(&mut response)
            .await
            .map_err(|_| ConnectionError::Probe)?;
        dns_answers(&response, id, host, kind)
    })
    .await
    .map_err(|_| ConnectionError::Timeout)?
}

/// One retransmission in the original association/socket, under one deadline.
async fn udp_exchange(
    socket: &UdpSocket,
    packet: &[u8],
    socks: bool,
    id: u16,
    host: &str,
    kind: u16,
    deadline: Instant,
) -> Result<DnsAnswer> {
    socket
        .send(packet)
        .await
        .map_err(|_| ConnectionError::Probe)?;
    let retry_at = Instant::now() + DNS_RETRY_AFTER;
    let mut resent = false;
    let mut received = 0usize;
    let mut buf = [0; 4096];
    loop {
        let n = tokio::select! {
            biased;
            _ = tokio::time::sleep_until(deadline) => return Err(ConnectionError::Timeout),
            _ = tokio::time::sleep_until(retry_at), if !resent => {
                socket.send(packet).await.map_err(|_|ConnectionError::Probe)?;
                resent = true;
                continue;
            }
            n = socket.recv(&mut buf) => n.map_err(|_|ConnectionError::Probe)?,
        };
        received += 1;
        if received > 32 {
            return Err(ConnectionError::Probe);
        }
        let response = if socks {
            if n < SOCKS_DNS_HEADER.len() || buf[..SOCKS_DNS_HEADER.len()] != SOCKS_DNS_HEADER {
                return Err(ConnectionError::Probe);
            }
            &buf[SOCKS_DNS_HEADER.len()..n]
        } else {
            &buf[..n]
        };
        // Ignore delayed/unrelated IDs; malformed replies to our own query fail.
        if response.len() >= 2 && response[..2] != id.to_be_bytes() {
            continue;
        }
        return dns_answers(response, id, host, kind);
    }
}

fn dns_query(host: &str, kind: u16) -> Result<(u16, Vec<u8>)> {
    let mut random = [0; 2];
    getrandom::fill(&mut random).map_err(|_| ConnectionError::Random)?;
    let id = u16::from_be_bytes(random);
    let mut bytes = vec![random[0], random[1], 1, 0, 0, 1, 0, 0, 0, 0, 0, 0];
    bytes.extend(encode_name(host)?);
    bytes.extend(kind.to_be_bytes());
    bytes.extend([0, 1]);
    Ok((id, bytes))
}
fn encode_name(host: &str) -> Result<Vec<u8>> {
    if host.len() > 253 || host.is_empty() {
        return Err(ConnectionError::Probe);
    }
    let mut result = Vec::new();
    for label in host.split('.') {
        if label.is_empty() || label.len() > 63 || !label.is_ascii() {
            return Err(ConnectionError::Probe);
        }
        result.push(label.len() as u8);
        result.extend(label.as_bytes());
    }
    result.push(0);
    Ok(result)
}
fn read_name(bytes: &[u8], offset: &mut usize) -> Result<String> {
    let mut position = *offset;
    let mut jumped = false;
    let mut labels = Vec::new();
    for _ in 0..128 {
        let len = *bytes.get(position).ok_or(ConnectionError::Probe)?;
        if len & 0xc0 == 0xc0 {
            let next = *bytes.get(position + 1).ok_or(ConnectionError::Probe)?;
            if !jumped {
                *offset = position + 2;
                jumped = true;
            }
            position = (((len & 0x3f) as usize) << 8) | next as usize;
            continue;
        }
        if len & 0xc0 != 0 || len > 63 {
            return Err(ConnectionError::Probe);
        }
        position += 1;
        if len == 0 {
            if !jumped {
                *offset = position;
            }
            let name = labels.join(".");
            return if name.len() <= 253 {
                Ok(name)
            } else {
                Err(ConnectionError::Probe)
            };
        }
        let label = bytes
            .get(position..position + len as usize)
            .ok_or(ConnectionError::Probe)?;
        if !label.is_ascii()
            || label
                .iter()
                .any(|byte| *byte <= b' ' || *byte == b'.' || *byte >= 127)
        {
            return Err(ConnectionError::Probe);
        }
        labels.push(
            std::str::from_utf8(label)
                .map_err(|_| ConnectionError::Probe)?
                .to_ascii_lowercase(),
        );
        position += len as usize;
    }
    Err(ConnectionError::Probe)
}

fn dns_answers(bytes: &[u8], id: u16, host: &str, kind: u16) -> Result<DnsAnswer> {
    if bytes.len() < 12
        || bytes[..2] != id.to_be_bytes()
        || bytes[2] & 0xf8 != 0x80 // response, standard query, no truncated answer
        || bytes[2] & 2 != 0
        || bytes[3] & 15 != 0
        || bytes[4..6] != [0, 1]
    {
        return Err(ConnectionError::Probe);
    }
    let mut position = 12;
    if read_name(bytes, &mut position)? != host.to_ascii_lowercase()
        || bytes.get(position..position + 4)
            != Some([kind.to_be_bytes().as_slice(), &[0, 1]].concat().as_slice())
    {
        return Err(ConnectionError::Probe);
    }
    position += 4;
    let count = u16::from_be_bytes([bytes[6], bytes[7]]) as usize;
    if count > 128 {
        return Err(ConnectionError::Probe);
    }
    let mut aliases = Vec::new();
    let mut addresses = Vec::new();
    for _ in 0..count {
        let owner = read_name(bytes, &mut position)?;
        let header = bytes
            .get(position..position + 10)
            .ok_or(ConnectionError::Probe)?;
        let record_kind = u16::from_be_bytes([header[0], header[1]]);
        let class = u16::from_be_bytes([header[2], header[3]]);
        let ttl = u32::from_be_bytes([header[4], header[5], header[6], header[7]]);
        let len = u16::from_be_bytes([header[8], header[9]]) as usize;
        position += 10;
        let data = bytes
            .get(position..position + len)
            .ok_or(ConnectionError::Probe)?;
        if class == 1 {
            match (record_kind, len) {
                (5, _) => {
                    let mut cname_position = position;
                    let cname = read_name(bytes, &mut cname_position)?;
                    if cname_position != position + len {
                        return Err(ConnectionError::Probe);
                    }
                    aliases.push((owner, cname, ttl));
                }
                (1, 4) if kind == 1 => addresses.push((
                    owner,
                    IpAddr::V4(Ipv4Addr::new(data[0], data[1], data[2], data[3])),
                    ttl,
                )),
                (28, 16) if kind == 28 => {
                    let mut ip = [0; 16];
                    ip.copy_from_slice(data);
                    addresses.push((owner, IpAddr::V6(ip.into()), ttl));
                }
                _ => {}
            }
        }
        position += len;
    }
    // Follow only this question's CNAME chain; unrelated answer records do not
    // become HTTPS targets. Include every alias TTL in the reusable lifetime.
    let mut canonical = host.to_ascii_lowercase();
    let mut ttl = u32::MAX;
    let mut visited = Vec::new();
    for _ in 0..16 {
        if visited.contains(&canonical) {
            return Err(ConnectionError::Probe);
        }
        visited.push(canonical.clone());
        let matching = aliases
            .iter()
            .filter(|(owner, _, _)| *owner == canonical)
            .collect::<Vec<_>>();
        if matching.is_empty() {
            let mut ips = Vec::new();
            for (owner, address, record_ttl) in &addresses {
                if *owner == canonical {
                    ips.push(*address);
                    ttl = ttl.min(*record_ttl);
                }
            }
            if ips.is_empty() {
                return Err(ConnectionError::Probe);
            }
            return Ok(DnsAnswer {
                ips,
                ttl: Duration::from_secs(ttl as u64).min(MAX_CACHE_TTL),
            });
        }
        if matching
            .iter()
            .any(|(_, target, _)| target != &matching[0].1)
        {
            return Err(ConnectionError::Probe);
        }
        for (_, _, record_ttl) in &matching {
            ttl = ttl.min(*record_ttl);
        }
        canonical = matching[0].1.clone();
    }
    Err(ConnectionError::Probe)
}
#[cfg(windows)]
async fn platform_route(_only: bool) -> Result<(bool, bool)> {
    let started = std::time::Instant::now();
    let result = super::windows_network::verify_mode(_only);
    crate::diagnostics::event(
        if result.is_ok() { "info" } else { "warn" },
        "probe",
        "adapter_route",
        serde_json::json!({"elapsed_ms":started.elapsed().as_millis(),"ok":result.is_ok()}),
    );
    result
}
#[cfg(not(windows))]
async fn platform_route(_only: bool) -> Result<(bool, bool)> {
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

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::net::TcpListener;

    #[tokio::test]
    async fn healthy_alternate_does_not_wait_for_a_stalled_site() {
        let result = tokio::time::timeout(
            Duration::from_millis(100),
            either_target(std::future::pending(), async { true }),
        )
        .await;
        assert!(result.unwrap());
        assert!(!either_target(async { false }, async { false }).await);
        assert!(either_target(async { false }, async { true }).await);
    }
    fn a_record(owner: &[u8], ttl: u32, ip: [u8; 4]) -> Vec<u8> {
        let mut result = owner.to_vec();
        result.extend([0, 1, 0, 1]);
        result.extend(ttl.to_be_bytes());
        result.extend([0, 4]);
        result.extend(ip);
        result
    }
    fn cname_record(owner: &str, target: &str, ttl: u32) -> Vec<u8> {
        let mut result = encode_name(owner).unwrap();
        let target = encode_name(target).unwrap();
        result.extend([0, 5, 0, 1]);
        result.extend(ttl.to_be_bytes());
        result.extend((target.len() as u16).to_be_bytes());
        result.extend(target);
        result
    }
    fn response(query: &[u8], records: &[Vec<u8>]) -> Vec<u8> {
        let mut result = query.to_vec();
        result[2] = 0x81;
        result[3] = 0x80;
        result[6..8].copy_from_slice(&(records.len() as u16).to_be_bytes());
        for record in records {
            result.extend(record);
        }
        result
    }
    fn valid_response(query: &[u8]) -> Vec<u8> {
        response(query, &[a_record(&[0xc0, 0x0c], 60, [203, 0, 113, 9])])
    }
    #[test]
    fn dns_parser_binds_answers_to_question_and_matching_cname_chain() {
        let (id, query) = dns_query(DNS_HOST, 1).unwrap();
        let answer = dns_answers(&valid_response(&query), id, DNS_HOST, 1).unwrap();
        assert_eq!(answer.ips, vec![IpAddr::V4(Ipv4Addr::new(203, 0, 113, 9))]);
        assert_eq!(answer.ttl, Duration::from_secs(60));
        let records = vec![
            cname_record(DNS_HOST, "edge.example", 15),
            a_record(&encode_name("edge.example").unwrap(), 60, [203, 0, 113, 8]),
            a_record(
                &encode_name("unrelated.example").unwrap(),
                1,
                [192, 0, 2, 1],
            ),
        ];
        let answer = dns_answers(&response(&query, &records), id, DNS_HOST, 1).unwrap();
        assert_eq!(answer.ips, vec![IpAddr::V4(Ipv4Addr::new(203, 0, 113, 8))]);
        assert_eq!(answer.ttl, Duration::from_secs(15));
        let unrelated = response(
            &query,
            &[a_record(
                &encode_name("unrelated.example").unwrap(),
                60,
                [192, 0, 2, 1],
            )],
        );
        assert_eq!(
            dns_answers(&unrelated, id, DNS_HOST, 1).unwrap_err(),
            ConnectionError::Probe
        );
    }
    #[test]
    fn dns_parser_rejects_wrong_identity_truncation_and_alias_cycles() {
        let (id, query) = dns_query(DNS_HOST, 1).unwrap();
        let valid = valid_response(&query);
        assert!(dns_answers(&valid, id.wrapping_add(1), DNS_HOST, 1).is_err());
        assert!(dns_answers(&valid, id, "other.example", 1).is_err());
        assert!(dns_answers(&valid, id, DNS_HOST, 28).is_err());
        for len in 0..valid.len() {
            assert!(dns_answers(&valid[..len], id, DNS_HOST, 1).is_err());
        }
        let mut truncated = valid;
        truncated[2] |= 2;
        assert!(dns_answers(&truncated, id, DNS_HOST, 1).is_err());
        let cycle = response(
            &query,
            &[
                cname_record(DNS_HOST, "edge.example", 30),
                cname_record("edge.example", DNS_HOST, 20),
            ],
        );
        assert!(dns_answers(&cycle, id, DNS_HOST, 1).is_err());
    }
    #[tokio::test(start_paused = true)]
    async fn cached_dns_expires_at_ttl_and_zero_ttl_is_not_reused() {
        let mut monitor = Monitor::default();
        let mut answer = DnsAnswer {
            ips: vec![IpAddr::V4(Ipv4Addr::new(203, 0, 113, 9))],
            ttl: Duration::ZERO,
        };
        monitor.remember(&answer);
        assert!(monitor.cached_addresses().is_none());
        answer.ttl = Duration::from_secs(1000);
        monitor.remember(&answer);
        tokio::time::advance(Duration::from_secs(299)).await;
        assert!(monitor.cached_addresses().is_some());
        tokio::time::advance(Duration::from_secs(1)).await;
        assert!(monitor.cached_addresses().is_none());
        answer.ttl = Duration::from_secs(5);
        monitor.remember(&answer);
        monitor.invalidate();
        assert!(monitor.cached_addresses().is_none());
        let (id, query) = dns_query(DNS_HOST, 1).unwrap();
        let zero_alias = response(
            &query,
            &[
                cname_record(DNS_HOST, "edge.example", 0),
                a_record(&encode_name("edge.example").unwrap(), 60, [203, 0, 113, 9]),
            ],
        );
        let answer = dns_answers(&zero_alias, id, DNS_HOST, 1).unwrap();
        assert!(answer.ttl.is_zero());
    }
    #[test]
    fn report_never_substitutes_proxy_success_for_tun_evidence() {
        let mut report = MonitoringReport::default();
        report.evidence.proxy_https = true;
        assert!(!report.fresh_tun_working());
        report.evidence.adapter = true;
        report.evidence.route = true;
        assert!(!report.fresh_tun_working());
        report.evidence.https_v4 = true;
        report.fail("tun_dns_udp_v4", ConnectionError::Timeout);
        assert!(report.fresh_tun_working());
        assert!(!report.complete());
        assert_eq!(report.error(), Some(ConnectionError::Timeout));
    }

    async fn socks_handshake(listener: TcpListener, relay: SocketAddr) -> TcpStream {
        let (mut tcp, _) = listener.accept().await.unwrap();
        let mut greeting = [0; 3];
        tcp.read_exact(&mut greeting).await.unwrap();
        assert_eq!(greeting, [5, 1, 2]);
        tcp.write_all(&[5, 2]).await.unwrap();
        assert_eq!(tcp.read_u8().await.unwrap(), 1);
        let mut username = vec![0; tcp.read_u8().await.unwrap() as usize];
        tcp.read_exact(&mut username).await.unwrap();
        let mut password = vec![0; tcp.read_u8().await.unwrap() as usize];
        tcp.read_exact(&mut password).await.unwrap();
        assert_eq!(username, b"fixture-user");
        assert_eq!(password, b"fixture-password");
        tcp.write_all(&[1, 0]).await.unwrap();
        let mut request = [0; 10];
        tcp.read_exact(&mut request).await.unwrap();
        assert_eq!(request, [5, 3, 0, 1, 0, 0, 0, 0, 0, 0]);
        let mut reply = vec![5, 0, 0, 1, 127, 0, 0, 1];
        reply.extend(relay.port().to_be_bytes());
        tcp.write_all(&reply).await.unwrap();
        tcp
    }
    #[tokio::test]
    async fn socks_dns_retransmits_dropped_packet_in_the_same_association() {
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let relay = UdpSocket::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
        let server = tokio::spawn(async move {
            let mut tcp = socks_handshake(listener, relay.local_addr().unwrap()).await;
            let mut first = [0; 4096];
            let (n, peer) = relay.recv_from(&mut first).await.unwrap();
            assert_eq!(&first[..10], &SOCKS_DNS_HEADER);
            let mut second = [0; 4096];
            let (m, second_peer) = relay.recv_from(&mut second).await.unwrap();
            assert_eq!(peer, second_peer);
            assert_eq!(&first[..n], &second[..m]);
            let mut response = SOCKS_DNS_HEADER.to_vec();
            response.extend(valid_response(&first[10..n]));
            relay.send_to(&response, peer).await.unwrap();
            // Association's TCP lifetime must cover reception of the UDP reply.
            let mut byte = [0; 1];
            assert_eq!(tcp.read(&mut byte).await.unwrap(), 0);
        });
        let started = Instant::now();
        socks_udp_at(port, "fixture-user", "fixture-password")
            .await
            .unwrap();
        assert!(started.elapsed() >= DNS_RETRY_AFTER);
        assert!(started.elapsed() < DNS_TIMEOUT);
        server.await.unwrap();
    }
    #[tokio::test]
    async fn udp_exchange_ignores_a_delayed_id_but_accepts_the_matching_reply() {
        let relay = UdpSocket::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
        let socket = UdpSocket::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
        socket.connect(relay.local_addr().unwrap()).await.unwrap();
        let (id, query) = dns_query(DNS_HOST, 1).unwrap();
        let server = tokio::spawn(async move {
            let mut packet = [0; 4096];
            let (n, peer) = relay.recv_from(&mut packet).await.unwrap();
            let correct = valid_response(&packet[..n]);
            let mut wrong = correct.clone();
            wrong[..2].copy_from_slice(&id.wrapping_add(1).to_be_bytes());
            relay.send_to(&wrong, peer).await.unwrap();
            relay.send_to(&correct, peer).await.unwrap();
        });
        let answer = udp_exchange(
            &socket,
            &query,
            false,
            id,
            DNS_HOST,
            1,
            Instant::now() + DNS_TIMEOUT,
        )
        .await
        .unwrap();
        assert_eq!(answer.ips.len(), 1);
        server.await.unwrap();
    }
    #[tokio::test]
    async fn whole_socks_deadline_includes_an_unresponsive_authentication_server() {
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let check = tokio::spawn(socks_udp_at(port, "fixture-user", "fixture-password"));
        let (mut tcp, _) = listener.accept().await.unwrap();
        let mut greeting = [0; 3];
        tcp.read_exact(&mut greeting).await.unwrap();
        tokio::time::pause();
        tokio::time::advance(DNS_TIMEOUT + Duration::from_millis(1)).await;
        assert_eq!(check.await.unwrap().unwrap_err(), ConnectionError::Timeout);
    }
    #[tokio::test]
    async fn cancellation_drops_query_without_late_retransmission() {
        let relay = UdpSocket::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
        let socket = UdpSocket::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
        socket.connect(relay.local_addr().unwrap()).await.unwrap();
        let (id, query) = dns_query(DNS_HOST, 1).unwrap();
        let task = tokio::spawn(async move {
            udp_exchange(
                &socket,
                &query,
                false,
                id,
                DNS_HOST,
                1,
                Instant::now() + DNS_TIMEOUT,
            )
            .await
        });
        let mut packet = [0; 4096];
        relay.recv_from(&mut packet).await.unwrap();
        task.abort();
        assert!(task.await.unwrap_err().is_cancelled());
        tokio::time::pause();
        tokio::time::advance(DNS_TIMEOUT + Duration::from_secs(1)).await;
        assert_eq!(
            relay.try_recv_from(&mut packet).unwrap_err().kind(),
            std::io::ErrorKind::WouldBlock
        );
    }

    #[test]
    fn dns_parser_rejects_empty_error_and_compression_loop_replies() {
        let (id, query) = dns_query(DNS_HOST, 1).unwrap();
        assert!(dns_answers(&response(&query, &[]), id, DNS_HOST, 1).is_err());
        let mut refused = valid_response(&query);
        refused[3] |= 5;
        assert!(dns_answers(&refused, id, DNS_HOST, 1).is_err());
        let mut looped = valid_response(&query);
        looped[12..14].copy_from_slice(&[0xc0, 0x0c]);
        assert!(dns_answers(&looped, id, DNS_HOST, 1).is_err());
        let mut bad_opcode = valid_response(&query);
        bad_opcode[2] |= 8;
        assert!(dns_answers(&bad_opcode, id, DNS_HOST, 1).is_err());
    }
    #[tokio::test]
    async fn tcp_dns_has_exact_framing_and_preserves_the_bound_source() {
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
        let server_addr = listener.local_addr().unwrap();
        let source = IpAddr::V4(Ipv4Addr::new(127, 0, 0, 2));
        let server = tokio::spawn(async move {
            let (mut stream, peer) = listener.accept().await.unwrap();
            assert_eq!(peer.ip(), source);
            let len = stream.read_u16().await.unwrap() as usize;
            let mut query = vec![0; len];
            stream.read_exact(&mut query).await.unwrap();
            assert!(query.ends_with(&[0, 1, 0, 1]));
            let reply = valid_response(&query);
            // Separate prefix writes ensure read_u16/read_exact handle fragments.
            let prefix = (reply.len() as u16).to_be_bytes();
            stream.write_all(&prefix[..1]).await.unwrap();
            tokio::task::yield_now().await;
            stream.write_all(&prefix[1..]).await.unwrap();
            stream.write_all(&reply).await.unwrap();
        });
        let answer = dns_tcp_from(source, server_addr, DNS_HOST, 1)
            .await
            .unwrap();
        assert_eq!(answer.ips, vec![IpAddr::V4(Ipv4Addr::new(203, 0, 113, 9))]);
        server.await.unwrap();
    }
    #[tokio::test]
    async fn tcp_dns_rejects_oversized_reply_before_allocating_payload() {
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
        let address = listener.local_addr().unwrap();
        let server = tokio::spawn(async move {
            let (mut stream, _) = listener.accept().await.unwrap();
            let len = stream.read_u16().await.unwrap() as usize;
            let mut query = vec![0; len];
            stream.read_exact(&mut query).await.unwrap();
            stream.write_u16(4097).await.unwrap();
        });
        assert_eq!(
            dns_tcp_from(Ipv4Addr::LOCALHOST.into(), address, DNS_HOST, 1)
                .await
                .unwrap_err(),
            ConnectionError::Probe
        );
        server.await.unwrap();
    }
}
