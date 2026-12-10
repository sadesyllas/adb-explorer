"""Build and exercise an isolated signed menu, provider, and scripted phone."""
import argparse
import os
from pathlib import Path
import re
import runpy
import shlex
import shutil
import signal
import socket
import subprocess
import sys
import time
import uuid


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
unused_ports = runpy.run_path(str(HERE / "check-controller.py"))["unused_ports"]
LSREGISTER = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"


def modify(path, original, replacement):
    source = path.read_text()
    assert source.count(original) == 1, (path, original)
    path.write_text(source.replace(original, replacement))


def build(work, team, tag, app):
    source = work / "source"
    source.mkdir()
    for item in ("ADBExplorer.xcodeproj", "App", "FileProviderExtension", "Sources"):
        shutil.copytree(ROOT / item, source / item, ignore=shutil.ignore_patterns("xcuserdata", ".DS_Store"))
    shutil.copy2(ROOT / "Package.swift", source)
    location = source / "Sources/ADBKit/AndroidDevicesLocation.swift"
    modify(location, '"android-devices"', f'"adb-explorer-m19-{tag}"')
    modify(location, '"ADB Explorer"', f'"ADB Explorer M19 {tag}"')
    modify(source / "App/Info.plist", "<string>$(PRODUCT_NAME)</string>", f"<string>ADB Explorer M19 {tag}</string>")
    modify(source / "FileProviderExtension/Info.plist", "    <key>CFBundleIcons</key>",
           f"    <key>CFBundleDisplayName</key>\n    <string>ADB Explorer M19 {tag}</string>\n    <key>CFBundleIcons</key>")
    menu = source / "App/ADBExplorerApp.swift"
    with menu.open("a") as stream:
        for probe in (ROOT / "Verification/M1/MenuFixture.swift", HERE / "SignedStartProbe.swift"):
            stream.write("\n" + probe.read_text())
    domain = source / "App/DomainController.swift"
    modify(domain, "        menu.install()", """        setbuf(stdout, nil)
        if ProcessInfo.processInfo.environment["ADB_M19_MODE"] == "cleanup" {
            Task {
                do {
                    if let target = try await NSFileProviderManager.domains().first(where: {
                        $0.identifier.rawValue == AndroidDevicesLocation.identifier
                    }) {
                        let preserved = try await NSFileProviderManager.remove(target, mode: .preserveDirtyUserData)
                        print("Removed only \\(target.identifier.rawValue). Preservation URL: \\(String(describing: preserved))")
                    }
                    print("M19 CLEANUP PASSED")
                } catch {
                    print("M19 cleanup failed: \\(error)")
                }
                quit()
            }
            return
        }
        menu.install()
        if let mode = ProcessInfo.processInfo.environment["ADB_M19_MODE"],
           ["start", "relaunch"].contains(mode),
           let port = ProcessInfo.processInfo.environment["ADB_M19_PORT"].flatMap(UInt16.init) {
            // Run after the launch decision, including when it leaves the app paused.
            Task {
                do {
                    let enableTimeout = ProcessInfo.processInfo.environment["ADB_M19_ENABLE_TIMEOUT"].flatMap(Int.init)
                    try await menu.runM19Probe(port: port, mode: mode, enableTimeout: enableTimeout)
                    print("M19 \\(mode) PASSED")
                } catch {
                    print("M19 \\(mode) failed: \\(error)")
                }
                quit()
            }
        }""")
    modify(domain, "                if NSWorkspace.shared.open(url) {", """                if NSWorkspace.shared.open(url) {
                    print("M19 Open in Finder accepted the trial domain URL")""")
    derived = work / "build"
    identifier = f"org.adbexplorer.M19Probe.{tag}"
    with (work / "build.log").open("w") as log:
        subprocess.run(["xcodebuild", "-project", source / "ADBExplorer.xcodeproj", "-scheme", "ADBExplorer",
                        "-configuration", "Debug", "-destination", "platform=macOS", "-derivedDataPath", derived,
                        f"DEVELOPMENT_TEAM={team}", "CODE_SIGN_IDENTITY=Apple Development",
                        f"PRODUCT_BUNDLE_IDENTIFIER_BASE={identifier}", "build"],
                       stdout=log, stderr=subprocess.STDOUT, check=True, timeout=100)
    built = derived / "Build/Products/Debug/ADB Explorer.app"
    subprocess.run(["ditto", built, app], check=True, timeout=10)
    return built


