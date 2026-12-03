#!/bin/sh
set -eu

: "${ADB_EXPLORER_TEAM_ID:?Set ADB_EXPLORER_TEAM_ID for an installed Apple Development identity}"
cd "$(dirname "$0")/../.."
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT

xcodebuild -project ADBExplorer.xcodeproj -scheme ADBExplorer -configuration Debug \
    -destination 'platform=macOS,arch=arm64' -derivedDataPath "$scratch/derived" \
    -disableAutomaticPackageResolution DEVELOPMENT_TEAM="$ADB_EXPLORER_TEAM_ID" \
    CODE_SIGN_IDENTITY='Apple Development' build > "$scratch/build.log" 2>&1 || {
        cat "$scratch/build.log" >&2
        exit 1
    }
app="$scratch/derived/Build/Products/Debug/ADB Explorer.app"
provider="$app/Contents/PlugIns/ADBExplorerFileProvider.appex"
codesign --verify --strict --deep "$app"
codesign --verify --strict "$provider"
test "$(plutil -extract CFBundleDisplayName raw "$app/Contents/Info.plist")" = 'ADB Explorer'
test "$(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist")" = org.adbexplorer.ADBExplorer
test "$(plutil -extract CFBundleIdentifier raw "$provider/Contents/Info.plist")" = org.adbexplorer.ADBExplorer.FileProvider
test "$(plutil -extract CFBundleURLTypes.0.CFBundleURLSchemes.0 raw "$app/Contents/Info.plist")" = org.adbexplorer.ADBExplorer
for bundle in "$app" "$provider"; do
    test "$(plutil -extract LSMinimumSystemVersion raw "$bundle/Contents/Info.plist")" = 13.0
done
test "$(plutil -extract CFBundleIconName raw "$app/Contents/Info.plist")" = AppIcon
icon=$(plutil -extract CFBundleIconFile raw "$app/Contents/Info.plist")
test -s "$app/Contents/Resources/${icon%.icns}.icns"
test "$(plutil -extract CFBundleIcons.CFBundlePrimaryIcon.CFBundleSymbolName raw "$provider/Contents/Info.plist")" = BrassScoutSidebar
assetutil --info "$app/Contents/Resources/Assets.car" > "$scratch/app.json"
assetutil --info "$provider/Contents/Resources/Assets.car" > "$scratch/provider.json"
python3 - "$scratch" <<'PY'
import json
from pathlib import Path
import sys

scratch = Path(sys.argv[1])
for bundle, symbol in [("app", "BrassScout"), ("provider", "BrassScoutSidebar")]:
    catalog = json.loads((scratch / (bundle + ".json")).read_text())
    matches = [entry for entry in catalog if entry.get("Name") == symbol]
    assert matches, symbol
    print(f"{bundle}: {symbol}, {len(matches)} compiled catalog entries")
PY
printf '%s\n' 'Both macOS 13.0 build targets passed strict verification. AppIcon and provider symbol selected.'
