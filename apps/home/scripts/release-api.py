#!/usr/bin/env python3
"""Stage or verify one local static iDrug Home release. No network or deployment."""
import argparse
import hashlib
import io
import json
import os
from pathlib import Path
import re
import subprocess
import tarfile
import tempfile

ROOT = Path(__file__).resolve().parents[1]
VERSION = "0.18.0"
ARCH = "aarch64_cortex-a53"
BOARD = "cudy,wr3000s-v1"
# Only this OpenWrt sysupgrade for the standard partition layout. See docs/release-api.md.
FIRMWARE = "openwrt-25.12.7-mediatek-filogic-cudy_wr3000s-v1-squashfs-sysupgrade.bin"
FIRMWARE_HASH = "60547e90ccf462d833cc0c82e332d374549c5f4fe808377e13024194b011a026"
FILES = {"ipk": "home.ipk", "apk": "home.apk", "pem": "idrug-home.pem", "firmware": FIRMWARE}
LIMITS = {"ipk": 6 << 20, "apk": 6 << 20, "pem": 8192, "firmware": 9451796}
METADATA = {"manifest.json", "manifest.sha256"}


def require(ok, message):
    if not ok:
        raise ValueError(message)


def read(path, limit):
    require(not path.is_symlink() and path.is_file(), f"Expected a regular file: {path}")
    with path.open("rb") as stream:
        data = stream.read(limit + 1)
    require(0 < len(data) <= limit, f"Invalid file size: {path.name}")
    return data


def release_dir(public):
    return public / "api/v1/home/releases" / VERSION


def manifest(directory):
    require(not directory.is_symlink(), "Refusing a symlinked release")
    entries = {p.name for p in directory.iterdir()}
    artifacts = {}
    for key, name in FILES.items():
        if key == "firmware" and name not in entries:
            continue
        data = read(directory / name, LIMITS[key])
        digest = hashlib.sha256(data).hexdigest()
        if key == "firmware":
            require(digest == FIRMWARE_HASH, "Unverified OpenWrt image or wrong device layout")
        if key == "pem":
            require(re.fullmatch(rb"-----BEGIN PUBLIC KEY-----\n[A-Za-z0-9+/=\n]+-----END PUBLIC KEY-----\n", data),
                    "Expected only a public PEM")
        if key in ("ipk", "apk"):
            magic = b"ADB" if key == "apk" else b"\x1f\x8b\x08"
            require(data.startswith(magic), f"Invalid package format: {name}")
        artifacts[key] = {"file": name, "size": len(data), "sha256": digest}
    require(entries <= set(FILES.values()) | METADATA, "Unexpected files in release")
    value = {"schema": 1, "version": VERSION, "board": BOARD, "arch": ARCH, "artifacts": artifacts}
    blob = (json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=True) + "\n").encode()
    return blob, (hashlib.sha256(blob).hexdigest() + "\n").encode()


def verify(directory, pin=None):
    blob, digest = manifest(directory)
    require(read(directory / "manifest.json", 16384) == blob, "Manifest or artifacts changed")
    require(read(directory / "manifest.sha256", 65) == digest, "Incorrect manifest digest")
    if pin:
        require(read(pin, 65) == digest, "Release differs from the app pin")
    return digest


def tar_files(blob, expected):
    # Read regular members only. No package paths are extracted to the host.
    files = {}
    with tarfile.open(fileobj=io.BytesIO(blob), mode="r:gz") as archive:
        for member in archive:
            if member.isdir():
                continue
            name = member.name.removeprefix("./")
            require(member.isfile() and name in expected and name not in files and member.size <= 16 << 20,
                    "Unexpected IPK member (check for owner data)")
            files[name] = archive.extractfile(member).read()
    require(files.keys() == expected, "Incomplete IPK")
    return files


