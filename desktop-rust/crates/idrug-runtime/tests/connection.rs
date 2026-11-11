use idrug_runtime::connection::{Connection, CoreBundle, NetworkPolicy, Phase, Request};
use std::time::Duration;
fn setup() -> (std::path::PathBuf, CoreBundle) {
    let mut b = [0; 8];
    getrandom::fill(&mut b).unwrap();
    let path =
        std::env::temp_dir().join(format!("idrug-connection-test-{:x}", u64::from_ne_bytes(b)));
    std::fs::create_dir_all(&path).unwrap();
    let bundle = CoreBundle::new(path.clone()).unwrap();
    (path, bundle)
}
fn request() -> Request {
    Request{profile:idrug_core::subscription::parse_subscription(br#"{"outbounds":[{"tag":"p","protocol":"socks","settings":{"servers":[{"address":"127.0.0.1","port":9}]}}]}"#).unwrap().profiles.remove(0),policy:NetworkPolicy::default()}
}
#[tokio::test]
async fn cancelled_start_cannot_publish_late_connected_or_keep_private_files() {
    let (root, bundle) = setup();
    let connection = Connection::new(bundle, root.join("sessions"));
    connection.connect(request()).unwrap();
    connection.disconnect().await.unwrap();
    tokio::time::sleep(Duration::from_millis(60)).await;
    assert_eq!(connection.status().phase, Phase::Idle);
    let sessions = root.join("sessions");
    if sessions.exists() {
        assert_eq!(std::fs::read_dir(sessions).unwrap().count(), 0);
    }
    drop(connection);
    let _ = std::fs::remove_dir_all(root);
}
#[tokio::test]
async fn missing_or_tampered_cores_never_become_connected_and_stop_recovers() {
    let (root, bundle) = setup();
    let connection = Connection::new(bundle, root.join("sessions"));
    let mut states = connection.subscribe();
    let generation = connection.connect(request()).unwrap();
    tokio::time::timeout(Duration::from_secs(3), async {
        loop {
            let status = states.borrow_and_update().clone();
            assert_ne!(status.phase, Phase::Connected);
            if status.generation == generation && status.phase == Phase::Failed {
                break;
            }
            states.changed().await.unwrap();
        }
    })
    .await
    .unwrap();
    connection.disconnect().await.unwrap();
    assert_eq!(connection.status().phase, Phase::Idle);
    drop(connection);
    let _ = std::fs::remove_dir_all(root);
}

#[test]
fn requires_complete_ipv4_evidence() {
    use idrug_runtime::connection::Evidence;
    let mut e = Evidence::default();
    assert!(!e.complete());
    e.proxy_https = true;
    e.adapter = true;
    e.route = true;
    e.dns_udp_v4 = true;
    assert!(!e.complete());
    e.https_v4 = true;
    assert!(e.complete());
    e.https_v4 = false;
    assert!(!e.complete());
}
