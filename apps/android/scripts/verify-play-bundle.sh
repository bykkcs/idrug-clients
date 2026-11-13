#!/usr/bin/env bash
set -euo pipefail
project_dir=$(cd "$(dirname "$0")/.." && pwd)
cd "$project_dir"
bundle=${1:?Provide the signed release AAB}
python3 scripts/check-play-artifact.py "$bundle"
java scripts/VerifyBundleSignature.java "$bundle"
