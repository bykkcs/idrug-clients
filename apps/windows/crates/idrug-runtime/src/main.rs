use idrug_runtime::store::{Cipher, Dpapi, Store};
use serde_json::json;
use std::{collections::BTreeMap, process::ExitCode, sync::Arc};

fn main() -> ExitCode {
    if matches!(std::env::args().nth(1).as_deref(), Some("--version" | "-V")) {
        println!("idrug-runtime {}", env!("CARGO_PKG_VERSION"));
        return ExitCode::SUCCESS;
    }
    if std::env::args().nth(1).as_deref() == Some("--installer-core-mask") {
        // A signature bit distinguishes valid masks from process/CLI failures.
        let mask = idrug_runtime::connection::CoreBundle::discover()
            .map(|bundle| bundle.installer_reuse_mask())
            .unwrap_or(0);
        return ExitCode::from(64 | mask);
    }
    if let Some(code) = idrug_runtime::connection::broker_entry() {
        return code;
    }
    if matches!(
        std::env::args().nth(1).as_deref(),
        Some("--connect" | "--validate" | "--proxy-check")
    ) {
        return connection_cli();
    }
    let result = match std::env::args().nth(1).as_deref() {
        #[cfg(windows)]
        Some("--split-self-test") => idrug_runtime::control_runtime()
            .map_err(Into::into)
            .and_then(|rt| rt.block_on(idrug_runtime::connection::split_check::run())),
        Some("--self-test") => self_test(),
        Some("--migration-check") => migration_check(),
        Some("--account-check") => account_check(),
        Some("--diagnostics") => diagnostics_export(),
        Some("--network-check") => {
            idrug_runtime::connection::network_snapshot().map_err(|e| e.into())
        }
        Some("--probe-existing-tun") => existing_tun_check(),
        Some("--check-profile-latencies") => check_profile_latencies(),
        Some("--proxy-check-saved") => proxy_check_saved(),
        Some("--proxy-check-gaming") => proxy_check_gaming(),
        Some("--account-contract") => account_contract(),
        _ => {
            eprintln!("iDRUG: --self-test | --migration-check | --account-check | --diagnostics | --validate FILE | --proxy-check FILE | --proxy-check-saved | --connect FILE");
            return ExitCode::FAILURE;
        }
    };
    match result {
        Ok(result) => {
            println!("{result}");
            ExitCode::SUCCESS
        }
        Err(error) => {
            eprintln!("{error}");
            ExitCode::FAILURE
        }
    }
}

fn migration_check() -> Result<serde_json::Value, Box<dyn std::error::Error>> {
    let appdata = std::env::var_os("APPDATA").ok_or("Windows APPDATA unavailable")?;
    let appdata = std::path::PathBuf::from(appdata);
    let source = appdata.join("idrug-connections-pc/state.json");
    if !source.is_file() {
        return Ok(json!({"legacy_profile_found":false,"files_changed":false}));
    }
    let cipher =
        Arc::new(idrug_runtime::store::ElectronMigrationCipher::from_idrug_profile(&appdata));
    let keys = [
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
    ]
    .map(str::to_owned);
    let store = Store::load(source, cipher, keys)?;
    Ok(
        json!({"legacy_profile_found":true,"locked_values":store.locked_count(),"jwt_readable":store.get("jwt").is_some(),
        "device_id_readable":store.get("deviceId").is_some(),"profile_readable":store.get("profile").is_some(),
        "files_changed":false,"network_requests":false,"secrets_printed":false}),
    )
}

