#!/usr/bin/env python3
"""Exercise the actual Android release entrypoint with deterministic local packaging/tool doubles."""
from pathlib import Path
import os, subprocess, tempfile, unittest

SCRIPT = Path(__file__).resolve().parents[1] / 'android/build-release.sh'

class ReleasePinTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        def file(path, data):
            path = self.root / path
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(data)
            path.chmod(0o700)
            return path
        self.pin = file('android/app/src/main/assets/release.pin', '1'*64+'\n')
        self.original = self.pin.read_bytes()
        self.marker = self.root/'android/app/src/main/assets/other'
        self.marker.write_text('leave intact')
        self.script = file('android/build-release.sh', SCRIPT.read_text())
        for s in ('scripts/build.sh','packaging/build-ipk.sh','packaging/build-apk.sh','android/build-bridge.sh','gradle'):
            file(s, '#!/bin/sh\nexit 0\n')
        for s in ('release.p12','release.pass'):
            file('fake-home/.local/state/idrug-home/mobile/'+s, 'non-secret fixture')
        file('scripts/release-api.py', "from pathlib import Path\nimport sys\nPath('stage-args').write_text(repr(sys.argv[1:]))\np=Path('build/public/api/v1/home/releases/0.18.0/manifest.sha256'); p.parent.mkdir(parents=True,exist_ok=True);p.write_text('2'*64+'\\n')\n")
        file('android/verify-release.sh', '#!/bin/sh\ntest "$(cat "${IDRUG_RELEASE_ASSETS:-android/app/src/main/assets}/release.pin")" = "$(cat build/public/api/v1/home/releases/0.18.0/manifest.sha256)" || exit 78\nexit "${VERIFY_STATUS:-0}"\n')
    def build(self, status):
        env = dict(os.environ, HOME=str(self.root/'fake-home'), GRADLE=str(self.root/'gradle'), APK_BIN='unused',ANDROID_HOME='unused',ANDROID_NDK_HOME='unused',VERIFY_STATUS=str(status))
        return subprocess.run([self.script], cwd=self.root, env=env, capture_output=True)
    def test_failed_check_keeps_original_pin(self):
        result = self.build(42)
        self.assertEqual(result.returncode, 42, result.stderr)
        self.assertEqual(self.pin.read_bytes(), self.original)
        self.assertEqual(self.marker.read_text(), 'leave intact')
    def test_no_implicit_replacement_of_versioned_release(self):
        self.build(0)
        self.assertNotIn('--replace', (self.root/'stage-args').read_text())
    def test_verified_candidate_promotes_pin(self):
        result = self.build(0)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.pin.read_text(), '2'*64+'\n')
        self.assertEqual(self.marker.read_text(), 'leave intact')

if __name__ == '__main__':
    unittest.main()
