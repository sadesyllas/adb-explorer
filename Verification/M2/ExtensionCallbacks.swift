
extension ADBFileSystemTests {
    func testSleepProviderColdCallbacksDeclineLiveWorkWithAReachableListener() async throws {
        let peer = try ScriptedADBPeer([])
        try await m2ProviderFixture(peer) { provider, file, deviceID, changes, _ in
            let request = NSFileProviderRequest()
            let directory = try provider.enumerator(for: deviceID, request: request)
            let working = try provider.enumerator(for: .workingSet, request: request)
            let page = NSFileProviderPage(NSFileProviderPage.initialPageSortedByName as Data)
            let anchor = NSFileProviderSyncAnchor(Data(DeviceFolderState.emptyAnchor.utf8))
            let calls = expectation(description: "Cold File Provider completed every repeated callback")
            calls.expectedFulfillmentCount = 8 * 9 + 1
            _ = provider.item(for: deviceID, request: request) { item, error in
                XCTAssertNotNil(item)
                XCTAssertNil(error)
                calls.fulfill()
            }
            for _ in 0..<8 {
                _ = provider.item(for: file.itemIdentifier, request: request) { item, error in
                    XCTAssertNil(item)
                    self.m2ExpectPaused(error)
                    calls.fulfill()
                }
                for enumerator in [directory, working] {
                    let observer = M2PausedObserver {
                        self.m2ExpectPaused($0)
                        calls.fulfill()
                    }
                    enumerator.enumerateItems(for: observer, startingAt: page)
                    let enumerateChanges = try XCTUnwrap(enumerator.enumerateChanges)
                    enumerateChanges(observer, anchor)
                    enumerator.currentSyncAnchor?(completionHandler: { anchor in
                        XCTAssertNil(anchor)
                        calls.fulfill()
                    })
                }
                _ = provider.fetchThumbnails(for: [file.itemIdentifier], requestedSize: .init(width: 32, height: 32)) { _, _, _ in
                    XCTFail("A cold provider returned a thumbnail")
                } completionHandler: { error in
                    self.m2ExpectPaused(error)
                    calls.fulfill()
                }
                _ = provider.fetchContents(for: file.itemIdentifier, version: nil, request: request) { url, item, error in
                    XCTAssertNil(url)
                    XCTAssertNil(item)
                    self.m2ExpectPaused(error)
                    calls.fulfill()
                }
            }
            await fulfillment(of: [calls], timeout: 1)
            await m2CheckPausedWrites(provider: provider, file: file)
            XCTAssertTrue(changes.withLock { $0.isEmpty })
        }
    }

    func testSleepProviderCancelsAnExistingEnumeratorAndIgnoresAStaleHostReply() async throws {
        let pendingGrant = expectation(description: "The first host received the authorization query")
        let delayedReply = OSAllocatedUnfairLock(initialState: Optional<((Bool) -> Void)>.none)
        let active = expectation(description: "The second authorization reached the loopback socket")
        let closed = expectation(description: "The provider closed its pending enumeration socket")
        var held = host("host:devices-l", response: "")
        held.didReceive = { active.fulfill() }
        let stalled = ScriptedADBPeer.Exchange(steps: [held], expectClientClose: closed)
        let peer = try ScriptedADBPeer([stalled] + storageRefresh(withCard: false))
        try await m2ProviderFixture(peer) { provider, file, deviceID, changes, _ in
            let request = NSFileProviderRequest()
            let directory = try provider.enumerator(for: deviceID, request: request)
            let obsolete = try await m2Connect(provider, host: M2FixtureHost { _, reply in
                delayedReply.withLock { $0 = reply }
                pendingGrant.fulfill()
            })
            let stale = expectation(description: "Host loss finishes metadata before the obsolete reply")
            _ = provider.item(for: file.itemIdentifier, request: request) { item, error in
                XCTAssertNil(item)
                self.m2ExpectPaused(error)
                stale.fulfill()
            }
            await fulfillment(of: [pendingGrant], timeout: 1)
            obsolete.connection.invalidate()
            await fulfillment(of: [stale], timeout: 1)

            let awake = try await m2Connect(provider)
            let lateReply = delayedReply.withLock { reply in
                defer { reply = nil }
                return reply
            }
            try XCTUnwrap(lateReply)(true)
            let replayed = expectation(description: "A second registration on the same connection was declined")
            awake.register { accepted in
                XCTAssertFalse(accepted)
                replayed.fulfill()
            }
            await fulfillment(of: [replayed], timeout: 1)

            let paused = expectation(description: "An existing enumerator returned no anchor at revocation")
            directory.currentSyncAnchor?(completionHandler: { anchor in
                XCTAssertNil(anchor)
                paused.fulfill()
            })
            await fulfillment(of: [active], timeout: 2)
            awake.connection.invalidate()
            await fulfillment(of: [closed, paused], timeout: 2)
            XCTAssertTrue(changes.withLock { $0.isEmpty })

            let resumed = try await m2Connect(provider)
            defer { resumed.connection.invalidate() }
            let refreshed = expectation(description: "The same enumerator uses a fresh grant")
            let observer = M6ItemsObserver { result in
                switch result {
                case .success(let items): XCTAssertEqual(items.map(\.filename), ["Internal Storage"])
                case .failure(let error): XCTFail("Resume failed: \(error)")
                }
                refreshed.fulfill()
            }
            directory.enumerateItems(for: observer, startingAt: .init(NSFileProviderPage.initialPageSortedByName as Data))
            await fulfillment(of: [refreshed], timeout: 3)
        }
    }

