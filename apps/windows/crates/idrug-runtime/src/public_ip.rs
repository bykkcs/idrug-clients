//! Public egress address through the current OS route, never a configured server address.
use std::{net::IpAddr, time::Duration};

pub async fn fetch() -> Result<String, String> {
    let client = crate::http::client_builder()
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
fn parse(body: &[u8]) -> Option<String> {
    let value: serde_json::Value = serde_json::from_slice(body).ok()?;
    Some(value["ip"].as_str()?.parse::<IpAddr>().ok()?.to_string())
}
#[cfg(test)]
mod tests {
    use super::*;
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
