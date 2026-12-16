# Windows x64 runtime 0.3.17

iDRUG Connections uses Rust, Iced and a shared runtime for the Windows GUI and CLI. The runtime links Zeltun directly. Wintun 0.14.1 provides the adapter. See the accompanying notices and licenses.

## Xray

The Windows binary is built from [upstream Xray-core v26.11.9](https://github.com/XTLS/Xray-core/tree/676eaf66f8f05d4d558ee7a74b4736623d3feeb9). The build uses the upstream Go source, Go 1.27.5, the dependency versions in `engine-build/xray-26.11.9/go.mod` and `go.sum`, and the build identifier `idrug-676eaf6`. The two dependency files replace the upstream module files during the build. The official Windows release archive supplies `geoip.dat` and `geosite.dat`.

Run `tools/build-xray.sh <staging-directory>` from the Windows source tree. The script verifies the upstream module archive against its pinned Go module digest. The resulting Windows AMD64 executable has SHA-256 `4f17826df08d9bfc3081da25494ec0d0fc5327f3e1cdabee13c5d63d4405bfdf`.

## Profile worker

The iDRUG helper `VpnBroker.exe` uses Go 1.27.5 and golang.org/x/sys v0.50.0. Its source is in `engine-build/profile-worker`. Rebuild it with `tools/build-profile-worker.sh <staging-directory>` after pinning Xray in `resources/windows-cores.json`. The worker runs the pinned user profile in a restricted Windows job. It installs no service. The separate Windows tunnel broker is part of the native iDRUG application.

Both Go builds target AMD64 v1 and use CGO_ENABLED=0. The package builder verifies every core file against the SHA-256 manifest.
