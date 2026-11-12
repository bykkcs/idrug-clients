use idrug_runtime::{
    library::{Library, SourceKind, STORAGE_KEY},
    store::{Cipher, Store, StoreError},
};
use serde_json::json;
use std::{
    path::PathBuf,
    sync::{Arc, Mutex},
};
use zeroize::Zeroizing;
struct TestCipher;
impl Cipher for TestCipher {
    fn seal(&self, b: &[u8]) -> Result<Vec<u8>, StoreError> {
        Ok(b.iter().map(|b| b ^ 0xA7).collect())
    }
    fn open(&self, b: &[u8]) -> Result<Zeroizing<Vec<u8>>, StoreError> {
        Ok(Zeroizing::new(b.iter().map(|b| b ^ 0xA7).collect()))
    }
}
fn root() -> PathBuf {
    let mut b = [0; 8];
    getrandom::fill(&mut b).unwrap();
    std::env::temp_dir().join(format!("idrug-library-test-{:x}", u64::from_ne_bytes(b)))
}
fn library(path: PathBuf) -> Library {
    Library::new(Arc::new(Mutex::new(
        Store::load(path, Arc::new(TestCipher), [STORAGE_KEY.into()]).unwrap(),
    )))
    .unwrap()
}
fn profile(password: &str) -> Vec<u8> {
    serde_json::to_vec(&json!({"remarks":"Finland","outbounds":[{"tag":"p","protocol":"trojan","settings":{"servers":[{"address":"example.com","port":443,"password":password}]}}]})).unwrap()
}
#[test]
fn encrypted_library_survives_restart_and_keeps_selection_during_rotation() {
    let root = root();
    let path = root.join("state.json");
    let l = library(path.clone());
    let source = l
        .add_source(
            "External",
            SourceKind::Remote,
            Some("https://example.com/sub".into()),
            None,
            &profile("first-private-value"),
        )
        .unwrap();
    let id = l.entries().unwrap()[0].id.clone();
    l.favorite(&id, true).unwrap();
    l.select(&id).unwrap();
    let ticket = l.begin_refresh(&source).unwrap();
    l.commit_refresh(ticket, &profile("rotated-private-value"))
        .unwrap();
    assert_eq!(l.selected().unwrap().as_deref(), Some(id.as_str()));
    assert!(l.entries().unwrap()[0].favorite);
    drop(l);
    let l = library(path.clone());
    assert_eq!(l.selected().unwrap().as_deref(), Some(id.as_str()));
    assert!(!std::fs::read_to_string(&path)
        .unwrap()
        .contains("rotated-private-value"));
    let _ = std::fs::remove_dir_all(root);
}
#[test]
fn invalid_and_late_refresh_cannot_destroy_previous_profiles() {
    let root = root();
    let l = library(root.join("state.json"));
    let source = l
        .add_source(
            "External",
            SourceKind::Remote,
            Some("https://example.com/sub".into()),
            None,
            &profile("secret"),
        )
        .unwrap();
    let old = l.begin_refresh(&source).unwrap();
    let latest = l.begin_refresh(&source).unwrap();
    assert!(l.commit_refresh(latest, b"not a profile").is_err());
    assert_eq!(l.entries().unwrap().len(), 1);
    let next = l.begin_refresh(&source).unwrap();
    l.commit_refresh(next, &profile("new-secret")).unwrap();
    assert!(l.commit_refresh(old, &profile("stale-secret")).is_err());
    let late = l.begin_refresh(&source).unwrap();
    l.remove_source(&source).unwrap();
    assert!(l.commit_refresh(late, &profile("secret")).is_err());
    let _ = std::fs::remove_dir_all(root);
}
#[test]
fn account_switch_removes_official_sources_and_preserves_external() {
    let root = root();
    let l = library(root.join("state.json"));
    l.import("Manual", &profile("manual")).unwrap();
    l.add_source(
        "iDRUG",
        SourceKind::Official,
        Some("https://example.com/official".into()),
        Some("account-A".into()),
        &profile("official"),
    )
    .unwrap();
    l.retain_account(Some("account-B")).unwrap();
    let entries = l.entries().unwrap();
    assert_eq!(entries.len(), 1);
    assert_eq!(entries[0].source_name, "Manual");
    let _ = std::fs::remove_dir_all(root);
}
#[test]
fn subscription_rejects_private_reserved_and_mapped_addresses() {
    use idrug_runtime::subscription_fetch::public_ip;
    for ip in [
        "127.0.0.1",
        "10.0.0.1",
        "100.64.1.1",
        "198.18.0.1",
        "192.0.2.1",
        "::1",
        "::ffff:1.1.1.1",
        "64:ff9b::7f00:1",
        "2001:db8::1",
        "fc00::1",
    ] {
        assert!(!public_ip(ip.parse().unwrap()), "{ip}");
    }
    for ip in ["1.1.1.1", "8.8.8.8", "2606:4700:4700::1111"] {
        assert!(public_ip(ip.parse().unwrap()), "{ip}");
    }
}

