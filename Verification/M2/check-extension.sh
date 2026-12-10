#!/bin/sh
set -eu

cd "$(dirname "$0")/../.."
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT

cp Package.swift "$scratch/"
cp -R Sources Tests "$scratch/"
tests="$scratch/Tests/ADBKitTests"
cp FileProviderExtension/*.swift Verification/M2/FixtureHost.swift "$tests/"
cp App/AppActivity.swift "$tests/"
sed 's/final class FinderListenerVerification/final class M2MenuVerification/' App/FinderListenerVerification.swift > "$tests/M2MenuVerification.swift"
cat Verification/M2/MenuHostFixture.swift >> "$tests/M2MenuVerification.swift"
# These callback replays share the package's private scripted ADB peers.
cat Verification/M6/ExtensionCallbacks.swift Verification/M2/ExtensionCallbacks.swift >> "$tests/ADBFileSystemTests.swift"

# Use the fixture store's directory for stages. No Finder domain is installed.
python3 - "$tests/FileProviderExtension.swift" <<'PY'
from pathlib import Path
import sys

provider = Path(sys.argv[1])
source = provider.read_text()
anchor = """        guard let manager = NSFileProviderManager(for: domain) else { throw CocoaError(.fileReadUnknown) }
        let directory = try manager.temporaryDirectoryURL()"""
assert source.count(anchor) == 1
provider.write_text(source.replace(anchor, "        let directory = try AndroidDevicesLocation.browseStore().url.deletingLastPathComponent()"))
PY

# If a callback invokes adb, including through the SDK path, record it.
mkdir -p "$scratch/sdk/platform-tools"
cat > "$scratch/sdk/platform-tools/adb" <<'PEER'
#!/bin/sh
: > "$ADB_M2_ADB_START"
exit 1
PEER
chmod +x "$scratch/sdk/platform-tools/adb"
export ADB_M2_ADB_START="$scratch/adb-started"
export ANDROID_HOME="$scratch/sdk"
export ANDROID_SDK_ROOT="$scratch/sdk"
export PATH="$scratch/sdk/platform-tools:$PATH"

swift test --package-path "$scratch" --filter ADBFileSystemTests/testSleepProvider "$@"
test ! -e "$ADB_M2_ADB_START"
