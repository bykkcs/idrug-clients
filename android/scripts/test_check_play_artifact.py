"""Regression fixtures for release-only APK installation exclusions."""
import contextlib
import importlib.util
import io
from pathlib import Path
import struct
import tempfile
import unittest
import zipfile

spec = importlib.util.spec_from_file_location('artifact_guard', Path(__file__).with_name('check-play-artifact.py'))
guard = importlib.util.module_from_spec(spec)
spec.loader.exec_module(guard)


def elf_fixture():
    value = bytearray(64 + 2 * 56)
    value[:6] = b'\x7fELF\x02\x01'
    struct.pack_into('<Q', value, 32, 64)
    struct.pack_into('<HH', value, 54, 56, 2)
    struct.pack_into('<IIQQQQQQ', value, 64, 1, 5, 0, 0, 0, len(value), 16384, 16384)
    struct.pack_into('<IIQQQQQQ', value, 120, 0x6474E552, 4, 0, 0, 0, 0, 16384, 1)
    return value


class ArtifactGuardTest(unittest.TestCase):
    def check(self, manifest=b'', dex=b'', apk=False, website=False):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / ('fixture.apk' if apk else 'fixture.aab')
            prefix = '' if apk else 'base/'
            with zipfile.ZipFile(path, 'w') as archive:
                archive.writestr(prefix + 'lib/arm64-v8a/fixture.so', elf_fixture())
                archive.writestr('AndroidManifest.xml' if apk else 'base/manifest/AndroidManifest.xml', manifest)
                archive.writestr(prefix + ('classes.dex' if apk else 'dex/classes.dex'), dex)
            output, errors = io.StringIO(), io.StringIO()
            with contextlib.redirect_stdout(output), contextlib.redirect_stderr(errors):
                result = guard.check(path, allow_self_update=website)
            return result, errors.getvalue()

    def test_clean_payload_passes(self):
        self.assertEqual(self.check()[0], 0)

    def test_bundle_installer_permission_is_rejected_without_ota_code(self):
        code, message = self.check(manifest=b'android.permission.REQUEST_INSTALL_PACKAGES')
        self.assertEqual(code, 1)
        self.assertIn('Forbidden installer permission', message)

    def test_binary_apk_manifest_permission_is_rejected(self):
        code, message = self.check(manifest='android.permission.REQUEST_INSTALL_PACKAGES'.encode('utf-16le'), apk=True)
        self.assertEqual(code, 1)
        self.assertIn('Forbidden installer permission', message)

    def test_installer_intent_is_rejected_without_permission(self):
        code, message = self.check(dex=b'android.settings.MANAGE_UNKNOWN_APP_SOURCES')
        self.assertEqual(code, 1)
        self.assertIn('Forbidden self-install marker', message)

    def test_apk_mime_is_rejected(self):
        self.assertEqual(self.check(dex=b'application/vnd.android.package-archive')[0], 1)

    def test_explicit_website_check_remains_separate(self):
        self.assertEqual(self.check(manifest=b'android.permission.REQUEST_INSTALL_PACKAGES', dex=b'application/vnd.android.package-archive', website=True)[0], 0)

if __name__ == '__main__':
    unittest.main()
