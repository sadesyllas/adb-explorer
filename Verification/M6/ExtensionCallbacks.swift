
import FileProvider
import os

enum AndroidDevicesLocation {
    static var fixture: (AndroidBrowseStore, DeviceFolderStore)?
    static let displayName = ADBKit.AndroidDevicesLocation.displayName

    static func browseStore() throws -> AndroidBrowseStore { try XCTUnwrap(fixture?.0) }
    static func deviceFolderStore() throws -> DeviceFolderStore { try XCTUnwrap(fixture?.1) }
}

extension ADBFileSystemTests {
    func testM6ExtensionMovesWithoutFetchingAndUpdatesBothDirectories() async throws {
        let volume = try XCTUnwrap(ADBStorageVolume.parse(Data(inventory(withCard: false).utf8)).first)
        let targetName = "Folder 'two'"
        let filename = "File 'one'.txt"
        let renamed = "File 'moved'.txt"
        let rootPath = "/storage/emulated/0"
        let reachTarget = storageListing(
            path: Data((rootPath + "/" + targetName).utf8), ancestors: ["/storage", "/storage/emulated", rootPath],
            reply: v2("DNT2", mode: 0o40555, name: Data(".".utf8)) + v2("DONE", name: Data())
        )
        let move = m6MutationReply(output: "5:0:151:1b:87:8124\n") { shell in
            XCTAssertTrue(shell.contains("target='./File '\\''one'\\''.txt'"))
            XCTAssertTrue(shell.contains("target='./File '\\''moved'\\''.txt'"))
            XCTAssertTrue(shell.contains(#"toybox mv -nT -- "$target" "$destination""#))
        }
        let peer = try ScriptedADBPeer(storageRefresh(withCard: false) + reachTarget + move)
        try await withStorageBrowser(on: peer, seed: { state, device in
            _ = state.migrateToStorageView()
            let root = try XCTUnwrap(state.recordVolumes(for: device, mounts: [(volume, self.storageDirectory)]).items.first)
            let listing = try state.recordContents(of: root, entries: [
                .init(name: Data(filename.utf8), metadata: self.storageFile),
                .init(name: Data(targetName.utf8), metadata: self.storageDirectory)
            ])
            let target = try XCTUnwrap(listing.items.first { $0.filename == targetName })
            _ = try state.recordContents(of: target, entries: [])
            _ = state.recordWorkingSet(on: [device])
        }) { _, before, store, devices, device in
            let deviceID = AndroidBrowseState.identifier(deviceID: device)
            let root = try XCTUnwrap(before.currentSnapshot(for: deviceID)?.items.first)
            let sourceFolder = try XCTUnwrap(before.currentSnapshot(for: root.id))
            let original = try XCTUnwrap(sourceFolder.items.first { $0.filename == filename })
            let target = try XCTUnwrap(sourceFolder.items.first { $0.filename == targetName })
            let targetFolder = try XCTUnwrap(before.currentSnapshot(for: target.id))
            let item = AndroidFileProviderItem(original)
            XCTAssertTrue(item.capabilities.contains([.allowsRenaming, .allowsReparenting]))
            AndroidDevicesLocation.fixture = (store, devices)
            defer { AndroidDevicesLocation.fixture = nil }
            let domain = NSFileProviderDomain(identifier: .init(rawValue: "m6-move-fixture"), displayName: "M6 move fixture")
            let signaled = expectation(description: "Both folders and working set signalled")
            signaled.expectedFulfillmentCount = 3
            let signals = OSAllocatedUnfairLock(initialState: Set<NSFileProviderItemIdentifier>())
            let provider = FileProviderExtension(domain: domain, signalEnumerator: { identifier in
                _ = signals.withLock { $0.insert(identifier) }
                signaled.fulfill()
            }) { _, _ in nil }
            let completion = expectation(description: "Move callback confirmed")
            let template = M6MoveTemplate(itemIdentifier: item.itemIdentifier, filename: renamed,
                                          parentItemIdentifier: .init(rawValue: target.id))
            _ = provider.modifyItem(template, baseVersion: item.itemVersion, changedFields: [.filename, .parentItemIdentifier],
                                    contents: nil, options: [], request: NSFileProviderRequest()) { moved, fields, fetch, error in
                XCTAssertNil(error)
                XCTAssertTrue(fields.isEmpty)
                XCTAssertFalse(fetch)
                XCTAssertEqual(moved?.itemIdentifier, item.itemIdentifier)
                XCTAssertEqual(moved?.parentItemIdentifier.rawValue, target.id)
                XCTAssertEqual(moved?.filename, renamed)
                XCTAssertEqual(moved?.itemVersion?.contentVersion, item.itemVersion.contentVersion)
                XCTAssertNotEqual(moved?.itemVersion?.metadataVersion, item.itemVersion.metadataVersion)
                completion.fulfill()
            }
            await fulfillment(of: [completion, signaled], timeout: 5)
            XCTAssertEqual(signals.withLock { $0 }, [.init(rawValue: root.id), .init(rawValue: target.id), .workingSet])
            var after = try store.load()
            let moved = try XCTUnwrap(after.item(for: original.id))
            XCTAssertEqual(moved.filename, renamed)
            XCTAssertEqual(after.changes(for: root.id, from: sourceFolder.anchor)?.removed, [original.id])
            XCTAssertEqual(after.changes(for: target.id, from: targetFolder.anchor)?.updated, [moved])
            _ = after.recordWorkingSet(on: [device])
            XCTAssertEqual(after.workingSetChanges(from: before.currentWorkingSetAnchor)?.updated, [moved])
        }
    }

    func testM6ExtensionOffersPermanentDeleteAndPublishesRemoval() async throws {
        let mount = try XCTUnwrap(ADBStorageVolume.parse(Data(inventory(withCard: false).utf8)).first)
        let fileName = "File 'one'.txt"
        let peer = try ScriptedADBPeer(storageRefresh(withCard: false) + m6MutationReply { shell in
            XCTAssertTrue(shell.contains("target='./File '\\''one'\\''.txt'"))
            XCTAssertTrue(shell.contains(#"rm -- "$target""#))
        })
        try await withStorageBrowser(on: peer, seed: { state, device in
            _ = state.migrateToStorageView()
            let root = try XCTUnwrap(state.recordVolumes(for: device, mounts: [(mount, self.storageDirectory)]).items.first)
            _ = try state.recordContents(of: root, entries: [
                .init(name: Data(fileName.utf8), metadata: self.storageFile),
                .init(name: Data("Sibling.txt".utf8), metadata: self.storageFile)
            ])
            _ = state.recordWorkingSet(on: [device])
        }) { _, before, store, devices, device in
            let deviceID = AndroidBrowseState.identifier(deviceID: device)
            let root = try XCTUnwrap(before.currentSnapshot(for: deviceID)?.items.first)
            let listing = try XCTUnwrap(before.currentSnapshot(for: root.id))
            let original = try XCTUnwrap(listing.items.first { $0.filename == fileName })
            let file = AndroidFileProviderItem(original)
            let rootItem = AndroidFileProviderItem(root)
            XCTAssertTrue(file.capabilities.contains(.allowsDeleting))
            XCTAssertFalse(file.capabilities.contains(.allowsTrashing))
            XCTAssertFalse(rootItem.capabilities.contains(.allowsDeleting))
            XCTAssertFalse(rootItem.capabilities.contains(.allowsRenaming))
            AndroidDevicesLocation.fixture = (store, devices)
            defer { AndroidDevicesLocation.fixture = nil }
            let domain = NSFileProviderDomain(identifier: .init(rawValue: "m6-fixture"), displayName: "M6 fixture")
            let signaled = expectation(description: "Source folder and working set signalled")
            signaled.expectedFulfillmentCount = 2
            let provider = FileProviderExtension(domain: domain, signalEnumerator: { identifier in
                XCTAssertTrue([rootItem.itemIdentifier, .workingSet].contains(identifier))
                signaled.fulfill()
            }) { _, _ in nil }

            let deleted = expectation(description: "Delete callback confirmed")
            _ = provider.deleteItem(identifier: file.itemIdentifier, baseVersion: file.itemVersion, options: [],
                                    request: NSFileProviderRequest()) { error in
                XCTAssertNil(error)
                deleted.fulfill()
            }
            await fulfillment(of: [deleted, signaled], timeout: 5)
            var after = try store.load()
            XCTAssertNil(after.item(for: original.id))
            XCTAssertEqual(after.changes(for: root.id, from: listing.anchor)?.removed, [original.id])
            XCTAssertEqual(after.currentSnapshot(for: root.id)?.items.map(\.filename), ["Sibling.txt"])
            _ = after.recordWorkingSet(on: [device])
            XCTAssertEqual(after.workingSetChanges(from: before.currentWorkingSetAnchor)?.removed, [original.id])

            let protected = expectation(description: "Volume deletion refused")
            _ = provider.deleteItem(identifier: rootItem.itemIdentifier, baseVersion: rootItem.itemVersion, options: [],
                                    request: NSFileProviderRequest()) { error in
                XCTAssertEqual((error as NSError?)?.code, NSFileProviderError.deletionRejected.rawValue)
                protected.fulfill()
            }
            await fulfillment(of: [protected], timeout: 5)
        }
    }

    func testM6ExtensionHonorsRecursiveDeletionAndRejectsLateChildren() async throws {
        let cases: [(recursive: Bool, nonempty: Bool, cachedChild: Bool)] = [
            (false, false, false), (false, true, true), (false, true, false), (true, true, true)
        ]
        for scenario in cases {
            let denied = scenario.nonempty && !scenario.recursive
            let outcome = m6MutationReply(output: denied ? "rmdir: Directory not empty\n" : "", status: denied ? 1 : 0) { shell in
                if scenario.recursive {
                    XCTAssertTrue(shell.contains(#"find "$target" -xdev -depth -delete"#))
                } else {
                    XCTAssertTrue(shell.contains(#"rmdir -- "$target" || exit 1"#))
                    XCTAssertTrue(shell.contains(#"case "$before" in *:*:*:1b:87:*)"#))
                    XCTAssertFalse(shell.contains(#"find "$target""#))
                }
            }
            try await m6Fixture(storageRefresh(withCard: false) + outcome, directory: true,
                                withChild: scenario.cachedChild) { _, item, root, before, store, _, provider in
                let completion = self.expectation(description: "Directory delete result")
                _ = provider.deleteItem(identifier: item.itemIdentifier, baseVersion: item.itemVersion,
                                        options: scenario.recursive ? [.recursive] : [], request: NSFileProviderRequest()) { error in
                    if denied {
                        XCTAssertEqual((error as NSError?)?.domain, NSFileProviderErrorDomain)
                        XCTAssertEqual((error as NSError?)?.code, NSFileProviderError.directoryNotEmpty.rawValue)
                    } else { XCTAssertNil(error) }
                    completion.fulfill()
                }
                await self.fulfillment(of: [completion], timeout: 5)
                let id = item.itemIdentifier.rawValue
                var after = try store.load()
                XCTAssertEqual(after.item(for: id) != nil, denied)
                if scenario.recursive {
                    let child = try XCTUnwrap(before.currentSnapshot(for: id)?.items.first)
                    XCTAssertNil(after.item(for: child.id))
                    _ = after.recordWorkingSet(on: [root.deviceID])
                    XCTAssertEqual(Set(try XCTUnwrap(after.workingSetChanges(from: before.currentWorkingSetAnchor)).removed), [child.id, id])
                }
            }
        }
    }

    func testM6ExtensionSettlesDeleteReplayAndRestoresRejectedCurrentItem() async throws {
        try await m6Fixture(storageRefresh(withCard: false) + m6MutationReply { _ in }) { _, item, root, _, store, _, provider in
            let first = self.expectation(description: "Deletion confirmed")
            _ = provider.deleteItem(identifier: item.itemIdentifier, baseVersion: item.itemVersion, options: [],
                                    request: NSFileProviderRequest()) { error in
                XCTAssertNil(error)
                first.fulfill()
            }
            await self.fulfillment(of: [first], timeout: 5)
            var state = try store.load()
            let replacement = try state.recordCreated(.init(name: Data("Fixture".utf8), metadata: self.storageFile), in: root)
            try store.save(state)
            XCTAssertNotEqual(replacement.id, item.itemIdentifier.rawValue)
            let reopened = FileProviderExtension(
                domain: .init(identifier: .init(rawValue: "m6-replayed-delete"), displayName: "M6 replay"),
                signalEnumerator: { _ in }
            ) { _, _ in nil }
            let again = self.expectation(description: "Already-retired item acknowledged without ADB")
            _ = reopened.deleteItem(identifier: item.itemIdentifier, baseVersion: item.itemVersion, options: [],
                                    request: NSFileProviderRequest()) { error in
                XCTAssertNil(error)
                again.fulfill()
            }
            await self.fulfillment(of: [again], timeout: 5)
            XCTAssertEqual(try store.load().item(for: replacement.id), replacement)
        }

        for denied in [true, false] {
            let changed = v2("LST2", mode: 0o100444, size: denied ? 5 : 6, changedAt: denied ? 150 : 151)
            let exchanges = storageRefresh(withCard: false) + (denied ? m6MutationReply(status: 21) { _ in } : [])
                + storageRefresh(withCard: false) + m6FileStat("Fixture", reply: changed)
            try await m6Fixture(exchanges) { _, item, _, _, store, _, provider in
                let completion = self.expectation(description: "Deletion rejected with current item")
                let version = denied ? item.itemVersion : NSFileProviderItemVersion(contentVersion: Data([1]), metadataVersion: Data())
                _ = provider.deleteItem(identifier: item.itemIdentifier, baseVersion: version, options: [],
                                        request: NSFileProviderRequest()) { error in
                    let failure = error as NSError?
                    XCTAssertEqual(failure?.domain, NSFileProviderErrorDomain)
                    XCTAssertEqual(failure?.code, NSFileProviderError.deletionRejected.rawValue)
                    let current = failure?.userInfo[NSFileProviderErrorItemKey] as? AndroidFileProviderItem
                    XCTAssertEqual(current?.itemIdentifier, item.itemIdentifier)
                    XCTAssertEqual(current?.documentSize?.intValue, denied ? 5 : 6)
                    completion.fulfill()
                }
                await self.fulfillment(of: [completion], timeout: 5)
                XCTAssertEqual(try store.load().item(for: item.itemIdentifier.rawValue)?.metadata.size, denied ? 5 : 6)
            }
        }
    }

    func testM6ExtensionReportsUnconfirmedAndDisconnectedDeletion() async throws {
        for disconnected in [true, false] {
            let state = disconnected ? [detailedDevices("")] : storageRefresh(withCard: false) + m6MutationReply(lostExit: true) { _ in }
            try await m6Fixture(state) { _, item, _, _, store, _, provider in
                let completion = self.expectation(description: "The removal was not confirmed")
                _ = provider.deleteItem(identifier: item.itemIdentifier, baseVersion: item.itemVersion, options: [],
                                        request: NSFileProviderRequest()) { error in
                    XCTAssertEqual((error as NSError?)?.domain, NSFileProviderErrorDomain)
                    XCTAssertEqual((error as NSError?)?.code, disconnected
                                   ? NSFileProviderError.serverUnreachable.rawValue : NSFileProviderError.cannotSynchronize.rawValue)
                    completion.fulfill()
                }
                await self.fulfillment(of: [completion], timeout: 5)
                XCTAssertNotNil(try store.load().item(for: item.itemIdentifier.rawValue))
            }
        }
    }

    func testM6ExtensionConfirmsAlreadyMovedPathBeforeReturningSuccess() async throws {
        let unchanged = v2("LST2", mode: 0o100444, size: 5)
        let missing = v2("LST2", error: 2)
        var replacement = unchanged
        replacement.replaceSubrange(16..<24, with: bytes(UInt64(101)))
        for (reply, result) in [(unchanged, nil), (missing, ADBFileError.notFound), (replacement, .contentsChanged)] {
            try await m6Fixture(storageRefresh(withCard: false) + m6FileStat("Fixture", reply: reply)) { browser, item, _, _, _, _, _ in
                do {
                    let moved = try await browser.move(item.itemIdentifier.rawValue, baseVersion: item.itemVersion.contentVersion,
                                                       proposedName: "Fixture", proposedParent: nil)
                    XCTAssertNil(result)
                    XCTAssertEqual(moved.item.id, item.itemIdentifier.rawValue)
                    XCTAssertTrue(moved.folders.isEmpty)
                } catch { XCTAssertEqual(error as? ADBFileError, result) }
            }
        }
    }

    func testM6ExtensionRecoversLostRenameAcrossRefreshAndRelaunch() async throws {
        for replacement in [false, true] {
            var newEntry = v2("DNT2", mode: 0o100444, size: 5, changedAt: 151, name: Data("Renamed".utf8))
            if replacement { newEntry.replaceSubrange(16..<24, with: bytes(UInt64(101))) }
            let read = storageRefresh(withCard: false) + storageListing(
                path: Data("/storage/emulated/0".utf8), ancestors: ["/storage", "/storage/emulated"],
                reply: newEntry + v2("DONE", name: Data())
            )
            let replay = replacement ? read : storageRefresh(withCard: false)
                + m6FileStat("Renamed", reply: v2("LST2", mode: 0o100444, size: 5, changedAt: 151))
            let exchanges = storageRefresh(withCard: false) + m6MutationReply(lostExit: true) { _ in } + read + replay
            try await m6Fixture(exchanges) { browser, item, root, before, store, devices, _ in
                let id = item.itemIdentifier.rawValue
                let base = item.itemVersion.contentVersion
                do {
                    _ = try await browser.move(id, baseVersion: base, proposedName: "Renamed", proposedParent: nil)
                    XCTFail("The lost move exit reported success")
                } catch { XCTAssertEqual(error as? ADBFileError, .writeUnconfirmed) }
                let reopened = try AndroidStorageBrowser(browseStore: store, deviceStore: devices)
                let listing = try await reopened.snapshot(for: root.id)
                let renamed = try XCTUnwrap(listing.items.first)
                XCTAssertEqual(renamed.filename, "Renamed")
                XCTAssertEqual(renamed.id == id, !replacement)
                var state = try store.load()
                _ = state.recordWorkingSet(on: [root.deviceID])
                let changes = try XCTUnwrap(state.workingSetChanges(from: before.currentWorkingSetAnchor))
                XCTAssertEqual(changes.removed, replacement ? [id] : [])
                XCTAssertEqual(changes.updated, [renamed])
                let replayBrowser = try AndroidStorageBrowser(browseStore: store, deviceStore: devices)
                do {
                    let result = try await replayBrowser.move(id, baseVersion: base, proposedName: "Renamed", proposedParent: nil)
                    XCTAssertFalse(replacement)
                    XCTAssertEqual(result.item, renamed)
                    XCTAssertEqual(result.item.contentVersion, base)
                } catch { XCTAssertEqual(error as? ADBFileError, replacement ? .notFound : nil) }
            }
        }
    }

    func testM6ExtensionRetriesPendingContentsAfterConfirmedRename() async throws {
        let renamed = "Renamed"
        let payload = Data("new editor bytes".utf8)
        let published = OSAllocatedUnfairLock(initialState: Data())
        let first = storageRefresh(withCard: false) + m6MutationReply(output: "5:0:151:1b:87:8124\n") { shell in
            XCTAssertTrue(shell.contains(#"toybox mv -nT"#))
        } + storageRefresh(withCard: false)
        let second = storageRefresh(withCard: false)
            + m6FileStat(renamed, reply: v2("LST2", mode: 0o100444, size: 5, changedAt: 151))
            + m6SaveAfterMove(named: renamed, bytes: payload, published: published)
        try await m6Fixture(first + second) { _, item, root, before, store, _, provider in
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: directory) }
            let contents = directory.appendingPathComponent("edit")
            try payload.write(to: contents, options: .withoutOverwriting)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 42)], ofItemAtPath: contents.path)
            let template = M6MoveTemplate(itemIdentifier: item.itemIdentifier, filename: renamed,
                                          parentItemIdentifier: .init(rawValue: root.id))
            for attempt in 0..<2 {
                let completion = self.expectation(description: "Combined edit \(attempt)")
                _ = provider.modifyItem(template, baseVersion: item.itemVersion, changedFields: [.filename, .contents],
                                        contents: attempt == 0 ? directory : contents, options: [],
                                        request: NSFileProviderRequest()) { result, pending, fetch, error in
                    XCTAssertEqual(result?.itemIdentifier, item.itemIdentifier)
                    XCTAssertEqual(result?.filename, renamed)
                    XCTAssertFalse(fetch)
                    if attempt == 0 {
                        XCTAssertEqual(result?.itemVersion?.contentVersion, item.itemVersion.contentVersion)
                        XCTAssertEqual(pending, [.contents])
                        XCTAssertEqual((error as NSError?)?.code, CocoaError.fileWriteNoPermission.rawValue)
                    } else {
                        XCTAssertNil(error)
                        XCTAssertTrue(pending.isEmpty)
                        XCTAssertEqual((result as? AndroidFileProviderItem)?.documentSize?.intValue, payload.count)
                        XCTAssertNotEqual(result?.itemVersion?.contentVersion, item.itemVersion.contentVersion)
                    }
                    completion.fulfill()
                }
                await self.fulfillment(of: [completion], timeout: 5)
            }
            let state = try store.load()
            let result = try XCTUnwrap(state.item(for: item.itemIdentifier.rawValue))
            let anchor = try XCTUnwrap(before.currentSnapshot(for: root.id)?.anchor)
            XCTAssertEqual(state.changes(for: root.id, from: anchor)?.updated, [result])
            XCTAssertEqual(result.metadata.size, UInt64(payload.count))
            XCTAssertEqual(published.withLock { $0 }, payload)
        }
    }

    func testM6ExtensionRecoversLostReparentWhenTheSourceRefreshesFirst() async throws {
        let mountPath = "/storage/emulated/0"
        let ancestors = ["/storage", "/storage/emulated"]
        let targetName = "Target"
        let targetEntry = v2("DNT2", mode: 0o40555, name: Data(targetName.utf8))
        let done = v2("DONE", name: Data())
        let targetProbe = storageListing(path: Data("\(mountPath)/\(targetName)".utf8), ancestors: ancestors + [mountPath],
                                         reply: v2("DNT2", mode: 0o40555, name: Data(".".utf8)) + done)
        let sourceListing = storageListing(path: Data(mountPath.utf8), ancestors: ancestors, reply: targetEntry + done)
        let targetStat = m6FileStat("\(targetName)/Fixture", reply: v2("LST2", mode: 0o100444, size: 5, changedAt: 151))
        let exchanges = storageRefresh(withCard: false) + targetProbe + m6MutationReply(lostExit: true) { _ in }
            + storageRefresh(withCard: false) + sourceListing + targetProbe + targetProbe + targetStat
        try await m6Fixture(exchanges, target: targetName) { browser, item, root, before, store, devices, _ in
            let id = item.itemIdentifier.rawValue
            let target = try XCTUnwrap(before.currentSnapshot(for: root.id)?.items.first { $0.filename == targetName })
            let destinationAnchor = try XCTUnwrap(before.currentSnapshot(for: target.id)?.anchor)
            do {
                _ = try await browser.move(id, baseVersion: item.itemVersion.contentVersion,
                                           proposedName: nil, proposedParent: target.id)
                XCTFail("The missing exit should be unconfirmed")
            } catch { XCTAssertEqual(error as? ADBFileError, .writeUnconfirmed) }
            let reopened = try AndroidStorageBrowser(browseStore: store, deviceStore: devices)
            let listing = try await reopened.snapshot(for: root.id)
            XCTAssertEqual(listing.items.map(\.id), [target.id])
            var state = try store.load()
            let moved = try XCTUnwrap(state.item(for: id))
            XCTAssertEqual(moved.parentID, target.id)
            XCTAssertEqual(state.changes(for: target.id, from: destinationAnchor)?.updated, [moved])
            _ = state.recordWorkingSet(on: [root.deviceID])
            XCTAssertEqual(state.workingSetChanges(from: before.currentWorkingSetAnchor)?.updated, [moved])
        }
    }

    func testM6ExtensionRejectsCombinedEditAtObservedCollisionBeforeUpload() async throws {
        let rejected = m6MutationReply(status: 22) { shell in
            XCTAssertTrue(shell.contains(#"toybox mv -nT"#))
        }
        try await m6Fixture(storageRefresh(withCard: false) + rejected) { _, item, root, _, store, _, provider in
            let contents = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try Data("unsaved".utf8).write(to: contents, options: .withoutOverwriting)
            defer { try? FileManager.default.removeItem(at: contents) }
            let template = M6MoveTemplate(itemIdentifier: item.itemIdentifier, filename: "Existing",
                                          parentItemIdentifier: .init(rawValue: root.id))
            let completion = self.expectation(description: "Collision before content staging")
            _ = provider.modifyItem(template, baseVersion: item.itemVersion, changedFields: [.filename, .contents],
                                    contents: contents, options: [], request: NSFileProviderRequest()) { result, _, fetch, error in
                XCTAssertNil(result)
                XCTAssertFalse(fetch)
                XCTAssertEqual((error as NSError?)?.code, CocoaError.fileWriteFileExists.rawValue)
                completion.fulfill()
            }
            await self.fulfillment(of: [completion], timeout: 5)
            let state = try store.load()
            XCTAssertEqual(state.item(for: item.itemIdentifier.rawValue)?.filename, "Fixture")
            XCTAssertEqual(state.item(for: item.itemIdentifier.rawValue)?.contentVersion, item.itemVersion.contentVersion)
        }
    }

    func testM6ExtensionRetriesRefusedDeleteOnlyAfterConfirmingAbsence() async throws {
        let mount = "/storage/emulated/0"
        let done = v2("DONE", name: Data())
        let denied = storageListing(path: Data((mount + "/Fixture").utf8), ancestors: ["/storage", "/storage/emulated", mount],
                                    reply: done, shellReply: "D")
        let parent = storageListing(path: Data(mount.utf8), ancestors: ["/storage", "/storage/emulated"],
                                    reply: v2("DNT2", mode: 0o40555, name: Data(".".utf8)) + done)
        let refresh = storageRefresh(withCard: false)
        let exchanges = refresh + m6MutationReply(status: 21) { _ in } + refresh + denied
            + refresh + parent + denied
            + refresh + parent + m6FileStat("Fixture", reply: v2("LST2", error: 2))
        try await m6Fixture(exchanges, directory: true, withChild: true) { _, item, root, _, store, _, first in
            for attempt in 0..<4 {
                let provider = attempt == 0 ? first : FileProviderExtension(
                    domain: .init(identifier: .init(rawValue: "m6-delete-reopen"), displayName: "Reopened"),
                    signalEnumerator: { _ in }
                ) { _, _ in nil }
                let done = self.expectation(description: "Deletion reply")
                _ = provider.deleteItem(identifier: item.itemIdentifier, baseVersion: item.itemVersion, options: [.recursive],
                                        request: NSFileProviderRequest()) { error in
                    if attempt < 2 {
                        XCTAssertEqual((error as NSError?)?.domain, NSFileProviderErrorDomain)
                        XCTAssertEqual((error as NSError?)?.code, NSFileProviderError.cannotSynchronize.rawValue)
                    } else { XCTAssertNil(error) }
                    done.fulfill()
                }
                await self.fulfillment(of: [done], timeout: 5)
                XCTAssertNil(try store.load().item(for: item.itemIdentifier.rawValue))
            }
            var state = try store.load()
            let replacement = try state.recordCreated(.init(name: Data("Fixture".utf8), metadata: self.storageDirectory), in: root)
            XCTAssertNotEqual(replacement.id, item.itemIdentifier.rawValue)
        }
        let readable = storageListing(path: Data((mount + "/Fixture").utf8), ancestors: ["/storage", "/storage/emulated", mount],
                                      reply: done, shellReply: "R")
        let restored = refresh + m6MutationReply(status: 21) { _ in } + refresh + denied + refresh + parent + readable
        try await m6Fixture(restored, directory: true) { _, item, _, _, store, _, provider in
            for expected in [NSFileProviderError.cannotSynchronize, .deletionRejected] {
                let replied = self.expectation(description: "Deletion rejected after access changes")
                _ = provider.deleteItem(identifier: item.itemIdentifier, baseVersion: item.itemVersion, options: [.recursive],
                                        request: NSFileProviderRequest()) { error in
                    let failure = error as NSError?
                    XCTAssertEqual(failure?.code, expected.rawValue)
                    if expected == .deletionRejected {
                        let current = failure?.userInfo[NSFileProviderErrorItemKey] as? AndroidFileProviderItem
                        XCTAssertEqual(current?.itemIdentifier, item.itemIdentifier)
                    }
                    replied.fulfill()
                }
                await self.fulfillment(of: [replied], timeout: 5)
            }
            XCTAssertNotNil(try store.load().item(for: item.itemIdentifier.rawValue))
        }
    }

    func testM6ExtensionFirstDeleteAfterDeniedLookupChecksOriginalInode() async throws {
        let refresh = storageRefresh(withCard: false)
        let denied = m6FixtureListing(access: "D")
        let stat = m6FileStat("Fixture", reply: v2("LST2", mode: 0o40555))
        let exchanges = refresh + denied + refresh + m6ParentProbe() + denied + stat
        try await m6Fixture(exchanges, directory: true, withChild: true) { _, item, root, before, store, devices, provider in
            await self.m6HideByLookup(item, using: provider)
            XCTAssertNil(try store.load().item(for: item.itemIdentifier.rawValue))
            let error = await self.m6Delete(item, using: provider)
            XCTAssertEqual(error?.code, NSFileProviderError.cannotSynchronize.rawValue)
            let original = try XCTUnwrap(before.item(for: item.itemIdentifier.rawValue))
            let fs = try ADBFileSystem(deviceID: root.deviceID, store: devices)
            let remaining = try await fs.stat(original.path)
            XCTAssertTrue(remaining.identifiesSameInode(as: original.bestKnownMetadata))

            let unknown = NSFileProviderItemIdentifier(rawValue: root.id + "-" + String(repeating: "a", count: 64))
            let unknownError = await self.m6Delete(item, using: provider, id: unknown)
            XCTAssertNil(unknownError)
        }
    }

    func testM6ExtensionResumesHiddenDirectoryDeletionWithFinderOptionsAfterRelaunch() async throws {
        let refresh = storageRefresh(withCard: false)
        let nonempty = m6MutationReply(output: "rmdir: Directory not empty\n", status: 1) { command in
            XCTAssertTrue(command.contains(#"rmdir -- "$target""#))
            XCTAssertFalse(command.contains(" -depth -delete"))
        }
        let recursive = m6MutationReply { command in
            XCTAssertTrue(command.contains(#"find "$target" -xdev -depth -delete"#))
        }
        let exchanges = refresh + m6FixtureListing(access: "D") + refresh + m6ParentProbe() + m6FixtureListing(access: "R")
            + refresh + nonempty + refresh + recursive
        try await m6Fixture(exchanges, directory: true, withChild: true) { _, item, _, _, store, _, first in
            await self.m6HideByLookup(item, using: first)
            let provider = self.m6ReopenedProvider()
            let denied = await self.m6Delete(item, using: provider, options: [])
            XCTAssertEqual(denied?.code, NSFileProviderError.directoryNotEmpty.rawValue)
            XCTAssertNotNil(try store.load().item(for: item.itemIdentifier.rawValue))
            let confirmed = await self.m6Delete(item, using: provider)
            XCTAssertNil(confirmed)
            XCTAssertNil(try store.load().item(for: item.itemIdentifier.rawValue))
            let duplicate = await self.m6Delete(item, using: self.m6ReopenedProvider())
            XCTAssertNil(duplicate)
        }
    }

    func testM6ExtensionRejectsStaleFirstDeleteWhenDirectoryAccessReturns() async throws {
        let refresh = storageRefresh(withCard: false)
        let changed = m6FixtureListing(access: "R", directoryStat: v2("LST2", mode: 0o40555, changedAt: 151))
        let exchanges = refresh + m6FixtureListing(access: "D") + refresh + m6ParentProbe() + changed
        try await m6Fixture(exchanges, directory: true) { _, item, _, _, _, _, first in
            await self.m6HideByLookup(item, using: first)
            let error = await self.m6Delete(item, using: self.m6ReopenedProvider())
            XCTAssertEqual(error?.code, NSFileProviderError.deletionRejected.rawValue)
            let current = try XCTUnwrap(error?.userInfo[NSFileProviderErrorItemKey] as? AndroidFileProviderItem)
            XCTAssertEqual(current.itemIdentifier, item.itemIdentifier)
            XCTAssertNotEqual(current.itemVersion.contentVersion, item.itemVersion.contentVersion)
        }
    }

    func testM6ExtensionFirstDeleteConfirmsAbsenceOrPreservesAReplacement() async throws {
        let refresh = storageRefresh(withCard: false)
        var replacement = v2("LST2", mode: 0o40555)
        replacement.replaceSubrange(16..<24, with: bytes(UInt64(101)))
        for exists in [false, true] {
            let current = exists ? m6FixtureListing(access: "D", directoryStat: replacement)
                : m6FileStat("Fixture", reply: v2("LST2", error: 2))
            let verify = exists ? m6FileStat("Fixture", reply: replacement) : []
            let exchanges = refresh + m6FixtureListing(access: "D") + refresh + m6ParentProbe() + current + verify
            try await m6Fixture(exchanges, directory: true) { _, item, root, before, _, devices, provider in
                await self.m6HideByLookup(item, using: provider)
                let result = await self.m6Delete(item, using: self.m6ReopenedProvider())
                XCTAssertNil(result)
                if exists {
                    let original = try XCTUnwrap(before.item(for: item.itemIdentifier.rawValue))
                    let fs = try ADBFileSystem(deviceID: root.deviceID, store: devices)
                    let untouched = try await fs.stat(original.path)
                    XCTAssertEqual(untouched.inode, 101)
                }
            }
        }
    }

    func testM6ExtensionParentRefreshHidesDeniedDirectoryAndAssignsReplacementANewID() async throws {
        let mount = "/storage/emulated/0"
        let done = v2("DONE", name: Data())
        let oldEntry = v2("DNT2", mode: 0o40555, name: Data("Fixture".utf8))
        var newEntry = oldEntry
        newEntry.replaceSubrange(16..<24, with: bytes(UInt64(101)))
        var newStat = v2("LST2", mode: 0o40555)
        newStat.replaceSubrange(16..<24, with: bytes(UInt64(101)))
        let oldListing = storageListing(path: Data(mount.utf8), ancestors: ["/storage", "/storage/emulated"], reply: oldEntry + done)
        let newListing = storageListing(path: Data(mount.utf8), ancestors: ["/storage", "/storage/emulated"], reply: newEntry + done)
        let refresh = storageRefresh(withCard: false)
        let denied = m6FixtureListing(access: "D")
        let restored = m6FixtureListing(access: "R")
        let exchanges = refresh + oldListing + denied + refresh + m6ParentProbe() + denied
            + refresh + oldListing + restored + refresh + m6ParentProbe() + denied
            + refresh + newListing + m6FixtureListing(access: "R", directoryStat: newStat) + m6FileStat("Fixture", reply: newStat)
        try await m6Fixture(exchanges, directory: true) { browser, item, root, _, store, devices, _ in
            let hidden = try await browser.snapshot(for: root.id)
            XCTAssertTrue(hidden.items.isEmpty)
            let deniedDelete = await self.m6Delete(item, using: self.m6ReopenedProvider())
            XCTAssertEqual(deniedDelete?.code, NSFileProviderError.cannotSynchronize.rawValue)
            let reopened = try AndroidStorageBrowser(browseStore: store, deviceStore: devices)
            let restored = try await reopened.snapshot(for: root.id)
            XCTAssertEqual(restored.items.first?.id, item.itemIdentifier.rawValue)
            let deniedAgain = await self.m6Delete(item, using: self.m6ReopenedProvider())
            XCTAssertEqual(deniedAgain?.code, NSFileProviderError.cannotSynchronize.rawValue)
            XCTAssertNil(try store.load().item(for: item.itemIdentifier.rawValue))
            let latest = try AndroidStorageBrowser(browseStore: store, deviceStore: devices)
            let visible = try await latest.snapshot(for: root.id)
            let replacement = try XCTUnwrap(visible.items.first)
            XCTAssertNotEqual(replacement.id, item.itemIdentifier.rawValue)
            let result = await self.m6Delete(item, using: self.m6ReopenedProvider())
            XCTAssertNil(result)
            let fs = try ADBFileSystem(deviceID: root.deviceID, store: devices)
            let live = try await fs.stat(replacement.path)
            XCTAssertTrue(live.identifiesSameInode(as: replacement.bestKnownMetadata))
        }
    }

    func testM6ExtensionRemembersDirectoryDeniedDuringEnumerationOrChildLookup() async throws {
        let refresh = storageRefresh(withCard: false)
        let denied = m6FixtureListing(access: "D")
        for lookupChild in [false, true] {
            let exchanges = refresh + denied + refresh + m6ParentProbe() + denied
            try await m6Fixture(exchanges, directory: true, withChild: true) { browser, item, _, before, store, _, _ in
                let id = item.itemIdentifier.rawValue
                do {
                    if lookupChild {
                        let child = try XCTUnwrap(before.currentSnapshot(for: id)?.items.first)
                        _ = try await browser.item(for: child.id)
                    } else {
                        _ = try await browser.snapshot(for: id)
                    }
                    XCTFail("The inaccessible directory should leave the visible tree")
                } catch { XCTAssertEqual(error as? ADBFileError, .notFound) }
                XCTAssertNil(try store.load().item(for: id))
                let error = await self.m6Delete(item, using: self.m6ReopenedProvider())
                XCTAssertEqual(error?.code, NSFileProviderError.cannotSynchronize.rawValue)
            }
        }
    }

    func testM6ExtensionRemovesTheEnumeratedDirectoryAfterAccessReturnsOnBothListingProtocols() async throws {
        for flags in ["stat_v2", "stat_v2,ls_v2"] {
            let folder = m6DirectoryReplies(flags: flags)
            let refresh = storageRefresh(withCard: false, flags: flags)
            let enumerate = refresh + folder.listing + folder.readable
            let check = refresh + folder.parent
            let exchanges = enumerate + enumerate + folder.stat + refresh + folder.denied + check + folder.denied
                + check + folder.readable + refresh + m6RemoveDirectory(flags: flags) + folder.absent
            try await m6Fixture(exchanges) { _, _, root, _, store, devices, provider in
                let original = try await self.m6EnumeratedDirectory(in: root, using: provider)
                let reopened = self.m6ReopenedProvider()
                let repeated = try await self.m6EnumeratedDirectory(in: root, using: reopened)
                XCTAssertEqual(repeated.itemIdentifier, original.itemIdentifier)
                XCTAssertEqual(repeated.itemVersion, original.itemVersion)
                let cached = try XCTUnwrap(store.load().item(for: original.itemIdentifier.rawValue))
                let fs = try ADBFileSystem(deviceID: root.deviceID, store: devices)
                let live = try await fs.stat(cached.path)
                XCTAssertEqual(live.filesystem, 27)
                XCTAssertEqual(live.inode, 77)
                XCTAssertTrue(live.identifiesSameInode(as: cached.bestKnownMetadata))
                await self.m6HideByLookup(original, using: reopened)
                let denied = await self.m6Delete(original, using: self.m6ReopenedProvider(), options: [])
                XCTAssertEqual(denied?.code, NSFileProviderError.cannotSynchronize.rawValue)
                let removed = await self.m6Delete(original, using: self.m6ReopenedProvider(), options: [])
                XCTAssertNil(removed)
                do {
                    _ = try await fs.stat(cached.path)
                    XCTFail("The acknowledged removal left a directory at its original path")
                } catch { XCTAssertEqual(error as? ADBFileError, .notFound) }
            }
        }
    }

    func testM6ExtensionProtectsAReplacementWithTheSameLegacyListing() async throws {
        let flags = "stat_v2"
        let old = m6DirectoryReplies(flags: flags)
        let replacement = m6DirectoryReplies(flags: flags, inode: 99)
        let refresh = storageRefresh(withCard: false, flags: flags)
        for enumerateReplacement in [false, true] {
            let recovery = enumerateReplacement ? refresh + replacement.listing + replacement.readable
                : refresh + replacement.parent + replacement.readable
            // The replacement can already be at this name when the lookup is denied.
            let denied = enumerateReplacement ? old.denied : replacement.denied
            let exchanges = refresh + old.listing + old.readable + refresh + denied + recovery + replacement.stat
            try await m6Fixture(exchanges) { _, _, root, _, store, devices, provider in
                let original = try await self.m6EnumeratedDirectory(in: root, using: provider)
                let cached = try XCTUnwrap(store.load().item(for: original.itemIdentifier.rawValue))
                await self.m6HideByLookup(original, using: provider)
                let reopened = self.m6ReopenedProvider()
                if enumerateReplacement {
                    let current = try await self.m6EnumeratedDirectory(in: root, using: reopened)
                    XCTAssertNotEqual(current.itemIdentifier, original.itemIdentifier)
                }
                let result = await self.m6Delete(original, using: reopened, options: [])
                XCTAssertNil(result)
                let fs = try ADBFileSystem(deviceID: root.deviceID, store: devices)
                let untouched = try await fs.stat(cached.path)
                XCTAssertEqual(untouched.filesystem, 27)
                XCTAssertEqual(untouched.inode, 99)
            }
        }
    }

    func testM6ExtensionRejectsAChangeHiddenByTheLegacyDirectoryVersion() async throws {
        let flags = "stat_v2"
        let old = m6DirectoryReplies(flags: flags)
        let changed = m6DirectoryReplies(flags: flags, changedAt: 151)
        let refresh = storageRefresh(withCard: false, flags: flags)
        let enumerateChanged = refresh + changed.listing + changed.readable
        let exchanges = refresh + old.listing + old.readable + refresh + old.denied
            + refresh + changed.parent + changed.readable + changed.stat
            + enumerateChanged + refresh + changed.denied + refresh + changed.parent + changed.readable
            + refresh + m6RemoveDirectory(flags: flags) + changed.absent
        try await m6Fixture(exchanges) { _, _, root, _, store, devices, provider in
            let original = try await self.m6EnumeratedDirectory(in: root, using: provider)
            let cached = try XCTUnwrap(store.load().item(for: original.itemIdentifier.rawValue))
            await self.m6HideByLookup(original, using: provider)
            let error = await self.m6Delete(original, using: self.m6ReopenedProvider(), options: [])
            XCTAssertEqual(error?.code, NSFileProviderError.deletionRejected.rawValue)
            let current = try XCTUnwrap(error?.userInfo[NSFileProviderErrorItemKey] as? AndroidFileProviderItem)
            XCTAssertNotEqual(current.itemVersion.contentVersion, original.itemVersion.contentVersion)
            let fs = try ADBFileSystem(deviceID: root.deviceID, store: devices)
            let untouched = try await fs.stat(cached.path)
            XCTAssertEqual(untouched.inode, 77)
            XCTAssertEqual(untouched.changeTime, 151)

            let reopened = self.m6ReopenedProvider()
            let listed = try await self.m6EnumeratedDirectory(in: root, using: reopened)
            XCTAssertEqual(listed.itemVersion, current.itemVersion)
            await self.m6HideByLookup(listed, using: reopened)
            let removed = await self.m6Delete(current, using: self.m6ReopenedProvider(), options: [])
            XCTAssertNil(removed)
            do {
                _ = try await fs.stat(cached.path)
                XCTFail("The current Finder version should remove the empty directory")
            } catch { XCTAssertEqual(error as? ADBFileError, .notFound) }
        }
    }

    func testM6ExtensionCannotResumeHiddenDirectoryDeletionWithoutComparableStatIdentity() async throws {
        let flags = ""
        let folder = m6DirectoryReplies(flags: flags)
        let refresh = storageRefresh(withCard: false, flags: flags)
        let exchanges = refresh + folder.listing + folder.readable + refresh + folder.denied
            + refresh + folder.parent + folder.readable + folder.stat
        let legacy = ADBFileMetadata(mode: 0o40555, size: nil, modificationTime: 0, changeTime: nil, filesystem: nil, inode: nil)
        try await m6Fixture(exchanges, mountMetadata: legacy) { _, _, root, _, store, devices, provider in
            let original = try await self.m6EnumeratedDirectory(in: root, using: provider)
            let cached = try XCTUnwrap(store.load().item(for: original.itemIdentifier.rawValue))
            await self.m6HideByLookup(original, using: provider)
            let error = await self.m6Delete(original, using: self.m6ReopenedProvider(), options: [])
            XCTAssertEqual(error?.code, NSFileProviderError.cannotSynchronize.rawValue)
            let fs = try ADBFileSystem(deviceID: root.deviceID, store: devices)
            let remaining = try await fs.stat(cached.path)
            XCTAssertEqual(remaining.kind, .directory)
            XCTAssertNil(remaining.inode)
        }
    }

    func testM6ExtensionRequiresANewFinderVersionForTheFirstInodeOfAnOlderRecord() async throws {
        let flags = "stat_v2"
        let folder = m6DirectoryReplies(flags: flags)
        let refresh = storageRefresh(withCard: false, flags: flags)
        let check = refresh + folder.parent + folder.readable
        for publishBeforeDenial in [false, true] {
            let publish = refresh + folder.listing + folder.readable
            let initial = publishBeforeDenial ? publish + refresh + folder.denied : refresh + folder.denied
            let afterDenial = publishBeforeDenial ? [] : check + publish
            let exchanges = initial + afterDenial + check + folder.stat + check + refresh + m6RemoveDirectory(flags: flags) + folder.absent
            try await m6Fixture(exchanges) { _, _, root, _, store, devices, _ in
                // Earlier builds persisted only the legacy LIST row.
                let legacy = ADBFileMetadata(mode: 0o40555, size: nil, modificationTime: 0, changeTime: nil,
                                             filesystem: nil, inode: nil, legacySizeLowWord: 0)
                let entry = ADBDirectoryEntry(name: Data("ListedFolder".utf8), metadata: legacy)
                var state = try store.load()
                let cached = try XCTUnwrap(state.recordContents(of: root, entries: [entry]).items.first)
                try store.save(state)
                let original = AndroidFileProviderItem(cached)
                let provider = self.m6ReopenedProvider()
                let checked: AndroidFileProviderItem
                if publishBeforeDenial {
                    checked = try await self.m6EnumeratedDirectory(in: root, using: provider)
                    await self.m6HideByLookup(original, using: provider)
                } else {
                    await self.m6HideByLookup(original, using: provider)
                    let unknown = await self.m6Delete(original, using: provider, options: [])
                    XCTAssertEqual(unknown?.code, NSFileProviderError.cannotSynchronize.rawValue)
                    checked = try await self.m6EnumeratedDirectory(in: root, using: provider)
                }
                XCTAssertNotEqual(checked.itemVersion.contentVersion, original.itemVersion.contentVersion)
                let stale = await self.m6Delete(original, using: self.m6ReopenedProvider(), options: [])
                XCTAssertEqual(stale?.code, NSFileProviderError.deletionRejected.rawValue)
                let fs = try ADBFileSystem(deviceID: root.deviceID, store: devices)
                let untouched = try await fs.stat(cached.path)
                XCTAssertEqual(untouched.inode, 77)
                let removed = await self.m6Delete(checked, using: self.m6ReopenedProvider(), options: [])
                XCTAssertNil(removed)
                do {
                    _ = try await fs.stat(cached.path)
                    XCTFail("The checked version should remove the empty directory")
                } catch { XCTAssertEqual(error as? ADBFileError, .notFound) }
            }
        }
    }

    private func m6EnumeratedDirectory(in root: AndroidBrowseItem, using provider: FileProviderExtension) async throws -> AndroidFileProviderItem {
        let enumerator = try provider.enumerator(for: .init(rawValue: root.id), request: NSFileProviderRequest())
        let items: [AndroidFileProviderItem] = try await withCheckedThrowingContinuation { continuation in
            let observer = M6ItemsObserver { continuation.resume(with: $0) }
            enumerator.enumerateItems(for: observer, startingAt: .init(NSFileProviderPage.initialPageSortedByName as Data))
        }
        return try XCTUnwrap(items.first { $0.filename == "ListedFolder" })
    }

    private func m6RemoveDirectory(flags: String) -> [ScriptedADBPeer.Exchange] {
        m6MutationReply(flags: flags) { command in
            XCTAssertTrue(command.contains("target='./ListedFolder'"))
            XCTAssertTrue(command.contains(#"rmdir -- "$target""#))
            XCTAssertTrue(command.contains(#"case "$before" in *:*:*:1b:77:*)"#))
        }
    }

    private func m6DirectoryReplies(flags: String, inode: UInt64 = 77, changedAt: Int64 = 150) -> M6DirectoryReplies {
        let mount = "/storage/emulated/0"
        let name = "ListedFolder"
        let path = mount + "/" + name
        let ancestors = ["/storage", "/storage/emulated"]
        let modernList = flags.contains("ls_v2")
        let done = modernList ? v2("DONE", name: Data()) : v1("DONE", name: Data())
        func entry(_ name: String) -> Data {
            if modernList {
                var packet = v2("DNT2", mode: 0o40555, changedAt: changedAt, name: Data(name.utf8))
                packet.replaceSubrange(16..<24, with: bytes(inode))
                return packet
            }
            return v1("DENT", mode: 0o40555, name: Data(name.utf8))
        }
        let modernStat = flags.contains("stat_v2")
        let verb = modernStat ? "LST2" : "STAT"
        let parentStat = modernStat ? v2(verb, mode: 0o40555) : v1(verb, mode: 0o40555)
        var full = parentStat
        if modernStat {
            full = v2(verb, mode: 0o40555, changedAt: changedAt)
            full.replaceSubrange(16..<24, with: bytes(inode))
        }
        let parents = (ancestors + [mount]).map { step(request(verb, $0), parentStat) }
        let missing = modernStat ? v2(verb, error: 2) : v1(verb)
        func probe(_ access: String) -> [ScriptedADBPeer.Exchange] {
            storageListing(path: Data(path.utf8), ancestors: ancestors + [mount], reply: done,
                           shellReply: access, flags: flags, directoryStat: full)
        }
        return M6DirectoryReplies(
            listing: storageListing(path: Data(mount.utf8), ancestors: ancestors, reply: entry(name) + done, flags: flags),
            parent: storageListing(path: Data(mount.utf8), ancestors: ancestors, reply: entry(".") + done, flags: flags),
            readable: probe("R"), denied: probe("D"),
            stat: storageSync(parents + [step(request(verb, path), full)], flags: flags),
            absent: storageSync(parents + [step(request(verb, path), missing)], flags: flags)
        )
    }

    private func m6HideByLookup(_ item: AndroidFileProviderItem, using provider: FileProviderExtension) async {
        let lookup = expectation(description: "Finder lookup hides the unlistable folder")
        _ = provider.item(for: item.itemIdentifier, request: NSFileProviderRequest()) { result, error in
            XCTAssertNil(result)
            XCTAssertEqual((error as NSError?)?.code, NSFileProviderError.noSuchItem.rawValue)
            lookup.fulfill()
        }
        await fulfillment(of: [lookup], timeout: 5)
    }

    private func m6Delete(
        _ item: AndroidFileProviderItem, using provider: FileProviderExtension, id: NSFileProviderItemIdentifier? = nil,
        options: NSFileProviderDeleteItemOptions = [.recursive]
    ) async -> NSError? {
        await withCheckedContinuation { reply in
            _ = provider.deleteItem(identifier: id ?? item.itemIdentifier, baseVersion: item.itemVersion, options: options,
                                    request: NSFileProviderRequest()) { reply.resume(returning: $0 as NSError?) }
        }
    }

    private func m6ReopenedProvider() -> FileProviderExtension {
        FileProviderExtension(domain: .init(identifier: .init(rawValue: "m6-reopen"), displayName: "Reopened"),
                              signalEnumerator: { _ in }) { _, _ in nil }
    }

    private func m6FixtureListing(access: String, directoryStat: Data? = nil) -> [ScriptedADBPeer.Exchange] {
        let mount = "/storage/emulated/0"
        return storageListing(path: Data((mount + "/Fixture").utf8), ancestors: ["/storage", "/storage/emulated", mount],
                              reply: v2("DONE", name: Data()), shellReply: access, directoryStat: directoryStat)
    }

    private func m6ParentProbe() -> [ScriptedADBPeer.Exchange] {
        storageListing(path: Data("/storage/emulated/0".utf8), ancestors: ["/storage", "/storage/emulated"],
                       reply: v2("DNT2", mode: 0o40555, name: Data(".".utf8)) + v2("DONE", name: Data()))
    }

    func testM6ExtensionRetriesLostDeleteAfterLookupRetiresAnUnlistableDirectory() async throws {
        let mount = "/storage/emulated/0"
        let done = v2("DONE", name: Data())
        let denied = storageListing(path: Data((mount + "/Fixture").utf8), ancestors: ["/storage", "/storage/emulated", mount],
                                    reply: done, shellReply: "D")
        let parent = storageListing(path: Data(mount.utf8), ancestors: ["/storage", "/storage/emulated"],
                                    reply: v2("DNT2", mode: 0o40555, name: Data(".".utf8)) + done)
        let refresh = storageRefresh(withCard: false)
        let exchanges = refresh + m6MutationReply(lostExit: true) { _ in } + refresh + denied
            + refresh + parent + denied
            + refresh + parent + m6FileStat("Fixture", reply: v2("LST2", error: 2))
        try await m6Fixture(exchanges, directory: true, withChild: true) { _, item, _, _, store, devices, first in
            let id = item.itemIdentifier.rawValue
            // Android drops the delete reply. A normal lookup then loses list
            // access and retires the directory before Finder retries the removal.
            for attempt in 0..<4 {
                let provider = attempt == 0 ? first : FileProviderExtension(
                    domain: .init(identifier: .init(rawValue: "m6-lost-delete"), displayName: "Reopened"),
                    signalEnumerator: { _ in }
                ) { _, _ in nil }
                let replied = self.expectation(description: "Delete callback")
                _ = provider.deleteItem(identifier: item.itemIdentifier, baseVersion: item.itemVersion, options: [.recursive],
                                        request: NSFileProviderRequest()) { error in
                    if attempt < 2 {
                        XCTAssertEqual((error as NSError?)?.domain, NSFileProviderErrorDomain)
                        XCTAssertEqual((error as NSError?)?.code, NSFileProviderError.cannotSynchronize.rawValue)
                    } else { XCTAssertNil(error) }
                    replied.fulfill()
                }
                await self.fulfillment(of: [replied], timeout: 5)
                if attempt == 0 {
                    let browser = try AndroidStorageBrowser(browseStore: store, deviceStore: devices)
                    do {
                        _ = try await browser.item(for: id)
                        XCTFail("The directory is no longer listable")
                    } catch { XCTAssertEqual(error as? ADBFileError, .notFound) }
                }
                XCTAssertNil(try store.load().item(for: id))
            }
        }
    }

    func testM6ExtensionRechecksMovedDirectoryBeforeRefreshAfterLostReply() async throws {
        let mount = "/storage/emulated/0"
        let path = Data((mount + "/Renamed").utf8)
        let ancestors = ["/storage", "/storage/emulated", mount]
        let done = v2("DONE", name: Data())
        let denied = storageListing(path: path, ancestors: ancestors, reply: done, shellReply: "D")
        let readable = storageListing(path: path, ancestors: ancestors, reply: done, shellReply: "R")
        let refresh = storageRefresh(withCard: false)
        let moved = m6MutationReply(output: "0:0:151:1b:87:416d\n") { command in
            XCTAssertTrue(command.contains("target='./Renamed'"))
            XCTAssertTrue(command.contains("result; exit 0"))
        }
        let exchanges = refresh + m6MutationReply(lostExit: true) { _ in } + refresh + moved + denied + refresh + moved + readable
        try await m6Fixture(exchanges, directory: true) { _, item, root, _, store, _, first in
            let template = M6MoveTemplate(itemIdentifier: item.itemIdentifier, filename: "Renamed",
                                          parentItemIdentifier: .init(rawValue: root.id))
            // The source is gone. Finder retries immediately with the old name
            // in the store, before any enumeration can discover the destination.
            for attempt in 0..<3 {
                let provider = attempt == 0 ? first : FileProviderExtension(
                    domain: .init(identifier: .init(rawValue: "m6-lost-move"), displayName: "Reopened"),
                    signalEnumerator: { _ in }
                ) { _, _ in nil }
                let replied = self.expectation(description: "Rename callback")
                _ = provider.modifyItem(template, baseVersion: item.itemVersion, changedFields: [.filename], contents: nil,
                                        options: [], request: NSFileProviderRequest()) { result, _, fetch, error in
                    XCTAssertFalse(fetch)
                    if attempt < 2 {
                        XCTAssertNotNil(error)
                        XCTAssertNil(result)
                    } else {
                        XCTAssertNil(error)
                        XCTAssertEqual(result?.itemIdentifier, item.itemIdentifier)
                        XCTAssertEqual(result?.parentItemIdentifier, template.parentItemIdentifier)
                        XCTAssertEqual(result?.filename, "Renamed")
                    }
                    replied.fulfill()
                }
                await self.fulfillment(of: [replied], timeout: 5)
                XCTAssertEqual(try store.load().item(for: item.itemIdentifier.rawValue)?.filename, attempt < 2 ? "Fixture" : "Renamed")
            }
        }
    }

    func testM6ExtensionRequiresListAccessForDirectoryMoveReplay() async throws {
        let path = "/storage/emulated/0/Fixture"
        for allowed in [true, false] {
            let probe = storageListing(path: Data(path.utf8), ancestors: ["/storage", "/storage/emulated", "/storage/emulated/0"],
                                       reply: v2("DONE", name: Data()), shellReply: allowed ? "R" : "D")
            try await m6Fixture(storageRefresh(withCard: false) + probe, directory: true) { _, item, root, _, _, _, provider in
                let done = self.expectation(description: "Move replay")
                let template = M6MoveTemplate(itemIdentifier: item.itemIdentifier, filename: "Fixture", parentItemIdentifier: .init(rawValue: root.id))
                _ = provider.modifyItem(template, baseVersion: item.itemVersion, changedFields: [.filename], contents: nil,
                                        options: [], request: NSFileProviderRequest()) { result, _, fetch, error in
                    XCTAssertFalse(fetch)
                    if allowed {
                        XCTAssertNil(error)
                        XCTAssertEqual(result?.itemIdentifier, item.itemIdentifier)
                    } else {
                        XCTAssertNotNil(error)
                        XCTAssertNil(result)
                    }
                    done.fulfill()
                }
                await self.fulfillment(of: [done], timeout: 5)
            }
        }
    }

    func testM6ExtensionRecoversVisitedChildrenAfterLookupOfVacatedDirectory() async throws {
        let mount = "/storage/emulated/0"
        let ancestors = ["/storage", "/storage/emulated"]
        let done = v2("DONE", name: Data())
        let childEntry = v2("DNT2", mode: 0o100444, size: 5, name: Data("Child".utf8))
        let childStat = v2("LST2", mode: 0o100444, size: 5)
        let newDirectory = v2("DNT2", mode: 0o40555, name: Data("Renamed".utf8))
        var oldNameReplacement = v2("DNT2", mode: 0o40555, name: Data("Fixture".utf8))
        oldNameReplacement.replaceSubrange(16..<24, with: bytes(UInt64(103)))
        let newPath = Data((mount + "/Renamed").utf8)
        let oldPath = Data((mount + "/Fixture").utf8)
        var oldStat = v2("LST2", mode: 0o40555)
        oldStat.replaceSubrange(16..<24, with: bytes(UInt64(103)))
        var otherChild = childEntry
        otherChild.replaceSubrange(16..<24, with: bytes(UInt64(104)))
        let oldChildren = storageListing(path: oldPath, ancestors: ancestors + [mount], reply: otherChild + done, directoryStat: oldStat)
        let newChildren = storageListing(path: newPath, ancestors: ancestors + [mount], reply: childEntry + done)
        let rootListing = storageListing(path: Data(mount.utf8), ancestors: ancestors, reply: oldNameReplacement + newDirectory + done)
        let onlyReplacement = storageListing(path: Data(mount.utf8), ancestors: ancestors, reply: oldNameReplacement + done)
        let refresh = storageRefresh(withCard: false)
        let exchanges = refresh + m6MutationReply(lostExit: true) { _ in }
            + refresh + m6FileStat("Fixture", reply: v2("LST2", error: 2))
            + refresh + onlyReplacement + oldChildren + refresh + oldChildren
            + refresh + rootListing + oldChildren + newChildren + newChildren + m6FileStat("Renamed/Child", reply: childStat)
            + refresh + newChildren + refresh + oldChildren
        try await m6Fixture(exchanges, directory: true, withChild: true) { browser, item, root, before, store, devices, _ in
            let id = item.itemIdentifier.rawValue
            let child = try XCTUnwrap(before.currentSnapshot(for: id)?.items.first)
            do {
                _ = try await browser.move(id, baseVersion: item.itemVersion.contentVersion, proposedName: "Renamed", proposedParent: nil)
                XCTFail("Missing exit should be unconfirmed")
            } catch { XCTAssertEqual(error as? ADBFileError, .writeUnconfirmed) }
            do {
                _ = try await browser.item(for: id)
                XCTFail("The old directory path is absent")
            } catch { XCTAssertEqual(error as? ADBFileError, .notFound) }
            XCTAssertNil(try store.load().item(for: child.id))
            let reopened = try AndroidStorageBrowser(browseStore: store, deviceStore: devices)
            let first = try await reopened.snapshot(for: root.id)
            let replacement = try XCTUnwrap(first.items.first)
            XCTAssertNotEqual(replacement.id, id)
            let firstChildren = try await reopened.snapshot(for: replacement.id)
            let distinctChild = try XCTUnwrap(firstChildren.items.first)
            XCTAssertNotEqual(distinctChild.id, child.id)
            let listing = try await reopened.snapshot(for: root.id)
            let other = try XCTUnwrap(listing.items.first { $0.filename == "Fixture" })
            XCTAssertEqual(other.id, replacement.id)
            XCTAssertEqual(listing.items.first { $0.filename == "Renamed" }?.id, id)
            var recovered = try store.load()
            let newChild = try XCTUnwrap(recovered.item(for: child.id))
            XCTAssertEqual(newChild.path.bytes, Data((mount + "/Renamed/Child").utf8))
            _ = recovered.recordWorkingSet(on: [root.deviceID])
            let changes = try XCTUnwrap(recovered.workingSetChanges(from: before.currentWorkingSetAnchor))
            XCTAssertFalse(changes.removed.contains(child.id))
            XCTAssertTrue(changes.updated.contains(newChild))
            let movedChildren = try await reopened.snapshot(for: id)
            XCTAssertEqual(movedChildren.items.map(\.id), [child.id])
            let replacementChildren = try await reopened.snapshot(for: other.id)
            XCTAssertEqual(replacementChildren.items.first?.id, distinctChild.id)
        }
    }

    func testM6ExtensionLeavesIneligibleMovedChildOutOfWorkingSet() async throws {
        let mount = "/storage/emulated/0"
        let ancestors = ["/storage", "/storage/emulated"]
        let done = v2("DONE", name: Data())
        let rootList = storageListing(path: Data(mount.utf8), ancestors: ancestors,
                                      reply: v2("DNT2", mode: 0o40555, name: Data("Renamed".utf8)) + done)
        let path = mount + "/Renamed"
        let folder = storageListing(path: Data(path.utf8), ancestors: ancestors + [mount],
                                    reply: v2("DNT2", mode: 0o40555, name: Data("Child".utf8)) + done)
        let hidden = storageListing(path: Data((path + "/Child").utf8), ancestors: ancestors + [mount, path],
                                    reply: done, shellReply: "D")
        let refresh = storageRefresh(withCard: false)
        let exchanges = refresh + m6MutationReply(lostExit: true) { _ in }
            + refresh + m6FileStat("Fixture", reply: v2("LST2", error: 2))
            + refresh + rootList + folder + folder + hidden
        try await m6Fixture(exchanges, directory: true, withChild: true) { browser, item, root, before, store, _, _ in
            let id = item.itemIdentifier.rawValue
            let child = try XCTUnwrap(before.currentSnapshot(for: id)?.items.first)
            do {
                _ = try await browser.move(id, baseVersion: item.itemVersion.contentVersion, proposedName: "Renamed", proposedParent: nil)
                XCTFail("The lost reply cannot confirm the rename")
            } catch { XCTAssertEqual(error as? ADBFileError, .writeUnconfirmed) }
            do {
                _ = try await browser.item(for: id)
                XCTFail("The old path should have been retired")
            } catch { XCTAssertEqual(error as? ADBFileError, .notFound) }
            let listing = try await browser.snapshot(for: root.id)
            XCTAssertEqual(listing.items.first?.id, id)
            var state = try store.load()
            XCTAssertNil(state.item(for: child.id))
            _ = state.recordWorkingSet(on: [root.deviceID])
            XCTAssertEqual(state.workingSetChanges(from: before.currentWorkingSetAnchor)?.removed, [child.id])
        }
    }

    private func m6SaveAfterMove(
        named name: String, bytes payload: Data, published: OSAllocatedUnfairLock<Data>,
        heldAcknowledgement: (staged: XCTestExpectation, closed: XCTestExpectation)? = nil
    ) -> [ScriptedADBPeer.Exchange] {
        let flags = "stat_v2,ls_v2"
        let root = "/storage/emulated/0"
        let parents = ["/storage", "/storage/emulated", root]
        let parent = v2("LST2", mode: 0o40555)
        let base = m6FileStat(name, reply: v2("LST2", mode: 0o100444, size: 5, changedAt: 151)).dropFirst()
        let stage = OSAllocatedUnfairLock(initialState: "")
        let uploadBytes = OSAllocatedUnfairLock(initialState: Data())
        let reserve = m6MutationReply(output: "1b:87\n1b:87\n5:0:151:1b:87:8124\nreplace") { command in
            let prefix = "stage='./"
            guard let line = command.split(separator: "\n").first(where: { $0.hasPrefix(prefix) }) else {
                XCTFail("Missing scoped stage")
                return
            }
            stage.withLock { $0 = String(line.dropFirst(prefix.count).dropLast()) }
            XCTAssertTrue(command.contains("target='./\(name)'"))
        }.dropFirst(2)
        var send = ScriptedADBPeer.Exchange(steps: {
            let stagePath = root + "/" + stage.withLock { $0 }
            let upload = "\(stagePath)/\(name)"
            var requests = [self.host("host:transport-id:9"), self.host("sync:")]
            requests += (parents + [stagePath]).map { self.step(self.request("LST2", $0), parent) }
            requests.append(self.step(self.request("SEND", upload + ",0644")))
            var content = self.step(self.dataPacket(payload))
            content.didReceive = { uploadBytes.withLock { $0 = payload } }
            requests.append(content)
            let done = Data("DONE".utf8) + self.bytes(UInt32(42))
            if let heldAcknowledgement {
                requests.append(Step(request: done, fragments: [], didReceive: { heldAcknowledgement.staged.fulfill() }))
                return requests
            }
            requests.append(self.step(done, Data("OKAY".utf8) + self.bytes(UInt32(0))))
            requests.append(self.step(self.request("LST2", upload), self.v2("LST2", mode: 0o100644, size: UInt64(payload.count))))
            return requests
        })
        send.expectClientClose = heldAcknowledgement?.closed
        let transfer = storageRefresh(withCard: false) + [detailedDevices(storageRow), features(flags + ",shell_v2")]
            + base + reserve + [features(flags), send, detailedDevices(storageRow)]
        if heldAcknowledgement != nil { return transfer }
        let publish = m6MutationReply(output: "\(payload.count):42:152:1b:87:81a4\n") { command in
            XCTAssertTrue(command.contains("target='./\(name)'"))
            XCTAssertTrue(command.contains(#"mv -f -- "$source" ."#))
            published.withLock { $0 = uploadBytes.withLock { $0 } }
        }.dropFirst(2)
        let clean = m6MutationReply { command in
            XCTAssertTrue(command.contains(#"rmdir -- "$stage""#))
        }.dropFirst(2)
        return transfer + storageRefresh(withCard: false) + base + publish + clean
    }

    private func m6Fixture(
        _ exchanges: [ScriptedADBPeer.Exchange], directory: Bool = false, withChild: Bool = false, target: String? = nil,
        mountMetadata: ADBFileMetadata? = nil,
        run: (AndroidStorageBrowser, AndroidFileProviderItem, AndroidBrowseItem, AndroidBrowseState, AndroidBrowseStore,
              DeviceFolderStore, FileProviderExtension) async throws -> Void
    ) async throws {
        let volume = try XCTUnwrap(ADBStorageVolume.parse(Data(inventory(withCard: false).utf8)).first)
        let peer = try ScriptedADBPeer(exchanges)
        try await withStorageBrowser(on: peer, seed: { state, device in
            _ = state.migrateToStorageView()
            let mount = try XCTUnwrap(state.recordVolumes(for: device, mounts: [(volume, mountMetadata ?? self.storageDirectory)]).items.first)
            let entry = ADBDirectoryEntry(name: Data("Fixture".utf8), metadata: directory ? self.storageDirectory : self.storageFile)
            let targetEntry = target.map { ADBDirectoryEntry(name: Data($0.utf8), metadata: self.storageDirectory) }
            let listing = try state.recordContents(of: mount, entries: [entry] + (targetEntry.map { [$0] } ?? []))
            let source = try XCTUnwrap(listing.items.first { $0.filename == "Fixture" })
            if let target, let destination = listing.items.first(where: { $0.filename == target }) {
                _ = try state.recordContents(of: destination, entries: [])
            }
            if withChild { _ = try state.recordContents(of: source, entries: [.init(name: Data("Child".utf8), metadata: self.storageFile)]) }
            _ = state.recordWorkingSet(on: [device])
        }) { browser, state, store, devices, device in
            let root = try XCTUnwrap(state.currentSnapshot(for: AndroidBrowseState.identifier(deviceID: device))?.items.first)
            let source = try XCTUnwrap(state.currentSnapshot(for: root.id)?.items.first)
            AndroidDevicesLocation.fixture = (store, devices)
            defer { AndroidDevicesLocation.fixture = nil }
            let domain = NSFileProviderDomain(identifier: .init(rawValue: "m6-review"), displayName: "M6 review")
            let provider = FileProviderExtension(domain: domain, signalEnumerator: { _ in }) { _, _ in nil }
            try await run(browser, AndroidFileProviderItem(source), root, state, store, devices, provider)
        }
    }

    private func m6FileStat(_ name: String, reply: Data) -> [ScriptedADBPeer.Exchange] {
        let root = "/storage/emulated/0"
        let ancestor = v2("LST2", mode: 0o40555)
        var parents = ["/storage", "/storage/emulated", root]
        for component in name.split(separator: "/").dropLast() { parents.append(parents.last! + "/" + component) }
        let requests = parents.map { step(request("LST2", $0), ancestor) }
            + [step(request("LST2", "\(root)/\(name)"), reply)]
        return storageSync(requests, flags: "stat_v2,ls_v2")
    }

    private func m6MutationReply(
        output: String = "", status: UInt8 = 0, lostExit: Bool = false, flags: String = "stat_v2,ls_v2", inspect: @escaping (String) -> Void
    ) -> [ScriptedADBPeer.Exchange] {
        var fragments = [Data("OKAY".utf8), Data([status == 0 ? 1 : 2]) + bytes(UInt32(output.utf8.count)) + Data(output.utf8)]
        if !lostExit { fragments.append(Data([3]) + bytes(UInt32(1)) + Data([status])) }
        var service = Step(request: Data(), fragments: fragments)
        service.inspectHostService = { body in
            let command = String(decoding: body, as: UTF8.self)
            XCTAssertTrue(command.hasPrefix("shell,v2,raw:"))
            inspect(command)
        }
        return [detailedDevices(storageRow), features(flags + ",shell_v2"),
                .init(steps: [host("host:transport-id:9"), service], disconnect: lostExit), detailedDevices(storageRow)]
    }
}

private final class M6MoveTemplate: NSObject, NSFileProviderItem {
    let itemIdentifier: NSFileProviderItemIdentifier
    let filename: String
    let parentItemIdentifier: NSFileProviderItemIdentifier

    init(itemIdentifier: NSFileProviderItemIdentifier, filename: String, parentItemIdentifier: NSFileProviderItemIdentifier) {
        self.itemIdentifier = itemIdentifier
        self.filename = filename
        self.parentItemIdentifier = parentItemIdentifier
    }
}

private struct M6DirectoryReplies {
    let listing, parent, readable, denied, stat, absent: [ScriptedADBPeer.Exchange]
}

private final class M6ItemsObserver: NSObject, NSFileProviderEnumerationObserver {
    private var items: [AndroidFileProviderItem] = []
    private let finish: (Result<[AndroidFileProviderItem], Error>) -> Void

    init(finish: @escaping (Result<[AndroidFileProviderItem], Error>) -> Void) { self.finish = finish }

    func didEnumerate(_ items: [NSFileProviderItem]) {
        self.items.append(contentsOf: items.compactMap { $0 as? AndroidFileProviderItem })
    }

    func finishEnumerating(upTo nextPage: NSFileProviderPage?) { finish(.success(items)) }
    func finishEnumeratingWithError(_ error: Error) { finish(.failure(error)) }
}