fn self_test() -> Result<serde_json::Value, Box<dyn std::error::Error>> {
    let cipher = Arc::new(Dpapi);
    let plain = b"iDRUG Windows DPAPI roundtrip -- synthetic test data";
    let encrypted = cipher.seal(plain)?;
    let opened = cipher.open(&encrypted)?;
    if opened.as_slice() != plain || encrypted.windows(plain.len()).any(|w| w == plain) {
        return Err("DPAPI roundtrip failed".into());
    }
    let mut random = [0u8; 8];
    getrandom::fill(&mut random).map_err(|_| "CSPRNG unavailable")?;
    let path = std::env::temp_dir().join(format!(
        "idrug-rust-selftest-{}-{:x}",
        std::process::id(),
        u64::from_ne_bytes(random)
    ));
    std::fs::create_dir(&path)?;
    let file = path.join("state.json");
    let result = (|| -> Result<_, Box<dyn std::error::Error>> {
        let mut store = Store::load(file.clone(), cipher.clone(), ["jwt".into()])?;
        store.set_many(BTreeMap::from([
            ("jwt".into(), json!("synthetic-token-only")),
            ("theme".into(), json!("dark")),
        ]))?;
        let before = std::fs::read(&file)?;
        store.set_many(BTreeMap::from([
            ("jwt".into(), json!("replacement-token-only")),
            ("theme".into(), json!("light")),
        ]))?;
        let after = std::fs::read(&file)?;
        if before == after
            || store.backup_write_failed
            || std::fs::read(path.join("state.json.bak"))? != after
        {
            return Err("Encrypted replacement was not committed to both copies".into());
        }
        for bytes in [&before, &after] {
            for value in ["synthetic-token-only", "replacement-token-only"] {
                if bytes.windows(value.len()).any(|w| w == value.as_bytes()) {
                    return Err("Secret was written as plaintext".into());
                }
            }
        }
        let restored = Store::load(file.clone(), cipher.clone(), ["jwt".into()])?;
        if restored.recovered_backup
            || restored.get("jwt") != Some(json!("replacement-token-only"))
            || restored.get("theme") != Some(json!("light"))
        {
            return Err("Encrypted store roundtrip failed".into());
        }
        // Corrupt only the synthetic file in this uniquely owned directory.
        std::fs::write(&file, b"{")?;
        let fallback = Store::load(file.clone(), cipher, ["jwt".into()])?;
        if !fallback.recovered_backup
            || fallback.get("jwt") != Some(json!("replacement-token-only"))
        {
            return Err("Backup recovery failed".into());
        }
        Ok(
            json!({"version":env!("CARGO_PKG_VERSION"),"platform":std::env::consts::OS,"dpapi_roundtrip":true,"encrypted_store_roundtrip":true,
            "atomic_replace":true,"backup_recovery":true,"tun_started":false,"system_service_changed":false}),
        )
    })();
    if path
        .file_name()
        .and_then(|n| n.to_str())
        .is_some_and(|n| n.starts_with("idrug-rust-selftest-"))
    {
        let _ = std::fs::remove_dir_all(&path);
    }
    result
}

