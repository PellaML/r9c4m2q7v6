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

metal = subprocess.run(["xcrun", "--sdk", "macosx", "metal", "--version"],
                       stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
receipt = {
    "label": os.environ["MATRIX_LABEL"],
    "run_id": os.environ["GITHUB_RUN_ID"],
    "attempt": os.environ["GITHUB_RUN_ATTEMPT"],
    "commit": os.environ["GITHUB_SHA"],
    "arch": value("uname", "-m"),
    "os": value("sw_vers", "-productVersion"),
    "os_build": value("sw_vers", "-buildVersion"),
    "sdk": value("xcrun", "--sdk", "macosx", "--show-sdk-version"),
    "sdk_build": value("xcrun", "--sdk", "macosx", "--show-sdk-build-version"),
    "xcode": value("xcodebuild", "-version").splitlines(),
    "swift": value("xcrun", "swiftc", "--version").splitlines()[0],
    "rust": value("rustc", "--version"),
    "offline_metal_version_exit": metal.returncode,
    "offline_metal_version_output": metal.stdout.strip().splitlines()[:4],
}
with open(sys.argv[1], "w") as stream:
    json.dump(receipt, stream, sort_keys=True, indent=2)
PY

build=0
probe=99
{
  rustc --edition=2021 -O "$here/cases.rs" -o "$out/cases" &&
  "$out/cases" > "$out/cases.json" &&
  xcrun --sdk macosx swiftc -swift-version 5 -O -target arm64-apple-macos15.0 \
    "$here/probe.swift" -o "$out/probe"
} > "$out/results/build.txt" 2>&1 || build=$?
if (( build == 0 )); then
  probe=0
  {
    "$out/probe" "$here/probe.metal" "$out/cases.json" "$out/results/summary.json" &&
    python3 "$here/verify.py" "$out/results/summary.json"
  } > "$out/results/stdout.txt" 2> "$out/results/stderr.txt" || probe=$?
fi
printf '{"build_exit": %d, "probe_exit": %d}\n' "$build" "$probe" > "$out/command-exit.json"
cat "$out/command-exit.json"
if (( build != 0 )); then cat "$out/results/build.txt"; exit 1; fi
if (( probe != 0 )); then cat "$out/results/stderr.txt"; exit 1; fi
test -s "$out/results/summary.json"
shasum -a 256 "$out/results/summary.json"
