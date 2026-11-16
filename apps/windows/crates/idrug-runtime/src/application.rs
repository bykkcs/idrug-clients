//! Shared composition and non-destructive Electron migration.
use crate::{
    account::Account,
    api::ApiError,
    connection::{Connection, CoreBundle},
    http::HttpsTransport,
    library::{Library, STORAGE_KEY},
    store::{Cipher, Dpapi, ElectronMigrationCipher, Store},
};
use serde_json::json;
use std::{
    collections::BTreeMap,
    path::PathBuf,
    sync::{Arc, Mutex},
};

pub const SENSITIVE_KEYS: &[&str] = &[
    "jwt",
    "profile",
    "subscriptionUrl",
    "configsRaw",
    "selectedVlessRaw",
    "vlessRaw",
    "vlessProfile",
    "awgConfig",
    "deviceId",
    "externalSubscriptions",
    "supportGuestToken",
    STORAGE_KEY,
];
pub struct Application {
    pub store: Arc<Mutex<Store>>,
    pub account: Arc<Account>,
    pub library: Library,
    pub connection: Connection,
    pub root: PathBuf,
    pub support: Arc<crate::support::SupportClient>,
    _instance: std::fs::File,
    pub updates: tokio::sync::Mutex<crate::updater::Updater>,
}
impl Application {
    pub fn load() -> Result<Self, String> {
        let appdata = std::env::var_os("APPDATA")
            .map(PathBuf::from)
            .ok_or("Для защищённого хранения требуется Windows APPDATA")?;
        let root = appdata.join("idrug-connections-rust");
        std::fs::create_dir_all(&root).map_err(|_| "Не удалось открыть каталог приложения")?;
        let mut options = std::fs::OpenOptions::new();
        options.read(true).write(true).create(true).truncate(false);
        #[cfg(windows)]
        {
            use std::os::windows::fs::OpenOptionsExt;
            options.share_mode(0);
        }
        let instance = options
            .open(root.join("instance.lock"))
            .map_err(|_| "Приложение уже открыто. Закройте второй экземпляр.")?;
        crate::diagnostics::init(&root);
        let path = root.join("state.json");
        let cipher: Arc<dyn Cipher> = Arc::new(Dpapi);
        let keys = SENSITIVE_KEYS
            .iter()
            .map(|s| s.to_string())
            .collect::<Vec<_>>();
        let legacy = appdata.join("idrug-connections-pc/state.json");
        let mut store = if !path.exists() && legacy.is_file() {
            let old = Store::load(
                legacy,
                Arc::new(ElectronMigrationCipher::from_idrug_profile(&appdata)),
                keys.clone(),
            )
            .map_err(|e| e.to_string())?;
            if old.locked_count() > 0 {
                return Err("Старый профиль содержит недоступные секреты; миграция остановлена, исходные файлы сохранены".into());
            }
            old.migrate_to(path, cipher.clone())
                .map_err(|e| e.to_string())?
        } else {
            Store::load(path, cipher, keys).map_err(|e| e.to_string())?
        };
        if store.get("deviceId").is_none() {
            let mut b = [0; 24];
            getrandom::fill(&mut b).map_err(|_| "Недоступна криптографическая случайность")?;
            let id = crate::system::machine_device_id().unwrap_or_else(|| {
                format!(
                    "win-{}",
                    b.iter().map(|v| format!("{v:02x}")).collect::<String>()
                )
            });
            store
                .set_many(BTreeMap::from([("deviceId".into(), json!(id))]))
                .map_err(|e| e.to_string())?;
        }
        if store.get("userId").is_none() {
            if let Some(id) = store
                .get("profile")
                .and_then(|p| crate::public_profile::identity(&p))
            {
                store
                    .set_many(BTreeMap::from([("userId".into(), json!(id))]))
                    .map_err(|e| e.to_string())?;
            }
        }
        // Ensure existing installations migrate default "all" profile from Global to Smart
        migrate_smart_default(&mut store);
        let store = Arc::new(Mutex::new(store));
        let library = Library::new(store.clone()).map_err(|e| e.to_string())?;
        migrate_library(&store, &library)?;
        let connection = Connection::new(
            CoreBundle::discover().map_err(|e| e.to_string())?,
            root.join("sessions"),
        );
        let transport = Arc::new(HttpsTransport::new().map_err(|e| e.to_string())?);
        let account = Arc::new(
            Account::new(connection.clone(), store.clone(), transport)
                .map_err(|e| e.to_string())?,
        );
        let watched = account.clone();
        let mut changes = account.api().session.subscribe();
        tokio::spawn(async move {
            let mut previously_signed_in = watched.signed_in();
            while changes.changed().await.is_ok() {
                let signed_in = watched.signed_in();
                let expired = previously_signed_in && !signed_in;
                previously_signed_in = signed_in;
                if expired {
                    let _ = watched.logout().await;
                }
            }
        });
        let support = Arc::new(crate::support::SupportClient::new(
            account.api().clone(),
            account.api().session.clone(),
            Arc::new(HttpsTransport::new().map_err(|e| e.to_string())?),
            Arc::new(crate::support::StoreGuestVault {
                store: store.clone(),
            }),
        ));
        Ok(Self {
            store,
            account,
            library,
            connection,
            root,
            support,
            _instance: instance,
            updates: tokio::sync::Mutex::new(crate::updater::Updater::default()),
        })
    }
}

