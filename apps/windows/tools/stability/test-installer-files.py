#!/usr/bin/env python3
"""Exercise the actual NSIS file transaction in a disposable Windows folder from WSL.

Never run the production installer. This copy has no directory picker, registry
operations, shortcuts or working uninstaller. Only run with a local trusted build.
"""
import argparse
import json
import os
from pathlib import Path
import re
import runpy
import subprocess
import tempfile
import tomllib

ROOT = Path(__file__).resolve().parents[2]
PACKAGING = ROOT / "packaging"


def windows(path):
    return subprocess.check_output(["wslpath", "-w", str(path)], text=True).strip()


def make_fixture(dest):
    text = (PACKAGING / "installer.nsi").read_text()
    macros = (PACKAGING / "core-files.nsh").read_text()
    # Do not let a change to the installer's layout weaken isolation silently.
    text = re.sub(r"^(!define KEY |InstallDir).*?$", "", text, flags=re.MULTILINE)
    text = text.replace('!define PRODUCT "iDrug Connections"', '!define PRODUCT "iDrug file test"')
    first = text.index(' CreateDirectory "$SMPROGRAMS')
    text = text[:first] + text[text.index(" Goto install_done", first):]
    text = text[:text.index('Section "Uninstall"')] + 'Section "Uninstall"\n Abort\nSectionEnd\n'
    text = text.replace("SetCompressor /SOLID lzma", "SetCompressor zlib\nSilentInstall silent")
    text = text.replace("Function .onInit", r'''Function .onInit
  ReadEnvStr $0 "IDRUG_TEST_TEMP"
  StrCmp $0 "" reject_fixture
  StrCmp $EXEDIR "$0" 0 reject_fixture
  IfFileExists "$EXEDIR\rc-scratch-only.marker" found_fixture
 reject_fixture:
  SetErrorLevel 9
  Abort
 found_fixture:
  StrCpy $INSTDIR "$EXEDIR\Проверка iDRUG Connections Runtime Test"''')
    verify = '  !insertmacro VerifyPayload "$INSTDIR" install_failed'
    failure = r'  IfFileExists "$EXEDIR\fault.inject" install_failed'
    text = text.replace(verify, failure + "\n" + verify)
    prohibited = ("writereg", "deletereg", "readreg", "hkcu", "hklm", "$desktop",
                  "$smprograms", "createshortcut", "$localappdata", "installdirregkey")
    if (text.count("StrCpy $INSTDIR") != 1 or text.count(failure) != 1
            or any(t in (text + macros).lower() for t in prohibited)):
        raise ValueError("Check fixture isolation against current NSIS source")
    for line in (text + macros).splitlines():
        if line.strip().lower().startswith("exec") and not (
                line.strip().startswith("ExecWait ") and line.endswith(" --installer-core-mask' $0")):
            raise ValueError(f"Unexpected execution in fixture: {line}")
    (dest / "check.nsi").write_text(text)
    (dest / "core-files.nsh").write_text(macros)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("manifest", type=Path, help="Local output from package-windows.py --offline-checks")
    parser.add_argument("--dist", type=Path, default=ROOT / "dist")
    parser.add_argument("--legacy-0316", action="store_true",
                        help="Also test the original 0.3.16 tray deadlock with a disposable profile")
    args = parser.parse_args()
    version = tomllib.loads((ROOT / "Cargo.toml").read_text())["workspace"]["package"]["version"]
    if not re.fullmatch(r"\d+\.\d+\.\d+", version):
        raise ValueError("Expected a numeric version")
    stage = args.dist.resolve() / f"iDRUG-{version}-windows-x64"
    package = runpy.run_path(str(ROOT / "tools/package-windows.py"))
    files = {f: package["sha"](stage / f) for f in package["inventory"](stage, None)}
    report = json.loads(args.manifest.read_text())
    if (report["version"] != version or report["files"] != files
            or any(files["cores/" + f] != digest for f, digest in package["pins"]().items())):
        raise ValueError("Staged build or cores disagree with release inventory")
    nsis = ROOT / "toolchains/nsis/usr"
    with tempfile.TemporaryDirectory(prefix="idrug-installer-") as name:
        work = Path(name)
        make_fixture(work)
        exe = work / "scratch-check.exe"
        subprocess.run([nsis / "bin/makensis", "-V1", f"-DVERSION={version}", f"-DSTAGE={stage}",
                        f"-DOUTPUT={exe}", work / "check.nsi"], check=True,
                       env=dict(os.environ, NSISDIR=str(nsis / "share/nsis")))
        control = work / "inventory.json"
        control.write_text(json.dumps(files))
        extra = {
            "IDRUG_TEST_MANIFEST": windows(control),
            "IDRUG_TEST_FIXTURE": windows(exe),
            "IDRUG_TEST_HASH": package["sha"](exe),
            "IDRUG_TEST_LEGACY_UI": "",
        }
        if args.legacy_0316:
            legacy = args.dist.resolve() / "iDRUG-0.3.16-windows-x64/idrug-desktop.exe"
            if package["sha"](legacy) != "76da12e5dfe1e1339b940df8bbfb89997b9e91b97c079f8b4f50509841927194":
                raise ValueError("Expected the pinned 0.3.16 desktop binary")
            extra["IDRUG_TEST_LEGACY_UI"] = windows(legacy)
        env = dict(os.environ, **extra, WSLENV=":".join([*extra, os.getenv("WSLENV", "")]))
        script = Path(__file__).with_name("Test-InstallerFiles.ps1").read_text(encoding="utf-8-sig")
        subprocess.run(["powershell.exe", "-NoProfile", "-NonInteractive", "-Command", script],
                       env=env, check=True)


if __name__ == "__main__":
    main()
