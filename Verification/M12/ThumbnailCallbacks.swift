
import ImageIO

// Redirect the platform's staging directory only. The request, tasks, ADB
// stream, decoders, and cleanup run through the production callback.
private enum M12Staging {
    static var directory: URL?
}

struct NSFileProviderManager {
    init?(for domain: NSFileProviderDomain) {}
    func temporaryDirectoryURL() throws -> URL { try XCTUnwrap(M12Staging.directory) }
    func signalEnumerator(for identifier: NSFileProviderItemIdentifier) async throws {
        XCTFail("The thumbnail replay unexpectedly signaled \(identifier.rawValue)")
    }
}

/// Keeps the test renderer suspended across cancellation, as a synchronous
/// system decoder could be. Each gate is assigned to one fixture payload.
private actor M12RenderGate {
    let payload: Data
    let entered: XCTestExpectation
    private var held = false
    private var opened = false
    private var continuation: CheckedContinuation<Void, Never>?

    init(payload: Data, entered: XCTestExpectation) {
        self.payload = payload
        self.entered = entered
    }

    func hold(_ bytes: Data) async {
        guard bytes == payload, !held, !opened else { return }
        held = true
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            entered.fulfill()
        }
    }

    func open() {
        opened = true
        continuation?.resume()
        continuation = nil
    }
}

