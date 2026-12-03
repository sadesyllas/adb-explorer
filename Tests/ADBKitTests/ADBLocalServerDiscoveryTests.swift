import Foundation
import XCTest
@testable import ADBKit

final class ADBLocalServerDiscoveryTests: XCTestCase {
    func testInventoryExcludesFailedProbesAndForwardsEvenWhenTheForwardSpeaksADB() async throws {
        let forwarded = try ScriptedADBPeer(verification())
        let unrelated = try ScriptedADBPeer([service("host:version", "HTTP")])
        let absent = try ScriptedADBPeer([])
        try await forwarded.start()
        try await absent.start()
        let absentPort = absent.port
        await absent.close()
        let first = try ScriptedADBPeer(verification(forwards: "serial with spaces tcp:\(forwarded.port) tcp:5555\n"))
        let second = try ScriptedADBPeer(verification())
        for peer in [first, second, unrelated] { try await peer.start() }

        let ports = Set([first.port, second.port, forwarded.port, unrelated.port, absentPort])
        let found = await ADBLocalServerDiscovery(allowedPorts: ports).servers(knownPorts: ports)
        XCTAssertEqual(found.map(\.port), [first.port, second.port].sorted())
        for peer in [first, second, forwarded, unrelated] { await peer.close() }
    }

    func testStopRevalidatesTheShownListenerInstancesAndNeverAddsNewCandidates() async throws {
        let first = try ScriptedADBPeer(verification() + verification() + [service("host:kill", "OKAY")])
        let replaced = try ScriptedADBPeer(verification())
        let reservation = try ScriptedADBPeer([])
        try await reservation.start()
        let unlistedPort = reservation.port
        await reservation.close()
        let unlisted = try ScriptedADBPeer(verification(), port: unlistedPort)
        for peer in [first, replaced] { try await peer.start() }
        let replacedPort = replaced.port
        let discovery = ADBLocalServerDiscovery(allowedPorts: [first.port, replacedPort, unlistedPort])
        let shown = await discovery.servers(knownPorts: [first.port, replacedPort])
        let oldTarget = try XCTUnwrap(shown.first { $0.port == replacedPort })
        XCTAssertEqual(shown.count, 2)

        try await unlisted.start()
        await replaced.close()
        let nonADBReplacement = try ScriptedADBPeer([service("host:version", "HTTP")], port: replacedPort)
        try await nonADBReplacement.start()
        let targets = await discovery.stopTargets(in: shown, knownPorts: [unlisted.port])
        XCTAssertEqual(targets.map(\.port), [first.port])
        let unchanged = try XCTUnwrap(targets.first)
        let stopped = try await unchanged.stopIfPresent()
        let stoppedReplacement = try await oldTarget.stopIfPresent()
        XCTAssertTrue(stopped)
        XCTAssertFalse(stoppedReplacement)
        for peer in [first, nonADBReplacement, unlisted] { await peer.close() }
    }

    func testStartingIgnoresAHealthyServerEvenWithoutAnExecutable() async throws {
        let running = try ScriptedADBPeer([service("host:version", "OKAY00040029")])
        let otherService = try ScriptedADBPeer([service("host:version", "HTTP")])
        try await running.start()
        try await otherService.start()
        try await ADBServerStarter.startIfMissing(executable: nil, port: running.port)
        do {
            try await ADBServerStarter.startIfMissing(executable: nil, port: otherService.port)
            XCTFail("An unrelated service was treated as ADB")
        } catch { XCTAssertEqual(error as? ADBHostError, .invalidReply) }
        await running.close()
        await otherService.close()
    }

    func testFailedTableCannotPromoteAKnownForwardToAStopTarget() async throws {
        let forwarded = try ScriptedADBPeer(verification() + verification() + verification())
        try await forwarded.start()
        let unavailable = [service("host:version", "OKAY00040029"),
                           service("host:list-forward", "FAIL" + frame("forward table unavailable"))]
        let origin = try ScriptedADBPeer(verification(forwards: "fixture tcp:\(forwarded.port) tcp:5555\n")
                                        + unavailable + unavailable)
        try await origin.start()
        let ports: Set<UInt16> = [forwarded.port, origin.port]
        let discovery = ADBLocalServerDiscovery(allowedPorts: ports)
        let original = await discovery.servers(knownPorts: ports)
        let afterFailure = await discovery.servers(knownPorts: ports)
        let eligible = await discovery.stopTargets(in: original + afterFailure, knownPorts: ports)
        XCTAssertEqual(original.map(\.port), [origin.port])
        XCTAssertFalse(afterFailure.map(\.port).contains(forwarded.port))
        XCTAssertFalse(eligible.map(\.port).contains(forwarded.port))
        await origin.close()
        await forwarded.close()
    }

    func testMissingInitialTableCannotVerifyAnUnprovenSocketOfTheSameProcess() async throws {
        let forwarded = try ScriptedADBPeer(verification())
        let origin = try ScriptedADBPeer([service("host:version", "OKAY00040029"),
                                          service("host:list-forward", "FAIL" + frame("forward table unavailable"))])
        try await forwarded.start()
        try await origin.start()
        let ports: Set<UInt16> = [forwarded.port, origin.port]
        let discovery = ADBLocalServerDiscovery(allowedPorts: ports)
        let found = await discovery.servers(knownPorts: ports)
        XCTAssertTrue(found.isEmpty)
        await origin.close()
        await forwarded.close()
    }