#[test]
fn shared_resources_are_preserved_once_through_encrypted_restart() {
    let root = root();
    let path = root.join("state.json");
    let l = library(path.clone());
    let body = json!({"type":"idrug-full-profiles","version":1,"resources":{"domain":{"ru":["domain:example.ru"]},"ip":{}},"profiles":[{"remarks":"Full","outbounds":[{"tag":"p","protocol":"socks","settings":{"servers":[{"address":"example.com","port":1080}]}}]}]});
    l.import("Full profiles", &serde_json::to_vec(&body).unwrap())
        .unwrap();
    let id = l.selected().unwrap().unwrap();
    drop(l);
    let l = library(path);
    let idrug_core::subscription::Profile::Json(p) = l.profile(&id).unwrap() else {
        panic!("JSON expected")
    };
    assert_eq!(
        p.backend_resources().unwrap()["domain"]["ru"][0],
        "domain:example.ru"
    );
    let _ = std::fs::remove_dir_all(root);
}

#[test]
fn location_variants_group_without_merging_documents_or_different_endpoints() {
    let root = root();
    let l = library(root.join("state.json"));
    let make = |network: &str, address: &str| json!({"remarks":format!("🇫🇮 Финляндия · {network}"),"outbounds":[{"tag":"proxy","protocol":"trojan","settings":{"servers":[{"address":address,"port":443,"password":"test-password"}]},"streamSettings":{"network":network,"security":"tls"}}]});
    l.import(
        "Variants",
        &serde_json::to_vec(&json!([
            make("tcp", "one.example"),
            make("ws", "one.example"),
            make("tcp", "two.example")
        ]))
        .unwrap(),
    )
    .unwrap();
    let entries = l.entries().unwrap();
    assert_eq!(entries.len(), 3);
    assert_eq!(entries[0].location_name, "Финляндия");
    assert_eq!(entries[0].protocol, "trojan");
    assert_eq!(entries[0].location_key, entries[1].location_key);
    assert_ne!(entries[0].location_key, entries[2].location_key);
    assert_ne!(entries[0].id, entries[1].id);
    assert_eq!(entries[0].transport, "TCP · TLS");
    let _ = std::fs::remove_dir_all(root);
}

#[test]
fn deleting_selected_split_profile_commits_a_valid_fallback_and_rename_keeps_identity() {
    use idrug_runtime::{connection::NetworkPolicy, preferences};
    let root = root();
    let path = root.join("preferences.json");
    let mut store = Store::load(path.clone(), Arc::new(TestCipher), []).unwrap();
    let id = preferences::save_profile(&mut store, "Игры", NetworkPolicy::default()).unwrap();
    preferences::rename_profile(&mut store, &id, "Работа").unwrap();
    assert_eq!(store.get("activeSplitProfileId"), Some(json!(&id)));
    assert_eq!(
        preferences::profiles(&store)
            .unwrap()
            .iter()
            .find(|p| p.id == id)
            .unwrap()
            .name,
        "Работа"
    );
    preferences::remove_profile(&mut store, &id).unwrap();
    drop(store);
    let store = Store::load(path, Arc::new(TestCipher), []).unwrap();
    let profiles = preferences::profiles(&store).unwrap();
    assert_eq!(
        store.get("activeSplitProfileId"),
        Some(json!(&profiles[0].id))
    );
    assert_eq!(store.get("networkPolicy"), Some(json!(&profiles[0].policy)));
    let _ = std::fs::remove_dir_all(root);
}
