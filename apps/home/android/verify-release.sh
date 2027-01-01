#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
: "${ANDROID_HOME:?Expected Android SDK}"
: "${APK_BIN:?Expected ImageBuilder apk wrapper}"
app=android/app/build/outputs/apk/release/app-release.apk
tools="$ANDROID_HOME/build-tools/36.0.0"
"$tools/apksigner" verify --verbose --print-certs "$app"
"$tools/zipalign" -c -P 16 4 "$app"
"$tools/aapt2" dump badging "$app" | grep -E "^(package:|minSdkVersion|targetSdkVersion|uses-permission|native-code|launchable-activity)"
release="$PWD/build/public/api/v1/home/releases/0.18.0"
assets="${IDRUG_RELEASE_ASSETS:-android/app/src/main/assets}"
python3 scripts/release-api.py --verify --pin "$assets/release.pin"
python3 - "$app" "$release" "$assets" <<'PY'
from pathlib import Path
import io, re, sys, tarfile, zipfile, subprocess, tempfile
assets=Path(sys.argv[3])
agent=Path('build/idrug-home-arm64').read_bytes()
release=Path(sys.argv[2])
with zipfile.ZipFile(sys.argv[1]) as z:
    assert not z.testzip()
    assert z.read("assets/release.pin") == (release / "manifest.sha256").read_bytes()
    assert z.namelist().count("assets/release.pin") == 1
    assert not [f for f in z.namelist() if f.startswith("assets/") and
                f.lower().endswith((".ipk", ".apk", ".pem", ".bin", ".itb", "manifest.json"))]
    assert not [f for f in z.namelist() if re.search(r'(/private/|\.p12$|\.key$|\.sha256$|\.pass$|demo\.json$|\.jks$|\.local\.json$)', f)]
    for file in assets.rglob('*'):
        if file.is_file():
            assert z.read('assets/'+str(file.relative_to(assets)))==file.read_bytes(),file
    assert not [f for f in z.namelist() if f.startswith('assets/demo/') or f.endswith('/demo.json')]
    assert not [f for f in z.namelist() if f.startswith('assets/panel/') or f.endswith(('.html','.js'))]
    assert not any(b'WebViewAssetLoader' in z.read(f) for f in z.namelist() if f.endswith('.dex'))
    assert Path('android/app/src/main/res/drawable-nodpi/wr3000s.png').is_file()
    with tarfile.open(release / 'home.ipk') as outer:
        inner=outer.extractfile('./data.tar.gz')
        with tarfile.open(fileobj=io.BytesIO(inner.read())) as payload:
            assert all('owner.sha256' not in name for name in payload.getnames())
            assert payload.extractfile('./usr/bin/idrug-home').read()==agent
    assert {f.split('/')[1] for f in z.namelist() if f.startswith('lib/') and f.endswith('.so')} == {'arm64-v8a','armeabi-v7a','x86_64'}
    for abi in ('arm64-v8a','armeabi-v7a','x86_64'):
        assert 'lib/'+abi+'/libgojni.so' in z.namelist()
    for library in (s for s in z.namelist() if s.startswith('lib/') and s.endswith('.so')):
        with tempfile.NamedTemporaryFile() as f:
            f.write(z.read(library))
            f.flush()
            ph=subprocess.check_output(['readelf','-lW',f.name],text=True)
            sizes=[int(line.split()[-1],16) for line in ph.splitlines() if line.strip().startswith('LOAD')]
            assert sizes and min(sizes)>=16384, (library,sizes)
print('Verified Android assets, embedded pin, external IPK binary, native ABI alignment and absence of private material.')
PY
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
mkdir "$work/keys" "$work/files"
cp "$release/idrug-home.pem" "$work/keys/"
export STAGING_DIR_HOST="$(dirname "$(dirname "$(realpath "$APK_BIN")")")"
"$APK_BIN" extract --keys-dir "$work/keys" --no-chown --destination "$work/files" "$release/home.apk"
test ! -e "$work/files/etc/idrug-home/owner.sha256"
cmp build/idrug-home-arm64 "$work/files/usr/bin/idrug-home"
sha256sum "$app"
