//! Atomic account transitions around the actual Connection, Session and Store.
use crate::{
    api::{Api, ApiError, ACCOUNT_OWNED_KEYS},
    auth::{self, AuthGrant, LoginFlow},
    connection::Connection,
    http::{Method, Transport},
    library::{Library, SourceKind, STORAGE_KEY},
    session::Session,
    store::Store,
};
use serde_json::{json, Value};
use std::{
    collections::BTreeMap,
    sync::{
        atomic::{AtomicU64, Ordering},
        Arc, Mutex,
    },
    time::Duration,
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::TcpListener,
};

pub struct Account {
    api: Api,
    connection: Connection,
    store: Arc<Mutex<Store>>,
    library: Library,
    transitions: tokio::sync::Mutex<()>,
    generation: AtomicU64,
}
impl Account {
    pub fn new(
        connection: Connection,
        store: Arc<Mutex<Store>>,
        transport: Arc<dyn Transport>,
    ) -> Result<Self, ApiError> {
        let library = Library::new(store.clone()).map_err(|_| ApiError::IdentityUnavailable)?;
        let session = Session::default();
        {
            let s = store.lock().map_err(|_| ApiError::IdentityUnavailable)?;
            if let (Some(id), Some(token)) = (
                s.get("userId").and_then(|v| v.as_str().map(str::to_owned)),
                s.get("jwt").and_then(|v| v.as_str().map(str::to_owned)),
            ) {
                session
                    .login(id, token)
                    .map_err(|_| ApiError::InvalidResponse)?;
            }
        }
        let api = Api::new(session, transport);
        if let Ok(headers) = Self::read_device_headers(&store) {
            api.set_default_headers(headers);
        }
        Ok(Self {
            api,
            connection,
            store,
            library,
            transitions: tokio::sync::Mutex::new(()),
            generation: AtomicU64::new(0),
        })
    }
    pub fn api(&self) -> &Api {
        &self.api
    }
    pub fn library(&self) -> &Library {
        &self.library
    }
    pub fn public_profile(&self) -> Value {
        self.store
            .lock()
            .ok()
            .and_then(|s| s.get("profile"))
            .map(|p| crate::public_profile::public_profile(&p))
            .unwrap_or(Value::Null)
    }
    /// Gaming is a separate account entitlement, not part of the VLESS list.
    pub fn gaming_profile(&self) -> Result<idrug_core::subscription::Profile, ApiError> {
        if !self.signed_in() {
            return Err(ApiError::LoginRequired);
        }
        let store = self
            .store
            .lock()
            .map_err(|_| ApiError::IdentityUnavailable)?;
        let profile = store.get("profile").unwrap_or(Value::Null);
        let raw = profile
            .get("gaming_profile")
            .or_else(|| profile.get("awg_config"))
            .or_else(|| profile.pointer("/subscription/awg_config"));
        let text = if let Some(raw) = raw {
            raw.as_str().unwrap_or("").to_owned()
        } else {
            store
                .get("awgConfig")
                .and_then(|v| v.as_str().map(str::to_owned))
                .unwrap_or_default()
        };
        if text.trim().is_empty() {
            return Err(ApiError::InvalidResponse);
        }
        let mut batch = idrug_core::subscription::parse_subscription(text.as_bytes())
            .map_err(|_| ApiError::InvalidResponse)?;
        let profile = batch.profiles.pop().ok_or(ApiError::InvalidResponse)?;
        if !matches!(profile, idrug_core::subscription::Profile::Awg(_)) {
            return Err(ApiError::InvalidResponse);
        }
        Ok(profile)
    }
    pub fn user_id(&self) -> Option<String> {
        self.api.session.snapshot().map(|i| i.user_id)
    }
    pub fn signed_in(&self) -> bool {
        self.api.session.snapshot().is_some()
    }
    pub async fn accept(&self, grant: AuthGrant) -> Result<(), ApiError> {
        let intent = self.generation.fetch_add(1, Ordering::SeqCst) + 1;
        self.accept_at(grant, intent).await
    }
    async fn accept_at(&self, grant: AuthGrant, intent: u64) -> Result<(), ApiError> {
        let verified = self.api.verify_login(grant).await?;
        let _gate = self.transitions.lock().await;
        if self.generation.load(Ordering::SeqCst) != intent {
            return Err(ApiError::Stale);
        }
        self.connection
            .disconnect()
            .await
            .map_err(|_| ApiError::IdentityUnavailable)?;
        if self.generation.load(Ordering::SeqCst) != intent {
            return Err(ApiError::Stale);
        }
        let mut store = self
            .store
            .lock()
            .map_err(|_| ApiError::IdentityUnavailable)?;
        self.api.commit_login(verified, &mut store, None)?;
        Ok(())
    }
    pub async fn logout(&self) -> Result<(), ApiError> {
        self.generation.fetch_add(1, Ordering::SeqCst);
        let _gate = self.transitions.lock().await;
        self.connection
            .disconnect()
            .await
            .map_err(|_| ApiError::IdentityUnavailable)?;
        let expected = self.api.session.epoch();
        let mut store = self
            .store
            .lock()
            .map_err(|_| ApiError::IdentityUnavailable)?;
        let library =
            Library::account_value(&store, None).map_err(|_| ApiError::IdentityUnavailable)?;
        if !self.api.session.logout_if_epoch(expected, || {
            store
                .transaction(
                    BTreeMap::from([(STORAGE_KEY.into(), library)]),
                    ACCOUNT_OWNED_KEYS,
                )
                .map_err(|_| ApiError::IdentityUnavailable)
        })? {
            return Err(ApiError::Stale);
        }
        Ok(())
    }
    pub async fn request(
        &self,
        path: &str,
        method: Method,
        body: Option<Value>,
    ) -> Result<Value, ApiError> {
        if let Ok(headers) = self.device_headers() {
            self.api.set_default_headers(headers);
        }
        let result = self.api.json(path, method, body).await;
        if matches!(result, Err(ApiError::Expired)) {
            self.logout().await?;
        }
        result
    }
    pub async fn refresh(&self) -> Result<Value, ApiError> {
        if let Ok(headers) = self.device_headers() {
            self.api.set_default_headers(headers);
        }
        let identity = self.api.session.snapshot().ok_or(ApiError::LoginRequired)?;
        let (profile, subscription) = match self.request("/api/v1/me", Method::Get, None).await {
            Ok(profile) => {
                let actual = crate::public_profile::identity(&profile);
                if actual.as_deref() != Some(&identity.user_id) {
                    return Err(ApiError::InvalidResponse);
                }
                let raw_subscription = profile
                    .pointer("/subscription/subscription_url")
                    .and_then(Value::as_str)
                    .unwrap_or("");
                let subscription = if raw_subscription.is_empty() {
                    String::new()
                } else {
                    let mut url = crate::subscription_fetch::normalize(raw_subscription)?;
                    let pairs = url
                        .query_pairs()
                        .filter(|(k, _)| k != "format")
                        .map(|(k, v)| (k.into_owned(), v.into_owned()))
                        .collect::<Vec<_>>();
                    url.query_pairs_mut().clear().extend_pairs(pairs);
                    url.to_string()
                };
                {
                    let _gate = self.transitions.lock().await;
                    if !self.api.session.current(&identity) {
                        return Err(ApiError::Stale);
                    }
                    let mut s = self
                        .store
                        .lock()
                        .map_err(|_| ApiError::IdentityUnavailable)?;
                    s.set_many(BTreeMap::from([
                        ("profile".into(), profile.clone()),
                        ("subscriptionUrl".into(), json!(subscription)),
                    ]))
                    .map_err(|_| ApiError::IdentityUnavailable)?;
                }
                (profile, subscription)
            }
            Err(err @ (ApiError::Transport(_) | ApiError::Status(500..=599))) => {
                let (cached_profile, cached_sub) = {
                    let s = self
                        .store
                        .lock()
                        .map_err(|_| ApiError::IdentityUnavailable)?;
                    (
                        s.get("profile").unwrap_or(Value::Null),
                        s.get("subscriptionUrl")
                            .and_then(|v| v.as_str().map(str::to_owned))
                            .unwrap_or_default(),
                    )
                };
                if cached_sub.is_empty() {
                    return Err(err);
                }
                (cached_profile, cached_sub)
            }
            Err(err) => return Err(err),
        };
        if !subscription.is_empty() {
            let headers = self.device_headers()?;
            let bytes = match crate::subscription_fetch::fetch(&subscription, headers).await {
                Ok(b) => b,
                Err(crate::http::HttpError::DeviceLimit) => {
                    return Err(ApiError::Transport(crate::http::HttpError::DeviceLimit));
                }
                Err(e) => return Err(ApiError::Transport(e)),
            };
            let _gate = self.transitions.lock().await;
            if !self.api.session.current(&identity) {
                return Err(ApiError::Stale);
            }
            let sources = self
                .library
                .sources()
                .map_err(|_| ApiError::IdentityUnavailable)?;
            if let Some(s) = sources.iter().find(|s| s.kind == SourceKind::Official) {
                let ticket = self
                    .library
                    .begin_refresh(&s.id)
                    .map_err(|_| ApiError::IdentityUnavailable)?;
                if ticket.url() == subscription {
                    self.library
                        .commit_refresh(ticket, &bytes)
                        .map_err(|_| ApiError::InvalidResponse)?;
                } else {
                    self.library
                        .add_source(
                            "iDRUG",
                            SourceKind::Official,
                            Some(subscription),
                            Some(identity.user_id.clone()),
                            &bytes,
                        )
                        .map_err(|_| ApiError::InvalidResponse)?;
                    self.library
                        .remove_source(&s.id)
                        .map_err(|_| ApiError::IdentityUnavailable)?;
                }
            } else {
                self.library
                    .add_source(
                        "iDRUG",
                        SourceKind::Official,
                        Some(subscription),
                        Some(identity.user_id.clone()),
                        &bytes,
                    )
                    .map_err(|_| ApiError::InvalidResponse)?;
            }
        }
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap_or_default()
            .as_secs();
        if let Some(renewal) = self.api.request_renewal(now).await? {
            let _gate = self.transitions.lock().await;
            let mut s = self
                .store
                .lock()
                .map_err(|_| ApiError::IdentityUnavailable)?;
            self.api.commit_renewal(renewal, &mut s, now)?;
        }
        Ok(crate::public_profile::public_profile(&profile))
    }
    pub(crate) fn read_device_headers(
        store: &Arc<std::sync::Mutex<crate::store::Store>>,
    ) -> Result<BTreeMap<String, String>, ApiError> {
        let s = store.lock().map_err(|_| ApiError::IdentityUnavailable)?;
        let id = s
            .get("deviceId")
            .and_then(|v| v.as_str().map(str::to_owned))
            .ok_or(ApiError::InvalidInput)?;
        if !(16..=80).contains(&id.len())
            || !id
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b"_-".contains(&b))
        {
            return Err(ApiError::InvalidInput);
        }
        Ok(BTreeMap::from([
            ("X-Hwid".into(), id.clone()),
            ("X-iDRUG-Device-ID".into(), id),
            ("X-Device-OS".into(), "Windows".into()),
            (
                "User-Agent".into(),
                "iDrugConnections/0.1 (Windows PC)".into(),
            ),
            ("X-iDrug-Capabilities".into(), "full-profiles-v1".into()),
            ("X-Ver-OS".into(), "10/11".into()),
            ("X-Device-Model".into(), "Windows PC".into()),
        ]))
    }
    pub fn device_headers(&self) -> Result<BTreeMap<String, String>, ApiError> {
        Self::read_device_headers(&self.store)
    }
    pub async fn login(&self) -> Result<(), ApiError> {
        let intent = self.generation.fetch_add(1, Ordering::SeqCst) + 1;
        let listener = TcpListener::bind("127.0.0.1:0")
            .await
            .map_err(|_| ApiError::IdentityUnavailable)?;
        let port = listener
            .local_addr()
            .map_err(|_| ApiError::IdentityUnavailable)?
            .port();
        let mut flow = LoginFlow::new(port).map_err(|_| ApiError::IdentityUnavailable)?;
        crate::application::open_url(flow.browser_url().as_str())?;
        tokio::time::timeout(Duration::from_secs(600), async {
            loop {
                if self.generation.load(Ordering::SeqCst)!=intent{return Err(ApiError::Stale);}
                let accepted=tokio::select!{result=listener.accept()=>result,_=tokio::time::sleep(Duration::from_millis(500))=>continue};
                let (mut socket,_)=accepted.map_err(|_|ApiError::IdentityUnavailable)?;
                let request = tokio::time::timeout(Duration::from_secs(4), async {
                    read_callback(&mut socket).await
                })
                .await;
                let grant = request
                    .ok()
                    .and_then(Result::ok)
                    .and_then(|b| auth::callback_request(&b, port).ok())
                    .and_then(|u| flow.consume(&u).ok());
                if let Some(grant) = grant {
                    let result = if self.generation.load(Ordering::SeqCst) == intent {
                        self.accept_at(grant, intent).await
                    } else {
                        Err(ApiError::Stale)
                    };
                    let _ = socket
                        .write_all(&auth::callback_response(result.is_ok()))
                        .await;
                    return result;
                }
                let _ = socket.write_all(&auth::callback_response(false)).await;
                if self.generation.load(Ordering::SeqCst) != intent {
                    return Err(ApiError::Stale);
                }
            }
        })
        .await
        .map_err(|_| ApiError::IdentityUnavailable)?
    }
}

