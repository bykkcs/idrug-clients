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
        Ok(Self {
            api: Api::new(session, transport),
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
        Self::parse_gaming(&profile)
    }
    fn parse_gaming(profile: &Value) -> Result<idrug_core::subscription::Profile, ApiError> {
        let raw = profile
            .get("gaming_profile")
            .ok_or(ApiError::InvalidResponse)?;
        let bytes = match raw.as_str() {
            Some(text) => text.as_bytes().to_vec(),
            None => serde_json::to_vec(raw).map_err(|_| ApiError::InvalidResponse)?,
        };
        let batch =
            idrug_core::config::import_json(&bytes).map_err(|_| ApiError::InvalidResponse)?;
        let [gaming] = batch.profiles.as_slice() else {
            return Err(ApiError::InvalidResponse);
        };
        let outbound = gaming
            .backend_document()
            .pointer("/outbounds/0")
            .ok_or(ApiError::InvalidResponse)?;
        if !batch.issues.is_empty()
            || outbound["protocol"] != "hysteria"
            || outbound["settings"]["version"] != 2
            || outbound["streamSettings"]["network"] != "hysteria"
            || outbound["streamSettings"]["security"] != "tls"
            || outbound.pointer("/streamSettings/tlsSettings/allowInsecure")
                == Some(&Value::Bool(true))
        {
            return Err(ApiError::InvalidResponse);
        }
        Ok(idrug_core::subscription::Profile::Json(gaming.clone()))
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
        let result = self.api.json(path, method, body).await;
        if matches!(result, Err(ApiError::Expired)) {
            self.logout().await?;
        }
        result
    }
    async fn desktop_account(&self) -> Result<Value, ApiError> {
        let identity = self.api.session.snapshot().ok_or(ApiError::LoginRequired)?;
        let headers = self.device_headers()?;
        let profile = self
            .request(
                "/api/v1/desktop/me",
                Method::Post,
                Some(json!({"device_id": headers.get("X-iDRUG-Device-ID")})),
            )
            .await?;
        let actual = crate::public_profile::identity(&profile);
        if actual.as_deref() != Some(&identity.user_id) {
            return Err(ApiError::InvalidResponse);
        }
        Ok(profile)
    }
    pub async fn fresh_gaming_profile(
        &self,
    ) -> Result<idrug_core::subscription::Profile, ApiError> {
        Self::parse_gaming(&self.desktop_account().await?)
    }
    pub async fn refresh(&self) -> Result<Value, ApiError> {
        let identity = self.api.session.snapshot().ok_or(ApiError::LoginRequired)?;
        let profile = self.desktop_account().await?;
        if crate::public_profile::identity(&profile).as_deref() != Some(&identity.user_id) {
            return Err(ApiError::Stale);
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
        if !subscription.is_empty() {
            // Capture the source before the network round trip. A second
            // refresh or logout must invalidate this publication, not a click.
            let ticket = self
                .library
                .sources()
                .map_err(|_| ApiError::IdentityUnavailable)?
                .into_iter()
                .find(|s| s.kind == SourceKind::Official)
                .map(|s| self.library.begin_refresh(&s.id))
                .transpose()
                .map_err(|_| ApiError::Stale)?;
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
            if let Some(ticket) = ticket {
                self.library
                    .commit_official_refresh(ticket, &identity.user_id, subscription, &bytes)
                    .map_err(|e| match e {
                        crate::library::LibraryError::Stale => ApiError::Stale,
                        _ => ApiError::InvalidResponse,
                    })?;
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
    pub fn device_headers(&self) -> Result<BTreeMap<String, String>, ApiError> {
        let s = self
            .store
            .lock()
            .map_err(|_| ApiError::IdentityUnavailable)?;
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
            (
                "X-iDrug-Capabilities".into(),
                "full-profiles-v1,pc-game-hy2-v1".into(),
            ),
            ("X-Ver-OS".into(), "10/11".into()),
            ("X-Device-Model".into(), "Windows PC".into()),
        ]))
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
                    let mut bytes = vec![];
                    let mut b = [0; 2048];
                    while bytes.len() <= 32768 {
                        let n = socket
                            .read(&mut b)
                            .await
                            .map_err(|_| ApiError::InvalidResponse)?;
                        if n == 0 {
                            break;
                        }
                        bytes.extend_from_slice(&b[..n]);
                        if bytes.ends_with(b"\r\n\r\n") {
                            break;
                        }
                    }
                    Ok::<_, ApiError>(bytes)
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
