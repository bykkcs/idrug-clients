#!/usr/bin/env python3
"""Read-only APK/AAB checks. Failure means do not publish, not a repair request.

Checks every packaged 64-bit ELF directly, including PT_GNU_RELRO end alignment.
Use apkanalyzer/bundletool separately for merged-manifest and signing verification.
"""
import argparse
import struct
import sys
import zipfile


def check(path, allow_self_update=False):
    errors = []
    with zipfile.ZipFile(path) as archive:
        names = archive.namelist()
        native_count = 0
        for name in names:
            if not allow_self_update and name in (
                "base/manifest/AndroidManifest.xml", "AndroidManifest.xml"
            ):
                manifest = archive.read(name)
                permission = "android.permission.REQUEST_INSTALL_PACKAGES"
                if permission.encode() in manifest or permission.encode("utf-16le") in manifest:
                    errors.append(f"Forbidden installer permission in {name}: {permission}")
            if name.endswith(".apk") or (not allow_self_update and "/ota/" in name.lower()):
                errors.append(f"Unexpected executable update artifact: {name}")
            if name.endswith(".dex") and not allow_self_update:
                data = archive.read(name)
                for marker in (b"REQUEST_INSTALL_PACKAGES", b"android.settings.MANAGE_UNKNOWN_APP_SOURCES",
                               b"Lpw/idrug/connections/ota/", b"application/vnd.android.package-archive"):
                    if marker in data:
                        errors.append(f"Forbidden self-install marker in {name}: {marker!r}")
            if not name.endswith(".so"):
                continue
            native_count += 1
            data = archive.read(name)
            if data[:6] != b"\x7fELF\x02\x01":
                errors.append(f"Unexpected non-ELF64 little-endian native file: {name}")
                continue
            # ELF64_Ehdr: e_phoff at 32, e_phentsize/e_phnum at 54/56.
            phoff = struct.unpack_from("<Q", data, 32)[0]
            entsize, count = struct.unpack_from("<HH", data, 54)
            loads = 0
            relro = 0
            before = len(errors)
            for index in range(count):
                kind, flags, offset, virt, phys, filesz, memsz, align = struct.unpack_from(
                    "<IIQQQQQQ", data, phoff + index * entsize)
                if kind == 1:
                    loads += 1
                    if align < 16384 or (virt - offset) % 16384:
                        errors.append(f"{name}: LOAD not 16-KB aligned")
                    if flags & 3 == 3:
                        errors.append(f"{name}: writable + executable LOAD segment")
                if kind == 0x6474E552:
                    relro += 1
                    if (virt + memsz) % 16384:
                        errors.append(f"{name}: RELRO end 0x{virt + memsz:x} is not 16-KB aligned")
            if not loads or not relro:
                errors.append(f"{name}: missing LOAD or GNU_RELRO")
            print(f"{'PASS' if before == len(errors) else 'FAIL'} {name}")
        if not native_count:
            errors.append("No native libraries found: wrong/incomplete artifact")
        print(f"Checked {native_count} native libraries; {len(errors)} errors")
    for error in errors:
        print(error, file=sys.stderr)
    return 1 if errors else 0


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("artifact")
    parser.add_argument("--allow-self-update", action="store_true",
                        help="Website channel only: allow OTA code, retain all native checks")
    args = parser.parse_args()
    sys.exit(check(args.artifact, args.allow_self_update))
