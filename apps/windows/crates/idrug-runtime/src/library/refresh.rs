//! Reconcile a single subscription. A profile is a whole document, including
//! its routing rules. A shared exit address or a card's position is not an ID.
use super::{Document, StoredEntry};
use serde_json::Value;
use std::collections::BTreeMap;

#[derive(Clone, PartialEq, Eq, PartialOrd, Ord)]
struct Identity<'a> {
    provider_id: Option<&'a str>,
    label: String,
    protocol: &'a str,
    network: &'a str,
    security: &'a str,
}

#[derive(PartialEq, Eq, PartialOrd, Ord)]
enum Key<'a> {
    Document(&'a str),
    Endpoint(Identity<'a>, &'a str, u64),
    Profile(Identity<'a>),
}

fn identity<'a>(entry: &'a StoredEntry, doc: &'a Value, proxy: &'a Value) -> Option<Identity<'a>> {
    let provider_id = match doc.pointer("/meta/profileId") {
        None | Some(Value::Null) => None,
        Some(Value::String(id))
            if !id.trim().is_empty() && id.len() <= 256 && !id.chars().any(char::is_control) =>
        {
            Some(id.as_str())
        }
        _ => return None,
    };
    // Synthetic or truncated titles are not reliable identifiers. Keep the
    // full variant name, unlike visual grouping, which drops suffixes.
    let raw = doc.get("remarks").or_else(|| doc.get("name"))?.as_str()?;
    if raw.trim().is_empty() || raw.chars().count() > 120 {
        return None;
    }
    let label = entry.name.trim_matches(|c: char| {
        c.is_whitespace() || matches!(c, '\u{1f1e6}'..='\u{1f1ff}' | '\u{fe0f}')
    });
    if !label.chars().any(char::is_alphanumeric) {
        return None;
    }
    Some(Identity {
        provider_id,
        label: label.to_lowercase(),
        protocol: proxy["protocol"].as_str().or(proxy["type"].as_str())?,
        network: proxy["streamSettings"]["network"]
            .as_str()
            .or(proxy["transport"]["type"].as_str())
            .unwrap_or("tcp"),
        security: proxy["streamSettings"]["security"]
            .as_str()
            .unwrap_or("none"),
    })
}

fn index(entries: &[StoredEntry]) -> BTreeMap<Key<'_>, Option<usize>> {
    let mut keys = BTreeMap::new();
    for (i, entry) in entries.iter().enumerate() {
        let mut insert = |key| {
            keys.entry(key)
                .and_modify(|slot| *slot = None)
                .or_insert(Some(i));
        };
        insert(Key::Document(&entry.revision));
        let Document::Json(doc) = &entry.document else {
            continue;
        };
        let Some(proxy) = super::presentation::proxy(doc) else {
            continue;
        };
        let Some(id) = identity(entry, doc, proxy) else {
            continue;
        };
        insert(Key::Profile(id.clone()));
        for endpoint in [
            &proxy["settings"]["vnext"][0],
            &proxy["settings"]["servers"][0],
            &proxy["settings"],
            proxy,
        ] {
            let address = endpoint["address"].as_str().or(endpoint["server"].as_str());
            let port = endpoint["port"]
                .as_u64()
                .or(endpoint["server_port"].as_u64());
            if let (Some(host), Some(port @ 1..=65535)) = (address, port) {
                insert(Key::Endpoint(id, host, port));
                break;
            }
        }
    }
    keys
}

pub(super) fn preserve_ids(old: &[StoredEntry], new: &mut [StoredEntry]) {
    // Count keys across both complete lists, never the leftovers after matching.
    // Removing one of two variants must not make the other a unique replacement.
    let previous = index(old);
    let mut matches = vec![None; new.len()];
    for (key, slot) in index(new) {
        if let (Some(next), Some(&Some(prev))) = (slot, previous.get(&key)) {
            matches[next] = Some(prev);
        }
    }
    for (entry, prev) in new.iter_mut().zip(matches) {
        if let Some(prev) = prev {
            entry.id.clone_from(&old[prev].id);
        }
    }
}
