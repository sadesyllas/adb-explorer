import Foundation
import ServiceManagement
import XCTest
@testable import ADBKit

@MainActor
final class M19ControllerTests: XCTestCase {
    func testFreshStartsSelectSuggestedAndAlternatePortsAndRestoreSelection() async throws {
        for port in [ADBHostClient.defaultPort, try argumentPort("M19_ALTERNATE")] {
            try await withFixture { fixture in
                let controller = fixture.controller()
                controller.start(atLogin: false)
                XCTAssertNil(controller.selectedPort)
                let start = try await request(port, from: controller, in: fixture)
                try await fixture.startPeer(port)
                fixture.complete(port, with: .success(true))
                try await start.value
                try await assertSelected(port, by: controller, fixture: fixture)
                await controller.beginShutdown().value

                let reopened = fixture.controller()
                reopened.start(atLogin: false)
                try await assertSelected(port, by: reopened, fixture: fixture)
                XCTAssertEqual(fixture.calls, [port])
            }
        }
    }

    func testExplicitDefaultAndUnavailableSelectionsSurviveStartup() async throws {
        for selected in [ADBHostClient.defaultPort, try argumentPort("M19_MISSING")] {
            try await withFixture { fixture in
                let other = try argumentPort("M19_ALTERNATE")
                fixture.defaults.set(Int(selected), forKey: "SelectedADBPort")
                let controller = fixture.controller()
                controller.start(atLogin: false)
                let start = try await request(other, from: controller, in: fixture)
                try await fixture.startPeer(other)
                fixture.complete(other, with: .success(true))
                try await start.value
                XCTAssertEqual(controller.selectedPort, selected)
                XCTAssertEqual(fixture.defaults.integer(forKey: "SelectedADBPort"), Int(selected))
                XCTAssertNil(controller.currentServer(on: other))
                XCTAssertEqual(fixture.selections, [selected])
            }
        }
    }

    func testNoOpFailureUnverifiedSuccessAndCancelledStartupKeepNoSelection() async throws {
        try await withFixture { fixture in
            let ready = try argumentPort("M19_ALTERNATE")
            let missing = try argumentPort("M19_MISSING")
            let defaultPort = ADBHostClient.defaultPort
            try await fixture.startPeer(ready)
            let controller = fixture.controller()
            controller.start(atLogin: false)
            try await waitFor("passive discovery") { controller.servers.map(\.port) == [ready] }
            let noOp = try await request(ready, from: controller, in: fixture)
            let startupRan = try await ADBServerStarter.startIfMissing(executable: nil, port: ready)
            XCTAssertFalse(startupRan)
            fixture.complete(ready, with: .success(startupRan))
            try await noOp.value

            let failed = try await request(missing, from: controller, in: fixture)
            fixture.complete(missing, with: .failure(ADBHostError.invalidReply))
            guard case .failure = await failed.result else { return XCTFail("failed startup succeeded") }
            let unverified = try await request(missing, from: controller, in: fixture)
            fixture.complete(missing, with: .success(true))
            guard case .failure = await unverified.result else { return XCTFail("unverified startup succeeded") }

            let cancelled = try await request(defaultPort, from: controller, in: fixture)
            let shutdown = controller.beginShutdown()
            fixture.complete(defaultPort, with: .success(true))
            await shutdown.value
            guard case .failure = await cancelled.result else { return XCTFail("cancelled startup succeeded") }
            XCTAssertNil(controller.selectedPort)
            XCTAssertNil(try fixture.store.load().endpoint.port)
            XCTAssertEqual(fixture.selections, [nil])
            XCTAssertNil(fixture.defaults.object(forKey: "SelectedADBPort"))
        }
    }

