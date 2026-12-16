#!/usr/bin/env bash
# Run in WSL. The argument is a native Windows path to an assembled cores folder.
# The ephemeral certificate is never added to a trust store.
set -euo pipefail
umask 077
if [[ $# != 1 ]]; then echo "Usage: $0 'C:\path\to\cores'" >&2; exit 2; fi
cd "$(dirname -- "$0")/../.."
export PATH="$PWD/toolchains/mingw/usr/bin:$PATH"
export CARGO_TARGET_X86_64_PC_WINDOWS_GNU_LINKER="$PWD/tools/mingw-link.sh"
export CC_x86_64_pc_windows_gnu="$PWD/toolchains/mingw/usr/bin/x86_64-w64-mingw32-gcc-win32"
export AR_x86_64_pc_windows_gnu="$PWD/toolchains/mingw/usr/bin/x86_64-w64-mingw32-ar"
lab="$(mktemp -d /dev/shm/idrug-transport.XXXXXXXX)"
cleanup_transport_lab() {
 if [[ "$lab" =~ ^/dev/shm/idrug-transport\.[[:alnum:]]{8}$ && -d "$lab" && ! -L "$lab" && -O "$lab" ]]; then
    find "$lab" -xdev -depth -delete
 fi
}
trap cleanup_transport_lab EXIT
cargo test --locked --offline --workspace --lib --release --no-run --message-format json \
   --target x86_64-pc-windows-gnu > "$lab/build.json"
binary="$(python3 - "$lab/build.json" <<'PY'
import json,sys
entries=[]
for line in open(sys.argv[1]):
    event=json.loads(line)
    if event.get("reason")=="compiler-message":
        print(event["message"]["rendered"],file=sys.stderr)
    if (event.get("executable") and event["profile"]["test"] and
        event["target"]["name"]=="idrug_runtime" and "lib" in event["target"]["kind"]):
        entries.append(event["executable"])
if len(entries)!=1:
    raise SystemExit("Cannot identify runtime test binary")
print(entries[0])
PY
)"
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -keyout "$lab/test.key" \
  -out "$lab/test.crt" -nodes -days 1 -subj '/CN=transport.example.test' \
  -addext 'subjectAltName=DNS:transport.example.test' -addext 'basicConstraints=critical,CA:FALSE'
openssl x509 -in "$lab/test.crt" -outform DER | sha256sum | cut -d' ' -f1 > "$lab/test.sha256"
export IDRUG_TEST_TLS_DIR="$(wslpath -w "$lab")" IDRUG_TEST_CORE_DIR="$1"
export IDRUG_TRANSPORT_TEST="$(wslpath -w "$binary")" IDRUG_TRANSPORT_SHA="$(sha256sum "$binary" | cut -d' ' -f1)"
export WSLENV="IDRUG_TEST_TLS_DIR:IDRUG_TEST_CORE_DIR:IDRUG_TRANSPORT_TEST:IDRUG_TRANSPORT_SHA${WSLENV:+:$WSLENV}"
powershell.exe -NoProfile -NonInteractive -Command '
$ErrorActionPreference="Stop"
[Console]::OutputEncoding=[Text.UTF8Encoding]::new()
if ($env:IDRUG_TEST_CORE_DIR -notmatch "^[A-Za-z]:\\" -or !(Test-Path -LiteralPath $env:IDRUG_TEST_CORE_DIR -PathType Container)){throw "Select an assembled local cores directory"}
$dir = Join-Path ([IO.Path]::GetTempPath()) ("iDrug-QA-" + [guid]::NewGuid().ToString("N"))
[void](New-Item $dir -ItemType Directory)
try {
  $exe=Join-Path $dir "transport-tests.exe"
  Copy-Item -LiteralPath $env:IDRUG_TRANSPORT_TEST -Destination $exe
  if((Get-FileHash -LiteralPath $exe).Hash -ne $env:IDRUG_TRANSPORT_SHA){throw "Test binary hash mismatch"}
  $env:APPDATA=$dir; $env:LOCALAPPDATA=$dir; $env:TEMP=$dir; $env:TMP=$dir
  $start=[Diagnostics.ProcessStartInfo]::new()
  $start.FileName=$exe
  $start.WorkingDirectory=$dir
  $start.Arguments="--test-threads=1 --ignored local_transport_tests"
  $start.UseShellExecute=$false
  $start.CreateNoWindow=$true
  $start.RedirectStandardOutput=$true
  $p=[Diagnostics.Process]::Start($start)
  try {
    $stdout=$p.StandardOutput.ReadToEndAsync()
    if(!$p.WaitForExit(120000)){
      if(!$p.HasExited){$p.Kill(); [void]$p.WaitForExit(3000)}
      throw "Timeout waiting for the local transport test"
    }
    if(!$stdout.Wait(3000)){throw "No test report"}
    $output=$stdout.Result
    $output
    if ($p.ExitCode -ne 0 -or $output -notmatch "test result: ok\. 2 passed; 0 failed"){throw "Loopback test failed, code $($p.ExitCode)"}
  } finally { $p.Dispose() }
} finally {
  if([IO.Path]::GetFileName($dir) -match "^iDrug-QA-[a-f0-9]{32}$"){[IO.Directory]::Delete($dir,$true)}
}'
