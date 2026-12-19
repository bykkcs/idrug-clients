#!/usr/bin/env bash
# Linux only. Compile the same staged sources and dependencies as the portable tests.
set -euo pipefail
cd "$(dirname "$0")/.."
bash Scripts/test-portable.sh
cd build/PortableTests
build=.build/debug
# Link only Yams and swift-crypto dependencies. Exclude all test objects and XCTest main.
grep -v '/Subscriptions[^/]*\.build/' "$build/SubscriptionsPackageTests.product/Objects.LinkFileList" > dependencies.list
swiftc -swift-version 6 -parse-as-library -O -I "$build/Modules" -I .build/checkouts/Yams/Sources/CYaml/include \
    Inputs/{Models,ConfigParser,SubscriptionParser,AllowedNetwork,TunnelJournal,Profile,Contracts,Direct,LibraryStore}.swift \
    ../../Scripts/LibraryBenchmark.swift @dependencies.list -lstdc++ -o run-bench
echo 'mode rss_before_KiB rss_after_KiB peak_KiB cpu_ms_for_five_updates'
for i in 1 2 3 4 5; do
    ./run-bench legacy
    ./run-bench pages
done | tee measurements.txt
python3 - <<'PY'
from pathlib import Path
from statistics import median
rows = [line.split() for line in Path('measurements.txt').read_text().splitlines()]
for mode in ('legacy', 'pages'):
    data = [list(map(float, row[1:])) for row in rows if row[0] == mode]
    assert len(data) == 5
    print('median', mode, *map(median, zip(*data)))
PY
