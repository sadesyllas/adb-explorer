
import FileProvider
import os
import UniformTypeIdentifiers

// Only the shared App Group storage paths are redirected for this replay.
enum AndroidDevicesLocation {
    static var fixture: (AndroidBrowseStore, DeviceFolderStore)?
    static let displayName = ADBKit.AndroidDevicesLocation.displayName

    static func browseStore() throws -> AndroidBrowseStore { try XCTUnwrap(fixture?.0) }
    static func deviceFolderStore() throws -> DeviceFolderStore { try XCTUnwrap(fixture?.1) }
}

private final class M5FolderTemplate: NSObject, NSFileProviderItem {
    let itemIdentifier = NSFileProviderItemIdentifier("temporary-folder")
    let parentItemIdentifier: NSFileProviderItemIdentifier
    let filename: String
    let m5ContentType: UTType
    var contentType: UTType { m5ContentType }

    init(parentID: String, filename: String, contentType: UTType = .folder) {
        parentItemIdentifier = .init(rawValue: parentID)
        self.filename = filename
        m5ContentType = contentType
    }
}

private final class M5EnumerationObserver: NSObject, NSFileProviderEnumerationObserver {
    private var sizes: [String: UInt64] = [:]
    let finish: (Result<[String: UInt64], Error>) -> Void

    init(finish: @escaping (Result<[String: UInt64], Error>) -> Void) { self.finish = finish }

    func didEnumerate(_ updatedItems: [NSFileProviderItem]) {
        for case let item as AndroidFileProviderItem in updatedItems {
            sizes[item.filename] = item.documentSize?.uint64Value
        }
    }

    func finishEnumerating(upTo nextPage: NSFileProviderPage?) { finish(.success(sizes)) }
    func finishEnumeratingWithError(_ error: Error) { finish(.failure(error)) }
}

extension ADBFileSystemTests {
    func testM5ExtensionMergesIndependentSiblingAndSignalsOneFollowUp() async throws {
        try await assertM5Import(.delayed(.newerSibling))
    }

    func testM5ExtensionConfirmsAnImportWithNoConcurrentRefresh() async throws {
        try await assertM5Import(.ordinary)
    }

    func testM5ExtensionReconcilesPartialAndPreallocatedImports() async throws {
        try await assertM5Import(.partial)
        try await assertM5Import(.preallocated)
    }

    func testM5ExtensionKeepsTheConfirmedVersionAfterADelayedPartialListing() async throws {
        try await assertM5Import(.delayed(.partial))
        try await assertM5Import(.delayed(.agrees))
    }

    func testM5ExtensionPublishesTheLaterPhoneEditInTheSameDelayedRefresh() async throws {
        try await assertM5Import(.delayed(.directoryEdit))
        try await assertM5Import(.delayed(.workingSetEdit))
    }

    func testM5ExtensionUsesTheCurrentDestinationWhenTheDelayedListingIsOutdated() async throws {
        try await assertM5Import(.delayed(.furtherEdit))
        try await assertM5Import(.delayed(.replaced))
        try await assertM5Import(.delayed(.removed))
        try await assertM5Import(.delayed(.listableFolder))
        try await assertM5Import(.delayed(.deniedFolder))
    }

    func testM5ExtensionPreservesNewerCacheEvidenceWhileTheDelayedListingRechecks() async throws {
        try await assertM5Import(.delayed(.superseded))
        try await assertM5Import(.delayed(.overlappingListing))
    }

    func testM5ExtensionRetainsLaterEditsAndReplacementInodesAfterImport() async throws {
        try await assertM5Import(.laterEdit)
        try await assertM5Import(.replacementDuringStat)
    }

    func testM5ExtensionKeepsImportUnconfirmedWhenTheFinalReplyIsLost() async throws {
        try await assertM5Import(.lostAcknowledgement)
    }

    private enum ImportScenario: Equatable {
        case ordinary, partial, preallocated, laterEdit, replacementDuringStat, lostAcknowledgement
        case delayed(DelayedImport)
    }

    private enum DelayedImport {
        case partial, agrees, directoryEdit, workingSetEdit, furtherEdit, replaced, removed, listableFolder, deniedFolder
        case superseded, newerSibling, overlappingListing

        var afterPublication: Bool { self != .partial }
        var pausesStat: Bool { self == .superseded || self == .newerSibling || self == .overlappingListing }
    }

