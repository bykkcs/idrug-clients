use crate::{connection::NetworkPolicy, store::Store};
use serde::{Deserialize, Serialize};
use serde_json::json;
use std::collections::BTreeMap;
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct SplitProfile {
    pub id: String,
    pub name: String,
    pub policy: NetworkPolicy,
}
impl std::fmt::Display for SplitProfile {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.name)
    }
}
impl PartialEq for SplitProfile {
    fn eq(&self, other: &Self) -> bool {
        self.id == other.id
    }
}
impl Eq for SplitProfile {}
pub fn profiles(store: &Store) -> Result<Vec<SplitProfile>, String> {
    if let Some(v) = store.get("nativeSplitProfiles") {
        let mut profiles: Vec<SplitProfile> = serde_json::from_value(v)
            .map_err(|_| "Не удалось прочитать списки приложений".to_owned())?;
        for profile in &mut profiles {
            profile.policy.remove_legacy_wsl();
        }
        if !profiles.is_empty() {
            return Ok(profiles);
        }
        // An older interrupted migration may have saved an empty array.
        // Recover the existing policy without reviving stale legacy lists.
        let mut policy: NetworkPolicy = store
            .get("networkPolicy")
            .and_then(|v| serde_json::from_value(v).ok())
            .unwrap_or_default();
        policy.remove_legacy_wsl();
        return Ok(vec![SplitProfile {
            id: "all".into(),
            name: "Мой список".into(),
            policy,
        }]);
    }
    let mut result = vec![];
    if let Some(old) = store
        .get("splitProfiles")
        .and_then(|v| v.as_array().cloned())
    {
        for item in old.into_iter().take(20) {
            let mut policy = NetworkPolicy {
                split_mode: match item["mode"].as_str() {
                    Some("only") => crate::connection::plan::SplitMode::Only,
                    Some("exclude") => crate::connection::plan::SplitMode::Exclude,
                    _ => crate::connection::plan::SplitMode::All,
                },
                apps: item["apps"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .filter_map(|v| v.as_str())
                    .map(str::to_owned)
                    .collect(),
                website_mode: if item["websiteMode"] == "smart" {
                    crate::connection::plan::WebsiteMode::Smart
                } else {
                    crate::connection::plan::WebsiteMode::Global
                },
                ..NetworkPolicy::default()
            };
            policy.remove_legacy_wsl();
            result.push(SplitProfile {
                id: item["id"].as_str().unwrap_or("legacy").into(),
                name: item["name"].as_str().unwrap_or("Мой список").into(),
                policy,
            });
        }
    }
    if result.is_empty() {
        result.push(SplitProfile {
            id: "all".into(),
            name: "Весь компьютер".into(),
            policy: NetworkPolicy::default(),
        });
    }
    Ok(result)
}
pub fn save_profile(
    store: &mut Store,
    name: &str,
    mut policy: NetworkPolicy,
) -> Result<String, String> {
    policy.validate().map_err(|e| e.to_string())?;
    let name = name.trim();
    if name.is_empty() || name.chars().count() > 64 || name.chars().any(char::is_control) {
        return Err("Название должно содержать от 1 до 64 символов".into());
    }
    policy.smart_rules = None;
    let mut all = profiles(store)?;
    let id = if let Some(p) = all.iter_mut().find(|p| p.name == name) {
        p.policy = policy.clone();
        p.id.clone()
    } else {
        if all.len() >= 20 {
            return Err("Можно сохранить до 20 списков".into());
        }
        let mut b = [0; 8];
        getrandom::fill(&mut b).map_err(|_| "Недоступна криптографическая случайность")?;
        let id = format!("profile-{:x}", u64::from_ne_bytes(b));
        all.push(SplitProfile {
            id: id.clone(),
            name: name.into(),
            policy: policy.clone(),
        });
        id
    };
    store
        .set_many(BTreeMap::from([
            ("nativeSplitProfiles".into(), json!(all)),
            ("activeSplitProfileId".into(), json!(id)),
            ("networkPolicy".into(), json!(policy)),
        ]))
        .map_err(|e| e.to_string())?;
    Ok(id)
}
pub fn select_profile(store: &mut Store, id: &str) -> Result<NetworkPolicy, String> {
    let profile = profiles(store)?
        .into_iter()
        .find(|p| p.id == id)
        .ok_or("Список не найден")?;
    store
        .set_many(BTreeMap::from([
            ("activeSplitProfileId".into(), json!(id)),
            ("networkPolicy".into(), json!(&profile.policy)),
        ]))
        .map_err(|e| e.to_string())?;
    Ok(profile.policy)
}
pub fn remove_profile(store: &mut Store, id: &str) -> Result<(), String> {
    let mut all = profiles(store)?;
    all.retain(|p| p.id != id);
    if all.is_empty() {
        return Err("Оставьте хотя бы один список".into());
    }
    let mut changes = BTreeMap::from([("nativeSplitProfiles".into(), json!(&all))]);
    if store.get("activeSplitProfileId") == Some(json!(id)) {
        changes.insert("activeSplitProfileId".into(), json!(&all[0].id));
        changes.insert("networkPolicy".into(), json!(&all[0].policy));
    }
    store.set_many(changes).map_err(|e| e.to_string())
}
/// Renaming preserves identity, selection, and routing; names never merge lists.
pub fn rename_profile(store: &mut Store, id: &str, name: &str) -> Result<(), String> {
    let name = name.trim();
    if name.is_empty() || name.chars().count() > 64 || name.chars().any(char::is_control) {
        return Err("Название должно содержать от 1 до 64 символов".into());
    }
    let mut all = profiles(store)?;
    if all.iter().any(|p| p.id != id && p.name == name) {
        return Err("Список с таким названием уже есть".into());
    }
    let profile = all
        .iter_mut()
        .find(|p| p.id == id)
        .ok_or("Список не найден")?;
    profile.name = name.into();
    store
        .set_many(BTreeMap::from([("nativeSplitProfiles".into(), json!(all))]))
        .map_err(|e| e.to_string())
}
/// Editing the selected list commits policy and list contents in one transaction.
pub fn save_policy(
    store: &mut Store,
    policy: &NetworkPolicy,
    light: bool,
) -> Result<Vec<SplitProfile>, String> {
    policy.validate().map_err(|e| e.to_string())?;
    let mut all = profiles(store)?;
    let selected = store
        .get("activeSplitProfileId")
        .and_then(|v| v.as_str().map(str::to_owned))
        .filter(|_| {
            !store
                .get("nativeSplitProfiles")
                .is_some_and(|v| v.as_array().is_some_and(Vec::is_empty))
        })
        .or_else(|| all.first().map(|profile| profile.id.clone()))
        .ok_or("Нет сохранённых списков")?;
    let profile = all
        .iter_mut()
        .find(|p| p.id == selected)
        .ok_or("Выбранный список не найден")?;
    profile.policy = policy.clone();
    profile.policy.smart_rules = None;
    store
        .set_many(BTreeMap::from([
            ("networkPolicy".into(), json!(policy)),
            ("nativeSplitProfiles".into(), json!(&all)),
            ("activeSplitProfileId".into(), json!(selected)),
            ("theme".into(), json!(if light { "light" } else { "dark" })),
        ]))
        .map_err(|e| e.to_string())?;
    Ok(all)
}