    func testCompetingSDKStartUsesRequestedPortAndHonorsInterveningRowChoice() async throws {
        for chooseAlternate in [false, true] {
            try await withFixture { fixture in
                let requested = ADBHostClient.defaultPort
                let alternate = try argumentPort("M19_ALTERNATE")
                try await fixture.startPeer(alternate)
                let command = try HeldSDKStartup(directory: fixture.directory, port: requested)
                let controller = fixture.controller { _, port in
                    try await ADBServerStarter.startIfMissing(executable: command.executable, port: port)
                }
                controller.start(atLogin: false)
                try await waitFor("the alternate row is available") { controller.servers.map(\.port) == [alternate] }
                let start = try XCTUnwrap(controller.startFromMenu(on: requested))
                try await waitFor("the startup client ran after the refused probe") { command.isWaiting }
                XCTAssertNil(controller.selectedPort)
                XCTAssertNil(fixture.defaults.object(forKey: "SelectedADBPort"))

                try await fixture.startPeer(requested)
                let competing = try await controller.verifiedServer(on: requested)
                if chooseAlternate {
                    controller.select(try XCTUnwrap(controller.servers.first { $0.port == alternate }))
                    try await assertSelected(alternate, by: controller, fixture: fixture)
                }
                try command.release()
                try await start.value

                let selected = chooseAlternate ? alternate : requested
                try await assertSelected(selected, by: controller, fixture: fixture)
                XCTAssertEqual(fixture.selections, [nil, selected])
                XCTAssertNil(controller.currentServer(on: chooseAlternate ? requested : alternate))
                let listenerAfterStartup = try await controller.verifiedServer(on: requested)
                XCTAssertEqual(listenerAfterStartup, competing)
            }
        }
    }

    func testRowChoiceInFlightTakesPrecedenceOverManualStartup() async throws {
        try await withFixture { fixture in
            let startup = ADBHostClient.defaultPort
            let selected = try argumentPort("M19_ALTERNATE")
            try await fixture.startPeer(selected)
            let controller = fixture.controller()
            controller.start(atLogin: false)
            try await waitFor("explicit row available") { controller.servers.map(\.port) == [selected] }
            let start = try await request(startup, from: controller, in: fixture)
            try await fixture.startPeer(startup)
            let row = try XCTUnwrap(controller.servers.first { $0.port == selected })
            controller.select(row)
            fixture.complete(startup, with: .success(true))
            try await start.value
            try await assertSelected(selected, by: controller, fixture: fixture)
            XCTAssertEqual(fixture.selections, [nil, selected])
            XCTAssertNil(controller.currentServer(on: startup))
        }
    }

    func testOverlappingStartsCannotReplaceTheFirstConfirmedSelection() async throws {
        let suggested = ADBHostClient.defaultPort
        let alternate = try argumentPort("M19_ALTERNATE")
        for (winner, delayed) in [(suggested, alternate), (alternate, suggested)] {
            try await withFixture { fixture in
                let controller = fixture.controller()
                controller.start(atLogin: false)
                let delayedStart = try await request(delayed, from: controller, in: fixture)
                let winnerStart = try await request(winner, from: controller, in: fixture)
                try await fixture.startPeer(delayed)
                try await fixture.startPeer(winner)
                fixture.complete(winner, with: .success(true))
                try await winnerStart.value
                try await assertSelected(winner, by: controller, fixture: fixture)
                fixture.complete(delayed, with: .success(true))
                try await delayedStart.value
                try await assertSelected(winner, by: controller, fixture: fixture)
                XCTAssertEqual(fixture.selections, [nil, winner])
                XCTAssertNil(controller.currentServer(on: delayed))
            }
        }
    }

    func testLoginRecoveryAndPassiveDiscoveryRetainSelectionSemantics() async throws {
        try await withFixture { fixture in
            let loginPort = try argumentPort("M19_ALTERNATE")
            fixture.defaults.set(Int(loginPort), forKey: "ADBLoginStartupPort")
            let login = fixture.controller(loginStatus: .enabled)
            login.start(atLogin: true)
            try await waitFor("login attempt") { fixture.pending[loginPort] != nil }
            try await fixture.startPeer(loginPort)
            fixture.complete(loginPort, with: .success(true))
            try await waitFor("login server discovered") { login.servers.map(\.port) == [loginPort] }
            XCTAssertNil(login.selectedPort)
            XCTAssertNil(fixture.defaults.object(forKey: "SelectedADBPort"))
            XCTAssertEqual(fixture.selections, [nil])
            await login.beginShutdown().value
        }
        try await withFixture { fixture in
            let port = ADBHostClient.defaultPort
            let controller = fixture.controller()
            controller.start(atLogin: false)
            controller.enableRestartWithoutSelection()
            try await waitFor("default recovery attempt") { fixture.pending[port] != nil }
            XCTAssertEqual(controller.selectedPort, port)
            XCTAssertEqual(controller.restartPorts, [port])
            try await fixture.startPeer(port)
            fixture.complete(port, with: .success(true))
            try await assertSelected(port, by: controller, fixture: fixture)
            XCTAssertEqual(fixture.selections, [nil, port])
        }
    }

