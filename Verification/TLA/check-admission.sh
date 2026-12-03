#!/bin/sh
set -eu

cd "$(dirname "$0")/../.."
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
cp Package.swift "$scratch/"
cp -R Sources Tests "$scratch/"
cat Verification/TLA/WriteAdmissionBridge.swift >> "$scratch/Sources/ADBKit/AndroidStorageBrowser.swift"
cp Verification/TLA/WriteAdmissionTests.swift "$scratch/Tests/ADBKitTests/"
swift test --package-path "$scratch" --filter WriteAdmissionTests "$@"
