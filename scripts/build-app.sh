#!/bin/sh
set -eu
cd "$(dirname "$0")/.."

swift build -c release
app="build/BlueBridge.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS"
cp .build/release/bluebridge "$app/Contents/MacOS/BlueBridge"
cp Support/App-Info.plist "$app/Contents/Info.plist"
codesign --force --sign - "$app"
echo "Built $app"