    func testManualEntryCanVerifyAnUnlistedServerUsingTheOlderHostProtocol() async throws {
        let peer = try ScriptedADBPeer([service("host:version", "OKAY0004001f"),
                                       service("host:list-forward", "OKAY0000"),
                                       service("host:devices-l", "OKAY0000")])
        try await peer.start()
        let port = peer.port
        let discovery = ADBLocalServerDiscovery(allowedPorts: [port])
        let suggestions = await discovery.servers(knownPorts: [])
        XCTAssertTrue(suggestions.isEmpty)
        let manual = try await discovery.selectedServer(port: port, knownPorts: [])
        let devices = try await manual.devices()
        XCTAssertEqual(manual.port, port)
        XCTAssertEqual(devices, [])
        await peer.close()

        do {
            _ = try await discovery.selectedServer(port: port, knownPorts: [])
            XCTFail("The closed manual port was verified")
        } catch { XCTAssertEqual(error as? ADBHostError, .serverNotRunning) }
    }

    @MainActor
    func testManualSelectionRejectsAnADBSpeakingForwardAndAcceptsItsLocalOrigin() async throws {
        let forwarded = try ScriptedADBPeer(verification() + verification())
        try await forwarded.start()
        let forwardRecord = "fixture tcp:\(forwarded.port) tcp:5555\n"
        let origin = try ScriptedADBPeer(verification(forwards: forwardRecord) + verification(forwards: forwardRecord)
                                       + [.init(request: frame("host:track-devices-l"), fragments: ["OKAY0000"])])
        try await origin.start()
        let ports: Set<UInt16> = [forwarded.port, origin.port]
        let discovery = ADBLocalServerDiscovery(allowedPorts: ports)
        let unavailable = expectation(description: "The selected forward remains unavailable")
        let available = expectation(description: "The manually selected local server can track an empty device list")
        let session = ADBServerSession(verifyServer: { port in
            try await discovery.selectedServer(port: port, knownPorts: ports)
        }) { _ in XCTFail("An existing endpoint must not be started") }
        session.onStateChange = { state in
            if state == .unavailable { unavailable.fulfill() }
            if state == .devices([]) { available.fulfill() }
        }
        session.select(forwarded.port)
        await fulfillment(of: [unavailable], timeout: 3)
        session.select(origin.port)
        await fulfillment(of: [available], timeout: 3)
        await session.beginShutdown().value
        await origin.close()
        await forwarded.close()
    }

    @MainActor
    func testReconnectionRechecksForwardProvenanceBeforeOpeningAnotherTrackingStream() async throws {
        let selected = try ScriptedADBPeer(verification()
            + [.init(request: frame("host:track-devices-l"), fragments: ["OKAY0000"], disconnect: true)]
            + verification())
        try await selected.start()
        let checked = expectation(description: "The second verification sees that the port is now forwarded")
        var newTable = verification(forwards: "fixture tcp:\(selected.port) tcp:5555\n")
        var reported = newTable[1].steps()
        reported[0].didReceive = { checked.fulfill() }
        newTable[1] = .init(steps: reported, disconnect: true)
        let other = try ScriptedADBPeer(verification() + newTable)
        try await other.start()
        let ports: Set<UInt16> = [selected.port, other.port]
        let discovery = ADBLocalServerDiscovery(allowedPorts: ports)
        let connected = expectation(description: "The first tracking session sees the genuine listener")
        var snapshots = 0
        let session = ADBServerSession(verifyServer: { port in
            try await discovery.selectedServer(port: port, knownPorts: ports)
        }) { _ in XCTFail("A listener that became a forward must not be started") }
        session.onStateChange = { state in
            if case .devices = state {
                snapshots += 1
                connected.fulfill()
            }
        }
        session.select(selected.port)
        await fulfillment(of: [connected, checked], timeout: 3)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(snapshots, 1)
        await session.beginShutdown().value
        await other.close()
        await selected.close()
    }


    func testRemoteForwardTableCannotVerifyAnAmbiguousLocalSocket() async throws {
        // Reserve both trial port numbers before setting the protocol responses.
        let first = try ScriptedADBPeer([])
        let second = try ScriptedADBPeer([])
        try await first.start()
        try await second.start()
        let local = first.port, forwarded = second.port
        await first.close()
        await second.close()

        let originTable = verification(forwards: "fixture tcp:\(forwarded) tcp:5555\n")
        let remoteTable = verification(forwards: "other-device tcp:\(local) tcp:5555\n")
        let unavailable = [service("host:version", "OKAY00040029"), service("host:list-forward", "FAIL" + frame("table temporarily unavailable"))]
        let origin = try ScriptedADBPeer(originTable + unavailable + unavailable, port: local)
        let forward = try ScriptedADBPeer(remoteTable + remoteTable + remoteTable, port: forwarded)
        try await origin.start()
        try await forward.start()
        let known: Set<UInt16> = [local, forwarded]
        let normal = await ADBLocalServerDiscovery(allowedPorts: known).servers(knownPorts: known)
        XCTAssertFalse(normal.map(\.port).contains(forwarded))
        let relaunched = ADBLocalServerDiscovery(allowedPorts: known)
        let shown = await relaunched.servers(knownPorts: known)
        let recipients = await relaunched.stopTargets(in: shown, knownPorts: known)
        XCTAssertFalse(shown.map(\.port).contains(forwarded))
        XCTAssertFalse(recipients.map(\.port).contains(forwarded))
        await origin.close()
        await forward.close()
    }

    private func verification(forwards: String = "") -> [ScriptedADBPeer.Exchange] {
        [service("host:version", "OKAY00040029"), service("host:list-forward", "OKAY" + frame(forwards))]
    }

    private func service(_ request: String, _ response: String) -> ScriptedADBPeer.Exchange {
        .init(request: frame(request), fragments: [response], disconnect: true)
    }

    private func frame(_ payload: String) -> String {
        String(format: "%04x", payload.utf8.count) + payload
    }
}
