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
        let addresses = tokio::net::lookup_host((host, port))
            .await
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
        let mut response = request.send().await.map_err(|_| HttpError::Network)?;
        if response.status().is_redirection() {
            return Err(HttpError::Redirect);
        }
        if !response.status().is_success() {
            let headers = response.headers();
            let mut is_device_limit = false;
            for h in [
                "x-error-code",
                "x-problem-code",
                "x-status",
                "x-idrug-error",
            ] {
                if let Some(val) = headers.get(h).and_then(|v| v.to_str().ok()) {
                    let val_lower = val.to_lowercase();
                    if val_lower.contains("device_limit")
                        || val_lower.contains("hwid_limit")
                        || val_lower.contains("too_many_devices")
                    {
                        is_device_limit = true;
                        break;
                    }
                }
            }
            if !is_device_limit {
                if let Ok(body) = response.bytes().await {
                    let text = String::from_utf8_lossy(&body).to_lowercase();
                    if text.contains("device_limit")
                        || text.contains("hwid_limit")
                        || text.contains("too_many_devices")
                        || text.contains("лимит устройств")
                    {
                        is_device_limit = true;
                    }
                }
            }
            if is_device_limit {
                return Err(HttpError::DeviceLimit);
            }
            return Err(HttpError::Network);
        }
        let mut bytes = vec![];
        while let Some(chunk) = response.chunk().await.map_err(|_| HttpError::Network)? {
            if chunk.len() > idrug_core::config::MAX_IMPORT_BYTES.saturating_sub(bytes.len()) {
                return Err(HttpError::TooLarge);
            }
            bytes.extend_from_slice(&chunk);
        }
        Ok(bytes)
    })
    .await
    .map_err(|_| HttpError::Network)?
}
