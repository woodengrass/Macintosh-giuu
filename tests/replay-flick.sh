#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

scratch=$(mktemp -d)
trap 'rm -r "$scratch"' EXIT
xcrun swiftc -swift-version 5 Sources/Accelerometer.swift Giuu/Flick.swift \
  tests/FlickReplay.swift -o "$scratch/replay-flick"
gzip -dc tests/flick-practice.csv.gz | "$scratch/replay-flick" "$@"
