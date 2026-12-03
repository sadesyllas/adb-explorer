"""Build and run the signed menu against two disposable Platform Tools daemons."""

import argparse
import os
from pathlib import Path
import runpy
import subprocess
import tempfile


ROOT = Path(__file__).resolve().parents[2]
M16 = ROOT / "Verification/M16"
M16_FIXTURE = runpy.run_path(str(M16 / "run-popover-fixture.py"))


def insert_probe(source):
    domain = source / "App/DomainController.swift"
    original = domain.read_text()
    launch = "        connection.onSelection = { [weak self] port in try self?.selectServer(port) }"
    assert original.count(launch) == 1
    domain.write_text(original.replace(launch, """        if let directory = ProcessInfo.processInfo.environment["ADB_M18_CAPTURE_DIRECTORY"] {
            // Enable the Finder reference controls without registering a domain
            // or publishing to the regular File Provider store.
            domain = NSFileProviderDomain(identifier: .init("adb-explorer-m18-probe"), displayName: "M18 Probe")
            status = nil
            connection.start(atLogin: false)
            Task {
                do {
                    try await menu.runM18Probe(directory: URL(fileURLWithPath: directory))
                } catch {
                    print("M18 signed probe failed: \\(error)")
                }
                quit()
            }
            return
        }
""" + launch))

    menu = source / "App/ADBExplorerApp.swift"
    baseline_probe = source / "Verification/M16/SignedMenuProbe.swift"
    probes = (baseline_probe if baseline_probe.exists() else M16 / "SignedMenuProbe.swift",
              Path(__file__).with_name("SignedGlyphProbe.swift"))
    menu.write_text("\n".join([menu.read_text(), *(probe.read_text() for probe in probes)]))


def unpack_sources(source, revision):
    baselines = Path(__file__).with_name("Baselines")
    before = ("before", "405da5d", "405da5d0e3afab5d5f77a47a38f66bf5e766797b")
    after = ("after", "c70d8c9", "c70d8c977e3fda4d0b2bb2a56e86d3104ef2275e")
    if revision in before or revision in after:
        subprocess.run(["tar", "-xzf", baselines / "menu-before.tar.gz", "-C", source], check=True)
        if revision in after:
            subprocess.run(["patch", "-p1", "-i", baselines / "row-glyphs.patch"], cwd=source, check=True)
        return

    paths = ["ADBExplorer.xcodeproj", "App", "FileProviderExtension", "Sources",
             "Package.swift", "Verification/M16/SignedMenuProbe.swift"]
    archive = subprocess.check_output(["git", "archive", revision, *paths], cwd=ROOT)
    subprocess.run(["tar", "-xf", "-", "-C", source], input=archive, check=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.add_argument("--team", required=True, help="existing Apple Development team ID")
    parser.add_argument("--adb", default=Path.home() / "Library/Android/sdk/platform-tools/adb", type=Path)
    parser.add_argument("--baseline", default="after", help="recorded before/after build or a local Git revision")
    args = parser.parse_args()
    output = args.output.resolve()
    output.mkdir()

    build_parent = ROOT / "DerivedData"
    build_parent.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="adb-m18-", dir=build_parent) as work:
        scratch = Path(work)
        source = scratch / "source"
        source.mkdir()
        unpack_sources(source, args.baseline)
        insert_probe(source)
        build = scratch / "build"
        with (output / "build.log").open("w") as log:
            subprocess.run(
                ["xcodebuild", "-project", source / "ADBExplorer.xcodeproj", "-scheme", "ADBExplorer",
                 "-configuration", "Debug", "-destination", "platform=macOS", "-derivedDataPath", build,
                 f"DEVELOPMENT_TEAM={args.team}", "CODE_SIGN_IDENTITY=Apple Development",
                 "PRODUCT_BUNDLE_IDENTIFIER_BASE=org.adbexplorer.M18Probe", "build"],
                stdout=log, stderr=subprocess.STDOUT, check=True,
            )
        app, = (build / "Build/Products/Debug").glob("*.app")
        subprocess.run(["codesign", "--verify", "--deep", "--strict", app], check=True)
        run_menu(app, args.adb, scratch, output)


def run_menu(app, adb, scratch, output):
    wait = M16_FIXTURE["wait"]
    listening = M16_FIXTURE["listening"]
    first, second = M16_FIXTURE["unused_ports"](2)
    env = dict(os.environ, PATH="/usr/bin:/bin", ADB_USB="0", ADB_MDNS="0", ADB_LOCAL_TRANSPORT_MAX_PORT="5554",
               ANDROID_USER_HOME=str(scratch), ANDROID_SDK_HOME=str(scratch), ADB_VENDOR_KEYS=str(scratch),
               ADB_EXPLORER_TEST_PORTS=f"{first},{second}", ADB_EXPLORER_TEST_PORT=str(first),
               ADB_EXPLORER_TEST_PREFERENCES=f"org.adbexplorer.M18Probe.{scratch.name}",
               ADB_M18_CAPTURE_DIRECTORY=str(output))
    daemons = []
    try:
        for port in (first, second):
            daemon = subprocess.Popen([adb, "-L", f"tcp:localhost:{port}", "nodaemon", "server"],
                                      env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            daemons.append(daemon)
            wait(f"owned daemon {port}", lambda: listening(port))
            if daemon.poll() is not None:
                raise RuntimeError(f"Owned process exited after binding port {port}")
        with (output / "probe.log").open("w") as log:
            command = ["/usr/bin/open", "-n", "-W", "-a", app,
                       "--stdout", log.name, "--stderr", log.name]
            for key, value in env.items():
                if key.startswith("ADB_EXPLORER_TEST_") or key == "ADB_M18_CAPTURE_DIRECTORY":
                    command.extend(["--env", f"{key}={value}"])
            subprocess.run(command, check=True, timeout=40)
        assert (output / "passed").exists(), (output / "probe.log").read_text()
        assert not listening(first), "Stop did not retire the first fixture daemon"
        assert listening(second), "Stop affected the second fixture daemon"
    finally:
        for daemon in daemons:
            if daemon.poll() is None:
                daemon.terminate()
            daemon.wait(timeout=10)


if __name__ == "__main__":
    main()
