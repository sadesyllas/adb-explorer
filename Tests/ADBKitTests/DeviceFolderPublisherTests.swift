import XCTest
@testable import ADBKit

final class DeviceFolderPublisherTests: XCTestCase {
    @MainActor
    func testListenerWithdrawnWhileHandoffDrainsCannotConfirmTheNewEndpoint() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DeviceFolderStore(url: directory.appendingPathComponent("folders.json"))
        let former = try ScriptedADBPeer([])
        let successor = try ScriptedADBPeer([])
        try await former.start()
        try await successor.start()
        let phone = ADBDevice(serial: "usb-phone", state: .device, isUSB: true, transportID: 9)
        var saved = DeviceFolderState()
        saved.setServerPort(former.port)
        saved.listenerIdentity = try XCTUnwrap(former.server?.listener.identity)
        saved.reconcile([phone], trackingSession: UUID())
        try store.save(saved)

        let proofStarted = expectation(description: "Publication is waiting for the former endpoint")
        let publication = expectation(description: "A withdrawn listener cannot publish")
        publication.isInverted = true
        var returnProof: CheckedContinuation<[ADBDevice], Never>?
        var isVerified = true
        let selection = try store.selectServer(port: successor.port)
        let publisher = DeviceFolderPublisher(openStore: { store }, port: successor.port, selectionID: selection,
            devicesAtFormerPort: { _ in
                await withCheckedContinuation { continuation in
                    returnProof = continuation
                    proofStarted.fulfill()
                }
            }, verifiedServer: { isVerified ? successor.server : nil }, didCommit: { publication.fulfill() }, didFail: { XCTFail("\($0)") })
        publisher.receive(.devices([phone]))
        await fulfillment(of: [proofStarted], timeout: 2)
        isVerified = false
        returnProof?.resume(returning: [])
        await fulfillment(of: [publication], timeout: 0.1)
        XCTAssertNil(try store.load().selectedPort)
        XCTAssertEqual(try store.load().current, saved.current)
        publisher.stop()
        await former.close()
        await successor.close()
    }

    @MainActor
    func testEmptySuccessorAndLateSourceReplyDoNotLoseIdentityProvenance() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DeviceFolderStore(url: directory.appendingPathComponent("folders.json"))
        let original = ADBDevice(serial: "same-serial", state: .device, model: "First", isUSB: true, transportID: 9)
        let otherPhone = ADBDevice(serial: original.serial, state: .device, model: "Second", isUSB: true, transportID: 9)
        let former = try ScriptedADBPeer([])
        let successor = try ScriptedADBPeer([])
        try await former.start()
        try await successor.start()
        var saved = DeviceFolderState()
        saved.setServerPort(former.port)
        saved.listenerIdentity = try XCTUnwrap(former.server?.listener.identity)
        saved.reconcile([original], trackingSession: UUID())
        let originalID = try XCTUnwrap(saved.current.folders.first?.id)
        try store.save(saved)

        let proofStarted = expectation(description: "A late arrival still checks its durable former port")
        var returnProof: CheckedContinuation<[ADBDevice], Never>?
        var published = expectation(description: "B first confirms an empty snapshot")
        let selection = try store.selectServer(port: successor.port)
        let publisher = DeviceFolderPublisher(openStore: { store }, port: successor.port, selectionID: selection,
            devicesAtFormerPort: { port in
                XCTAssertEqual(port, former.port)
                return await withCheckedContinuation { continuation in
                    returnProof = continuation
                    proofStarted.fulfill()
                }
            }, didCommit: { published.fulfill() }, didFail: { XCTFail("\($0)") })
        publisher.receive(.devices([]))
        await fulfillment(of: [published], timeout: 3)
        XCTAssertEqual(try store.load().selectedPort, successor.port)
        publisher.receive(.devices([otherPhone]))
        await fulfillment(of: [proofStarted], timeout: 3)
        // The arrival vanished before A's answer. Its observed overlap must
        // still prevent a later arrival from reviving A's Finder identifier.
        publisher.receive(.devices([]))
        returnProof?.resume(returning: [original])
        await Task.yield()
        published = expectation(description: "The later arrival gets its own identity")
        publisher.receive(.devices([otherPhone]))
        await fulfillment(of: [published], timeout: 3)
        let state = try store.load()
        XCTAssertNotEqual(state.current.folders.first?.id, originalID)
        XCTAssertThrowsError(try state.authorizedTransport(for: originalID, in: [otherPhone])) {
            XCTAssertEqual($0 as? ADBFileError, .deviceUnavailable)
        }
        publisher.stop()
        await former.close()
        await successor.close()
    }

    @MainActor
    func testHandoffRetiresUSBIdentityWhenBothServersReportTheSameSerial() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DeviceFolderStore(url: directory.appendingPathComponent("folders.json"))
        let phone = ADBDevice(serial: "duplicate", state: .device, isUSB: true, transportID: 7)
        let snapshot = "duplicate device usb:1-1 transport_id:7\n"
        let frame = String(format: "%04x", snapshot.utf8.count) + snapshot
        let previous = try ScriptedADBPeer([.init(request: "000ehost:devices-l", fragments: ["OKAY", frame])])
        let successor = try ScriptedADBPeer([.init(request: "000ehost:devices-l", fragments: ["OKAY", frame])])
        try await previous.start()
        try await successor.start()

        var state = DeviceFolderState()
        state.setServerPort(previous.port)
        state.listenerIdentity = try XCTUnwrap(previous.server?.listener.identity)
        state.reconcile([phone], trackingSession: UUID())
        let oldID = try XCTUnwrap(state.current.folders.first?.id)
        try store.save(state)

        let selected = try store.selectServer(port: successor.port)
        var published = expectation(description: "B confirmed an empty authorized device list")
        let publisher = DeviceFolderPublisher(openStore: { store }, port: successor.port, selectionID: selected,
                                              verifiedServer: { successor.server }, didCommit: { published.fulfill() }, didFail: { XCTFail("\($0)") })
        publisher.receive(.devices([]))
        await fulfillment(of: [published], timeout: 2)
        published = expectation(description: "Published the later device without reusing the former identity")
        publisher.receive(.devices([phone]))
        await fulfillment(of: [published], timeout: 2)
        XCTAssertEqual(try store.load().selectedPort, successor.port)
        XCTAssertNotEqual(try store.load().current.folders.first?.id, oldID)
        let former = try ADBFileSystem(deviceID: oldID, store: store)
        do {
            _ = try await former.stat(.root)
            XCTFail("An ambiguous serial inherited the former Finder ID")
        } catch { XCTAssertEqual(error as? ADBFileError, .deviceUnavailable) }
        publisher.stop()
        await previous.close()
        await successor.close()
    }

    @MainActor
    func testIdleTrackerPublishesPendingSnapshotAfterTheStoreReturns() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DeviceFolderStore(url: directory.appendingPathComponent("folders.json"))
        let rows = "usb-A                  device 1-2.3 model:Pixel transport_id:7\n"
        let frame = String(format: "%04x", rows.utf8.count) + rows
        let peer = try ScriptedADBPeer([.init(request: "0014host:track-devices-l", fragments: ["OKAY", frame])])
        try await peer.start()

        let failed = expectation(description: "The first save failed while the store directory was absent")
        let published = expectation(description: "The snapshot was saved and published while tracking stayed idle")
        let publisher = DeviceFolderPublisher(openStore: { store }, didCommit: {
            XCTAssertEqual(try? store.load().current.folders.map(\.filename), ["Pixel (1)"])
            published.fulfill()
        }, didFail: { _ in failed.fulfill() })
        defer { publisher.stop() }
        let monitor = ADBDeviceMonitor(host: .init(port: peer.port), includingDetails: true) {
            XCTFail("A connected ADB server does not need to be started")
        }
        monitor.onStateChange = publisher.receive
        monitor.start()

        await fulfillment(of: [failed], timeout: 2)
        XCTAssertEqual(try store.load().current.folders, [])
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        await fulfillment(of: [published], timeout: 3)
        await monitor.beginShutdown()?.value
        await peer.close()
    }

    @MainActor
    func testLatestSnapshotWinsAndRetainsCollisionObservedDuringStoreFailure() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DeviceFolderStore(url: directory.appendingPathComponent("folders.json"))
        let original = ADBDevice(serial: "duplicate", state: .device, model: "Original", isUSB: true, transportID: 1)
        let replacement = ADBDevice(serial: "duplicate", state: .device, model: "Replacement", isUSB: true, transportID: 2)
        var state = DeviceFolderState()
        state.reconcile([original], trackingSession: UUID())
        let baseline = state.current

        // A decode error stands in for an unreadable store. Restore the last
        // valid state before retry and verify the callback observes the commit.
        try Data("incomplete snapshot".utf8).write(to: store.url)
        let failed = expectation(description: "Reading the previous state failed")
        let published = expectation(description: "Only the replacement was published")
        let publisher = DeviceFolderPublisher(openStore: { store }, didCommit: {
            do {
                let state = try store.load()
                let oldID = try XCTUnwrap(baseline.folders.first?.id)
                XCTAssertEqual(state.current.folders.map(\.filename), ["Replacement (2)"])
                XCTAssertNotEqual(state.current.folders.first?.id, oldID)
                XCTAssertEqual(state.changes(since: baseline.anchor)?.removed, [oldID])
            } catch {
                XCTFail("Could not read the state after notification: \(error)")
            }
            published.fulfill()
        }, didFail: { _ in failed.fulfill() })
        defer { publisher.stop() }

        publisher.receive(.devices([original, replacement]))
        await fulfillment(of: [failed], timeout: 2)
        publisher.receive(.devices([replacement]))
        try store.save(state)
        XCTAssertEqual(try store.load().current, baseline)
        await fulfillment(of: [published], timeout: 3)
    }
}