extension ADBFileSystemTests {
    func testM12ExtensionCancellationFallbackAndIndependentThumbnail() async throws {
        let photo = try M12ImageFixtures.solidImage(red: 0, green: 0.6, blue: 1)
        let replacement = try M12ImageFixtures.solidImage(red: 1, green: 0.6, blue: 0)
        let jpeg = try M12ImageFixtures.solidImage(red: 1, green: 0.2, blue: 0.4, type: .jpeg,
                                                 width: 640, height: 480)
        let corrupt = Data(jpeg.dropLast(6))
        let missingScan: Data
        if let path = ProcessInfo.processInfo.environment["ADB_M12_DAMAGED_JPEG"] {
            missingScan = try Data(contentsOf: URL(fileURLWithPath: path))
        } else {
            missingScan = try M12ImageFixtures.missingJPEGScan(jpeg)
        }
        let partialPNG = try M12ImageFixtures.incompletePixelStream(photo)
        let superseded = try M12ImageFixtures.incompletePixelStream(replacement)
        let heldDecoder = expectation(description: "The cancellable decoder holds its original")
        let oldDecoder = expectation(description: "The undecodable original reached local generation")
        let cancellationGate = M12RenderGate(payload: photo, entered: heldDecoder)
        let replacementGate = M12RenderGate(payload: superseded, entered: oldDecoder)
        let root = "/storage/emulated/0"
        let flags = "stat_v2,ls_v2"
        let refresh = storageRefresh(withCard: false)
        let parents = ["/storage", "/storage/emulated", root].map {
            step(request("LST2", $0), v2("LST2", mode: 0o40555))
        }

        func stats(_ filename: String, size: Int, time: Int64 = 0) -> [Step] {
            parents + [step(request("LST2", "\(root)/\(filename)"), v2("LST2", mode: 0o100444, size: UInt64(size), time: time))]
        }

        func completedStage(_ filename: String, payload: Data, time: Int64 = 0) -> [ScriptedADBPeer.Exchange] {
            let stat = stats(filename, size: payload.count, time: time)
            let packets = stride(from: 0, to: payload.count, by: 65_536).reduce(into: Data()) { stream, offset in
                stream.append(dataPacket(payload[offset..<min(offset + 65_536, payload.count)]))
            }
            let receive = step(request("RECV", "\(root)/\(filename)"), packets + donePacket)
            return refresh + storageSync(stat + [receive] + stat, flags: flags) + refresh
        }

        let streaming = expectation(description: "ADB began streaming the cancellable original")
        let closed = expectation(description: "Cancellation closed the thumbnail socket")
        var stalled = step(request("RECV", "\(root)/photo.png"), dataPacket(photo.prefix(12)))
        stalled.didReceive = { streaming.fulfill() }
        var exchanges = refresh + storageSync(stats("photo.png", size: photo.count) + [stalled],
                                              flags: flags, expectClientClose: closed)
        exchanges += completedStage("photo.png", payload: photo)
        exchanges += completedStage("photo.png", payload: photo)
        exchanges += refresh + storageSync(stats("photo.png", size: photo.count), flags: flags)
        exchanges += completedStage("broken.jpg", payload: corrupt)
        exchanges += refresh + storageSync(stats("broken.jpg", size: corrupt.count), flags: flags)
        exchanges += completedStage("missing-scan.jpg", payload: missingScan)
        exchanges += refresh + storageSync(stats("missing-scan.jpg", size: missingScan.count), flags: flags)
        exchanges += completedStage("photo.png", payload: photo)
        exchanges += refresh + storageSync(stats("photo.png", size: photo.count), flags: flags)
        exchanges += completedStage("photo.png", payload: photo)
        let newStats = stats("photo.png", size: replacement.count, time: 43)
        exchanges += refresh + storageSync(newStats, flags: flags)
        exchanges += completedStage("photo.png", payload: replacement, time: 43)
        exchanges += refresh + storageSync(newStats, flags: flags)
        exchanges += completedStage("partial.png", payload: partialPNG)
        exchanges += refresh + storageSync(stats("partial.png", size: partialPNG.count), flags: flags)
        exchanges += completedStage("superseded.png", payload: superseded)
        let restoredStats = stats("superseded.png", size: photo.count, time: 43)
        exchanges += refresh + storageSync(restoredStats, flags: flags)
        exchanges += refresh + storageSync(restoredStats, flags: flags)
        exchanges += completedStage("superseded.png", payload: photo, time: 43)
        exchanges += refresh + storageSync(restoredStats, flags: flags)
        let linkReplacement = stats("blocked.jpg", size: photo.count, time: 44)
        exchanges += refresh + storageSync(linkReplacement, flags: flags)
        exchanges += completedStage("blocked.jpg", payload: photo, time: 44)
        exchanges += refresh + storageSync(linkReplacement, flags: flags)
        let peer = try ScriptedADBPeer(exchanges)

        var fixture: AndroidBrowseState.Snapshot?
        try await withStorageBrowser(on: peer, seed: { state, device in
            _ = state.migrateToStorageView()
            let volumes = try ADBStorageVolume.parse(Data(self.inventory(withCard: false).utf8))
            let mount = try XCTUnwrap(state.recordVolumes(for: device, mounts: volumes.map { ($0, self.storageDirectory) }).items.first)
            let fixtureFiles = [
                ("photo.png", photo), ("broken.jpg", corrupt), ("missing-scan.jpg", missingScan),
                ("partial.png", partialPNG), ("superseded.png", superseded)
            ]
            let entries = fixtureFiles.map { name, bytes in
                ADBDirectoryEntry(name: Data(name.utf8), metadata: ADBFileMetadata(
                    mode: 0o100444, size: UInt64(bytes.count), modificationTime: 0, changeTime: 150,
                    filesystem: 27, inode: 87))
            }
            fixture = try state.recordContents(of: mount, entries: entries + [
                ADBDirectoryEntry(name: Data("blocked.jpg".utf8), metadata: self.storageLink),
                ADBDirectoryEntry(name: Data("untouched".utf8), metadata: self.storageLink)
            ])
        }) { _, _, store, devices, _ in
            AndroidDevicesLocation.fixture = (store, devices)
            let directory = store.url.deletingLastPathComponent().appendingPathComponent("staging")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            M12Staging.directory = directory
            defer {
                M12Staging.directory = nil
                AndroidDevicesLocation.fixture = nil
            }
            let domain = NSFileProviderDomain(identifier: .init(rawValue: "m12-fixture"), displayName: "M12 fixture")
            let provider = FileProviderExtension(domain: domain) { url, size in
                let bytes = try Data(contentsOf: url)
                await cancellationGate.hold(bytes)
                await replacementGate.hold(bytes)
                return try await MediaThumbnail.render(url, size: size)
            }
            let items = try XCTUnwrap(fixture).items
            let original = try XCTUnwrap(items.first { $0.filename == "photo.png" })
            let ids = try ["photo.png", "broken.jpg", "blocked.jpg", "superseded.png", "missing-scan.jpg"].map { filename in
                let item = try XCTUnwrap(items.first { $0.filename == filename })
                return NSFileProviderItemIdentifier(item.id)
            }
            let size = CGSize(width: 32, height: 24)

            let cancelled = expectation(description: "The cancelled batch completed")
            let request = provider.fetchThumbnails(for: [ids[0]], requestedSize: size) { _, _, _ in
                XCTFail("Cancelled work published a thumbnail")
            } completionHandler: { error in
                XCTAssertEqual((error as? CocoaError)?.code, .userCancelled)
                cancelled.fulfill()
            }
            await fulfillment(of: [streaming], timeout: 3)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).count, 1)
            request.cancel()
            await fulfillment(of: [closed, cancelled], timeout: 3)
            try await m12AwaitEmptyStage(directory)

