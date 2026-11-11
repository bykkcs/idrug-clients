# iDRUG clients

Android lives in android/: read android/AGENTS.md before edits. Rust workspace lives in desktop-rust/: read CONTEXT.md and docs/adr/0001-native-rust-first-logic.md. Run commands from the relevant project directory. Preserve behavior and backend compatibility. Never commit signing keys, deployment credentials, personal diagnostics or live user profiles. Preserve the Rust owner's restriction on real VPN/TUN tests. Do not introduce Electron/WebView into native runtime. Build affected variants for source changes; this import alone is not release validation.
