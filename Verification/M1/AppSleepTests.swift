import Foundation
import ServiceManagement
import XCTest
@testable import ADBKit

@MainActor
final class AppSleepTests: XCTestCase {
    func testCancellingMidInventoryStopsProcessAndSocketInspectionBeforeAnyADBProbe() async throws {
        let peer = try ScriptedADBPeer([])
        try await peer.start()
        let discovery = ADBLocalServerDiscovery(allowedPorts: [peer.port])
        for boundary: DiscoveryInspectionProbe.Boundary in [.process, .descriptor] {
            let entered = expectation(description: "Discovery entered the first \(boundary) inspection")
            let gate = InventoryGate(boundary, entered: entered)
            DiscoveryInspectionProbe.shared.setObserver { gate.inspect($0) }
            let scan = Task { await discovery.servers(knownPorts: [peer.port]) }
            await fulfillment(of: [entered], timeout: 3)
            scan.cancel()
            gate.release.signal()
            let result = await scan.value
            DiscoveryInspectionProbe.shared.setObserver(nil)
            XCTAssertTrue(result.isEmpty)
            XCTAssertEqual(gate.inspectionsAfterHold, 0, "Discovery continued after cancelling the \(boundary) inspection")
        }
        await peer.close()
    }

    func testEligibleOrdinaryAndLoginLaunchesEachAdmitOnce() throws {
        for launch: AppActivity.Launch in [.ordinary, .login] {
            var activity = AppActivity()
            let request = try XCTUnwrap(activity.finishLaunch(launch))
            XCTAssertNil(activity.sessionID)
            XCTAssertNil(activity.finishLaunch(launch))
            let evidence = AppActivity.AutomaticEvidence(isDisplayAwake: true, isLocalSessionActive: true,
                                                          lid: launch == .ordinary ? .absent : .open)
            XCTAssertEqual(activity.resumeAutomatically(request, evidence: evidence), launch == .login ? .login : .regular)
            XCTAssertNotNil(activity.sessionID)
            XCTAssertNil(activity.resumeAutomatically(request, evidence: evidence))
        }
        var unattended = AppActivity()
        XCTAssertNil(unattended.finishLaunch(.unattended))
        XCTAssertNil(unattended.sessionID)
        XCTAssertEqual(unattended.resumeForRefresh(), .regular)
    }

    func testAutomaticLaunchAndWakeBothRequireCurrentEvidence() throws {
        let ineligible: [AppActivity.AutomaticEvidence] = [
            .init(isDisplayAwake: false, isLocalSessionActive: true, lid: .open),
            .init(isDisplayAwake: true, isLocalSessionActive: false, lid: .open),
            .init(isDisplayAwake: true, isLocalSessionActive: true, lid: .closed),
            .init(isDisplayAwake: true, isLocalSessionActive: true, lid: .unreadable),
        ]
        for evidence in ineligible {
            for launch: AppActivity.Launch in [.ordinary, .login] {
                var activity = AppActivity()
                let request = try XCTUnwrap(activity.finishLaunch(launch))
                XCTAssertNil(activity.resumeAutomatically(request, evidence: evidence))
                XCTAssertNil(activity.sessionID)
                XCTAssertNil(activity.resumeAutomatically(request, evidence: awake))
                XCTAssertEqual(activity.resumeForRefresh(), launch == .login ? .login : .regular)
            }
            var activity = AppActivity()
            let launch = try XCTUnwrap(activity.finishLaunch(.ordinary))
            XCTAssertEqual(activity.resumeAutomatically(launch, evidence: awake), .regular)
            XCTAssertTrue(activity.suspend(for: .displaySleep))
            let wake = try XCTUnwrap(activity.clear(.displaySleep))
            XCTAssertNil(activity.resumeAutomatically(wake, evidence: evidence))
            XCTAssertNil(activity.sessionID)
            XCTAssertEqual(activity.resumeForRefresh(), .regular)
        }
    }

