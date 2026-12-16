set -euo pipefail
bash Core/build.sh
xcodegen generate
sim=$(xcrun simctl list devices available -j | python3 -c 'import json,sys; print(next(d["udid"] for k,ds in sorted(json.load(sys.stdin)["devices"].items(),reverse=True) if "iOS" in k for d in ds if d["name"].startswith("iPhone")))')
xcodebuild -quiet -project iDrug.xcodeproj -scheme iDrug -destination "id=$sim" -derivedDataPath build/Derived test