fn connection_cli() -> ExitCode {
    let runtime = match idrug_runtime::control_runtime() {
        Ok(r) => r,
        Err(_) => return ExitCode::FAILURE,
    };
    let result=runtime.block_on(async {
        use idrug_runtime::connection::{self,CoreBundle,NetworkPolicy,Request,Phase};
        let args=std::env::args().collect::<Vec<_>>();let file=args.get(2).ok_or("Укажите файл профиля после --connect/--validate")?;
        let bytes=zeroize::Zeroizing::new(idrug_runtime::subscription_fetch::read_import_file(std::path::Path::new(file))?);
        let batch=idrug_core::subscription::parse_subscription(bytes.as_bytes()).map_err(|e|e.to_string())?;
        drop(bytes);
        let bundle=if let Some(root)=args.windows(2).find(|v|v[0]=="--core-dir"){CoreBundle::new(root[1].clone().into())}else{CoreBundle::discover()}.map_err(|e|e.to_string())?;
        let root=std::env::temp_dir().join("idrug-rust-runtime");
        let mut policy = NetworkPolicy::default();
        if let Some(flag) = args.iter().position(|arg| arg == "--include") {
            let exe = args.get(flag + 1).ok_or("Expected executable name after --include")?;
            policy.split_mode = connection::plan::SplitMode::Only;
            policy.apps = vec![exe.clone()];
            policy.validate().map_err(|e|e.to_string())?;
        }
        if args[1]=="--validate" {
            if batch.rejected != 0 || batch.profiles.is_empty() {
                return Err(format!("В файле есть неподдерживаемые профили. Принято {}, отклонено {}",batch.profiles.len(),batch.rejected));
            }
            let count=batch.profiles.len();
            for (index,profile) in batch.profiles.into_iter().enumerate() {
                connection::validate(bundle.clone(),root.clone(),Request{profile,policy:policy.clone()})
                    .await.map_err(|e|format!("Профиль {} из {}. {e}",index+1,count))?;
            }
            println!("{}",json!({"native_config_valid":true,"profiles_validated":count,"tun_started":false}));
            return Ok::<(),String>(());
        }
        let profile=batch.profiles.into_iter().next().ok_or("В файле нет поддерживаемого профиля")?;
        let request=Request{profile,policy};
        if args[1]=="--proxy-check"{connection::probe_profile(bundle,root,request).await.map_err(|e|e.to_string())?;println!("{}",json!({"proxy_https":true,"proxy_udp":true,"resources_reaped":true,"tun_started":false}));return Ok::<(),String>(());}
        let connection=connection::Connection::new(bundle,root);let mut statuses=connection.subscribe();connection.connect(request).map_err(|e|e.to_string())?;
        let duration=args.windows(2).find(|v|v[0]=="--duration").and_then(|v|v[1].parse::<u64>().ok()).unwrap_or(3600).clamp(1,86400);
        let deadline=tokio::time::sleep(std::time::Duration::from_secs(duration));tokio::pin!(deadline);
        loop {tokio::select!{_=tokio::signal::ctrl_c()=>break,_=&mut deadline=>break,changed=statuses.changed()=>{if changed.is_err(){break;}let status=statuses.borrow_and_update().clone();println!("{}",serde_json::to_string(&status).map_err(|_|"Ошибка состояния")?);if status.phase==Phase::Failed{connection.disconnect().await.map_err(|e|e.to_string())?;return Err(status.error.unwrap_or_else(||"Ошибка подключения".into()));}}}}
        connection.disconnect().await.map_err(|e|e.to_string())?;println!("{}",serde_json::to_string(&connection.status()).map_err(|_|"Ошибка состояния")?);Ok(())
    });
    match result {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("{e}");
            ExitCode::FAILURE
        }
    }
}

fn account_check() -> Result<serde_json::Value, Box<dyn std::error::Error>> {
    let rt = idrug_runtime::control_runtime()?;
    rt.block_on(async {
        let app=idrug_runtime::application::Application::load().map_err(std::io::Error::other)?;
        let signed_in=app.account.signed_in();
        if !signed_in{return Ok(json!({"cached_account":false,"tun_started":false}));}
        let profile=app.account.refresh().await?;
        Ok(json!({"cached_account":true,"server_identity_verified":profile["user"]["id"].is_string()||profile["user"]["id"].is_number(),"profile_count":app.library.entries()?.len(),"legacy_files_changed":false,"secrets_printed":false,"tun_started":false}))
    })
}

fn account_contract() -> Result<serde_json::Value, Box<dyn std::error::Error>> {
    idrug_runtime::control_runtime()?.block_on(async {
        let app=idrug_runtime::application::Application::load().map_err(std::io::Error::other)?;
        let identity=app.account.user_id();
        let value=app.account.api().profile().await?;
        let compatibility=app.account.api().json("/api/me",idrug_runtime::http::Method::Get,None).await?;
        let compat_id=compatibility.pointer("/user/id").and_then(|v|v.as_str().map(str::to_owned).or_else(||v.as_u64().map(|n|n.to_string())));
        let compat_summary=json!({"root_keys":compatibility.as_object().map(|o|o.keys().collect::<Vec<_>>()),"user_keys":compatibility["user"].as_object().map(|o|o.keys().collect::<Vec<_>>()),"user_id_present":compat_id.is_some(),"matches":identity.as_ref().is_some_and(|i|Some(i.as_str())==compat_id.as_deref())});
        let server_id=value.pointer("/user/id").and_then(|v|v.as_str().map(str::to_owned).or_else(||v.as_u64().map(|n|n.to_string())));
        Ok(json!({"compatibility":compat_summary,"root_keys":value.as_object().map(|o|o.keys().collect::<Vec<_>>()),"user_keys":value["user"].as_object().map(|o|o.keys().collect::<Vec<_>>()),"user_id_present":server_id.is_some(),"cached_identity_matches":identity.as_ref().is_some_and(|i|Some(i.as_str())==server_id.as_deref()),"subscription_url_present":value.pointer("/subscription/subscription_url").and_then(|v|v.as_str()).is_some_and(|s|!s.is_empty()),"secrets_printed":false}))
    })
}

