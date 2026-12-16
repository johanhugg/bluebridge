#!/bin/sh
set -eu
cd "$(dirname "$0")/.."

swift build -c release
app="build/LDAC Bridge.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS"
cp .build/release/a2dp-probe "$app/Contents/MacOS/LDAC Bridge"
cp Support/App-Info.plist "$app/Contents/Info.plist"
codesign --force --sign - "$app"
echo "Built $app"
