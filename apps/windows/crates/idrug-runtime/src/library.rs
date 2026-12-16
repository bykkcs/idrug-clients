//! Durable profile documents, source identity, selection and refresh publication.
mod presentation;
mod refresh;
use crate::store::Store;
use idrug_core::subscription::{parse_subscription, Profile};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use sha2::{Digest, Sha256};
use std::{
    collections::{BTreeMap, BTreeSet},
    sync::{Arc, Mutex},
};
use thiserror::Error;

pub(crate) const SELECTION_KEY: &str = "selectedLibraryEntry";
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
    #[error("Добавьте подписку или войдите через idrug.pw")]
    Empty,
    #[error("Выбранная локация недоступна. Выберите локацию в списке.")]
    NoSelection,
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
    resources: Option<Arc<Value>>,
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
    Json(Arc<Value>),
    Awg { name: String, ini: String },
}
impl Document {
    fn profile(&self, resources: Option<&Arc<Value>>) -> Result<Profile, LibraryError> {
        let Self::Json(document) = self else {
            return Err(LibraryError::Invalid);
        };
        let mut imported =
            idrug_core::config::ImportedProfile::from_shared_document(document.clone())
                .map_err(|_| LibraryError::Corrupt)?;
        if let Some(resources) = resources {
            imported = imported.with_resources(Arc::clone(resources));
        }
        Ok(Profile::Json(imported))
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
/// Equality token for results measured against an exact profile document.
/// A digest including credentials must never be shown in diagnostics or JSON.
#[derive(Clone, Default, PartialEq, Eq)]
pub struct ProfileRevision(String);

impl std::fmt::Debug for ProfileRevision {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("ProfileRevision(..)")
    }
}

#[derive(Clone, Debug, Serialize)]
pub struct Entry {
    pub id: String,
    #[serde(skip)]
    pub revision: ProfileRevision,
    pub name: String,
    pub protocol: String,
    pub location_name: String,
    pub location_key: String,
    pub profile_routes_websites: bool,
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
                            revision: ProfileRevision(e.revision.clone()),
                            name: e.name.clone(),
                            protocol,
                            location_name,
                            location_key,
                            profile_routes_websites: matches!(&e.document,Document::Json(v)
                                if crate::connection::plan::profile_routes_websites(v)),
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
        let snapshot = Arc::clone(&cache.1);
        drop(cache);
        drop(store);
        f(&snapshot)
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
            .transaction(
                BTreeMap::from([(
                    STORAGE_KEY.into(),
                    serde_json::to_value(&state).map_err(|_| LibraryError::Storage)?,
                )]),
                &[SELECTION_KEY],
            )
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
        let id = random_id::<16>()?;
        let (entries, resources) = make_entries(bytes, kind != SourceKind::Manual)?;
        self.change(move |state| {
            if let Some(existing) = state
                .sources
                .iter()
                .find(|s| s.url.is_some() && s.url == url && s.owner == owner)
            {
                return Ok(existing.id.clone());
            }
            if kind == SourceKind::Official
                && state
                    .sources
                    .iter()
                    .any(|s| s.kind == SourceKind::Official && s.owner == owner)
            {
                // A concurrent first refresh has already created this account's source.
                return Err(LibraryError::Stale);
            }
            // Only a new library gets an initial default. A missing selection
            // in an existing library means we need an explicit user choice.
            if state.sources.is_empty() {
                state.selected = entries.first().map(|entry| entry.id.clone());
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
        self.with_state(|state| state.profile(id))
    }
    /// Resolve choice and document in one snapshot, including per-source resources.
    pub fn selected_profile(&self) -> Result<Profile, LibraryError> {
        self.with_state(|state| match state.selected.as_deref() {
            Some(id) => state.profile(id),
            None if state.sources.iter().all(|s| s.entries.is_empty()) => Err(LibraryError::Empty),
            None => Err(LibraryError::NoSelection),
        })
    }
    pub fn selected(&self) -> Result<Option<String>, LibraryError> {
        self.with_state(|s| Ok(s.selected.clone()))
    }
    pub fn select(&self, id: &str) -> Result<(), LibraryError> {
        let mut store = self.store.lock().map_err(|_| LibraryError::Storage)?;
        let mut cache = self.cache.lock().map_err(|_| LibraryError::Storage)?;
        if cache.0 != store.revision() {
            *cache = (store.revision(), Arc::new(read(&store)?));
        }
        if cache.1.selected.as_deref() == Some(id) {
            return Ok(());
        }
        if !cache
            .1
            .sources
            .iter()
            .flat_map(|s| &s.entries)
            .any(|entry| entry.id == id)
        {
            return Err(LibraryError::Stale);
        }
        store
            .set_many(BTreeMap::from([(SELECTION_KEY.into(), Value::from(id))]))
            .map_err(|_| LibraryError::Storage)?;
        Arc::make_mut(&mut cache.1).selected = Some(id.into());
        cache.0 = store.revision();
        Ok(())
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
        self.publish_refresh(ticket, None, bytes)
    }
    /// An account may rotate its subscription URL without changing the source.
    pub fn commit_official_refresh(
        &self,
        ticket: Refresh,
        owner: &str,
        url: String,
        bytes: &[u8],
    ) -> Result<(), LibraryError> {
        if ticket.owner.as_deref() != Some(owner) {
            return Err(LibraryError::Stale);
        }
        crate::subscription_fetch::normalize(&url).map_err(|_| LibraryError::Invalid)?;
        self.publish_refresh(ticket, Some(url), bytes)
    }
    fn publish_refresh(
        &self,
        ticket: Refresh,
        new_url: Option<String>,
        bytes: &[u8],
    ) -> Result<(), LibraryError> {
        let (mut entries, resources) = make_entries(bytes, true)?;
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
            if let Some(url) = new_url {
                if source.kind != SourceKind::Official {
                    return Err(LibraryError::Stale);
                }
                source.url = Some(url);
            }
            refresh::preserve_ids(&source.entries, &mut entries);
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
impl State {
    fn profile(&self, id: &str) -> Result<Profile, LibraryError> {
        for source in &self.sources {
            if let Some(entry) = source.entries.iter().find(|e| e.id == id) {
                return entry.document.profile(source.resources.as_ref());
            }
        }
        Err(LibraryError::Stale)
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
    if s.selected.as_deref().is_some_and(|v| !ids.contains(v)) {
        s.selected = None;
    }
    s.favorites.retain(|id| ids.contains(id.as_str()));
}
fn read(store: &Store) -> Result<State, LibraryError> {
    let Some(mut state) = store
        .read_secret::<State>(STORAGE_KEY)
        .map_err(|_| LibraryError::Corrupt)?
    else {
        if store.is_locked(STORAGE_KEY) {
            return Err(LibraryError::Storage);
        }
        return Ok(State {
            version: 1,
            ..State::default()
        });
    };
    if state.version != 1 {
        return Err(LibraryError::Corrupt);
    }
    for source in &mut state.sources {
        source
            .entries
            .retain(|entry| matches!(entry.document, Document::Json(_)));
    }
    if let Some(id) = store.get(SELECTION_KEY) {
        // A later click supersedes the older selection embedded in the library,
        // even when that click no longer points at an available profile.
        state.selected = id.as_str().map(str::to_owned);
    }
    repair_selection(&mut state);
    Ok(state)
}
fn random_id<const N: usize>() -> Result<String, LibraryError> {
    let mut b = [0; N];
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
    bytes: &[u8],
    strict: bool,
) -> Result<(Vec<StoredEntry>, Option<Arc<Value>>), LibraryError> {
    let batch = parse_subscription(bytes).map_err(|_| LibraryError::Invalid)?;
    if batch.profiles.is_empty() || (strict && batch.rejected > 0) {
        return Err(LibraryError::Invalid);
    }
    let mut entries = vec![];
    let mut resources = None;
    for Profile::Json(p) in batch.profiles {
        if resources.is_none() {
            resources = p.shared_resources();
        }
        let name = p.summary().name.clone();
        let document = Document::Json(p.shared_document());
        // Never recycle a removed profile's ID by position. Refresh transfers
        // existing IDs (including v1 hashes) only to unambiguous matches.
        let id = format!("profile:{}", random_id::<32>()?);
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
