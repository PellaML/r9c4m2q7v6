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
    "run_id": os.environ["GITHUB_RUN_ID"],
    "attempt": os.environ["GITHUB_RUN_ATTEMPT"],
    "commit": os.environ["GITHUB_SHA"],
    "arch": value("uname", "-m"),
    "os": value("sw_vers", "-productVersion"),
    "os_build": value("sw_vers", "-buildVersion"),
    "sdk": value("xcrun", "--sdk", "macosx", "--show-sdk-version"),
    "xcode": value("xcodebuild", "-version").splitlines(),
    "swift": value("xcrun", "swiftc", "--version").splitlines()[0],
}
with open(sys.argv[1], "w") as stream:
    json.dump(receipt, stream, sort_keys=True, indent=2)
PY

build=0
probe=99
xcrun --sdk macosx swiftc -swift-version 5 -O -target arm64-apple-macos15.0 \
  "$here/probe.swift" -o "$out/probe" > "$out/results/build.txt" 2>&1 || build=$?
if (( build == 0 )); then
  probe=0
  "$out/probe" "$here/probe.metal" "$out/results/summary.json" \
    > "$out/results/stdout.txt" 2> "$out/results/stderr.txt" || probe=$?
fi
printf '{"build_exit": %d, "probe_exit": %d}\n' "$build" "$probe" > "$out/command-exit.json"
cat "$out/command-exit.json"
if (( build != 0 )); then cat "$out/results/build.txt"; exit 1; fi
if (( probe != 0 )); then cat "$out/results/stderr.txt"; exit 1; fi
test -s "$out/results/summary.json"
shasum -a 256 "$out/results/summary.json"
