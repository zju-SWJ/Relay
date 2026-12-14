#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
cp Package.swift Package.resolved "$work/"
mkdir "$work/Sources"
cp Sources/*.swift "$work/Sources/"
cp Resources/CodexHooks.json "$work/"
cp Tests/FakeAgent.py "$work/agent"
chmod +x "$work/agent"
sed '/^start()$/,$d' Sources/main.swift > "$work/Sources/main.swift"
cat Tests/DiscussionChecks.swift Tests/Forwarding.swift Tests/Integration.swift >> "$work/Sources/main.swift"
cd "$work"
swift build --only-use-versions-from-resolved-file -Xswiftc -DRELAY_TESTS
bin="$(swift build --show-bin-path)"
mv agent CodexHooks.json Sources/
cd Sources
"$bin/Relay"