    private func assertM5Import(_ scenario: ImportScenario) async throws {
        let delayedImport: DelayedImport?
        if case let .delayed(value) = scenario { delayedImport = value } else { delayedImport = nil }
        let flags = "stat_v2,ls_v2"
        let root = "/storage/emulated/0"
        let ancestors = ["/storage", "/storage/emulated"]
        let name = "Import.txt"
        let member = Data(name.utf8)
        let contents = Data("complete Mac input".utf8)
        let size = UInt64(contents.count)
        let partialSize: UInt64 = scenario == .preallocated ? size : 2
        let final = ADBFileMetadata(mode: 0o100644, size: size, modificationTime: 42, changeTime: 159,
                                    filesystem: 27, inode: 101)
        let completeStamp = "\(size):42:159:1b:101:81a4\n"
        let laterStamp = "27:43:160:1b:101:81a4\n"
        let done = v2("DONE", name: Data())
        let sibling = Data("Sibling.txt".utf8)
        let firstSibling = v2("DNT2", mode: 0o100644, size: 7, name: sibling)
        let refreshedSibling = v2("DNT2", mode: 0o100644, size: 9, time: 44, name: sibling)
        let independent = Data("Independent.txt".utf8)
        let initialIndependent = delayedImport == .newerSibling ? v2("DNT2", mode: 0o100644, size: 3, name: independent) : Data()
        let delayedIndependent = delayedImport == .newerSibling ? v2("DNT2", mode: 0o100644, size: 6, name: independent) : Data()
        func listingEntry(size: UInt64, time: Int64 = 42, changeTime: Int64, inode: UInt64) -> Data {
            var entry = v2("DNT2", mode: 0o100644, size: size, time: time, changedAt: changeTime, name: member)
            entry.replaceSubrange(16..<24, with: bytes(inode))
            return entry
        }
        let refreshVolumes = storageRefresh(withCard: false)
        let initialListing = storageListing(path: Data(root.utf8), ancestors: ancestors, reply: firstSibling + initialIndependent + done)
        let stage = OSAllocatedUnfairLock(initialState: "")
        let reserve = m5MutationReply(output: "1b:87\n1b:87\n\nzip") { command in
            let stageLine = command.split(separator: "\n").first { $0.hasPrefix("stage='./.adb-explorer-upload-") }
            guard let stageLine else { return XCTFail("Missing stage path in reservation") }
            stage.withLock { $0 = String(stageLine.dropFirst("stage='./".count).dropLast()) }
        }
        var archive = try ADBImportArchive(name: member, size: size)
        archive.record(contents)
        let archiveData = [archive.header, contents, archive.footer].map(dataPacket)
        let stagedSize = archive.stagedSize
        let send = ScriptedADBPeer.Exchange(steps: {
            let stagePath = root + "/" + stage.withLock { $0 }
            let payload = stagePath + "/contents.zip"
            let directories = ancestors + [root, stagePath]
            var requests = [self.host("host:transport-id:9"), self.host("sync:")]
            requests += directories.map { self.step(self.request("LST2", $0), self.v2("LST2", mode: 0o40755)) }
            requests.append(self.step(self.request("SEND", payload + ",0644")))
            requests += archiveData.map { self.step($0) }
            requests.append(self.step(Data("DONE".utf8) + self.bytes(UInt32(87)), Data("OKAY".utf8) + self.bytes(UInt32(0))))
            requests.append(self.step(self.request("LST2", payload), self.v2("LST2", mode: 0o100644, size: stagedSize)))
            return requests
        })
        let probeParent = storageListing(path: Data(root.utf8), ancestors: ancestors,
                                         reply: v2("DNT2", mode: 0o40755, name: Data(".".utf8)) + done)
        let publicationStarted = expectation(description: "Upload reached the exclusive publication command")
        let publicationReply = DispatchGroup()
        publicationReply.enter()
        var releasedPublication = false
        defer { if !releasedPublication { publicationReply.leave() } }
        let publish = m5MutationReply(output: completeStamp, replyAfter: publicationReply,
                                      omitExit: scenario == .lostAcknowledgement) { command in
            XCTAssertTrue(command.contains("/system/bin/unzip -n"))
            publicationStarted.fulfill()
        }.suffix(2)
        let cleanupStarted = delayedImport?.afterPublication == true
            ? expectation(description: "Android confirmed the import and started cleanup") : nil
        let cleanupReply = DispatchGroup()
        cleanupReply.enter()
        var releasedCleanup = false
        defer { if !releasedCleanup { cleanupReply.leave() } }
        let clean = m5MutationReply(output: "", replyAfter: cleanupStarted == nil ? nil : cleanupReply) { command in
            XCTAssertTrue(command.contains("rmdir -- \"$stage\""))
            XCTAssertFalse(command.contains("rm -- \"$target\""))
            cleanupStarted?.fulfill()
        }.suffix(2)

        var exchanges = refreshVolumes + initialListing + reserve
        exchanges += [features(flags + ",shell_v2"), send, detailedDevices(storageRow)]
        exchanges += refreshVolumes + probeParent + publish
        let partialListing = refreshedSibling + listingEntry(size: partialSize, changeTime: 158, inode: 101) + done
        let staleReply = DispatchGroup()
        staleReply.enter()
        var releasedListing = false
        defer { if !releasedListing { staleReply.leave() } }
        let listingStarted = delayedImport.map { _ in expectation(description: "The phone sampled the delayed listing") }
        if let delayedImport {
            if delayedImport.afterPublication { exchanges += clean }
            let listed: Data
            switch delayedImport {
            case .partial: listed = listingEntry(size: 2, changeTime: 158, inode: 101)
            case .agrees: listed = listingEntry(size: size, changeTime: 159, inode: 101)
            default: listed = listingEntry(size: 27, time: 43, changeTime: 160, inode: 101)
            }
            var requests = (ancestors + [root]).map { step(request("LST2", $0), v2("LST2", mode: 0o40555)) }
            requests.insert(contentsOf: [host("host:transport-id:9"), host("sync:")], at: 0)
            let listPrelude = requests
            let listing = ScriptedADBPeer.Exchange(steps: {
                let stageEntry = self.v2("DNT2", mode: 0o40755, name: Data(stage.withLock { $0 }.utf8))
                var deferred = self.step(self.request("LIS2", root), refreshedSibling + delayedIndependent + stageEntry + listed + done)
                deferred.didReceive = { listingStarted?.fulfill() }
                deferred.replyAfter = staleReply
                return listPrelude + [deferred]
            })
            exchanges += refreshVolumes + [detailedDevices(storageRow), features(flags), listing, detailedDevices(storageRow)]
            if !delayedImport.afterPublication { exchanges += clean }
        } else if scenario != .ordinary {
            exchanges += refreshVolumes + storageListing(path: Data(root.utf8), ancestors: ancestors, reply: partialListing)
            exchanges += clean
        } else {
            exchanges += clean
        }

        let statStarted = scenario == .replacementDuringStat || delayedImport?.pausesStat == true
            ? expectation(description: "Recheck sampled the named destination") : nil
        let statReply = DispatchGroup()
        statReply.enter()
        var releasedStat = false
        defer { if !releasedStat { statReply.leave() } }
        let secondListingStarted = delayedImport == .overlappingListing
            ? expectation(description: "Another listing sampled the uploaded version before the recheck returned") : nil
        let secondListingReply = DispatchGroup()
        secondListingReply.enter()
        var releasedSecondListing = false
        defer { if !releasedSecondListing { secondListingReply.leave() } }
        switch scenario {
        case .partial, .preallocated, .laterEdit, .replacementDuringStat:
            let hold = scenario == .replacementDuringStat
            exchanges += m5MutationReply(output: scenario == .laterEdit ? laterStamp : completeStamp,
                                         replyAfter: hold ? statReply : nil) { command in
                XCTAssertTrue(command.contains("target='./Import.txt'"))
                XCTAssertTrue(command.contains("stat_value '%s:%Y:%Z:%D:%i:%f' \"$target\""))
                XCTAssertFalse(command.contains("unzip"))
                statStarted?.fulfill()
            }
            if hold {
                let replacement = refreshedSibling + listingEntry(size: size, changeTime: 159, inode: 222) + done
                exchanges += refreshVolumes + storageListing(path: Data(root.utf8), ancestors: ancestors, reply: replacement)
            }
        case .delayed(let delay) where delay != .agrees:
            var live = laterStamp
            var status: UInt8 = 0
            switch delay {
            case .partial: live = completeStamp
            case .furtherEdit: live = "39:45:161:1b:101:81a4\n"
            case .replaced: live = "\(size):42:159:1b:222:81a4\n"
            case .removed:
                status = 1
                live = "stat: No such file or directory\n"
            case .listableFolder, .deniedFolder: live = "4096:45:161:1b:222:41ed\n"
            default: break
            }
            exchanges += m5MutationReply(output: live, replyAfter: delay.pausesStat ? statReply : nil, status: status) { command in
                XCTAssertTrue(command.contains("target='./Import.txt'"))
                XCTAssertTrue(command.contains("stat_value '%s:%Y:%Z:%D:%i:%f' \"$target\""))
                XCTAssertFalse(command.contains("unzip"))
                statStarted?.fulfill()
            }
            let parentRequests = (ancestors + [root]).map { step(request("LST2", $0), v2("LST2", mode: 0o40555)) }
            switch delay {
            case .listableFolder:
                let target = root + "/" + name
                var folder = v2("LST2", mode: 0o40755)
                folder.replaceSubrange(16..<24, with: bytes(UInt64(222)))
                let dot = v2("DNT2", mode: 0o40755, name: Data(".".utf8)) + done
                exchanges += storageSync(parentRequests + [
                    step(request("LST2", target), folder), step(request("LIS2", target), dot)
                ], flags: flags)
            case .deniedFolder:
                exchanges += storageSync(parentRequests + [step(request("LST2", root + "/" + name), v2("LST2", error: 13))], flags: flags)
            case .superseded:
                let newest = v2("DNT2", mode: 0o100644, size: 13, time: 47, name: sibling)
                    + listingEntry(size: 51, time: 46, changeTime: 162, inode: 303) + done
                exchanges += refreshVolumes + storageListing(path: Data(root.utf8), ancestors: ancestors, reply: newest)
            case .newerSibling:
                let newest = v2("LST2", mode: 0o100644, size: 11, time: 47, changedAt: 162)
                exchanges += refreshVolumes + storageSync(
                    parentRequests + [step(request("LST2", root + "/Sibling.txt"), newest)], flags: flags
                )
            case .overlappingListing:
                let earlier = firstSibling + listingEntry(size: size, changeTime: 159, inode: 101) + done
                var deferred = step(request("LIS2", root), earlier)
                deferred.didReceive = { secondListingStarted?.fulfill() }
                deferred.replyAfter = secondListingReply
                exchanges += refreshVolumes + storageSync(parentRequests + [deferred], flags: flags)
            default: break
            }
        case .ordinary, .delayed, .lostAcknowledgement: break
        }

        let peer = try ScriptedADBPeer(exchanges)
        let local = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try contents.write(to: local, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: local) }
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 87)], ofItemAtPath: local.path)
        let mounts = try ADBStorageVolume.parse(Data(inventory(withCard: false).utf8))
        try await withStorageBrowser(on: peer, seed: { state, id in
            _ = state.migrateToStorageView()
            _ = state.recordVolumes(for: id, mounts: mounts.map { ($0, self.storageDirectory) })
        }) { _, before, store, devices, id in
            let mount = try XCTUnwrap(before.currentSnapshot(for: AndroidBrowseState.identifier(deviceID: id))?.items.first)
            let itemID = AndroidBrowseState.identifier(in: mount, path: try mount.path.appending(member))
            AndroidDevicesLocation.fixture = (store, devices)
            defer { AndroidDevicesLocation.fixture = nil }
            let signaled = delayedImport == .newerSibling
                ? expectation(description: "The extension requested the folder and working-set follow-up") : nil
            let signals = OSAllocatedUnfairLock(initialState: [NSFileProviderItemIdentifier]())
            let provider = FileProviderExtension(
                domain: NSFileProviderDomain(identifier: .init(rawValue: "m5-fixture"), displayName: "M5 fixture"),
                presentSaveConflict: { _ in XCTFail("Create presented a save conflict notice") },
                signalEnumerator: { identifier in
                    let count = signals.withLock {
                        $0.append(identifier)
                        return $0.count
                    }
                    if count == 2 { signaled?.fulfill() }
                }
            ) { _, _ in nil }
            let browser = try provider.browser.get()
            let completion = expectation(description: "Finder received its import result")
            let confirmed = scenario != .laterEdit && scenario != .replacementDuringStat && scenario != .lostAcknowledgement
            _ = provider.createItem(basedOn: M5FolderTemplate(parentID: mount.id, filename: name, contentType: .data),
                                    fields: [.filename, .parentItemIdentifier, .contents], contents: local, options: [],
                                    request: NSFileProviderRequest()) { item, pending, fetch, error in
                if confirmed {
                    let item = item as? AndroidFileProviderItem
                    XCTAssertNil(error)
                    XCTAssertEqual(item?.itemIdentifier.rawValue, itemID)
                    XCTAssertEqual(item?.documentSize?.uint64Value, size)
                    XCTAssertEqual(item?.itemVersion.contentVersion, final.contentVersion)
                } else {
                    XCTAssertNil(item)
                    XCTAssertEqual((error as NSError?)?.code, CocoaError.fileWriteUnknown.rawValue)
                    let expected = scenario == .lostAcknowledgement ? ADBFileError.importUnconfirmed : .writeUnconfirmed
                    XCTAssertEqual(error?.localizedDescription, expected.localizedDescription)
                }
                XCTAssertTrue(pending.isEmpty)
                XCTAssertFalse(fetch)
                completion.fulfill()
            }
            await fulfillment(of: [publicationStarted], timeout: 5)
            var delayed: Task<AndroidBrowseState.Snapshot, Error>?
            var observedAnchor: UUID?
            if let cleanupStarted {
                publicationReply.leave()
                releasedPublication = true
                await fulfillment(of: [cleanupStarted], timeout: 3)
            }
            if let listingStarted, let delayedImport {
                delayed = Task {
                    if delayedImport == .newerSibling {
                        let enumerator = try provider.enumerator(for: .workingSet, request: NSFileProviderRequest())
                        let sizes: [String: UInt64] = try await withCheckedThrowingContinuation { continuation in
                            let observer = M5EnumerationObserver { continuation.resume(with: $0) }
                            let page = NSFileProviderPage(NSFileProviderPage.initialPageSortedByName as Data)
                            enumerator.enumerateItems(for: observer, startingAt: page)
                        }
                        XCTAssertEqual(sizes[name], 27)
                        XCTAssertEqual(sizes["Sibling.txt"], 11)
                        XCTAssertEqual(sizes["Independent.txt"], 6)
                        let working = try XCTUnwrap(store.load().workingSetChanges(from: nil))
                        return AndroidBrowseState.Snapshot(anchor: working.anchor, items: working.updated)
                    }
                    return try await provider.fixtureLiveWork {
                        if delayedImport == .workingSetEdit { return try await browser.refreshWorkingSet().1 }
                        return try await browser.snapshot(for: mount.id)
                    }
                }
                await fulfillment(of: [listingStarted], timeout: 3)
            } else if scenario != .ordinary {
                let current = try await provider.fixtureLiveWork { try await browser.snapshot(for: mount.id) }
                XCTAssertEqual(current.items.first(where: { $0.id == itemID })?.metadata.size, partialSize)
                observedAnchor = current.anchor
            }
            if !releasedPublication {
                publicationReply.leave()
                releasedPublication = true
            }
            if cleanupStarted != nil {
                cleanupReply.leave()
                releasedCleanup = true
            }
            if scenario == .replacementDuringStat, let statStarted {
                await fulfillment(of: [statStarted], timeout: 3)
                let latest = try await provider.fixtureLiveWork { try await browser.snapshot(for: mount.id) }
                XCTAssertEqual(latest.items.first(where: { $0.id == itemID })?.metadata.inode, 222)
                statReply.leave()
                releasedStat = true
            }
            await fulfillment(of: [completion], timeout: 5)
            if let delayed {
                staleReply.leave()
                releasedListing = true
                var secondListing: Task<AndroidBrowseState.Snapshot, Error>?
                if let statStarted {
                    await fulfillment(of: [statStarted], timeout: 3)
                    if delayedImport == .superseded {
                        let (_, latest, _) = try await provider.fixtureLiveWork { try await browser.refreshWorkingSet() }
                        XCTAssertEqual(latest.items.first(where: { $0.id == itemID })?.metadata.inode, 303)
                    } else if let secondListingStarted {
                        secondListing = Task {
                            try await provider.fixtureLiveWork { try await browser.refreshWorkingSet().1 }
                        }
                        await fulfillment(of: [secondListingStarted], timeout: 3)
                    } else {
                        let siblingID = AndroidBrowseState.identifier(in: mount, path: try mount.path.appending(sibling))
                        let latest = try await provider.fixtureLiveWork { try await browser.item(for: siblingID) }
                        XCTAssertEqual(latest.metadata.size, 11)
                    }
                    statReply.leave()
                    releasedStat = true
                }
                let returned = try await delayed.value
                let expected = try store.load().item(for: itemID)
                XCTAssertEqual(returned.items.first(where: { $0.id == itemID }), expected)
                XCTAssertFalse(returned.items.contains { $0.filename == stage.withLock { $0 } })
                if delayedImport == .workingSetEdit {
                    let working = try store.load().workingSetChanges(from: nil)
                    XCTAssertEqual(working?.anchor, returned.anchor)
                    XCTAssertEqual(working?.updated.first(where: { $0.id == itemID })?.metadata.size, 27)
                }
                if let secondListing {
                    secondListingReply.leave()
                    releasedSecondListing = true
                    let working = try await secondListing.value
                    XCTAssertEqual(working.items.first(where: { $0.id == itemID })?.metadata.size, 27)
                    XCTAssertEqual(working.items.first(where: { $0.path.components.last == sibling })?.metadata.size, 9)
                }
            }
            let stored = try store.load()
            let winning = stored.item(for: itemID)?.metadata
            switch scenario {
            case .laterEdit:
                XCTAssertEqual(winning?.size, 27)
                XCTAssertEqual(winning?.changeTime, 160)
            case .replacementDuringStat, .delayed(.replaced): XCTAssertEqual(winning?.inode, 222)
            case .lostAcknowledgement: XCTAssertEqual(winning?.size, partialSize)
            case .delayed(.furtherEdit): XCTAssertEqual(winning?.size, 39)
            case .delayed(.removed), .delayed(.deniedFolder): XCTAssertNil(winning)
            case .delayed(.listableFolder):
                let visible = try XCTUnwrap(stored.item(for: itemID))
                XCTAssertEqual(visible.metadata.kind, .directory)
                XCTAssertTrue(AndroidFileProviderItem(visible).capabilities.contains(.allowsAddingSubItems))
            case .delayed(.superseded): XCTAssertEqual(winning?.inode, 303)
            case .delayed(.directoryEdit), .delayed(.workingSetEdit), .delayed(.newerSibling), .delayed(.overlappingListing):
                XCTAssertEqual(winning?.size, 27)
                XCTAssertEqual(winning?.changeTime, 160)
            default: XCTAssertEqual(winning, final)
            }
            let storedSibling = stored.currentSnapshot(for: mount.id)?.items.first { $0.path.components.last == sibling }
            switch scenario {
            case .ordinary: XCTAssertEqual(storedSibling?.metadata.size, 7)
            case .delayed(.superseded): XCTAssertEqual(storedSibling?.metadata.size, 13)
            case .delayed(.newerSibling): XCTAssertEqual(storedSibling?.metadata.size, 11)
            default: XCTAssertEqual(storedSibling?.metadata.size, 9)
            }
            if let signaled {
                await fulfillment(of: [signaled], timeout: 3)
                XCTAssertEqual(signals.withLock { $0 }, [.init(rawValue: mount.id), .workingSet])
                let retry = await browser.takeFollowUpRefreshes(for: nil)
                XCTAssertTrue(retry.folders.isEmpty)
                XCTAssertFalse(retry.workingSet)
                let storedSecondSibling = stored.currentSnapshot(for: mount.id)?.items.first { $0.path.components.last == independent }
                XCTAssertEqual(storedSecondSibling?.metadata.size, 6)
                XCTAssertEqual(stored.workingSetChanges(from: nil)?.updated.first { $0.id == storedSecondSibling?.id }?.metadata.size, 6)
            }
            if confirmed, let observedAnchor {
                XCTAssertEqual(stored.changes(for: mount.id, from: observedAnchor)?.updated.map(\.id), [itemID])
            }
            XCTAssertEqual(try Data(contentsOf: local), contents)
        }
    }

    func testM5ExtensionCreatesFolderAndPublishesItsID() async throws {
        let root = "/storage/emulated/0"
        let name = "Finder '26"
        let dot = v2("DNT2", mode: 0o40775, name: Data(".".utf8)) + v2("DONE", name: Data())
        let listing = storageListing(path: Data(root.utf8), ancestors: ["/storage", "/storage/emulated"], reply: dot)
        let create = m5MutationReply(output: "4096:180:181:1b:101:41ed\n") { command in
            XCTAssertTrue(command.contains("target='./Finder '\\''26'"))
            XCTAssertTrue(command.contains("mkdir -- \"$target\""))
            XCTAssertTrue(command.contains("[ \"$(mounted_id)\" = '1b:87' ] || exit 20"))
        }
        var childDirectory = v2("LST2", mode: 0o40755)
        childDirectory.replaceSubrange(16..<24, with: bytes(UInt64(101)))
        let parentPath = root + "/" + name
        let childAncestors = ["/storage", "/storage/emulated", root].map {
            step(request("LST2", $0), v2("LST2", mode: 0o40755))
        }
        let childListing = storageSync(childAncestors + [
            step(request("LST2", parentPath), childDirectory), step(request("LIS2", parentPath), dot)
        ], flags: "stat_v2,ls_v2")
        let createChild = m5MutationReply(output: "4096:182:183:1b:102:41ed\n") { command in
            XCTAssertTrue(command.contains("target='./Contents'"))
            XCTAssertTrue(command.contains("[ \"$(stat_value '%D:%i' .)\" = '1b:101' ] || exit 20"))
        }
        let peer = try ScriptedADBPeer(storageRefresh(withCard: false) + listing + create
                                      + storageRefresh(withCard: false) + childListing + createChild)
        let mounts = try ADBStorageVolume.parse(Data(inventory(withCard: false).utf8))
        try await withStorageBrowser(on: peer, seed: { state, id in
            _ = state.migrateToStorageView()
            _ = state.recordVolumes(for: id, mounts: mounts.map { ($0, self.storageDirectory) })
        }) { _, before, store, devices, id in
            let parentID = AndroidBrowseState.identifier(deviceID: id)
            let parent = try XCTUnwrap(before.currentSnapshot(for: parentID)?.items.first)
            let template = M5FolderTemplate(parentID: parent.id, filename: name)
            XCTAssertEqual((template as NSFileProviderItem).contentType, .folder)
            AndroidDevicesLocation.fixture = (store, devices)
            defer { AndroidDevicesLocation.fixture = nil }
            let provider = self.m5Provider { _ in XCTFail("Folder creation presented a save conflict notice") }
            let completion = expectation(description: "Created folder callback")
            var created: NSFileProviderItemIdentifier?
            _ = provider.createItem(basedOn: template, fields: [.filename, .parentItemIdentifier], contents: nil,
                                    options: [.mayAlreadyExist], request: NSFileProviderRequest()) { item, pending, fetch, error in
                XCTAssertNil(error)
                XCTAssertTrue(pending.isEmpty)
                XCTAssertFalse(fetch)
                XCTAssertEqual(item?.filename, name)
                XCTAssertEqual(item?.parentItemIdentifier.rawValue, parent.id)
                XCTAssertTrue(item?.capabilities?.contains(.allowsAddingSubItems) == true)
                created = item?.itemIdentifier
                completion.fulfill()
            }
            await fulfillment(of: [completion], timeout: 5)
            let identifier = try XCTUnwrap(created)
            XCTAssertEqual(try store.load().item(for: identifier.rawValue)?.metadata.inode, 101)

            let child = M5FolderTemplate(parentID: identifier.rawValue, filename: "Contents")
            let childCompletion = expectation(description: "Child of reimported folder was created")
            _ = provider.createItem(basedOn: child, fields: [.filename, .parentItemIdentifier], contents: nil,
                                    options: [.mayAlreadyExist], request: NSFileProviderRequest()) { item, _, _, error in
                XCTAssertNil(error)
                XCTAssertEqual(item?.parentItemIdentifier, identifier)
                XCTAssertEqual(item?.filename, "Contents")
                childCompletion.fulfill()
            }
            await fulfillment(of: [childCompletion], timeout: 5)
        }
    }

    func testM5ExtensionDistinguishesMatchingFoldersCollisionsAndDatalessFiles() async throws {
        let root = "/storage/emulated/0"
        let name = "Recovered"
        let nameBytes = Data(name.utf8)
        let ancestors = ["/storage", "/storage/emulated"]
        let done = v2("DONE", name: Data())
        let dot = v2("DNT2", mode: 0o40755, name: Data(".".utf8)) + done
        let directory = v2("DNT2", mode: 0o40755, name: nameBytes) + done
        let file = v2("DNT2", mode: 0o100644, size: 12, name: nameBytes) + done
        let initial = storageRefresh(withCard: false)
        let probe = storageListing(path: Data((root + "/" + name).utf8), ancestors: ancestors + [root], reply: dot)
        let peer = try ScriptedADBPeer(
            initial + storageListing(path: Data(root.utf8), ancestors: ancestors, reply: directory) + probe
            + initial + storageListing(path: Data(root.utf8), ancestors: ancestors, reply: file)
            + initial + storageListing(path: Data(root.utf8), ancestors: ancestors, reply: dot)
        )
        let mounts = try ADBStorageVolume.parse(Data(inventory(withCard: false).utf8))
        try await withStorageBrowser(on: peer, seed: { state, id in
            _ = state.migrateToStorageView()
            _ = state.recordVolumes(for: id, mounts: mounts.map { ($0, self.storageDirectory) })
        }) { _, before, store, devices, id in
            let parent = try XCTUnwrap(before.currentSnapshot(for: AndroidBrowseState.identifier(deviceID: id))?.items.first)
            let path = try parent.path.appending(nameBytes)
            let expectedID = AndroidBrowseState.identifier(in: parent, path: path)
            AndroidDevicesLocation.fixture = (store, devices)
            defer { AndroidDevicesLocation.fixture = nil }
            let provider = self.m5Provider { _ in XCTFail("Reconciliation presented a save conflict notice") }
            for (type, returned, failure) in [
                (UTType.folder, expectedID as String?, nil as Int?),
                (.folder, nil, NSFileProviderError.filenameCollision.rawValue),
                (.data, nil, nil)
            ] {
                let template = M5FolderTemplate(parentID: parent.id, filename: name, contentType: type)
                let completion = expectation(description: "Reconciliation callback")
                _ = provider.createItem(basedOn: template, fields: [.filename, .parentItemIdentifier], contents: nil,
                                        options: [.mayAlreadyExist], request: NSFileProviderRequest()) { item, pending, fetch, error in
                    XCTAssertEqual(item?.itemIdentifier.rawValue, returned)
                    XCTAssertEqual((error as NSError?)?.code, failure)
                    XCTAssertTrue(pending.isEmpty)
                    XCTAssertFalse(fetch)
                    completion.fulfill()
                }
                await fulfillment(of: [completion], timeout: 5)
            }
        }
    }

    func testM5ExtensionRejectsAReplacementVolumeBeforeMutatingIt() async throws {
        let root = "/storage/emulated/0"
        let ancestors = ["/storage", "/storage/emulated"].map {
            step(request("LST2", $0), v2("LST2", mode: 0o40755))
        }
        var replacement = v2("LST2", mode: 0o40755)
        replacement.replaceSubrange(8..<16, with: bytes(UInt64(28)))
        let listing = storageSync(ancestors + [
            step(request("LST2", root), replacement),
            step(request("LIS2", root), v2("DNT2", mode: 0o40755, name: Data(".".utf8)) + v2("DONE", name: Data()))
        ], flags: "stat_v2,ls_v2")
        let attempt = storageRefresh(withCard: false) + listing
        let peer = try ScriptedADBPeer(attempt + attempt)
        let contents = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("Mac fixture".utf8).write(to: contents, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: contents) }
        let mounts = try ADBStorageVolume.parse(Data(inventory(withCard: false).utf8))
        try await withStorageBrowser(on: peer, seed: { state, id in
            _ = state.migrateToStorageView()
            _ = state.recordVolumes(for: id, mounts: mounts.map { ($0, self.storageDirectory) })
        }) { _, before, store, devices, id in
            let parent = try XCTUnwrap(before.currentSnapshot(for: AndroidBrowseState.identifier(deviceID: id))?.items.first)
            AndroidDevicesLocation.fixture = (store, devices)
            defer { AndroidDevicesLocation.fixture = nil }
            let provider = self.m5Provider { _ in XCTFail("Create presented a save conflict notice") }
            for type in [UTType.folder, .data] {
                let template = M5FolderTemplate(parentID: parent.id, filename: "Rejected", contentType: type)
                let completion = expectation(description: "Replacement mount rejected")
                _ = provider.createItem(basedOn: template, fields: [.filename, .parentItemIdentifier],
                                        contents: type == .data ? contents : nil, options: [],
                                        request: NSFileProviderRequest()) { item, _, _, error in
                    XCTAssertNil(item)
                    XCTAssertEqual((error as NSError?)?.code, NSFileProviderError.noSuchItem.rawValue)
                    completion.fulfill()
                }
                await fulfillment(of: [completion], timeout: 5)
                XCTAssertNil(try store.load().currentSnapshot(for: parent.id))
            }
        }
    }

    func testM5ExtensionResolvesAQueuedWriteAfterTheEarlierWriterFinishes() async throws {
        let root = "/storage/emulated/0"
        let ancestors = ["/storage", "/storage/emulated"]
        let dot = v2("DNT2", mode: 0o40755, name: Data(".".utf8)) + v2("DONE", name: Data())
        let originalListing = storageListing(path: Data(root.utf8), ancestors: ancestors, reply: dot)
        let firstStarted = expectation(description: "The first folder creation is waiting for its reply")
        let releaseFirst = DispatchGroup()
        releaseFirst.enter()
        var released = false
        defer { if !released { releaseFirst.leave() } }
        let firstWrite = m5MutationReply(output: "4096:180:181:1b:101:41ed\n", replyAfter: releaseFirst) { command in
            XCTAssertTrue(command.contains("target='./First'"))
            firstStarted.fulfill()
        }
        var replacement = v2("LST2", mode: 0o40755)
        replacement.replaceSubrange(8..<16, with: bytes(UInt64(28)))
        let replacementListing = storageSync(ancestors.map {
            step(request("LST2", $0), v2("LST2", mode: 0o40755))
        } + [step(request("LST2", root), replacement), step(request("LIS2", root), dot)], flags: "stat_v2,ls_v2")
        let replacementRefresh = [detailedDevices(storageRow), features("stat_v2,ls_v2,shell_v2"),
                                  mountReport(inventory(withCard: false)), detailedDevices(storageRow)] + replacementListing
        let peer = try ScriptedADBPeer(storageRefresh(withCard: false) + originalListing + firstWrite + replacementRefresh)
        let mounts = try ADBStorageVolume.parse(Data(inventory(withCard: false).utf8))
        try await withStorageBrowser(on: peer, seed: { state, id in
            _ = state.migrateToStorageView()
            _ = state.recordVolumes(for: id, mounts: mounts.map { ($0, self.storageDirectory) })
        }) { _, before, store, devices, id in
            let parent = try XCTUnwrap(before.currentSnapshot(for: AndroidBrowseState.identifier(deviceID: id))?.items.first)
            AndroidDevicesLocation.fixture = (store, devices)
            defer { AndroidDevicesLocation.fixture = nil }
            let provider = self.m5Provider { _ in XCTFail("Create presented a save conflict notice") }
            let first = expectation(description: "The first mutation completed on the original volume")
            let second = expectation(description: "The queued mutation was rejected after replacement")
            _ = provider.createItem(basedOn: M5FolderTemplate(parentID: parent.id, filename: "First"),
                                    fields: [.filename, .parentItemIdentifier], contents: nil, options: [],
                                    request: NSFileProviderRequest()) { item, _, _, error in
                XCTAssertNil(error)
                XCTAssertEqual(item?.filename, "First")
                first.fulfill()
            }
            await fulfillment(of: [firstStarted], timeout: 3)
            _ = provider.createItem(basedOn: M5FolderTemplate(parentID: parent.id, filename: "Queued"),
                                    fields: [.filename, .parentItemIdentifier], contents: nil, options: [],
                                    request: NSFileProviderRequest()) { item, _, _, error in
                XCTAssertNil(item)
                XCTAssertEqual((error as NSError?)?.code, NSFileProviderError.noSuchItem.rawValue)
                second.fulfill()
            }
            // The first write is deliberately held while the second callback
            // starts. A scan made before acquiring the slot retires First too.
            try await Task.sleep(for: .milliseconds(100))
            releaseFirst.leave()
            released = true
            await fulfillment(of: [first, second], timeout: 5)
        }
    }

    func testM5ExtensionInterruptedSaveOnlyRetriesAgainstTheOriginalPhone() async throws {
        let flags = "stat_v2,ls_v2"
        let root = "/storage/emulated/0"
        let filename = "Recovery.txt"
        let path = "\(root)/\(filename)"
        let directories = ["/storage", "/storage/emulated", root]
        let directoryStat = v2("LST2", mode: 0o40555)
        let original = ADBDevice(serial: "storage-phone", state: .device, isUSB: true, transportID: 9)
        let replacement = ADBDevice(serial: "replacement-phone", state: .device, isUSB: true, transportID: 9)
        let replacementRow = "replacement-phone device usb:1-2 transport_id:9\n"
        let macEdit = Data(repeating: 0x42, count: 65_537)
        let local = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try macEdit.write(to: local, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: local) }

        let stage = OSAllocatedUnfairLock(initialState: "")
        let reservation = m5MutationReply(output: "1b:87\n1b:87\n5:0:150:1b:87:8124\nreplace") { command in
            XCTAssertTrue(command.contains("target='./\(filename)'"))
            let prefix = "stage='./"
            guard let line = command.split(separator: "\n").first(where: { $0.hasPrefix(prefix) }) else {
                return XCTFail("The interrupted save must reserve its own stage")
            }
            stage.withLock { $0 = String(line.dropFirst(prefix.count).dropLast()) }
        }.suffix(2)
        let receivedData = expectation(description: "The original phone received the first staging chunk")
        let interrupted = ScriptedADBPeer.Exchange(steps: {
            let stagePath = "\(root)/\(stage.withLock { $0 })"
            var chunk = self.step(self.dataPacket(Data(macEdit.prefix(65_536))))
            chunk.didReceive = { receivedData.fulfill() }
            return [self.host("host:transport-id:9"), self.host("sync:")]
                + (directories + [stagePath]).map { self.step(self.request("LST2", $0), directoryStat) }
                + [self.step(self.request("SEND", "\(stagePath)/\(filename),0644")), chunk]
        }, disconnect: true)
        let cleanupClosed = expectation(description: "Cleanup sends no shell command to the replacement transport")
        let cleanup = ScriptedADBPeer.Exchange(steps: [host("host:transport-id:9")], expectClientClose: cleanupClosed)

        func checkBase(size: UInt64, time: Int64) -> [ScriptedADBPeer.Exchange] {
            let observation = v2("LST2", mode: 0o100444, size: size, time: time)
            let steps = directories.map { step(request("LST2", $0), directoryStat) }
                + [step(request("LST2", path), observation)]
            return [features(flags), sync(steps), detailedDevices(storageRow)]
        }

        let locateSave = storageRefresh(withCard: false) + [detailedDevices(storageRow), features(flags + ",shell_v2")]
        let peer = try ScriptedADBPeer(locateSave + checkBase(size: 5, time: 0) + reservation
            + [features(flags), interrupted, detailedDevices(storageRow), cleanup, detailedDevices(replacementRow)]
            + [detailedDevices(replacementRow)] + locateSave + checkBase(size: 19, time: 44))
        let volume = try XCTUnwrap(ADBStorageVolume.parse(Data(inventory(withCard: false).utf8)).first)
        try await withStorageBrowser(on: peer, seed: { state, device in
            _ = state.migrateToStorageView()
            let parent = try XCTUnwrap(state.recordVolumes(for: device, mounts: [(volume, self.storageDirectory)]).items.first)
            _ = try state.recordContents(of: parent, entries: [.init(name: Data(filename.utf8), metadata: self.storageFile)])
        }) { _, before, store, devices, device in
            let parent = try XCTUnwrap(before.currentSnapshot(for: AndroidBrowseState.identifier(deviceID: device))?.items.first)
            let entry = try XCTUnwrap(before.currentSnapshot(for: parent.id)?.items.first)
            let item = AndroidFileProviderItem(entry)
            AndroidDevicesLocation.fixture = (store, devices)
            defer { AndroidDevicesLocation.fixture = nil }
            let conflict = "This file changed on the phone. You can save your Mac copy under another name."
            let notices = OSAllocatedUnfairLock(initialState: [String]())
            let notice: @Sendable (String) -> Void = { message in notices.withLock { $0.append(message) } }

            func save(using provider: FileProviderExtension, expected: NSFileProviderError.Code) async {
                let completion = expectation(description: "Save returns \(expected)")
                _ = provider.modifyItem(item, baseVersion: item.itemVersion, changedFields: [.contents], contents: local,
                                        options: [], request: NSFileProviderRequest()) { result, pending, fetch, error in
                    XCTAssertNil(result)
                    XCTAssertTrue(pending.isEmpty)
                    XCTAssertFalse(fetch)
                    let failure = error as NSError?
                    XCTAssertEqual(failure?.domain, NSFileProviderErrorDomain)
                    XCTAssertEqual(failure?.code, expected.rawValue)
                    if expected == .cannotSynchronize { XCTAssertEqual(failure?.localizedDescription, conflict) }
                    completion.fulfill()
                }
                await fulfillment(of: [completion], timeout: 5)
            }

            await save(using: m5Provider(presentSaveConflict: notice), expected: .serverUnreachable)
            await fulfillment(of: [receivedData, cleanupClosed], timeout: 2)

            var tracking = try devices.load()
            tracking.reconcile([replacement], trackingSession: UUID())
            XCTAssertNotEqual(tracking.current.folders.first?.id, device)
            try devices.save(tracking)
            await save(using: m5Provider(presentSaveConflict: notice), expected: .serverUnreachable)
            XCTAssertTrue(notices.withLock { $0 }.isEmpty)

            tracking.reconcile([original], trackingSession: UUID())
            XCTAssertEqual(tracking.current.folders.first?.id, device)
            try devices.save(tracking)
            // Reopening the provider only loads the store. The scripted peer
            // accepts current metadata reads for the explicit retry, then no writes.
            let reopened = m5Provider(presentSaveConflict: notice)
            XCTAssertEqual(try store.load().item(for: entry.id)?.contentVersion, entry.contentVersion)
            await save(using: reopened, expected: .cannotSynchronize)
            XCTAssertEqual(notices.withLock { $0 }, [conflict])
            XCTAssertEqual(try Data(contentsOf: local), macEdit)
        }
    }

    func testM5ExtensionRejectsStaleEditorSaveAndSameBaseRetry() async throws {
        let root = "/storage/emulated/0"
        let filename = "M5 Editor.txt"
        let phoneBytes = Data("updated independently on the phone".utf8)
        let macBytes = Data("retained Mac editor work".utf8)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try macBytes.write(to: url, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: url) }

        let ancestors = ["/storage", "/storage/emulated", root]
        let reply = v2("LST2", mode: 0o100664, size: UInt64(phoneBytes.count), time: 55)
        let stat = ancestors.map { step(request("LST2", $0), v2("LST2", mode: 0o40775)) }
            + [step(request("LST2", root + "/" + filename), reply)]
        let save = storageRefresh(withCard: false) + [detailedDevices(storageRow), features("stat_v2,ls_v2,shell_v2")]
            + [features("stat_v2,ls_v2,shell_v2"), sync(stat), detailedDevices(storageRow)]
        let peer = try ScriptedADBPeer(save + save)
        let mounts = try ADBStorageVolume.parse(Data(inventory(withCard: false).utf8))
        var cached: AndroidBrowseItem?
        try await withStorageBrowser(on: peer, seed: { state, id in
            _ = state.migrateToStorageView()
            let volume = try XCTUnwrap(state.recordVolumes(for: id, mounts: mounts.map { ($0, self.storageDirectory) }).items.first)
            cached = try state.recordContents(of: volume, entries: [
                ADBDirectoryEntry(name: Data(filename.utf8), metadata: self.storageFile)
            ]).items.first
        }) { _, _, store, devices, _ in
            let original = try XCTUnwrap(cached)
            let template = AndroidFileProviderItem(original)
            let base = template.itemVersion
            AndroidDevicesLocation.fixture = (store, devices)
            defer { AndroidDevicesLocation.fixture = nil }
            let notices = OSAllocatedUnfairLock(initialState: [String]())
            let provider = self.m5Provider { message in notices.withLock { $0.append(message) } }
            for title in ["first save", "stale retry"] {
                let completion = expectation(description: title)
                _ = provider.modifyItem(template, baseVersion: base, changedFields: [.contents, .contentModificationDate],
                                        contents: url, options: [], request: NSFileProviderRequest()) { item, pending, fetch, error in
                    XCTAssertNil(item)
                    XCTAssertTrue(pending.isEmpty)
                    XCTAssertFalse(fetch)
                    let failure = error as NSError?
                    XCTAssertEqual(failure?.domain, NSFileProviderErrorDomain)
                    XCTAssertEqual(failure?.code, NSFileProviderError.cannotSynchronize.rawValue)
                    XCTAssertEqual(failure?.localizedDescription,
                                   "This file changed on the phone. You can save your Mac copy under another name.")
                    completion.fulfill()
                }
                await fulfillment(of: [completion], timeout: 5)
                XCTAssertEqual(try Data(contentsOf: url), macBytes)
                XCTAssertEqual(try store.load().item(for: original.id)?.contentVersion, original.contentVersion)
                XCTAssertEqual(notices.withLock { $0 },
                               ["This file changed on the phone. You can save your Mac copy under another name."])
            }
        }
    }

    func testM5ExtensionKeepsTheMacEditAfterDeletionAndProviderRelaunch() async throws {
        try await assertM5SaveAfterRefresh(replacement: nil)
    }

    func testM5ExtensionKeepsTheMacEditAfterThePhoneReplacesItWithAFolder() async throws {
        try await assertM5SaveAfterRefresh(replacement: .directory)
    }

    func testM5ExtensionDistinguishesAFormerItemFromAnUnavailablePhone() async throws {
        try await assertM5SaveAfterRefresh(replacement: nil, disconnected: true)
    }

    private func assertM5SaveAfterRefresh(replacement: ADBFileMetadata.Kind?, disconnected: Bool = false) async throws {
        let root = "/storage/emulated/0"
        let filename = "Previously Open.txt"
        let name = Data(filename.utf8)
        let ancestors = ["/storage", "/storage/emulated"]
        let done = v2("DONE", name: Data())
        let dot = v2("DNT2", mode: 0o40755, name: Data(".".utf8)) + done
        let replacementRows = replacement == .directory ? v2("DNT2", mode: 0o40755, name: name) + done : dot
        let initial = storageRefresh(withCard: false)
        var exchanges = initial + storageListing(path: Data(root.utf8), ancestors: ancestors, reply: replacementRows)
        if replacement == .directory {
            exchanges += storageListing(path: Data((root + "/" + filename).utf8), ancestors: ancestors + [root], reply: dot)
            exchanges += initial + initial
        } else {
            let devices = detailedDevices(disconnected ? "" : storageRow)
            exchanges += [devices, devices]
        }
        let peer = try ScriptedADBPeer(exchanges)
        let macBytes = Data("Retained Mac bytes after a later phone listing".utf8)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try macBytes.write(to: url, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: url) }
        let mounts = try ADBStorageVolume.parse(Data(inventory(withCard: false).utf8))
        var cached: AndroidBrowseItem?
        try await withStorageBrowser(on: peer, seed: { state, id in
            _ = state.migrateToStorageView()
            let volume = try XCTUnwrap(state.recordVolumes(for: id, mounts: mounts.map { ($0, self.storageDirectory) }).items.first)
            cached = try state.recordContents(of: volume, entries: [ADBDirectoryEntry(name: name, metadata: self.storageFile)]).items.first
        }) { browser, _, store, devices, _ in
            let original = try XCTUnwrap(cached)
            let snapshot = try await browser.snapshot(for: original.parentID)
            XCTAssertEqual(snapshot.items.first?.metadata.kind, replacement)
            let template = AndroidFileProviderItem(original)
            AndroidDevicesLocation.fixture = (store, devices)
            defer { AndroidDevicesLocation.fixture = nil }
            let notices = OSAllocatedUnfairLock(initialState: [String]())
            // A new extension opens the persisted state after the refresh.
            let provider = self.m5Provider { message in notices.withLock { $0.append(message) } }
            let conflict = "This file changed on the phone. You can save your Mac copy under another name."
            for title in ["first stale save", "stale retry"] {
                let completion = expectation(description: title)
                _ = provider.modifyItem(template, baseVersion: template.itemVersion, changedFields: [.contents],
                                        contents: url, options: [], request: NSFileProviderRequest()) { item, pending, fetch, error in
                    XCTAssertNil(item)
                    XCTAssertTrue(pending.isEmpty)
                    XCTAssertFalse(fetch)
                    let failed = error as NSError?
                    XCTAssertEqual(failed?.domain, NSFileProviderErrorDomain)
                    if disconnected {
                        XCTAssertEqual(failed?.code, NSFileProviderError.serverUnreachable.rawValue)
                    } else {
                        XCTAssertEqual(failed?.code, NSFileProviderError.cannotSynchronize.rawValue)
                        XCTAssertEqual(failed?.localizedDescription, conflict)
                    }
                    completion.fulfill()
                }
                await fulfillment(of: [completion], timeout: 5)
                XCTAssertEqual(try Data(contentsOf: url), macBytes)
                XCTAssertEqual(notices.withLock { $0 }, disconnected ? [] : [conflict])
            }
        }
    }

    func testM5ExtensionRefreshesFileAndFolderPolicyWithoutAParentEnumeration() async throws {
        let root = "/storage/emulated/0"
        let fileName = "editable.txt"
        let folderName = "subdirectory"
        let ancestors = ["/storage", "/storage/emulated", root]
        let inventory = inventory(withCard: false)
        let readOnlyReport = inventory.replacingOccurrences(of: "state=MOUNTED", with: "state=MOUNTED_READ_ONLY")
        let stat = ancestors.map { step(request("LST2", $0), v2("LST2", mode: 0o40755)) }
            + [step(request("LST2", root + "/" + fileName), v2("LST2", mode: 0o100644, size: 12, time: 55))]
        let fileProbe = storageSync(stat, flags: "stat_v2,ls_v2")
        let folderProbe = storageListing(path: Data((root + "/" + folderName).utf8), ancestors: ancestors,
                                         reply: v2("DNT2", mode: 0o40755, name: Data(".".utf8)) + v2("DONE", name: Data()))
        var exchanges: [ScriptedADBPeer.Exchange] = []
        for report in [readOnlyReport, inventory] {
            let refresh = storageRefresh(withCard: false, report: mountReport(report))
            exchanges += refresh + fileProbe + refresh + folderProbe
        }
        let peer = try ScriptedADBPeer(exchanges)
        let mounts = try ADBStorageVolume.parse(Data(inventory.utf8))
        var itemIDs: [String: String] = [:]
        try await withStorageBrowser(on: peer, seed: { state, id in
            _ = state.migrateToStorageView()
            let volume = try XCTUnwrap(state.recordVolumes(for: id, mounts: mounts.map { ($0, self.storageDirectory) }).items.first)
            let items = try state.recordContents(of: volume, entries: [
                ADBDirectoryEntry(name: Data(fileName.utf8), metadata: self.storageFile),
                ADBDirectoryEntry(name: Data(folderName.utf8), metadata: self.storageDirectory)
            ]).items
            itemIDs = Dictionary(uniqueKeysWithValues: items.map { ($0.filename, $0.id) })
        }) { browser, _, store, _, _ in
            for readOnly in [true, false] {
                for (name, capability) in [(fileName, NSFileProviderItemCapabilities.allowsWriting),
                                            (folderName, .allowsAddingSubItems)] {
                    let id = try XCTUnwrap(itemIDs[name])
                    let item = try await browser.item(for: id)
                    XCTAssertEqual(AndroidFileProviderItem(item).capabilities.contains(capability), !readOnly)
                    XCTAssertEqual(try store.load().item(for: id)?.isReadOnlyVolume, readOnly)
                }
            }
        }
    }

    private func m5MutationReply(
        output: String, replyAfter: DispatchGroup? = nil, omitExit: Bool = false, status: UInt8 = 0,
        inspect: @escaping (String) -> Void
    ) -> [ScriptedADBPeer.Exchange] {
        var fragments = [
            Data("OKAY".utf8),
            Data([status == 0 ? 1 : 2]) + bytes(UInt32(output.utf8.count)) + Data(output.utf8)
        ]
        if !omitExit { fragments.append(Data([3]) + bytes(UInt32(1)) + Data([status])) }
        var service = Step(request: Data(), fragments: fragments)
        service.replyAfter = replyAfter
        service.inspectHostService = { body in
            let command = String(decoding: body, as: UTF8.self)
            XCTAssertTrue(command.hasPrefix("shell,v2,raw:"))
            inspect(command)
        }
        return [detailedDevices(storageRow), features("stat_v2,ls_v2,shell_v2"),
                .init(steps: [host("host:transport-id:9"), service], disconnect: omitExit), detailedDevices(storageRow)]
    }

    private func m5Provider(presentSaveConflict: @escaping @Sendable (String) -> Void) -> FileProviderExtension {
        let domain = NSFileProviderDomain(identifier: .init(rawValue: "m5-fixture"), displayName: "M5 fixture")
        return FileProviderExtension(domain: domain, presentSaveConflict: presentSaveConflict) { _, _ in nil }
    }
}
