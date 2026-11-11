# Текущее указание владельца, 0.1.2

Реальные VPN-подключения, VLESS/AWG proxy-тесты, UAC/TUN и изменение маршрутов агенту запрещены последним указанием владельца: проверит сам. Продолжать офлайн-проверки, исправления и упаковку. См. docs/HOTFIX-0.1.2.md. Ожидавшийся ранее запрос разрешения более не актуален.

# Active implementation, 2026-11-08

User requested full migration, not another architecture review. Work is ongoing; do not stop after planning and do not claim completion.

Implemented since STATUS-2026-11-08.md (that document is now historical):
- Real shared connection executor, config preparation, isolated probe inbound, preserved full JSON routing/balancing; Windows suspended Job Objects and Unix process-group ownership.
- Authenticated SOCKS HTTPS + actual remote UDP DNS; source-bound IPv4/IPv6 TUN probes and Windows read-only adapter/route checks.
- Typed same-user UAC broker with pipe PID/image/SID/elevation checks, heartbeat lease, persistent reuse across recovery; admin-owned ProgramData staging, pinned cores, single global TUN lease, rejection of active legacy adapters.
- Connection cancellation, bounded startup, monitoring/recovery, sleep-gap revalidation, structured rotated logs.
- Trojan/SS/SOCKS URIs, AWG using existing pinned third-party AWG transport engine, shared full-profiles-v1 resources (stored once; expanded only for active runtime).
- Deep durable account and profile library; verified login/renewal publication, stop-before-account change, persistent profiles/favorites/selection, HTTPS sources with DNS pinning/public-IP validation. Library cached by Store commit revision.
- Deployed backend canonical identity is user.telegram_id, not user.id; checked local backend snapshot and real HTTP response, fixed Rust callers. Legacy public id fallback is supported.
- Native Iced GUI wired to runtime/account/library/payments/support/device/family/referral calls; functional settings are being finished. Native tray implementation exists, needs updated Windows build/runtime check.
- Split/Smart rules and named profiles, native process enumeration/startup registry integration implemented; UI wiring being checked.
- Per-installation state lock added. Legacy files remain untouched.

Actual proof (not mocks):
- Windows native diagnostic EXE --account-check successfully read original DPAPI credentials, authenticated current backend, refreshed 16 profiles; no legacy writes or printed secrets.
- --proxy-check-saved started actual Xray with current complete official automatic profile, passed HTTPS and remote UDP/DNS, reaped child; repeated for compact full-profile envelope. reports/windows-proxy-check*.json.
- Windows release GUI launched successfully and captured reports/native-gui-windows.png; Linux native GUI also launched/captured. Release GUI currently behind latest source changes; rebuild before packaging.
- Native validation of core + generated TUN configs passed without starting adapter.
- Last fully successful workspace tests were 78. New resource/IPv6/cache/settings tests need a fresh successful run. All failures must be fixed, not disabled. Last clippy had preferences field_reassign_with_default, now fixed but needs rerun.

Pending permission:
- Async user question requested permission for a real TUN test (creates adapter/routes, may briefly affect internet/UAC). No answer yet. Do not execute TUN until explicit approval. Sleep test needs separate permission. Windows 10 is not available; host is Windows 11 via WSL interop.

Current source / builds:
- .cargo/config.toml sets target-dir=target-core, jobs=4 (old target/ was corrupt; do not repair upstream crates).
- tools/build-windows-runtime.sh builds Windows GNU runtime; add -p idrug-desktop --release to build both.
- Both Windows release EXEs and staged pinned cores exist under target-core/x86_64-pc-windows-gnu/release, but rebuild after source stabilizes.
- CLI --self-test, --migration-check, --validate FILE, --proxy-check FILE, --connect FILE, --account-check, --account-contract (sanitized shape diagnostic), --proxy-check-saved.
- Real cores from old project resources/bin/win; hashes embedded resources/windows-cores.json. No old Go service modified.

Remaining work:
- Close all compilation/clippy/test failures; test latest native GUI/tray/settings/Smart config checks.
- Audit outer UI races (connect while preparing policy/import cancellation, selection while connected), account revocation paths, profile refresh atomicity and malformed shared resources.
- Complete native updater/installer/release packaging and feature parity audit. Do not point Rust updater at Electron feed/install old app.
- Test actual TUN after permission, cleanup/reconnect, fault/recovery; Windows 10/sleep remain separate environment/approval constraints.
- Update CONTEXT, migration/status docs accurately, package source + Windows binaries with licenses and running instructions.

No agents spawned in this implementation turn; current developer forbids proactive delegation without explicit authorization. Earlier architecture-review agent completed before implementation.
