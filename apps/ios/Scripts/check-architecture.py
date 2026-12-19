#!/usr/bin/env python3
"""Check XcodeGen source membership and syntax locally. Requires PyYAML and Swift 6."""
from collections import Counter
from pathlib import Path
import re
import subprocess
import sys

import yaml


root = Path(__file__).resolve().parents[1]
spec = yaml.safe_load((root / "project.yml").read_text())


def check(ok, message):
    if not ok:
        sys.exit(message)


def swift_sources(target):
    files = []
    for entry in spec["targets"][target]["sources"]:
        path = root / (entry["path"] if isinstance(entry, dict) else entry)
        check(path.exists(), f"{target} source missing: {path}")
        if path.is_dir():
            files.extend(path.rglob("*.swift"))
        elif path.suffix == ".swift":
            files.append(path)
    duplicates = [name for name, count in Counter(p.name for p in files).items() if count > 1]
    check(not duplicates, f"{target} duplicate Swift filenames: {duplicates}")
    print(f"{target}: {len(files)} Swift files")
    return set(files)


def reject_imports(paths, forbidden):
    for path in paths:
        imports = set(re.findall(r"^\s*(?:@\w+\s+)*import\s+(\w+)", path.read_text(), re.M))
        check(not imports & forbidden, f"{path} imports {imports & forbidden}")


targets = {name: swift_sources(name) for name in spec["targets"]}
app = targets["iDrug"]
tests = targets["ParserTests"]
tunnel = targets["PacketTunnel"]
domain = set((root / "App/Domain").rglob("*.swift"))
check(domain and domain <= (app & tests), "Domain must compile with the app and portable unit tests")
location_models = {root / "App/Features/Locations" / source
                   for source in ("LocationCatalog.swift", "TrafficSampling.swift")}
check(location_models <= (app & tests), "Location models must compile with the app and portable unit tests")
check(not any(root / "App" in path.parents for path in tunnel), "App Swift source in PacketTunnel")
reject_imports(tunnel | domain | location_models, {"SwiftUI", "UIKit", "FirebaseCore", "FirebaseAuth", "GoogleSignIn"})
reject_imports(domain, {"NetworkExtension", "Network", "Security", "Combine"})
for name in ("PacketBatch", "PacketLifecycle", "PacketMemoryPolicy", "PhysicalPathPolicy"):
    path = root / "PacketTunnel" / (name + ".swift")
    check(path in (tests & tunnel) and path not in app, f"Incorrect target membership for {path}")
check(set((root / "Tests").rglob("*.swift")) <= tests, "Test source missing from ParserTests")
for name in ("Contracts", "Direct", "Profile"):
    path = root / "App" / (name + ".swift")
    check(path in (tests & app), f"Check ios-portable.yml and project.yml for {path}")

for target in ("arm64-apple-ios16.0", "arm64-apple-ios16.0-simulator",
               "arm64-apple-ios26.0", "arm64-apple-ios26.0-simulator"):
    sources = sorted(set.union(*targets.values()))
    subprocess.run(["swiftc", "-frontend", "-parse", "-swift-version", "6",
                    "-target", target, *sources], check=True)
    print(f"{target} syntax OK")
