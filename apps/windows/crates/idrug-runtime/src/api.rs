use crate::{
    http::{HttpError, Method, Request, Response, Transport, MAX_RESPONSE},
    session::{Identity, Session},
};
use serde_json::{json, Value};
use std::{collections::BTreeMap, sync::Arc, time::Duration};
use thiserror::Error;
use url::Url;

#[derive(Debug, Error, PartialEq, Eq)]
pub enum ApiError {
    #[error("Сначала войдите в аккаунт")]
    LoginRequired,
    #[error("Аккаунт изменился. Обновите экран.")]
    Stale,
    #[error("Сессия истекла. Войдите снова.")]
    Expired,
    #[error("Не удалось подтвердить доступ. Аккаунт сохранён; повторите попытку.")]
    IdentityUnavailable,
    #[error("Сервер ответил {0}")]
    Status(u16),
    #[error("Сервер вернул некорректный ответ")]
    InvalidResponse,
    #[error("Некорректные параметры запроса")]
    InvalidInput,
    #[error(transparent)]
    Transport(#[from] HttpError),
}

struct RawOptions<'a> {
    limit: usize,
    extra_headers: Option<&'a BTreeMap<String, String>>,
}

#[derive(Clone)]
pub struct Api {
    pub(crate) session: Session,
    transport: Arc<dyn Transport>,
    identity_gate: Arc<tokio::sync::Mutex<()>>,
    default_headers: Arc<std::sync::RwLock<BTreeMap<String, String>>>,
}
impl Api {
    pub fn new(session: Session, transport: Arc<dyn Transport>) -> Self {
        Self {
            session,
            transport,
            identity_gate: Arc::new(tokio::sync::Mutex::new(())),
            default_headers: Arc::new(std::sync::RwLock::new(BTreeMap::new())),
        }
    }
    pub fn set_default_headers(&self, headers: BTreeMap<String, String>) {
        if let Ok(mut lock) = self.default_headers.write() {
            *lock = headers;
        }
    }
    async fn raw(
        &self,
        path: &str,
        method: Method,
        body: Option<Vec<u8>>,
        content_type: &str,
        identity: &Identity,
        options: RawOptions<'_>,
    ) -> Result<Response, HttpError> {
        if !path.starts_with('/') || path.starts_with("//") {
            return Err(HttpError::InvalidUrl);
        }
        let url =
            Url::parse(&format!("https://idrug.pw{path}")).map_err(|_| HttpError::InvalidUrl)?;
        let mut headers = BTreeMap::from([
            (
                "Authorization".into(),
                format!("Bearer {}", identity.token()),
            ),
            ("Cache-Control".into(), "no-store".into()),
        ]);
        if let Ok(defaults) = self.default_headers.read() {
            for (k, v) in defaults.iter() {
                headers.insert(k.clone(), v.clone());
            }
        }
        if let Some(extra) = options.extra_headers {
            for (k, v) in extra.iter() {
                headers.insert(k.clone(), v.clone());
            }
        }
        if body.is_some() {
            headers.insert("Content-Type".into(), content_type.into());
        }
        self.transport
            .execute(Request {
                url,
                method,
                headers,
                body,
                timeout: Duration::from_secs(20),
                limit: options.limit,
            })
            .await
    }
    pub async fn json(
        &self,
        path: &str,
        method: Method,
        body: Option<Value>,
    ) -> Result<Value, ApiError> {
        self.call_with_headers(
            path,
            method,
            body.map(|v| serde_json::to_vec(&v).expect("JSON value")),
            "application/json",
            None,
        )
        .await
    }
    pub async fn json_with_headers(
        &self,
        path: &str,
        method: Method,
        body: Option<Value>,
        headers: &BTreeMap<String, String>,
    ) -> Result<Value, ApiError> {
        self.call_with_headers(
            path,
            method,
            body.map(|v| serde_json::to_vec(&v).expect("JSON value")),
            "application/json",
            Some(headers),
        )
        .await
    }
    pub async fn call(
        &self,
        path: &str,
        method: Method,
        body: Option<Vec<u8>>,
        content_type: &str,
    ) -> Result<Value, ApiError> {
        self.call_with_headers(path, method, body, content_type, None)
            .await
    }
    pub async fn call_with_headers(
        &self,
        path: &str,
        method: Method,
        body: Option<Vec<u8>>,
        content_type: &str,
        extra_headers: Option<&BTreeMap<String, String>>,
    ) -> Result<Value, ApiError> {
        let identity = self.session.snapshot().ok_or(ApiError::LoginRequired)?;
        let attempts = if method.safe() { 2 } else { 1 };
        for attempt in 0..attempts {
            if !self.session.current(&identity) {
                return Err(ApiError::Stale);
            }
            let response = self
                .raw(
                    path,
                    method,
                    body.clone(),
                    content_type,
                    &identity,
                    RawOptions {
                        limit: MAX_RESPONSE,
                        extra_headers,
                    },
                )
                .await;
            if !self.session.current(&identity) {
                return Err(ApiError::Stale);
            }
            let response = match response {
                Err(HttpError::Network) if attempt + 1 < attempts => {
                    tokio::time::sleep(Duration::from_millis(350)).await;
                    continue;
                }
                other => other?,
            };
            if response.status == 401 {
                match self.validate_identity(&identity).await? {
                    Validation::Valid if attempt + 1 < attempts => {
                        tokio::time::sleep(Duration::from_millis(350)).await;
                        continue;
                    }
                    Validation::Valid | Validation::Unavailable => {
                        return Err(ApiError::IdentityUnavailable)
                    }
                    Validation::Expired => return Err(ApiError::Expired),
                }
            }
            if !(200..300).contains(&response.status) {
                return Err(ApiError::Status(response.status));
            }
            if response.body.is_empty() {
                return Ok(Value::Null);
            }
            return serde_json::from_slice(&response.body).map_err(|_| ApiError::InvalidResponse);
        }
        Err(ApiError::Transport(HttpError::Network))
    }
    async fn validate_identity(&self, identity: &Identity) -> Result<Validation, ApiError> {
        let _gate = self.identity_gate.lock().await;
        if !self.session.current(identity) {
            return Err(ApiError::Stale);
        }
        for attempt in 0..2 {
            let response = self
                .raw(
                    "/api/v1/me",
                    Method::Get,
                    None,
                    "",
                    identity,
                    RawOptions {
                        limit: 64 * 1024,
                        extra_headers: None,
                    },
                )
                .await;
            if !self.session.current(identity) {
                return Err(ApiError::Stale);
            }
            let Ok(response) = response else {
                return Ok(Validation::Unavailable);
            };
            if !response
                .content_type
                .to_ascii_lowercase()
                .contains("application/json")
            {
                return Ok(Validation::Unavailable);
            }
            let Ok(value) = serde_json::from_slice::<Value>(&response.body) else {
                return Ok(Validation::Unavailable);
            };
            let user = crate::public_profile::identity(&value);
            if (200..300).contains(&response.status) && user.as_deref() == Some(&identity.user_id) {
                return Ok(Validation::Valid);
            }
            if response.status != 401 || value.get("detail").is_none() {
                return Ok(Validation::Unavailable);
            }
            if attempt == 0 {
                tokio::time::sleep(Duration::from_millis(350)).await;
            }
        }
        if !self.session.expire_if_current(identity) {
            return Err(ApiError::Stale);
        }
        Ok(Validation::Expired)
    }
    pub async fn profile(&self) -> Result<Value, ApiError> {
        self.json("/api/v1/me", Method::Get, None).await
    }
    pub async fn devices(&self) -> Result<Value, ApiError> {
        self.json("/api/v1/me/devices", Method::Get, None).await
    }
    pub async fn delete_device(&self, id: &str) -> Result<Value, ApiError> {
        if id.len() != 36
            || !id.starts_with("dev_")
            || !id[4..]
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b"_-".contains(&b))
        {
            return Err(ApiError::InvalidInput);
        }
        self.json(&format!("/api/v1/me/devices/{id}"), Method::Delete, None)
            .await
    }
    pub async fn family(&self) -> Result<Value, ApiError> {
        self.json("/api/v1/family", Method::Get, None).await
    }
    pub async fn invite_family(&self) -> Result<Value, ApiError> {
        self.json("/api/v1/family/invites", Method::Post, Some(json!({})))
            .await
    }
    pub async fn remove_family(&self, id: &str) -> Result<Value, ApiError> {
        if id.is_empty() || id.len() > 256 {
            return Err(ApiError::InvalidInput);
        }
        let encoded = url::form_urlencoded::byte_serialize(id.as_bytes()).collect::<String>();
        self.json(
            &format!("/api/v1/family/members/{encoded}"),
            Method::Delete,
            None,
        )
        .await
    }
    pub async fn leave_family(&self) -> Result<Value, ApiError> {
        self.json("/api/v1/family/leave", Method::Post, Some(json!({})))
            .await
    }
    pub async fn referrals(&self) -> Result<Value, ApiError> {
        self.json("/api/v1/referrals", Method::Get, None).await
    }
}
enum Validation {
    Valid,
    Unavailable,
    Expired,
}

