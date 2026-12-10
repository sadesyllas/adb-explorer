"""Replay ordinary and login launches and workspace events through a disposable app."""
import os
from pathlib import Path
import runpy
import socketserver
import subprocess
import tempfile
import threading
import uuid


HERE = Path(__file__).resolve().parent
VERIFICATION = HERE.parent
HELPERS = runpy.run_path(str(VERIFICATION / "M1/check-menu.py"))
modify = HELPERS["modify"]
FixturePeer = runpy.run_path(str(VERIFICATION / "M19/peer.py"))["Peer"]


class CountingPeer(FixturePeer):
    def handle(self):
        with self.server.trace.open("ab") as trace:
            trace.write(b"accepted\n")
        super().handle()


def configure(source):
    with (source / "App/ADBExplorerApp.swift").open("a") as output:
        output.write("\n" + (HERE / "AutomaticRefreshProbe.swift").read_text())
    domain = source / "App/DomainController.swift"
    modify(domain, "    let connection = ADBConnectionController()", """    let connection = ADBConnectionController(loginStatus: {
        AutomaticRefreshProbe.scenario.hasSuffix("-disabled") ? .notRegistered : .enabled
    }, startADB: { _, port in
        AutomaticRefreshProbe.startedPorts.append(port)
        return false
    })""")
    modify(domain, "            workspaceObservers.append(observer)\n        }", """            workspaceObservers.append(observer)
        }
        if AutomaticRefreshProbe.scenario == "login-prelaunch-wake" {
            AutomaticRefreshProbe.post(NSWorkspace.screensDidSleepNotification)
            AutomaticRefreshProbe.post(NSWorkspace.screensDidWakeNotification)
            AutomaticRefreshProbe.post(NSWorkspace.screensDidWakeNotification)
        } else if AutomaticRefreshProbe.scenario.hasPrefix("login-wake-before-") {
            AutomaticRefreshProbe.post(NSWorkspace.screensDidWakeNotification)
        }""")
    modify(domain, "        menu.install()", """        setbuf(stdout, nil)
        menu.install()
        Task {
            do {
                try await menu.runAutomaticRefreshProbe()
                exit(EXIT_SUCCESS)
            } catch {
                print("M3 replay failed: \\(error.localizedDescription)")
                exit(EXIT_FAILURE)
            }
        }""")
    modify(domain, "if let request = activity.finishLaunch(Self.launchType()) { scheduleAutomaticRefresh(request) }", """let launch = Self.launchType()
            AutomaticRefreshProbe.launch = launch
            if let request = activity.finishLaunch(launch) { scheduleAutomaticRefresh(request) }
            if AutomaticRefreshProbe.scenario == "login-stale" {
                AutomaticRefreshProbe.post(NSWorkspace.willSleepNotification)
            } else if AutomaticRefreshProbe.scenario.hasPrefix("login-wake-after-") {
                AutomaticRefreshProbe.post(NSWorkspace.screensDidWakeNotification)
            }""")
    modify(domain, "private func scheduleAutomaticRefresh(_ request: AppActivity.AutomaticRefresh) {\n        Task", """private func scheduleAutomaticRefresh(_ request: AppActivity.AutomaticRefresh) {
        AutomaticRefreshProbe.automaticTask = Task""")
    modify(domain, "private func startLiveWork(_ start: AppActivity.Start) {", """private func startLiveWork(_ start: AppActivity.Start) {
        if let liveSessionID { AutomaticRefreshProbe.admittedSessions.append(liveSessionID) }""")
    modify(domain, "private static func automaticRefreshEvidence() -> AppActivity.AutomaticEvidence {", """private static func automaticRefreshEvidence() -> AppActivity.AutomaticEvidence {
        if let evidence = AutomaticRefreshProbe.simulatedEvidence { return evidence }""")
    modify(domain, "        return .init(isDisplayAwake: displayAwake, isLocalSessionActive: isSessionActive, lid: lid)", """        let source = AutomaticRefreshProbe.rawPowerProperties == nil ? "macOS" : "fixture lid"
        print("M3 \\(source) evidence displayAwake=\\(displayAwake) activeLocalSession=\\(isSessionActive) lid=\\(lid)")
        return .init(isDisplayAwake: displayAwake, isLocalSessionActive: isSessionActive, lid: lid)""")
    modify(domain, "        let snapshot = registry as NSDictionary", """        let snapshot = AutomaticRefreshProbe.rawPowerProperties ?? (registry as NSDictionary)""")
    modify(domain, "    private static var hardwareModel: String? {", """    private static var hardwareModel: String? {
        if let model = AutomaticRefreshProbe.rawHardwareModel { return model }""")


def run(app, identifier, work, peer, scenario):
    port = peer.server_address[1]
    preferences = f"{identifier}.{scenario}.Preferences"
    store = work / scenario
    store.mkdir()
    peer.trace.write_bytes(b"")
    log = store / "app.log"
    environment = {
        "ADB_EXPLORER_TEST_PORTS": str(port),
        "ADB_EXPLORER_TEST_PORT": str(port),
        "ADB_EXPLORER_TEST_PRESERVE_FORWARDS": "1",
        "ADB_EXPLORER_TEST_PREFERENCES": preferences,
        "ADB_EXPLORER_TEST_LOGIN_EVENT": "1" if scenario.startswith("login-") else "0",
        "ADB_M1_STORE": str(store),
        "ADB_M3_TRACE": str(peer.trace),
        "ADB_M3_SCENARIO": scenario,
    }
    args = ["open", "-W", "-n", "--stdout", str(log), "--stderr", str(log)]
    if scenario == "ordinary-background":
        args += ["-g", "-j"]
    for key, value in environment.items():
        args += ["--env", f"{key}={value}"]
    try:
        if scenario.startswith("login-"):
            subprocess.run(["defaults", "write", preferences, "ADBLoginStartupPort", "-int", str(port)],
                           check=True, timeout=5)
        subprocess.run(args + [str(app)], check=True, timeout=25)
        output = log.read_text()
        print(output, end="", flush=True)
        assert f"M3 {scenario} PASSED" in output, f"failed {scenario}"
    finally:
        subprocess.run(["defaults", "delete", preferences], capture_output=True, timeout=5, check=False)


def main():
    with tempfile.TemporaryDirectory(prefix="adb-m3-menu-") as temporary:
        work = Path(temporary)
        identifier = f"org.adbexplorer.M3Menu.{uuid.uuid4().hex}"
        app = HELPERS["build"](work, identifier, configure)
        with socketserver.ThreadingTCPServer(("127.0.0.1", 0), CountingPeer) as peer:
            peer.daemon_threads = True
            peer.stopping = threading.Event()
            peer.trace = work / "adb-connections.log"
            worker = threading.Thread(target=peer.serve_forever)
            worker.start()
            try:
                for scenario in ("ordinary", "ordinary-background", "ordinary-asleep", "ordinary-inactive",
                                 "ordinary-closed", "login-enabled", "login-disabled", "login-paused",
                                 "login-stale", "cycles", "ordinary-first-wake", "login-first-wake", "login-prelaunch-wake",
                                 "login-wake-before-enabled", "login-wake-before-disabled",
                                 "login-wake-after-enabled", "login-wake-after-disabled",
                                 "hardware-laptop-missing", "hardware-unknown", "hardware-desktop", "hardware-laptop-open"):
                    run(app, identifier, work, peer, scenario)
            finally:
                peer.stopping.set()
                peer.shutdown()
                worker.join()


if __name__ == "__main__":
    main()
