use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine};
use std::{
    fmt,
    sync::{Arc, RwLock},
};
use tokio::sync::watch;
use zeroize::Zeroizing;

#[derive(Clone)]
pub struct Identity {
    pub epoch: u64,
    pub user_id: String,
    token: Zeroizing<String>,
}
impl fmt::Debug for Identity {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Identity")
            .field("epoch", &self.epoch)
            .field("token", &"[redacted]")
            .finish()
    }
}
impl Identity {
    pub(crate) fn token(&self) -> &str {
        &self.token
    }
}

#[derive(Clone)]
pub struct Session {
    state: Arc<RwLock<State>>,
    changes: watch::Sender<u64>,
}
struct State {
    epoch: u64,
    identity: Option<Identity>,
}
impl Default for Session {
    fn default() -> Self {
        let (changes, _) = watch::channel(0);
        Self {
            state: Arc::new(RwLock::new(State {
                epoch: 0,
                identity: None,
            })),
            changes,
        }
    }
}
impl Session {
    pub fn login_if_epoch<E>(
        &self,
        expected: u64,
        user_id: String,
        token: String,
        persist: impl FnOnce() -> Result<(), E>,
    ) -> Result<Option<u64>, E> {
        let token = Zeroizing::new(token);
        let mut state = self.state.write().expect("session lock poisoned");
        if state.epoch != expected
            || !valid_token(&token)
            || user_id.is_empty()
            || user_id.len() > 256
        {
            return Ok(None);
        }
        persist()?;
        state.epoch = state.epoch.checked_add(1).expect("session epoch exhausted");
        state.identity = Some(Identity {
            epoch: state.epoch,
            user_id,
            token,
        });
        self.changes.send_replace(state.epoch);
        Ok(Some(state.epoch))
    }
    pub fn snapshot(&self) -> Option<Identity> {
        self.state
            .read()
            .expect("session lock poisoned")
            .identity
            .clone()
    }
    pub fn epoch(&self) -> u64 {
        self.state.read().expect("session lock poisoned").epoch
    }
    pub fn subscribe(&self) -> watch::Receiver<u64> {
        self.changes.subscribe()
    }
    pub fn current(&self, identity: &Identity) -> bool {
        self.state
            .read()
            .expect("session lock poisoned")
            .identity
            .as_ref()
            .is_some_and(|i| i.epoch == identity.epoch && i.token() == identity.token())
    }
    pub fn login(&self, user_id: String, token: String) -> Result<u64, &'static str> {
        if !valid_token(&token) || user_id.is_empty() || user_id.len() > 256 {
            return Err("Некорректные данные входа");
        }
        let mut state = self.state.write().expect("session lock poisoned");
        state.epoch = state.epoch.checked_add(1).expect("session epoch exhausted");
        state.identity = Some(Identity {
            epoch: state.epoch,
            user_id,
            token: Zeroizing::new(token),
        });
        self.changes.send_replace(state.epoch);
        Ok(state.epoch)
    }
    pub fn logout_if_epoch<E>(
        &self,
        expected: u64,
        persist: impl FnOnce() -> Result<(), E>,
    ) -> Result<bool, E> {
        let mut state = self.state.write().expect("session lock poisoned");
        if state.epoch != expected {
            return Ok(false);
        }
        persist()?;
        state.epoch = state.epoch.checked_add(1).expect("session epoch exhausted");
        state.identity = None;
        self.changes.send_replace(state.epoch);
        Ok(true)
    }
    pub fn logout(&self) {
        let mut state = self.state.write().expect("session lock poisoned");
        state.epoch = state.epoch.checked_add(1).expect("session epoch exhausted");
        state.identity = None;
        self.changes.send_replace(state.epoch);
    }
    pub fn expire_if_current(&self, identity: &Identity) -> bool {
        let mut state = self.state.write().expect("session lock poisoned");
        if !state
            .identity
            .as_ref()
            .is_some_and(|i| i.epoch == identity.epoch && i.token() == identity.token())
        {
            return false;
        }
        state.epoch = state.epoch.checked_add(1).expect("session epoch exhausted");
        state.identity = None;
        self.changes.send_replace(state.epoch);
        true
    }
    pub fn renew_if_current(&self, old: &Identity, token: String, now: u64) -> bool {
        self.renew_if_current_with(old, token, now, || Ok::<(), std::convert::Infallible>(()))
            .expect("infallible")
    }
    pub fn renew_if_current_with<E>(
        &self,
        old: &Identity,
        token: String,
        now: u64,
        persist: impl FnOnce() -> Result<(), E>,
    ) -> Result<bool, E> {
        if !valid_token(&token) || expiry(&token) <= now.max(expiry(old.token())) {
            return Ok(false);
        }
        let mut state = self.state.write().expect("session lock poisoned");
        if !state
            .identity
            .as_ref()
            .is_some_and(|i| i.epoch == old.epoch && i.token() == old.token())
        {
            return Ok(false);
        }
        persist()?;
        state.epoch = state.epoch.checked_add(1).expect("session epoch exhausted");
        state.identity = Some(Identity {
            epoch: state.epoch,
            user_id: old.user_id.clone(),
            token: Zeroizing::new(token),
        });
        self.changes.send_replace(state.epoch);
        Ok(true)
    }
}
pub fn valid_token(token: &str) -> bool {
    !token.is_empty()
        && token.len() <= 16384
        && token
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"._~-".contains(&b))
}
/// Unverified JWT claims are used ONLY to schedule renewal, never authorization.
pub fn expiry(token: &str) -> u64 {
    token
        .split('.')
        .nth(1)
        .and_then(|s| URL_SAFE_NO_PAD.decode(s).ok())
        .and_then(|b| serde_json::from_slice::<serde_json::Value>(&b).ok())
        .and_then(|v| v.get("exp").and_then(|v| v.as_u64()))
        .unwrap_or(0)
}
pub fn should_renew(token: &str, now: u64) -> bool {
    let exp = expiry(token);
    exp > 0 && exp.saturating_sub(now) <= 7 * 24 * 60 * 60
}