    func testExecutableRetryKeepsMenuOrLoginIntent() async throws {
        for fromMenu in [true, false] {
            try await withFixture { fixture in
                let port = try argumentPort("M19_ALTERNATE")
                fixture.defaults.set(Int(port), forKey: "ADBLoginStartupPort")
                let controller = fixture.controller(loginStatus: .enabled)
                controller.start(atLogin: !fromMenu)
                if fromMenu { controller.startFromMenu(on: port) }
                try await waitFor("original start pending") { fixture.pending[port] != nil }
                fixture.complete(port, with: .failure(ADBServerStarter.MissingExecutable()))
                try await waitFor("executable picker offered") { controller.missingExecutablePort == port }

                let accept = try XCTUnwrap(controller.executablePickerAction())
                let retry = try XCTUnwrap(accept(fixture.executable()))
                try await waitFor("retry pending") { fixture.pending[port] != nil }
                try await fixture.startPeer(port)
                fixture.complete(port, with: .success(true))
                try await retry.value
                XCTAssertEqual(fixture.calls, [port, port])
                if fromMenu {
                    try await assertSelected(port, by: controller, fixture: fixture)
                } else {
                    XCTAssertNil(controller.selectedPort)
                    XCTAssertNil(fixture.defaults.object(forKey: "SelectedADBPort"))
                }
            }
        }
    }

    func testExecutablePickerContinuesItsRequestAfterFinderSelectionChanges() async throws {
        try await withFixture { fixture in
            let port = ADBHostClient.defaultPort
            let selected = try argumentPort("M19_ALTERNATE")
            try await fixture.startPeer(selected)
            let controller = fixture.controller()
            controller.start(atLogin: false)
            try await waitFor("explicit row available") { controller.servers.map(\.port) == [selected] }
            let failed = try await request(port, from: controller, in: fixture)
            fixture.complete(port, with: .failure(ADBServerStarter.MissingExecutable()))
            _ = await failed.result
            let accept = try XCTUnwrap(controller.executablePickerAction())

            controller.select(try XCTUnwrap(controller.servers.first))
            try await assertSelected(selected, by: controller, fixture: fixture)
            XCTAssertNil(controller.missingExecutablePort)
            let retry = try XCTUnwrap(accept(fixture.executable()))
            try await waitFor("original picker request still starts") { fixture.pending[port] != nil }
            try await fixture.startPeer(port)
            fixture.complete(port, with: .success(true))
            try await retry.value
            try await assertSelected(selected, by: controller, fixture: fixture)
            XCTAssertEqual(fixture.calls, [port, port])
            XCTAssertEqual(fixture.selections, [nil, selected])
        }
    }

    private func request(_ port: UInt16, from controller: ADBConnectionController,
                         in fixture: Fixture) async throws -> Task<Void, Error> {
        let task = try XCTUnwrap(controller.startFromMenu(on: port))
        try await waitFor("menu start on \(port)") { fixture.pending[port] != nil }
        return task
    }

    private func assertSelected(_ port: UInt16, by controller: ADBConnectionController,
                                fixture: Fixture) async throws {
        try await waitFor("confirmed port \(port) and its phone published") {
            guard let listener = controller.currentServer(on: port)?.listener.identity,
                  let state = try? fixture.store.load() else { return false }
            return state.endpoint.port == port && state.endpoint.listener == listener
                && state.current.folders.map(\.filename) == ["M19 \(port) (1)"]
        }
        XCTAssertEqual(controller.selectedPort, port)
        XCTAssertEqual(fixture.defaults.integer(forKey: "SelectedADBPort"), Int(port))
    }

    private func withFixture(_ check: (Fixture) async throws -> Void) async throws {
        let fixture = try Fixture()
        do {
            try await check(fixture)
        } catch {
            await fixture.close()
            throw error
        }
        await fixture.close()
    }

    private func argumentPort(_ name: String) throws -> UInt16 {
        try XCTUnwrap(ProcessInfo.processInfo.environment[name].flatMap(UInt16.init))
    }
}

