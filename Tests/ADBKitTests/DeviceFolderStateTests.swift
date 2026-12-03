import XCTest
@testable import ADBKit

final class DeviceFolderStateTests: XCTestCase {
    func testBrowsingOnlyResolvesUnambiguousUSBIdentity() throws {
        let usb = ADBDevice(serial: "phone-usb", state: .device, isUSB: true, transportID: 10)
        let network = ADBDevice(serial: "reusable.local:5555", state: .device, transportID: 11)
        var state = DeviceFolderState()
        state.reconcile([usb, network], trackingSession: UUID())
        let ids = state.current.folders.map(\.id)
        let usbID = try XCTUnwrap(ids.first { (try? state.authorizedTransport(for: $0, in: [usb, network]).id) == 10 })
        let networkID = try XCTUnwrap(ids.first { $0 != usbID })
        let replacement = ADBDevice(serial: "different-usb-phone", state: .device, isUSB: true, transportID: 10)
        XCTAssertThrowsError(try state.authorizedTransport(for: usbID, in: [replacement, network]))
        XCTAssertThrowsError(try state.authorizedTransport(for: networkID, in: [usb, network])) { error in
            XCTAssertEqual(error as? ADBFileError, .deviceIdentityUnconfirmed)
        }
        let reconnected = ADBDevice(serial: "phone-usb", state: .device, isUSB: true, transportID: 15)
        XCTAssertEqual(try state.authorizedTransport(for: usbID, in: [reconnected]).id, 15)
    }

    func testSessionProofRotatesFolderIDAndCannotSurviveNewTrackingSession() throws {
        let network = ADBDevice(serial: "address.local:5555", state: .device, transportID: 9)
        let session = UUID()
        var state = DeviceFolderState()
        state.reconcile([network], trackingSession: session)
        let unconfirmed = try XCTUnwrap(state.sessionTargets.first)
        let original = try XCTUnwrap(state.current.folders.first)
        let marker = ADBTransportMarker(port: state.adbPort, transportID: 9, serial: Data(network.serial.utf8))
        state.reserveMarker(marker)
        XCTAssertTrue(state.publishMarker(marker, for: unconfirmed))
        let confirmed = try XCTUnwrap(state.current.folders.first)
        XCTAssertNotEqual(confirmed.id, original.id)
        XCTAssertEqual(confirmed.filename, original.filename)
        XCTAssertFalse(state.publishMarker(marker, for: unconfirmed))

        state = try JSONDecoder().decode(DeviceFolderState.self, from: JSONEncoder().encode(state))
        state.reconcile([network], trackingSession: session)
        XCTAssertEqual(try state.authorizedTransport(for: confirmed.id, in: [network]).marker, marker)
        state.reconcile([network], trackingSession: UUID())
        XCTAssertNotEqual(state.current.folders.first?.id, confirmed.id)
        XCTAssertThrowsError(try state.authorizedTransport(for: confirmed.id, in: [network]))
        XCTAssertEqual(state.pendingAndPublishedMarkers, [marker])
    }

