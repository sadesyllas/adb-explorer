import Foundation
import os
import XCTest
@testable import ADBKit

final class ADBFileSystemTests: XCTestCase {
    @MainActor
    func testPortHandoffGatesOutstandingReadAndMutationAndRetriesOnTheSameAuthorizedPhone() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DeviceFolderStore(url: directory.appendingPathComponent("folders.json"))
        let phone = ADBDevice(serial: "storage-phone", state: .device, isUSB: true, transportID: 9)
        let gate = DispatchGroup()
        let readWaiting = expectation(description: "The read is outstanding on the first peer")
        let writeWaiting = expectation(description: "The mutation is outstanding on the first peer")
        let socketsClosed = expectation(description: "Neither outstanding operation sends a device path")
        socketsClosed.expectedFulfillmentCount = 2
        var readFeatures = host("host-transport-id:9:features", response: "OKAY" + framed("stat_v2"))
        readFeatures.didReceive = { readWaiting.fulfill() }
        readFeatures.replyAfter = gate
        var writeFeatures = readFeatures
        writeFeatures.didReceive = { writeWaiting.fulfill() }
        let pinned = ScriptedADBPeer.Exchange(steps: [host("host:transport-id:9")], expectClientClose: socketsClosed)
        let first = try ScriptedADBPeer([
            detailedDevices(storageRow), .init(steps: [readFeatures]),
            detailedDevices(storageRow), .init(steps: [writeFeatures]),
            detailedDevices(""), pinned, pinned
        ])
        let second = try ScriptedADBPeer([
            detailedDevices(storageRow), features("stat_v2"),
            sync([step(request("LST2", "/"), v2("LST2", mode: 0o40755))]),
            detailedDevices(storageRow), detailedDevices("")
        ])
        try await first.start()
        try await second.start()
        let firstSelection = try store.selectServer(port: first.port)
        let initial = expectation(description: "The first endpoint publishes its snapshot")
        let former = DeviceFolderPublisher(openStore: { store }, port: first.port, selectionID: firstSelection,
                                           verifiedServer: { first.server }, didCommit: { initial.fulfill() }, didFail: { XCTFail("\($0)") })
        former.receive(.devices([phone]))
        await fulfillment(of: [initial], timeout: 2)
        let baseline = try store.load().current
        let id = try XCTUnwrap(baseline.folders.first?.id)
        let old = try ADBFileSystem(deviceID: id, store: store)
        let path = try AndroidPath.root.appending(Data("new folder".utf8))

        gate.enter()
        let read = Task { try await old.stat(.root) }
        await fulfillment(of: [readWaiting], timeout: 2)
        let mutation = Task { try await old.createDirectory(path) }
        await fulfillment(of: [writeWaiting], timeout: 2)

        let newSelection = try store.selectServer(port: second.port)
        XCTAssertEqual(try store.load().current, baseline)
        XCTAssertThrowsError(try ADBFileSystem(deviceID: id, store: store)) {
            XCTAssertEqual($0 as? ADBFileError, .deviceUnavailable)
        }
        let committed = expectation(description: "Only the new endpoint confirms the phone")
        let active = DeviceFolderPublisher(openStore: { store }, port: second.port, selectionID: newSelection,
                                            verifiedServer: { second.server }, didCommit: { committed.fulfill() }, didFail: { XCTFail("\($0)") })
        active.receive(.devices([phone]))
        former.receive(.devices([]))
        await fulfillment(of: [committed], timeout: 2)
        XCTAssertEqual(try store.load().selectedPort, second.port)
        XCTAssertEqual(try store.load().current, baseline)
        XCTAssertEqual(try store.selectServer(port: second.port), newSelection)
        XCTAssertEqual(try store.load().selectedPort, second.port)

        gate.leave()
        for operation in [read, mutation] {
            do {
                _ = try await operation.value
                XCTFail("An operation kept using a retired selection")
            } catch { XCTAssertEqual(error as? ADBFileError, .deviceUnavailable) }
        }
        await fulfillment(of: [socketsClosed], timeout: 2)
        let renewed = try ADBFileSystem(deviceID: id, store: store)
        let retry = try await renewed.stat(.root)
        XCTAssertEqual(retry.kind, .directory)

