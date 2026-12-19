#!/usr/bin/env bash
# Linux. Run test-portable.sh first. Only the local, bundled Routing.json is read.
set -euo pipefail
cd "$(dirname "$0")/../build/PortableTests"
build=.build/debug
grep -v '/Subscriptions[^/]*\.build/' "$build/SubscriptionsPackageTests.product/Objects.LinkFileList" > geo-dependencies.list
swiftc -swift-version 6 -parse-as-library -O -whole-module-optimization \
    -I "$build/Modules" -I .build/checkouts/Yams/Sources/CYaml/include \
    Inputs/{Models,ConfigParser,SubscriptionParser,AllowedNetwork,TunnelJournal}.swift \
    ../../App/{Profile,Contracts,Direct}.swift ../../App/Domain/Subscriptions/SubscriptionDecoder.swift \
    ../../Scripts/GeoBenchmark.swift @geo-dependencies.list -lstdc++ -o run-geo
echo 'mode fixture_bytes result_bytes peak_KiB cpu_ms'
for i in 1 2 3 4 5; do
    ./run-geo import
    ./run-geo merge
done | tee geo-measurements.txt
