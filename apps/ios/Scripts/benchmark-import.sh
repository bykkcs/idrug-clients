#!/usr/bin/env bash
# Linux. Run test-portable.sh to stage pinned SwiftPM dependencies first.
set -euo pipefail
cd "$(dirname "$0")/../build/PortableTests"
build=.build/debug
grep -v '/Subscriptions[^/]*\.build/' "$build/SubscriptionsPackageTests.product/Objects.LinkFileList" > import-dependencies.list
swiftc -swift-version 6 -parse-as-library -O -whole-module-optimization \
    -I "$build/Modules" -I .build/checkouts/Yams/Sources/CYaml/include \
    Inputs/{Models,ConfigParser,SubscriptionParser,AllowedNetwork,TunnelJournal}.swift \
    ../../App/{Profile,Contracts,Direct}.swift ../../App/Domain/Subscriptions/{SubscriptionDecoder,LibraryImport}.swift \
    ../../Scripts/ImportBenchmark.swift @import-dependencies.list -lstdc++ -o run-import
echo 'mode fixture_bytes peak_KiB cpu_ms'
for i in 1 2 3 4 5; do
    ./run-import whole
    ./run-import bounded
    ./run-import full-refresh
    ./run-import reuse
done | tee import-measurements.txt