        let returnSelection = try store.selectServer(port: first.port)
        XCTAssertNotEqual(returnSelection, firstSelection)
        let returned = expectation(description: "Returning to the first port creates a new selection")
        let returning = DeviceFolderPublisher(openStore: { store }, port: first.port, selectionID: returnSelection,
                                               verifiedServer: { first.server }, didCommit: { returned.fulfill() }, didFail: { XCTFail("\($0)") })
        returning.receive(.devices([phone]))
        await fulfillment(of: [returned], timeout: 2)
        XCTAssertEqual(try store.load().selectedPort, first.port)
        do {
            _ = try await old.stat(.root)
            XCTFail("Returning to the same port reactivated an obsolete filesystem")
        } catch { XCTAssertEqual(error as? ADBFileError, .deviceUnavailable) }
        former.stop()
        active.stop()
        returning.stop()
        await first.close()
        await second.close()
    }

    @MainActor
    func testStagedReadNeverValidatesOnTheNewEndpointAndAFreshRetryCanReadThere() async throws {
        let parent = "/storage/emulated/0"
        let path = parent + "/sample.bin"
        let flags = "stat_v2,ls_v2"
        let stat = v2("LST2", mode: 0o100444, size: 5)
        let ancestors = ["/storage", "/storage/emulated", parent].map {
            step(request("LST2", $0), v2("LST2", mode: 0o40555))
        }
        let before = ancestors + [step(request("LST2", path), stat)]
        let waiting = expectation(description: "The original fetch has sent RECV to A")
        let gate = DispatchGroup()
        gate.enter()
        var oldBytes = step(request("RECV", path), dataPacket(Data("abcde".utf8)) + donePacket)
        oldBytes.didReceive = { waiting.fulfill() }
        oldBytes.replyAfter = gate
        let first = try ScriptedADBPeer(storageRefresh(withCard: false)
            + storageSync(before + [oldBytes] + before, flags: flags) + [detailedDevices("")])
        let allowedRetry = OSAllocatedUnfairLock(initialState: false)
        var newReport = mountReport(inventory(withCard: false)).steps()
        newReport[1].didReceive = {
            XCTAssertTrue(allowedRetry.withLock { $0 }, "B received an inventory request from the original fetch")
        }
        let newBytes = step(request("RECV", path), dataPacket(Data("vwxyz".utf8)) + donePacket)
        let second = try ScriptedADBPeer(storageRefresh(withCard: false, report: .init(steps: newReport))
            + storageSync(before + [newBytes] + before, flags: flags) + storageRefresh(withCard: false))
        try await second.start()
        let phone = ADBDevice(serial: "storage-phone", state: .device, isUSB: true, transportID: 9)
        try await withStorageBrowser(on: first, seed: { state, deviceID in
            _ = state.migrateToStorageView()
            let volumes = try ADBStorageVolume.parse(Data(self.inventory(withCard: false).utf8))
            let mount = try XCTUnwrap(state.recordVolumes(for: deviceID, mounts: volumes.map { ($0, self.storageDirectory) }).items.first)
            _ = try state.recordContents(of: mount, entries: [.init(name: Data("sample.bin".utf8), metadata: self.storageFile)])
        }) { browser, _, browseStore, deviceStore, id in
            let generation = try deviceStore.selectServer(port: first.port)
            let firstConfirmed = self.expectation(description: "A is confirmed")
            let publisherA = DeviceFolderPublisher(openStore: { deviceStore }, port: first.port, selectionID: generation,
                                                   verifiedServer: { first.server }, didCommit: { firstConfirmed.fulfill() }, didFail: { XCTFail("\($0)") })
            publisherA.receive(.devices([phone]))
            await self.fulfillment(of: [firstConfirmed], timeout: 3)
            let state = try browseStore.load()
            let mount = try XCTUnwrap(state.currentSnapshot(for: AndroidBrowseState.identifier(deviceID: id))?.items.first)
            let file = try XCTUnwrap(state.currentSnapshot(for: mount.id)?.items.first)
            let stage = browseStore.url.deletingLastPathComponent().appendingPathComponent("stage")
            let fetch = Task { try await browser.stageDownload(file.id, version: file.contentVersion, at: stage) { _, _ in } }
            await self.fulfillment(of: [waiting], timeout: 6)
            publisherA.stop()
            let generationB = try deviceStore.selectServer(port: second.port)
            let secondConfirmed = self.expectation(description: "B confirms the original authorized phone")
            let publisherB = DeviceFolderPublisher(openStore: { deviceStore }, port: second.port, selectionID: generationB,
                                                   verifiedServer: { second.server }, didCommit: { secondConfirmed.fulfill() }, didFail: { XCTFail("\($0)") })
            publisherB.receive(.devices([phone]))
            await self.fulfillment(of: [secondConfirmed], timeout: 3)
            gate.leave()
            do {
                _ = try await fetch.value
                XCTFail("The original request returned its stage after switching ports")
            } catch { XCTAssertEqual(error as? ADBFileError, .deviceUnavailable) }
            XCTAssertFalse(FileManager.default.fileExists(atPath: stage.path))
            allowedRetry.withLock { $0 = true }
            let retry = try await browser.stageDownload(file.id, version: file.contentVersion, at: stage) { _, _ in }
            XCTAssertEqual(retry.id, file.id)
            XCTAssertEqual(try Data(contentsOf: stage), Data("vwxyz".utf8))
            publisherB.stop()
        }
        await second.close()
    }

    @MainActor
    func testProviderRetainsOriginalListenerAfterQuitAndRejectsReusedPort() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DeviceFolderStore(url: directory.appendingPathComponent("devices.json"))
        let browseStore = AndroidBrowseStore(url: directory.appendingPathComponent("browse.json"))
        let version = ScriptedADBPeer.Exchange(steps: [host("host:version", response: "OKAY00040029")], disconnect: true)
        let table = ScriptedADBPeer.Exchange(steps: [host("host:list-forward", response: "OKAY0000")], disconnect: true)
        let proofSocketClosed = expectation(description: "The socket authorized by the host has closed")
        let proofSocket = ScriptedADBPeer.Exchange(steps: [], expectClientClose: proofSocketClosed)
        let original = try ScriptedADBPeer([version, table, .init(steps: [host("host:track-devices-l", response: "OKAY" + framed(storageRow))])] + storageRefresh(withCard: false) + [proofSocket])
        try await original.start()
        let port = original.port
        let discover = ADBLocalServerDiscovery(allowedPorts: [port])
        let session = ADBServerSession(verifyServer: { try await discover.selectedServer(port: $0, knownPorts: [port]) }) { _ in
            XCTFail("No start was requested")
        }
        let selected = try store.selectServer(port: port)
        let confirmed = expectation(description: "Tracker on a verified server published the unique phone")
        let publisher = DeviceFolderPublisher(openStore: { store }, port: port, selectionID: selected,
                                               verifiedServer: { session.currentServer(on: port) },
                                               didCommit: { confirmed.fulfill() }, didFail: { XCTFail("\($0)") })
        session.onStateChange = publisher.receive
        session.select(port)
        await fulfillment(of: [confirmed], timeout: 4)
        let phone = try XCTUnwrap(store.load().current.folders.first)
        let listener = try XCTUnwrap(store.load().listenerIdentity)
        let server = try XCTUnwrap(original.server)
        let invalid = await store.confirmsCurrentListener(Data("invalid".utf8), on: server)
        XCTAssertFalse(invalid)
        publisher.stop()
        await session.beginShutdown().value
        let stillLive = try AndroidStorageBrowser(browseStore: browseStore, deviceStore: store)
        let control = try await stillLive.snapshot(for: AndroidBrowseState.identifier(deviceID: phone.id))
        XCTAssertEqual(control.items.map(\.filename), ["Internal Storage"])
        let previousProof = try await ADBHostClient(port: port).withConnection { socket in
            try await socket.connect()
            let clientPort = try XCTUnwrap(socket.loopbackClientPort)
            let proof = try JSONEncoder().encode(ADBListenerVerificationRequest(listener: listener, clientPort: clientPort))
            let confirmed = await store.confirmsCurrentListener(proof, on: server)
            XCTAssertTrue(confirmed)
            return proof
        }
        await fulfillment(of: [proofSocketClosed], timeout: 3)
        let previousConnection = await store.confirmsCurrentListener(previousProof, on: server)
        XCTAssertFalse(previousConnection)
        await original.close()

        let noDeviceRequest = expectation(description: "No ADB service is sent on the replacement connection")
        noDeviceRequest.expectedFulfillmentCount = 3
        let closed = ScriptedADBPeer.Exchange(steps: [], expectClientClose: noDeviceRequest)
        let reused = try ScriptedADBPeer([version, table, closed, closed, closed], port: port)
        try await reused.start()
        let row = "fixture tcp:\(port) tcp:5555\n"
        let origin = try ScriptedADBPeer([version, .init(steps: [host("host:list-forward", response: "OKAY" + framed(row))], disconnect: true)])
        try await origin.start()
        let known: Set<UInt16> = [port, origin.port]
        let currentRows = await ADBLocalServerDiscovery(allowedPorts: known).servers(knownPorts: known)
        XCTAssertEqual(currentRows.map(\.port), [origin.port])
        let browser = try AndroidStorageBrowser(browseStore: browseStore, deviceStore: store)
        do {
            _ = try await browser.snapshot(for: AndroidBrowseState.identifier(deviceID: phone.id))
            XCTFail("The replacement forward supplied Finder storage")
        } catch { XCTAssertEqual(error as? ADBHostError, .unverifiedServer) }

        let reachedHost = expectation(description: "The provider requested a fresh check for the replacement")
        let checkedByHost = DeviceFolderStore(url: store.url) { permission in
            reachedHost.fulfill()
            let request = try JSONDecoder().decode(ADBListenerVerificationRequest.self, from: permission)
            XCTAssertEqual(request.listener, listener)
            XCTAssertNotEqual(request.clientPort, 0)
            guard await store.confirmsCurrentListener(permission, on: server) else { throw ADBHostError.unverifiedServer }
        }
        let assisted = try AndroidStorageBrowser(browseStore: browseStore, deviceStore: checkedByHost)
        do {
            _ = try await assisted.snapshot(for: AndroidBrowseState.identifier(deviceID: phone.id))
            XCTFail("The replacement forward supplied Finder storage after a host check")
        } catch { XCTAssertEqual(error as? ADBHostError, .unverifiedServer) }

        let withoutHost = DeviceFolderStore(url: store.url) { _ in
            throw ADBHostError.listenerVerificationRequiresApp
        }
        let unavailable = try AndroidStorageBrowser(browseStore: browseStore, deviceStore: withoutHost)
        do {
            _ = try await unavailable.snapshot(for: AndroidBrowseState.identifier(deviceID: phone.id))
            XCTFail("An unverifiable port supplied Finder storage without the menu host")
        } catch { XCTAssertEqual(error as? ADBHostError, .listenerVerificationRequiresApp) }
        await fulfillment(of: [noDeviceRequest, reachedHost], timeout: 3)
        await reused.close()
        await origin.close()
    }

    func testStalledFeaturePayloadTimesOutWithoutBlockingAnotherLookup() async throws {
        let featureRequested = expectation(description: "ADB is waiting to finish the feature reply")
        let socketClosed = expectation(description: "The timed-out lookup closes its own connection")
        let lookupFinished = expectation(description: "The stalled lookup returns before the peer is stopped")
        var stalledFeatures = host("host-transport-id:9:features", response: "OKAY0004")
        stalledFeatures.didReceive = { featureRequested.fulfill() }
        let peer = try ScriptedADBPeer([
            .init(steps: [stalledFeatures], expectClientClose: socketClosed),
            features("stat_v2"),
            sync([step(request("LST2", "/"), v2("LST2", mode: 0o40755))])
        ])
        try await peer.start()
        let filesystem = ADBFileSystem(host: ADBHostClient(port: peer.port), transportID: 9)
        let stalled = Task {
            let start = ContinuousClock.now
            defer { lookupFinished.fulfill() }
            do {
                _ = try await filesystem.stat(.root)
                XCTFail("An incomplete feature reply was accepted")
            } catch {
                XCTAssertEqual(error as? ADBHostError, .timedOut)
                let elapsed = start.duration(to: .now)
                XCTAssertGreaterThanOrEqual(elapsed, .seconds(4))
                XCTAssertLessThan(elapsed, .seconds(7))
            }
        }

        await fulfillment(of: [featureRequested], timeout: 2)
        do {
            let metadata = try await filesystem.stat(.root)
            XCTAssertEqual(metadata.kind, .directory)
        } catch {
            XCTFail("The independent lookup failed: \(error)")
        }
        await fulfillment(of: [lookupFinished, socketClosed], timeout: 7)
        await peer.close()
        await stalled.value
    }

    func testSessionMarkerMustStillExistAfterSelectingTheSameSerialAndTransportID() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DeviceFolderStore(url: directory.appendingPathComponent("folders.json"))
        let serial = "reused.local:5555"
        let phone = ADBDevice(serial: serial, state: .device, transportID: 9)
        let row = "\(serial) device transport_id:9\n"
        let nonce = UUID()
        let markerSource = "localfilesystem:/private/tmp/adb-explorer-\(nonce.uuidString)/s"
        let markerDestination = "localabstract:org.adbexplorer.marker.\(nonce.uuidString)"
        let listRequest = "host:list-forward"
        let socketClosed = expectation(description: "Reused transport gets no sync request")
        let peer = try ScriptedADBPeer([
            detailedDevices(row),
            features("ls_v2,stat_v2"),
            sync([step(request("LST2", "/"), v2("LST2", mode: 0o40755))]),
            detailedDevices(row),
            .init(steps: [host(listRequest, response: "OKAY" + framed("\(serial) \(markerSource) \(markerDestination)\n"))]),
            detailedDevices(row),
            features("ls_v2,stat_v2"),
            .init(steps: [host("host:transport-id:9")], expectClientClose: socketClosed),
            detailedDevices(row),
            .init(steps: [host(listRequest, response: "OKAY0000")])
        ])
        try await peer.start()
        var state = DeviceFolderState()
        state.setServerPort(peer.port)
        state.listenerIdentity = try XCTUnwrap(peer.server?.listener.identity)
        state.reconcile([phone], trackingSession: UUID())
        let target = try XCTUnwrap(state.sessionTargets.first)
        let marker = ADBTransportMarker(port: peer.port, transportID: 9, serial: Data(serial.utf8), nonce: nonce)
        state.reserveMarker(marker)
        XCTAssertTrue(state.publishMarker(marker, for: target))
        try store.save(state)
        let id = try XCTUnwrap(state.current.folders.first?.id)

        // The provider opens a fresh store without the menu app or tracker.
        let filesystem = try ADBFileSystem(deviceID: id, store: store)
        let original = try await filesystem.stat(.root)
        XCTAssertEqual(original.kind, .directory)
        do {
            _ = try await filesystem.stat(.root)
            XCTFail("A selected transport reused the old ID and serial without the original marker")
        } catch {
            XCTAssertEqual(error as? ADBFileError, .deviceIdentityUnconfirmed)
        }
        await fulfillment(of: [socketClosed], timeout: 2)
        await peer.close()
    }

    func testRecycledTransportIsRejectedAfterSelectionBeforeAnyPathRequest() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DeviceFolderStore(url: directory.appendingPathComponent("folders.json"))
        let original = ADBDevice(serial: "original-phone", state: .device, isUSB: true, transportID: 9)
        var state = DeviceFolderState()
        state.reconcile([original], trackingSession: UUID())
        let id = try XCTUnwrap(state.current.folders.first?.id)
        let selectedSocketClosed = expectation(description: "The unverified transport receives no path request")
        let peer = try ScriptedADBPeer([
            detailedDevices("original-phone device usb:1-2 transport_id:9\n"),
            features("ls_v2,stat_v2"),
            .init(steps: [host("host:transport-id:9")], expectClientClose: selectedSocketClosed),
            detailedDevices("replacement-phone device usb:1-2 transport_id:9\n")
        ])
        try await peer.start()
        state.setServerPort(peer.port)
        state.listenerIdentity = try XCTUnwrap(peer.server?.listener.identity)
        try store.save(state)

        let filesystem = try ADBFileSystem(deviceID: id, store: store)
        do {
            _ = try await filesystem.list(.root)
            XCTFail("A different phone reused the resolved transport")
        } catch {
            XCTAssertEqual(error as? ADBFileError, .deviceUnavailable)
        }
        await fulfillment(of: [selectedSocketClosed], timeout: 2)
        await peer.close()
    }

    func testModernListPreservesLargeMetadataAndExactNames() async throws {
        let directory = try AndroidPath.root.appending(Data("storage".utf8)).appending(Data("café; $x".utf8))
        let name = Data([0x27, 0x20, 0xff, 0x0a])
        let size: UInt64 = 5_000_000_005
        let entries = v2("DNT2", mode: 0o100644, size: size, time: -20, name: name)
            + v2("DNT2", mode: 0o120777, name: Data("loop".utf8))
            + v2("DNT2", error: 13, name: Data("restricted".utf8))
            + v2("DONE", name: Data())
        let peer = try ScriptedADBPeer([
            features("ls_v2,stat_v2"),
            sync([
                step(request("LST2", "/storage"), v2("LST2", mode: 0o40711)),
                step(request("LST2", "/storage/café; $x"), v2("LST2", mode: 0o40755)),
                step(request("LIS2", "/storage/café; $x"), Data(entries.prefix(6)), Data(entries.dropFirst(6)))
            ]),
            features("ls_v2,stat_v2"),
            sync([
                step(request("LST2", "/storage"), v2("LST2", mode: 0o40711)),
                step(request("LST2", "/storage/café; $x"), v2("LST2", mode: 0o40755)),
                step(request("LST2", Data("/storage/café; $x/".utf8) + name), v2("LST2", mode: 0o100644, size: size, time: -20))
            ])
        ])
        try await peer.start()
        let fs = ADBFileSystem(host: ADBHostClient(port: peer.port), transportID: 9)
        let result = try await fs.list(directory)
        XCTAssertEqual(result.map(\.name), [name, Data("loop".utf8), Data("restricted".utf8)])
        XCTAssertEqual(result.map(\.metadata.kind), [.regularFile, .symbolicLink, .unknown])
        XCTAssertEqual(result[0].metadata.size, size)
        XCTAssertEqual(result[0].metadata.modificationTime, -20)
        let lookup = try await fs.stat(directory.appending(name))
        XCTAssertEqual(lookup, result[0].metadata)
        await peer.close()
    }

    func testLegacyListingOmitsTruncatedSizeAndKeepsTimestamp() async throws {
        let reply = v1("DENT", mode: 0o100644, size: 5, time: 4_000_000_000, name: Data("old image.png".utf8))
            + v1("DONE", name: Data())
        let peer = try ScriptedADBPeer([
            features(""), sync([
                step(request("STAT", "/"), v1("STAT", mode: 0o40755)),
                step(request("LIST", "/"), reply)
            ])
        ])
        try await peer.start()
        let result = try await ADBFileSystem(host: ADBHostClient(port: peer.port), transportID: 9).list(.root)
        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result[0].metadata.modificationTime, 4_000_000_000)
        XCTAssertNil(result[0].metadata.size)
        await peer.close()
    }

    func testEmptyListingChecksPermissionWithQuotedPath() async throws {
        let path = try AndroidPath.root.appending(Data("x' ; $a".utf8))
        let command = "shell:if ls -a -- '/x'\\'' ; $a' >/dev/null 2>&1; then printf R; else printf D; fi"
        let empty = [
            features("ls_v2,stat_v2"),
            sync([
                step(request("LST2", "/x' ; $a"), v2("LST2", mode: 0o40700)),
                step(request("LIS2", "/x' ; $a"), v2("DONE", name: Data()))
            ])
        ]
        let peer = try ScriptedADBPeer(empty + [
            .init(steps: [host("host:transport-id:9"), host(command, response: "OKAYR")])
        ] + empty + [
            .init(steps: [host("host:transport-id:9"), host(command, response: "OKAYD")])
        ])
        try await peer.start()
        let fs = ADBFileSystem(host: ADBHostClient(port: peer.port), transportID: 9)
        let result = try await fs.list(path)
        XCTAssertTrue(result.isEmpty)
        do {
            _ = try await fs.list(path)
            XCTFail("Denied directory was presented as empty")
        } catch {
            XCTAssertEqual(error as? ADBFileError, .noPermission)
        }
        await peer.close()
    }

    func testLinkIsNotTraversedAndStatPreservesPermissionError() async throws {
        let link = try AndroidPath.root.appending(Data("loop".utf8))
        let denied = try AndroidPath.root.appending(Data("denied".utf8))
        let peer = try ScriptedADBPeer([
            features("stat_v2"),
            sync([step(request("LST2", "/loop"), v2("LST2", mode: 0o120777))]),
            features("stat_v2"),
            sync([step(request("LST2", "/denied"), v2("LST2", error: 13))])
        ])
        try await peer.start()
        let fs = ADBFileSystem(host: ADBHostClient(port: peer.port), transportID: 9)
        do {
            _ = try await fs.list(link.appending(Data("child".utf8)))
            XCTFail("A symbolic link was traversed")
        } catch {
            XCTAssertEqual(error as? ADBFileError, .notDirectory)
        }
        do {
            _ = try await fs.stat(denied)
            XCTFail("Permission error was ignored")
        } catch {
            XCTAssertEqual(error as? ADBFileError, .noPermission)
        }
        await peer.close()
    }

    func testReceiveStreamsFragmentedPacketsAndVerifiesMetadata() async throws {
        let payload = Data([0x00, 0xfe, 0x19, 0x81, 0xff])
        let metadata = v2("LST2", mode: 0o100644, size: 5, time: 42)
        let response = dataPacket(payload.prefix(2)) + dataPacket(payload.dropFirst(2)) + donePacket
        let progress = Progress(totalUnitCount: 5)
        let peer = try ScriptedADBPeer([features("stat_v2"), sync([
            step(request("LST2", "/file"), metadata),
            step(request("RECV", "/file"), response.prefix(3), response[3..<9], response.dropFirst(9)),
            step(request("LST2", "/file"), metadata)
        ])])
        try await withDownloadFile(on: peer) { fs, path, file, url in
            let result = try await fs.receive(path, to: file, progress: { received, total in
                XCTAssertEqual(total, 5)
                progress.completedUnitCount = Int64(received)
            })
            XCTAssertEqual(try Data(contentsOf: url), payload)
            XCTAssertEqual(result.modificationTime, 42)
            XCTAssertEqual(progress.completedUnitCount, 5)
        }
    }

    func testReceiveAcceptsEmptyFilesAndChecksLegacySizeWithoutReportingAnExactTotal() async throws {
        let empty = v2("LST2", mode: 0o100644)
        let legacyEmpty = v1("STAT", mode: 0o100644)
        let legacy = v1("STAT", mode: 0o100644, size: 6)
        let payload = Data("legacy".utf8)
        let peer = try ScriptedADBPeer([
            features("stat_v2"), sync([
                step(request("LST2", "/file"), empty), step(request("RECV", "/file"), donePacket),
                step(request("LST2", "/file"), empty)
            ]),
            features(""), sync([
                step(request("STAT", "/file"), legacyEmpty), step(request("RECV", "/file"), donePacket),
                step(request("STAT", "/file"), legacyEmpty)
            ]),
            features(""), sync([
                step(request("STAT", "/file"), legacy), step(request("RECV", "/file"), dataPacket(payload.prefix(1)) + donePacket)
            ]),
            features(""), sync([
                step(request("STAT", "/file"), legacy), step(request("RECV", "/file"), dataPacket(payload) + donePacket),
                step(request("STAT", "/file"), legacy)
            ])
        ])
        try await withDownloadFile(on: peer) { fs, path, file, url in
            let empty = try await fs.receive(path, to: file)
            XCTAssertEqual(empty.size, 0)
            XCTAssertTrue(try Data(contentsOf: url).isEmpty)
            let emptyLegacy = try await fs.receive(path, to: file)
            XCTAssertNil(emptyLegacy.size)
            XCTAssertTrue(try Data(contentsOf: url).isEmpty)
            do {
                _ = try await fs.receive(path, to: file)
                XCTFail("A short legacy transfer with DONE was accepted")
            } catch {
                XCTAssertEqual(error as? ADBFileError, .contentsChanged)
            }
            try file.truncate(atOffset: 0)
            try file.seek(toOffset: 0)
            let legacy = try await fs.receive(path, to: file, progress: { _, total in XCTAssertNil(total) })
            XCTAssertNil(legacy.size)
            XCTAssertEqual(try Data(contentsOf: url), payload)
        }
    }

    func testLegacySizeChecksTheLowWordOfALargeTransfer() {
        let size = UInt64(UInt32.max) + 4
        let legacy = ADBReceiveLength.lowWord(3)
        XCTAssertNil(legacy.exactSize)
        XCTAssertTrue(legacy.matches(size))
        XCTAssertTrue(legacy.agrees(with: .exact(size)))
        XCTAssertFalse(legacy.matches(size - 1))
        XCTAssertFalse(ADBReceiveLength.exact(size).matches(3))
    }

    func testContentVersionAgreesAcrossListingAndFetchForEverySyncFeaturePair() async throws {
        let payload = Data("abc".utf8)
        let name = Data("file".utf8)
        for (flags, modernStat, modernList) in [
            ("", false, false), ("stat_v2", true, false), ("ls_v2", false, true), ("stat_v2,ls_v2", true, true)
        ] {
            let root = modernStat ? v2("LST2", mode: 0o40755) : v1("STAT", mode: 0o40755)
            let stat = modernStat ? "LST2" : "STAT"
            let list = modernList ? "LIS2" : "LIST"
            // The same negative timestamp is sign-extended only in modern replies.
            let unchanged = modernStat ? v2(stat, mode: 0o100644, size: 3, time: -20)
                : v1(stat, mode: 0o100644, size: 3, time: 4_294_967_276)
            let changed = modernStat ? v2(stat, mode: 0o100644, size: 3, time: 42)
                : v1(stat, mode: 0o100644, size: 3, time: 42)
            let entries = modernList ? v2("DNT2", mode: 0o100644, size: 3, time: -20, name: name) + v2("DONE", name: Data())
                : v1("DENT", mode: 0o100644, size: 3, time: 4_294_967_276, name: name) + v1("DONE", name: Data())
            let listing = sync([step(request(stat, "/"), root), step(request(list, "/"), entries)])
            let download = sync([
                step(request(stat, "/file"), unchanged), step(request("RECV", "/file"), dataPacket(payload) + donePacket),
                step(request(stat, "/file"), unchanged)
            ])
            let obsolete = expectation(description: "Obsolete version closes without RECV (\(flags))")
            let peer = try ScriptedADBPeer([
                features(flags), listing, features(flags), download, features(flags), download, features(flags), listing,
                features(flags), sync([step(request(stat, "/file"), changed)], expectClientClose: obsolete)
            ])
            try await withDownloadFile(on: peer) { fs, path, file, url in
                let entries = try await fs.list(.root)
                let listed = try XCTUnwrap(entries.first?.metadata)
                let persisted = try JSONDecoder().decode(ADBFileMetadata.self, from: JSONEncoder().encode(listed))
                XCTAssertEqual(listed.size, modernList ? 3 : nil, flags)
                let explicit = try await fs.receive(path, to: file, version: persisted.contentVersion)
                XCTAssertEqual(explicit.size, modernStat ? 3 : nil, flags)
                XCTAssertEqual(explicit.contentVersion, listed.contentVersion, flags)
                XCTAssertEqual(try Data(contentsOf: url), payload, flags)
                try file.truncate(atOffset: 0)
                try file.seek(toOffset: 0)
                let latest = try await fs.receive(path, to: file)
                let refreshed = try await fs.list(.root)
                XCTAssertEqual(try Data(contentsOf: url), payload, flags)
                XCTAssertEqual(latest.contentVersion, listed.contentVersion, flags)
                XCTAssertEqual(refreshed.first?.metadata.contentVersion, listed.contentVersion, flags)
                do {
                    _ = try await fs.receive(path, to: file, version: listed.contentVersion)
                    XCTFail("The explicit version was accepted after modification (\(flags))")
                } catch {
                    XCTAssertEqual(error as? ADBFileError, .contentsChanged, flags)
                }
                await fulfillment(of: [obsolete], timeout: 2)
            }
        }
    }

    func testStorageInventoryExportsCurrentSharedAndMountedSDPathsOnce() async throws {
        let report = """
        10
        Disks:
          DiskInfo{disk:179,64}:
            flags=SD|ADOPTABLE size=1 label=SD sysPath=/devices/platform
          DiskInfo{disk:8,0}:
            flags=USB size=1 label=USB sysPath=/devices/platform
        Volumes:
        Size:7
          VolumeInfo{emulated;0}:
            type=EMULATED diskId=null mountFlags=PRIMARY mountUserId=0 state=MOUNTED
            path=/storage/emulated internalPath=/data/media
          VolumeInfo{emulated:179,65;10}:
            type=EMULATED diskId=disk:179,64 mountFlags=PRIMARY|VISIBLE_FOR_WRITE mountUserId=10 state=MOUNTED
            path=/storage/emulated internalPath=/mnt/expand/id/media
          VolumeInfo{public:179,66}:
            type=PUBLIC diskId=disk:179,64 mountUserId=10 state=MOUNTED_READ_ONLY
            fsType=vfat fsUuid=1234-ABCD fsLabel=Label with spaces path=/proc
            path=/storage/1234-ABCD internalPath=/mnt/media_rw/1234-ABCD
          VolumeInfo{public:179,66}:
            type=PUBLIC diskId=disk:179,64 mountUserId=10 state=MOUNTED_READ_ONLY
            fsType=vfat fsUuid=1234-ABCD fsLabel=Duplicate
            path=/storage/1234-ABCD internalPath=/mnt/media_rw/1234-ABCD
          VolumeInfo{public:179,66-alias}:
            type=PUBLIC diskId=disk:179,64 mountUserId=10 state=MOUNTED
            fsType=vfat fsUuid=1234-ABCD fsLabel=Alias
            path=/sdcard internalPath=/mnt/media_rw/1234-ABCD
          VolumeInfo{public:179,67}:
            type=PUBLIC diskId=disk:179,64 mountUserId=10 state=UNMOUNTED
            fsType=vfat fsUuid=9876-ABCD fsLabel=Detached
            path=/storage/9876-ABCD internalPath=/mnt/media_rw/9876-ABCD
          VolumeInfo{public:8,1}:
            type=PUBLIC diskId=disk:8,0 mountUserId=10 state=MOUNTED
            fsType=vfat fsUuid=ABCD-1234 fsLabel=Thumb
            path=/storage/ABCD-1234 internalPath=/mnt/media_rw/ABCD-1234
        Records:
        """
        let peer = try ScriptedADBPeer([features("shell_v2"), mountReport(report)])
        try await peer.start()
        let fs = ADBFileSystem(host: ADBHostClient(port: peer.port), transportID: 9)
        let mounted = try await fs.storageVolumes()
        XCTAssertEqual(mounted.map(\.name), ["Internal Storage", "SD Card (1234-ABCD)"])
        XCTAssertEqual(mounted.map { $0.path.bytes }, [Data("/storage/emulated/10".utf8), Data("/storage/1234-ABCD".utf8)])
        XCTAssertEqual(mounted.map(\.isReadOnly), [false, true])
        await peer.close()
    }

    func testLegacyGlobalPrimaryUsesOnlyForegroundUsersListableDirectory() async throws {
        let inventory = """
        10
        Disks:
        Volumes:
          VolumeInfo{emulated}:
            type=EMULATED mountFlags=PRIMARY|VISIBLE mountUserId=-1 state=MOUNTED
            path=/storage/emulated
          VolumeInfo{emulated;0}:
            type=EMULATED mountFlags=PRIMARY mountUserId=0 state=MOUNTED
            path=/storage/emulated
        Records:
        """
        let path = Data("/storage/emulated/10".utf8)
        let dot = v2("DNT2", mode: 0o40555, name: Data(".".utf8)) + v2("DONE", name: Data())
        let mount = [detailedDevices(storageRow), features("shell_v2"), mountReport(inventory), detailedDevices(storageRow)]
        let ancestors = ["/storage", "/storage/emulated"]
        let peer = try ScriptedADBPeer(mount + storageListing(path: path, ancestors: ancestors, reply: dot)
            + mount + storageListing(path: path, ancestors: ancestors, reply: v2("DONE", name: Data()), shellReply: "D"))
        try await withStorageBrowser(on: peer, seed: { _, _ in }) { browser, _, _, _, device in
            let root = AndroidBrowseState.identifier(deviceID: device)
            let mounted = try await browser.snapshot(for: root)
            XCTAssertEqual(mounted.items.map { $0.path.bytes }, [path])
            let denied = try await browser.snapshot(for: root)
            XCTAssertTrue(denied.items.isEmpty)
        }
    }

    func testLegacyShellProvesForegroundUserAndPreservesMountsAfterIncompleteDiscovery() async throws {
        let mounts = """
        Disks:
        Volumes:
          VolumeInfo{emulated}:
            type=EMULATED mountFlags=PRIMARY|VISIBLE mountUserId=-1 state=MOUNTED
            path=/storage/emulated
        Records:
        """
        let users = """
        ACCESSIBILITY MANAGER (dumpsys accessibility)
        User state[attributes:{id=0, currentUser=false, accessibilityEnabled=false}]
        User state[attributes:{id=10, currentUser=true, accessibilityEnabled=false}]
        """
        let complete = try legacyInventoryOutput(users: users, mounts: mounts)
        XCTAssertTrue(complete.starts(with: Data("10\r\nDisks:".utf8)))
        XCTAssertEqual(complete.last, 0)
        let unknown = try legacyInventoryOutput(users: "Permission denied", mounts: mounts)
        XCTAssertTrue(unknown.isEmpty)
        let ambiguous = try legacyInventoryOutput(users: users + "\nUser state[attributes:{id=0, currentUser=true, x}]", mounts: mounts)
        XCTAssertTrue(ambiguous.isEmpty)

        func inventoryExchange(_ output: Data) -> [ScriptedADBPeer.Exchange] {
            let command = "shell:" + ADBStorageVolume.inventoryCommand + #" && printf '\000'"#
            let shell = ScriptedADBPeer.Exchange(steps: [
                host("host:transport-id:9"), step(host(command).request, Data("OKAY".utf8), output)
            ], disconnect: true)
            return [detailedDevices(storageRow), features(""), shell, detailedDevices(storageRow)]
        }
        let path = Data("/storage/emulated/10".utf8)
        let listing = storageListing(path: path, ancestors: ["/storage", "/storage/emulated"],
                                     reply: v1("DENT", mode: 0o40555, name: Data(".".utf8)) + v1("DONE", name: Data()), flags: "")
        let peer = try ScriptedADBPeer(inventoryExchange(complete) + listing + inventoryExchange(unknown)
                                       + inventoryExchange(complete.dropLast()))
        try await withStorageBrowser(on: peer, seed: { _, _ in }) { browser, _, store, _, device in
            let root = AndroidBrowseState.identifier(deviceID: device)
            let visible = try await browser.snapshot(for: root)
            XCTAssertEqual(visible.items.map { $0.path.bytes }, [path])
            let mount = try XCTUnwrap(visible.items.first)
            for _ in 0..<2 {
                do {
                    _ = try await browser.snapshot(for: root)
                    XCTFail("Unconfirmed storage discovery succeeded")
                } catch { XCTAssertEqual(error as? ADBFileError, .storageInventoryUnavailable) }
                XCTAssertEqual(try store.load().item(for: mount.id), mount)
            }
        }
    }

    func testInventoryCommandOmitsLargeMountHistoryAndPreservesDumpFailure() throws {
        let user = "User state[attributes:{id=0, currentUser=true, accessibilityEnabled=false}]"
        let inventory = "Disks:\nVolumes:\n  VolumeInfo{emulated;0}:\nRecords:"
        let history = String(repeating: "Mount diagnostic entry\n", count: 20_000)
        let report = "StorageVolumes:\nSize:1\n" + inventory + "\n" + history
        let expected = Data(("0\n" + inventory + "\n").replacingOccurrences(of: "\n", with: "\r\n").utf8)

        XCTAssertEqual(try legacyInventoryOutput(users: user, mounts: report), expected + Data([0]))
        XCTAssertEqual(try legacyInventoryOutput(users: user, mounts: report, mountStatus: 1), expected)
    }

    private func legacyInventoryOutput(users: String, mounts: String, mountStatus: Int = 0) throws -> Data {
        // Exercise the actual shell extraction using the Android 6 service
        // output. The peer returns the resulting bytes with PTY line endings.
        let report = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data((mounts + "\n").utf8).write(to: report)
        defer { try? FileManager.default.removeItem(at: report) }
        let services = #"""
        users=$1
        mounts=$2
        mount_status=$3
        am() { printf 'Error: unknown command\n'; }
        dumpsys() {
            case "$1" in
                accessibility) printf '%s\n' "$users" ;;
                mount) cat "$mounts" && return "$mount_status" ;;
                *) return 1 ;;
            esac
        }
        """#
        let shell = Process()
        let pipe = Pipe()
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        shell.arguments = ["-c", services + "\n" + ADBStorageVolume.inventoryCommand + #" && printf '\000'"#,
                           "test", users, report.path, String(mountStatus)]
        shell.standardOutput = pipe
        try shell.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        shell.waitUntilExit()
        let pty = String(decoding: output, as: UTF8.self).replacingOccurrences(of: "\n", with: "\r\n")
        return Data(pty.utf8)
    }

    func testNominalSizeOptInRequiresDoneAndRetainsStrictDefault() async throws {
        let payload = Data("actual bytes".utf8)
        for (directory, nominal, modern) in [("proc", UInt32(0), true), ("sys", 4096, true), ("proc", 0, false)] {
            let path = try AndroidPath.root.appending(Data(directory.utf8)).appending(Data("file".utf8))
            let flags = modern ? "stat_v2" : ""
            let verb = modern ? "LST2" : "STAT"
            let parent = modern ? v2(verb, mode: 0o40555) : v1(verb, mode: 0o40555)
            let fileStat = modern ? v2(verb, mode: 0o100444, size: UInt64(nominal)) : v1(verb, mode: 0o100444, size: nominal)
            let stat = [step(request(verb, "/\(directory)"), parent), step(request(verb, path.bytes), fileStat)]
            let data = step(request("RECV", path.bytes), dataPacket(payload) + donePacket)
            let peer = try ScriptedADBPeer([
                features(flags), sync(stat + [data]),
                features(flags), sync(stat + [data] + stat),
                features(flags), sync(stat + [step(request("RECV", path.bytes), dataPacket(payload))], disconnect: true)
            ])
            try await withDownloadFile(on: peer) { fs, _, file, url in
                do {
                    _ = try await fs.receive(path, to: file)
                    XCTFail("Strict receive accepted a mismatch")
                } catch {
                    XCTAssertEqual(error as? ADBFileError, .contentsChanged)
                }
                try file.truncate(atOffset: 0)
                try file.seek(toOffset: 0)
                let progress = Progress(totalUnitCount: Int64(payload.count))
                let metadata = try await fs.receive(path, to: file, allowNominalSize: true, progress: { received, total in
                    XCTAssertNil(total)
                    progress.completedUnitCount = Int64(received)
                })
                XCTAssertEqual(metadata.size, modern ? UInt64(nominal) : nil)
                XCTAssertEqual(progress.completedUnitCount, Int64(payload.count))
                XCTAssertEqual(try Data(contentsOf: url), payload)
                try file.truncate(atOffset: 0)
                try file.seek(toOffset: 0)
                do {
                    _ = try await fs.receive(path, to: file, allowNominalSize: true)
                    XCTFail("Nominal receive completed without DONE")
                } catch {
                    XCTAssertEqual(error as? ADBHostError, .disconnected)
                }
            }
        }
    }

    func testReceiveFailsOnUnexpectedEOFAfterWritingBytes() async throws {
        let metadata = v2("LST2", mode: 0o100644, size: 6)
        let payload = Data("abc".utf8)
        let peer = try ScriptedADBPeer([
            features("stat_v2"), sync([
                step(request("LST2", "/file"), metadata), step(request("RECV", "/file"), dataPacket(payload), Data("DO".utf8))
            ], disconnect: true)
        ])
        try await withDownloadFile(on: peer) { fs, path, file, url in
            do {
                _ = try await fs.receive(path, to: file)
                XCTFail("Unexpected EOF returned a complete result")
            } catch {
                XCTAssertEqual(error as? ADBHostError, .disconnected)
            }
            XCTAssertEqual(try Data(contentsOf: url), payload)
        }
    }

    func testReceiveLimitRejectsKnownOversizeAndStopsLegacyStreamAtLastCompleteChunk() async throws {
        let payload = Data("abc".utf8)
        let limit = UInt64(payload.count)
        let oversize = expectation(description: "Known oversized file is not requested")
        let legacyClosed = expectation(description: "Legacy stream closes when the next frame exceeds the ceiling")
        let legacyPacket = dataPacket(payload) + dataPacket(Data("de".utf8))
        let peer = try ScriptedADBPeer([
            features("stat_v2"), sync([
                step(request("LST2", "/file"), v2("LST2", mode: 0o100644, size: limit + 1))
            ], expectClientClose: oversize),
            features(""), sync([
                step(request("STAT", "/file"), v1("STAT", mode: 0o100644, size: 5)),
                step(request("RECV", "/file"), legacyPacket)
            ], expectClientClose: legacyClosed),
            features("stat_v2"), sync([
                step(request("LST2", "/"), v2("LST2", mode: 0o40755))
            ])
        ])
        try await withDownloadFile(on: peer) { fs, path, file, url in
            for expected in [Data(), payload] {
                do {
                    _ = try await fs.receive(path, to: file, version: nil, observedMetadata: nil, maximumBytes: limit) { _, _ in }
                    XCTFail("An oversized original completed")
                } catch {
                    XCTAssertEqual(error as? ADBFileError, .receiveLimitExceeded)
                }
                XCTAssertEqual(try Data(contentsOf: url), expected)
            }
            await fulfillment(of: [oversize, legacyClosed], timeout: 2)
            let metadata = try await fs.stat(.root)
            XCTAssertEqual(metadata.kind, .directory)
        }
    }

    func testReceiveCancellationClosesOnlyItsSocketAndKeepsBrowsingResponsive() async throws {
        let written = expectation(description: "One download chunk written")
        let closed = expectation(description: "Cancelled download connection closed")
        let payload = Data("abc".utf8)
        let metadata = v2("LST2", mode: 0o100644, size: 6)
        let peer = try ScriptedADBPeer([
            features("ls_v2,stat_v2"), sync([
                step(request("LST2", "/file"), metadata), step(request("RECV", "/file"), dataPacket(payload))
            ], expectClientClose: closed),
            features("ls_v2,stat_v2"), sync([
                step(request("LST2", "/"), v2("LST2", mode: 0o40755)),
                step(request("LIS2", "/"), v2("DNT2", mode: 0o40755, name: Data("folder".utf8)) + v2("DONE", name: Data()))
            ])
        ])
        try await withDownloadFile(on: peer) { fs, path, file, url in
            let download = Task {
                try await fs.receive(path, to: file, progress: { received, _ in
                    if received == 3 { written.fulfill() }
                })
            }
            defer { download.cancel() }
            await fulfillment(of: [written], timeout: 2)
            let listing = try await fs.list(.root)
            XCTAssertEqual(listing.map(\.name), [Data("folder".utf8)])
            download.cancel()
            do {
                _ = try await download.value
                XCTFail("A cancelled download returned a complete result")
            } catch {
                XCTAssertTrue(error is CancellationError)
            }
            await fulfillment(of: [closed], timeout: 2)
            XCTAssertEqual(try Data(contentsOf: url), payload)
        }
    }

    func testReceiveRejectsUnsupportedOrChangedContents() async throws {
        let payload = Data("abc".utf8)
        let metadata = v2("LST2", mode: 0o100644, size: 3)
        let symlink = expectation(description: "No bytes requested for symlink")
        let wrongVersion = expectation(description: "No bytes requested for a mismatching version")
        let peer = try ScriptedADBPeer([
            features("stat_v2"), sync([
                step(request("LST2", "/file"), v2("LST2", mode: 0o120777))
            ], expectClientClose: symlink),
            features("stat_v2"), sync([
                step(request("LST2", "/file"), metadata)
            ], expectClientClose: wrongVersion),
            features("stat_v2"), sync([
                step(request("LST2", "/file"), metadata), step(request("RECV", "/file"), donePacket)
            ]),
            features("stat_v2"), sync([
                step(request("LST2", "/file"), metadata), step(request("RECV", "/file"), dataPacket(payload) + donePacket),
                step(request("LST2", "/file"), v2("LST2", mode: 0o100644, size: 3, time: 10))
            ])
        ])
        try await withDownloadFile(on: peer) { fs, path, file, url in
            let cases: [(ADBFileError, Data?)] = [
                (.notRegularFile, nil), (.contentsChanged, Data("wrong-version".utf8)),
                (.contentsChanged, nil), (.contentsChanged, nil)
            ]
            for (index, testCase) in cases.enumerated() {
                do {
                    _ = try await fs.receive(path, to: file, version: testCase.1)
                    XCTFail("Invalid contents were accepted for scenario \(index)")
                } catch {
                    XCTAssertEqual(error as? ADBFileError, testCase.0)
                }
            }
            await fulfillment(of: [symlink, wrongVersion], timeout: 2)
            XCTAssertEqual(try Data(contentsOf: url), payload)
        }
    }

    func testStorageBrowserRetiresTheOldTreeAndWorkingSetAcrossRelaunch() async throws {
        let sys = try AndroidPath.root.appending(Data("sys".utf8))
        let rootEntries = [
            ADBDirectoryEntry(name: Data("sys".utf8), metadata: storageDirectory),
            ADBDirectoryEntry(name: Data("storage".utf8), metadata: storageDirectory),
            ADBDirectoryEntry(name: Data("sdcard".utf8), metadata: storageLink)
        ]
        var oldRootAnchor: UUID?
        let peer = try ScriptedADBPeer(storageRefresh(withCard: false) + storageRefresh(withCard: false))
        try await withStorageBrowser(on: peer, seed: { state, device in
            oldRootAnchor = try state.record(deviceID: device, path: .root, entries: rootEntries).anchor
            _ = try state.record(deviceID: device, path: sys, entries: [
                ADBDirectoryEntry(name: Data("version".utf8), metadata: self.storageFile)
            ])
            _ = state.recordWorkingSet(on: [device])
        }) { browser, old, browseStore, deviceStore, device in
            let rootID = AndroidBrowseState.identifier(deviceID: device)
            let oldWorking = try XCTUnwrap(old.currentWorkingSetAnchor)
            let oldDirectory = AndroidBrowseState.identifier(deviceID: device, path: sys)
            let oldFile = AndroidBrowseState.identifier(deviceID: device, path: try sys.appending(Data("version".utf8)))
            let alias = AndroidBrowseState.identifier(deviceID: device, path: try .root.appending(Data("sdcard".utf8)))
            await assertNotFound { try await browser.snapshot(for: oldDirectory) }
            await assertNotFound { try await browser.item(for: alias) }
            await assertNotFound {
                try await browser.download(oldFile, version: nil, to: .nullDevice) { _, _ in }
            }
            let rootChanges = try await browser.changes(for: rootID, from: XCTUnwrap(oldRootAnchor))
            let current = try XCTUnwrap(rootChanges).updated
            XCTAssertEqual(current.map(\.filename), ["Internal Storage"])
            XCTAssertEqual(current.first?.parentID, rootID)
            XCTAssertTrue(Set([oldDirectory, alias]).isSubset(of: Set(try XCTUnwrap(rootChanges).removed)))
            let relaunch = try AndroidStorageBrowser(browseStore: browseStore, deviceStore: deviceStore)
            await assertNotFound { try await relaunch.item(for: oldFile) }
            let (_, working, changes) = try await relaunch.refreshWorkingSet(from: oldWorking)
            XCTAssertEqual(working.items.map(\.id), current.map(\.id))
            let removed = try XCTUnwrap(changes).removed
            XCTAssertTrue(Set([oldDirectory, oldFile, alias]).isSubset(of: Set(removed)))
            XCTAssertEqual(changes?.updated.map(\.id), current.map(\.id))
        }
    }

    func testStorageBrowserRetiresRemovedCardsAndNewlyDeniedBranches() async throws {
        let internalPath = "/storage/emulated/0"
        let rawName = Data([0x64, 0x27, 0x20, 0xff])
        let rawPath = Data("\(internalPath)/".utf8) + rawName
        let rootListing = v2("DNT2", mode: 0o40555, name: Data("locked".utf8))
            + v2("DNT2", mode: 0o40555, name: Data("empty".utf8))
            + v2("DNT2", mode: 0o40555, name: rawName)
            + v2("DNT2", mode: 0o120777, name: Data("outside".utf8)) + v2("DONE", name: Data())
        let quotedRaw = Data("shell:if ls -a -- '\(internalPath)/d'\\'' ".utf8) + Data([0xff])
            + Data("' >/dev/null 2>&1; then printf R; else printf D; fi".utf8)
        let peer = try ScriptedADBPeer(storageRefresh(withCard: true) + storageRefresh(withCard: false)
            + storageRefresh(withCard: false) + storageRefresh(withCard: false)
            + storageListing(path: Data("\(internalPath)/locked".utf8), ancestors: ["/storage", "/storage/emulated", internalPath],
                             reply: v2("DONE", name: Data()), shellReply: "D")
            + storageRefresh(withCard: false)
            + storageListing(path: Data(internalPath.utf8), ancestors: ["/storage", "/storage/emulated"], reply: rootListing)
            + storageListing(path: Data("\(internalPath)/locked".utf8), ancestors: ["/storage", "/storage/emulated", internalPath],
                             reply: v2("DONE", name: Data()), shellReply: "D")
            + storageListing(path: Data("\(internalPath)/empty".utf8), ancestors: ["/storage", "/storage/emulated", internalPath],
                             reply: v2("DONE", name: Data()), shellReply: "R")
            + storageListing(path: rawPath, ancestors: ["/storage", "/storage/emulated", internalPath], reply: v2("DONE", name: Data()))
            + [storageProbe(command: quotedRaw, reply: "R"), detailedDevices(storageRow)]
            + [detailedDevices("")])
        try await withStorageBrowser(on: peer, seed: { state, device in
            _ = state.migrateToStorageView()
            let volumes = try ADBStorageVolume.parse(Data(self.inventory(withCard: true).utf8))
            let mounts = state.recordVolumes(for: device, mounts: volumes.map { ($0, self.storageDirectory) })
            let primary = try XCTUnwrap(mounts.items.first)
            let card = try XCTUnwrap(mounts.items.last)
            let initial = try state.recordContents(of: primary, entries: [
                ADBDirectoryEntry(name: Data("locked".utf8), metadata: self.storageDirectory),
                ADBDirectoryEntry(name: Data("outside".utf8), metadata: self.storageLink)
            ])
            let locked = try XCTUnwrap(initial.items.first { $0.filename == "locked" })
            _ = try state.recordContents(of: locked, entries: [ADBDirectoryEntry(name: Data("child".utf8), metadata: self.storageFile)])
            _ = try state.recordContents(of: card, entries: [ADBDirectoryEntry(name: Data("child".utf8), metadata: self.storageFile)])
            _ = state.recordWorkingSet(on: [device])
        }) { browser, old, browseStore, _, device in
            let deviceRoot = AndroidBrowseState.identifier(deviceID: device)
            let before = try await browser.snapshot(for: deviceRoot)
            XCTAssertEqual(before.items.map(\.filename), ["Internal Storage", "SD Card (1234-ABCD)"])
            let primary = try XCTUnwrap(before.items.first)
            let card = try XCTUnwrap(before.items.last)
            let stale = AndroidBrowseState.identifier(in: card, path: try card.path.appending(Data("child".utf8)))
            await assertNotFound { try await browser.item(for: stale) }
            await assertNotFound { try await browser.snapshot(for: card.id) }
            let link = AndroidBrowseState.identifier(in: primary, path: try primary.path.appending(Data("outside".utf8)))
            do {
                _ = try await browser.download(link, version: nil, to: .nullDevice) { _, _ in }
                XCTFail("A link was followed")
            } catch {
                XCTAssertEqual(error as? ADBFileError, .notRegularFile)
            }
            let locked = try primary.path.appending(Data("locked".utf8))
            let lockedChild = AndroidBrowseState.identifier(in: primary, path: try locked.appending(Data("child".utf8)))
            XCTAssertNotNil(old.item(for: lockedChild))
            await assertNotFound { try await browser.item(for: lockedChild) }
            let directory = try await browser.snapshot(for: primary.id)
            XCTAssertEqual(Set(directory.items.map(\.filename).filter { !$0.hasPrefix("Android item [") }), ["empty", "outside"])
            XCTAssertNotNil(directory.items.first { $0.path.bytes == rawPath })
            await assertNotFound { try await browser.item(for: lockedChild) }
            do {
                _ = try await browser.snapshot(for: deviceRoot)
                XCTFail("A failed connection was presented as empty storage")
            } catch {
                XCTAssertEqual(error as? ADBFileError, .deviceUnavailable)
            }
            XCTAssertNotNil(try browseStore.load().item(for: primary.id))
        }
    }

    func testStorageBrowserShowsOnlyTheCanonicalReadablePublicIDMountAndRetiresIt() async throws {
        let cardPath = "/storage/public:179,65"
        let report = """
        0
        Disks:
          DiskInfo{disk:179,64}:
            flags=SD
          DiskInfo{disk:8,0}:
            flags=USB
        Volumes:
          VolumeInfo{emulated;0}:
            type=EMULATED diskId=null mountFlags=PRIMARY mountUserId=0 state=MOUNTED
            path=/storage/emulated
          VolumeInfo{public:179,65}:
            type=PUBLIC diskId=disk:179,64 mountUserId=0 state=MOUNTED_READ_ONLY
            fsType=vfat fsUuid=null
            path=\(cardPath)
          VolumeInfo{public:179,65}:
            type=PUBLIC diskId=disk:179,64 mountUserId=0 state=MOUNTED_READ_ONLY
            fsType=vfat fsUuid=null
            path=/mnt/media_rw/public:179,65
          VolumeInfo{public:179,66}:
            type=PUBLIC diskId=disk:179,64 mountUserId=10 state=MOUNTED
            fsType=vfat fsUuid=null
            path=/storage/public:179,66
          VolumeInfo{public:8,1}:
            type=PUBLIC diskId=disk:8,0 mountUserId=0 state=MOUNTED
            fsType=vfat fsUuid=null
            path=/storage/public:8,1
          VolumeInfo{public:179,67/child}:
            type=PUBLIC diskId=disk:179,64 mountUserId=0 state=MOUNTED
            fsType=vfat fsUuid=null
            path=/storage/public:179,67/child
        Records:
        """
        let emptyUUID = report.replacingOccurrences(of: "fsUuid=null", with: "fsUuid=")
        let candidates = try ADBStorageVolume.parse(Data(report.utf8))
        XCTAssertEqual(candidates, try ADBStorageVolume.parse(Data(emptyUUID.utf8)))
        XCTAssertEqual(candidates.map(\.name), ["Internal Storage", "SD Card (179,65)"])
        XCTAssertEqual(candidates.last?.path.bytes, Data(cardPath.utf8))
        XCTAssertEqual(candidates.last?.isReadOnly, true)

        let refresh = storageRefresh(withCard: false, report: mountReport(report))
        let done = v2("DONE", name: Data())
        let readable = storageListing(path: Data(cardPath.utf8), ancestors: ["/storage"],
                                      reply: v2("DNT2", mode: 0o40555, name: Data(".".utf8)) + done)
        let denied = storageListing(path: Data(cardPath.utf8), ancestors: ["/storage"], reply: done, shellReply: "D")
        let contents = storageListing(path: Data(cardPath.utf8), ancestors: ["/storage"],
                                      reply: v2("DNT2", mode: 0o100444, name: Data("child".utf8)) + done)
        var exchanges = refresh + readable + refresh + readable + contents
        exchanges += refresh + denied + refresh + readable + storageRefresh(withCard: false)
        let peer = try ScriptedADBPeer(exchanges)
        try await withStorageBrowser(on: peer, seed: { _, _ in }) { browser, _, _, _, device in
            let root = AndroidBrowseState.identifier(deviceID: device)
            let mounted = try await browser.snapshot(for: root)
            XCTAssertEqual(mounted.items.map(\.filename), candidates.map(\.name))
            let card = try XCTUnwrap(mounted.items.last)
            XCTAssertEqual(card.path.bytes, Data(cardPath.utf8))
            let listed = try await browser.snapshot(for: card.id)
            let child = try XCTUnwrap(listed.items.first)
            for alias in ["sdcard", "proc"] {
                let stale = AndroidBrowseState.identifier(deviceID: device, path: try .root.appending(Data(alias.utf8)))
                await assertNotFound { try await browser.item(for: stale) }
            }
            await assertNotFound { try await browser.item(for: child.id) }
            await assertNotFound { try await browser.snapshot(for: card.id) }
            await assertNotFound { try await browser.download(child.id, version: nil, to: .nullDevice) { _, _ in } }
            let remounted = try await browser.snapshot(for: root)
            let newCard = try XCTUnwrap(remounted.items.last)
            XCTAssertEqual(newCard.path, card.path)
            XCTAssertNotEqual(newCard.id, card.id)
            await assertNotFound { try await browser.snapshot(for: newCard.id) }
            await assertNotFound { try await browser.item(for: newCard.id) }
        }
    }

    func testLookupOfReplacedFilesPublishesOnlyListableDirectories() async throws {
        let root = "/storage/emulated/0"
        let ancestors = ["/storage", "/storage/emulated", root]
        let refresh = storageRefresh(withCard: false)
        let done = v2("DONE", name: Data())
        let denied = storageListing(path: Data("\(root)/denied".utf8), ancestors: ancestors, reply: done, shellReply: "D")
        let empty = storageListing(path: Data("\(root)/empty".utf8), ancestors: ancestors, reply: done, shellReply: "R")
        let peer = try ScriptedADBPeer(refresh + denied + refresh + empty)
        var listed: AndroidBrowseState.Snapshot?
        try await withStorageBrowser(on: peer, seed: { state, device in
            _ = state.migrateToStorageView()
            let mounts = try ADBStorageVolume.parse(Data(self.inventory(withCard: false).utf8))
            let volume = try XCTUnwrap(state.recordVolumes(for: device, mounts: mounts.map { ($0, self.storageDirectory) }).items.first)
            listed = try state.recordContents(of: volume, entries: ["denied", "empty"].map {
                ADBDirectoryEntry(name: Data($0.utf8), metadata: self.storageFile)
            })
            _ = state.recordWorkingSet(on: [device])
        }) { browser, old, store, _, device in
            let snapshot = try XCTUnwrap(listed)
            let denied = try XCTUnwrap(snapshot.items.first)
            let empty = try XCTUnwrap(snapshot.items.last)
            await assertNotFound { try await browser.item(for: denied.id) }
            let replacement = try await browser.item(for: empty.id)
            XCTAssertEqual(replacement.metadata.kind, .directory)
            var persisted = try store.load()
            let folderChanges = try XCTUnwrap(persisted.changes(for: empty.parentID, from: snapshot.anchor))
            _ = persisted.recordWorkingSet(on: [device])
            let workingChanges = try XCTUnwrap(persisted.workingSetChanges(from: old.currentWorkingSetAnchor))
            for changes in [folderChanges, workingChanges] {
                XCTAssertEqual(changes.updated.map(\.id), [empty.id])
                XCTAssertEqual(changes.removed, [denied.id])
            }
        }
    }

    func testCancelledStageStopsWaitingWhileAnotherCallerFinishesTheSharedInventory() async throws {
        let requested = expectation(description: "ADB received the shared inventory request")
        let gate = DispatchGroup()
        gate.enter()
        var steps = mountReport(inventory(withCard: false)).steps()
        steps[1].didReceive = { requested.fulfill() }
        steps[1].replyAfter = gate
        let peer = try ScriptedADBPeer(storageRefresh(withCard: false, report: .init(steps: steps)))
        var fileID: String?
        try await withStorageBrowser(on: peer, seed: { state, device in
            _ = state.migrateToStorageView()
            let mounts = try ADBStorageVolume.parse(Data(self.inventory(withCard: false).utf8))
            let mount = try XCTUnwrap(state.recordVolumes(for: device, mounts: mounts.map { ($0, self.storageDirectory) }).items.first)
            let listed = try state.recordContents(of: mount, entries: [ADBDirectoryEntry(name: Data("photo".utf8), metadata: self.storageFile)])
            fileID = try XCTUnwrap(listed.items.first?.id)
        }) { browser, _, store, _, device in
            let id = try XCTUnwrap(fileID)
            let stage = store.url.deletingLastPathComponent().appendingPathComponent("incoming")
            let listing = Task { try await browser.snapshot(for: AndroidBrowseState.identifier(deviceID: device)) }
            await fulfillment(of: [requested], timeout: 1)
            let finished = expectation(description: "The cancelled stage finished before the inventory reply")
            let fetch = Task {
                defer { finished.fulfill() }
                return try await browser.stageDownload(id, version: nil, at: stage) { _, _ in }
            }
            let deadline = ContinuousClock.now + .seconds(1)
            while !FileManager.default.fileExists(atPath: stage.path), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertTrue(FileManager.default.fileExists(atPath: stage.path))
            fetch.cancel()
            await fulfillment(of: [finished], timeout: 1)
            XCTAssertFalse(FileManager.default.fileExists(atPath: stage.path))
            gate.leave()
            do {
                _ = try await fetch.value
                XCTFail("A cancelled stage returned a file")
            } catch { XCTAssertTrue(error is CancellationError) }
            let completed = try await listing.value
            XCTAssertEqual(completed.items.map(\.filename), ["Internal Storage"])
        }
    }

    func testExportedFileKeepsTheMixedListingAndFetchVersionUntilItChanges() async throws {
        let flags = "stat_v2"
        let parent = "/storage/emulated/0"
        let filePath = "\(parent)/photo.jpg"
        let ancestors = ["/storage", "/storage/emulated", parent]
        let name = Data("photo.jpg".utf8)
        let payload = Data("abc".utf8)
        let refresh = storageRefresh(withCard: false, flags: flags)
        let directory = v2("LST2", mode: 0o40555)
        let stat = v2("LST2", mode: 0o100444, size: 3, time: 42)
        let listing = storageListing(path: Data(parent.utf8), ancestors: Array(ancestors.dropLast()),
                                     reply: v1("DENT", mode: 0o100444, size: 3, time: 42, name: name) + v1("DONE", name: Data()),
                                     flags: flags)
        let prefixes = ancestors.map { step(request("LST2", $0), directory) }
        let read = prefixes + [step(request("LST2", filePath), stat),
                               step(request("RECV", filePath), dataPacket(payload) + donePacket)]
        let fetch = refresh + storageSync(read + prefixes + [step(request("LST2", filePath), stat)], flags: flags) + refresh
        let rejected = expectation(description: "A stale Finder version does not send RECV")
        let changed = prefixes + [step(request("LST2", filePath), v2("LST2", mode: 0o100444, size: 3, time: 43))]
        var exchanges = refresh + refresh + listing
        exchanges += fetch + fetch + refresh + listing + refresh
        exchanges += storageSync(changed, flags: flags, expectClientClose: rejected)
        let peer = try ScriptedADBPeer(exchanges)
        try await withStorageBrowser(on: peer, seed: { _, _ in }) { browser, _, store, _, device in
            let phone = try await browser.snapshot(for: AndroidBrowseState.identifier(deviceID: device))
            let mount = try XCTUnwrap(phone.items.first)
            let listed = try await browser.snapshot(for: mount.id)
            let item = try XCTUnwrap(listed.items.first)
            let version = item.contentVersion
            let url = store.url.deletingLastPathComponent().appendingPathComponent("fetched")
            try Data().write(to: url, options: .withoutOverwriting)
            let file = try FileHandle(forWritingTo: url)
            defer { try? file.close() }
            for requested in [version, nil] {
                let fetched = try await browser.download(item.id, version: requested, to: file) { _, _ in }
                XCTAssertEqual(fetched.contentVersion, version)
                XCTAssertEqual(try Data(contentsOf: url), payload)
                try file.truncate(atOffset: 0)
                try file.seek(toOffset: 0)
            }
            let refreshed = try await browser.snapshot(for: mount.id)
            XCTAssertEqual(refreshed.anchor, listed.anchor)
            XCTAssertEqual(refreshed.items.first?.contentVersion, version)
            do {
                _ = try await browser.download(item.id, version: version, to: file) { _, _ in }
                XCTFail("The outdated exported version was accepted")
            } catch {
                XCTAssertEqual(error as? ADBFileError, .contentsChanged)
            }
            await fulfillment(of: [rejected], timeout: 2)
            XCTAssertTrue(try Data(contentsOf: url).isEmpty)
        }
    }

    func testMixedProtocolDownloadEnforcesTheListedLengthAndRemovesShortStages() async throws {
        let flags = "ls_v2"
        let parent = "/storage/emulated/0"
        let filePath = "\(parent)/photo.jpg"
        let ancestors = ["/storage", "/storage/emulated", parent]
        let name = Data("photo.jpg".utf8)
        let payload = Data("abc".utf8)
        let refresh = storageRefresh(withCard: false, flags: flags)
        let directory = v1("STAT", mode: 0o40555)
        let stat = v1("STAT", mode: 0o100444, size: 3, time: 42)
        let before = ancestors.map { step(request("STAT", $0), directory) } + [step(request("STAT", filePath), stat)]
        let done = v2("DONE", name: Data())
        let largeListing = storageListing(path: Data(parent.utf8), ancestors: Array(ancestors.dropLast()),
            reply: v2("DNT2", mode: 0o100444, size: UInt64(UInt32.max) + 4, time: 42, name: name) + done,
            flags: flags)
        let listing = storageListing(path: Data(parent.utf8), ancestors: Array(ancestors.dropLast()),
            reply: v2("DNT2", mode: 0o100444, size: 3, time: 43, name: name) + done, flags: flags)
        let ordinary = ancestors.map { step(request("STAT", $0), directory) }
            + [step(request("STAT", filePath), v1("STAT", mode: 0o100444, size: 3, time: 43))]
        let shortClosed = expectation(description: "The short stream closes before the final stat")
        let wrappedClosed = expectation(description: "A matching low word does not override the full listed size")
        let short = storageSync(ordinary + [step(request("RECV", filePath), dataPacket(payload.prefix(1)) + donePacket)],
                                flags: flags, expectClientClose: shortClosed)
        let wrapped = storageSync(before + [step(request("RECV", filePath), dataPacket(payload) + donePacket)],
                                  flags: flags, expectClientClose: wrappedClosed)
        let complete = storageSync(ordinary + [step(request("RECV", filePath), dataPacket(payload) + donePacket)] + ordinary,
                                   flags: flags)
        var exchanges = refresh + refresh + largeListing + refresh + wrapped
        exchanges += refresh + listing + refresh + short
        exchanges += refresh + complete + refresh + refresh + complete + refresh
        let peer = try ScriptedADBPeer(exchanges)
        try await withStorageBrowser(on: peer, seed: { _, _ in }) { browser, _, store, _, device in
            let phone = try await browser.snapshot(for: AndroidBrowseState.identifier(deviceID: device))
            let mount = try XCTUnwrap(phone.items.first)
            let stage = store.url.deletingLastPathComponent().appendingPathComponent("download-stage")
            for expected in [UInt64(UInt32.max) + 4, 3] {
                let listing = try await browser.snapshot(for: mount.id)
                let item = try XCTUnwrap(listing.items.first)
                XCTAssertEqual(item.metadata.size, expected)
                do {
                    _ = try await browser.stageDownload(item.id, version: item.contentVersion, at: stage) { _, total in
                        XCTAssertEqual(total, expected)
                    }
                    XCTFail("A short stream with DONE published a stage")
                } catch {
                    XCTAssertEqual(error as? ADBFileError, .contentsChanged)
                }
                XCTAssertFalse(FileManager.default.fileExists(atPath: stage.path))
            }
            let item = try XCTUnwrap(store.load().item(for: AndroidBrowseState.identifier(in: mount,
                path: mount.path.appending(name))))
            for requested in [item.contentVersion, nil] {
                let fetch = try await browser.stageDownload(item.id, version: requested, at: stage) { _, total in
                    XCTAssertEqual(total, 3)
                }
                XCTAssertEqual(fetch, item)
                XCTAssertEqual(try Data(contentsOf: stage), payload)
                try FileManager.default.removeItem(at: stage)
            }
            await fulfillment(of: [wrappedClosed, shortClosed], timeout: 2)
        }
    }

    func testLegacyLookupKeepsModernListingMetadataAndBothAnchorsUntilTheFileChanges() async throws {
        let flags = "ls_v2"
        let parent = "/storage/emulated/0"
        let filePath = "\(parent)/photo.jpg"
        let ancestors = ["/storage", "/storage/emulated", parent]
        let name = Data("photo.jpg".utf8)
        let refresh = storageRefresh(withCard: false, flags: flags)
        let directory = v1("STAT", mode: 0o40555)
        let prefixes = ancestors.map { step(request("STAT", $0), directory) }
        func listing(size: UInt64, time: Int64) -> [ScriptedADBPeer.Exchange] {
            storageListing(path: Data(parent.utf8), ancestors: Array(ancestors.dropLast()),
                reply: v2("DNT2", mode: 0o100444, size: size, time: time, name: name) + v2("DONE", name: Data()), flags: flags)
        }
        func lookup(size: UInt32, time: UInt32) -> [ScriptedADBPeer.Exchange] {
            refresh + storageSync(prefixes + [step(request("STAT", filePath), v1("STAT", mode: 0o100444, size: size, time: time))],
                                  flags: flags)
        }
        let steady = refresh + listing(size: 3, time: 42)
        let changed = refresh + listing(size: 5, time: 43)
        var exchanges = refresh + steady + steady
        exchanges += lookup(size: 3, time: 42) + steady + steady
        exchanges += lookup(size: 5, time: 43) + changed + changed
        let peer = try ScriptedADBPeer(exchanges)
        try await withStorageBrowser(on: peer, seed: { _, _ in }) { browser, _, store, _, device in
            let phone = try await browser.snapshot(for: AndroidBrowseState.identifier(deviceID: device))
            let mount = try XCTUnwrap(phone.items.first)
            let original = try await browser.snapshot(for: mount.id)
            let item = try XCTUnwrap(original.items.first)
            let (_, working, _) = try await browser.refreshWorkingSet()
            let lookedUp = try await browser.item(for: item.id)
            XCTAssertEqual(lookedUp, item)
            XCTAssertEqual(lookedUp.metadata.size, 3)
            XCTAssertNotNil(lookedUp.metadata.inode)
            let sameFolder = try await browser.changes(for: mount.id, from: original.anchor)
            XCTAssertEqual(sameFolder?.anchor, original.anchor)
            XCTAssertEqual(sameFolder?.updated, [])
            XCTAssertEqual(sameFolder?.removed, [])
            let (_, unchanged, sameWorking) = try await browser.refreshWorkingSet(from: working.anchor)
            XCTAssertEqual(unchanged.anchor, working.anchor)
            XCTAssertEqual(sameWorking?.updated, [])
            XCTAssertEqual(sameWorking?.removed, [])

            let updated = try await browser.item(for: item.id)
            XCTAssertNotEqual(updated.contentVersion, item.contentVersion)
            XCTAssertEqual(try store.load().changes(for: mount.id, from: original.anchor)?.updated, [updated])
            let folderChanges = try await browser.changes(for: mount.id, from: original.anchor)
            let (_, changedSet, workingChanges) = try await browser.refreshWorkingSet(from: working.anchor)
            XCTAssertNotEqual(folderChanges?.anchor, original.anchor)
            XCTAssertNotEqual(changedSet.anchor, working.anchor)
            XCTAssertEqual(folderChanges?.updated.map(\.id), [item.id])
            XCTAssertEqual(workingChanges?.updated.map(\.id), [item.id])
            XCTAssertEqual(workingChanges?.updated.first?.metadata.size, 5)
        }
    }

    func testRefreshedFinderVersionRejectsAnEqualTimeSizeChangeWithEveryFeaturePair() async throws {
        for (flags, modernStat, modernList, before, after, changedAt) in [
            ("", false, false, UInt64(3), UInt64(5), Int64(150)), ("stat_v2", true, false, 3, 5, 150),
            ("ls_v2", false, true, 3, 5, 150), ("stat_v2,ls_v2", true, true, 3, 5, 150),
            ("ls_v2", false, true, UInt64(UInt32.max) + 4, 3, 150), ("ls_v2", false, true, 3, 3, 151)
        ] {
            let root = "/storage/emulated/0"
            let path = "\(root)/photo.jpg"
            let name = Data("photo.jpg".utf8)
            let payload = Data("hello".utf8.prefix(Int(after)))
            let verb = modernStat ? "LST2" : "STAT"
            let directory = modernStat ? v2(verb, mode: 0o40555) : v1(verb, mode: 0o40555)
            let prefixes = ["/storage", "/storage/emulated", root].map { step(request(verb, $0), directory) }
            let currentStat = modernStat ? v2(verb, mode: 0o100444, size: after, time: 42)
                : v1(verb, mode: 0o100444, size: UInt32(after), time: 42)
            func listing(_ size: UInt64, changedAt: Int64 = 150) -> [ScriptedADBPeer.Exchange] {
                let entries = modernList ? v2("DNT2", mode: 0o100444, size: size, time: 42, changedAt: changedAt, name: name) + v2("DONE", name: Data())
                    : v1("DENT", mode: 0o100444, size: UInt32(size), time: 42, name: name) + v1("DONE", name: Data())
                return storageListing(path: Data(root.utf8), ancestors: ["/storage", "/storage/emulated"], reply: entries, flags: flags)
            }
            let refresh = storageRefresh(withCard: false, flags: flags)
            let stat = prefixes + [step(request(verb, path), currentStat)]
            let fetch = refresh + storageSync(stat + [step(request("RECV", path), dataPacket(payload) + donePacket)] + stat, flags: flags) + refresh
            let first = refresh + listing(before)
            let updated = refresh + listing(after, changedAt: changedAt)
            // A stale request after refresh needs no stat or RECV for the file.
            let exchanges = refresh + first + updated + refresh + fetch + fetch + updated
            let peer = try ScriptedADBPeer(exchanges)
            try await withStorageBrowser(on: peer, seed: { _, _ in }) { browser, _, store, _, device in
                let root = try await browser.snapshot(for: AndroidBrowseState.identifier(deviceID: device))
                let mount = try XCTUnwrap(root.items.first)
                let initial = try await browser.snapshot(for: mount.id)
                let old = try XCTUnwrap(initial.items.first)
                let refreshed = try await browser.changes(for: mount.id, from: initial.anchor)
                let changed = try XCTUnwrap(refreshed)
                let current = try XCTUnwrap(changed.updated.first)
                XCTAssertEqual(current.id, old.id, flags)
                XCTAssertNotEqual(current.contentVersion, old.contentVersion, flags)
                if UInt32(truncatingIfNeeded: before) == after {
                    XCTAssertEqual(current.metadata.contentVersion, old.metadata.contentVersion)
                }
                let stage = store.url.deletingLastPathComponent().appendingPathComponent("selection")
                do {
                    _ = try await browser.stageDownload(old.id, version: old.contentVersion, at: stage) { _, _ in
                        XCTFail("An old token for \(flags) entered the stream")
                    }
                    XCTFail("An old token for \(flags) published a stage")
                } catch {
                    XCTAssertEqual(error as? ADBFileError, .contentsChanged, flags)
                }
                XCTAssertFalse(FileManager.default.fileExists(atPath: stage.path))
                for version in [nil, current.contentVersion] {
                    let fetched = try await browser.stageDownload(current.id, version: version, at: stage) { _, _ in }
                    XCTAssertEqual(fetched.contentVersion, current.contentVersion, flags)
                    XCTAssertEqual(try Data(contentsOf: stage), payload, flags)
                    try FileManager.default.removeItem(at: stage)
                }
                let unchanged = try await browser.changes(for: mount.id, from: changed.anchor)
                XCTAssertEqual(unchanged?.anchor, changed.anchor, flags)
                XCTAssertEqual(unchanged?.updated, [], flags)
            }
        }
    }

    func testASecondFullStatDetectsAChangeHiddenByLegacyListingAndLatestCanAdvanceTheVersion() async throws {
        let flags = "stat_v2"
        let root = "/storage/emulated/0"
        let path = "\(root)/photo.jpg"
        let bytes = Data("abc".utf8)
        let refresh = storageRefresh(withCard: false, flags: flags)
        let listing = storageListing(path: Data(root.utf8), ancestors: ["/storage", "/storage/emulated"],
            reply: v1("DENT", mode: 0o100444, size: 3, time: 42, name: Data("photo.jpg".utf8)) + v1("DONE", name: Data()),
            flags: flags)
        let prefixes = ["/storage", "/storage/emulated", root].map { step(request("LST2", $0), v2("LST2", mode: 0o40555)) }
        let oldStat = prefixes + [step(request("LST2", path), v2("LST2", mode: 0o100444, size: UInt64(UInt32.max) + 4, time: 42))]
        let newStat = prefixes + [step(request("LST2", path), v2("LST2", mode: 0o100444, size: 3, time: 42))]
        let rejected = expectation(description: "Contradictory full stat closes before RECV")
        let fetch = refresh + storageSync(newStat + [step(request("RECV", path), dataPacket(bytes) + donePacket)] + newStat, flags: flags) + refresh
        var exchanges = refresh + refresh + listing + refresh + listing
        exchanges += refresh + storageSync(oldStat, flags: flags) + refresh + listing + refresh + listing
        exchanges += refresh + storageSync(newStat, flags: flags, expectClientClose: rejected)
        exchanges += fetch + refresh + listing + fetch
        let peer = try ScriptedADBPeer(exchanges)
        try await withStorageBrowser(on: peer, seed: { _, _ in }) { browser, _, store, deviceStore, device in
            let phone = try await browser.snapshot(for: AndroidBrowseState.identifier(deviceID: device))
            let mount = try XCTUnwrap(phone.items.first)
            let initial = try await browser.snapshot(for: mount.id)
            let old = try XCTUnwrap(initial.items.first)
            let (_, working, _) = try await browser.refreshWorkingSet()
            let lookup = try await browser.item(for: old.id)
            XCTAssertEqual(lookup.contentVersion, old.contentVersion)
            XCTAssertEqual(lookup.bestKnownMetadata.size, UInt64(UInt32.max) + 4)
            let reloaded = try AndroidStorageBrowser(browseStore: store, deviceStore: deviceStore)
            let unchanged = try await reloaded.snapshot(for: mount.id)
            XCTAssertEqual(unchanged.anchor, initial.anchor)
            let (_, sameWorking, changes) = try await reloaded.refreshWorkingSet(from: working.anchor)
            XCTAssertEqual(sameWorking.anchor, working.anchor)
            XCTAssertEqual(changes?.updated, [])
            let stage = store.url.deletingLastPathComponent().appendingPathComponent("selection")
            do {
                _ = try await reloaded.stageDownload(old.id, version: old.contentVersion, at: stage) { _, _ in }
                XCTFail("The earlier full size was ignored")
            } catch {
                XCTAssertEqual(error as? ADBFileError, .contentsChanged)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: stage.path))
            await fulfillment(of: [rejected], timeout: 2)
            let latest = try await reloaded.stageDownload(old.id, version: nil, at: stage) { _, _ in }
            XCTAssertEqual(try Data(contentsOf: stage), bytes)
            XCTAssertNotEqual(latest.contentVersion, old.contentVersion)
            XCTAssertEqual(latest.metadata.contentVersion, old.metadata.contentVersion)
            try FileManager.default.removeItem(at: stage)
            let folder = try await reloaded.changes(for: mount.id, from: initial.anchor)
            XCTAssertEqual(folder?.updated.map(\.contentVersion), [latest.contentVersion])
            let explicit = try await reloaded.stageDownload(old.id, version: latest.contentVersion, at: stage) { _, _ in }
            XCTAssertEqual(explicit.contentVersion, latest.contentVersion)
            XCTAssertEqual(try Data(contentsOf: stage), bytes)
        }
    }

    func testDelayedLookupPreservesARefreshedVersionAndAnchors() async throws {
        try await assertDelayedLookup(refreshingTo: .changed)
    }

    func testDelayedLookupStillSucceedsAfterAnUnchangedRefresh() async throws {
        try await assertDelayedLookup(refreshingTo: .unchanged)
    }

    func testDelayedLookupPreservesAReconfirmedVersionAtTheSameAnchors() async throws {
        try await assertDelayedLookup(refreshingTo: .reconfirmed)
    }

    func testDelayedLookupPreservesAReconfirmedVersionWhenASiblingAppears() async throws {
        try await assertDelayedLookup(refreshingTo: .addedSibling)
    }

    func testDelayedLookupCannotRestoreAnItemRemovedByRefresh() async throws {
        try await assertDelayedLookup(refreshingTo: .removed)
    }

    func testDelayedLookupCannotBindToAPathAfterItsRemovalAndReappearance() async throws {
        try await assertDelayedLookup(refreshingTo: .reappeared)
    }

    func testDelayedLookupCannotRestoreADirectoryAfterAccessIsRevoked() async throws {
        try await assertDelayedLookup(refreshingTo: .denied)
    }

    func testDelayedLookupParentDenialDoesNotRetireARefreshedBranch() async throws {
        try await assertDelayedFolderProbe(.ancestorDenial, after: .changedChild)
    }

    func testDelayedLookupParentDenialDoesNotRetireAReconfirmedBranchWithANewSibling() async throws {
        try await assertDelayedFolderProbe(.ancestorDenial, after: .addedSibling)
    }

    func testDelayedLookupParentDenialDoesNotRetireAnUnchangedListing() async throws {
        try await assertDelayedFolderProbe(.ancestorDenial, after: .unchanged)
    }

    func testDelayedLookupParentDenialDoesNotRetireAReconfirmedDirectory() async throws {
        try await assertDelayedFolderProbe(.ancestorDenial, after: .confirmedAccess)
    }

    func testDelayedLookupParentDenialStillRetiresABranchWithoutAReconfirmation() async throws {
        try await assertDelayedFolderProbe(.ancestorDenial, after: .none)
    }

    func testDelayedLookupOfFolderPreservesNewChildrenAfterAnAccessDenial() async throws {
        try await assertDelayedFolderProbe(.directDenial, after: .addedSibling)
    }

    func testDelayedLookupOfFolderStillRetiresItOnAnUnchallengedDenial() async throws {
        try await assertDelayedFolderProbe(.directDenial, after: .none)
    }

    func testDelayedLookupOfFolderKeepsItsConfirmedKindAfterAnOlderFileStat() async throws {
        try await assertDelayedFolderProbe(.directFileStat, after: .addedSibling)
    }

    private enum FolderProbe {
        case ancestorDenial, directDenial, directFileStat
    }

    private enum ParentRefresh {
        case changedChild, addedSibling, unchanged, confirmedAccess, none
    }

    private func assertDelayedFolderProbe(_ probe: FolderProbe, after refresh: ParentRefresh) async throws {
        let root = "/storage/emulated/0"
        let folderName = Data("folder".utf8)
        let parent = Data("\(root)/folder".utf8)
        let name = Data("photo.jpg".utf8)
        let ancestors = ["/storage", "/storage/emulated", root]
        let done = v2("DONE", name: Data())
        let fileTime: Int64 = refresh == .changedChild ? 43 : 0
        let photo = v2("DNT2", mode: 0o100444, size: 5, time: fileTime, name: name)
        let sibling = v2("DNT2", mode: 0o100444, size: 1, name: Data("sibling.jpg".utf8))
        let probeReceived = expectation(description: "ADB received the folder probe")
        let releaseProbe = DispatchGroup()
        let mounts = storageRefresh(withCard: false)
        let heldProbe: [ScriptedADBPeer.Exchange]
        switch probe {
        case .ancestorDenial, .directDenial:
            var denial = storageAccessProbe(path: parent, reply: "D").steps()
            denial[denial.count - 1].didReceive = { probeReceived.fulfill() }
            denial[denial.count - 1].replyAfter = releaseProbe
            heldProbe = storageListing(path: parent, ancestors: ancestors, reply: done)
                + [.init(steps: denial), detailedDevices(storageRow)]
        case .directFileStat:
            var stat = step(request("LST2", parent), v2("LST2", mode: 0o100444, size: 3))
            stat.didReceive = { probeReceived.fulfill() }
            stat.replyAfter = releaseProbe
            let parents = ancestors.map { step(request("LST2", $0), v2("LST2", mode: 0o40555)) }
            heldProbe = storageSync(parents + [stat], flags: "stat_v2,ls_v2")
        }
        let reconfirmation: [ScriptedADBPeer.Exchange]
        switch refresh {
        case .changedChild, .addedSibling, .unchanged:
            let rows = refresh == .addedSibling ? photo + sibling : photo
            reconfirmation = mounts + storageListing(path: parent, ancestors: ancestors, reply: rows + done)
        case .confirmedAccess:
            let row = v2("DNT2", mode: 0o40555, name: folderName)
            let dot = v2("DNT2", mode: 0o40555, name: Data(".".utf8))
            reconfirmation = mounts + storageListing(path: Data(root.utf8), ancestors: Array(ancestors.dropLast()), reply: row + done)
                + storageListing(path: parent, ancestors: ancestors, reply: dot + done)
        case .none:
            reconfirmation = []
        }
        let peer = try ScriptedADBPeer(mounts + heldProbe + reconfirmation)
        var folder: AndroidBrowseItem?
        var initial: AndroidBrowseState.Snapshot?
        try await withStorageBrowser(on: peer, seed: { state, device in
            _ = state.migrateToStorageView()
            let mounts = try ADBStorageVolume.parse(Data(self.inventory(withCard: false).utf8))
            let volume = try XCTUnwrap(state.recordVolumes(for: device, mounts: mounts.map { ($0, self.storageDirectory) }).items.first)
            let listed = try state.recordContents(of: volume, entries: [
                ADBDirectoryEntry(name: folderName, metadata: self.storageDirectory)
            ])
            let item = try XCTUnwrap(listed.items.first)
            folder = item
            initial = try state.recordContents(of: item, entries: [ADBDirectoryEntry(name: name, metadata: self.storageFile)])
        }) { browser, _, store, _, _ in
            let folder = try XCTUnwrap(folder)
            let initial = try XCTUnwrap(initial)
            let old = try XCTUnwrap(initial.items.first)
            releaseProbe.enter()
            let lookupID = probe == .ancestorDenial ? old.id : folder.id
            let lookup = Task { try await browser.item(for: lookupID) }
            defer { lookup.cancel() }

            var refreshed = initial
            do {
                defer { releaseProbe.leave() }
                await fulfillment(of: [probeReceived], timeout: 3)
                switch refresh {
                case .changedChild, .addedSibling, .unchanged:
                    refreshed = try await browser.snapshot(for: folder.id)
                case .confirmedAccess:
                    let outer = try await browser.snapshot(for: folder.parentID)
                    XCTAssertEqual(outer.items, [folder])
                case .none:
                    break
                }
            }
            if probe == .directFileStat {
                let item = try await lookup.value
                XCTAssertEqual(item, folder)
            } else {
                await assertNotFound { try await lookup.value }
            }
            let persisted = try store.load()
            if refresh == .none {
                XCTAssertNil(persisted.item(for: folder.id))
                XCTAssertNil(persisted.item(for: old.id))
                XCTAssertNil(persisted.changes(for: folder.id, from: initial.anchor))
                return
            }
            switch refresh {
            case .changedChild:
                XCTAssertEqual(refreshed.items.map(\.id), [old.id])
                XCTAssertEqual(refreshed.items.first?.metadata.modificationTime, 43)
                XCTAssertNotEqual(refreshed.anchor, initial.anchor)
            case .addedSibling:
                XCTAssertEqual(refreshed.items.first, old)
                XCTAssertEqual(refreshed.items.map(\.filename), ["photo.jpg", "sibling.jpg"])
                XCTAssertNotEqual(refreshed.anchor, initial.anchor)
            case .unchanged, .confirmedAccess:
                XCTAssertEqual(refreshed.items, [old])
                XCTAssertEqual(refreshed.anchor, initial.anchor)
            case .none:
                break
            }
            XCTAssertEqual(persisted.item(for: folder.id), folder)
            XCTAssertEqual(refreshed.items.map { persisted.item(for: $0.id) }, refreshed.items.map(Optional.some))
            XCTAssertEqual(persisted.changes(for: folder.id, from: refreshed.anchor)?.anchor, refreshed.anchor)
        }
    }

    private enum DelayedLookupRefresh {
        case changed, unchanged, reconfirmed, addedSibling, removed, reappeared, denied
    }

    private func assertDelayedLookup(refreshingTo outcome: DelayedLookupRefresh) async throws {
        let flags = "stat_v2,ls_v2"
        let root = "/storage/emulated/0"
        let filename = outcome == .denied ? "folder" : "photo.jpg"
        let path = "\(root)/\(filename)"
        let name = Data(filename.utf8)
        let ancestors = ["/storage", "/storage/emulated", root]
        let directoryMode: UInt32 = 0o40555
        let initialMode = outcome == .denied ? directoryMode : 0o100444
        let done = v2("DONE", name: Data())
        let dot = v2("DNT2", mode: directoryMode, name: Data(".".utf8))
        let refresh = storageRefresh(withCard: false, flags: flags)
        func listing(size: UInt64, time: Int64, includeSibling: Bool = false, denied: Bool = false) -> [ScriptedADBPeer.Exchange] {
            let row = v2("DNT2", mode: initialMode, size: size, time: time, name: name)
            let sibling = includeSibling ? v2("DNT2", mode: 0o100444, size: 1, name: Data("sibling.jpg".utf8)) : Data()
            var exchanges = storageListing(path: Data(root.utf8), ancestors: Array(ancestors.dropLast()),
                                           reply: row + sibling + done, flags: flags)
            if outcome == .denied {
                exchanges += storageListing(path: Data(path.utf8), ancestors: ancestors,
                                            reply: denied ? done : dot + done, shellReply: denied ? "D" : nil, flags: flags)
            }
            return exchanges
        }

        let oldStatReceived = expectation(description: "ADB received the lookup for the old item")
        let releaseStat = DispatchGroup()
        var oldStat = step(request("LST2", path), v2("LST2", mode: initialMode, size: 3, time: 42))
        oldStat.didReceive = { oldStatReceived.fulfill() }
        oldStat.replyAfter = releaseStat
        var lookupSteps = ancestors.map { step(request("LST2", $0), v2("LST2", mode: directoryMode)) } + [oldStat]
        if outcome == .denied { lookupSteps.append(step(request("LIS2", path), dot + done)) }
        let delayedLookup = refresh + storageSync(lookupSteps, flags: flags)
        let initialListing = refresh + (outcome == .reconfirmed || outcome == .addedSibling
            ? listing(size: 5, time: 43) : listing(size: 3, time: 42))
        let emptyListing = refresh + storageListing(path: Data(root.utf8), ancestors: Array(ancestors.dropLast()),
                                                    reply: done, shellReply: "R", flags: flags)
        let refreshedListing: [ScriptedADBPeer.Exchange]
        switch outcome {
        case .changed, .reappeared: refreshedListing = refresh + listing(size: 5, time: 43)
        case .unchanged, .reconfirmed: refreshedListing = initialListing
        case .addedSibling: refreshedListing = refresh + listing(size: 5, time: 43, includeSibling: true)
        case .removed: refreshedListing = emptyListing
        case .denied: refreshedListing = refresh + listing(size: 3, time: 42, denied: true)
        }
        let peer = try ScriptedADBPeer(refresh + initialListing + initialListing + delayedLookup
                                      + (outcome == .reappeared ? emptyListing : [])
                                      + refreshedListing + refreshedListing + refreshedListing)

        try await withStorageBrowser(on: peer, seed: { _, _ in }) { browser, _, store, _, device in
            let phone = try await browser.snapshot(for: AndroidBrowseState.identifier(deviceID: device))
            let mount = try XCTUnwrap(phone.items.first)
            let initial = try await browser.snapshot(for: mount.id)
            let old = try XCTUnwrap(initial.items.first)
            let (_, initialWorking, _) = try await browser.refreshWorkingSet()
            releaseStat.enter()
            let lookup = Task { try await browser.item(for: old.id) }
            defer { lookup.cancel() }

            let refreshed: AndroidBrowseState.Changes
            let working: AndroidBrowseState.Snapshot
            let current: AndroidBrowseItem?
            do {
                defer { releaseStat.leave() }
                await fulfillment(of: [oldStatReceived], timeout: 3)
                if outcome == .reappeared {
                    let empty = try await browser.snapshot(for: mount.id)
                    XCTAssertTrue(empty.items.isEmpty)
                }
                let changes = try await browser.changes(for: mount.id, from: initial.anchor)
                refreshed = try XCTUnwrap(changes)
                let (_, snapshot, delta) = try await browser.refreshWorkingSet(from: initialWorking.anchor)
                working = snapshot
                current = working.items.first { $0.id == old.id }
                switch outcome {
                case .changed, .reappeared:
                    let updated = try XCTUnwrap(current)
                    XCTAssertEqual(updated.metadata.size, 5)
                    XCTAssertNotEqual(updated.contentVersion, old.contentVersion)
                    XCTAssertEqual(refreshed.updated, [updated])
                    XCTAssertEqual(refreshed.removed, [])
                    XCTAssertNotEqual(refreshed.anchor, initial.anchor)
                    XCTAssertNotEqual(working.anchor, initialWorking.anchor)
                case .addedSibling:
                    XCTAssertEqual(current, old)
                    XCTAssertEqual(refreshed.updated.map(\.filename), ["sibling.jpg"])
                    XCTAssertEqual(refreshed.removed, [])
                    XCTAssertNotEqual(refreshed.anchor, initial.anchor)
                    XCTAssertNotEqual(working.anchor, initialWorking.anchor)
                case .unchanged, .reconfirmed:
                    XCTAssertEqual(current, old)
                    XCTAssertEqual(refreshed.updated, [])
                    XCTAssertEqual(refreshed.removed, [])
                    XCTAssertEqual(refreshed.anchor, initial.anchor)
                    XCTAssertEqual(working.anchor, initialWorking.anchor)
                case .removed, .denied:
                    XCTAssertNil(current)
                    XCTAssertEqual(refreshed.updated, [])
                    XCTAssertEqual(refreshed.removed, [old.id])
                }
                XCTAssertEqual(delta?.updated, refreshed.updated)
                XCTAssertEqual(delta?.removed, refreshed.removed)
                XCTAssertEqual(try store.load().item(for: old.id), current)
            }

            switch outcome {
            case .changed, .unchanged, .reconfirmed, .addedSibling:
                let returned = try await lookup.value
                XCTAssertEqual(returned.metadata.size, current?.metadata.size)
                XCTAssertEqual(returned.contentVersion, current?.contentVersion)
                XCTAssertEqual(returned, current)
            case .removed, .reappeared, .denied:
                do {
                    _ = try await lookup.value
                    XCTFail("The delayed lookup returned a retired item")
                } catch {
                    XCTAssertEqual(error as? ADBFileError, .notFound)
                }
            }
            let persisted = try store.load()
            XCTAssertEqual(persisted.item(for: old.id), current)
            XCTAssertEqual(persisted.changes(for: mount.id, from: refreshed.anchor)?.anchor, refreshed.anchor)
            XCTAssertEqual(persisted.changes(for: mount.id, from: refreshed.anchor)?.updated, [])
            XCTAssertEqual(persisted.changes(for: mount.id, from: refreshed.anchor)?.removed, [])
            XCTAssertEqual(persisted.workingSetChanges(from: working.anchor)?.updated, [])
            XCTAssertEqual(persisted.workingSetChanges(from: working.anchor)?.removed, [])
            let (_, unchanged, delta) = try await browser.refreshWorkingSet(from: working.anchor)
            XCTAssertEqual(unchanged.anchor, working.anchor)
            XCTAssertEqual(delta?.updated, [])
            XCTAssertEqual(delta?.removed, [])
            XCTAssertEqual(try store.load().changes(for: mount.id, from: refreshed.anchor)?.anchor, refreshed.anchor)
        }
    }

    func testLegacyVersionUpgradePublishesTheNewTokenFromAnExistingAnchor() throws {
        var before = AndroidBrowseState()
        _ = before.migrateToStorageView()
        let device = UUID()
        let volumes = try ADBStorageVolume.parse(Data(inventory(withCard: false).utf8))
        let root = try XCTUnwrap(before.recordVolumes(for: device, mounts: volumes.map { ($0, storageDirectory) }).items.first)
        let name = Data("file".utf8)
        var metadata = ADBFileMetadata(mode: 0o100444, size: nil, modificationTime: 42,
                                       changeTime: nil, filesystem: nil, inode: nil, legacySizeLowWord: 3)
        let original = try before.recordContents(of: root, entries: [ADBDirectoryEntry(name: name, metadata: metadata)])
        let working = before.recordWorkingSet(on: [device])
        var reloaded = try JSONDecoder().decode(AndroidBrowseState.self, from: JSONEncoder().encode(before))
        let old = try XCTUnwrap(original.items.first)
        XCTAssertEqual(reloaded.item(for: old.id)?.contentVersion, old.contentVersion)
        metadata.usesLegacySizeInContentVersion = true
        let entries = [ADBDirectoryEntry(name: name, metadata: metadata)]
        let refreshed = try reloaded.recordContents(of: root, entries: entries)
        let updated = try XCTUnwrap(refreshed.items.first)
        XCTAssertNotEqual(updated.contentVersion, old.contentVersion)
        XCTAssertEqual(reloaded.changes(for: root.id, from: original.anchor)?.updated, [updated])
        _ = reloaded.recordWorkingSet(on: [device])
        XCTAssertEqual(reloaded.workingSetChanges(from: working.anchor)?.updated, [updated])
        XCTAssertEqual(try reloaded.recordContents(of: root, entries: entries).anchor, refreshed.anchor)
    }

    private func assertNotFound<Value>(_ operation: () async throws -> Value) async {
        do {
            _ = try await operation()
            XCTFail("The cached identifier still resolved")
        } catch {
            XCTAssertEqual(error as? ADBFileError, .notFound)
        }
    }

    private var storageDirectory: ADBFileMetadata {
        ADBFileMetadata(mode: 0o40555, size: 0, modificationTime: 0, changeTime: 150, filesystem: 27, inode: 87)
    }

    private var storageFile: ADBFileMetadata {
        ADBFileMetadata(mode: 0o100444, size: 5, modificationTime: 0, changeTime: 150, filesystem: 27, inode: 87)
    }

    private var storageLink: ADBFileMetadata {
        ADBFileMetadata(mode: 0o120777, size: 5, modificationTime: 0, changeTime: 150, filesystem: 27, inode: 87)
    }

    private var storageRow: String { "storage-phone device usb:1-2 transport_id:9\n" }

    private func inventory(withCard: Bool) -> String {
        let disk = withCard ? "  DiskInfo{disk:179,64}:\n    flags=SD\n" : ""
        let card = withCard ? """
          VolumeInfo{public:179,65}:
            type=PUBLIC diskId=disk:179,64 mountUserId=0 state=MOUNTED_READ_ONLY
            fsType=vfat fsUuid=1234-ABCD
            path=/storage/1234-ABCD
        """ : ""
        return "0\nDisks:\n\(disk)Volumes:\n" + """
          VolumeInfo{emulated;0}:
            type=EMULATED diskId=null mountFlags=PRIMARY mountUserId=0 state=MOUNTED
            path=/storage/emulated
        \(card)
        Records:
        """
    }

    private func storageRefresh(withCard: Bool, flags: String = "stat_v2,ls_v2",
                                report: ScriptedADBPeer.Exchange? = nil) -> [ScriptedADBPeer.Exchange] {
        let dot = flags.contains("ls_v2") ? v2("DNT2", mode: 0o40555, name: Data(".".utf8)) + v2("DONE", name: Data())
            : v1("DENT", mode: 0o40555, name: Data(".".utf8)) + v1("DONE", name: Data())
        var exchanges = [detailedDevices(storageRow), features(flags + ",shell_v2"),
                         report ?? mountReport(inventory(withCard: withCard)), detailedDevices(storageRow)]
        exchanges += storageListing(path: Data("/storage/emulated/0".utf8), ancestors: ["/storage", "/storage/emulated"],
                                    reply: dot, flags: flags)
        if withCard {
            exchanges += storageListing(path: Data("/storage/1234-ABCD".utf8), ancestors: ["/storage"], reply: dot, flags: flags)
        }
        return exchanges
    }

    private func storageListing(path: Data, ancestors: [String], reply: Data, shellReply: String? = nil,
                                flags: String = "stat_v2,ls_v2", directoryStat: Data? = nil)
        -> [ScriptedADBPeer.Exchange] {
        let modern = flags.contains("stat_v2")
        let stat = modern ? "LST2" : "STAT"
        let parent = modern ? v2(stat, mode: 0o40555) : v1(stat, mode: 0o40555)
        let list = flags.contains("ls_v2") ? "LIS2" : "LIST"
        let requests = ancestors.map { step(request(stat, $0), parent) }
            + [step(request(stat, path), directoryStat ?? parent), step(request(list, path), reply)]
        var exchanges = storageSync(requests, flags: flags)
        if let shellReply {
            exchanges += [storageAccessProbe(path: path, reply: shellReply), detailedDevices(storageRow)]
        }
        return exchanges
    }

    private func storageAccessProbe(path: Data, reply: String) -> ScriptedADBPeer.Exchange {
        let command = Data("shell:if ls -a -- '".utf8) + path + Data("' >/dev/null 2>&1; then printf R; else printf D; fi".utf8)
        return storageProbe(command: command, reply: reply)
    }

    private func storageSync(_ requests: [Step], flags: String, expectClientClose: XCTestExpectation? = nil)
        -> [ScriptedADBPeer.Exchange] {
        [detailedDevices(storageRow), features(flags), sync(requests, expectClientClose: expectClientClose), detailedDevices(storageRow)]
    }

    private func storageProbe(command: Data, reply: String) -> ScriptedADBPeer.Exchange {
        let request = Data(String(format: "%04x", command.count).utf8) + command
        return .init(steps: [host("host:transport-id:9"), step(request, Data("OKAY\(reply)".utf8))])
    }

    private func withStorageBrowser(
        on peer: ScriptedADBPeer,
        seed: (inout AndroidBrowseState, UUID) throws -> Void,
        run: (AndroidStorageBrowser, AndroidBrowseState, AndroidBrowseStore, DeviceFolderStore, UUID) async throws -> Void
    ) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let browseStore = AndroidBrowseStore(url: directory.appendingPathComponent("browse.json"))
        let deviceStore = DeviceFolderStore(url: directory.appendingPathComponent("devices.json"))
        try await peer.start()
        do {
            var devices = DeviceFolderState()
            devices.setServerPort(peer.port)
            devices.listenerIdentity = try XCTUnwrap(peer.server?.listener.identity)
            devices.reconcile([ADBDevice(serial: "storage-phone", state: .device, isUSB: true, transportID: 9)], trackingSession: UUID())
            let device = try XCTUnwrap(devices.current.folders.first)
            try deviceStore.save(devices)
            var old = AndroidBrowseState()
            try seed(&old, device.id)
            try browseStore.save(old)
            let browser = try AndroidStorageBrowser(browseStore: browseStore, deviceStore: deviceStore)
            try await run(browser, old, browseStore, deviceStore, device.id)
        } catch {
            await peer.close()
            throw error
        }
        await peer.close()
    }

    private func withDownloadFile(
        on peer: ScriptedADBPeer,
        _ run: (ADBFileSystem, AndroidPath, FileHandle, URL) async throws -> Void
    ) async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data().write(to: url, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        try await peer.start()
        let fs = ADBFileSystem(host: ADBHostClient(port: peer.port), transportID: 9)
        do {
            try await run(fs, .root.appending(Data("file".utf8)), file, url)
        } catch {
            await peer.close()
            throw error
        }
        await peer.close()
    }

    private var donePacket: Data { Data("DONE".utf8) + bytes(UInt32(0)) }

    private func dataPacket(_ data: Data) -> Data {
        Data("DATA".utf8) + bytes(UInt32(data.count)) + data
    }

    private typealias Step = ScriptedADBPeer.Exchange.Step

    private func step(_ request: Data, _ replies: Data...) -> Step {
        Step(request: request, fragments: replies)
    }

    private func host(_ service: String, response: String = "OKAY") -> Step {
        step(Data(String(format: "%04x", service.utf8.count).utf8) + Data(service.utf8), Data(response.utf8))
    }

    private func features(_ flags: String) -> ScriptedADBPeer.Exchange {
        .init(steps: [host("host-transport-id:9:features", response: "OKAY" + framed(flags))])
    }

    private func detailedDevices(_ rows: String) -> ScriptedADBPeer.Exchange {
        .init(steps: [host("host:devices-l", response: "OKAY" + framed(rows))])
    }

    private func mountReport(_ report: String, exitCode: UInt8 = 0) -> ScriptedADBPeer.Exchange {
        let command = host("shell,v2,raw:" + ADBStorageVolume.inventoryCommand).request
        let output = Data(report.utf8)
        let frame = Data([1]) + bytes(UInt32(output.count)) + output
        let exit = Data([3]) + bytes(UInt32(1)) + Data([exitCode])
        return .init(steps: [host("host:transport-id:9"), step(command, Data("OKAY".utf8), frame, exit)])
    }

    private func framed(_ payload: String) -> String {
        String(format: "%04x", payload.utf8.count) + payload
    }

    private func sync(
        _ steps: [Step], disconnect: Bool = false, expectClientClose: XCTestExpectation? = nil
    ) -> ScriptedADBPeer.Exchange {
        .init(steps: [host("host:transport-id:9"), host("sync:")] + steps,
              disconnect: disconnect, expectClientClose: expectClientClose)
    }

    private func request(_ verb: String, _ path: String) -> Data {
        request(verb, Data(path.utf8))
    }

    private func request(_ verb: String, _ path: Data) -> Data {
        Data(verb.utf8) + bytes(UInt32(path.count)) + path
    }

    private func v2(
        _ verb: String, error: UInt32 = 0, mode: UInt32 = 0, size: UInt64 = 0, time: Int64 = 0,
        changedAt: Int64 = 150, name: Data? = nil
    ) -> Data {
        var packet = Data(verb.utf8)
        packet.append(bytes(error))
        packet.append(bytes(UInt64(27)))
        packet.append(bytes(UInt64(87)))
        packet.append(bytes(mode))
        packet.append(Data(count: 12)) // link count, UID, GID
        packet.append(bytes(size))
        packet.append(bytes(Int64(100)))
        packet.append(bytes(time))
        packet.append(bytes(changedAt))
        if let name { packet.append(bytes(UInt32(name.count))); packet.append(name) }
        return packet
    }

    private func v1(_ verb: String, mode: UInt32 = 0, size: UInt32 = 0, time: UInt32 = 0, name: Data? = nil) -> Data {
        var packet = Data(verb.utf8) + bytes(mode) + bytes(size) + bytes(time)
        if let name { packet.append(bytes(UInt32(name.count))); packet.append(name) }
        return packet
    }

    private func bytes<T: FixedWidthInteger>(_ number: T) -> Data {
        withUnsafeBytes(of: number.littleEndian) { Data($0) }
    }
}
