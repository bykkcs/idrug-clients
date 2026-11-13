# Сборка

Команды выполняются из `apps/windows/`. Rust minimum — из `Cargo.toml` (1.88).

```sh
cargo fmt --all -- --check
cargo clippy --workspace --all-targets -- -D warnings
cargo test --workspace
cargo build --workspace --release
```

В подготовленной WSL/MinGW-среде:

```sh
CARGO_BUILD_JOBS=2 tools/build-windows-runtime.sh -p idrug-desktop --release
python3 tools/package-windows.py --cores-dir /path/to/verified/cores
```

Локальные MinGW/NSIS toolchains и ядра не входят в Git. См. `tools/`,
`engine-build/` и `resources/windows-cores.json` с закреплёнными хешами.
Builder сторонних ядер использует Node.js только при сборке; runtime остаётся Rust.

Превью без VPN: `cargo run -p idrug-desktop -- --visual-fixture`.
Реальные VPN/TUN-подключения проверяет владелец.
