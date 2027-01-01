"""Round-trip the Smart asset and load it with Xray in a networkless Bubblewrap sandbox."""

import argparse
import io
import json
import subprocess
import sys
import tempfile
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
COMPILER = ROOT / "scripts/compile-smart-sites.py"


def read_number(stream):
    number = 0
    for shift in range(0, 64, 7):
        byte = stream.read(1)
        if not byte:
            raise AssertionError("Truncated protobuf integer")
        number |= (byte[0] & 127) << shift
        if byte[0] < 128:
            return number
    raise AssertionError("Oversized protobuf integer")


def fields(data):
    stream = io.BytesIO(data)
    while stream.tell() < len(data):
        number, wire = divmod(read_number(stream), 8)
        if wire == 0:
            yield number, read_number(stream)
        elif wire == 2:
            length = read_number(stream)
            value = stream.read(length)
            if len(value) != length:
                raise AssertionError("Truncated protobuf field")
            yield number, value
        else:
            raise AssertionError(f"Unexpected wire type {wire}")


def compare(asset, source):
    [(field, body)] = fields(asset.read_bytes())
    site = fields(body)
    if field != 1 or next(site) != (1, b"BLOCKED"):
        raise AssertionError("Expected one BLOCKED category")
    expected = source.read_bytes().splitlines()
    count = 0
    for count, (number, domain) in enumerate(site, 1):
        if count > len(expected):
            raise AssertionError(f"Unexpected extra domain {count}")
        if number != 2 or list(fields(domain)) != [(1, 2), (2, expected[count - 1])]:
            raise AssertionError(f"Wrong matcher or value for domain {count}")
    if not count or count != len(expected):
        raise AssertionError(f"Expected {len(expected)} domains, got {count}")
    return count


def check_xray(binary, directory):
    # No inbounds or external destinations. Only the test config and generated
    # file are mounted, so no system geodata can satisfy the lookup.
    command = [
        "bwrap", "--unshare-all", "--unshare-net", "--die-with-parent", "--clearenv",
        "--dev", "/dev", "--proc", "/proc", "--tmpfs", "/tmp",
        "--ro-bind", str(binary.resolve(strict=True)), "/xray",
        "--ro-bind", str(directory), "/assets", "--chdir", "/assets",
        "--setenv", "XRAY_LOCATION_ASSET", "/assets",
        "/xray", "run", "-test", "-config", "config.json",
    ]
    for code in ("blocked", "missing"):
        config = {
            "outbounds": [{"protocol": "blackhole", "tag": "sink"}],
            "routing": {"rules": [{
                "type": "field", "domain": [f"ext:idrug-smart.dat:{code}"], "outboundTag": "sink",
            }]},
        }
        (directory / "config.json").write_text(json.dumps(config), encoding="utf-8")
        run = subprocess.run(command, capture_output=True, text=True, timeout=30)
        report = run.stdout + run.stderr
        if code == "blocked" and run.returncode != 0:
            raise AssertionError(f"Xray failed to load the asset: {report}")
        if code == "missing" and (run.returncode == 0 or code not in report.lower()):
            raise AssertionError(f"Expected a missing category error from Xray: {report}")


def test(source, binary):
    with tempfile.TemporaryDirectory() as work:
        directory = Path(work)
        asset = directory / "idrug-smart.dat"
        command = [sys.executable, "-I", str(COMPILER), "--source", str(source), "--output", str(asset)]
        subprocess.run(command, check=True, timeout=30)
        count = compare(asset, source)
        check_xray(binary, directory)
    print(f"PASS: {count} domain matchers, Xray loaded BLOCKED and rejected the absent category")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("xray", nargs="?", type=Path, default=ROOT.parent / "Xray-core/xray")
    parser.add_argument("--source", type=Path, default=ROOT / "internal/policy/blocked.txt")
    args = parser.parse_args()
    test(args.source, args.xray)
