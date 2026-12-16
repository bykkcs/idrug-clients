use super::redirect::resolve_tcp_action;
use crate::config::{live_config, OPTIONS, OPT_SNI_SNIFF};
use crate::ffi::*;
use crate::relay::{dial_direct_tcp, dial_socks5_tcp, dial_socks5_tcp_domain, parse_tls_sni};
use crate::router::RouteAction;
use futures_util::{SinkExt, StreamExt};
use netstack_smoltcp::{StackBuilder, TcpStream};
use std::{
    io,
    net::SocketAddr,
    sync::atomic::{AtomicU64, Ordering},
    time::Duration,
};
use tokio::{
    io::{AsyncBufReadExt, AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, BufReader},
    sync::mpsc,
    task::JoinSet,
};

fn stack(mtu: usize) -> StackBuilder {
    StackBuilder::default()
        .enable_tcp(true)
        .mtu(mtu)
        .tcp_recv_buffer_size(32768)
        .tcp_send_buffer_size(32768)
}

pub(super) fn start_tcp_stack(
    inject: impl Fn(&[u8]) -> bool + Send + 'static,
    mtu: usize,
) -> io::Result<(mpsc::Sender<Vec<u8>>, std::sync::mpsc::Receiver<()>)> {
    let (stack, runner, _, listener) = stack(mtu).build()?;
    let (mut sink, mut packets) = stack.split();
    let (tx, mut rx) = mpsc::channel::<Vec<u8>>(256);
    let mut listener = listener.expect("TCP enabled");
    let (finished, completion) = std::sync::mpsc::channel();
    tokio::spawn(async move {
        let intake = async move {
            while let Some(packet) = rx.recv().await {
                if sink.send(packet).await.is_err() {
                    break;
                }
            }
        };
        let egress = async move {
            while let Some(Ok(packet)) = packets.next().await {
                let syn_ack = crate::packet::tcp_layout(&packet)
                    .is_some_and(|(header, _)| packet[header + 13] & 0x12 == 0x12);
                if syn_ack {
                    TCP_SYN_ACK_SEEN.fetch_add(1, Ordering::Relaxed);
                }
                if inject(&packet) {
                    TX_BYTES.fetch_add(packet.len() as u64, Ordering::Relaxed);
                    if syn_ack {
                        TCP_SYN_ACK_INJECTED.fetch_add(1, Ordering::Relaxed);
                    }
                } else {
                    TCP_INJECTION_FAILED.fetch_add(1, Ordering::Relaxed);
                }
            }
        };
        let mut flows = JoinSet::new();
        let connections = async {
            loop {
                tokio::select! {
                    flow = listener.next() => {
                        let Some((stream, src, dst)) = flow else {break};
                        TCP_ACCEPTED.fetch_add(1,Ordering::Relaxed);
                        flows.spawn(async move {
                            let SocketAddr::V4(v4) = dst else {return};
                            let action = resolve_tcp_action(src.port(),v4.ip().octets(),dst.port()).await;
                            let _active = ActiveFlow::new();
                            let _ = forward(stream,dst,action).await;
                        });
                    }
                    _ = flows.join_next(), if !flows.is_empty() => {}
                }
            }
        };
        // The packet worker owns the only sender. Dropping it cancels the stack,
        // per-flow dials and relays, and releases this generation's adapter.
        tokio::select! {
            _ = intake => {}, _ = egress => {}, _ = connections => {},
            _ = runner.expect("TCP enabled") => {}
        }
        flows.shutdown().await;
        let _ = finished.send(());
    });
    Ok((tx, completion))
}

struct ActiveFlow;
impl ActiveFlow {
    fn new() -> Self {
        ACTIVE_CONNS.fetch_add(1, Ordering::Relaxed);
        Self
    }
}
impl Drop for ActiveFlow {
    fn drop(&mut self) {
        ACTIVE_CONNS.fetch_sub(1, Ordering::Relaxed);
    }
}

async fn forward(client: TcpStream, dst: SocketAddr, action: RouteAction) -> io::Result<()> {
    let cfg = live_config();
    let (socks, idx, lan) = (cfg.socks_addr(), cfg.phys_if_index(), cfg.phys_lan_ip());
    let mut client = BufReader::with_capacity(2048, client);
    let SocketAddr::V4(v4) = dst else {
        return Ok(());
    };
    let (up, counter, failed) = match action {
        RouteAction::Drop => {
            DROPPED_PKTS.fetch_add(1, Ordering::Relaxed);
            return Ok(());
        }
        RouteAction::Direct => (
            dial_direct_tcp(dst, idx, lan).await,
            &DIRECT_BYTES,
            &TCP_DIRECT_DIAL_FAILED,
        ),
        RouteAction::Proxy => {
            let domain = if dst.port() == 443 && OPTIONS.is_enabled(OPT_SNI_SNIFF) {
                tokio::time::timeout(Duration::from_millis(15), client.fill_buf())
                    .await
                    .ok()
                    .and_then(Result::ok)
                    .and_then(parse_tls_sni)
                    .map(str::to_owned)
            } else {
                None
            };
            let up = match domain {
                Some(name) => dial_socks5_tcp_domain(socks, &name, dst.port(), idx, lan).await,
                None => dial_socks5_tcp(socks, v4.ip().octets(), dst.port(), idx, lan).await,
            };
            (up, &PROXY_BYTES, &TCP_PROXY_DIAL_FAILED)
        }
    };
    let up = up.inspect_err(|_| {
        failed.fetch_add(1, Ordering::Relaxed);
    })?;
    let _ = up.set_nodelay(true);
    let (cr, cw) = tokio::io::split(client);
    let (ur, uw) = up.into_split();
    tokio::try_join!(copy(cr, uw, counter), copy(ur, cw, counter))?;
    Ok(())
}

async fn copy(
    mut reader: impl AsyncRead + Unpin,
    mut writer: impl AsyncWrite + Unpin,
    count: &AtomicU64,
) -> io::Result<()> {
    let mut buf = vec![0; 8192];
    loop {
        let n = reader.read(&mut buf).await?;
        if n == 0 {
            return writer.shutdown().await;
        }
        writer.write_all(&buf[..n]).await?;
        count.fetch_add(n as u64, Ordering::Relaxed);
    }
}

#[cfg(test)]
mod tests;
