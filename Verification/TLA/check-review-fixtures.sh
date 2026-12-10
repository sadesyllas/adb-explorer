#!/bin/sh
set -eu

cd "$(dirname "$0")/../.."
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
cp Package.swift "$scratch/"
cp -R Sources Tests "$scratch/"
tests="$scratch/Tests/ADBKitTests"
cp FileProviderExtension/*.swift "$tests/"
sh Verification/M2/awake-provider-fixture.sh "$tests/"
cat Verification/M6/ExtensionCallbacks.swift Verification/TLA/DeletionRecoveryFixture.swift >> "$tests/ADBFileSystemTests.swift"
cat Verification/TLA/DiscoveryEvidenceFixture.swift >> "$tests/ADBLocalServerDiscoveryTests.swift"
cat Verification/TLA/PublisherHandoffFixture.swift >> "$tests/DeviceFolderPublisherTests.swift"
cat Verification/TLA/ConflictNoticeFixture.swift >> "$tests/FileProviderExtension.swift"
swift test --package-path "$scratch" --filter 'testM13|ConflictNoticeTests' "$@"
