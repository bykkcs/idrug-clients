use idrug_runtime::store::*;
use serde_json::json;
use std::{collections::BTreeMap, path::PathBuf, sync::Arc};
use zeroize::Zeroizing;
struct TestCipher;
impl Cipher for TestCipher {
    fn seal(&self, p: &[u8]) -> Result<Vec<u8>, StoreError> {
        Ok(p.iter().map(|b| b ^ 0xa5).collect())
    }
    fn open(&self, p: &[u8]) -> Result<Zeroizing<Vec<u8>>, StoreError> {
        Ok(Zeroizing::new(p.iter().map(|b| b ^ 0xa5).collect()))
    }
}
struct Unavailable;
impl Cipher for Unavailable {
    fn seal(&self, _: &[u8]) -> Result<Vec<u8>, StoreError> {
        Err(StoreError::Crypto)
    }
    fn open(&self, _: &[u8]) -> Result<Zeroizing<Vec<u8>>, StoreError> {
        Err(StoreError::Crypto)
    }
}

#[test]
fn malformed_structure_also_recovers_backup() {
    let path = path();
    let mut s = Store::load(path.clone(), Arc::new(TestCipher), []).unwrap();
    s.set_many(BTreeMap::from([("theme".into(), json!("dark"))]))
        .unwrap();
    std::fs::write(&path, b"[]").unwrap();
    let again = Store::load(path.clone(), Arc::new(TestCipher), []).unwrap();
    assert!(again.recovered_backup);
    assert_eq!(again.get("theme"), Some(json!("dark")));
    std::fs::remove_dir_all(path.parent().unwrap()).unwrap();
}

#[test]
fn failed_backup_does_not_undo_committed_primary() {
    let path = path();
    let mut backup = path.as_os_str().to_os_string();
    backup.push(".bak");
    std::fs::create_dir_all(std::path::PathBuf::from(backup)).unwrap();
    let mut s = Store::load(path.clone(), Arc::new(TestCipher), []).unwrap();
    s.set_many(BTreeMap::from([("theme".into(), json!("light"))]))
        .unwrap();
    assert!(s.backup_write_failed);
    assert_eq!(s.get("theme"), Some(json!("light")));
    assert!(std::fs::read_to_string(&path).unwrap().contains("light"));
    std::fs::remove_dir_all(path.parent().unwrap()).unwrap();
}
fn path() -> PathBuf {
    let mut r = [0u8; 8];
    getrandom::fill(&mut r).unwrap();
    std::env::temp_dir()
        .join(format!(
            "idrug-store-test-{}-{:x}",
            std::process::id(),
            u64::from_ne_bytes(r)
        ))
        .join("state.json")
}
#[test]
fn secrets_are_not_plaintext_and_roundtrip() {
    let path = path();
    let mut s = Store::load(path.clone(), Arc::new(TestCipher), ["jwt".into()]).unwrap();
    s.set_many(BTreeMap::from([
        ("jwt".into(), json!("fake-private-jwt")),
        ("theme".into(), json!("dark")),
    ]))
    .unwrap();
    let data = std::fs::read_to_string(&path).unwrap();
    assert!(!data.contains("fake-private-jwt"));
    let again = Store::load(path.clone(), Arc::new(TestCipher), ["jwt".into()]).unwrap();
    assert_eq!(again.get("jwt"), Some(json!("fake-private-jwt")));
    std::fs::remove_dir_all(path.parent().unwrap()).unwrap();
}
#[test]
fn failed_encryption_never_commits_in_memory_or_on_disk() {
    let path = path();
    let mut s = Store::load(path.clone(), Arc::new(Unavailable), ["jwt".into()]).unwrap();
    assert!(s
        .set_many(BTreeMap::from([("jwt".into(), json!("secret"))]))
        .is_err());
    assert!(s.get("jwt").is_none());
    assert!(!path.exists());
}
#[test]
fn locked_secret_survives_changes_to_unrelated_settings() {
    let path = path();
    let mut s = Store::load(path.clone(), Arc::new(TestCipher), ["jwt".into()]).unwrap();
    s.set_many(BTreeMap::from([("jwt".into(), json!("secret"))]))
        .unwrap();
    let original: serde_json::Value =
        serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    let mut locked = Store::load(path.clone(), Arc::new(Unavailable), ["jwt".into()]).unwrap();
    assert_eq!(locked.locked_count(), 1);
    locked
        .set_many(BTreeMap::from([("theme".into(), json!("light"))]))
        .unwrap();
    let next: serde_json::Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    assert_eq!(original["values"]["jwt"], next["values"]["jwt"]);
    std::fs::remove_dir_all(path.parent().unwrap()).unwrap();
}
#[test]
fn corrupt_primary_recovers_committed_backup() {
    let path = path();
    let mut s = Store::load(path.clone(), Arc::new(TestCipher), []).unwrap();
    s.set_many(BTreeMap::from([("theme".into(), json!("dark"))]))
        .unwrap();
    std::fs::write(&path, b"broken").unwrap();
    let again = Store::load(path.clone(), Arc::new(TestCipher), []).unwrap();
    assert!(again.recovered_backup);
    assert_eq!(again.get("theme"), Some(json!("dark")));
    std::fs::remove_dir_all(path.parent().unwrap()).unwrap();
}

#[test]
fn empty_split_list_and_a_stale_id_recover_without_losing_exclusions() {
    use idrug_runtime::{
        connection::{plan::SplitMode, NetworkPolicy},
        preferences,
    };
    let path = path();
    let mut store = Store::load(path.clone(), Arc::new(TestCipher), []).unwrap();
    let policy = NetworkPolicy {
        split_mode: SplitMode::Exclude,
        apps: vec!["Game.exe".into()],
        ..Default::default()
    };
    store
        .set_many(BTreeMap::from([
            ("nativeSplitProfiles".into(), json!([])),
            ("networkPolicy".into(), json!(&policy)),
            ("activeSplitProfileId".into(), json!("old")),
        ]))
        .unwrap();
    let list = preferences::profiles(&store).unwrap();
    assert_eq!(list.len(), 1);
    assert_eq!(list[0].policy, policy);
    preferences::save_policy(&mut store, &policy, false).unwrap();
    let again = Store::load(path.clone(), Arc::new(TestCipher), []).unwrap();
    assert_eq!(again.get("activeSplitProfileId"), Some(json!("all")));
    assert_eq!(preferences::profiles(&again).unwrap()[0].policy, policy);
    std::fs::remove_dir_all(path.parent().unwrap()).unwrap();
}
