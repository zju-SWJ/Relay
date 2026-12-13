#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
cp Sources/*.swift "$work/"
cp Tests/FakeAgent.py "$work/agent"
chmod +x "$work/agent"
sed '/^start()$/,$d' Sources/main.swift > "$work/main.swift"
cat Tests/DiscussionChecks.swift Tests/Forwarding.swift Tests/Integration.swift >> "$work/main.swift"
cd "$work"
swiftc -swift-version 5 -D RELAY_TESTS *.swift -o checks
./checks