def wait_for(predicate, label, timeout=10):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if predicate():
            return
        time.sleep(0.04)
    raise RuntimeError(label)


def archive_previous_logs(work):
    logs = [work / f"{name}.log" for name in ("start", "peer", "relaunch", "cleanup")]
    if any(log.exists() for log in logs):
        previous = work / f"previous-run-{uuid.uuid4().hex[:8]}"
        previous.mkdir()
        for log in logs:
            if log.exists():
                log.rename(previous / log.name)


def run(work, app, provider, tag, port, enable_timeout, menu_only):
    sdk = work / "sdk"
    tools = sdk / "platform-tools"
    tools.mkdir(parents=True, exist_ok=True)
    request, ready = work / "start-requested", work / "peer-ready"
    request.unlink(missing_ok=True)
    ready.unlink(missing_ok=True)
    executable = tools / "adb"
    executable.write_text(
        f'#!/bin/sh\nset -eu\n'
        f'test "$#" -eq 3 && test "$1" = -L && test "$2" = tcp:localhost:{port} && test "$3" = start-server\n'
        f': > {shlex.quote(str(request))}\n'
        f'for attempt in $(jot 100); do\n'
        f'    test ! -f {shlex.quote(str(ready))} || exit 0\n'
        f'    sleep 0.05\n'
        f'done\nexit 1\n'
    )
    executable.chmod(0o700)
    env = dict(os.environ, ANDROID_HOME=str(sdk), ADB_M19_PORT=str(port),
               ADB_EXPLORER_TEST_PORTS=str(port), ADB_EXPLORER_TEST_PRESERVE_FORWARDS="1",
               ADB_EXPLORER_TEST_PREFERENCES=f"org.adbexplorer.M19Probe.{tag}.Preferences")
    env.pop("ADB_EXPLORER_TEST_PORT", None)
    env.pop("ADB_M19_ENABLE_TIMEOUT", None)
    env["ADB_M19_MENU_ONLY"] = "1" if menu_only else "0"
    if enable_timeout is not None:
        env["ADB_M19_ENABLE_TIMEOUT"] = str(enable_timeout)
    binary = app / "Contents/MacOS/ADB Explorer"

    def launch(mode, log):
        launch_env = dict(env, ADB_M19_MODE=mode)
        if mode != "start":
            launch_env["ADB_M19_ENABLE_TIMEOUT"] = "0"
        return subprocess.Popen([binary], env=launch_env, stdout=log, stderr=subprocess.STDOUT)

    def verify(app_process, mode, timeout=70):
        app_process.wait(timeout=timeout)
        log = (work / f"{mode}.log").read_text()
        print(log, end="", flush=True)
        return f"M19 {mode} PASSED" in log and (menu_only or "M19 Open in Finder accepted the trial domain URL" in log)

    def stop(process):
        if process is not None and process.poll() is None:
            process.terminate()
            try:
                process.wait(timeout=6)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait(timeout=4)

    plugin = subprocess.check_output(
        ["plutil", "-extract", "CFBundleIdentifier", "raw", provider / "Contents/Info.plist"], text=True
    ).strip()
    assert plugin.startswith(f"org.adbexplorer.M19Probe.{tag}.")
    application = peer = None
    try:
        subprocess.run([LSREGISTER, "-f", app], check=True, timeout=10)
        subprocess.run(["pluginkit", "-a", provider], check=True, timeout=10)
        with (work / "start.log").open("w") as log:
            application = launch("start", log)
            wait_for(lambda: request.exists() or application.poll() is not None, "Start ADB never called the private tool")
            if not request.exists():
                raise RuntimeError((work / "start.log").read_text())
            with (work / "peer.log").open("w") as peer_log:
                peer = subprocess.Popen([sys.executable, HERE / "peer.py", str(port)], stdout=peer_log,
                                        stderr=subprocess.STDOUT)
                wait_for(lambda: (work / "peer.log").read_text().startswith(f"{port} ready"),
                         "the private fixture listener did not bind")
                ready.touch()
                print(f"Live trial {app.stem}. See {work / 'start.log'} for its File Provider status.", flush=True)
                started = verify(application, "start", timeout=None if enable_timeout is None else enable_timeout + 72)
                with (work / "relaunch.log").open("w") as relaunch:
                    application = launch("relaunch", relaunch)
                    reopened = verify(application, "relaunch")
                assert started and reopened, "the signed trial did not complete"
    finally:
        stop(application)
        try:
            with (work / "cleanup.log").open("w") as cleanup:
                application = launch("cleanup", cleanup)
                application.wait(timeout=12)
            cleanup_log = (work / "cleanup.log").read_text()
            print(cleanup_log, end="", flush=True)
            assert "M19 CLEANUP PASSED" in cleanup_log
        finally:
            stop(application)
            stop(peer)
            subprocess.run(["pluginkit", "-r", provider], check=True, timeout=10)
            subprocess.run([LSREGISTER, "-u", app], check=True, timeout=10)
            subprocess.run(["defaults", "delete", env["ADB_EXPLORER_TEST_PREFERENCES"]],
                           capture_output=True, timeout=10, check=False)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("work", type=Path, help="directory holding the signed copy and evidence")
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("--team", help="team for the existing Apple Development identity")
    source.add_argument("--reuse", action="store_true", help="reuse the signed fixture identity in this directory")
    wait = parser.add_mutually_exclusive_group()
    wait.add_argument("--enable-timeout", type=int, default=120, help="seconds to wait for first-time File Provider enablement")
    wait.add_argument("--wait-for-enable", action="store_true", help="wait for enablement or operator cancellation")
    wait.add_argument("--menu-only", action="store_true", help="verify the signed menu, publication, relaunch and cleanup without opening Finder")
    parser.add_argument("--tag", help="reuse the given eight-character M19 identity in a fresh build")
    parser.add_argument("--port", type=int, help="reuse a previous disposable listener port in a fresh build")
    parser.add_argument("--install-for-user", action="store_true", help="install the temporary app in ~/Applications until cleanup")
    args = parser.parse_args()
    if not 0 <= args.enable_timeout <= 900:
        parser.error("--enable-timeout must be between 0 and 900 seconds")
    signal.signal(signal.SIGTERM, lambda *_: signal.default_int_handler(signal.SIGINT, None))
    work = args.work.resolve()
    port_file = work / "fixture-port"
    if args.reuse:
        if args.tag or args.port is not None or args.install_for_user:
            parser.error("--reuse reads the identity and bundle from the evidence directory")
        apps = list(work.glob("ADB Explorer M19 *.app"))
        if len(apps) != 1 or not (match := re.fullmatch(r"ADB Explorer M19 ([0-9a-f]{8})\.app", apps[0].name)):
            parser.error("the evidence directory must contain exactly one signed M19 trial app")
        app, tag = apps[0], match[1]
        port = int(port_file.read_text())
    else:
        if args.tag and not re.fullmatch(r"[0-9a-f]{8}", args.tag):
            parser.error("--tag must contain eight lowercase hexadecimal characters")
        work.mkdir()
        tag = args.tag or uuid.uuid4().hex[:8]
        app = (Path.home() / "Applications" if args.install_for_user else work) / f"ADB Explorer M19 {tag}.app"
        if app.exists() or app.is_symlink():
            parser.error(f"the trial bundle already exists at {app}")
        app.parent.mkdir(parents=True, exist_ok=True)
        port = args.port if args.port is not None else unused_ports(1)[0]
        port_file.write_text(f"{port}\n")
    if not 0 < port <= 65535 or port == 5037:
        parser.error("the fixture port must be a nondefault TCP port")
    with socket.socket() as trial:
        trial.bind(("127.0.0.1", port))
    if not args.reuse:
        built = build(work, args.team, tag, app)
        if args.install_for_user:
            subprocess.run(["pluginkit", "-r", built / "Contents/PlugIns/ADBExplorerFileProvider.appex"], check=True, timeout=10)
            subprocess.run([LSREGISTER, "-u", built], check=True, timeout=10)
    provider = app / "Contents/PlugIns/ADBExplorerFileProvider.appex"
    subprocess.run(["codesign", "--verify", "--strict", "--deep", app], check=True)
    subprocess.run(["codesign", "--verify", "--strict", provider], check=True)
    if args.reuse:
        archive_previous_logs(work)
    try:
        run(work, app, provider, tag, port, None if args.wait_for_enable else args.enable_timeout, args.menu_only)
    finally:
        if args.install_for_user:
            shutil.rmtree(app)


if __name__ == "__main__":
    main()
