use std::{collections::BTreeMap, future::Future, pin::Pin, time::Duration};
use thiserror::Error;
use url::Url;

pub const MAX_RESPONSE: usize = 4 * 1024 * 1024;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Method {
    Get,
    Head,
    Post,
    Delete,
}
impl Method {
    pub fn safe(self) -> bool {
        matches!(self, Self::Get | Self::Head)
    }
}

// Requests may contain bearer credentials and URL tokens. Never derive Debug.
pub struct Request {
    pub url: Url,
    pub method: Method,
    pub headers: BTreeMap<String, String>,
    pub body: Option<Vec<u8>>,
    pub timeout: Duration,
    pub limit: usize,
}
pub struct Response {
    pub status: u16,
    pub content_type: String,
    pub body: Vec<u8>,
}

#[derive(Debug, Error, PartialEq, Eq)]
pub enum HttpError {
    #[error("Сеть недоступна или истекло время ожидания")]
    Network,
    #[error("Ответ сервера превышает допустимый размер")]
    TooLarge,
    #[error("Перенаправление запроса не разрешено")]
    Redirect,
    #[error("Недопустимый адрес запроса")]
    InvalidUrl,
    #[error("Превышен лимит устройств для этой подписки")]
    DeviceLimit,
    #[error("Это устройство отключено от подписки. Проверьте устройства в разделе «Аккаунт».")]
    DeviceRevoked,
    #[error("Сервис не принял идентификатор устройства. Обновите приложение или обратитесь в поддержку.")]
    DeviceIdentity,
    #[error("Сервис отклонил обновление подписки (HTTP {0}). Попробуйте позже или обратитесь в поддержку.")]
    SubscriptionRejected(u16),
}
pub type Reply<'a> = Pin<Box<dyn Future<Output = Result<Response, HttpError>> + Send + 'a>>;
pub trait Transport: Send + Sync {
    fn execute(&self, request: Request) -> Reply<'_>;
}

pub struct HttpsTransport {
    client: reqwest::Client,
}
impl HttpsTransport {
    pub fn new() -> Result<Self, HttpError> {
        let _ = rustls::crypto::ring::default_provider().install_default();
        let client = reqwest::Client::builder()
            .redirect(reqwest::redirect::Policy::none())
            .https_only(true)
            .no_proxy()
            .connect_timeout(Duration::from_secs(8))
            .timeout(Duration::from_secs(20))
            .user_agent("iDRUG-Connections/0.1")
            .build()
            .map_err(|_| HttpError::Network)?;
        Ok(Self { client })
    }
}
impl Transport for HttpsTransport {
    fn execute(&self, request: Request) -> Reply<'_> {
        Box::pin(async move {
            if request.url.scheme() != "https"
                || request.url.username() != ""
                || request.url.password().is_some()
            {
                return Err(HttpError::InvalidUrl);
            }
            let method = match request.method {
                Method::Get => reqwest::Method::GET,
                Method::Head => reqwest::Method::HEAD,
                Method::Post => reqwest::Method::POST,
                Method::Delete => reqwest::Method::DELETE,
            };
            let mut builder = self
                .client
                .request(method, request.url)
                .timeout(request.timeout);
            for (name, value) in request.headers {
                builder = builder.header(name, value);
            }
            if let Some(body) = request.body {
                builder = builder.body(body);
            }
            let mut response = builder.send().await.map_err(|_| HttpError::Network)?;
            let status = response.status().as_u16();
            if response.status().is_redirection() {
                return Err(HttpError::Redirect);
            }
            if response
                .content_length()
                .is_some_and(|n| n > request.limit as u64)
            {
                return Err(HttpError::TooLarge);
            }
            let content_type = response
                .headers()
                .get("content-type")
                .and_then(|v| v.to_str().ok())
                .unwrap_or("")
                .to_owned();
            let mut body = Vec::new();
            while let Some(chunk) = response.chunk().await.map_err(|_| HttpError::Network)? {
                if chunk.len() > request.limit.saturating_sub(body.len()) {
                    return Err(HttpError::TooLarge);
                }
                body.extend_from_slice(&chunk);
            }
            Ok(Response {
                status,
                content_type,
                body,
            })
        })
    }
}
