//! Public egress address through the current OS route, never a configured server address.
use std::{net::IpAddr, time::Duration};

pub async fn fetch() -> Result<String, String> {
    let client = reqwest::Client::builder()
        .https_only(true)
        .no_proxy()
        .redirect(reqwest::redirect::Policy::none())
        .timeout(Duration::from_secs(10))
        .build()
        .map_err(|_| "Не удалось определить IP")?;
    let mut response = client
        .get("https://api.ipify.org?format=json")
        .send()
        .await
        .map_err(|_| "Не удалось определить IP")?
        .error_for_status()
        .map_err(|_| "Не удалось определить IP")?;
    let mut body = Vec::new();
    while let Some(chunk) = response
        .chunk()
        .await
        .map_err(|_| "Не удалось определить IP")?
    {
        if body.len() + chunk.len() > 1024 {
            return Err("Некорректный ответ ipify".into());
        }
        body.extend_from_slice(&chunk);
    }
    parse(&body).ok_or_else(|| "Некорректный ответ ipify".into())
}
/// The connected-state IP probe is source-bound to the iDRUG TUN.
/// It must fail instead of falling back to the physical interface.
pub async fn fetch_tunneled() -> Result<String, String> {
    let source: IpAddr = crate::connection::plan::TUN_V4
        .parse()
        .map_err(|_| "Некорректный адрес TUN")?;
    let client = reqwest::Client::builder()
        .https_only(true)
        .no_proxy()
        .local_address(source)
        .redirect(reqwest::redirect::Policy::none())
        .timeout(Duration::from_secs(10))
        .build()
        .map_err(|_| "Не удалось проверить IP через VPN")?;
    let mut response = client
        .get("https://1.1.1.1/cdn-cgi/trace")
        .send()
        .await
        .map_err(|_| "VPN не передаёт HTTPS-трафик")?
        .error_for_status()
        .map_err(|_| "VPN не передаёт HTTPS-трафик")?;
    let mut body = Vec::new();
    while let Some(chunk) = response.chunk().await.map_err(|_| "Ошибка проверки IP через VPN")? {
        if body.len().saturating_add(chunk.len()) > 4096 {
            return Err("Некорректный ответ проверки VPN".into());
        }
        body.extend_from_slice(&chunk);
    }
    parse_trace(&body).ok_or_else(|| "Некорректный ответ проверки VPN".into())
}
fn parse_trace(body: &[u8]) -> Option<String> {
    let text = std::str::from_utf8(body).ok()?;
    let mut ips = text.lines().filter_map(|line| line.strip_prefix("ip="));
    let parsed = ips.next()?.parse::<IpAddr>().ok()?.to_string();
    if ips.next().is_some() { return None; }
    Some(parsed)
}
fn parse(body: &[u8]) -> Option<String> {
    let value: serde_json::Value = serde_json::from_slice(body).ok()?;
    Some(value["ip"].as_str()?.parse::<IpAddr>().ok()?.to_string())
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn parses_source_bound_trace_strictly() {
        assert_eq!(parse_trace(b"fl=eu\nip=203.0.113.7\n").as_deref(), Some("203.0.113.7"));
        assert_eq!(parse_trace(b"ip=2001:db8::1\n").as_deref(), Some("2001:db8::1"));
        assert!(parse_trace(b"ip=invalid\n").is_none());
        assert!(parse_trace(b"ip=203.0.113.7\nip=203.0.113.8\n").is_none());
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
    }
}
