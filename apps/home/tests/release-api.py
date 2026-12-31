#!/usr/bin/env python3
"""Offline release checks. All test packages, keys and output are temporary."""
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("release", ROOT / "scripts/release-api.py")
release = importlib.util.module_from_spec(spec)
spec.loader.exec_module(release)


class ReleaseTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.public = self.root / "public"
        self.phone = self.root / "phone"
        self.out = release.release_dir(self.public)
        self.phone.mkdir()
        # A non-executable ELF header suffices for the packaging fixtures.
        self.agent = self.root / "fixture"
        self.agent.write_bytes(b"\x7fELF\x02\x01" + bytes(12) + b"\xb7\x00" + bytes(64))

    def packages(self, owner="-"):
        tool = os.environ.get("APK_BIN")
        if not tool:
            self.skipTest("Set APK_BIN to the OpenWrt ImageBuilder wrapper for real package tests")
        for manager in ("ipk", "apk"):
            cmd = [ROOT / f"packaging/build-{manager}.sh", self.agent, owner, self.phone]
            subprocess.run(cmd, check=True, stdout=subprocess.DEVNULL,
                           env=dict(os.environ, APK_KEY_DIR=str(self.root / "keys")))
        return tool

    def test_signed_pair_and_pin(self):
        tool = self.packages()
        (self.phone / "owner.sha256").write_text("never copy")
        digest = release.stage(self.phone, self.public, None, tool)
        pin = self.root / "release.pin"
        pin.write_bytes(digest)
        raw = (self.out / "manifest.json").read_bytes()
        manifest = json.loads(raw)
        self.assertEqual(self.out.relative_to(self.public).as_posix(), "api/v1/home/releases/0.18.0")
        self.assertEqual(manifest["version"], "0.18.0")
        self.assertEqual(manifest["board"], "cudy,wr3000s-v1")
        self.assertEqual(manifest["arch"], "aarch64_cortex-a53")
        self.assertEqual(manifest["schema"], 1)
        self.assertEqual(set(manifest["artifacts"]), {"ipk", "apk", "pem"})
        self.assertEqual({p.name for p in self.out.iterdir()},
                         {"manifest.json", "manifest.sha256", "home.ipk", "home.apk", "idrug-home.pem"})
        self.assertEqual(raw, (json.dumps(manifest, separators=(",", ":"), sort_keys=True) + "\n").encode())
        self.assertEqual(digest, (hashlib.sha256(raw).hexdigest() + "\n").encode())
        for entry in manifest["artifacts"].values():
            blob = (self.out / entry["file"]).read_bytes()
            self.assertEqual(entry["size"], len(blob))
            self.assertEqual(entry["sha256"], hashlib.sha256(blob).hexdigest())
        self.assertEqual(release.stage(self.phone, self.public, None, tool), digest)
        self.assertEqual(release.verify(self.out, pin), digest)
        pin.write_bytes(b"a" * 64 + b"\n")
        with self.assertRaisesRegex(ValueError, "app pin"):
            release.verify(self.out, pin)
        for name in ("home.apk", "home.ipk", "manifest.json", "manifest.sha256"):
            path = self.out / name
            original = path.read_bytes()
            path.write_bytes(original[:-1] + bytes([original[-1] ^ 1]))
            with self.assertRaises(ValueError):
                release.verify(self.out)
            path.write_bytes(original)
        self.agent.write_bytes(self.agent.read_bytes() + b"new")
        self.packages()
        with self.assertRaisesRegex(ValueError, "different pin"):
            release.stage(self.phone, self.public, None, tool)
        self.assertEqual(release.verify(self.out), digest)
        self.assertNotEqual(release.stage(self.phone, self.public, None, tool, replace=True), digest)

    def test_owner_bound_and_corrupt_packages_refused(self):
        owner = self.root / "owner.sha256"
        owner.write_text("0" * 64 + "\n")
        tool = self.packages(owner)
        with self.assertRaisesRegex(ValueError, "IPK member"):
            release.stage(self.phone, self.public, None, tool)
        # Replacing just the IPK still leaves an APK containing an owner.
        subprocess.run([ROOT / "packaging/build-ipk.sh", self.agent, "-", self.phone],
                       check=True, stdout=subprocess.DEVNULL)
        with self.assertRaisesRegex(ValueError, "APK payload"):
            release.stage(self.phone, self.public, None, tool)
        next(self.phone.glob("*.apk")).write_bytes(b"ADB truncated")
        with self.assertRaises(subprocess.CalledProcessError):
            release.stage(self.phone, self.public, None, tool)
        self.assertFalse(self.out.exists())

    def test_private_material_and_unverified_firmware_refused(self):
        (self.phone / f"idrug-home_{release.VERSION}-1_{release.ARCH}.ipk").write_bytes(b"\x1f\x8b\x08")
        (self.phone / f"idrug-home-{release.VERSION}-r1.apk").write_bytes(b"ADB")
        pem = self.phone / "idrug-home.pem"
        # Exercise the label check with the same dummy payload in both cases.
        dummy = "-----BEGIN {0} KEY-----\nZmFrZQ==\n-----END {0} KEY-----\n"
        pem.write_text(dummy.format("PRIVATE"))
        with self.assertRaisesRegex(ValueError, "public PEM"):
            release.stage(self.phone, self.public, None, None)
        pem.write_text(dummy.format("PUBLIC"))
        wrong = self.root / "other.bin"
        wrong.write_bytes(b"fake")
        with self.assertRaisesRegex(ValueError, "pinned"):
            release.stage(self.phone, self.public, wrong, None)
        firmware = self.root / release.FIRMWARE
        shutil.copyfile(wrong, firmware)
        with self.assertRaisesRegex(ValueError, "Unverified"):
            release.stage(self.phone, self.public, firmware, None)
        pem.unlink()
        pem.symlink_to(wrong)
        with self.assertRaisesRegex(ValueError, "regular file"):
            release.stage(self.phone, self.public, None, None)
        self.assertFalse(self.out.exists())


if __name__ == "__main__":
    unittest.main()
