#!/bin/sh
set -eu

cd "$(dirname "$0")/../.."
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT

cp Package.swift "$scratch/"
cp -R Sources Tests "$scratch/"
cp FileProviderExtension/*.swift "$scratch/Tests/ADBKitTests/"
sh Verification/M2/awake-provider-fixture.sh "$scratch/Tests/ADBKitTests"
cat Verification/M6/ExtensionCallbacks.swift Verification/M8/ExtensionCallbacks.swift >> "$scratch/Tests/ADBKitTests/ADBFileSystemTests.swift"
swift test --package-path "$scratch" --filter ADBFileSystemTests/testM8Extension "$@"
