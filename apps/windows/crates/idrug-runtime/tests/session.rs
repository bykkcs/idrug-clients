use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine};
use idrug_runtime::session::*;
fn token(exp: u64) -> String {
    format!(
        "header.{}.signature",
        URL_SAFE_NO_PAD.encode(format!("{{\"exp\":{exp}}}"))
    )
}
#[test]
fn logout_invalidates_old_work() {
    let s = Session::default();
    s.login("one".into(), token(1000)).unwrap();
    let old = s.snapshot().unwrap();
    s.logout();
    assert!(!s.current(&old));
    assert!(!s.expire_if_current(&old));
}
#[test]
fn old_expiry_cannot_clear_a_new_account() {
    let s = Session::default();
    s.login("one".into(), token(1000)).unwrap();
    let old = s.snapshot().unwrap();
    s.login("two".into(), token(2000)).unwrap();
    assert!(!s.expire_if_current(&old));
    assert_eq!(s.snapshot().unwrap().user_id, "two");
}
#[test]
fn token_claims_only_schedule_renewal() {
    assert!(should_renew(&token(1000), 999));
    assert!(!should_renew("malformed", 0));
    assert!(!should_renew(&token(10_000_000), 0));
}
#[test]
fn renewal_requires_same_identity_and_later_expiry() {
    let s = Session::default();
    s.login("one".into(), token(1000)).unwrap();
    let old = s.snapshot().unwrap();
    assert!(!s.renew_if_current(&old, token(900), 500));
    assert!(s.renew_if_current(&old, token(2000), 500));
    assert!(!s.current(&old));
}
#[test]
fn debugging_never_contains_the_token() {
    let s = Session::default();
    s.login("one".into(), "do-not-print-this-token".into())
        .unwrap();
    assert!(!format!("{:?}", s.snapshot()).contains("do-not-print"));
}
