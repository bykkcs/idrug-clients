#!/usr/bin/env python3
"""Build a closed, hash-checked Windows package. Never install or deploy it."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import struct
import subprocess
import tempfile
import tomllib
import zipfile

ROOT = Path(__file__).resolve().parents[1]
DRIVER_SHA = "2ba259683e68bd8387f2704dd0bc52dc6bcf7008e94a616336ed9e15ea5187b8"
TARGET = "x86_64-pc-windows-gnu"
BINARIES = ("idrug-desktop.exe", "idrug-runtime.exe")
LICENSES = (
    "Zeltun-LICENSE.txt", "CORE_BUILD.md", "THIRD_PARTY_NOTICES.txt",
    "Xray-LICENSE.txt", "LICENSE-Wintun", "GoogleSans-OFL.txt", "Lucide.txt",
    "flag-icons-MIT.txt", "Go-LICENSE.txt", "x-sys-LICENSE.txt",
    "netstack-smoltcp-MIT.txt", "smoltcp-0BSD.txt", "IVPN-Split-Source.zip",
)


def sha(path):
    with path.open("rb") as f:
        return hashlib.file_digest(f, "sha256").hexdigest()


def amd64(path):
    with path.open("rb") as f:
        if f.read(2) != b"MZ":
            raise ValueError(f"{path.name} is not a PE")
        f.seek(60)
        f.seek(struct.unpack("<I", f.read(4))[0])
        if f.read(6) != b"PE\0\0\x64\x86":
            raise ValueError(f"{path.name} must be Windows AMD64")


def pins():
    m = json.loads((ROOT / "resources/windows-cores.json").read_text())
    return {
        "VpnBroker.exe": m["brokerSha256"],
        "xray.exe": m["xray"]["sha256"],
        "wintun.dll": m["wintunSha256"],
        "geoip.dat": m["geoipSha256"],
        "geosite.dat": m["geositeSha256"],
    }


def copy(src, dest):
    if src.is_symlink() or not src.is_file() or src.stat().st_size == 0:
        raise ValueError(f"Expected ordinary nonempty file: {src}")
    shutil.copyfile(src, dest)


def inventory(stage, variant):
    expected = {*BINARIES, "RUNNING.md", "native-install.marker"}
    expected.update(f"cores/{name}" for name in pins())
    expected.update(f"licenses/{name}" for name in LICENSES)
    if variant:
        expected.add("Test-ZeltunSelection.ps1")
    files = sorted(stage.rglob("*"))
    if any(f.is_symlink() for f in files):
        raise ValueError("Unexpected symbolic link")
    actual = {f.relative_to(stage).as_posix() for f in files if f.is_file()}
    if expected != actual:
        raise ValueError(f"Unexpected package contents: {expected ^ actual}")
    # Prevent a disagreement between NSIS staging/rollback and portable payloads.
    macros = (ROOT / "packaging/core-files.nsh").read_text().split("!macroend", 1)[0]
    entries = re.findall(r'!insertmacro \$\{OP\} "([^"]+)" (\d+)', macros)
    installed = {name.replace("\\", "/"): int(bit) for name, bit in entries}
    if not variant:
        installed.pop("Test-ZeltunSelection.ps1", None)
    if set(installed) != expected | {"Uninstall.exe"}:
        raise ValueError("NSIS inventory and ZIP inventory disagree")
    for bit, name in enumerate(pins()):
        if installed[f"cores/{name}"] != 1 << bit:
            raise ValueError(f"Incorrect reuse bit for {name}")
    return sorted(expected)


def prepare(stage, args, version):
    stage.mkdir()
    (stage / "cores").mkdir()
    (stage / "licenses").mkdir()
    driver = ROOT / "resources/physical-split/ivpn-split-tunnel.sys"
    if sha(driver) != DRIVER_SHA:
        raise ValueError("Pinned split driver integrity mismatch")
    amd64(driver)
    image = driver.read_bytes()
    strip = ROOT / "toolchains/mingw/usr/bin/x86_64-w64-mingw32-strip"
    for name in BINARIES:
        dest = stage / name
        copy(args.target_dir / TARGET / "release" / name, dest)
        if strip.is_file():
            subprocess.run([strip, "--strip-unneeded", dest], check=True)
        amd64(dest)
        data = dest.read_bytes()
        if name == "idrug-desktop.exe" and any(marker in data for marker in (
            b"--motion-lab", b"motion.json", b"Motion scenario did not settle",
        )):
            raise ValueError("Rebuild idrug-desktop without the motion-lab feature before packaging")
        if image not in data or (version.encode() not in data and version.encode("utf-16le") not in data):
            raise ValueError(f"Missing driver or mismatched release in {name}")
    for name, digest in pins().items():
        dest = stage / "cores" / name
        copy(args.cores_dir / name, dest)
        if sha(dest) != digest:
            raise ValueError(f"Pinned core integrity mismatch: {name}")
        if dest.suffix in (".exe", ".dll"):
            amd64(dest)
    for name in LICENSES:
        copy(ROOT / "resources/licenses" / name, stage / "licenses" / name)
    copy(ROOT / "packaging/RUNNING.md", stage / "RUNNING.md")
    (stage / "native-install.marker").write_text(version, encoding="ascii")
    if args.variant:
        name = "Test-ZeltunSelection.ps1"
        copy(ROOT / "tools/stability" / name, stage / name)
    return inventory(stage, args.variant)


def portable(stage, files, target):
    with zipfile.ZipFile(target, "x", zipfile.ZIP_DEFLATED, compresslevel=6) as z:
        for name in files:
            meta = zipfile.ZipInfo(stage.name + "/" + name, date_time=(2026, 1, 1, 0, 0, 0))
            meta.create_system = 0
            meta.external_attr = 0x20
            z.writestr(meta, (stage / name).read_bytes(), zipfile.ZIP_DEFLATED, 6)
    with zipfile.ZipFile(target) as z:
        if z.namelist() != [stage.name + "/" + name for name in files] or z.testzip():
            raise ValueError("Invalid archive or CRC mismatch")
        for name in files:
            if hashlib.sha256(z.read(stage.name + "/" + name)).hexdigest() != sha(stage / name):
                raise ValueError(f"ZIP verification failed: {name}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--variant", choices=["Byp"])
    parser.add_argument("--offline-checks", action="store_true",
                        help="Export offline test scripts and a path-free inventory beside the EXE and ZIP")
    parser.add_argument("--cores-dir", type=Path, required=True)
    parser.add_argument("--target-dir", type=Path,
                        default=Path(os.environ.get("CARGO_TARGET_DIR", ROOT / "target-core")))
    parser.add_argument("--dist", type=Path, default=ROOT / "dist")
    parser.add_argument("--export", type=Path, default=Path.home() / "Downloads")
    parser.add_argument("--report-dir", type=Path, default=ROOT / "reports")
    args = parser.parse_args()
    version = tomllib.loads((ROOT / "Cargo.toml").read_text())["workspace"]["package"]["version"]
    if not re.fullmatch(r"\d+\.\d+\.\d+", version):
        raise ValueError("Expected a numeric release version")
    label = version + ("-" + args.variant if args.variant else "")
    dist = args.dist.resolve()
    reports = args.report_dir.resolve()
    export = args.export.resolve()
    checks = ("Test-iDrug-Offline.ps1", "Test-iDrug-Offline.cmd")
    if args.offline_checks:
        if args.variant:
            raise ValueError("Offline test bundle expects the standard Windows build")
        for name in (*checks, "Release.json"):
            if (export / name).exists() or (export / name).is_symlink():
                raise ValueError(f"Choose a fresh output directory for {name}")
    for folder in (dist, export, reports):
        folder.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix=".package-", dir=dist) as temp:
        stage = Path(temp) / f"iDRUG-{label}-windows-x64"
        files = prepare(stage, args, version)
        archive = stage.with_name(stage.name + "-portable.zip")
        portable(stage, files, archive)
        setup = Path(temp) / f"iDRUG-Setup-{label}.exe"
        nsis = ROOT / "toolchains/nsis/usr/bin/makensis"
        env = dict(os.environ, NSISDIR=str(ROOT / "toolchains/nsis/usr/share/nsis"))
        result = subprocess.run(
            [nsis, "-V3", f"-DVERSION={version}", f"-DSTAGE={stage}", f"-DOUTPUT={setup}",
             ROOT / "packaging/installer.nsi"], env=env, capture_output=True, text=True)
        (reports / "windows-installer-build.txt").write_text(result.stdout + "\n" + result.stderr)
        result.check_returncode()
        if setup.stat().st_size < 1024 * 1024 or setup.read_bytes()[:2] != b"MZ":
            raise ValueError("Invalid Windows installer")
        manifest = {name: sha(stage / name) for name in files}
        target = dist / stage.name
        if target.is_symlink():
            raise ValueError("Refusing to overwrite a link")
        if target.exists():
            if (target / "native-install.marker").read_text() != version:
                raise ValueError("Refusing to replace an unknown staging folder")
            inventory(target, args.variant)
            target.rename(Path(temp) / "old-stage")
        stage.rename(target)
        artifacts = []
        for f in [setup, archive]:
            dest = dist / f.name
            f.replace(dest)
            final = export / f.name
            if final != dest:
                with tempfile.TemporaryDirectory(dir=export) as out:
                    scratch = Path(out) / f.name
                    copy(dest, scratch)
                    if sha(scratch) != sha(dest):
                        raise ValueError(f"Export verification failed: {f.name}")
                    scratch.replace(final)
            artifacts.append({"path": str(final), "bytes": final.stat().st_size, "sha256": sha(final)})
        meta = {"version": version, "status": "release_candidate_tun_unverified",
                "artifacts": artifacts, "files": manifest}
        (reports / "windows-package-current.json").write_text(json.dumps(meta, indent=2) + "\n")
        if args.offline_checks:
            public = {**meta, "artifacts": [
                {**entry, "path": Path(entry["path"]).name} for entry in artifacts
            ]}
            for name in checks:
                with (export / name).open("xb") as file:
                    file.write((ROOT / "tools/stability" / name).read_bytes())
            with (export / "Release.json").open("x", encoding="utf-8") as file:
                file.write(json.dumps(public, indent=2) + "\n")
        print(json.dumps(artifacts, indent=2))


if __name__ == "__main__":
    main()
