"""CLI tests for the pre-signing tool. All bundles, IDs and credentials are fixtures."""
import os
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import unittest
import warnings
import zipfile

CLI = Path(os.environ.get("CONFIGURE_TOOL", Path(__file__).resolve().parents[1] / "configure.py"))
ROOT = "Payload/iDrug.app/"
ID = "pw.idrug.connections"


def config(client):
    return {"BUNDLE_ID": ID, "CLIENT_ID": client, "REVERSED_CLIENT_ID": ".".join(reversed(client.split("."))),
            "GOOGLE_APP_ID": "fixture-app", "API_KEY": "fixture-key"}


class ConfigureTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.directory = Path(temp.name)
        self.src, self.cfg, self.out = (self.directory / n for n in ("release.ipa", "custom.plist", "new.ipa"))
        self.old = config("demo-old.apps.googleusercontent.com")
        self.new = config("demo-new.apps.googleusercontent.com")
        self.cfg.write_bytes(plistlib.dumps(self.new))
        self.info = {"CFBundleIdentifier": ID, "CFBundleShortVersionString": "1.1.2", "CFBundleVersion": "22",
                     "GIDClientID": self.old["CLIENT_ID"], "CFBundleURLTypes": [
                         {"CFBundleURLName": ID + ".login", "CFBundleURLSchemes": ["idrug"]},
                         {"CFBundleURLName": ID + ".google", "CFBundleURLSchemes": [self.old["REVERSED_CLIENT_ID"], "extra"]},
                     ]}
        self.fixture()

    def fixture(self, embedded=True, signature=False, duplicate=False, widget="LiveVPN"):
        with zipfile.ZipFile(self.src, "w") as z:
            def add(name, obj): z.writestr(ROOT + name, plistlib.dumps(obj))
            add("Info.plist", self.info)
            for ext, suffix in (("PacketTunnel", "PacketTunnel"), ("LiveVPN", widget)):
                add(f"PlugIns/{ext}.appex/Info.plist", {"CFBundleIdentifier": ID + "." + suffix})
            if embedded: add("GoogleService-Info.plist", self.old)
            exe = zipfile.ZipInfo(ROOT + "iDrug")
            exe.external_attr = 0o100755 << 16
            z.writestr(exe, b"example-binary")
            if signature: z.writestr(ROOT + "PlugIns/LiveVPN.appex/_CodeSignature/CodeResources", b"signed")
            if duplicate:
                with warnings.catch_warnings():
                    warnings.simplefilter("ignore")
                    add("Info.plist", self.info)

    def cli(self, good, src=None):
        p = subprocess.run([sys.executable, "-O", str(CLI), str(src or self.src), str(self.cfg), str(self.out)],
                           capture_output=True, text=True)
        self.assertEqual(p.returncode == 0, good, p.stderr)
        return p

    def test_rotate_preserves_deep_link_unrelated_scheme_and_binary_mode(self):
        original = self.src.read_bytes()
        self.cli(True)
        with zipfile.ZipFile(self.out) as z:
            self.assertIsNone(z.testzip())
            meta = plistlib.loads(z.read(ROOT + "Info.plist"))
            self.assertEqual(meta["GIDClientID"], self.new["CLIENT_ID"])
            self.assertEqual(meta["CFBundleShortVersionString"], "1.1.2")
            self.assertEqual(meta["CFBundleVersion"], "22")
            self.assertEqual(meta["CFBundleURLTypes"][0], self.info["CFBundleURLTypes"][0])
            self.assertCountEqual([s for entry in meta["CFBundleURLTypes"] for s in entry["CFBundleURLSchemes"]],
                                  ["idrug", "extra", self.new["REVERSED_CLIENT_ID"]])
            self.assertEqual(z.namelist().count(ROOT + "GoogleService-Info.plist"), 1)
            self.assertEqual(z.read(ROOT + "GoogleService-Info.plist"), self.cfg.read_bytes())
            self.assertEqual(z.read(ROOT + "iDrug"), b"example-binary")
            self.assertEqual(z.getinfo(ROOT + "iDrug").external_attr >> 16, 0o100755)
        self.assertEqual(original, self.src.read_bytes())

    def test_repeat_copy_is_idempotent(self):
        self.cli(True)
        first = self.out
        self.out = self.directory / "another.ipa"
        self.cli(True, first)
        with zipfile.ZipFile(first) as a, zipfile.ZipFile(self.out) as b:
            self.assertEqual(sorted(a.namelist()), sorted(b.namelist()))
            for n in a.namelist(): self.assertEqual(a.read(n), b.read(n))

    def test_first_config_without_embedded_file(self):
        del self.info["GIDClientID"]
        self.info["CFBundleURLTypes"].pop()
        self.fixture(embedded=False)
        self.cli(True)
        with zipfile.ZipFile(self.out) as z:
            meta = plistlib.loads(z.read(ROOT + "Info.plist"))
            self.assertEqual(meta["CFBundleURLTypes"][-1]["CFBundleURLSchemes"], [self.new["REVERSED_CLIENT_ID"]])

    def test_reject_signed_nested_bundle(self):
        self.fixture(signature=True)
        self.cli(False)
        self.assertFalse(self.out.exists())

    def test_reject_wrong_bundle_even_under_python_optimization(self):
        self.cfg.write_bytes(plistlib.dumps({**self.new, "BUNDLE_ID": "other.app"}))
        self.cli(False)
        self.assertFalse(self.out.exists())

    def test_reject_wrong_widget_and_duplicate_archive_member(self):
        for opts in (dict(widget="Foreign"), dict(duplicate=True)):
            with self.subTest(opts=opts):
                self.fixture(**opts)
                self.cli(False)
                self.assertFalse(self.out.exists())

    def test_never_overwrite_an_existing_release(self):
        self.out.write_bytes(b"keep")
        self.cli(False)
        self.assertEqual(self.out.read_bytes(), b"keep")

    def test_corrupt_source_leaves_no_output(self):
        self.src.write_bytes(self.src.read_bytes()[:50])
        self.cli(False)
        self.assertFalse(self.out.exists())


if __name__ == "__main__":
    unittest.main()
