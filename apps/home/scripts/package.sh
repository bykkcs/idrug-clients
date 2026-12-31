#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
scripts/build.sh
(cd build && sha256sum idrug-home-arm64 idrug-home-amd64 idrug-smart.dat iDrug-Home.html > SHA256SUMS)
python3 - <<'PY'
from pathlib import Path
from zipfile import ZipFile, ZIP_DEFLATED

sources = ['README.md', 'OVERVIEW.md', 'android/app/src/main/assets/release.pin',
           'presets.json', 'wifi.sh', 'go.mod', '.gitignore', 'package.json', 'package-lock.json',
           'build/iDrug-Home.html', 'build/idrug-home-arm64', 'build/idrug-home-amd64',
           'build/idrug-smart.dat', 'build/SHA256SUMS']
with ZipFile('build/iDrug-Home-WR3000S.zip', 'w', compression=ZIP_DEFLATED) as z:
    for name in sources:
        z.write(name)
    for file in sorted(Path('.').glob('*.go')):
        z.write(file)
    # Keep retired editors and the old multi-profile UI tests out of new source kits.
    # The migration validators and their input-format tests remain reproducible.
    web_files = {Path(name) for line in Path('main.go').read_text().splitlines()
                 if line.startswith('//go:embed web/') for pattern in line.split()[1:]
                 for name in Path('.').glob(pattern)}
    web_files.update([Path('web/wr3000s.png'), Path('web/import.js'), Path('web/simple-policy.js')])
    browser_tests = {'smart-view', 'smart-layout', 'usage', 'network', 'offline', 'lists-policy',
                     'import', 'simple-policy', 'lan-ui', 'settings', 'backup', 'device-traffic', 'network-wifi', 'history'}
    for directory in ['docs','scripts','tests','web','internal','packaging']:
        for file in sorted(Path(directory).rglob('*')):
            if directory == 'web' and file not in web_files:
                continue
            if directory == 'tests' and file.suffix == '.cjs' and file.stem not in browser_tests:
                continue
            if file.is_file() and '__pycache__' not in file.parts:
                z.write(file)
    # Android sources only. Keep generated packages and local credentials out.
    for directory in ['android/bridge', 'android/tests', 'android/app/src/test', 'android/app/src/main/res', 'android/app/src/main/java']:
        for file in sorted(Path(directory).rglob('*')):
            if file.is_file() and (file == Path('android/tests/gallery.py') or file.suffix in {'.kt','.java','.go','.sh','.mod','.sum','.xml','.cjs','.png'}
                                   or file == Path('android/app/src/main/res/drawable-nodpi/wr3000s.png')):
                z.write(file)
    for name in ['android/gradle.properties', 'android/settings.gradle', 'android/app/build.gradle',
                 'android/app/src/main/AndroidManifest.xml', 'android/build-bridge.sh', 'android/app/proguard-rules.pro',
                 'android/build-release.sh', 'android/verify-release.sh']:
        z.write(name)
PY
unzip -tq build/iDrug-Home-WR3000S.zip