    @MainActor
    func testTrackingTwoSameModelTransportsPublishesPersistedDeltas() async throws {
        let labUnauthorized = "Lab  device Phone      unauthorized 1-2.3 transport_id:7\n"
        let labAuthorized = "Lab  device Phone      device 1-2.3 model:Pixel_8 transport_id:7\n"
        let second = "usb-B                  device usb:1-2 model:Pixel_8 transport_id:8\n"
        let snapshotFrames = [
            labUnauthorized, labAuthorized, labAuthorized + second, labUnauthorized + second, second,
            "Lab  device Phone      device 2-1 model:Pixel_8_Pro transport_id:9\n" + second
        ].map { String(format: "%04x", $0.utf8.count) + $0 }
        let peer = try ScriptedADBPeer([
            .init(request: "0014host:track-devices-l", fragments: ["OK", "AY"] + snapshotFrames.dropLast(), disconnect: true),
            .init(request: "0014host:track-devices-l", fragments: ["OKAY", snapshotFrames.last!])
        ])
        try await peer.start()

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DeviceFolderStore(url: directory.appendingPathComponent("folders.json"))
        let reader = DeviceFolderStore(url: store.url)
        var session = UUID()
        let complete = expectation(description: "Both transports connected, disconnected and refreshed over one tracker")
        var snapshots: [DeviceFolderSnapshot] = []
        let monitor = ADBDeviceMonitor(host: .init(port: peer.port), includingDetails: true, startServer: {
            XCTFail("An active server does not need to be started")
        }, waitBeforeRetry: { _ in })
        monitor.onStateChange = { state in
            if state == .unavailable { session = UUID() }
            guard case .devices(let devices) = state else { return }
            do {
                if let lab = devices.first(where: { $0.serial.hasPrefix("Lab") }) {
                    XCTAssertEqual(lab.serial, "Lab  device Phone")
                    XCTAssertTrue(lab.isUSB)
                }
                var persisted = try store.load()
                persisted.reconcile(devices, trackingSession: session)
                try store.save(persisted)
                snapshots.append(try reader.load().current)
                if snapshots.count == snapshotFrames.count { complete.fulfill() }
            } catch {
                XCTFail("Could not publish snapshot: \(error)")
            }
        }
        monitor.start()
        await fulfillment(of: [complete], timeout: 3)
        await monitor.beginShutdown()?.value
        await peer.close()

        XCTAssertEqual(snapshots.map { $0.folders.map(\.filename) }, [
            [], ["Pixel 8 (1)"], ["Pixel 8 (1)", "Pixel 8 (2)"], ["Pixel 8 (2)"], ["Pixel 8 (2)"],
            ["Pixel 8 (2)", "Pixel 8 Pro (1)"]
        ])
        guard snapshots.count == 6 else { return }
        let final = try reader.load()
        let first = try XCTUnwrap(snapshots[1].folders.first)
        let secondFolder = try XCTUnwrap(snapshots[2].folders.last)
        let reattached = try XCTUnwrap(final.current.folders.last)
        XCTAssertNotEqual(first.id, secondFolder.id)
        XCTAssertEqual(first.id, reattached.id)
        XCTAssertEqual(snapshots[3].folders, [secondFolder])
        XCTAssertEqual(final.current.folders.first, secondFolder)
        XCTAssertEqual(final.changes(since: snapshots[0].anchor)?.updated, final.current.folders)
        XCTAssertEqual(final.changes(since: snapshots[1].anchor)?.updated, [secondFolder, reattached])
        XCTAssertEqual(final.changes(since: snapshots[2].anchor)?.updated, [reattached])
        XCTAssertEqual(final.changes(since: snapshots[3].anchor)?.updated, [reattached])

        var disconnected = final
        disconnected.reconcile([], trackingSession: session)
        XCTAssertEqual(disconnected.changes(since: final.current.anchor)?.removed, [secondFolder.id, first.id])
        XCTAssertEqual(disconnected.changes(since: final.current.anchor)?.updated, [])
        XCTAssertNil(disconnected.changes(since: "unknown"))
    }

    func testAmbiguousSerialsAndRecycledTransportIDsNeverAdoptOldFolderIDs() throws {
        let firstSession = UUID()
        let nextSession = UUID()
        let usb = ADBDevice(serial: "duplicate", state: .device, isUSB: true, transportID: 1)
        let duplicate = ADBDevice(serial: "duplicate", state: .device, isUSB: true, transportID: 2)
        let missingSerial = ADBDevice(serial: "", state: .device, isUSB: true, transportID: 3)
        let endpoint = ADBDevice(serial: "192.0.2.1:5555", state: .device, transportID: 4)
        var state = DeviceFolderState()
        state.reconcile([usb], trackingSession: firstSession)
        let oldUSB = try XCTUnwrap(state.current.folders.first?.id)

        state.reconcile([usb, duplicate, missingSerial, endpoint], trackingSession: firstSession)
        let original = state.current
        let originalIDs = Set(original.folders.map(\.id))
        XCTAssertEqual(originalIDs.count, 4)
        XCTAssertFalse(originalIDs.contains(oldUSB))
        state.reconcile([usb, duplicate, missingSerial, endpoint], trackingSession: firstSession)
        XCTAssertEqual(state.current, original)

        state.reconcile([usb, missingSerial, endpoint], trackingSession: nextSession)
        let newIDs = Set(state.current.folders.map(\.id))
        XCTAssertEqual(newIDs.count, 3)
        XCTAssertTrue(newIDs.isDisjoint(with: originalIDs))
        XCTAssertFalse(newIDs.contains(oldUSB))
        XCTAssertEqual(Set(state.changes(since: original.anchor)?.removed ?? []), originalIDs)
    }

    func testExpiredAnchorsCannotBeConfusedWithAnIdenticalLaterSnapshot() throws {
        let session = UUID()
        let usb = ADBDevice(serial: "usb", state: .device, isUSB: true, transportID: 1)
        var state = DeviceFolderState()
        let initial = state.current.anchor
        for _ in 0..<65 {
            state.reconcile([usb], trackingSession: session)
            state.reconcile([], trackingSession: session)
        }
        XCTAssertNil(state.changes(since: initial))
        let delta = try XCTUnwrap(state.changes(since: state.current.anchor))
        XCTAssertEqual(delta.updated, [])
        XCTAssertEqual(delta.removed, [])
    }
}
