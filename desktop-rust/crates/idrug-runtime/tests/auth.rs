use idrug_runtime::auth::*;
use url::Url;
fn callback(flow: &LoginFlow) -> Url {
    let browser = flow.browser_url();
    let target = browser
        .query_pairs()
        .find(|(k, _)| k == "redirect")
        .unwrap()
        .1;
    let mut url = Url::parse(&target).unwrap();
    url.query_pairs_mut()
        .append_pair("jwt", "fake-token")
        .append_pair("id", "123");
    url
}
#[test]
fn callback_is_single_use_and_bound_to_loopback() {
    let mut flow = LoginFlow::new(17292).unwrap();
    let url = callback(&flow);
    let grant = flow.consume(&url).unwrap();
    assert_eq!(grant.user_id, "123");
    assert_eq!(flow.consume(&url).unwrap_err(), AuthError::Expired);
}
#[test]
fn wrong_state_does_not_consume_valid_callback() {
    let mut flow = LoginFlow::new(17292).unwrap();
    let good = callback(&flow);
    let mut bad = good.clone();
    bad.set_query(Some("state=bad&jwt=fake-token&id=123"));
    assert!(flow.consume(&bad).is_err());
    assert!(flow.consume(&good).is_ok());
}
#[test]
fn wrong_host_duplicate_fields_and_fragment_rejected() {
    for change in 0..3 {
        let mut flow = LoginFlow::new(17292).unwrap();
        let mut url = callback(&flow);
        match change {
            0 => {
                url.set_host(Some("evil.test")).unwrap();
            }
            1 => {
                url.query_pairs_mut().append_pair("jwt", "another");
            }
            _ => url.set_fragment(Some("leak")),
        };
        assert!(flow.consume(&url).is_err());
    }
}
#[test]
fn callback_parser_rejects_rebinding_hosts_and_bodies() {
    assert!(callback_request(
        b"GET /auth?state=x HTTP/1.1\r\nHost: 127.0.0.1:17292\r\n\r\n",
        17292
    )
    .is_ok());
    for request in [
        "GET /auth?x HTTP/1.1\r\nHost: evil.test:17292\r\n\r\n",
        "POST /auth?x HTTP/1.1\r\nHost: 127.0.0.1:17292\r\n\r\n",
        "GET /auth?x HTTP/1.1\r\nHost: 127.0.0.1:17292\r\nContent-Length: 9\r\n\r\n",
    ] {
        assert!(callback_request(request.as_bytes(), 17292).is_err());
    }
}
#[test]
fn result_html_has_no_script_or_external_destination() {
    let response = String::from_utf8(callback_response(true)).unwrap();
    assert!(response.contains("default-src 'none'"));
    assert!(response.contains("no-referrer"));
    assert!(!response.contains("https://"));
    assert!(!response.contains("<script"));
}
