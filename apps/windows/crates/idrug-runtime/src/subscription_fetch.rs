//! HTTPS source fetch pinned to validated public DNS answers (no rebinding).
use crate::http::HttpError;
use std::{
    collections::BTreeMap,
    net::{IpAddr, SocketAddr},
    time::Duration,
};
use url::Url;
pub fn normalize(value: &str) -> Result<Url, HttpError> {
    let url = Url::parse(value).map_err(|_| HttpError::InvalidUrl)?;
    if value.len() > 8192
        || url.scheme() != "https"
        || !url.username().is_empty()
        || url.password().is_some()
        || url.fragment().is_some()
        || url.host_str().is_none()
    {
        return Err(HttpError::InvalidUrl);
    }
    Ok(url)
}
pub fn public_ip(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(a) => {
            let n = u32::from(a);
            !a.is_private()
                && !a.is_loopback()
                && !a.is_link_local()
                && !a.is_broadcast()
                && !a.is_documentation()
                && !a.is_unspecified()
                && !a.is_multicast()
                && (n >> 24) != 0
                && (n >> 28) != 15
                && !cidr(n, 0x64400000, 10)
                && !cidr(n, 0xc0000000, 24)
                && !cidr(n, 0xc6120000, 15)
        }
        IpAddr::V6(a) => {
            let s = a.segments();
            (s[0] & 0xe000) == 0x2000
                && !(s[0] == 0x2001 && s[1] == 0xdb8)
                && !(s[0] == 0x2001 && s[1] == 0)
                && a.to_ipv4_mapped().is_none()
        }
    }
}
fn cidr(ip: u32, net: u32, bits: u32) -> bool {
    ip >> (32 - bits) == net >> (32 - bits)
}
pub async fn fetch(url: &str, headers: BTreeMap<String, String>) -> Result<Vec<u8>, HttpError> {
    let url = normalize(url)?;
    let host = url
        .host_str()
        .ok_or(HttpError::InvalidUrl)?
        .trim_matches(['[', ']']);
    let port = url.port_or_known_default().ok_or(HttpError::InvalidUrl)?;
    tokio::time::timeout(Duration::from_secs(25), async {
        let addresses = tokio::time::timeout(
            Duration::from_secs(5),
            tokio::net::lookup_host((host, port)),
        )
        .await
        .map_err(|_| HttpError::Network)?
        .map_err(|_| HttpError::Network)?
        .collect::<Vec<_>>();
        if addresses.is_empty()
            || addresses.len() > 64
            || addresses.iter().any(|s| !public_ip(s.ip()))
        {
            return Err(HttpError::InvalidUrl);
        }
        let _ = rustls::crypto::ring::default_provider().install_default();
        let client = reqwest::Client::builder()
            .https_only(true)
            .no_proxy()
            .redirect(reqwest::redirect::Policy::none())
            .timeout(Duration::from_secs(20))
            .connect_timeout(Duration::from_secs(8))
            .resolve_to_addrs(
                host,
                &addresses
                    .iter()
                    .map(|a| SocketAddr::new(a.ip(), port))
                    .collect::<Vec<_>>(),
            )
            .user_agent("iDRUG Connections PC/2.0.2 (Windows PC)")
            .build()
            .map_err(|_| HttpError::Network)?;
        let mut request = client.get(url.clone());
        for (k, v) in headers {
            request = request.header(k, v);
        }
        let response = request.send().await.map_err(|_| HttpError::Network)?;
        subscription_response(response).await
    })
    .await
    .map_err(|_| HttpError::Network)?
}

// Backend problem codes are authoritative; never display an untrusted response body.
fn device_failure(text: &str) -> Option<HttpError> {
    let text = text.to_lowercase();
    if [
        "device_limit",
        "hwid_limit",
        "too_many_devices",
        "лимит устройств",
    ]
    .iter()
    .any(|code| text.contains(code))
    {
        Some(HttpError::DeviceLimit)
    } else if ["device_revoked", "device_unlinked", "hwid_revoked"]
        .iter()
        .any(|code| text.contains(code))
    {
        Some(HttpError::DeviceRevoked)
    } else if [
        "hwid_required",
        "hwid_header_required",
        "hwid_invalid",
        "device_id_required",
        "device_id_invalid",
    ]
    .iter()
    .any(|code| text.contains(code))
    {
        Some(HttpError::DeviceIdentity)
    } else {
        None
    }
}

async fn subscription_response(response: reqwest::Response) -> Result<Vec<u8>, HttpError> {
    let status = response.status();
    if status.is_redirection() {
        return Err(HttpError::Redirect);
    }
    if status.is_success() {
        return bounded_body(response, idrug_core::config::MAX_IMPORT_BYTES).await;
    }
    for name in [
        "x-idrug-error-code",
        "x-idrug-sub-status",
        "x-error-code",
        "x-problem-code",
        "x-status",
        "x-idrug-error",
    ] {
        if let Some(error) = response
            .headers()
            .get(name)
            .and_then(|v| v.to_str().ok())
            .and_then(device_failure)
        {
            return Err(error);
        }
    }
    let body = bounded_body(response, 64 * 1024).await?;
    Err(device_failure(&String::from_utf8_lossy(&body))
        .unwrap_or(HttpError::SubscriptionRejected(status.as_u16())))
}

