import Darwin
import Foundation
import XCTest
@testable import ADBKit

final class ADBTransportMarkerTests: XCTestCase {
    @MainActor
    func testLostInstallAcknowledgementIsRetiredBeforeRetry() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DeviceFolderStore(url: directory.appendingPathComponent("folders.json"))
        let phone = ADBDevice(serial: "wireless.local:5555", state: .device, transportID: 9)
        let markers = TestMarkers()
        let peer = try ScriptedADBPeer([
            .init(steps: [Self.list("")]),
            Self.install(store, into: markers, loseAcknowledgement: true),
            .init(steps: { [Self.list(Self.record(markers.first))] }),
            .init(steps: { [Self.list(Self.record(markers.first))] }),
            .init(steps: {
                [Self.host("host-transport-id:9:killforward:\(markers.first.source)", replies: ["OKAY", "OKAY"])]
            }),
            Self.install(store, into: markers),
            .init(steps: { [Self.list(Self.record(markers.last))] })
        ])
        try await peer.start()
        let failed = expectation(description: "ADB disconnected after its first OKAY")
        let recovered = expectation(description: "One fresh proof was published")
        let host = ADBHostClient(port: peer.port)
        let publisher = DeviceFolderPublisher(openStore: { store }, port: peer.port, markerHost: host, didCommit: {
            if (try? store.load().sessionTargets.first?.marker) != nil { recovered.fulfill() }
        }, didFail: { error in
            XCTAssertEqual(error as? ADBHostError, .disconnected)
            failed.fulfill()
        })
        publisher.receive(.devices([phone]))
        await fulfillment(of: [failed], timeout: 4)
        let oldState = try store.load()
        let interrupted = try XCTUnwrap(oldState.pendingAndPublishedMarkers.first)
        let oldTarget = try XCTUnwrap(oldState.sessionTargets.first)
        XCTAssertNil(oldTarget.marker)
        XCTAssertFalse(FileManager.default.fileExists(atPath: interrupted.directory))

