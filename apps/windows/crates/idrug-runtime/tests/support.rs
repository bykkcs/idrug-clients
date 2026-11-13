use idrug_runtime::{api::Api, http::*, session::Session, support::*};
use serde_json::{json, Value};
use std::{
    collections::VecDeque,
    sync::{Arc, Mutex},
};
use zeroize::Zeroizing;

struct Fake {
    responses: Mutex<VecDeque<(u16, Value)>>,
    paths: Mutex<Vec<String>>,
}
impl Transport for Fake {
    fn execute(&self, r: Request) -> Reply<'_> {
        Box::pin(async move {
            self.paths.lock().unwrap().push(r.url.path().into());
            let (status, value) = self
                .responses
                .lock()
                .unwrap()
                .pop_front()
                .expect("unexpected support request");
            Ok(Response {
                status,
                content_type: "application/json".into(),
                body: serde_json::to_vec(&value).unwrap(),
            })
        })
    }
}
struct Vault {
    enabled: bool,
    token: Mutex<Option<String>>,
}
impl GuestVault for Vault {
    fn available(&self) -> bool {
        self.enabled
    }
    fn get(&self) -> Option<Zeroizing<String>> {
        self.token.lock().unwrap().clone().map(Zeroizing::new)
    }
    fn put(&self, t: &str) -> Result<(), SupportError> {
        *self.token.lock().unwrap() = Some(t.into());
        Ok(())
    }
    fn clear_if(&self, t: &str) {
        let mut current = self.token.lock().unwrap();
        if current.as_deref() == Some(t) {
            *current = None;
        }
    }
}
fn client(enabled: bool, rows: Vec<(u16, Value)>) -> (SupportClient, Arc<Fake>, Arc<Vault>) {
    let session = Session::default();
    let f = Arc::new(Fake {
        responses: Mutex::new(rows.into()),
        paths: Mutex::new(vec![]),
    });
    let vault = Arc::new(Vault {
        enabled,
        token: Mutex::new(None),
    });
    (
        SupportClient::new(
            Api::new(session.clone(), f.clone()),
            session,
            f.clone(),
            vault.clone(),
        ),
        f,
        vault,
    )
}
fn guest() -> Value {
    json!({"guest_id":"guest-abcdefghijklmnopqrst","token":"fake-guest-token"})
}
#[tokio::test]
async fn guest_is_never_created_without_secure_storage() {
    let (c, f, _) = client(false, vec![]);
    assert!(matches!(c.conversation().await, Err(SupportError::Storage)));
    assert!(f.paths.lock().unwrap().is_empty());
}
#[tokio::test]
async fn guest_is_reused_and_not_created_for_each_poll() {
    let (c, f, _) = client(
        true,
        vec![
            (200, guest()),
            (200, json!({"conversation":null})),
            (200, json!({"conversation":null})),
        ],
    );
    assert!(c.conversation().await.unwrap().is_none());
    assert!(c.conversation().await.unwrap().is_none());
    assert_eq!(
        f.paths
            .lock()
            .unwrap()
            .iter()
            .filter(|p| p.ends_with("guest-session"))
            .count(),
        1
    );
}
#[tokio::test]
async fn rejected_guest_is_cleared_without_replaying_message() {
    let (c, f, vault) = client(
        true,
        vec![(200, guest()), (401, json!({"detail":"expired"}))],
    );
    assert!(matches!(
        c.send("hello", "connection").await,
        Err(SupportError::GuestExpired)
    ));
    assert!(vault.get().is_none());
    assert_eq!(
        f.paths
            .lock()
            .unwrap()
            .iter()
            .filter(|p| p.ends_with("messages"))
            .count(),
        1
    );
}
#[tokio::test]
async fn invalid_messages_do_not_reach_network() {
    let (c, f, _) = client(true, vec![]);
    assert!(c.send("  ", "other").await.is_err());
    assert!(c.send("hello", "unknown").await.is_err());
    assert!(c.send(&"a".repeat(4001), "other").await.is_err());
    assert!(f.paths.lock().unwrap().is_empty());
}
#[test]
fn ticket_messages_are_bounded_ordered_and_deduplicated() {
    let t=normalize_ticket(&json!({"id":21,"messages":[{"id":2,"body":"old"},{"id":1,"body":"first"},{"id":2,"body":"latest"}]})).unwrap().unwrap();
    assert_eq!(t.messages.len(), 2);
    assert_eq!(t.messages[0].id, 1);
    assert_eq!(t.messages[1].body, "latest");
}
#[test]
fn public_profile_excludes_secret_fields_and_nested_objects() {
    let raw = json!({"jwt":"hidden-jwt","subscriptionUrl":"https://example.com/secret","user":{"id":7,"first_name":{"password":"hidden-password"},"private_token":"hidden-token"},"subscription":{"status":"active","url":"hidden-url"},"prices":{"1":199,"bad":"hidden-price"}});
    let public = idrug_runtime::public_profile::public_profile(&raw).to_string();
    for secret in [
        "hidden-jwt",
        "hidden-password",
        "hidden-token",
        "hidden-url",
        "hidden-price",
        "/secret",
    ] {
        assert!(!public.contains(secret));
    }
}