fn proxy_check_saved() -> Result<serde_json::Value, Box<dyn std::error::Error>> {
    idrug_runtime::control_runtime()?.block_on(async {
        let app=idrug_runtime::application::Application::load().map_err(std::io::Error::other)?;
        let entries=app.library.entries()?;
        let automatic=entries.iter().find(|e|e.kind==idrug_runtime::library::SourceKind::Official&&e.name.to_lowercase().contains("лучший")).ok_or("Актуальный автоматический профиль не найден")?;
        let profile=app.library.profile(&automatic.id)?;
        idrug_runtime::connection::probe_profile(idrug_runtime::connection::CoreBundle::discover()?,app.root.join("sessions"),idrug_runtime::connection::Request{profile,policy:idrug_runtime::connection::NetworkPolicy::default()}).await?;
        Ok(json!({"profile_kind":"official_automatic","proxy_https":true,"proxy_udp":true,"resources_reaped":true,"tun_started":false,"secrets_printed":false}))
    })
}

fn diagnostics_export() -> Result<serde_json::Value, Box<dyn std::error::Error>> {
    idrug_runtime::control_runtime()?.block_on(async {
        let app = idrug_runtime::application::Application::load().map_err(std::io::Error::other)?;
        let path = idrug_runtime::diagnostics::export(&app)
            .await
            .map_err(std::io::Error::other)?;
        Ok(json!({"path":path,"secrets_included":false,"tun_started":false}))
    })
}

fn existing_tun_check() -> Result<serde_json::Value, Box<dyn std::error::Error>> {
    idrug_runtime::control_runtime()?.block_on(async{
        let evidence=idrug_runtime::connection::probe_existing_tun().await?;
        Ok(json!({"evidence":evidence,"adapter_created":false,"routes_changed":false,"processes_started":false}))
    })
}

fn check_profile_latencies() -> Result<serde_json::Value, Box<dyn std::error::Error>> {
    idrug_runtime::control_runtime()?.block_on(async {
        let app = idrug_runtime::application::Application::load().map_err(std::io::Error::other)?;
        let results = idrug_runtime::latency::measure_latencies(Arc::new(app)).await
            .map_err(std::io::Error::other)?;
        let responses = results.values().filter(|value| value.is_some()).count();
        Ok(json!({"profiles":results.len(), "responded":responses, "failed":results.len()-responses}))
    })
}

fn proxy_check_gaming() -> Result<serde_json::Value, Box<dyn std::error::Error>> {
    idrug_runtime::control_runtime()?.block_on(async{
        let app=idrug_runtime::application::Application::load().map_err(std::io::Error::other)?;
        let profile=app.account.fresh_gaming_profile().await?;
        idrug_runtime::connection::probe_profile(idrug_runtime::connection::CoreBundle::discover()?,app.root.join("sessions"),idrug_runtime::connection::Request{profile,policy:idrug_runtime::connection::NetworkPolicy::default()}).await?;
        Ok(json!({"profile_kind":"official_gaming_hysteria2","proxy_https":true,"proxy_udp":true,"resources_reaped":true,"tun_started":false,"secrets_printed":false}))
    })
}