async fn read_callback<R: tokio::io::AsyncRead + Unpin>(
    socket: &mut R,
) -> Result<Vec<u8>, ApiError> {
    const LIMIT: usize = 32768;
    let mut bytes = Vec::new();
    let mut buffer = [0; 2048];
    while bytes.len() < LIMIT {
        let remaining = (LIMIT - bytes.len()).min(buffer.len());
        let count = socket
            .read(&mut buffer[..remaining])
            .await
            .map_err(|_| ApiError::InvalidResponse)?;
        if count == 0 {
            break;
        }
        bytes.extend_from_slice(&buffer[..count]);
        if bytes.ends_with(b"\r\n\r\n") {
            return Ok(bytes);
        }
    }
    Err(ApiError::InvalidResponse)
}
#[cfg(test)]
mod callback_read_tests {
    use super::*;
    #[tokio::test]
    async fn oversized_unterminated_callback_is_rejected_at_limit() {
        let payload = vec![b'x'; 40000];
        let mut input = payload.as_slice();
        assert!(matches!(
            read_callback(&mut input).await,
            Err(ApiError::InvalidResponse)
        ));
        assert_eq!(input.len(), 40000 - 32768);
    }
    #[tokio::test]
    async fn complete_callback_at_limit_is_accepted_and_eof_is_rejected() {
        let mut payload = vec![b'x'; 32764];
        payload.extend_from_slice(b"\r\n\r\n");
        assert_eq!(
            read_callback(&mut payload.as_slice()).await.unwrap().len(),
            32768
        );
        assert!(read_callback(&mut &b"GET /auth"[..]).await.is_err());
    }
}
