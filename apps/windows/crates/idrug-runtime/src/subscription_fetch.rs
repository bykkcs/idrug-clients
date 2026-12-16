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
// A local VPN may resolve the official HTTPS origin into its fake-IP pool.
fn allowed_address(url: &Url, ip: IpAddr) -> bool {
    public_ip(ip)
        || (url.host_str() == Some("idrug.pw")
            && url.port_or_known_default() == Some(443)
            && matches!(ip, IpAddr::V4(a) if cidr(u32::from(a), 0xc6120000, 15)))
}

const ERROR_PREFIX: usize = 16 * 1024;

fn append_prefix(dst: &mut Vec<u8>, chunk: &[u8]) {
    let count = chunk.len().min(ERROR_PREFIX.saturating_sub(dst.len()));
    dst.extend_from_slice(&chunk[..count]);
}

fn device_limit(message: &str) -> bool {
    let value = message.to_lowercase();
    [
        "device_limit",
        "hwid_limit",
        "too_many_devices",
        "лимит устройств",
    ]
    .iter()
    .any(|key| value.contains(key))
}

/// Use the same hard byte limit for dropped files, command-line validation
/// and subscription downloads. A concurrent file growth cannot bypass it.
pub fn read_import_file(path: &std::path::Path) -> Result<String, String> {
    use idrug_core::config::MAX_IMPORT_BYTES;
    use std::io::Read;
    let file = std::fs::File::open(path).map_err(|_| "Не удалось открыть файл")?;
    let meta = file.metadata().map_err(|_| "Не удалось проверить файл")?;
    if !meta.is_file() {
        return Err("Выберите обычный файл".to_owned());
    }
    if meta.len() > MAX_IMPORT_BYTES as u64 {
        return Err("Файл превышает 32 МиБ".to_owned());
    }
    let mut text = String::new();
    file.take(MAX_IMPORT_BYTES as u64 + 1)
        .read_to_string(&mut text)
        .map_err(|_| "Не удалось прочитать текстовый профиль")?;
    if text.len() > MAX_IMPORT_BYTES {
        return Err("Файл превышает 32 МиБ".to_owned());
    }
    Ok(text)
}

pub async fn fetch(url: &str, headers: BTreeMap<String, String>) -> Result<Vec<u8>, HttpError> {
    let url = normalize(url)?;
    let host = url
        .host_str()
        .ok_or(HttpError::InvalidUrl)?
        .trim_matches(['[', ']']);
    let port = url.port_or_known_default().ok_or(HttpError::InvalidUrl)?;
    tokio::time::timeout(Duration::from_secs(25), async {
        #[cfg(windows)]
        let addresses = {
            let host = host.to_owned();
            tokio::task::spawn_blocking(move || {
                crate::connection::windows_network::endpoint_v4(host)
            })
            .await
            .map_err(|_| HttpError::Network)?
            .into_iter()
            .map(|ip| SocketAddr::new(ip, port))
            .collect::<Vec<_>>()
        };
        #[cfg(not(windows))]
        let addresses = tokio::net::lookup_host((host, port))
            .await
            .map_err(|_| HttpError::Network)?
            .collect::<Vec<_>>();
        if addresses.is_empty()
            || addresses.len() > 64
            || addresses.iter().any(|s| !allowed_address(&url, s.ip()))
        {
            return Err(HttpError::InvalidUrl);
        }
        let _ = rustls::crypto::ring::default_provider().install_default();
        let client = crate::http::client_builder()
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
            if [
                "x-error-code",
                "x-problem-code",
                "x-status",
                "x-idrug-error",
            ]
            .iter()
            .any(|name| {
                response
                    .headers()
                    .get(*name)
                    .and_then(|v| v.to_str().ok())
                    .is_some_and(device_limit)
            }) {
                return Err(HttpError::DeviceLimit);
            }
            // Only a short prefix is needed for localized account-limit errors.
            // Never collect an unbounded error body or put any of it in logs.
            let mut prefix = Vec::new();
            while prefix.len() < ERROR_PREFIX {
                let Ok(Some(chunk)) = response.chunk().await else {
                    break;
                };
                append_prefix(&mut prefix, &chunk);
            }
            if device_limit(&String::from_utf8_lossy(&prefix)) {
                return Err(HttpError::DeviceLimit);
            }
            return Err(HttpError::Network);
        }
        if response
            .content_length()
            .is_some_and(|n| n > idrug_core::config::MAX_IMPORT_BYTES as u64)
        {
            return Err(HttpError::TooLarge);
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

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn limited_error_body_handles_chunk_boundaries() {
        let mut data = Vec::new();
        append_prefix(&mut data, b"HWID_");
        append_prefix(&mut data, b"LIMIT");
        append_prefix(&mut data, &vec![b'a'; ERROR_PREFIX * 2]);
        append_prefix(&mut data, b"ignored");
        assert_eq!(data.len(), ERROR_PREFIX);
        assert!(device_limit(&String::from_utf8_lossy(&data)));
        assert!(device_limit("Лимит устройств"));
        assert!(!device_limit("generic error"));
    }

    #[test]
    fn fake_dns_exception_is_limited_to_official_origin_and_benchmark_pool() {
        let ip = "198.19.0.7".parse().unwrap();
        let official = normalize("https://idrug.pw/sub").unwrap();
        assert!(allowed_address(&official, ip));
        assert!(!allowed_address(&official, "127.0.0.1".parse().unwrap()));
        for url in ["https://external.example/sub", "https://idrug.pw:8443/sub"] {
            assert!(!allowed_address(&normalize(url).unwrap(), ip));
        }
    }
}