    @MainActor
    func testSleepProviderChecksTheMenuEpochBeforeAndAfterAutomaticResume() async throws {
        let peer = try ScriptedADBPeer(storageRefresh(withCard: false))
        try await m2ProviderFixture(peer) { provider, file, deviceID, changes, directory in
            let activity = try M2HostActivity()
            let session = try XCTUnwrap(activity.state.sessionID)
            let store = DeviceFolderStore(url: directory.appendingPathComponent("devices.json"))
            let host = M2MenuVerification.fixtureHost(store: store, session: session, activity: activity)
            let connection = try await m2Connect(provider, host: host, session: session)
            defer { connection.connection.invalidate() }
            activity.pauseAndWake()

            // Deliberately leave XPC connected to replay a Finder request
            // that arrives before the provider learns the host has paused.
            for afterScreenWake in [false, true] {
                if afterScreenWake { try activity.screenWake() }
                let late = expectation(description: "The production menu host denied its obsolete session")
                _ = provider.item(for: file.itemIdentifier, request: NSFileProviderRequest()) { item, error in
                    XCTAssertNil(item)
                    self.m2ExpectPaused(error)
                    late.fulfill()
                }
                await fulfillment(of: [late], timeout: 1)
                XCTAssertTrue(changes.withLock { $0.isEmpty })
            }

            let resumed = try XCTUnwrap(activity.state.sessionID)
            XCTAssertNotEqual(resumed, session)
            let freshHost = M2MenuVerification.fixtureHost(store: store, session: resumed, activity: activity)
            let fresh = try await m2Connect(provider, host: freshHost, session: resumed)
            defer { fresh.connection.invalidate() }
            let enumerator = try provider.enumerator(for: deviceID, request: NSFileProviderRequest())
            let refreshed = expectation(description: "A fresh automatic wake grant admitted Finder work")
            let observer = M6ItemsObserver { result in
                switch result {
                case .success(let items): XCTAssertEqual(items.map(\.filename), ["Internal Storage"])
                case .failure(let error): XCTFail("Automatic resume failed: \(error)")
                }
                refreshed.fulfill()
            }
            enumerator.enumerateItems(for: observer, startingAt: .init(NSFileProviderPage.initialPageSortedByName as Data))
            await fulfillment(of: [refreshed], timeout: 3)
        }
    }