        publisher.refreshTransportProofs()
        await fulfillment(of: [recovered], timeout: 4)
        let newState = try store.load()
        let newTarget = try XCTUnwrap(newState.sessionTargets.first)
        let installed = try XCTUnwrap(newTarget.marker)
        XCTAssertNotEqual(newTarget.folderID, oldTarget.folderID)
        XCTAssertEqual(newState.pendingAndPublishedMarkers, [installed])
        publisher.stop()
        await peer.close()
    }

    @MainActor
    func testPublisherRetiresItsPreviousMarkerBeforeIssuingANewFolderID() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DeviceFolderStore(url: directory.appendingPathComponent("folders.json"))
        let phone = ADBDevice(serial: "phone.local:5555", state: .device, transportID: 9)
        let markers = TestMarkers()
        let otherForward = "phone.local:5555 tcp:43210 tcp:1234\n"
        let peer = try ScriptedADBPeer([
            .init(steps: [Self.list(otherForward)]),
            Self.install(store, into: markers),
            .init(steps: { [Self.list(otherForward + Self.record(markers.first))] }),
            .init(steps: { [Self.list(otherForward + Self.record(markers.first))] }),
            .init(steps: { [Self.list(otherForward + Self.record(markers.first))] }),
            .init(steps: {
                [Self.host("host-transport-id:9:killforward:\(markers.first.source)", replies: ["OKAY", "OKAY"])]
            }),
            Self.install(store, into: markers),
            .init(steps: { [Self.list(otherForward + Self.record(markers.last))] })
        ])
        try await peer.start()
        let initialProof = expectation(description: "First tracking session publishes a usable folder")
        let nextProof = expectation(description: "Relaunch publishes a new usable folder")
        let host = ADBHostClient(port: peer.port)
        let first = DeviceFolderPublisher(openStore: { store }, port: peer.port, markerHost: host, didCommit: {
            if (try? store.load().sessionTargets.first?.marker) != nil { initialProof.fulfill() }
        }, didFail: { XCTFail($0.localizedDescription) })
        first.receive(.devices([phone]))
        await fulfillment(of: [initialProof], timeout: 4)
        let initial = try XCTUnwrap(store.load().sessionTargets.first)
        let firstMarker = try XCTUnwrap(initial.marker)
        XCTAssertFalse(FileManager.default.fileExists(atPath: firstMarker.directory))
        first.stop()

        let next = DeviceFolderPublisher(openStore: { store }, port: peer.port, markerHost: host, didCommit: {
            if (try? store.load().sessionTargets.first?.marker) != nil { nextProof.fulfill() }
        }, didFail: { XCTFail($0.localizedDescription) })
        next.receive(.devices([phone]))
        await fulfillment(of: [nextProof], timeout: 4)
        let second = try XCTUnwrap(store.load().sessionTargets.first)
        let nextMarker = try XCTUnwrap(second.marker)
        XCTAssertNotEqual(second.folderID, initial.folderID)
        XCTAssertNotEqual(nextMarker, firstMarker)
        XCTAssertEqual(try store.load().pendingAndPublishedMarkers, [nextMarker])
        XCTAssertFalse(FileManager.default.fileExists(atPath: nextMarker.directory))
        next.stop()
        await peer.close()
    }

    func testRetirementLeavesForwardWithDifferentDestinationUntouched() async throws {
        let nonce = UUID()
        let peer = try ScriptedADBPeer([.init(steps: {
            let source = "/private/tmp/adb-explorer-\(nonce.uuidString)/s"
            return [Self.list("ambiguous serial localfilesystem:\(source) localabstract:unrelated\n")]
        })])
        try await peer.start()
        let host = ADBHostClient(port: peer.port)
        let marker = ADBTransportMarker(port: peer.port, transportID: 9, serial: Data("ambiguous serial".utf8), nonce: nonce)
        try await host.retire(marker)
        await peer.close()
    }

    private static func record(_ marker: ADBTransportMarker) -> String {
        "\(String(decoding: marker.serial, as: UTF8.self)) \(marker.source) \(marker.destination)\n"
    }

    private static func install(
        _ store: DeviceFolderStore,
        into markers: TestMarkers,
        loseAcknowledgement: Bool = false
    ) -> ScriptedADBPeer.Exchange {
        .init(steps: {
            do {
                let recorded = try store.load().pendingAndPublishedMarkers
                let marker = try XCTUnwrap(recorded.last)
                markers.values.append(marker)
                var exchange = host(
                    "host-transport-id:9:forward:norebind:\(marker.source);\(marker.destination)",
                    replies: loseAcknowledgement ? ["OKAY"] : ["OKAY", "OKAY"]
                )
                exchange.didReceive = {
                    do { try Self.createSocketNode(marker.socketPath) }
                    catch { XCTFail(error.localizedDescription) }
                }
                return [exchange]
            } catch {
                XCTFail(error.localizedDescription)
                return []
            }
        }, disconnect: loseAcknowledgement)
    }

    private static func list(_ payload: String) -> ScriptedADBPeer.Exchange.Step {
        host("host:list-forward", replies: ["OKAY", String(format: "%04x", payload.utf8.count), payload].filter { !$0.isEmpty })
    }

    private static func host(_ service: String, replies: [String]) -> ScriptedADBPeer.Exchange.Step {
        let message = String(format: "%04x", service.utf8.count) + service
        return .init(request: Data(message.utf8), fragments: replies.map { Data($0.utf8) })
    }

    private static func createSocketNode(_ path: String) throws {
        var address = sockaddr_un()
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw POSIXError(.EIO) }
        defer { close(descriptor) }
        let length = socklen_t(MemoryLayout<sockaddr_un>.size)
        let status = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(descriptor, $0, length) }
        }
        guard status == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    /// Accessed only by the scripted peer's serial dispatch queue.
    private final class TestMarkers {
        var values: [ADBTransportMarker] = []
        var first: ADBTransportMarker { values[0] }
        var last: ADBTransportMarker { values[values.count - 1] }
    }
}
