#!/bin/bash
set -eu
cd "$(dirname "$0")"
mkdir -p .build
work="$(mktemp -d .build/relay.XXXXXXXX)"
trap 'rm -rf "$work"' EXIT
app="$work/Relay.app"
res="$app/Contents/Resources"
mkdir -p "$res" "$app/Contents/MacOS"
swift Resources/Icon.swift "$work"
iconutil -c icns "$work/Relay.iconset" -o "$res/Relay.icns"
cp Resources/Info.plist "$app/Contents/"
cp Resources/*.png Resources/*.txt "$work"/RelayTemplate*.png "$res/"
swiftc -swift-version 5 -O Sources/*.swift -o "$app/Contents/MacOS/Relay"
codesign --force -s "${SIGN_IDENTITY:--}" --timestamp=none "$app"
codesign --verify --strict "$app"
if [ -e .build/Relay.app ]; then mv .build/Relay.app "$work/old.app"; fi
mv "$app" .build/
echo "Built .build/Relay.app"
