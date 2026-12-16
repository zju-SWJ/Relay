#!/bin/bash
set -eu
cd "$(dirname "$0")"
mkdir -p .build
work="$(mktemp -d .build/relay.XXXXXXXX)"
trap 'rm -rf "$work"' EXIT
app="$work/Relay.app"
res="$app/Contents/Resources"
mkdir -p "$res" "$app/Contents/MacOS"
swiftc -parse-as-library Resources/Icon.swift -o "$work/Icon"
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
sign_identity="${SIGN_IDENTITY:-}"
sign_label="$sign_identity"
if [ -z "$sign_identity" ]; then
  detected="$(security find-identity -v -p codesigning 2>/dev/null | awk '
    match($0, /"[^"]+"/) {
      name = substr($0, RSTART + 1, RLENGTH - 2)
      if (name ~ /^Developer ID Application:/ && !dev_id) { dev_id = $2; dev_name = name }
      else if (name ~ /^Apple Development:/ && !apple_dev) { apple_dev = $2; apple_name = name }
    }
    END {
      if (dev_id) printf "%s\t%s\n", dev_id, dev_name
      else if (apple_dev) printf "%s\t%s\n", apple_dev, apple_name
    }
  ' || true)"
  if [ -n "$detected" ]; then
    sign_identity="${detected%%$'\t'*}"
    sign_label="${detected#*$'\t'}"
  else
    sign_identity="-"
    sign_label="ad-hoc (-)"
  fi
fi
codesign --force -s "$sign_identity" --timestamp=none "$app"
codesign --verify --strict "$app"
if [ -e .build/Relay.app ]; then mv .build/Relay.app "$work/old.app"; fi
mv "$app" .build/
echo "Built .build/Relay.app (signed with: $sign_label)"
