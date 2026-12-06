#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

app=build/Giuu.app
stage=$(mktemp -d "$PWD/.build-stage.XXXXXX")
trap 'rm -r "$stage"' EXIT
bundle="$stage/Giuu.app"
mkdir -p "$bundle/Contents/MacOS" build
cp Giuu/Info.plist "$bundle/Contents/Info.plist"
plutil -lint "$bundle/Contents/Info.plist"
xcrun swiftc -O -swift-version 5 -target arm64-apple-macosx13.0 \
    Sources/Accelerometer.swift Giuu/*.swift -o "$bundle/Contents/MacOS/Giuu"
codesign --force --sign - "$bundle"
codesign --verify --strict "$bundle"
ditto "$bundle" "$app"
echo "Built $app (Apple Silicon, macOS 13+)"
