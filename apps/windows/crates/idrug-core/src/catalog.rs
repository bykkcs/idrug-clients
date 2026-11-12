use crate::config::ProfileSummary;
use serde::Serialize;
use std::collections::HashSet;

#[derive(Clone, Copy, Debug, Eq, Ord, PartialEq, PartialOrd, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Group {
    Automatic,
    Locations,
    Specialized,
    Imported,
}

#[derive(Clone, Debug, Serialize)]
pub struct CatalogEntry {
    pub profile: ProfileSummary,
    pub group: Group,
    pub source_name: String,
    pub country: Option<String>,
    pub favorite: bool,
    pub available: bool,
}

/// Presentation only. Latency never reorders the list behind the user's click
/// and does not become an automatic routing policy.
pub fn organize(entries: Vec<CatalogEntry>, active: Option<&str>) -> Vec<CatalogEntry> {
    let mut seen = HashSet::new();
    let mut entries: Vec<_> = entries
        .into_iter()
        .filter(|e| seen.insert(e.profile.id.clone()))
        .collect();
    entries.sort_by_cached_key(|e| {
        (
            active != Some(e.profile.id.as_str()),
            !e.favorite,
            e.group,
            !e.available,
            e.country.as_deref().unwrap_or("ZZ").to_uppercase(),
            e.profile.name.to_lowercase(),
            e.profile.id.clone(),
        )
    });
    entries
}
