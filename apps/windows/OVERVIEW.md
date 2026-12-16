# iDRUG Connections Rust 0.1.6

> Сохранённый обзор до стандартизации репозитория. Актуальные инструкции —
> в [README.md](README.md), [docs/BUILD.md](docs/BUILD.md) и [docs/RELEASE.md](docs/RELEASE.md).
> Старые версии, пути и заявления о готовности требуют отдельной проверки.

Нативный Windows VPN-клиент на Rust/Iced, без Electron/Chromium/WebView.
Тестовая сборка; полная готовность заменить старый Electron ещё не подтверждена.
Исходный клиент и его пользовательские данные сохранены.

Запуск готового пакета: `idrug-desktop.exe` рядом с папкой `cores`.
Windows 10/11 x64. Установщик создаёт отдельное приложение Rust.
Инструкция и диагностика: [RUNNING.md](packaging/RUNNING.md).

Общие модули Connection, Account и Profile Library используются GUI и CLI.
Реализованы игровой Hysteria 2 через Xray, реальный Windows TUN через UAC-брокер,
проверки HTTPS/UDP/DNS, жизненный цикл и cleanup, авторизация, подписки,
импорт JSON/URI/Base64, DPAPI и legacy migration, устройства/семья/
рефералы/оплата/поддержка, split routing, трей и настройки запуска.

Текущий статус с ограничениями: [STATUS](docs/STATUS-2026-11-08.md).
Исправления статусов и движения: [HOTFIX 0.1.3](docs/HOTFIX-0.1.3.md).
Владелец проверяет реальные подключения самостоятельно; агент их не запускает.
Offline-fixture и автоматические тесты не являются испытанием TUN.

Проверки workspace:

```sh
cargo fmt --all -- --check
cargo clippy --workspace --all-targets -- -D warnings
cargo test --workspace
cargo build --workspace --release
```

GNU Windows cross build в подготовленной WSL-среде:

```sh
CARGO_BUILD_JOBS=2 tools/build-windows-runtime.sh -p idrug-desktop --release
python3 tools/package-windows.py --cores-dir /path/to/verified/cores
```

Скрипт использует MinGW в `toolchains/mingw`, NSIS в `toolchains/nsis`.
Они не включены в архив исходников; это инструменты сборки. Ядра из
`resources/windows-cores.json` проверяются по закреплённым SHA256.
Private update key и данные пользователя никогда не входят в пакет.

Превью без аккаунта, сети и Connection:

```sh
cargo run -p idrug-desktop -- --visual-fixture
```

В отдельном CLI `idrug-runtime.exe --diagnostics` экспортирует журналы с
фильтрацией секретов. Команда `--connect FILE` изменяет сеть через TUN;
не использовать её для безвредной диагностики.