fn migrate_smart_default(store: &mut Store) {
    if store.get("smartDefaultMigratedV12") == Some(json!(true)) {
        return;
    }
    let mut updates = BTreeMap::from([("smartDefaultMigratedV12".into(), json!(true))]);
    if let Some(mut pol) = store
        .get("networkPolicy")
        .and_then(|v| serde_json::from_value::<crate::connection::NetworkPolicy>(v).ok())
    {
        pol.website_mode = crate::connection::plan::WebsiteMode::Smart;
        pol.smart_rules = None;
        updates.insert("networkPolicy".into(), json!(pol));
    }
    if let Some(mut list) = store
        .get("nativeSplitProfiles")
        .and_then(|v| serde_json::from_value::<Vec<crate::preferences::SplitProfile>>(v).ok())
    {
        for p in &mut list {
            if p.id == "all" {
                p.policy.website_mode = crate::connection::plan::WebsiteMode::Smart;
                p.policy.smart_rules = None;
            }
        }
        updates.insert("nativeSplitProfiles".into(), json!(list));
    }
    let _ = store.set_many(updates);
}

fn migrate_library(store: &Arc<Mutex<Store>>, library: &Library) -> Result<(), String> {
    let s = store.lock().map_err(|_| "Хранилище недоступно")?;
    if s.get("rustLibraryMigrated") == Some(json!(true)) {
        return Ok(());
    }
    let sources = s
        .get("externalSubscriptions")
        .and_then(|v| v.as_array().cloned())
        .unwrap_or_default();
    let official = s
        .get("configsRaw")
        .and_then(|v| v.as_array().cloned())
        .unwrap_or_default();
    let owner = s.get("userId").and_then(|v| v.as_str().map(str::to_owned));
    let url = s
        .get("subscriptionUrl")
        .and_then(|v| v.as_str().map(str::to_owned));
    drop(s);
    for source in sources {
        let name = source["name"].as_str().unwrap_or("Импорт из Electron");
        let raws = source["configsRaw"]
            .as_array()
            .or_else(|| source["raws"].as_array())
            .cloned()
            .unwrap_or_default();
        let raw = serde_json::to_vec(&raws).map_err(|_| "Не удалось прочитать старые профили")?;
        if raws.is_empty() {
            continue;
        }
        if source["kind"] == "remote" {
            library
                .add_source(
                    name,
                    crate::library::SourceKind::Remote,
                    source["url"].as_str().map(str::to_owned),
                    None,
                    &raw,
                )
                .map_err(|e| e.to_string())?;
        } else {
            library.import(name, &raw).map_err(|e| e.to_string())?;
        }
    }
    if !official.is_empty() {
        let bytes =
            serde_json::to_vec(&official).map_err(|_| "Не удалось прочитать старые профили")?;
        if owner.is_some() && url.is_some() {
            library
                .add_source(
                    "iDRUG",
                    crate::library::SourceKind::Official,
                    url,
                    owner,
                    &bytes,
                )
                .map_err(|e| e.to_string())?;
        } else {
            library
                .import("Импорт из Electron", &bytes)
                .map_err(|e| e.to_string())?;
        }
    }
    store
        .lock()
        .map_err(|_| "Хранилище недоступно")?
        .set_many(BTreeMap::from([(
            "rustLibraryMigrated".into(),
            json!(true),
        )]))
        .map_err(|e| e.to_string())?;
    Ok(())
}

