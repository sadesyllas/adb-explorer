#!/bin/sh
set -eu

cd "$(dirname "$0")/../.."
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT

cp Package.swift "$scratch/"
cp -R Sources Tests "$scratch/"
cp FileProviderExtension/*.swift "$scratch/Tests/ADBKitTests/"
sh Verification/M2/awake-provider-fixture.sh "$scratch/Tests/ADBKitTests"
# Private test fixture helpers are visible to extensions in the same file.
cat Verification/M11/ExtensionCallbacks.swift >> "$scratch/Tests/ADBKitTests/ADBFileSystemTests.swift"
swift test --package-path "$scratch" --filter ADBFileSystemTests/testM11Extension "$@"
