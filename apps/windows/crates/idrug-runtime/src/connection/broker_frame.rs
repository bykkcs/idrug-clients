//! The command pipe may be idle across a network outage or Windows suspend.
//! Once a frame starts, both its header and payload must arrive before the deadline.
use super::{ConnectionError, Result};
use serde::de::DeserializeOwned;
use std::time::Duration;
use tokio::io::{AsyncRead, AsyncReadExt};

pub(super) async fn receive<T: DeserializeOwned>(
    stream: &mut (impl AsyncRead + Unpin),
    first: u8,
    deadline: Duration,
) -> Result<T> {
    tokio::time::timeout(deadline, async {
        let mut header = [first, 0, 0, 0];
        stream
            .read_exact(&mut header[1..])
            .await
            .map_err(|_| ConnectionError::Broker)?;
        let n = u32::from_be_bytes(header) as usize;
        if !(1..=16 * 1024 * 1024).contains(&n) {
            return Err(ConnectionError::Broker);
        }
        let mut body = zeroize::Zeroizing::new(vec![0; n]);
        stream
            .read_exact(&mut body)
            .await
            .map_err(|_| ConnectionError::Broker)?;
        serde_json::from_slice(&body).map_err(|_| ConnectionError::Broker)
    })
    .await
    .map_err(|_| ConnectionError::Broker)?
}

pub(super) async fn next<T: DeserializeOwned>(
    stream: &mut (impl AsyncRead + Unpin),
    deadline: Duration,
) -> Result<T> {
    let first = stream
        .read_u8()
        .await
        .map_err(|_| ConnectionError::Broker)?;
    receive(stream, first, deadline).await
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::{duplex, AsyncWriteExt};
    #[tokio::test(start_paused = true)]
    async fn idle_peer_can_stop_after_long_pause() {
        let (mut client, mut broker) = duplex(64);
        let read =
            tokio::spawn(async move { next::<String>(&mut broker, Duration::from_secs(25)).await });
        tokio::task::yield_now().await;
        tokio::time::advance(Duration::from_secs(300)).await;
        client.write_all(b"\x00\x00\x00\x06\"stop\"").await.unwrap();
        assert_eq!(read.await.unwrap().unwrap(), "stop");
    }
    #[tokio::test(start_paused = true)]
    async fn partial_frame_times_out_and_closed_peer_is_reported() {
        let (mut client, mut broker) = duplex(64);
        client.write_u8(0).await.unwrap();
        assert!(next::<String>(&mut broker, Duration::from_secs(25))
            .await
            .is_err());
        drop(client);
        assert!(next::<String>(&mut broker, Duration::from_secs(25))
            .await
            .is_err());
    }
    #[cfg(windows)]
    #[tokio::test]
    async fn windows_command_pipe_survives_idle_and_reports_disconnect() {
        use tokio::net::windows::named_pipe::{ClientOptions, ServerOptions};
        let name = format!(r"\\.\pipe\idrug-offline-test-{}", std::process::id());
        let mut server = ServerOptions::new()
            .first_pipe_instance(true)
            .create(&name)
            .unwrap();
        let mut client = ClientOptions::new().open(&name).unwrap();
        server.connect().await.unwrap();
        let deadline = Duration::from_millis(50);
        let reader = tokio::spawn(async move {
            assert_eq!(next::<String>(&mut server, deadline).await.unwrap(), "stop");
            assert!(next::<String>(&mut server, deadline).await.is_err());
        });
        tokio::time::sleep(deadline * 4).await;
        client.write_all(b"\x00\x00\x00\x06\"stop\"").await.unwrap();
        drop(client);
        tokio::time::timeout(Duration::from_secs(3), reader)
            .await
            .unwrap()
            .unwrap();
    }
}
