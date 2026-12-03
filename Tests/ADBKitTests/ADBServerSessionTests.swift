import XCTest
@testable import ADBKit

final class ADBServerSessionTests: XCTestCase {
    @MainActor
    func testSwitchAndQuitWhileBackingOffLeaveInactiveAndUnlistedPortsAlone() async throws {
        let first = try ScriptedADBPeer([])
        let second = try ScriptedADBPeer([])
        try await first.start()
        try await second.start()
        let firstPort = first.port
        let secondPort = second.port
        await first.close()
        await second.close()

        let firstBackoff = expectation(description: "First startup failed")
        let secondBackoff = expectation(description: "Second startup failed")
        var attempts: [UInt16] = []
        let session = ADBServerSession { port in
            attempts.append(port)
            throw ADBHostError.serverNotRunning
        }
        session.onStartFailure = { port, _ in
            if port == firstPort { firstBackoff.fulfill() } else { secondBackoff.fulfill() }
        }
        session.select(firstPort)
        session.setAutomaticRestart(true, for: firstPort)
        await fulfillment(of: [firstBackoff], timeout: 2)
        session.select(secondPort)
        session.setAutomaticRestart(true, for: secondPort)
        await fulfillment(of: [secondBackoff], timeout: 2)
        await session.beginShutdown().value
        XCTAssertEqual(attempts, [firstPort, secondPort])
        XCTAssertTrue(session.restartPorts.isEmpty)
    }

    @MainActor
    func testSwitchCancelsRecoveryAndKeepsIndependentRestartSettings() async throws {
        let stopped = try ScriptedADBPeer([])
        let working = try ScriptedADBPeer([
            .init(request: "0014host:track-devices-l", fragments: ["OKAY0000"])
        ])
        try await stopped.start()
        let stoppedPort = stopped.port
        try await working.start()
        let workingPort = working.port
        await stopped.close()

        let unavailable = expectation(description: "The selected server is missing")
        unavailable.expectedFulfillmentCount = 2
        let empty = expectation(description: "A verified empty server stays up")
        let first = expectation(description: "Enabling restart starts the missing selected port")
        let second = expectation(description: "Returning to the missing port restores its checkbox")
        var attempted: [UInt16] = []
        var cancelled: [UInt16] = []
        let session = ADBServerSession { port in
            attempted.append(port)
            (attempted.count == 1 ? first : second).fulfill()
            defer { if Task.isCancelled { cancelled.append(port) } }
            try await Task.sleep(for: .seconds(30))
        }
        XCTAssertEqual(session.initialRestartPort(hasAvailableServer: false), 5037)
        XCTAssertNil(session.initialRestartPort(hasAvailableServer: true))
        session.onStateChange = { state in
            if state == .unavailable { unavailable.fulfill() }
            if state == .devices([]) { empty.fulfill() }
        }
        session.select(stoppedPort)
        session.setAutomaticRestart(true, for: stoppedPort)
        await fulfillment(of: [first], timeout: 3)

        session.select(workingPort)
        XCTAssertEqual(session.restartPorts, [stoppedPort])
        XCTAssertNil(session.initialRestartPort(hasAvailableServer: false))
        session.setAutomaticRestart(true, for: workingPort)
        await fulfillment(of: [empty], timeout: 3)
        XCTAssertEqual(attempted, [stoppedPort])
        XCTAssertEqual(cancelled, [stoppedPort])

        session.select(stoppedPort)
        await fulfillment(of: [second, unavailable], timeout: 3)
        await session.beginStopping(stoppedPort).value
        XCTAssertEqual(session.restartPorts, [workingPort])
        XCTAssertEqual(attempted, [stoppedPort, stoppedPort])
        XCTAssertEqual(cancelled, attempted)

        await session.beginShutdown().value
        session.finishStopping(stoppedPort)
        XCTAssertTrue(session.restartPorts.isEmpty)
        await working.close()
    }

    @MainActor
    func testExplicitStartupIsIndependentOfTheSelectionAndCanBeDrained() async throws {
        let running = try ScriptedADBPeer([
            .init(request: "0014host:track-devices-l", fragments: ["OKAY0000"])
        ])
        let reserved = try ScriptedADBPeer([])
        try await running.start()
        try await reserved.start()
        let startupPort = reserved.port
        await reserved.close()
        let started = expectation(description: "Explicit startup targets its own port")
        let connected = expectation(description: "The selected server is tracking before shutdown")
        var attempts: [UInt16] = []
        let session = ADBServerSession { port in
            attempts.append(port)
            started.fulfill()
            try await Task.sleep(for: .seconds(30))
        }
        session.onStateChange = { state in
            if state == .devices([]) { connected.fulfill() }
        }
        session.select(running.port)
        session.start(startupPort)
        session.start(startupPort)
        await fulfillment(of: [started, connected], timeout: 3)
        await session.beginShutdown().value
        XCTAssertEqual(attempts, [startupPort])
        XCTAssertEqual(session.port, running.port)
        XCTAssertTrue(session.restartPorts.isEmpty)
        await running.close()
    }
}
