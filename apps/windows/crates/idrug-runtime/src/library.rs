//! Durable profile documents, source identity, selection and refresh publication.
mod presentation;
use crate::store::Store;
use idrug_core::subscription::{parse_subscription, Profile};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::{
    collections::{BTreeMap, BTreeSet},
    sync::{Arc, Mutex},
};
use thiserror::Error;

pub const STORAGE_KEY: &str = "profileLibrary";
#[derive(Debug, Error, Clone, PartialEq, Eq)]
pub enum LibraryError {
    #[error("Не удалось прочитать библиотеку профилей")]
    Corrupt,
    #[error("Зашифрованное хранение библиотеки недоступно")]
    Storage,
    #[error("В источнике нет корректных подключений; прежние профили сохранены")]
    Invalid,
    #[error("Источник или профиль уже изменился")]
    Stale,
    #[error("Превышен лимит источников/профилей")]
    Limit,
}
#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum SourceKind {
    Official,
    Remote,
    Manual,
}
#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Source {
    id: String,
    name: String,
    kind: SourceKind,
    url: Option<String>,
    owner: Option<String>,
    revision: u64,
    entries: Vec<StoredEntry>,
    #[serde(default)]
    resources: Option<Value>,
}
#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct StoredEntry {
    id: String,
    name: String,
    revision: String,
    document: Document,
}
#[derive(Clone, Serialize, Deserialize)]
#[serde(tag = "format", content = "value", rename_all = "snake_case")]
enum Document {
    Json(Value),
    Awg { name: String, ini: String },
}
impl Document {
    fn profile(&self, resources: Option<&Value>) -> Result<Profile, LibraryError> {
        let bytes = match self {
            Self::Json(v) => serde_json::to_vec(v).map_err(|_| LibraryError::Corrupt)?,
            Self::Awg { ini, .. } => ini.as_bytes().to_vec(),
        };
        let mut b = parse_subscription(&bytes).map_err(|_| LibraryError::Corrupt)?;
        let mut p = b.profiles.pop().ok_or(LibraryError::Corrupt)?;
        if let (Self::Awg { name, .. }, Profile::Awg(a)) = (self, &mut p) {
            a.name = name.clone();
        }
        if let (Profile::Json(profile), Some(resources)) = (&mut p, resources) {
            *profile = profile.clone().with_resources(Arc::new(resources.clone()));
        }
        Ok(p)
    }
}
#[derive(Clone, Default, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct State {
    version: u32,
    sources: Vec<Source>,
    selected: Option<String>,
    favorites: BTreeSet<String>,
}
#[derive(Clone, Debug, Serialize)]
pub struct Entry {
    pub id: String,
    pub name: String,
    pub protocol: String,
    pub location_name: String,
    pub location_key: String,
    pub transport: String,
    pub source_id: String,
    pub source_name: String,
    pub kind: SourceKind,
    pub favorite: bool,
    pub selected: bool,
}
#[derive(Clone, Debug, Serialize)]
pub struct SourceSummary {
    pub id: String,
    pub name: String,
    pub kind: SourceKind,
    pub profile_count: usize,
    pub refreshable: bool,
}
#[derive(Clone)]
pub struct Library {
    store: Arc<Mutex<Store>>,
    cache: Arc<Mutex<(u64, Arc<State>)>>,
}
#[derive(Clone)]
pub struct Refresh {
    id: String,
    revision: u64,
    url: String,
    owner: Option<String>,
}
impl std::fmt::Debug for Refresh {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("Refresh([redacted])")
    }
}
impl Refresh {
    pub fn url(&self) -> &str {
        &self.url
    }
}
impl Library {
    pub fn new(store: Arc<Mutex<Store>>) -> Result<Self, LibraryError> {
        let s = store.lock().map_err(|_| LibraryError::Storage)?;
        if !s.is_sensitive(STORAGE_KEY) || !s.encryption_available() {
            return Err(LibraryError::Storage);
        }
        let state = read(&s)?;
        let revision = s.revision();
        drop(s);
        Ok(Self {
            store,
            cache: Arc::new(Mutex::new((revision, Arc::new(state)))),
        })
    }
    pub fn entries(&self) -> Result<Vec<Entry>, LibraryError> {
        self.with_state(|state| {
            Ok(state
                .sources
                .iter()
                .flat_map(|s| {
                    s.entries.iter().map(|e| {
                        let (protocol, location_name, location_key, transport) =
                            presentation::metadata(&s.id, &e.name, &e.document);
                        Entry {
                            id: e.id.clone(),
                            name: e.name.clone(),
                            protocol,
                            location_name,
                            location_key,
                            transport,
                            source_id: s.id.clone(),
                            source_name: s.name.clone(),
                            kind: s.kind.clone(),
                            favorite: state.favorites.contains(&e.id),
                            selected: state.selected.as_deref() == Some(&e.id),
                        }
                    })
                })
                .collect())
        })
    }
    pub fn sources(&self) -> Result<Vec<SourceSummary>, LibraryError> {
        self.with_state(|s| {
            Ok(s.sources
                .iter()
                .map(|s| SourceSummary {
                    id: s.id.clone(),
                    name: s.name.clone(),
                    kind: s.kind.clone(),
                    profile_count: s.entries.len(),
                    refreshable: s.url.is_some(),
                })
                .collect())
        })
    }
    fn with_state<T>(
        &self,
        f: impl FnOnce(&State) -> Result<T, LibraryError>,
    ) -> Result<T, LibraryError> {
        let store = self.store.lock().map_err(|_| LibraryError::Storage)?;
        let mut cache = self.cache.lock().map_err(|_| LibraryError::Storage)?;
        if cache.0 != store.revision() {
            *cache = (store.revision(), Arc::new(read(&store)?));
        }
        f(&cache.1)
    }
    fn change<T>(
        &self,
        f: impl FnOnce(&mut State) -> Result<T, LibraryError>,
    ) -> Result<T, LibraryError> {
        let mut store = self.store.lock().map_err(|_| LibraryError::Storage)?;
        let mut cache = self.cache.lock().map_err(|_| LibraryError::Storage)?;
        if cache.0 != store.revision() {
            *cache = (store.revision(), Arc::new(read(&store)?));
        }
        let mut state = (*cache.1).clone();
        let result = f(&mut state)?;
        if state.sources.len() > 100
            || state.sources.iter().map(|s| s.entries.len()).sum::<usize>() > 2000
        {
            return Err(LibraryError::Limit);
        }
        state.version = 1;
        store
            .set_many(BTreeMap::from([(
                STORAGE_KEY.into(),
                serde_json::to_value(&state).map_err(|_| LibraryError::Storage)?,
            )]))
            .map_err(|_| LibraryError::Storage)?;
        *cache = (store.revision(), Arc::new(state));
        Ok(result)
    }
    pub fn import(&self, name: &str, bytes: &[u8]) -> Result<String, LibraryError> {
        self.add_source(name, SourceKind::Manual, None, None, bytes)
    }
    pub fn add_source(
        &self,
        name: &str,
        kind: SourceKind,
        url: Option<String>,
        owner: Option<String>,
        bytes: &[u8],
    ) -> Result<String, LibraryError> {
        if (kind == SourceKind::Official) != owner.is_some()
            || (kind != SourceKind::Manual) != url.is_some()
        {
            return Err(LibraryError::Invalid);
        }
        if let Some(u) = &url {
            crate::subscription_fetch::normalize(u).map_err(|_| LibraryError::Invalid)?;
        }
        let name = clean(name);
        if name.is_empty() {
            return Err(LibraryError::Invalid);
        }
        let id = random_id()?;
        let (entries, resources) = make_entries(&id, bytes, kind != SourceKind::Manual)?;
        self.change(move |state| {
            if let Some(existing) = state
                .sources
                .iter()
                .find(|s| s.url.is_some() && s.url == url && s.owner == owner)
            {
                return Ok(existing.id.clone());
            }
            state.sources.push(Source {
                id: id.clone(),
                name,
                kind,
                url,
                owner,
                revision: 0,
                entries,
                resources,
            });
            repair_selection(state);
            Ok(id)
        })
    }
    pub fn profile(&self, id: &str) -> Result<Profile, LibraryError> {
        self.with_state(|state| {
            let fallback_resources = state.sources.iter().find_map(|s| s.resources.as_ref());
            for source in &state.sources {
                if let Some(entry) = source.entries.iter().find(|e| e.id == id) {
                    return entry
                        .document
                        .profile(source.resources.as_ref().or(fallback_resources));
                }
            }
            Err(LibraryError::Stale)
        })
    }
    pub fn selected(&self) -> Result<Option<String>, LibraryError> {
        self.with_state(|s| Ok(s.selected.clone()))
    }
    pub fn select(&self, id: &str) -> Result<(), LibraryError> {
        self.change(|s| {
            if !s
                .sources
                .iter()
                .flat_map(|s| &s.entries)
                .any(|e| e.id == id)
            {
                return Err(LibraryError::Stale);
            }
            s.selected = Some(id.into());
            Ok(())
        })
    }
    pub fn favorite(&self, id: &str, value: bool) -> Result<(), LibraryError> {
        self.change(|s| {
            if !s
                .sources
                .iter()
                .flat_map(|s| &s.entries)
                .any(|e| e.id == id)
            {
                return Err(LibraryError::Stale);
            }
            if value {
                s.favorites.insert(id.into());
            } else {
                s.favorites.remove(id);
            }
            Ok(())
        })
    }
    pub fn remove_source(&self, id: &str) -> Result<(), LibraryError> {
        self.change(|s| {
            let old = s.sources.len();
            s.sources.retain(|x| x.id != id);
            if old == s.sources.len() {
                return Err(LibraryError::Stale);
            }
            repair_selection(s);
            Ok(())
        })
    }
    pub fn begin_refresh(&self, id: &str) -> Result<Refresh, LibraryError> {
        self.with_state(|s| {
            let source = s
                .sources
                .iter()
                .find(|s| s.id == id)
                .ok_or(LibraryError::Stale)?;
            Ok(Refresh {
                id: id.into(),
                revision: source.revision,
                url: source.url.clone().ok_or(LibraryError::Invalid)?,
                owner: source.owner.clone(),
            })
        })
    }
    pub fn commit_refresh(&self, ticket: Refresh, bytes: &[u8]) -> Result<(), LibraryError> {
        let (entries, resources) = make_entries(&ticket.id, bytes, true)?;
        self.change(|s| {
            let source = s
                .sources
                .iter_mut()
                .find(|s| {
                    s.id == ticket.id
                        && s.revision == ticket.revision
                        && s.url.as_deref() == Some(ticket.url.as_str())
                        && s.owner == ticket.owner
                })
                .ok_or(LibraryError::Stale)?;
            source.entries = entries;
            source.resources = resources;
            source.revision = source.revision.checked_add(1).ok_or(LibraryError::Stale)?;
            repair_selection(s);
            Ok(())
        })
    }
    pub fn retain_account(&self, owner: Option<&str>) -> Result<(), LibraryError> {
        self.change(|s| {
            retain_owner(s, owner);
            Ok(())
        })
    }
    pub(crate) fn account_value(store: &Store, owner: Option<&str>) -> Result<Value, LibraryError> {
        let mut state = read(store)?;
        retain_owner(&mut state, owner);
        state.version = 1;
        serde_json::to_value(state).map_err(|_| LibraryError::Storage)
    }
}
fn retain_owner(state: &mut State, owner: Option<&str>) {
    state
        .sources
        .retain(|s| s.kind != SourceKind::Official || s.owner.as_deref() == owner);
    repair_selection(state);
}
fn repair_selection(s: &mut State) {
    let ids = s
        .sources
        .iter()
        .flat_map(|s| &s.entries)
        .map(|e| e.id.as_str())
        .collect::<BTreeSet<_>>();
    if s.selected.as_deref().is_none_or(|v| !ids.contains(v)) {
        s.selected = s
            .sources
            .iter()
            .flat_map(|s| &s.entries)
            .next()
            .map(|e| e.id.clone());
    }
    s.favorites.retain(|id| ids.contains(id.as_str()));
}
fn read(store: &Store) -> Result<State, LibraryError> {
    let Some(raw) = store.get(STORAGE_KEY) else {
        if store.is_locked(STORAGE_KEY) {
            return Err(LibraryError::Storage);
        }
        return Ok(State {
            version: 1,
            ..State::default()
        });
    };
    let state: State = serde_json::from_value(raw).map_err(|_| LibraryError::Corrupt)?;
    if state.version != 1 {
        return Err(LibraryError::Corrupt);
    }
    Ok(state)
}
fn random_id() -> Result<String, LibraryError> {
    let mut b = [0; 16];
    getrandom::fill(&mut b).map_err(|_| LibraryError::Storage)?;
    Ok(b.iter().map(|v| format!("{v:02x}")).collect())
}
fn clean(s: &str) -> String {
    s.chars()
        .filter(|c| {
            !c.is_control() && !matches!(*c,'\u{202a}'..='\u{202e}'|'\u{2066}'..='\u{2069}')
        })
        .take(120)
        .collect::<String>()
        .trim()
        .into()
}
fn make_entries(
    source: &str,
    bytes: &[u8],
    strict: bool,
) -> Result<(Vec<StoredEntry>, Option<Value>), LibraryError> {
    let batch = parse_subscription(bytes).map_err(|_| LibraryError::Invalid)?;
    if batch.profiles.is_empty() || (strict && batch.rejected > 0) {
        return Err(LibraryError::Invalid);
    }
    let mut occurrences = BTreeMap::<String, usize>::new();
    let mut entries = vec![];
    let mut resources = None;
    for profile in batch.profiles {
        let (name, document, identity) = match profile {
            Profile::Json(p) => {
                if resources.is_none() {
                    resources = p.backend_resources().cloned();
                }
                let name = p.summary().name.clone();
                let v = p.backend_document().clone();
                let endpoint_ids = v["outbounds"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .map(|o| {
                        json!([
                            o.get("tag"),
                            o.get("protocol"),
                            o.get("type"),
                            o.get("server"),
                            o.pointer("/settings/vnext/0/address"),
                            o.pointer("/settings/servers/0/address")
                        ])
                    })
                    .collect::<Vec<_>>();
                let identity = serde_json::to_string(&json!([name, endpoint_ids]))
                    .map_err(|_| LibraryError::Invalid)?;
                (name, Document::Json(v), identity)
            }
            Profile::Awg(p) => {
                let name = clean(&p.name);
                let identity = format!("{name}|{}|{}", p.host, p.port);
                let document = Document::Awg {
                    name: name.clone(),
                    ini: p.backend_ini().into(),
                };
                (name, document, identity)
            }
        };
        let n = occurrences.entry(identity.clone()).or_default();
        let id = format!(
            "profile:{:x}",
            Sha256::digest(format!("{source}\0{identity}\0{n}"))
        );
        *n += 1;
        let revision = format!(
            "{:x}",
            Sha256::digest(serde_json::to_vec(&document).map_err(|_| LibraryError::Invalid)?)
        );
        entries.push(StoredEntry {
            id,
            name,
            revision,
            document,
        });
    }
    Ok((entries, resources))
}