def check_payloads(directory, apk_bin):
    outer = tar_files((directory / FILES["ipk"]).read_bytes(), {"control.tar.gz", "data.tar.gz", "debian-binary"})
    control = tar_files(outer["control.tar.gz"], {"control", "postinst", "prerm"})["control"].decode().splitlines()
    for field in ("Package: idrug-home", f"Version: {VERSION}-1", f"Architecture: {ARCH}"):
        require(field in control, f"IPK missing {field}")
    expected = tar_files(outer["data.tar.gz"], {"usr/bin/idrug-home", "etc/init.d/idrug-home"})
    binary = expected["usr/bin/idrug-home"]
    require(binary.startswith(b"\x7fELF\x02\x01") and binary[18:20] == b"\xb7\x00", "Expected Linux ARM64")
    require(apk_bin, "Set APK_BIN to the ImageBuilder host apk wrapper")
    tool = Path(apk_bin).resolve(strict=True)
    env = dict(os.environ, STAGING_DIR_HOST=str(tool.parent.parent), LC_ALL="C")
    package = directory / FILES["apk"]
    with tempfile.TemporaryDirectory() as work:
        keys, files = Path(work).resolve() / "keys", Path(work).resolve() / "files"
        keys.mkdir()
        files.mkdir()
        (keys / FILES["pem"]).write_bytes((directory / FILES["pem"]).read_bytes())
        subprocess.run([tool, "verify", "--keys-dir", keys, package], env=env, check=True, stdout=subprocess.DEVNULL)
        info = subprocess.check_output([tool, "adbdump", package], env=env, text=True)
        for field in ("name: idrug-home", f"version: {VERSION}-r1", f"arch: {ARCH}"):
            require("  " + field in info.splitlines(), f"APK missing {field}")
        subprocess.run([tool, "extract", "--keys-dir", keys, "--no-chown", "--destination", files, package],
                       env=env, check=True, stdout=subprocess.DEVNULL)
        for entry in files.rglob("*"):
            require(not entry.is_symlink(), "Unexpected symlink in APK")
            if entry.is_dir():
                continue
            name = entry.relative_to(files).as_posix()
            require(name in expected and expected.pop(name) == read(entry, 16 << 20),
                    "Unexpected APK payload or mismatch with IPK")
        require(not expected, "Incomplete APK")


def stage(phone, public, firmware, apk_bin, replace=False):
    inputs = {"ipk": phone / f"idrug-home_{VERSION}-1_{ARCH}.ipk",
              "apk": phone / f"idrug-home-{VERSION}-r1.apk", "pem": phone / FILES["pem"]}
    if firmware is not None:
        require(firmware.name == FIRMWARE, "Only the pinned WR3000S v1 sysupgrade is supported")
        inputs["firmware"] = firmware
    final = release_dir(public)
    final.parent.mkdir(parents=True, exist_ok=True)
    require(not final.is_symlink(), "Refusing a symlinked release")
    with tempfile.TemporaryDirectory(dir=final.parent) as temp:
        staging = Path(temp).resolve() / "next"
        staging.mkdir()
        for key, source in inputs.items():
            (staging / FILES[key]).write_bytes(read(source, LIMITS[key]))
        blob, digest = manifest(staging)
        check_payloads(staging, apk_bin)
        (staging / "manifest.json").write_bytes(blob)
        (staging / "manifest.sha256").write_bytes(digest)
        staging.chmod(0o755)
        for file in staging.iterdir():
            file.chmod(0o644)
        if final.exists():
            if verify(final) == digest:
                return digest
            require(replace, "Release exists with a different pin. Use a new version for distribution.")
            old = Path(temp) / "old"
            final.rename(old)
            try:
                staging.rename(final)
            except OSError:
                old.rename(final)
                raise
        else:
            staging.rename(final)
        return digest


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--phone", type=Path, default=ROOT / "build/phone")
    parser.add_argument("--public", type=Path, default=ROOT / "build/public")
    parser.add_argument("--firmware", type=Path, help="Local verified stock-layout OpenWrt sysupgrade")
    parser.add_argument("--replace", action="store_true", help="Replace an unpublished local candidate")
    parser.add_argument("--verify", action="store_true", help="Offline check of the static files and hashes")
    parser.add_argument("--pin", type=Path, help="Compare against a trusted app pin with --verify")
    args = parser.parse_args()
    if args.verify and (args.replace or args.firmware) or (args.pin and not args.verify):
        parser.error("--verify [--pin FILE] and staging options are mutually exclusive")
    try:
        if args.verify:
            digest = verify(release_dir(args.public), args.pin)
        else:
            digest = stage(args.phone, args.public, args.firmware, os.environ.get("APK_BIN"), args.replace)
        print(digest.decode().strip())
    except (ValueError, OSError, tarfile.TarError, subprocess.CalledProcessError) as err:
        parser.exit(1, f"release-api: {err}\n")


if __name__ == "__main__":
    main()