    func testSleepProviderInterruptsAnUploadAndRetriesTheOriginalMacData() async throws {
        let name = "Fixture"
        let bytes = Data("Retained Mac edit".utf8)
        let published = OSAllocatedUnfairLock(initialState: Data())
        let streamReached = expectation(description: "The phone began receiving the staged upload")
        let streamClosed = expectation(description: "The provider cancelled the upload socket")
        let interrupted = m6SaveAfterMove(named: name, bytes: bytes, published: published,
                                          heldAcknowledgement: (streamReached, streamClosed))
        let retry = m6SaveAfterMove(named: name, bytes: bytes, published: published)
        let peer = try ScriptedADBPeer(interrupted + retry)

        try await m2ProviderFixture(peer, changeTime: 151) { provider, file, _, changes, directory in
            let url = directory.appendingPathComponent("Mac-edit")
            try bytes.write(to: url)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 42)], ofItemAtPath: url.path)
            let awake = try await m2Connect(provider)
            let stopped = expectation(description: "The interrupted mutation returned a retryable error")
            _ = provider.modifyItem(file, baseVersion: file.itemVersion, changedFields: [.contents], contents: url,
                                    options: [], request: NSFileProviderRequest()) { item, _, _, error in
                XCTAssertNil(item)
                self.m2ExpectPaused(error)
                stopped.fulfill()
            }
            await fulfillment(of: [streamReached], timeout: 3)
            awake.connection.invalidate()
            await fulfillment(of: [streamClosed, stopped], timeout: 2)
            XCTAssertEqual(try Data(contentsOf: url), bytes)
            XCTAssertTrue(published.withLock { $0.isEmpty })
            XCTAssertTrue(changes.withLock { $0.isEmpty })

            let resumed = try await m2Connect(provider)
            defer { resumed.connection.invalidate() }
            let retried = expectation(description: "A fresh request publishes the preserved Mac edit")
            _ = provider.modifyItem(file, baseVersion: file.itemVersion, changedFields: [.contents], contents: url,
                                    options: [], request: NSFileProviderRequest()) { item, _, _, error in
                XCTAssertNil(error)
                XCTAssertEqual(item?.itemIdentifier, file.itemIdentifier)
                retried.fulfill()
            }
            await fulfillment(of: [retried], timeout: 5)
            XCTAssertEqual(published.withLock { $0 }, bytes)
        }
    }

    func testSleepProviderCompletesAThumbnailBatchWhileTheDecoderUnwinds() async throws {
        let path = "/storage/emulated/0/Fixture"
        let payload = Data("image".utf8)
        let refresh = storageRefresh(withCard: false)
        let stat = ["/storage", "/storage/emulated", "/storage/emulated/0"].map {
            step(request("LST2", $0), v2("LST2", mode: 0o40555))
        } + [step(request("LST2", path), v2("LST2", mode: 0o100444, size: UInt64(payload.count)))]
        let receive = step(request("RECV", path), dataPacket(payload) + donePacket)
        let peer = try ScriptedADBPeer(refresh + storageSync(stat + [receive] + stat, flags: "stat_v2,ls_v2") + refresh)
        let decoding = expectation(description: "The renderer is holding the staged original")
        let rendered = expectation(description: "The revoked renderer can safely return")
        let (release, renderer) = AsyncStream<Void>.makeStream()
        defer { renderer.finish() }

        try await m2ProviderFixture(peer, render: { url, _ in
            XCTAssertEqual(try Data(contentsOf: url), payload)
            decoding.fulfill()
            // Model a decoder that finishes its current local step even after
            // cancellation. The terminal batch callback cannot wait for this.
            await withCheckedContinuation { continuation in
                Task.detached {
                    for await _ in release {}
                    continuation.resume()
                }
            }
            rendered.fulfill()
            return nil
        }) { provider, file, _, changes, directory in
            let awake = try await m2Connect(provider)
            let completed = expectation(description: "Host revocation completed the thumbnail batch")
            _ = provider.fetchThumbnails(for: [file.itemIdentifier], requestedSize: .init(width: 32, height: 32)) { _, _, _ in
                XCTFail("A revoked decoder published a thumbnail")
            } completionHandler: { error in
                self.m2ExpectPaused(error)
                completed.fulfill()
            }
            await fulfillment(of: [decoding], timeout: 3)
            awake.connection.invalidate()
            await fulfillment(of: [completed], timeout: 1)
            renderer.finish()
            await fulfillment(of: [rendered], timeout: 1)
            let deadline = ContinuousClock.now + .seconds(1)
            while try FileManager.default.contentsOfDirectory(atPath: directory.path).contains(where: {
                $0.hasPrefix("ADBExplorer-fetch-")
            }), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: directory.path).contains {
                $0.hasPrefix("ADBExplorer-fetch-")
            })
            XCTAssertTrue(changes.withLock { $0.isEmpty })
        }
    }

    private func m2ProviderFixture(
        _ peer: ScriptedADBPeer, changeTime: Int64 = 150,
        render: @escaping @Sendable (URL, MediaThumbnail.Size) async throws -> MediaThumbnail.Frame? = { _, _ in
            XCTFail("A paused callback reached the renderer")
            return nil
        },
        run: (FileProviderExtension, AndroidFileProviderItem, NSFileProviderItemIdentifier,
              OSAllocatedUnfairLock<[NSFileProviderItemIdentifier]>, URL) async throws -> Void
    ) async throws {
        let volume = try XCTUnwrap(ADBStorageVolume.parse(Data(inventory(withCard: false).utf8)).first)
        try await withStorageBrowser(on: peer, seed: { state, device in
            _ = state.migrateToStorageView()
            let mount = try XCTUnwrap(state.recordVolumes(for: device, mounts: [(volume, self.storageDirectory)]).items.first)
            let entry = ADBFileMetadata(mode: 0o100444, size: 5, modificationTime: 0, changeTime: changeTime,
                                        filesystem: 27, inode: 87)
            _ = try state.recordContents(of: mount, entries: [.init(name: Data("Fixture".utf8), metadata: entry)])
            _ = state.recordWorkingSet(on: [device])
        }) { _, before, store, devices, device in
            AndroidDevicesLocation.fixture = (store, devices)
            defer { AndroidDevicesLocation.fixture = nil }
            let domain = NSFileProviderDomain(identifier: .init("sleep-provider-fixture"), displayName: "Sleep provider fixture")
            let changes = OSAllocatedUnfairLock(initialState: [NSFileProviderItemIdentifier]())
            let provider = FileProviderExtension(domain: domain, signalEnumerator: { identifier in
                changes.withLock { $0.append(identifier) }
            }, listenerVerification: FinderListenerVerification(requirement: "true"), renderThumbnail: render)
            defer { provider.invalidate() }
            let rootID = AndroidBrowseState.identifier(deviceID: device)
            let mount = try XCTUnwrap(before.currentSnapshot(for: rootID)?.items.first)
            let file = AndroidFileProviderItem(try XCTUnwrap(before.currentSnapshot(for: mount.id)?.items.first))
            try await run(provider, file, .init(rootID), changes, store.url.deletingLastPathComponent())
        }
    }

    private func m2Connect(_ provider: FileProviderExtension, host: ADBListenerVerificationHost = M2FixtureHost(),
                           session: UUID = UUID()) async throws
        -> M2FixtureConnection {
        let connection = try M2FixtureConnection(provider: provider, host: host, session: session)
        let registered = expectation(description: "The fixture host registered a fresh awake session")
        connection.register { accepted in
            XCTAssertTrue(accepted)
            registered.fulfill()
        }
        await fulfillment(of: [registered], timeout: 2)
        return connection
    }

    private func m2ExpectPaused(_ error: Error?, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual((error as NSError?)?.domain, NSFileProviderErrorDomain, file: file, line: line)
        XCTAssertEqual((error as NSError?)?.code, NSFileProviderError.serverUnreachable.rawValue, file: file, line: line)
    }

    private func m2CheckPausedWrites(provider: FileProviderExtension, file: AndroidFileProviderItem) async {
        let request = NSFileProviderRequest()
        let completed = expectation(description: "Paused create, edit and delete callbacks completed")
        completed.expectedFulfillmentCount = 3
        _ = provider.createItem(basedOn: file, fields: [.filename], contents: nil, options: [], request: request) { item, _, _, error in
            XCTAssertNil(item)
            self.m2ExpectPaused(error)
            completed.fulfill()
        }
        _ = provider.modifyItem(file, baseVersion: file.itemVersion, changedFields: [.filename], contents: nil, options: [],
                                request: request) { item, _, _, error in
            XCTAssertNil(item)
            self.m2ExpectPaused(error)
            completed.fulfill()
        }
        _ = provider.deleteItem(identifier: file.itemIdentifier, baseVersion: file.itemVersion, options: [], request: request) { error in
            self.m2ExpectPaused(error)
            completed.fulfill()
        }
        await fulfillment(of: [completed], timeout: 1)
    }
}

private final class M2PausedObserver: NSObject, NSFileProviderEnumerationObserver, NSFileProviderChangeObserver {
    private let finish: (Error) -> Void

    init(finish: @escaping (Error) -> Void) { self.finish = finish }

    func didEnumerate(_ items: [NSFileProviderItem]) { XCTFail("A paused enumerator published items") }
    func didUpdate(_ updatedItems: [NSFileProviderItem]) { XCTFail("A paused enumerator published changes") }
    func didDeleteItems(withIdentifiers deletedItemIdentifiers: [NSFileProviderItemIdentifier]) {
        XCTFail("A paused enumerator removed cached items")
    }
    func finishEnumerating(upTo nextPage: NSFileProviderPage?) { XCTFail("A paused enumerator finished as a live listing") }
    func finishEnumeratingChanges(upTo anchor: NSFileProviderSyncAnchor, moreComing: Bool) {
        XCTFail("A paused enumerator advanced the anchor")
    }
    func finishEnumeratingWithError(_ error: Error) { finish(error) }
}
