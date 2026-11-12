use idrug_core::{catalog::*, config::*};

fn entry(id: &str, name: &str, group: Group, favorite: bool) -> CatalogEntry {
    CatalogEntry {
        profile: ProfileSummary {
            id: id.into(),
            name: name.into(),
            engine: Engine::Xray,
            endpoint_count: 1,
            has_balancer: false,
        },
        group,
        source_name: "iDRUG".into(),
        country: None,
        favorite,
        available: true,
    }
}

#[test]
fn active_then_favorites_then_groups_with_stable_order() {
    let entries = vec![
        entry("import", "Внешнее", Group::Imported, false),
        entry("auto", "Лучший", Group::Automatic, false),
        entry("favorite", "Испания", Group::Locations, true),
        entry("active", "Германия", Group::Locations, false),
    ];
    let result = organize(entries, Some("active"));
    assert_eq!(
        result
            .iter()
            .map(|e| e.profile.id.as_str())
            .collect::<Vec<_>>(),
        vec!["active", "favorite", "auto", "import"]
    );
    assert_eq!(
        organize(result.clone(), Some("active"))
            .iter()
            .map(|e| &e.profile.id)
            .collect::<Vec<_>>(),
        result.iter().map(|e| &e.profile.id).collect::<Vec<_>>()
    );
}

#[test]
fn duplicates_do_not_fill_the_list() {
    let e = entry("same", "Германия", Group::Locations, false);
    assert_eq!(organize(vec![e.clone(), e], None).len(), 1);
}
