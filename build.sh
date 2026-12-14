#!/bin/bash
set -eu
cd "$(dirname "$0")"
mkdir -p .build
work="$(mktemp -d .build/relay.XXXXXXXX)"
trap 'rm -rf "$work"' EXIT
app="$work/Relay.app"
res="$app/Contents/Resources"
mkdir -p "$res" "$app/Contents/MacOS"
swiftc Sources/RelayMark.swift Resources/Icon.swift -o "$work/Icon"
"$work/Icon" "$work"
iconutil -c icns "$work/Relay.iconset" -o "$res/Relay.icns"
cp Resources/Info.plist "$app/Contents/"
cp Resources/*.png Resources/*.txt "$work"/RelayTemplate*.png "$res/"
swift build -c release --only-use-versions-from-resolved-file
bin="$(swift build -c release --show-bin-path)"
cp "$bin/Relay" "$app/Contents/MacOS/"
cp -R "$bin/SwiftMath_SwiftMath.bundle" "$bin/textual_Textual.bundle" "$bin/swiftui-math_SwiftUIMath.bundle" "$res/"
for package in textual swiftui-math swift-concurrency-extras; do
  cp ".build/checkouts/$package/LICENSE" "$res/$package-LICENSE.txt"
done
cp .build/checkouts/SwiftMath/LICENSE "$res/SwiftMath-LICENSE.txt"
codesign --force -s "${SIGN_IDENTITY:--}" --timestamp=none "$app"
codesign --verify --strict "$app"
if [ -e .build/Relay.app ]; then mv .build/Relay.app "$work/old.app"; fi
mv "$app" .build/
echo "Built .build/Relay.app"