pub struct VerifiedLogin {
    pub(crate) identity: Identity,
    pub(crate) profile: Value,
    pub(crate) expected_epoch: u64,
}
pub struct VerifiedRenewal {
    identity: Identity,
    token: zeroize::Zeroizing<String>,
}
pub const ACCOUNT_OWNED_KEYS: &[&str] = &[
    "jwt",
    "userId",
    "profile",
    "subscriptionUrl",
    "configsRaw",
    "selectedVlessRaw",
    "vlessRaw",
    "vlessProfile",
    "awgConfig",
    "subscriptionUpdatedAt",
    "selectedConfigKey",
];
impl VerifiedLogin {
    pub fn public_profile(&self) -> Value {
        crate::public_profile::public_profile(&self.profile)
    }
}
impl Api {
    pub async fn verify_login(
        &self,
        grant: crate::auth::AuthGrant,
    ) -> Result<VerifiedLogin, ApiError> {
        let expected_epoch = self.session.epoch();
        let (id, token) = grant.into_credentials();
        let pending = Session::default();
        pending
            .login(id, token.to_string())
            .map_err(|_| ApiError::InvalidInput)?;
        let identity = pending.snapshot().expect("new pending identity");
        let response = self
            .raw(
                "/api/v1/me",
                Method::Get,
                None,
                "",
                &identity,
                RawOptions {
                    limit: MAX_RESPONSE,
                    extra_headers: None,
                },
            )
            .await?;
        if self.session.epoch() != expected_epoch {
            return Err(ApiError::Stale);
        }
        if response.status != 200 {
            return Err(ApiError::Status(response.status));
        }
        let profile: Value =
            serde_json::from_slice(&response.body).map_err(|_| ApiError::InvalidResponse)?;
        let id = crate::public_profile::identity(&profile);
        if id.as_deref() != Some(identity.user_id.as_str()) {
            return Err(ApiError::InvalidResponse);
        }
        Ok(VerifiedLogin {
            identity,
            profile,
            expected_epoch,
        })
    }
    /// Persist first, then publish the new account while holding the same epoch
    /// lock. Old responses never become the new user's state after this point.
    pub fn commit_login(
        &self,
        verified: VerifiedLogin,
        store: &mut crate::store::Store,
        selected_external: Option<&str>,
    ) -> Result<u64, ApiError> {
        let identity = verified.identity;
        let library = crate::library::Library::account_value(store, Some(&identity.user_id))
            .map_err(|_| ApiError::IdentityUnavailable)?;
        self.session
            .login_if_epoch(
                verified.expected_epoch,
                identity.user_id.clone(),
                identity.token().to_owned(),
                || {
                    store
                        .transaction(
                            BTreeMap::from([
                                ("jwt".into(), json!(identity.token())),
                                (crate::library::STORAGE_KEY.into(), library),
                                ("userId".into(), json!(identity.user_id)),
                                ("profile".into(), verified.profile),
                                (
                                    "selectedConfigKey".into(),
                                    json!(selected_external.unwrap_or("")),
                                ),
                            ]),
                            ACCOUNT_OWNED_KEYS,
                        )
                        .map_err(|_| ApiError::IdentityUnavailable)
                },
            )?
            .ok_or(ApiError::Stale)
    }
    pub async fn request_renewal(&self, now: u64) -> Result<Option<VerifiedRenewal>, ApiError> {
        let Some(identity) = self.session.snapshot() else {
            return Ok(None);
        };
        if !crate::session::should_renew(identity.token(), now) {
            return Ok(None);
        }
        let response = match self
            .raw(
                "/api/me",
                Method::Get,
                None,
                "",
                &identity,
                RawOptions {
                    limit: MAX_RESPONSE,
                    extra_headers: None,
                },
            )
            .await
        {
            Ok(r) if r.status == 200 => r,
            _ => return Ok(None),
        };
        if !self.session.current(&identity) {
            return Err(ApiError::Stale);
        }
        let Ok(value) = serde_json::from_slice::<Value>(&response.body) else {
            return Ok(None);
        };
        let id = crate::public_profile::identity(&value);
        if id.as_deref() != Some(identity.user_id.as_str()) {
            return Ok(None);
        }
        let token = value["jwt"].as_str().unwrap_or("");
        if !crate::session::valid_token(token)
            || crate::session::expiry(token) <= now.max(crate::session::expiry(identity.token()))
        {
            return Ok(None);
        }
        Ok(Some(VerifiedRenewal {
            identity,
            token: zeroize::Zeroizing::new(token.into()),
        }))
    }
    pub fn commit_renewal(
        &self,
        renewal: VerifiedRenewal,
        store: &mut crate::store::Store,
        now: u64,
    ) -> Result<bool, ApiError> {
        let token = renewal.token;
        self.session
            .renew_if_current_with(&renewal.identity, token.to_string(), now, || {
                store
                    .set_many(BTreeMap::from([("jwt".into(), json!(&*token))]))
                    .map_err(|_| ApiError::IdentityUnavailable)
            })
    }
}