    func testSystemAndDisplayWakeOrdersEstablishOneFreshSessionPerCycle() throws {
        var activity = AppActivity()
        let launch = try XCTUnwrap(activity.finishLaunch(.login))
        XCTAssertEqual(activity.resumeAutomatically(launch, evidence: awake), .login)
        var sessions = Set([try XCTUnwrap(activity.sessionID)])
        for firstWake: AppActivity.Blocker in [.systemSleep, .displaySleep] {
            XCTAssertTrue(activity.suspend(for: .systemSleep))
            XCTAssertNil(activity.sessionID, "System Sleep must revoke even with the lid open")
            XCTAssertFalse(activity.suspend(for: .displaySleep))
            XCTAssertNil(activity.resumeForRefresh())
            XCTAssertNil(activity.clear(firstWake))
            XCTAssertNil(activity.clear(firstWake))
            XCTAssertNil(activity.sessionID)
            let other: AppActivity.Blocker = firstWake == .systemSleep ? .displaySleep : .systemSleep
            let wake = try XCTUnwrap(activity.clear(other))
            XCTAssertNil(activity.clear(.displaySleep))
            XCTAssertEqual(activity.resumeAutomatically(wake, evidence: awake), .regular)
            XCTAssertTrue(sessions.insert(try XCTUnwrap(activity.sessionID)).inserted)
            XCTAssertNil(activity.clear(.displaySleep))
            XCTAssertNil(activity.resumeAutomatically(wake, evidence: awake))
        }
    }

    func testFirstScreenWakeAfterDeniedLaunchSupersedesPendingLoginStart() throws {
        var activity = AppActivity()
        let launch = try XCTUnwrap(activity.finishLaunch(.login))
        let sleeping = AppActivity.AutomaticEvidence(isDisplayAwake: false, isLocalSessionActive: true, lid: .open)
        XCTAssertNil(activity.resumeAutomatically(launch, evidence: sleeping))
        XCTAssertNil(activity.clear(.systemSleep))
        let wake = try XCTUnwrap(activity.clear(.displaySleep))
        XCTAssertNil(activity.clear(.displaySleep))
        XCTAssertNil(activity.resumeAutomatically(launch, evidence: awake))
        XCTAssertEqual(activity.resumeAutomatically(wake, evidence: awake), .regular)
        XCTAssertNil(activity.clear(.displaySleep))
    }

    func testSuspensionInvalidatesOverlappingScreenWakeAndLogin() throws {
        for blocker: AppActivity.Blocker in [.displaySleep, .systemSleep, .inactiveSession] {
            var activity = AppActivity()
            let launch = try XCTUnwrap(activity.finishLaunch(.login))
            XCTAssertNil(activity.clear(.displaySleep))
            XCTAssertFalse(activity.suspend(for: blocker))
            XCTAssertNil(activity.resumeAutomatically(launch, evidence: awake))
            XCTAssertNil(activity.sessionID)
            let cleared = activity.clear(blocker)
            let fresh = try XCTUnwrap(cleared ?? activity.clear(.displaySleep))
            XCTAssertNil(activity.resumeAutomatically(launch, evidence: awake))
            XCTAssertEqual(activity.resumeAutomatically(fresh, evidence: awake), .regular)
        }
    }

    func testScreenWakeReceivedBeforeLaunchCompletionWaitsForAllBlockers() throws {
        var activity = AppActivity()
        XCTAssertFalse(activity.suspend(for: .displaySleep))
        XCTAssertFalse(activity.suspend(for: .systemSleep))
        XCTAssertNil(activity.clear(.displaySleep))
        XCTAssertNil(activity.clear(.displaySleep))
        XCTAssertNil(activity.sessionID)
        XCTAssertNil(activity.finishLaunch(.login))
        let wake = try XCTUnwrap(activity.clear(.systemSleep))
        XCTAssertEqual(activity.resumeAutomatically(wake, evidence: awake), .regular)
        XCTAssertNil(activity.clear(.displaySleep))
    }

    func testLaterSleepInvalidatesQueuedLaunchAndScreenWake() throws {
        var activity = AppActivity()
        let launch = try XCTUnwrap(activity.finishLaunch(.login))
        XCTAssertFalse(activity.suspend(for: .systemSleep))
        XCTAssertNil(activity.clear(.systemSleep))
        XCTAssertNil(activity.resumeAutomatically(launch, evidence: awake))
        let first = try XCTUnwrap(activity.clear(.displaySleep))
        XCTAssertFalse(activity.suspend(for: .displaySleep))
        XCTAssertNil(activity.resumeAutomatically(first, evidence: awake))
        let second = try XCTUnwrap(activity.clear(.displaySleep))
        XCTAssertNil(activity.resumeAutomatically(first, evidence: awake))
        XCTAssertEqual(activity.resumeAutomatically(second, evidence: awake), .regular)

        XCTAssertTrue(activity.suspend(for: .systemSleep))
        XCTAssertNil(activity.clear(.displaySleep))
        XCTAssertFalse(activity.suspend(for: .systemSleep))
        XCTAssertNil(activity.clear(.systemSleep), "A new sleep invalidated the screen wake awaiting the system wake")
        XCTAssertNil(activity.sessionID)
        XCTAssertEqual(activity.resumeForRefresh(), .regular)
    }