pub fn open_url(value: &str) -> Result<(), ApiError> {
    let url = url::Url::parse(value).map_err(|_| ApiError::InvalidInput)?;
    if url.scheme() != "https" || !url.username().is_empty() || url.password().is_some() {
        return Err(ApiError::InvalidInput);
    }
    #[cfg(windows)]
    {
        use std::os::windows::ffi::OsStrExt;
        let verb = "open\0".encode_utf16().collect::<Vec<_>>();
        let path = std::ffi::OsStr::new(value)
            .encode_wide()
            .chain(Some(0))
            .collect::<Vec<_>>();
        let result = unsafe {
            windows_sys::Win32::UI::Shell::ShellExecuteW(
                std::ptr::null_mut(),
                verb.as_ptr(),
                path.as_ptr(),
                std::ptr::null(),
                std::ptr::null(),
                1,
            )
        };
        if (result as isize) <= 32 {
            return Err(ApiError::IdentityUnavailable);
        }
    }
    #[cfg(not(windows))]
    {
        std::process::Command::new("xdg-open")
            .arg(value)
            .spawn()
            .map_err(|_| ApiError::IdentityUnavailable)?;
    }
    Ok(())
}

impl std::fmt::Debug for Application {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("Application([private state])")
    }
}
impl Application {
    pub async fn import(&self, text: &str) -> Result<(), String> {
        if text.trim().starts_with("https://") {
            let url =
                crate::subscription_fetch::normalize(text.trim()).map_err(|e| e.to_string())?;
            let bytes = crate::subscription_fetch::fetch(url.as_str(), BTreeMap::new())
                .await
                .map_err(|e| e.to_string())?;
            self.library
                .add_source(
                    url.host_str().unwrap_or("Подписка"),
                    crate::library::SourceKind::Remote,
                    Some(url.to_string()),
                    None,
                    &bytes,
                )
                .map_err(|e| e.to_string())?;
        } else {
            self.library
                .import("Импорт", text.as_bytes())
                .map_err(|e| e.to_string())?;
        }
        Ok(())
    }
    pub async fn refresh_external(&self) -> Result<(), String> {
        for source in self.library.sources().map_err(|e| e.to_string())? {
            if source.kind == crate::library::SourceKind::Remote {
                let ticket = self
                    .library
                    .begin_refresh(&source.id)
                    .map_err(|e| e.to_string())?;
                let bytes = crate::subscription_fetch::fetch(ticket.url(), BTreeMap::new())
                    .await
                    .map_err(|e| e.to_string())?;
                self.library
                    .commit_refresh(ticket, &bytes)
                    .map_err(|e| e.to_string())?;
            }
        }
        Ok(())
    }
}

impl Application {
    pub async fn sync_routing_rules(
        &self,
    ) -> Result<crate::connection::plan::SmartRules, String> {
        use crate::{
            connection::plan::SmartRules,
            http::{Method, Request, Transport},
        };
        let response = HttpsTransport::new()
            .map_err(|e| e.to_string())?
            .execute(Request {
                url: url::Url::parse("https://idrug.pw/api/v1/routing/rules")
                    .map_err(|_| "Некорректный адрес правил")?,
                method: Method::Get,
                headers: BTreeMap::new(),
                body: None,
                timeout: std::time::Duration::from_secs(20),
                limit: crate::http::MAX_RESPONSE,
            })
            .await
            .map_err(|e| e.to_string())?;
        if response.status != 200 {
            return Err("Правила Smart временно недоступны.".into());
        }
        let value: serde_json::Value =
            serde_json::from_slice(&response.body).map_err(|_| "Некорректные правила Smart")?;
        let parsed: SmartRules = serde_json::from_value(value["proxyCurrent"].clone())
            .map_err(|_| "Некорректные правила Smart")?;
        parsed.validate().map_err(|e| e.to_string())?;
        self.store
            .lock()
            .map_err(|_| "Хранилище занято")?
            .set_many(BTreeMap::from([("routingRules".into(), value)]))
            .map_err(|e| e.to_string())?;
        Ok(parsed)
    }

    pub async fn connection_policy(
        &self,
        mut policy: crate::connection::NetworkPolicy,
    ) -> Result<crate::connection::NetworkPolicy, String> {
        use crate::connection::plan::{SmartRules, WebsiteMode};
        if policy.website_mode != WebsiteMode::Smart {
            return Ok(policy);
        }
        let cached = self
            .store
            .lock()
            .map_err(|_| "Хранилище занято")?
            .get("routingRules");
        let mut rules = cached
            .as_ref()
            .and_then(|v| v.get("proxyCurrent").or(Some(v)))
            .cloned()
            .and_then(|v| serde_json::from_value::<SmartRules>(v).ok())
            .filter(|r| {
                r.validate().is_ok()
                    && (!r.domain_suffixes.is_empty() || !r.domain_keywords.is_empty())
            });
        if rules.is_none() {
            rules = match self.sync_routing_rules().await {
                Ok(fresh) => Some(fresh),
                Err(_) => Some(SmartRules::default_fallback()),
            };
        }
        policy.smart_rules = rules;
        Ok(policy)
    }
}
