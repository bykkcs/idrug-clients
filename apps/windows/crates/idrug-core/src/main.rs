use idrug_core::config::{import_json, MAX_IMPORT_BYTES};
use serde_json::json;
use std::{
    fs::File,
    io::{self, Read},
    process::ExitCode,
};

fn main() -> ExitCode {
    match inspect() {
        Ok(()) => ExitCode::SUCCESS,
        Err(message) => {
            eprintln!("{message}");
            ExitCode::FAILURE
        }
    }
}

fn inspect() -> Result<(), String> {
    let args: Vec<_> = std::env::args().skip(1).collect();
    if args.len() != 2 || args[0] != "inspect-json" {
        return Err("Использование: idrug-core inspect-json <файл.json | ->".into());
    }
    let input: Box<dyn Read> = if args[1] == "-" {
        Box::new(io::stdin())
    } else {
        Box::new(File::open(&args[1]).map_err(|_| "Не удалось открыть файл конфигурации")?)
    };
    let mut bytes = Vec::new();
    input
        .take(MAX_IMPORT_BYTES as u64 + 1)
        .read_to_end(&mut bytes)
        .map_err(|_| "Не удалось прочитать конфигурацию")?;
    let batch = import_json(&bytes).map_err(|e| e.to_string())?;
    let summaries: Vec<_> = batch.profiles.iter().map(|p| p.summary()).collect();
    println!(
        "{}",
        serde_json::to_string_pretty(&json!({"profiles": summaries, "issues": batch.issues,
        "execution_validated": false, "tun_verified": false}))
        .map_err(|_| "Ошибка формирования результата")?
    );
    if batch.profiles.is_empty() {
        return Err("Поддерживаемых JSON-профилей не найдено".into());
    }
    Ok(())
}
