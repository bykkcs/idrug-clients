use crate::{
    api::{Api, ApiError},
    http::{Method, Request, Transport, MAX_RESPONSE},
    session::{valid_token, Session},
    store::Store,
};
use serde::Serialize;
use serde_json::{json, Value};
use std::{
    collections::BTreeMap,
    sync::{Arc, Mutex},
    time::Duration,
};
use thiserror::Error;
use url::Url;
use zeroize::Zeroizing;

#[derive(Debug, Error)]
pub enum SupportError {
    #[error(transparent)]
    Api(#[from] ApiError),
    #[error("Защищённое хранилище Windows недоступно")]
    Storage,
    #[error("Гостевая сессия истекла. Откройте поддержку снова.")]
    GuestExpired,
    #[error("Сервер вернул некорректный чат поддержки")]
    InvalidResponse,
    #[error("Сообщение должно содержать от 1 до 4000 символов")]
    Message,
}
pub trait GuestVault: Send + Sync {
    fn available(&self) -> bool;
    fn get(&self) -> Option<Zeroizing<String>>;
    fn put(&self, token: &str) -> Result<(), SupportError>;
    fn clear_if(&self, token: &str);
}
pub struct StoreGuestVault {
    pub store: Arc<Mutex<Store>>,
}
impl GuestVault for StoreGuestVault {
    fn available(&self) -> bool {
        self.store
            .lock()
            .expect("store lock")
            .encryption_available()
    }
    fn get(&self) -> Option<Zeroizing<String>> {
        self.store
            .lock()
            .expect("store lock")
            .get("supportGuestToken")
            .and_then(|v| v.as_str().map(|s| Zeroizing::new(s.into())))
    }
    fn put(&self, token: &str) -> Result<(), SupportError> {
        self.store
            .lock()
            .expect("store lock")
            .set_many(BTreeMap::from([("supportGuestToken".into(), json!(token))]))
            .map_err(|_| SupportError::Storage)
    }
    fn clear_if(&self, token: &str) {
        let mut s = self.store.lock().expect("store lock");
        if s.get("supportGuestToken")
            .and_then(|v| v.as_str().map(str::to_owned))
            .as_deref()
            == Some(token)
        {
            let _ = s.remove(&["supportGuestToken"]);
        }
    }
}
#[derive(Debug, Serialize)]
pub struct Ticket {
    pub id: u64,
    pub status: String,
    pub category: String,
    pub messages: Vec<ChatMessage>,
}
#[derive(Debug, Serialize)]
pub struct ChatMessage {
    pub id: u64,
    pub sender: String,
    pub body: String,
    pub created_at: String,
}
pub struct SupportClient {
    api: Api,
    session: Session,
    transport: Arc<dyn Transport>,
    vault: Arc<dyn GuestVault>,
    guest_gate: tokio::sync::Mutex<()>,
}
impl SupportClient {
    pub fn new(
        api: Api,
        session: Session,
        transport: Arc<dyn Transport>,
        vault: Arc<dyn GuestVault>,
    ) -> Self {
        Self {
            api,
            session,
            transport,
            vault,
            guest_gate: tokio::sync::Mutex::new(()),
        }
    }
    fn current(&self, epoch: u64) -> Result<(), SupportError> {
        if self.session.epoch() != epoch {
            Err(ApiError::Stale.into())
        } else {
            Ok(())
        }
    }
    async fn guest_token(&self, epoch: u64) -> Result<Zeroizing<String>, SupportError> {
        let _gate = self.guest_gate.lock().await;
        self.current(epoch)?;
        if !self.vault.available() {
            return Err(SupportError::Storage);
        }
        if let Some(t) = self.vault.get() {
            return Ok(t);
        }
        let r = self
            .transport
            .execute(Request {
                url: Url::parse("https://idrug.pw/api/v1/support/guest-session")
                    .expect("fixed URL"),
                method: Method::Post,
                headers: BTreeMap::from([
                    ("Content-Type".into(), "application/json".into()),
                    ("Cache-Control".into(), "no-store".into()),
                ]),
                body: Some(b"{}".to_vec()),
                timeout: Duration::from_secs(15),
                limit: 64 * 1024,
            })
            .await
            .map_err(ApiError::from)?;
        self.current(epoch)?;
        if !(200..300).contains(&r.status) {
            return Err(ApiError::Status(r.status).into());
        }
        let value: Value =
            serde_json::from_slice(&r.body).map_err(|_| SupportError::InvalidResponse)?;
        let id = value["guest_id"].as_str().unwrap_or("");
        let token = value["token"].as_str().unwrap_or("");
        if !id.starts_with("guest-")
            || !(26..=76).contains(&id.len())
            || !id[6..]
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b"_-".contains(&b))
            || !valid_token(token)
        {
            return Err(SupportError::InvalidResponse);
        }
        self.vault.put(token)?;
        Ok(Zeroizing::new(token.into()))
    }
    async fn call(&self, path: &str, body: Option<Value>) -> Result<Value, SupportError> {
        if self.session.snapshot().is_some() {
            return self
                .api
                .json(
                    &format!("/api/v1/support{path}"),
                    if body.is_some() {
                        Method::Post
                    } else {
                        Method::Get
                    },
                    body,
                )
                .await
                .map_err(Into::into);
        }
        let epoch = self.session.epoch();
        let token = self.guest_token(epoch).await?;
        self.current(epoch)?;
        let method = if body.is_some() {
            Method::Post
        } else {
            Method::Get
        };
        let mut headers = BTreeMap::from([
            ("Cache-Control".into(), "no-store".into()),
            ("X-iDrug-Client".into(), "desktop".into()),
            ("X-iDrug-Guest-Token".into(), token.to_string()),
        ]);
        if body.is_some() {
            headers.insert("Content-Type".into(), "application/json".into());
        }
        let r = self
            .transport
            .execute(Request {
                url: Url::parse(&format!("https://idrug.pw/api/v1/support{path}"))
                    .expect("fixed URL"),
                method,
                headers,
                body: body.map(|v| serde_json::to_vec(&v).expect("JSON value")),
                timeout: Duration::from_secs(20),
                limit: MAX_RESPONSE,
            })
            .await
            .map_err(ApiError::from)?;
        self.current(epoch)?;
        if r.status == 401 {
            self.vault.clear_if(&token);
            return Err(SupportError::GuestExpired);
        }
        if !(200..300).contains(&r.status) {
            return Err(ApiError::Status(r.status).into());
        }
        serde_json::from_slice(&r.body).map_err(|_| SupportError::InvalidResponse)
    }
    pub async fn conversation(&self) -> Result<Option<Ticket>, SupportError> {
        let v = self.call("/conversation", None).await?;
        normalize_ticket(&v["conversation"])
    }
    pub async fn send(&self, message: &str, category: &str) -> Result<Ticket, SupportError> {
        let message = message.trim();
        if message.is_empty()
            || message.chars().count() > 4000
            || !matches!(
                category,
                "connection" | "payment" | "devices" | "account" | "other"
            )
        {
            return Err(SupportError::Message);
        }
        normalize_ticket(
            &self
                .call(
                    "/messages",
                    Some(json!({"message":message,"category":category})),
                )
                .await?,
        )?
        .ok_or(SupportError::InvalidResponse)
    }
    pub async fn close(&self) -> Result<(), SupportError> {
        self.call("/conversation/close", Some(json!({}))).await?;
        Ok(())
    }
}
pub fn normalize_ticket(v: &Value) -> Result<Option<Ticket>, SupportError> {
    if v.is_null() {
        return Ok(None);
    }
    let id = v["id"]
        .as_u64()
        .filter(|n| *n > 0)
        .ok_or(SupportError::InvalidResponse)?;
    let trim = |v: &Value, n: usize| v.as_str().unwrap_or("").chars().take(n).collect::<String>();
    let mut messages = BTreeMap::new();
    if let Some(rows) = v["messages"].as_array() {
        for m in rows.iter().rev().take(1000).rev() {
            if let Some(id) = m["id"].as_u64().filter(|n| *n > 0) {
                messages.insert(
                    id,
                    ChatMessage {
                        id,
                        sender: trim(&m["sender"], 40),
                        body: trim(&m["body"], 4000),
                        created_at: trim(&m["created_at"], 80),
                    },
                );
            }
        }
    }
    Ok(Some(Ticket {
        id,
        status: trim(&v["status"], 40),
        category: trim(&v["category"], 40),
        messages: messages.into_values().collect(),
    }))
}
