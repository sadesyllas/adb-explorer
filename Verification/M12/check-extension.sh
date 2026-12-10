#!/bin/sh
set -eu

cd "$(dirname "$0")/../.."
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT

cp Package.swift "$scratch/"
cp -R Sources Tests "$scratch/"
cp FileProviderExtension/*.swift Verification/M12/ImageFixtures.swift "$scratch/Tests/ADBKitTests/"
sh Verification/M2/awake-provider-fixture.sh "$scratch/Tests/ADBKitTests"
# The replay shares the storage fixtures with the existing M11 callback tests.
cat Verification/M11/ExtensionCallbacks.swift Verification/M12/ThumbnailCallbacks.swift \
    >> "$scratch/Tests/ADBKitTests/ADBFileSystemTests.swift"
swift test --package-path "$scratch" --filter ADBFileSystemTests/testM12Extension "$@"
