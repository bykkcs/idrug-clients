#!/usr/bin/env bash
# Unmodified upstream v26.11.9 sources with a pinned Go module graph.
# Both the Windows TUN and the low-privilege profile process use this same binary.
set -euo pipefail
root=$(cd -- "$(dirname -- "$0")/.." && pwd)
locks="$root/engine-build/xray-26.11.9"
if [[ $# != 1 || -z "$1" ]]; then echo "Specify a staging directory" >&2; exit 2; fi
out=$(realpath -m -- "$1/xray.exe")
mkdir -p -- "$(dirname -- "$out")"
export GOTOOLCHAIN=go1.27.5 GOOS=windows GOARCH=amd64 GOAMD64=v1 CGO_ENABLED=0 GOWORK=off
export GOFLAGS='' GOEXPERIMENT=''
module=github.com/xtls/xray-core@v1.260327.1-0.20261109052709-676eaf66f8f0
work=$(mktemp -d)
trap 'python3 -c "import shutil,sys;shutil.rmtree(sys.argv[1])" "$work"' EXIT
cd "$work"
go mod download -json "$module" > source.json
# Go h1 over exact zip contents, independently of any extracted Go cache.
python3 - "$module" <<'PY'
import base64, hashlib, json, pathlib, sys, zipfile
mod = sys.argv[1]
src = json.loads(pathlib.Path("source.json").read_text())
pin = "h1:p2uoadP+ulClbJ9dn+QioF2SfBqRly6VoKJosHqwcRo="
if src["Path"] + "@" + src["Version"] != mod or src["Sum"] != pin:
    raise SystemExit("Incorrect Xray source")
with zipfile.ZipFile(src["Zip"]) as z:
    digest = hashlib.sha256()
    for name in sorted(z.namelist()):
        if not name.startswith(mod + "/") or ".." in name.split("/") or "\n" in name or "\\" in name:
            raise SystemExit("Invalid module member")
        digest.update((hashlib.sha256(z.read(name)).hexdigest() + "  " + name + "\n").encode())
    if "h1:" + base64.b64encode(digest.digest()).decode() != pin:
        raise SystemExit("Source content digest mismatch")
    z.extractall(".")
PY
cd "$work/$module"
cp -- "$locks/go.mod" "$locks/go.sum" .
go list -mod=readonly -deps ./main >/dev/null
go mod verify
cmp go.mod "$locks/go.mod"
cmp go.sum "$locks/go.sum"
go build -mod=readonly -trimpath -buildvcs=false -gcflags='all=-l=4' \
    -ldflags='-s -w -buildid= -X github.com/xtls/xray-core/core.build=idrug-676eaf6' \
    -o "$work/xray.exe" ./main
mv -- "$work/xray.exe" "$out"
sha256sum "$out"
