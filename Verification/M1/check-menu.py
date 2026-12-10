"""Exercise notification, Refresh and Quit wiring in a disposable app on an awake local Mac."""
import os
from pathlib import Path
import runpy
import shutil
import subprocess
import sys
import tempfile
import uuid


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
M19 = ROOT / "Verification/M19"
HELPERS = runpy.run_path(str(M19 / "check-signed.py"))
modify = HELPERS["modify"]
unused_ports = HELPERS["unused_ports"]
wait_for = HELPERS["wait_for"]


def build(work, identifier, configure):
    source = work / "source"
    source.mkdir()
    for name in ("App", "Sources", "FileProviderExtension", "ADBExplorer.xcodeproj"):
        shutil.copytree(ROOT / name, source / name, ignore=shutil.ignore_patterns("xcuserdata"))
    shutil.copy2(ROOT / "Package.swift", source)
    menu = source / "App/ADBExplorerApp.swift"
    with menu.open("a") as output:
        for name in ("MenuFixture.swift", "AppSleepMenuProbe.swift"):
            output.write("\n" + (HERE / name).read_text())
    domain = source / "App/DomainController.swift"
    # Keep the File Provider daemon and App Group out of the disposable trial.
    modify(domain, "let registered = try await registerDomain()", "let registered = try AppSleepMenuProbe.registerDomain()")
    modify(domain, "return try await removeDomain()", "return try AppSleepMenuProbe.removeDomain()")
    modify(domain, "        if let domain {\n            listenerVerification.start", """        if let domain {
            if domain.identifier == AppSleepMenuProbe.domain.identifier {
                refreshAndroidDevices()
                return
            }
            listenerVerification.start""")
    modify(domain, "func refreshAndroidDevices() {\n        guard isOperating else { return }", """func refreshAndroidDevices() {
        guard isOperating else { return }
        if domain?.identifier == AppSleepMenuProbe.domain.identifier {
            AppSleepMenuProbe.refreshCount += 1
            return
        }""")
    location = source / "Sources/ADBKit/AndroidDevicesLocation.swift"
    modify(location, "private static func containerURL() throws -> URL {", """private static func containerURL() throws -> URL {
        if let fixture = ProcessInfo.processInfo.environment["ADB_M1_STORE"] {
            return URL(fileURLWithPath: fixture, isDirectory: true)
        }""")
    configure(source)
    derived = work / "build"
    subprocess.run(["xcodebuild", "-quiet", "-project", source / "ADBExplorer.xcodeproj", "-scheme", "ADBExplorer",
                    "-configuration", "Debug", "-destination", "platform=macOS", "-derivedDataPath", derived,
                    "CODE_SIGNING_ALLOWED=NO", f"PRODUCT_BUNDLE_IDENTIFIER_BASE={identifier}", "build"],
                   check=True, timeout=100)
    return derived / "Build/Products/Debug/ADB Explorer.app"


def configure_manual_replay(source):
    domain = source / "App/DomainController.swift"
    modify(domain, "        menu.install()", """        menu.install()
        Task {
            do {
                try await menu.runAppSleepMenuProbe()
            } catch {
                print("M1 Menu replay failed: \\(error.localizedDescription)")
                exit(EXIT_FAILURE)
            }
        }""")
    # Simulate unavailable lid evidence for automatic triggers while preserving
    # the real display and session checks in the deliberate Refresh action.
    modify(domain, "let lid = displayAwake && isSessionActive ? lidState() : .unreadable", "let lid = AppActivity.AutomaticEvidence.Lid.unreadable")


def main():
    with tempfile.TemporaryDirectory(prefix="adb-m1-menu-") as temporary:
        work = Path(temporary)
        identifier = f"org.adbexplorer.M1Menu.{uuid.uuid4().hex}"
        preferences = f"{identifier}.Preferences"
        executable = build(work, identifier, configure_manual_replay) / "Contents/MacOS/ADB Explorer"
        port = unused_ports(1)[0]
        store = work / "store"
        store.mkdir()
        environment = dict(os.environ, ADB_EXPLORER_TEST_PORTS=str(port), ADB_EXPLORER_TEST_PORT=str(port),
                           ADB_EXPLORER_TEST_PRESERVE_FORWARDS="1", ADB_EXPLORER_TEST_PREFERENCES=preferences,
                           ADB_M1_STORE=str(store))
        with (work / "peer.log").open("w") as log:
            peer = subprocess.Popen([sys.executable, M19 / "peer.py", str(port)], stdout=log, stderr=subprocess.STDOUT)
            try:
                wait_for(lambda: (work / "peer.log").read_text().startswith(f"{port} ready"),
                         "the fixture listener did not bind")
                app = subprocess.run([executable], env=environment, timeout=35, capture_output=True, text=True)
                print(app.stdout, end="")
                print(app.stderr, end="", file=sys.stderr)
                app.check_returncode()
                assert "M1 WORKSPACE AND MENU PASSED" in app.stdout
                assert "M1 PAUSED QUIT REMOVED FIXTURE DOMAIN" in app.stdout
                assert peer.poll() is None, "Quit stopped the disposable shared server"
            finally:
                peer.terminate()
                peer.wait(timeout=5)
                subprocess.run(["defaults", "delete", preferences], capture_output=True, timeout=5, check=False)


if __name__ == "__main__":
    main()
