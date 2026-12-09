#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

probe=build/stereo-probe
mkdir -p build
xcrun swiftc -O -swift-version 5 -target arm64-apple-macosx13.0 \
    StereoProbe/*.swift \
    -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker StereoProbe/Info.plist \
    -o "$probe"
codesign --force --sign - "$probe"
echo "Built $probe (Apple Silicon, macOS 13+)"