@MainActor
private func waitFor(_ condition: String, _ predicate: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(5)
    while ContinuousClock.now < deadline {
        if predicate() { return }
        try await Task.sleep(for: .milliseconds(20))
    }
    XCTFail(condition)
    throw ADBHostError.timedOut
}

private struct HeldSDKStartup {
    let executable: URL
    private let waiting: URL
    private let released: URL

    var isWaiting: Bool { FileManager.default.fileExists(atPath: waiting.path) }

    init(directory: URL, port: UInt16) throws {
        executable = directory.appendingPathComponent("adb")
        waiting = executable.appendingPathExtension("waiting")
        released = executable.appendingPathExtension("release")
        let script = """
            #!/bin/sh
            set -eu
            test "$#" -eq 3
            test "$1" = -L
            test "$2" = tcp:localhost:\(port)
            test "$3" = start-server
            : > "$0.waiting"
            for attempt in $(/usr/bin/jot 250); do
                if test -f "$0.release"; then
                    # Permit reuse of the fixture listener but prevent any daemon launch.
                    ulimit -u 0
                    exec "$M19_ADB" "$@"
                fi
                /bin/sleep 0.02
            done
            exit 1
            """
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    }

    func release() throws {
        try Data().write(to: released, options: .withoutOverwriting)
    }
}

@MainActor
private final class Fixture {
    let defaults: UserDefaults
    let store: DeviceFolderStore
    let directory: URL
    let suite: String
    var selections: [UInt16?] = []
    var calls: [UInt16] = []
    var pending: [UInt16: CheckedContinuation<Bool, Error>] = [:]
    private var controllers: [ADBConnectionController] = []
    private var publisher: DeviceFolderPublisher?
    private var peers: [Process] = []

    init() throws {
        suite = try XCTUnwrap(ProcessInfo.processInfo.environment["ADB_EXPLORER_TEST_PREFERENCES"])
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        store = DeviceFolderStore(url: directory.appendingPathComponent("devices.json"))
    }

    func controller(loginStatus: SMAppService.Status = .notRegistered,
                    startADB: (@MainActor (URL?, UInt16) async throws -> Bool)? = nil) -> ADBConnectionController {
        let start = startADB ?? { [unowned self] _, port in
            calls.append(port)
            return try await withCheckedThrowingContinuation { pending[port] = $0 }
        }
        let controller = ADBConnectionController(loginStatus: { loginStatus }, startADB: start)
        controller.onSelection = { [unowned self, weak controller] port in
            selections.append(port)
            let generation = try store.selectServer(port: port)
            publisher?.stop()
            publisher = port.map { port in
                DeviceFolderPublisher(openStore: { self.store }, port: port, selectionID: generation,
                                      verifiedServer: { controller?.currentServer(on: port) },
                                      didCommit: {}, didFail: { XCTFail(String(describing: $0)) })
            }
        }
        controller.onStateChange = { [unowned self] in publisher?.receive($0) }
        controllers.append(controller)
        return controller
    }

    func startPeer(_ port: UInt16) async throws {
        let environment = ProcessInfo.processInfo.environment
        let peer = Process()
        peer.executableURL = URL(fileURLWithPath: try XCTUnwrap(environment["M19_PYTHON"]))
        peer.arguments = [try XCTUnwrap(environment["M19_PEER"]), String(port)]
        peer.standardOutput = FileHandle.nullDevice
        try peer.run()
        peers.append(peer)
        var responding = false
        let deadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < deadline && peer.isRunning {
            if (try? await ADBHostClient(port: port).protocolVersion()) != nil {
                responding = true
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(responding)
        if !responding { throw ADBHostError.serverNotRunning }
    }

    func complete(_ port: UInt16, with result: Result<Bool, Error>) {
        guard let continuation = pending.removeValue(forKey: port) else {
            return XCTFail("no startup pending on \(port)")
        }
        continuation.resume(with: result)
    }

    func executable() throws -> URL {
        let file = directory.appendingPathComponent("adb")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: file)
        return file
    }

    func close() async {
        publisher?.stop()
        let cleanup = controllers.map { $0.beginShutdown() }
        for port in Array(pending.keys) { complete(port, with: .failure(CancellationError())) }
        for task in cleanup { await task.value }
        for peer in peers where peer.isRunning {
            peer.terminate()
            peer.waitUntilExit()
        }
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
    }
}
