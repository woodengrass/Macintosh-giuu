#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

app=build/BumpLab.app
stage=$(mktemp -d "$PWD/.build-stage.XXXXXX")
trap 'rm -r "$stage"' EXIT
bundle="$stage/BumpLab.app"
mkdir -p "$bundle/Contents/MacOS" build
cp Info.plist "$bundle/Contents/Info.plist"
plutil -lint "$bundle/Contents/Info.plist"
xcrun swiftc -O -swift-version 5 -target arm64-apple-macosx13.0 \
    Sources/*.swift -o "$bundle/Contents/MacOS/BumpLab"
codesign --force --sign - "$bundle"
codesign --verify --strict "$bundle"
ditto "$bundle" "$app"
echo "Built $app (Apple Silicon, macOS 13+)"
