use idrug_runtime::{
    account::Account,
    api::ApiError,
    application::SENSITIVE_KEYS,
    auth::{AuthGrant, LoginFlow},
    connection::{Connection, CoreBundle},
    http::*,
    library::{Library, SourceKind},
    store::{Cipher, Store, StoreError},
};
use serde_json::{json, Value};
use std::{
    collections::{BTreeMap, VecDeque},
    path::PathBuf,
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc, Mutex,
    },
};
use zeroize::Zeroizing;
struct TestCipher(Arc<AtomicBool>);
impl Cipher for TestCipher {
    fn seal(&self, b: &[u8]) -> Result<Vec<u8>, StoreError> {
        if self.0.load(Ordering::SeqCst) {
            return Err(StoreError::Crypto);
        }
        Ok(b.iter().map(|b| b ^ 0xA5).collect())
    }
    fn open(&self, b: &[u8]) -> Result<Zeroizing<Vec<u8>>, StoreError> {
        Ok(Zeroizing::new(b.iter().map(|b| b ^ 0xA5).collect()))
    }
}
struct Fake(Mutex<VecDeque<Value>>);
impl Transport for Fake {
    fn execute(&self, _: Request) -> Reply<'_> {
        Box::pin(async move {
            let value = self
                .0
                .lock()
                .unwrap()
                .pop_front()
                .expect("unexpected request");
            Ok(Response {
                status: 200,
                content_type: "application/json".into(),
                body: serde_json::to_vec(&value).unwrap(),
            })
        })
    }
}
fn grant(user: &str, token: &str) -> AuthGrant {
    let mut flow = LoginFlow::new(17292).unwrap();
    let login = flow.browser_url();
    let target = login
        .query_pairs()
        .find(|(k, _)| k == "redirect")
        .unwrap()
        .1;
    let mut url = url::Url::parse(&target).unwrap();
    url.query_pairs_mut()
        .append_pair("jwt", token)
        .append_pair("id", user);
    flow.consume(&url).unwrap()
}
struct Fixture {
    root: PathBuf,
    store: Arc<Mutex<Store>>,
    account: Account,
    fail: Arc<AtomicBool>,
}
impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.root);
    }
}
fn fixture(responses: Vec<Value>) -> Fixture {
    let mut random = [0; 8];
    getrandom::fill(&mut random).unwrap();
    let root = std::env::temp_dir().join(format!(
        "idrug-account-test-{:x}",
        u64::from_ne_bytes(random)
    ));
    std::fs::create_dir_all(&root).unwrap();
    let fail = Arc::new(AtomicBool::new(false));
    let mut store = Store::load(
        root.join("state.json"),
        Arc::new(TestCipher(fail.clone())),
        SENSITIVE_KEYS.iter().map(|s| s.to_string()),
    )
    .unwrap();
    store
        .set_many(BTreeMap::from([
            ("jwt".into(), json!("old-token")),
            ("userId".into(), json!("old")),
            ("configsRaw".into(), json!(["old-config"])),
        ]))
        .unwrap();
    let store = Arc::new(Mutex::new(store));
    let connection = Connection::new(
        CoreBundle::new(root.clone()).unwrap(),
        root.join("sessions"),
    );
    let account = Account::new(
        connection,
        store.clone(),
        Arc::new(Fake(Mutex::new(responses.into()))),
    )
    .unwrap();
    Fixture {
        root,
        store,
        account,
        fail,
    }
}
#[tokio::test]
async fn login_persists_before_publication_and_preserves_external_sources() {
    let f = fixture(vec![json!({"user":{"id":"new","first_name":"New"}})]);
    let library = Library::new(f.store.clone()).unwrap();
    let config=br#"{"outbounds":[{"tag":"p","protocol":"socks","settings":{"servers":[{"address":"example.com","port":443}]}}]}"#;
    library.import("external", config).unwrap();
    library
        .add_source(
            "official",
            SourceKind::Official,
            Some("https://example.com/old".into()),
            Some("old".into()),
            config,
        )
        .unwrap();
    f.account.accept(grant("new", "new-token")).await.unwrap();
    assert_eq!(f.account.user_id().unwrap(), "new");
    let s = f.store.lock().unwrap();
    assert_eq!(s.get("jwt"), Some(json!("new-token")));
    assert_eq!(s.get("configsRaw"), None);
    drop(s);
    assert_eq!(library.entries().unwrap().len(), 1);
    assert_eq!(library.entries().unwrap()[0].source_name, "external");
}
#[tokio::test]
async fn failed_durable_login_keeps_the_old_identity() {
    let f = fixture(vec![json!({"user":{"id":"new"}})]);
    f.fail.store(true, Ordering::SeqCst);
    assert_eq!(
        f.account
            .accept(grant("new", "new-token"))
            .await
            .unwrap_err(),
        ApiError::IdentityUnavailable
    );
    assert_eq!(f.account.user_id().unwrap(), "old");
    assert_eq!(f.store.lock().unwrap().get("jwt"), Some(json!("old-token")));
}
#[tokio::test]
async fn logout_commits_then_restart_stays_logged_out() {
    let f = fixture(vec![]);
    f.account.logout().await.unwrap();
    assert!(!f.account.signed_in());
    let restored = Store::load(
        f.root.join("state.json"),
        Arc::new(TestCipher(f.fail.clone())),
        SENSITIVE_KEYS.iter().map(|s| s.to_string()),
    )
    .unwrap();
    assert!(restored.get("jwt").is_none());
    assert!(restored.get("configsRaw").is_none());
}
#[tokio::test]
async fn wrong_server_identity_never_replaces_current_account() {
    let f = fixture(vec![json!({"user":{"id":"someone-else"}})]);
    assert_eq!(
        f.account
            .accept(grant("new", "new-token"))
            .await
            .unwrap_err(),
        ApiError::InvalidResponse
    );
    assert_eq!(f.account.user_id().unwrap(), "old");
}

