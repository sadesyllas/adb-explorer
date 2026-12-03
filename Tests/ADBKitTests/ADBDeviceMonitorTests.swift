import XCTest
@testable import ADBKit

final class ADBDeviceMonitorTests: XCTestCase {
    @MainActor
    func testSnapshotsReplaceDevicesAndTheFirstSnapshotAfterSocketLossIsCompared() async throws {
        let peer = try ScriptedADBPeer([
            .init(
                request: "0012host:track-devices",
                fragments: ["OK", "AY0019", "B\toffline\nA\tunauthorized\n0009A\tdevice\n"],
                disconnect: true
            ),
            .init(request: "0012host:track-devices", fragments: ["OKAY0009A\tdevice\n0000"])
        ])
        try await peer.start()

        let updated = expectation(description: "The second connection delivers an empty snapshot")
        var availability: [String] = []
        var snapshotStates: [[ADBDevice.State]] = []
        var snapshotSerials: [[String]] = []
        let monitor = ADBDeviceMonitor(host: .init(port: peer.port), startServer: {
            XCTFail("A running peer does not need to be started")
        }, waitBeforeRetry: { _ in })
        monitor.onDevicesChanged = {
            snapshotStates.append($0.map(\.state))
            snapshotSerials.append($0.map(\.serial))
        }
        monitor.onStateChange = {
            switch $0 {
            case .connecting: break
            case .unavailable: availability.append("unavailable")
            case .devices(let devices):
                availability.append(devices.isEmpty ? "empty" : "devices")
                if devices.isEmpty { updated.fulfill() }
            }
        }
        monitor.start()

        await fulfillment(of: [updated], timeout: 3)
        try await Task.sleep(for: .milliseconds(100))
        await monitor.beginShutdown()?.value
        await peer.close()
        XCTAssertEqual(snapshotStates, [[.unauthorized, .offline], [.device], []])
        XCTAssertEqual(snapshotSerials, [["A", "B"], ["A"], []])
        XCTAssertEqual(availability, ["devices", "devices", "unavailable", "devices", "empty"])
    }

    @MainActor
    func testEnablingRestartsWhileUnavailableThenQuittingCancelsBackoff() async throws {
        let peer = try ScriptedADBPeer([])
        try await peer.start()
        let port = peer.port
        await peer.close()

        let idle = expectation(description: "A missing server is left alone by default")
        let backedOff = expectation(description: "A failed start backs off before another retry")
        var attempts = 0
        var delays: [Duration] = []
        let monitor = ADBDeviceMonitor(host: .init(port: port), startServer: {
            attempts += 1
            throw ADBHostError.serverNotRunning
        }, waitBeforeRetry: { delay in
            delays.append(delay)
            if delays.count == 1 { idle.fulfill() }
            if delays.count == 3 {
                backedOff.fulfill()
            } else if delays.count == 2 {
                return
            }
            try await Task.sleep(for: .seconds(60))
        })

        monitor.start()
        await fulfillment(of: [idle], timeout: 3)
        XCTAssertEqual(attempts, 0)
        monitor.automaticallyRestartsServer = true
        await fulfillment(of: [backedOff], timeout: 3)
        await monitor.beginShutdown()?.value
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(delays, [.seconds(1), .seconds(2), .seconds(4)])
    }

    @MainActor
    func testSuccessfulStartReconnectsWithoutWaitingForBackoff() async throws {
        let stoppedPeer = try ScriptedADBPeer([])
        try await stoppedPeer.start()
        let port = stoppedPeer.port
        await stoppedPeer.close()

        let runningPeer = try ScriptedADBPeer([
            .init(request: "0012host:track-devices", fragments: ["OKAY0000"])
        ], port: port)
        let connected = expectation(description: "The new server immediately supplies a snapshot")
        let monitor = ADBDeviceMonitor(host: .init(port: port), startServer: {
            try await runningPeer.start()
        }, waitBeforeRetry: { _ in
            XCTFail("A successful start must not wait in backoff before connecting")
            try await Task.sleep(for: .seconds(60))
        })
        monitor.onStateChange = {
            if $0 == .devices([]) { connected.fulfill() }
        }
        monitor.automaticallyRestartsServer = true
        monitor.start()

        await fulfillment(of: [connected], timeout: 3)
        await monitor.beginShutdown()?.value
        await runningPeer.close()
    }

    @MainActor
    func testShutdownWaitsForAnInFlightStartWithoutRetrying() async throws {
        let peer = try ScriptedADBPeer([])
        try await peer.start()
        let port = peer.port
        await peer.close()

        let starting = expectation(description: "Server startup is in progress")
        var completeStart: CheckedContinuation<Void, Never>?
        var startCompleted = false
        let monitor = ADBDeviceMonitor(host: .init(port: port)) {
            await withCheckedContinuation { continuation in
                completeStart = continuation
                starting.fulfill()
            }
            startCompleted = true
        }
        monitor.automaticallyRestartsServer = true
        monitor.start()

        await fulfillment(of: [starting], timeout: 3)
        let stopped = monitor.beginShutdown()
        XCTAssertFalse(startCompleted)
        completeStart?.resume()
        await stopped?.value
        XCTAssertTrue(startCompleted)
    }
}
