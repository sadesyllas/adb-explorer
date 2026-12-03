import Network
import XCTest
import os
@testable import ADBKit

final class ADBHostClientTests: XCTestCase {
    func testQueuedConnectionStatesCompleteEachAttemptOnlyOnce() throws {
        func firstResult(for states: [NWConnection.State]) throws -> Result<Void, Error> {
            let results = OSAllocatedUnfairLock(initialState: [Result<Void, Error>]())
            let handler = ADBHostConnection.connectStateHandler { result in
                results.withLock { $0.append(result) }
            }
            states.forEach(handler)
            let completions = results.withLock { $0 }
            XCTAssertEqual(completions.count, 1)
            return try XCTUnwrap(completions.first)
        }

        let refused = try firstResult(for: [
            .preparing, .waiting(.posix(.ECONNREFUSED)), .failed(.posix(.ECONNRESET)), .cancelled
        ])
        XCTAssertThrowsError(try refused.get()) { XCTAssertEqual($0 as? ADBHostError, .serverNotRunning) }
        let ready = try firstResult(for: [.setup, .ready, .cancelled])
        XCTAssertNoThrow(try ready.get())
        let cancelled = try firstResult(for: [.cancelled, .ready])
        XCTAssertThrowsError(try cancelled.get()) { XCTAssertTrue($0 is CancellationError) }
    }

    func testDiscoveryReassemblesFragmentedResponse() async throws {
        let peer = try ScriptedADBPeer([
            .init(request: "000chost:devices", fragments: ["O", "KA", "Y00", "0", "d", "usb-1", "\tde", "vice\n"])
        ])
        try await peer.start()
        let devices = try await ADBHostClient(port: peer.port).devices()
        XCTAssertEqual(devices.map(\.serial), ["usb-1"])
        XCTAssertEqual(devices.map(\.state), [.device])
        await peer.close()
    }

    func testDetailedTrackerKeepsMissingSerialTransportsDistinct() async throws {
        let rows = "(no serial number) device usb:1-1 model:Pixel transport_id:1\n" +
            "(no serial number) no permissions (USB claim failed); see [https://example.test/devices] usb:1-2 transport_id:2\n"
        let header = String(format: "%04x", rows.utf8.count)
        let peer = try ScriptedADBPeer([
            .init(request: "0014host:track-devices-l", fragments: ["OKAY", header, rows], disconnect: true)
        ])
        try await peer.start()

        let received = expectation(description: "Long listing delivered both transports")
        do {
            try await ADBHostClient(port: peer.port).trackDevices(includingDetails: true) { devices in
                XCTAssertEqual(devices.map(\.serial), ["", ""])
                XCTAssertEqual(devices.map(\.transportID), [1, 2])
                XCTAssertEqual(devices.map(\.state), [.device, .other("no permissions")])
                XCTAssertEqual(devices.map(\.model), ["Pixel", nil])
                XCTAssertTrue(devices.allSatisfy(\.isUSB))
                received.fulfill()
            }
            XCTFail("Expected a disconnect")
        } catch {
            XCTAssertEqual(error as? ADBHostError, .disconnected)
        }
        await fulfillment(of: [received], timeout: 3)
        await peer.close()
    }

    func testServerFailureUsesItsFramedDiagnostic() async throws {
        let peer = try ScriptedADBPeer([
            .init(request: "000chost:devices", fragments: ["FA", "IL00", "04b", "usy"])
        ])
        try await peer.start()

        do {
            _ = try await ADBHostClient(port: peer.port).devices()
            XCTFail("Expected a rejected request")
        } catch {
            XCTAssertEqual(error as? ADBHostError, .rejected("busy"))
        }
        await peer.close()
    }

    func testPartialPayloadAtEOFIsNotAnEmptySnapshot() async throws {
        let peer = try ScriptedADBPeer([
            .init(request: "000chost:devices", fragments: ["OKAY000a", "sa"], disconnect: true)
        ])
        try await peer.start()

        do {
            _ = try await ADBHostClient(port: peer.port).devices()
            XCTFail("Expected a disconnect")
        } catch {
            XCTAssertEqual(error as? ADBHostError, .disconnected)
        }
        await peer.close()
    }

    func testStopSendsHostKillAndToleratesAlreadyStoppedServer() async throws {
        let peer = try ScriptedADBPeer([
            .init(request: "0009host:kill", fragments: ["O", "KAY"], disconnect: true)
        ])
        try await peer.start()
        let client = ADBHostClient(port: peer.port)
        try await client.stopServer()
        await peer.close()
        try await client.stopServer()
    }
}