    func testSessionBlockerAndPrelaunchSleepTakePrecedence() throws {
        var activity = AppActivity()
        XCTAssertFalse(activity.suspend(for: .inactiveSession))
        XCTAssertNil(activity.finishLaunch(.login))
        XCTAssertFalse(activity.suspend(for: .displaySleep))
        XCTAssertNil(activity.clear(.displaySleep))
        XCTAssertNil(activity.resumeForRefresh())
        XCTAssertNil(activity.clear(.inactiveSession))
        XCTAssertNil(activity.clear(.systemSleep))
        XCTAssertNil(activity.sessionID)
        let request = try XCTUnwrap(activity.clear(.displaySleep))
        XCTAssertEqual(activity.resumeAutomatically(request, evidence: awake), .regular)

        XCTAssertTrue(activity.suspend(for: .displaySleep))
        let wake = try XCTUnwrap(activity.clear(.displaySleep))
        activity.terminate()
        XCTAssertNil(activity.resumeAutomatically(wake, evidence: awake))
        XCTAssertFalse(activity.canRefresh)
        XCTAssertNil(activity.resumeForRefresh())
    }

    private var awake: AppActivity.AutomaticEvidence {
        .init(isDisplayAwake: true, isLocalSessionActive: true, lid: .open)
    }

    func testPauseClosesTrackerAndRefreshRestartsTheSelectedPortTwice() async throws {
        let closed = (0..<3).map { expectation(description: "Closed tracker \($0)") }
        let connected = (0..<3).map { expectation(description: "Connected tracker \($0)") }
        let frame = ScriptedADBPeer.Exchange.Step(request: Data("0014host:track-devices-l".utf8),
                                                   fragments: [Data("OKAY0000".utf8)])
        let peer = try ScriptedADBPeer(closed.map { .init(steps: [frame], expectClientClose: $0) })
        try await peer.start()
        let server = try XCTUnwrap(peer.server)
        let session = ADBServerSession(verifyServer: { _ in server }) { _ in
            XCTFail("The selected server is already running")
        }
        var opened = 0
        session.onStateChange = { state in
            if state == .devices([]) {
                guard opened < connected.count else { return XCTFail("Unexpected tracking session") }
                connected[opened].fulfill()
                opened += 1
            }
        }
        session.select(peer.port)
        session.setAutomaticRestart(true, for: peer.port)
        for index in connected.indices {
            await fulfillment(of: [connected[index]], timeout: 2)
            XCTAssertEqual(session.currentServer(on: peer.port), server)
            session.pause()
            XCTAssertNil(session.currentServer(on: peer.port))
            XCTAssertNil(session.start(peer.port))
            XCTAssertEqual(session.port, peer.port)
            XCTAssertEqual(session.restartPorts, [peer.port])
            await fulfillment(of: [closed[index]], timeout: 2)
            if index < connected.count - 1 { session.resume() }
        }
        await session.beginShutdown().value
        session.resume()
        XCTAssertNil(session.start(peer.port))
        XCTAssertTrue(session.restartPorts.isEmpty)
        XCTAssertEqual(opened, 3)
        await peer.close()
    }

    func testPausedControllerDoesNotProbeOrStartAndQuitCanClearLogin() async throws {
        let (port, defaults) = try fixturePreferences()
        defer { clearPreferences(defaults) }
        defaults.set(Int(port), forKey: "ADBLoginStartupPort")
        var status = SMAppService.Status.enabled
        var unregisters = 0
        let controller = ADBConnectionController(loginStatus: { status }, unregisterLoginItem: {
            unregisters += 1
            status = .notRegistered
        }, startADB: { _, _ in
            XCTFail("An unauthorized action started a server")
            return false
        })
        let peer = try ScriptedADBPeer([], port: port)
        try await peer.start()

        controller.refreshServers()
        controller.beginMenuDiscovery()
        controller.enableRestartWithoutSelection()
        controller.setAutomaticRestart(true, for: port)
        controller.select(port)
        controller.disableLoginStartup()
        XCTAssertNil(controller.startFromMenu(on: port))
        XCTAssertNil(controller.executablePickerAction())
        XCTAssertNil(controller.currentServer(on: port))
        do {
            _ = try await controller.verifiedServer(on: port)
            XCTFail("A paused verifier attempted to discover a server")
        } catch is CancellationError {}

        XCTAssertNil(controller.selectedPort)
        XCTAssertTrue(controller.servers.isEmpty)
        XCTAssertTrue(controller.restartPorts.isEmpty)
        XCTAssertEqual(defaults.integer(forKey: "ADBLoginStartupPort"), Int(port))
        XCTAssertEqual(unregisters, 0)

        await controller.beginShutdown().value
        try controller.unregisterLoginStartup()
        XCTAssertEqual(unregisters, 1)
        XCTAssertNil(defaults.object(forKey: "ADBLoginStartupPort"))
        XCTAssertNil(controller.startFromMenu(on: port))
        await peer.close()
    }

