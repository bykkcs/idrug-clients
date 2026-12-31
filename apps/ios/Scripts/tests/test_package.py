"""Package entry point on fixture bundles. Apple-only tools are simulated, not device tests."""
import os
from pathlib import Path
import plistlib
import subprocess
import tempfile
import unittest
import zipfile

BUILD = Path(os.environ.get("PACKAGE_SCRIPT", Path(__file__).resolve().parents[2] / "build.sh"))
ID = "pw.idrug.connections"
IPA = "iDrug-Connections-iOS-1.1.2-arm64-unsigned.ipa"


class PackageTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.dist = self.root / "dist"
        self.dist.mkdir()
        (self.dist / IPA).write_bytes(b"previous")
        (self.dist / "SHA256SUMS").write_bytes(b"old checksum")
        (self.dist / "keep").write_bytes(b"do not touch")
        self.tools = self.root / "fixture-bin"
        self.tools.mkdir()

        def shim(name, src):
            p = self.tools / name
            p.write_text(src)
            p.chmod(0o755)
        shim("ditto", '#!/bin/sh\nexec cp -R "$1" "$2"\n')
        shim("otool", '#!/bin/sh\n[ "$OTOOL_FAIL" != 1 ] || exit 3\nprintf "%s\\n" "$LINK_RESULT"\n')
        shim("xcrun", '#!/bin/sh\nprintf "%s\\n" "platform IOS"\n')
        shim("lipo", '#!/bin/sh\ntest -s "$1"\n')
        shim("plutil", '''#!/usr/bin/env python3
import plistlib,sys
from pathlib import Path
d = plistlib.loads(Path(sys.argv[-1]).read_bytes())
if sys.argv[1] == "-extract":
    for k in sys.argv[2].split("."): d = d[int(k)] if isinstance(d, list) else d[k]
    print(str(d).lower() if isinstance(d, bool) else d)
''')
        self.app = self.root / "build/Derived/Build/Products/Release-iphoneos/iDrug.app"
        self.app.mkdir(parents=True)
        for name in ("iDrug", "Routing.json"):
            (self.app / name).write_bytes(b"fixture")
        (self.app / "Frameworks").mkdir()
        (self.root / "build/module.json").write_text("{}")
        (self.root / "Tunnel.entitlements").write_bytes(plistlib.dumps({}))
        self.base = dict(CFBundleIdentifier=ID, CFBundleShortVersionString="1.1.2", CFBundleVersion="22",
                         MinimumOSVersion="16.0")
        plist = {**self.base, "NSSupportsLiveActivities": True, "CFBundleURLTypes": [
            {"CFBundleURLSchemes": ["idrug"]}, {"CFBundleURLSchemes": ["fixture-callback"]}]}
        (self.app / "Info.plist").write_bytes(plistlib.dumps(plist))
        (self.app / "GoogleService-Info.plist").write_bytes(plistlib.dumps(
            dict(BUNDLE_ID=ID, REVERSED_CLIENT_ID="fixture-callback", CLIENT_ID="fixture")))
        for name, point in (("PacketTunnel", "com.apple.networkextension.packet-tunnel"),
                            ("LiveVPN", "com.apple.widgetkit-extension")):
            directory = self.app / "PlugIns" / (name + ".appex")
            directory.mkdir(parents=True)
            (directory / name).write_bytes(b"fixture-binary")
            (directory / "Info.plist").write_bytes(plistlib.dumps({
                **self.base, "CFBundleIdentifier": ID + "." + name,
                "NSExtension": {"NSExtensionPointIdentifier": point}}))

    def invoke(self, good, **env):
        p = subprocess.run(["bash", str(BUILD), "package"], cwd=self.root, capture_output=True, text=True,
                           env={**os.environ, "PATH": str(self.tools) + ":" + os.environ["PATH"], **env})
        self.assertEqual(p.returncode == 0, good, p.stderr + p.stdout)
        self.assertEqual((self.dist / "keep").read_bytes(), b"do not touch")
        self.assertFalse(any(self.dist.glob(".device-stage.*")))
        if not good:
            self.assertEqual((self.dist / IPA).read_bytes(), b"previous")
            self.assertEqual((self.dist / "SHA256SUMS").read_bytes(), b"old checksum")

    def test_publishes_verified_archive_and_preserves_input(self):
        self.invoke(True)
        with zipfile.ZipFile(self.dist / IPA) as z:
            self.assertIsNone(z.testzip())
            self.assertNotIn("Payload/iDrug.app/Frameworks/", z.namelist())
            self.assertIn("Payload/iDrug.app/PlugIns/LiveVPN.appex/LiveVPN", z.namelist())
        self.assertTrue((self.app / "Frameworks").is_dir())
        subprocess.run(["shasum", "-a", "256", "-c", "SHA256SUMS"], cwd=self.dist, check=True, capture_output=True)

    def test_failed_link_inspection_keeps_previous_release(self):
        self.invoke(False, OTOOL_FAIL="1")

    def test_required_framework_is_never_stripped(self):
        self.invoke(False, LINK_RESULT="@rpath/Foo.framework/Foo")

    def test_version_mismatch_is_not_packaged(self):
        p = self.app / "PlugIns/LiveVPN.appex/Info.plist"
        value = plistlib.loads(p.read_bytes())
        value["CFBundleVersion"] = "21"
        p.write_bytes(plistlib.dumps(value))
        self.invoke(False)

    def test_missing_build_product_preserves_release(self):
        (self.app / "Routing.json").unlink()
        self.invoke(False)


if __name__ == "__main__":
    unittest.main()
