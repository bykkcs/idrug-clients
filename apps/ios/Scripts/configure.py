"""Configure an unsigned device IPA before signing. Never overwrite an existing IPA."""
import argparse
import copy
import os
from pathlib import Path
import plistlib
import shutil
import sys
import tempfile
import zipfile

ROOT = "Payload/iDrug.app/"
ID = "pw.idrug.connections"
INFO = ROOT + "Info.plist"
CONFIG = ROOT + "GoogleService-Info.plist"


def require(condition, message):
    if not condition:
        raise ValueError(message)


def prepared_info(ipa, options):
    names = ipa.namelist()
    require(len(names) == len(set(names)), "duplicate IPA member")
    require(not any("_CodeSignature" in n.split("/") or n.endswith("/embedded.mobileprovision")
                    for n in names if n.startswith(ROOT)), "input must be unsigned and unprovisioned")
    info = plistlib.loads(ipa.read(INFO))
    require(info.get("CFBundleIdentifier") == options.get("BUNDLE_ID") == ID, "app/config bundle ID mismatch")
    for field in ("CFBundleShortVersionString", "CFBundleVersion"):
        require(isinstance(info.get(field), str) and info[field].strip(), f"missing {field}")
    for ext in ("PacketTunnel", "LiveVPN"):
        metadata = plistlib.loads(ipa.read(ROOT + f"PlugIns/{ext}.appex/Info.plist"))
        require(metadata.get("CFBundleIdentifier") == ID + "." + ext, f"invalid {ext} bundle ID")

    for field in ("CLIENT_ID", "REVERSED_CLIENT_ID", "GOOGLE_APP_ID", "API_KEY"):
        require(isinstance(options.get(field), str) and options[field].strip(), f"missing Firebase {field}")
    client = options["CLIENT_ID"]
    scheme = options["REVERSED_CLIENT_ID"]
    require(client.endswith(".apps.googleusercontent.com") and scheme == ".".join(reversed(client.split("."))),
            "invalid Google callback/client pair")
    owned = {scheme}
    previous = info.get("GIDClientID")
    if isinstance(previous, str) and previous.endswith(".apps.googleusercontent.com"):
        owned.add(".".join(reversed(previous.split("."))))
    if CONFIG in names:
        old = plistlib.loads(ipa.read(CONFIG))
        old_scheme = old.get("REVERSED_CLIENT_ID")
        if isinstance(old_scheme, str) and old_scheme.startswith("com.googleusercontent.apps."):
            owned.add(old_scheme)
    types = info.setdefault("CFBundleURLTypes", [])
    require(isinstance(types, list), "invalid CFBundleURLTypes")
    result = []
    installed = False
    for entry in types:
        schemes = entry["CFBundleURLSchemes"]
        require(isinstance(schemes, list) and all(isinstance(s, str) for s in schemes), "invalid URL schemes")
        kept = []
        for existing in schemes:
            if existing not in owned:
                kept.append(existing)
            elif not installed:
                kept.append(scheme)
                installed = True
        if kept or not schemes:
            result.append({**entry, "CFBundleURLSchemes": kept})
    if not installed:
        result.append({"CFBundleURLName": ID + ".google", "CFBundleURLSchemes": [scheme]})
    info["CFBundleURLTypes"] = result
    info["GIDClientID"] = client
    return plistlib.dumps(info, fmt=plistlib.FMT_BINARY)


def configure(source, config, target):
    require(not os.path.lexists(target), "output already exists: choose a new output file")
    raw = config.read_bytes()
    options = plistlib.loads(raw)
    with zipfile.ZipFile(source) as ipa:
        info = prepared_info(ipa, options)
        # Work on the target filesystem. Link only after validation; link(2)
        # atomically refuses a destination created by somebody else meanwhile.
        with tempfile.TemporaryDirectory(dir=target.parent) as temp:
            path = Path(temp, "configured.ipa")
            with zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED) as out:
                out.comment = ipa.comment
                for entry in ipa.infolist():
                    item = copy.copy(entry)  # ZipFile.write mutates ZipInfo in place
                    if entry.filename in {INFO, CONFIG}:
                        out.writestr(item, info if entry.filename == INFO else raw)
                    else:
                        with ipa.open(entry) as src, out.open(item, "w") as dst:
                            shutil.copyfileobj(src, dst, 1 << 20)
                if CONFIG not in ipa.namelist():
                    out.writestr(CONFIG, raw)
            with zipfile.ZipFile(path) as check:
                require(check.testzip() is None and check.read(CONFIG) == raw, "configured IPA failed verification")
            os.link(path, target)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("source", "config", "target"):
        parser.add_argument(name, type=Path)
    try:
        configure(**vars(parser.parse_args()))
    except (OSError, ValueError, TypeError, KeyError, AttributeError, plistlib.InvalidFileException, zipfile.BadZipFile) as exc:
        sys.exit(f"configure: {exc}")