    func testDeferredLoginStartIsNotReplayed() async throws {
        let (port, defaults) = try fixturePreferences()
        defer { clearPreferences(defaults) }
        defaults.set(Int(port), forKey: "ADBLoginStartupPort")
        let login = expectation(description: "Login start on first authorized session")
        var starts: [UInt16] = []
        let controller = ADBConnectionController(loginStatus: { .enabled }, startADB: { _, port in
            starts.append(port)
            login.fulfill()
            return false
        })
        XCTAssertTrue(starts.isEmpty)
        controller.start(atLogin: true)
        await fulfillment(of: [login], timeout: 2)
        for _ in 0..<2 {
            controller.pause()
            XCTAssertEqual(controller.loginPort, port)
            XCTAssertNil(controller.startFromMenu(on: port))
            controller.resume()
        }
        await controller.beginShutdown().value
        XCTAssertEqual(starts, [port])
    }

    func testLateMenuStartSuccessCannotSelectOrReplaceTheNewTask() async throws {
        let (port, defaults) = try fixturePreferences()
        defer { clearPreferences(defaults) }
        let initial = expectation(description: "Explicit start in the first session")
        let explicit = expectation(description: "Explicit start after resume")
        var starts: [UInt16] = []
        var held: CheckedContinuation<Bool, Never>?
        let controller = ADBConnectionController(loginStatus: { .enabled }, startADB: { _, port in
            starts.append(port)
            if starts.count == 1 {
                return await withCheckedContinuation { held = $0; initial.fulfill() }
            }
            explicit.fulfill()
            return false
        })
        var selections: [UInt16?] = []
        controller.onSelection = { selections.append($0) }
        controller.start(atLogin: false)
        let staleStart = try XCTUnwrap(controller.startFromMenu(on: port))
        await fulfillment(of: [initial], timeout: 2)
        controller.pause()
        XCTAssertEqual(starts, [port])
        XCTAssertTrue(staleStart.isCancelled)
        XCTAssertNil(controller.startFromMenu(on: port))
        controller.resume()
        let restart = try XCTUnwrap(controller.startFromMenu(on: port))
        held?.resume(returning: true)
        await fulfillment(of: [explicit], timeout: 2)
        do {
            try await staleStart.value
            XCTFail("The interrupted start reported success")
        } catch is CancellationError {}
        try await restart.value
        XCTAssertEqual(starts, [port, port])
        XCTAssertEqual(selections, [nil, nil])
        XCTAssertNil(defaults.object(forKey: "SelectedADBPort"))
        await controller.beginShutdown().value
    }

    private func fixturePreferences() throws -> (UInt16, UserDefaults) {
        let environment = ProcessInfo.processInfo.environment
        let port = try XCTUnwrap(environment["ADB_EXPLORER_TEST_PORTS"].flatMap(UInt16.init))
        let suite = try XCTUnwrap(environment["ADB_EXPLORER_TEST_PREFERENCES"])
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        clearPreferences(defaults)
        return (port, defaults)
    }

    private func clearPreferences(_ defaults: UserDefaults) {
        if let suite = ProcessInfo.processInfo.environment["ADB_EXPLORER_TEST_PREFERENCES"] {
            defaults.removePersistentDomain(forName: suite)
        }
    }
}

private final class InventoryGate: @unchecked Sendable {
    let release = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private let boundary: DiscoveryInspectionProbe.Boundary
    private let entered: XCTestExpectation
    private var isHolding = false
    private var subsequentInspections = 0

    var inspectionsAfterHold: Int { lock.withLock { subsequentInspections } }

    init(_ boundary: DiscoveryInspectionProbe.Boundary, entered: XCTestExpectation) {
        self.boundary = boundary
        self.entered = entered
    }

    func inspect(_ next: DiscoveryInspectionProbe.Boundary) {
        let shouldHold = lock.withLock {
            if isHolding {
                subsequentInspections += 1
                return false
            }
            guard next == boundary else { return false }
            isHolding = true
            return true
        }
        if shouldHold {
            entered.fulfill()
            XCTAssertEqual(release.wait(timeout: .now() + 5), .success)
        }
    }
}
