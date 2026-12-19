#!/usr/bin/env bash
# Offline fixtures only. SwiftPM may fetch pinned dependencies on the first run.
set -euo pipefail
cd "$(dirname "$0")/.."
work="$PWD/build/PortableTests"
stage="$work/Inputs"
mkdir -p "$work/smart" "$stage"
python3 - "$stage" ../macos/Sources/iDrug/Core/{Models,SubscriptionParser,ConfigParser}.swift \
   Shared/{AllowedNetwork,SmartSnapshot,TunnelJournal}.swift \
   App/{Profile,Contracts,Direct}.swift App/Domain/*/*.swift \
   App/Infrastructure/Networking/GeoTransfer.swift App/Infrastructure/Storage/LibraryStore.swift \
   App/Features/Locations/{LocationCatalog,TrafficSampling}.swift \
   PacketTunnel/{PhysicalPathPolicy,PacketLifecycle,PacketBatch,PacketMemoryPolicy}.swift \
   Tests/{Contracts,Parser,SmartSnapshot,GeoTransfer,PhysicalPath,LibraryStore,PacketLifecycle,LocationCatalog,SubscriptionDecoder,ApplicationPolicy}Tests.swift <<'PY'
from pathlib import Path
import sys
directory = Path(sys.argv[1])
sources = list(map(Path, sys.argv[2:]))
if {p.name for p in directory.glob("*.swift")} - {p.name for p in sources}:
    raise SystemExit("Unexpected Swift files in " + str(directory))
for source in sources:
    target = directory / source.name
    content = source.read_text().replace("import CryptoKit\n", "import Crypto\n")
    if not target.is_file() or target.read_text() != content:
        target.write_text(content)
PY
cat > "$work/Package.swift" <<'SWIFT'
// swift-tools-version: 6.0
import PackageDescription
let package = Package(name: "Subscriptions", dependencies: [
    .package(url: "https://github.com/jpsim/Yams.git", exact: "6.3.0"),
    .package(url: "https://github.com/apple/swift-crypto.git", exact: "3.12.3")
], targets: [
    .testTarget(name: "Subscriptions", dependencies: [
        .product(name: "Yams", package: "Yams"), .product(name: "Crypto", package: "swift-crypto")
    ], path: "Inputs")
])
SWIFT
export IOS_SMART_OUTPUT="$work/smart"
export IOS_SMART_GEO="$work/Routing.json"
export IOS_MIXED_FIXTURE="$PWD/../android/ui/src/test/resources/full-profile/mixed.json"
gzip -dc ../android/ui/src/main/resources/idrug/incy-routing.json.gz > "$IOS_SMART_GEO"
swift test --package-path "$work" -j 4 -Xswiftc -strict-concurrency=complete "$@"
