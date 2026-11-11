use idrug_runtime::{
    api::{Api, ApiError},
    http::*,
    payment::*,
    session::Session,
};
use serde_json::{json, Value};
use std::{
    collections::VecDeque,
    sync::{Arc, Mutex},
};

enum Step {
    Reply(u16, Value),
    Html401,
    Network,
    ChangeAccount(Session),
}
type RecordedCall = (String, Method, Option<Vec<u8>>);
struct Fake {
    steps: Mutex<VecDeque<Step>>,
    calls: Mutex<Vec<RecordedCall>>,
}
impl Fake {
    fn new(steps: Vec<Step>) -> Arc<Self> {
        Arc::new(Self {
            steps: Mutex::new(steps.into()),
            calls: Mutex::new(vec![]),
        })
    }
}
impl Transport for Fake {
    fn execute(&self, r: Request) -> Reply<'_> {
        Box::pin(async move {
            self.calls
                .lock()
                .unwrap()
                .push((r.url.path().into(), r.method, r.body));
            match self
                .steps
                .lock()
                .unwrap()
                .pop_front()
                .expect("unexpected request")
            {
                Step::Network => Err(HttpError::Network),
                Step::Html401 => Ok(Response {
                    status: 401,
                    content_type: "text/html".into(),
                    body: b"upstream failure".to_vec(),
                }),
                Step::Reply(status, value) => Ok(Response {
                    status,
                    content_type: "application/json".into(),
                    body: serde_json::to_vec(&value).unwrap(),
                }),
                Step::ChangeAccount(s) => {
                    s.login("other".into(), "other-token".into()).unwrap();
                    Ok(Response {
                        status: 200,
                        content_type: "application/json".into(),
                        body: b"{}".to_vec(),
                    })
                }
            }
        })
    }
}
fn session() -> Session {
    let s = Session::default();
    s.login("u1".into(), "fixture-token".into()).unwrap();
    s
}

#[tokio::test(start_paused = true)]
async fn retry_reads_only_after_transport_error() {
    let f = Fake::new(vec![Step::Network, Step::Reply(200, json!({"devices":[]}))]);
    let api = Api::new(session(), f.clone());
    api.devices().await.unwrap();
    assert_eq!(f.calls.lock().unwrap().len(), 2);
}
#[tokio::test(start_paused = true)]
async fn mutation_is_never_replayed() {
    let f = Fake::new(vec![Step::Network]);
    let api = Api::new(session(), f.clone());
    assert_eq!(
        api.invite_family().await.unwrap_err(),
        ApiError::Transport(HttpError::Network)
    );
    assert_eq!(f.calls.lock().unwrap().len(), 1);
}
#[tokio::test(start_paused = true)]
async fn stale_account_response_is_rejected() {
    let session = session();
    let f = Fake::new(vec![Step::ChangeAccount(session.clone())]);
    let api = Api::new(session, f);
    assert_eq!(api.devices().await.unwrap_err(), ApiError::Stale);
}
#[tokio::test(start_paused = true)]
async fn feature_401_cannot_alone_log_out() {
    let s = session();
    let f = Fake::new(vec![
        Step::Reply(401, json!({"detail":"upstream"})),
        Step::Html401,
    ]);
    let api = Api::new(s.clone(), f);
    assert_eq!(
        api.devices().await.unwrap_err(),
        ApiError::IdentityUnavailable
    );
    assert!(s.snapshot().is_some());
}
#[tokio::test(start_paused = true)]
async fn repeated_identity_401_revokes_the_matching_account() {
    let s = session();
    let f = Fake::new(vec![
        Step::Reply(401, json!({})),
        Step::Reply(401, json!({"detail":"expired"})),
        Step::Reply(401, json!({"detail":"expired"})),
    ]);
    let api = Api::new(s.clone(), f);
    assert_eq!(api.devices().await.unwrap_err(), ApiError::Expired);
    assert!(s.snapshot().is_none());
}
#[tokio::test(start_paused = true)]
async fn revalidated_read_retries_but_mutation_does_not() {
    let f = Fake::new(vec![
        Step::Reply(401, json!({})),
        Step::Reply(200, json!({"user":{"id":"u1"}})),
        Step::Reply(200, json!({"devices":[]})),
    ]);
    Api::new(session(), f.clone()).devices().await.unwrap();
    assert_eq!(f.calls.lock().unwrap().len(), 3);
    let f = Fake::new(vec![
        Step::Reply(401, json!({})),
        Step::Reply(200, json!({"user":{"id":"u1"}})),
    ]);
    assert!(Api::new(session(), f.clone())
        .invite_family()
        .await
        .is_err());
    assert_eq!(f.calls.lock().unwrap().len(), 2);
}
#[tokio::test(start_paused = true)]
async fn unknown_identity_does_not_validate_current_account() {
    let f = Fake::new(vec![
        Step::Reply(401, json!({})),
        Step::Reply(200, json!({"user":{"id":"wrong-user"}})),
    ]);
    assert_eq!(
        Api::new(session(), f).devices().await.unwrap_err(),
        ApiError::IdentityUnavailable
    );
}
#[tokio::test(start_paused = true)]
async fn invalid_device_is_rejected_before_network() {
    let f = Fake::new(vec![]);
    let api = Api::new(session(), f.clone());
    for id in [
        "../../users",
        "dev_short",
        "dev_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/",
    ] {
        assert_eq!(
            api.delete_device(id).await.unwrap_err(),
            ApiError::InvalidInput
        );
    }
    assert!(f.calls.lock().unwrap().is_empty());
}
#[tokio::test(start_paused = true)]
async fn payment_uses_existing_contract_and_only_trusted_provider() {
    let f = Fake::new(vec![Step::Reply(
        200,
        json!({"payment_url":"https://checkout.mulenpay.com/fixture","payment_id":"p1"}),
    )]);
    let payment = Api::new(session(), f.clone())
        .create_payment(1, "test_123", &json!({"prices":{"1":199}}))
        .await
        .unwrap();
    assert_eq!(
        payment.trusted_url().host_str(),
        Some("checkout.mulenpay.com")
    );
    let calls = f.calls.lock().unwrap();
    assert_eq!(calls[0].0, "/api/pay");
    let form = String::from_utf8(calls[0].2.clone().unwrap()).unwrap();
    assert!(form.contains("source=windows"));
    assert!(form.contains("promo_code=TEST_123"));
}
#[test]
fn payment_url_validation_rejects_redirect_and_credentials() {
    for url in [
        "http://mulenpay.com/a",
        "https://mulenpay.com.evil.test/a",
        "https://evil.test/mulenpay.com",
        "https://name@mulenpay.com/a",
        "https://mulenpay.com:8443/a",
    ] {
        assert!(trusted_payment_url(url).is_err());
    }
    assert!(trusted_payment_url("https://mulenpay.com/pay").is_ok());
}
#[test]
fn promo_accepts_original_alphabet_but_not_injection() {
    assert_eq!(promo_code("  привет_2026 ").unwrap(), "ПРИВЕТ_2026");
    for code in ["a", "_ABC", "A&B", "A/B", "🙂🙂🙂"] {
        assert!(promo_code(code).is_err());
    }
}
