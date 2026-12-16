use idrug_runtime::{
    library::{Library, LibraryError, SourceKind, STORAGE_KEY},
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
fn location(name: &str, host: &str) -> serde_json::Value {
    json!({"remarks":name,"outbounds":[{"tag":"proxy","protocol":"vless",
        "settings":{"vnext":[{"address":host,"port":443,"users":[{"id":"00000000-0000-4000-8000-000000000001"}]}]},
        "streamSettings":{"network":"xhttp","security":"reality"}}]})
}
fn best() -> serde_json::Value {
    location("🇪🇺 🧠 Лучший для вас", "auto.example")
}
fn finland(host: &str) -> serde_json::Value {
    location("🇫🇮 🧠 Финляндия", host)
}
fn official(lib: &Library, profiles: &[serde_json::Value]) -> String {
    lib.add_source(
        "iDRUG",
        SourceKind::Official,
        Some("https://example.com/sub".into()),
        Some("user".into()),
        &serde_json::to_vec(profiles).unwrap(),
    )
    .unwrap()
}
fn refresh(lib: &Library, source: &str, profiles: &[serde_json::Value]) {
    lib.commit_refresh(
        lib.begin_refresh(source).unwrap(),
        &serde_json::to_vec(profiles).unwrap(),
    )
    .unwrap();
}
#[test]
fn manual_choice_survives_smart_route_changes_and_restart() {
    let dir = root();
    let path = dir.join("state.json");
    let lib = library(path.clone());
    let source = official(&lib, &[best(), finland("old.example")]);
    let old = lib.entries().unwrap();
    assert!(old[0].selected);
    let id = &old[1].id;
    lib.favorite(id, true).unwrap();
    let ticket = lib.begin_refresh(&source).unwrap();
    lib.select(id).unwrap();
    let running = lib.profile(id).unwrap();
    let mut next = finland("new.example");
    next["outbounds"][0]["tag"] = json!("changed");
    next["outbounds"]
        .as_array_mut()
        .unwrap()
        .push(json!({"protocol":"freedom","tag":"direct"}));
    let body = json!([best(), location("Германия", "de.example"), next]);
    lib.commit_refresh(ticket, &serde_json::to_vec(&body).unwrap())
        .unwrap();
    drop(lib);
    let lib = library(path);
    let entries = lib.entries().unwrap();
    assert_eq!(entries.iter().filter(|e| e.selected).count(), 1);
    assert_eq!(
        entries.iter().find(|e| e.selected).unwrap().name,
        "🇫🇮 🧠 Финляндия"
    );
    assert!(entries[2].favorite);
    assert_eq!(entries[0].revision, old[0].revision);
    assert_ne!(entries[2].revision, old[1].revision);
    assert!(serde_json::to_value(&entries[2])
        .unwrap()
        .get("revision")
        .is_none());
    assert_eq!(lib.selected().unwrap().as_ref(), Some(id));
    assert_eq!(
        lib.profile(id).unwrap().primary_endpoint().unwrap().0,
        "new.example"
    );
    assert_eq!(running.primary_endpoint().unwrap().0, "old.example");
    std::fs::remove_dir_all(dir).unwrap();
}
#[test]
fn v1_profile_ids_and_a_later_manual_choice_survive_multiple_refreshes() {
    let dir = root();
    let path = dir.join("state.json");
    let store = Arc::new(Mutex::new(
        Store::load(path.clone(), Arc::new(TestCipher), [STORAGE_KEY.into()]).unwrap(),
    ));
    let lib = Library::new(store.clone()).unwrap();
    let source = official(&lib, &[best(), finland("old.example")]);
    // The v1 library stores a hash and a later click in a separate key.
    // Its embedded selection still points to the first card.
    let legacy = format!("profile:{}", "12345678".repeat(8));
    {
        let mut store = store.lock().unwrap();
        let mut state = store.get(STORAGE_KEY).unwrap();
        state["sources"][0]["entries"][1]["id"] = json!(legacy);
        store
            .set_many(
                [
                    (STORAGE_KEY.into(), state),
                    ("selectedLibraryEntry".into(), json!(legacy)),
                ]
                .into(),
            )
            .unwrap();
    }
    drop((lib, store));
    let lib = library(path.clone());
    refresh(&lib, &source, &[finland("rotated.example"), best()]);
    let entries = lib.entries().unwrap();
    assert_eq!(entries[0].id, legacy);
    assert!(entries[0].selected);
    let manual = &entries[1].id;
    lib.select(manual).unwrap();
    let mut automatic = best();
    automatic["outbounds"][0]["settings"]["vnext"][0]["address"] = json!("next.example");
    refresh(&lib, &source, &[automatic, finland("new.example")]);
    drop(lib);
    let lib = library(path);
    assert_eq!(lib.selected().unwrap().as_ref(), Some(manual));
    assert_eq!(
        lib.selected_profile()
            .unwrap()
            .primary_endpoint()
            .unwrap()
            .0,
        "next.example"
    );
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn missing_choice_never_promotes_best_or_another_source() {
    let dir = root();
    let path = dir.join("state.json");
    let lib = library(path.clone());
    let source = official(&lib, &[best(), finland("fi.example")]);
    let id = lib.entries().unwrap()[1].id.clone();
    lib.select(&id).unwrap();
    lib.import(
        "Other",
        &serde_json::to_vec(&finland("other.example")).unwrap(),
    )
    .unwrap();
    refresh(&lib, &source, &[best()]);
    assert_eq!(lib.selected().unwrap(), None);
    assert!(lib.profile(&id).is_err());
    drop(lib);
    let lib = library(path);
    refresh(&lib, &source, &[best(), location("Германия", "de.example")]);
    assert!(lib.entries().unwrap().iter().all(|e| !e.selected));
    let entries = lib.entries().unwrap();
    lib.select(&entries[1].id).unwrap();
    assert_eq!(lib.selected().unwrap().as_ref(), Some(&entries[1].id));
    lib.remove_source(&source).unwrap();
    assert_eq!(lib.selected().unwrap(), None);
    std::fs::remove_dir_all(dir).unwrap();
}
#[test]
fn duplicate_labels_do_not_switch_by_position_when_reordered() {
    let dir = root();
    let lib = library(dir.join("state.json"));
    let one = finland("fi.example");
    let mut two = one.clone();
    two["outbounds"][0]["settings"]["vnext"][0]["port"] = json!(8443);
    let source = official(&lib, &[best(), one.clone(), two.clone()]);
    let id = lib.entries().unwrap()[2].id.clone();
    lib.select(&id).unwrap();
    refresh(&lib, &source, &[two, one.clone(), best()]);
    assert_eq!(
        lib.profile(&lib.selected().unwrap().unwrap())
            .unwrap()
            .primary_endpoint()
            .unwrap()
            .1,
        8443
    );
    refresh(&lib, &source, &[best(), one]);
    assert_eq!(lib.selected().unwrap(), None);
    std::fs::remove_dir_all(dir).unwrap();
}
#[test]
fn rotating_a_subscription_link_commits_once_and_keeps_the_last_click() {
    let dir = root();
    let path = dir.join("state.json");
    let store = Arc::new(Mutex::new(
        Store::load(path.clone(), Arc::new(TestCipher), [STORAGE_KEY.into()]).unwrap(),
    ));
    let account = Library::new(store.clone()).unwrap();
    let desktop = Library::new(store).unwrap();
    let source = official(&account, &[best(), finland("old.example")]);
    let ticket = account.begin_refresh(&source).unwrap();
    let last = desktop.entries().unwrap()[1].id.clone();
    desktop.select(&last).unwrap();
    let url = "https://example.com/renewed";
    let body = serde_json::to_vec(&json!([finland("new.example"), best()])).unwrap();
    assert_eq!(
        account.commit_official_refresh(ticket.clone(), "other", url.into(), &body),
        Err(LibraryError::Stale)
    );
    assert_eq!(
        account.commit_official_refresh(ticket.clone(), "user", url.into(), b"broken"),
        Err(LibraryError::Invalid)
    );
    assert_eq!(desktop.begin_refresh(&source).unwrap().url(), ticket.url());
    account
        .commit_official_refresh(ticket.clone(), "user", url.into(), &body)
        .unwrap();
    assert_eq!(
        account.commit_refresh(ticket, &body),
        Err(LibraryError::Stale)
    );
    assert_eq!(desktop.selected().unwrap(), Some(last.clone()));
    assert_eq!(
        desktop
            .selected_profile()
            .unwrap()
            .primary_endpoint()
            .unwrap()
            .0,
        "new.example"
    );
    drop((desktop, account));
    let lib = library(path);
    assert_eq!(lib.sources().unwrap().len(), 1);
    assert_eq!(lib.begin_refresh(&source).unwrap().url(), url);
    assert_eq!(lib.selected().unwrap(), Some(last));
    std::fs::remove_dir_all(dir).unwrap();
}
#[test]
fn ambiguous_replacements_and_a_stale_click_require_a_new_choice() {
    let dir = root();
    let path = dir.join("state.json");
    let lib = library(path.clone());
    assert!(matches!(lib.selected_profile(), Err(LibraryError::Empty)));
    let source = official(&lib, &[best(), finland("fi.example")]);
    let old = lib.entries().unwrap()[1].id.clone();
    lib.select(&old).unwrap();
    refresh(
        &lib,
        &source,
        &[best(), finland("new.example"), finland("another.example")],
    );
    assert_eq!(lib.select(&old), Err(LibraryError::Stale));
    assert!(matches!(
        lib.selected_profile(),
        Err(LibraryError::NoSelection)
    ));
    lib.import("External", &profile("example")).unwrap();
    lib.retain_account(Some("different")).unwrap();
    drop(lib);
    let lib = library(path);
    assert!(matches!(
        lib.selected_profile(),
        Err(LibraryError::NoSelection)
    ));
    let manual = &lib.entries().unwrap()[0].id;
    lib.select(manual).unwrap();
    assert!(lib.selected_profile().is_ok());
    std::fs::remove_dir_all(dir).unwrap();
}
#[test]
fn neither_another_profile_with_the_same_address_nor_a_new_provider_id_is_a_match() {
    let dir = root();
    let lib = library(dir.join("state.json"));
    let mut old = finland("fi.example");
    old["meta"] = json!({"profileId":"provider-fi"});
    let source = official(&lib, &[best(), old.clone()]);
    let id = lib.entries().unwrap()[1].id.clone();
    lib.select(&id).unwrap();
    let mut rotated = finland("next.example");
    rotated["meta"] = old["meta"].clone();
    refresh(&lib, &source, &[rotated.clone(), best()]);
    assert_eq!(lib.selected().unwrap().as_ref(), Some(&id));
    rotated["meta"]["profileId"] = json!("provider-alt");
    refresh(&lib, &source, &[best(), rotated]);
    assert!(matches!(
        lib.selected_profile(),
        Err(LibraryError::NoSelection)
    ));
    let other = lib.entries().unwrap()[1].id.clone();
    lib.select(&other).unwrap();
    refresh(&lib, &source, &[location("Лучший для вас", "next.example")]);
    assert_eq!(lib.selected().unwrap(), None);
    std::fs::remove_dir_all(dir).unwrap();
}
#[test]
fn stale_selection_override_must_not_reveal_the_older_default() {
    let dir = root();
    let path = dir.join("state.json");
    let store = Arc::new(Mutex::new(
        Store::load(path.clone(), Arc::new(TestCipher), [STORAGE_KEY.into()]).unwrap(),
    ));
    let lib = Library::new(store.clone()).unwrap();
    official(&lib, &[best(), finland("old.example")]);
    store
        .lock()
        .unwrap()
        .set_many([("selectedLibraryEntry".into(), json!("missing"))].into())
        .unwrap();
    assert!(matches!(
        lib.selected_profile(),
        Err(LibraryError::NoSelection)
    ));
    drop((lib, store));
    assert_eq!(library(path).selected().unwrap(), None);
    std::fs::remove_dir_all(dir).unwrap();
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
    let idrug_core::subscription::Profile::Json(p) = l.profile(&id).unwrap();
    assert_eq!(
        p.backend_resources().unwrap()["domain"]["ru"][0],
        "domain:example.ru"
    );
    let _ = std::fs::remove_dir_all(root);
}

#[test]
fn refresh_publishes_new_shared_lists_and_keeps_running_profile_snapshot() {
    let root = root();
    let lib = library(root.join("state.json"));
    let source_doc = |domain: &str| {
        serde_json::to_vec(&json!({
        "type":"idrug-full-profiles","version":1,
        "resources":{"domain":{"group":[domain]},"ip":{}},
        "profiles":[{"remarks":"Example","outbounds":[{"tag":"p","protocol":"socks","settings":{"servers":[{"address":"example.com","port":1080}]}}]}]
    })).unwrap()
    };
    let source = lib
        .add_source(
            "Operator",
            SourceKind::Remote,
            Some("https://example.com/list".into()),
            None,
            &source_doc("full:before.example"),
        )
        .unwrap();
    let id = lib.selected().unwrap().unwrap();
    let resources = || {
        let idrug_core::subscription::Profile::Json(p) = lib.profile(&id).unwrap();
        p.shared_resources().unwrap()
    };
    let old = resources();
    assert!(Arc::ptr_eq(&old, &resources()));
    lib.commit_refresh(
        lib.begin_refresh(&source).unwrap(),
        &source_doc("full:after.example"),
    )
    .unwrap();
    assert_eq!(old["domain"]["group"][0], "full:before.example");
    assert_eq!(resources()["domain"]["group"][0], "full:after.example");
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

#[test]
fn switching_only_commits_selection_and_survives_restart() {
    let dir = root();
    let path = dir.join("state.json");
    let lib = library(path.clone());
    let first = lib.import("First", &profile("one")).unwrap();
    lib.import("Second", &profile("two")).unwrap();
    let entries = lib.entries().unwrap();
    let snapshot = || {
        let doc: serde_json::Value =
            serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
        doc["values"][STORAGE_KEY].clone()
    };
    let initial = snapshot();
    for i in 0..40 {
        lib.select(&entries[i % 2].id).unwrap();
    }
    assert_eq!(snapshot(), initial);
    assert!(lib.select("missing").is_err());
    drop(lib);
    let reopened = library(path);
    assert_eq!(
        reopened.selected().unwrap().as_deref(),
        Some(entries[1].id.as_str())
    );
    reopened.remove_source(&first).unwrap();
    assert_eq!(
        reopened.selected().unwrap().as_deref(),
        Some(entries[1].id.as_str())
    );
    std::fs::remove_dir_all(dir).unwrap();
}