#[tokio::test]
async fn deployed_profile_dto_uses_canonical_telegram_id_not_database_row_id() {
    let f = fixture(vec![
        json!({"user":{"telegram_id":"new","id":999,"first_name":"Synthetic"}}),
    ]);
    f.account.accept(grant("new", "new-token")).await.unwrap();
    assert_eq!(f.account.user_id().as_deref(), Some("new"));
    assert_eq!(f.account.public_profile()["user"]["id"], "new");
}

#[tokio::test]
async fn gaming_entitlement_uses_separate_profile_and_explicit_revocation_wins() {
    use base64::Engine;
    use idrug_core::subscription::Profile;
    let f = fixture(vec![]);
    let key = base64::engine::general_purpose::STANDARD.encode([1u8; 32]);
    let ini=format!("[Interface]\nPrivateKey = {key}\nAddress = 10.66.0.2/32\nDNS = 1.1.1.1\nJc = 4\n[Peer]\nPublicKey = {key}\nAllowedIPs = 0.0.0.0/0, ::/0\nEndpoint = vpn.example.com:443\nPersistentKeepalive = 25");
    f.store
        .lock()
        .unwrap()
        .set_many(BTreeMap::from([
            ("profile".into(), json!({"gaming_profile":ini})),
            ("awgConfig".into(), json!(ini)),
        ]))
        .unwrap();
    assert!(matches!(
        f.account.gaming_profile().unwrap(),
        Profile::Awg(_)
    ));
    f.store
        .lock()
        .unwrap()
        .set_many(BTreeMap::from([(
            "profile".into(),
            json!({"gaming_profile":""}),
        )]))
        .unwrap();
    assert!(f.account.gaming_profile().is_err());
    f.store
        .lock()
        .unwrap()
        .set_many(BTreeMap::from([("profile".into(), json!({}))]))
        .unwrap();
    assert!(matches!(
        f.account.gaming_profile().unwrap(),
        Profile::Awg(_)
    ));
    f.account.logout().await.unwrap();
    assert!(f.account.gaming_profile().is_err());
}