// Applies equally to untrusted success and error bodies, including chunked replies.
async fn bounded_body(mut response: reqwest::Response, limit: usize) -> Result<Vec<u8>, HttpError> {
    if response.content_length().is_some_and(|n| n > limit as u64) {
        return Err(HttpError::TooLarge);
    }
    let mut bytes = Vec::new();
    while let Some(chunk) = response.chunk().await.map_err(|_| HttpError::Network)? {
        if chunk.len() > limit.saturating_sub(bytes.len()) {
            return Err(HttpError::TooLarge);
        }
        bytes.extend_from_slice(&chunk);
    }
    Ok(bytes)
}
#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    async fn reply(raw: &[u8]) -> reqwest::Response {
        let _ = rustls::crypto::ring::default_provider().install_default();
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let raw = raw.to_vec();
        tokio::spawn(async move {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut buf = [0; 4096];
            let _ = socket.read(&mut buf).await;
            socket.write_all(&raw).await.unwrap();
        });
        reqwest::Client::builder()
            .no_proxy()
            .timeout(Duration::from_secs(2))
            .build()
            .unwrap()
            .get(format!("http://{address}"))
            .send()
            .await
            .unwrap()
    }
    #[tokio::test]
    async fn oversized_error_body_is_rejected_without_content_length() {
        let response = reply(b"HTTP/1.1 500 Error\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n4\r\n1234\r\n4\r\n5678\r\n0\r\n\r\n").await;
        assert!(matches!(
            bounded_body(response, 7).await,
            Err(HttpError::TooLarge)
        ));
    }
    #[tokio::test]
    async fn declared_oversized_error_is_rejected() {
        let response = reply(
            b"HTTP/1.1 403 Forbidden\r\nContent-Length: 999999999\r\nConnection: close\r\n\r\n",
        )
        .await;
        assert!(matches!(
            bounded_body(response, 64 * 1024).await,
            Err(HttpError::TooLarge)
        ));
    }
    #[tokio::test]
    async fn bounded_error_body_preserves_device_limit_text() {
        let response = reply(b"HTTP/1.1 403 Forbidden\r\nContent-Length: 12\r\nConnection: close\r\n\r\ndevice_limit").await;
        assert_eq!(bounded_body(response, 12).await.unwrap(), b"device_limit");
    }
    #[tokio::test]
    async fn header_precedence_and_json_problem_fixtures() {
        let response = reply(b"HTTP/1.1 403 Forbidden\r\nX-iDrug-Error-Code: DEVICE_REVOKED\r\nX-iDrug-Sub-Status: device_limit\r\nContent-Length: 12\r\nConnection: close\r\n\r\ndevice_limit").await;
        assert_eq!(
            subscription_response(response).await,
            Err(HttpError::DeviceRevoked)
        );
        let body = br#"{"code":"DEVICE_LIMIT_EXCEEDED"}"#;
        let raw = format!(
            "HTTP/1.1 403 Forbidden\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
            body.len(),
            String::from_utf8_lossy(body)
        );
        assert_eq!(
            subscription_response(reply(raw.as_bytes()).await).await,
            Err(HttpError::DeviceLimit)
        );
        let response = reply(b"HTTP/1.1 403 Forbidden\r\nX-iDrug-Sub-Status: device_limit\r\nContent-Length: 0\r\nConnection: close\r\n\r\n").await;
        assert_eq!(
            subscription_response(response).await,
            Err(HttpError::DeviceLimit)
        );
    }
    #[tokio::test]
    async fn subscription_status_and_problem_fixtures() {
        for (header, expected) in [
            ("DEVICE_LIMIT_EXCEEDED", HttpError::DeviceLimit),
            ("DEVICE_REVOKED", HttpError::DeviceRevoked),
            ("HWID_REQUIRED", HttpError::DeviceIdentity),
            ("HWID_INVALID", HttpError::DeviceIdentity),
        ] {
            let raw = format!("HTTP/1.1 403 Forbidden\r\nX-iDrug-Error-Code: {header}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
            assert_eq!(
                subscription_response(reply(raw.as_bytes()).await).await,
                Err(expected)
            );
        }
        assert_eq!(subscription_response(reply(b"HTTP/1.1 403 Forbidden\r\nContent-Length: 12\r\nConnection: close\r\n\r\ndevice_limit").await).await, Err(HttpError::DeviceLimit));
        assert_eq!(
            subscription_response(
                reply(
                    b"HTTP/1.1 503 Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                )
                .await
            )
            .await,
            Err(HttpError::SubscriptionRejected(503))
        );
        assert_eq!(
            subscription_response(
                reply(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\n[]").await
            )
            .await,
            Ok(b"[]".to_vec())
        );
        assert_eq!(
            subscription_response(
                reply(b"HTTP/1.1 200 OK\r\nContent-Length: 100\r\nConnection: close\r\n\r\nx")
                    .await
            )
            .await,
            Err(HttpError::Network)
        );
    }
}
