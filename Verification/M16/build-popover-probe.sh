#!/bin/zsh
set -eu
cd "$(dirname "$0")/../.."
m16_root="$PWD"
: "${ADB_EXPLORER_TEAM_ID:?Set ADB_EXPLORER_TEAM_ID for an installed Apple Development identity}"
mkdir -p "$m16_root/DerivedData"
m16_copy=$(mktemp -d "$m16_root/DerivedData/M16-probe-source.XXXXXX")
for m16_item in ADBExplorer.xcodeproj App FileProviderExtension Sources Package.swift; do
    cp -R "$m16_item" "$m16_copy"
done
cp Verification/M16/SignedMenuProbe.swift "$m16_copy/m16-probe.swift"
python3 - "$m16_copy" <<'PY'
from pathlib import Path
import sys
root = Path(sys.argv[1])
controller = root / "App/DomainController.swift"
source = controller.read_text().replace(
    "        connection.start(atLogin: launchedAtLogin)",
    """        if ProcessInfo.processInfo.environment["ADB_M16_REMOVE_TRIAL_DOMAIN"] == "1" {
            Task {
                do {
                    if let trial = try await NSFileProviderManager.domains().first(where: {
                        $0.identifier.rawValue == "adb-explorer-m16-probe"
                    }) {
                        _ = try await NSFileProviderManager.remove(trial, mode: .preserveDirtyUserData)
                    }
                    print("Disposable M16 Finder domain removed")
                } catch {
                    print("Disposable M16 Finder domain cleanup failed: \\(error)")
                }
                quit()
            }
            return
        }
        connection.start(atLogin: launchedAtLogin)
        if let directory = ProcessInfo.processInfo.environment["ADB_M16_PROBE_DIRECTORY"] {
            let ports = ProcessInfo.processInfo.environment["ADB_M16_PROBE_PORTS"]!.split(separator: ",").compactMap { UInt16($0) }
            Task {
                do {
                    try await menu.runM16Probe(directory: URL(fileURLWithPath: directory), first: ports[0],
                                               second: ports[1], extras: Set(ports.dropFirst(2)))
                } catch {
                    print("M16 signed probe failed: \\(error)")
                    quit()
                }
            }
        }"""
)
controller.write_text(source.replace(
    "if NSWorkspace.shared.open(url) {\n                    status = nil",
    """M16Metrics.finderRequests += 1
                guard ProcessInfo.processInfo.environment["ADB_M16_APPROVED_FINDER_FIXTURE"] == "1",
                      Bundle.main.bundleIdentifier == "org.adbexplorer.ADBExplorer.M8Fixture" else { return }
                if NSWorkspace.shared.open(url) {
                    M16Metrics.finderLaunches += 1
                    status = nil"""
))
menu = root / "App/ADBExplorerApp.swift"
menu.write_text(menu.read_text().replace(
    "let button = statusItem?.button {",
    "let button = M16Metrics.probeAnchor ?? statusItem?.button {"
).replace(
    "if #available(macOS 14, *) {",
    'if #available(macOS 14, *), ProcessInfo.processInfo.environment["ADB_M16_TEST_COMPATIBILITY"] != "1" {'
).replace(
    ".font(.callout)",
    '.font(.callout)\n        .environment(\\.locale, Locale(identifier: "el_GR"))'
) + "\n" + (root / "m16-probe.swift").read_text())
connection = root / "App/ADBConnectionController.swift"
connection.write_text(connection.read_text().replace(
    'logger.debug("Refreshing local ADB listeners")',
    'M16Metrics.scans += 1\n            logger.debug("Refreshing local ADB listeners")'
).replace(
    'let executable = ADBExecutableLocation.find',
    'M16Metrics.starts += 1\n        let executable = ADBExecutableLocation.find'
).replace(
    'session.setAutomaticRestart(enabled, for: port)',
    'M16Metrics.restartActions += 1\n        session.setAutomaticRestart(enabled, for: port)'
))
location = root / "Sources/ADBKit/AndroidDevicesLocation.swift"
location.write_text(location.read_text().replace('"android-devices"', '"adb-explorer-m16-probe"').replace('"ADB Explorer"', '"ADB Explorer M16 Probe"'))
PY
printf 'Disposable source: %s\n' "$m16_copy"
m16_team=$ADB_EXPLORER_TEAM_ID
xcodebuild -project "$m16_copy/ADBExplorer.xcodeproj" -scheme ADBExplorer -configuration Debug -destination 'platform=macOS' -derivedDataPath "$m16_root/DerivedData/M16-probe-build" DEVELOPMENT_TEAM="$m16_team" CODE_SIGN_IDENTITY='Apple Development' PRODUCT_BUNDLE_IDENTIFIER_BASE='org.adbexplorer.M16Probe' build
