//! IP observed by ipify, not a configured server address or universal split-route exit.
use std::{net::IpAddr, time::Duration};

pub(crate) const IPIFY_HOST: &str = "api.ipify.org";
const IPIFY_URL: &str = "https://api.ipify.org?format=json";
const MAX_BODY: usize = 1024;

/// Disconnected-state IP through the current OS route.
pub async fn fetch() -> Result<String, String> {
    fetch_from(None).await
}

/// Connected-state IP, source-bound to the IPv4 TUN. There is no unbound retry.
/// TunSpec routes this TLS/SNI destination through the ordinary profile inbound,
/// not the special health inbound. Explicit imported DIRECT rules still apply.
/// With split routing, other applications/destinations can observe a different IP.
pub async fn fetch_tunneled() -> Result<String, String> {
    crate::connection::require_tun_route()
        .await
        .map_err(|_| "Маршрут VPN недоступен")?;
    let source: IpAddr = crate::connection::plan::TUN_V4
        .parse()
        .map_err(|_| "Некорректный адрес TUN")?;
    fetch_from(Some(source)).await
}

async fn fetch_from(source: Option<IpAddr>) -> Result<String, String> {
    let client = reqwest::Client::builder()
        .https_only(true)
        .no_proxy()
        .local_address(source)
        .redirect(reqwest::redirect::Policy::none())
        .timeout(Duration::from_secs(10))
        .build()
        .map_err(|_| "Не удалось определить IP")?;
    let mut response = client
        .get(IPIFY_URL)
        .send()
        .await
        .map_err(|_| "Не удалось проверить IP через ipify")?
        .error_for_status()
        .map_err(|_| "Сервис ipify недоступен")?;
    let mut body = Vec::new();
    while let Some(chunk) = response
        .chunk()
        .await
        .map_err(|_| "Не удалось определить IP")?
    {
        if chunk.len() > MAX_BODY.saturating_sub(body.len()) {
            return Err("Некорректный ответ ipify".into());
        }
        body.extend_from_slice(&chunk);
    }
    parse(&body).ok_or_else(|| "Некорректный ответ ipify".into())
}

fn parse(body: &[u8]) -> Option<String> {
    let value: serde_json::Value = serde_json::from_slice(body).ok()?;
    Some(value["ip"].as_str()?.parse::<IpAddr>().ok()?.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn endpoint_matches_the_narrow_tun_route() {
        let url = url::Url::parse(IPIFY_URL).unwrap();
        assert_eq!(url.scheme(), "https");
        assert_eq!(url.host_str(), Some(IPIFY_HOST));
        assert_eq!(url.port_or_known_default(), Some(443));
    }

    #[test]
    fn accepts_only_an_ip_address() {
        assert_eq!(
            parse(br#"{"ip":"203.0.113.7"}"#).as_deref(),
            Some("203.0.113.7")
        );
        assert_eq!(
            parse(br#"{"ip":"2001:db8::1"}"#).as_deref(),
            Some("2001:db8::1")
        );
        assert!(parse(br#"{"ip":"<html>error</html>"}"#).is_none());
        assert!(parse(br#"{"error":"rate limited"}"#).is_none());
        assert!(parse(b"ip=203.0.113.7\n").is_none());
    }
}
