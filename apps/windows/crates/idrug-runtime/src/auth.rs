use crate::session::valid_token;
use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine};
use std::time::{Duration, Instant};
use thiserror::Error;
use url::Url;
use zeroize::Zeroizing;

#[derive(Debug, Error, PartialEq, Eq)]
pub enum AuthError {
    #[error("Сеанс входа истёк. Начните вход заново.")]
    Expired,
    #[error("Некорректный ответ авторизации")]
    Invalid,
    #[error("Не удалось создать защищённый сеанс входа")]
    Random,
}
pub struct AuthGrant {
    pub user_id: String,
    token: Zeroizing<String>,
}
impl AuthGrant {
    pub fn into_credentials(self) -> (String, Zeroizing<String>) {
        (self.user_id, self.token)
    }
}
impl std::fmt::Debug for AuthGrant {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("AuthGrant")
            .field("token", &"[redacted]")
            .finish()
    }
}

pub struct LoginFlow {
    nonce: Zeroizing<String>,
    issued: Instant,
    used: bool,
    port: u16,
}
impl LoginFlow {
    pub fn new(port: u16) -> Result<Self, AuthError> {
        if port == 0 {
            return Err(AuthError::Invalid);
        }
        let mut random = [0u8; 32];
        getrandom::fill(&mut random).map_err(|_| AuthError::Random)?;
        Ok(Self {
            nonce: Zeroizing::new(URL_SAFE_NO_PAD.encode(random)),
            issued: Instant::now(),
            used: false,
            port,
        })
    }
    pub fn browser_url(&self) -> Url {
        let mut callback =
            Url::parse(&format!("http://127.0.0.1:{}/auth", self.port)).expect("fixed callback");
        callback.query_pairs_mut().append_pair("state", &self.nonce);
        let mut login = Url::parse("https://idrug.pw/login").expect("fixed login URL");
        login
            .query_pairs_mut()
            .append_pair("redirect", callback.as_str());
        login
    }
    pub fn consume(&mut self, callback: &Url) -> Result<AuthGrant, AuthError> {
        if self.used || self.issued.elapsed() > Duration::from_secs(600) {
            return Err(AuthError::Expired);
        }
        let loopback = callback.scheme() == "http"
            && callback.host_str() == Some("127.0.0.1")
            && callback.port() == Some(self.port)
            && callback.path() == "/auth";
        let deep_link = callback.scheme() == "idrug"
            && callback.host_str() == Some("auth")
            && matches!(callback.path(), "" | "/");
        if !loopback && !deep_link {
            return Err(AuthError::Invalid);
        }
        if !callback.username().is_empty()
            || callback.password().is_some()
            || callback.fragment().is_some()
        {
            return Err(AuthError::Invalid);
        }
        let mut fields = std::collections::BTreeMap::new();
        for (key, value) in callback.query_pairs() {
            if fields.insert(key.to_string(), value.to_string()).is_some() {
                return Err(AuthError::Invalid);
            }
        }
        let state = fields.get("state").ok_or(AuthError::Invalid)?;
        if !constant_eq(state.as_bytes(), self.nonce.as_bytes()) {
            return Err(AuthError::Expired);
        }
        let token = fields.remove("jwt").ok_or(AuthError::Invalid)?;
        let user_id = fields.remove("id").ok_or(AuthError::Invalid)?;
        if !valid_token(&token)
            || user_id.is_empty()
            || user_id.len() > 256
            || user_id.chars().any(char::is_control)
        {
            return Err(AuthError::Invalid);
        }
        self.used = true;
        Ok(AuthGrant {
            user_id,
            token: Zeroizing::new(token),
        })
    }
}
fn constant_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut diff = 0u8;
    for (a, b) in a.iter().zip(b) {
        diff |= a ^ b;
    }
    diff == 0
}

/// Minimal loopback request decoder. No body, cookies, filesystem paths or
/// external resource references are accepted by the callback endpoint.
pub fn callback_request(bytes: &[u8], port: u16) -> Result<Url, AuthError> {
    if bytes.len() > 32768 {
        return Err(AuthError::Invalid);
    }
    let raw = std::str::from_utf8(bytes).map_err(|_| AuthError::Invalid)?;
    if !raw.ends_with("\r\n\r\n") {
        return Err(AuthError::Invalid);
    }
    let mut lines = raw.split("\r\n");
    let mut request = lines.next().ok_or(AuthError::Invalid)?.split_whitespace();
    if request.next() != Some("GET") {
        return Err(AuthError::Invalid);
    }
    let path = request.next().ok_or(AuthError::Invalid)?;
    if !path.starts_with("/auth?") || path.starts_with("//") {
        return Err(AuthError::Invalid);
    }
    if !matches!(request.next(), Some("HTTP/1.0" | "HTTP/1.1")) || request.next().is_some() {
        return Err(AuthError::Invalid);
    }
    let mut host = None;
    for line in lines.filter(|s| !s.is_empty()) {
        let (key, value) = line.split_once(':').ok_or(AuthError::Invalid)?;
        if key.eq_ignore_ascii_case("host") && host.replace(value.trim()).is_some() {
            return Err(AuthError::Invalid);
        }
        if key.eq_ignore_ascii_case("content-length") && value.trim() != "0" {
            return Err(AuthError::Invalid);
        }
        if key.eq_ignore_ascii_case("transfer-encoding") {
            return Err(AuthError::Invalid);
        }
    }
    if host != Some(format!("127.0.0.1:{port}").as_str()) {
        return Err(AuthError::Invalid);
    }
    Url::parse(&format!("http://127.0.0.1:{port}{path}")).map_err(|_| AuthError::Invalid)
}

pub fn callback_response(success: bool) -> Vec<u8> {
    let message = if success {
        "Вход выполнен. Вернитесь в iDRUG Connections."
    } else {
        "Не удалось завершить вход. Вернитесь в приложение и повторите попытку."
    };
    let body=format!("<!doctype html><html lang=ru><meta charset=utf-8><meta name=viewport content='width=device-width'><title>iDRUG</title><p>{message}</p></html>");
    format!("HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: {}\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nContent-Security-Policy: default-src 'none'; frame-ancestors 'none'; base-uri 'none'\r\nX-Content-Type-Options: nosniff\r\nConnection: close\r\n\r\n{body}",body.len()).into_bytes()
}