            let decoderCancelled = expectation(description: "Global cancellation does not wait for the decoder")
            decoderCancelled.assertForOverFulfill = true
            let decoding = provider.fetchThumbnails(for: [ids[0]], requestedSize: size) { _, _, _ in
                XCTFail("Cancelled decoder published an item callback")
            } completionHandler: { error in
                XCTAssertEqual((error as? CocoaError)?.code, .userCancelled)
                decoderCancelled.fulfill()
            }
            await fulfillment(of: [heldDecoder], timeout: 3)
            decoding.cancel()
            await fulfillment(of: [decoderCancelled], timeout: 1)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).count, 1)

            let independentItem = expectation(description: "Another batch renders a valid thumbnail while the decoder is held")
            let independentBatch = expectation(description: "The independent batch completed")
            _ = provider.fetchThumbnails(for: [ids[0]], requestedSize: size) { id, data, error in
                XCTAssertEqual(id, ids[0])
                XCTAssertNotNil(data)
                XCTAssertNil(error)
                independentItem.fulfill()
            } completionHandler: { error in
                XCTAssertNil(error)
                independentBatch.fulfill()
            }
            await fulfillment(of: [independentItem, independentBatch], timeout: 4, enforceOrder: true)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).count, 1)
            await cancellationGate.open()
            try await m12AwaitEmptyStage(directory)

            for corruptedID in [ids[1], ids[4]] {
                let corruptCompleted = expectation(description: "Corrupt JPEG uses the normal icon")
                let corruptBatch = expectation(description: "Corrupt JPEG batch completed")
                _ = provider.fetchThumbnails(for: [corruptedID], requestedSize: size) { id, data, error in
                    XCTAssertEqual(id, corruptedID)
                    XCTAssertNil(data)
                    XCTAssertNil(error)
                    corruptCompleted.fulfill()
                } completionHandler: { error in
                    XCTAssertNil(error)
                    corruptBatch.fulfill()
                }
                await fulfillment(of: [corruptCompleted, corruptBatch], timeout: 4, enforceOrder: true)
                try await m12AwaitEmptyStage(directory)
            }

            let mixedItems = expectation(description: "Both items in the mixed batch completed")
            mixedItems.expectedFulfillmentCount = 2
            let mixedBatch = expectation(description: "The mixed batch completed after its items")
            var thumbnails: [NSFileProviderItemIdentifier: Bool] = [:]
            var oldThumbnail: Data?
            let mixed = provider.fetchThumbnails(for: [ids[2], ids[0]], requestedSize: size) { id, data, error in
                XCTAssertNil(error)
                XCTAssertNil(thumbnails.updateValue(data != nil, forKey: id))
                if let data, let source = CGImageSourceCreateWithData(data as CFData, nil) {
                    oldThumbnail = data
                    let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
                    XCTAssertEqual(image?.width, 32)
                    XCTAssertEqual(image?.height, 16)
                }
                mixedItems.fulfill()
            } completionHandler: { error in
                XCTAssertNil(error)
                XCTAssertEqual(thumbnails, [ids[2]: false, ids[0]: true])
                mixedBatch.fulfill()
            }
            await fulfillment(of: [mixedItems, mixedBatch], timeout: 5, enforceOrder: true)
            XCTAssertEqual(mixed.completedUnitCount, 2)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])

            let rejected = expectation(description: "The original changed before the final metadata check")
            let staleBatch = expectation(description: "The stale item did not fail the entire batch")
            _ = provider.fetchThumbnails(for: [ids[0]], requestedSize: size) { _, data, error in
                XCTAssertNil(data)
                XCTAssertEqual((error as NSError?)?.domain, NSFileProviderErrorDomain)
                XCTAssertEqual((error as NSError?)?.code, NSFileProviderError.versionNoLongerAvailable.rawValue)
                rejected.fulfill()
            } completionHandler: { error in
                XCTAssertNil(error)
                staleBatch.fulfill()
            }
            await fulfillment(of: [rejected, staleBatch], timeout: 4, enforceOrder: true)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])

            let updated = expectation(description: "A new request uses the replacement version")
            let updatedBatch = expectation(description: "The replacement batch completed")
            _ = provider.fetchThumbnails(for: [ids[0]], requestedSize: size) { _, data, error in
                XCTAssertNil(error)
                XCTAssertNotNil(data)
                XCTAssertNotEqual(data, oldThumbnail)
                updated.fulfill()
            } completionHandler: { error in
                XCTAssertNil(error)
                updatedBatch.fulfill()
            }
            await fulfillment(of: [updated, updatedBatch], timeout: 4, enforceOrder: true)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])

            let browser = try provider.browser.get()
            do {
                try await browser.withCurrentVersion(of: original.id, version: original.contentVersion) {
                    XCTFail("An already rendered thumbnail was handed off after its version was superseded")
                }
                XCTFail("A superseded thumbnail version was accepted at handoff")
            } catch {
                XCTAssertEqual(error as? ADBFileError, .contentsChanged)
            }
            let published = await browser.publishedItems(for: [original.id])
            let current = try XCTUnwrap(published[original.id])
            let handoff = expectation(description: "The current version is delivered from the browser actor")
            try await browser.withCurrentVersion(of: current.id, version: current.contentVersion) {
                handoff.fulfill()
            }
            await fulfillment(of: [handoff], timeout: 1)

            let partial = NSFileProviderItemIdentifier(try XCTUnwrap(items.first { $0.filename == "partial.png" }).id)
            let partialFallback = expectation(description: "A stable PNG with an incomplete pixel stream falls back")
            let partialBatch = expectation(description: "Incomplete pixel data completes normally")
            _ = provider.fetchThumbnails(for: [partial], requestedSize: size) { id, data, error in
                XCTAssertEqual(id, partial)
                XCTAssertNil(data)
                XCTAssertNil(error)
                partialFallback.fulfill()
            } completionHandler: { error in
                XCTAssertNil(error)
                partialBatch.fulfill()
            }
            await fulfillment(of: [partialFallback, partialBatch], timeout: 4, enforceOrder: true)
            try await m12AwaitEmptyStage(directory)

            let staleFallback = expectation(description: "A stale no-thumbnail result fails with a version error")
            let fallbackBatch = expectation(description: "The stale result leaves the batch usable")
            _ = provider.fetchThumbnails(for: [ids[3]], requestedSize: size) { id, data, error in
                XCTAssertEqual(id, ids[3])
                XCTAssertNil(data)
                XCTAssertEqual((error as NSError?)?.domain, NSFileProviderErrorDomain)
                XCTAssertEqual((error as NSError?)?.code, NSFileProviderError.versionNoLongerAvailable.rawValue)
                staleFallback.fulfill()
            } completionHandler: { error in
                XCTAssertNil(error)
                fallbackBatch.fulfill()
            }
            await fulfillment(of: [oldDecoder], timeout: 3)
            do {
                let fresh = try await provider.fixtureLiveWork { try await browser.item(for: ids[3].rawValue) }
                XCTAssertEqual(fresh.metadata.size, UInt64(photo.count))
            } catch {
                await replacementGate.open()
                throw error
            }
            await replacementGate.open()
            await fulfillment(of: [staleFallback, fallbackBatch], timeout: 4, enforceOrder: true)
            try await m12AwaitEmptyStage(directory)

            let restored = expectation(description: "A later request renders the formerly undecodable item")
            let restoredBatch = expectation(description: "The restored batch completed")
            _ = provider.fetchThumbnails(for: [ids[3]], requestedSize: size) { id, data, error in
                XCTAssertEqual(id, ids[3])
                XCTAssertNil(error)
                XCTAssertNotNil(data)
                restored.fulfill()
            } completionHandler: { error in
                XCTAssertNil(error)
                restoredBatch.fulfill()
            }
            await fulfillment(of: [restored, restoredBatch], timeout: 4, enforceOrder: true)
            try await m12AwaitEmptyStage(directory)

            let untouched = try XCTUnwrap(items.first { $0.filename == "untouched" })
            try await checkQueuedLinkReplacement(provider: provider, initialWorkers: [ids[0], ids[1]], link: ids[2],
                                                  sibling: .init(untouched.id), directory: directory, size: size)
        }
    }

    private func checkQueuedLinkReplacement(provider: FileProviderExtension, initialWorkers: [NSFileProviderItemIdentifier],
                                            link: NSFileProviderItemIdentifier, sibling: NSFileProviderItemIdentifier,
                                            directory: URL, size: CGSize) async throws {
        let firstResult = expectation(description: "The batch pinned its items and started delivering")
        let complete = expectation(description: "Changed and unchanged links completed")
        let gate = DispatchGroup()
        gate.enter()
        // The first two regular files fail locally before ADB. Holding the first
        // error callback leaves the link queued and the browser free to publish.
        M12Staging.directory = directory.appendingPathComponent("absent")
        defer { M12Staging.directory = directory }
        var delivered = Set<NSFileProviderItemIdentifier>()
        let progress = provider.fetchThumbnails(for: initialWorkers + [link, sibling], requestedSize: size) { id, data, error in
            XCTAssertNil(data)
            XCTAssertTrue(delivered.insert(id).inserted)
            if initialWorkers.contains(id) {
                XCTAssertNotNil(error)
                if delivered.count == 1 {
                    firstResult.fulfill()
                    XCTAssertEqual(gate.wait(timeout: .now() + 5), .success)
                }
            } else if id == link {
                XCTAssertEqual((error as NSError?)?.domain, NSFileProviderErrorDomain)
                XCTAssertEqual((error as NSError?)?.code, NSFileProviderError.versionNoLongerAvailable.rawValue)
            } else {
                XCTAssertEqual(id, sibling)
                XCTAssertNil(error)
            }
        } completionHandler: { error in
            XCTAssertNil(error)
            complete.fulfill()
        }
        do {
            defer { gate.leave() }
            await fulfillment(of: [firstResult], timeout: 3)
            let replacement = try await provider.fixtureLiveWork {
                try await provider.browser.get().item(for: link.rawValue)
            }
            XCTAssertEqual(replacement.metadata.kind, .regularFile)
        }
        await fulfillment(of: [complete], timeout: 4)
        XCTAssertEqual(delivered, Set(initialWorkers + [link, sibling]))
        XCTAssertEqual(progress.completedUnitCount, 4)

        M12Staging.directory = directory
        let retry = expectation(description: "A new request gets the regular photo at the old link's path")
        _ = provider.fetchThumbnails(for: [link], requestedSize: size) { id, data, error in
            XCTAssertEqual(id, link)
            XCTAssertNil(error)
            XCTAssertNotNil(data)
        } completionHandler: { error in
            XCTAssertNil(error)
            retry.fulfill()
        }
        await fulfillment(of: [retry], timeout: 4)
        try await m12AwaitEmptyStage(directory)
    }

    private func m12AwaitEmptyStage(_ directory: URL) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while try !FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty,
              ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
    }
}
