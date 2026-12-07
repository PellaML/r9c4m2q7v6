#!/bin/bash
set -euo pipefail
out="${1:?output directory}"
here="$(cd "$(dirname "$0")" && pwd)"
mkdir -p "$out/results"

python3 - "$out/run-receipt.json" <<'PY'
import json
import os
import subprocess
import sys

def value(*args):
    return subprocess.check_output(args, text=True).strip()

receipt = {
    "label": os.environ["MATRIX_LABEL"],
    "repository": os.environ["GITHUB_REPOSITORY"],
    "run_id": os.environ["GITHUB_RUN_ID"],
    "attempt": os.environ["GITHUB_RUN_ATTEMPT"],
    "branch": os.environ["GITHUB_REF_NAME"],
    "commit": os.environ["GITHUB_SHA"],
    "arch": value("uname", "-m"),
    "os": value("sw_vers", "-productVersion"),
    "os_build": value("sw_vers", "-buildVersion"),
    "xcode": value("xcodebuild", "-version").splitlines(),
    "sdk": value("xcrun", "--sdk", "macosx", "--show-sdk-version"),
    "sdk_build": value("xcrun", "--sdk", "macosx", "--show-sdk-build-version"),
    "swift": value("xcrun", "swiftc", "--version").splitlines()[0],
}
if receipt["arch"] != "arm64":
    raise ValueError("expected arm64")
with open(sys.argv[1], "w") as stream:
    json.dump(receipt, stream, sort_keys=True, indent=2)
    stream.write("\n")
PY

xcrun --sdk macosx swiftc -swift-version 5 -O -target arm64-apple-macos15.0 \
  "$here/probe.swift" -o "$out/probe"
"$out/probe" "$here/probe.metal" "$out/results/summary.json"
python3 "$here/verify.py" "$out/results/summary.json"
shasum -a 256 "$out/results/summary.json"
