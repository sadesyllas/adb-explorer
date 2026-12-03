
import FileProvider

// The replay compiles the extension sources in the test bundle. Redirect only
// the App Group storage calls to the isolated stores populated by the fixture.
enum AndroidDevicesLocation {
    static var fixture: (AndroidBrowseStore, DeviceFolderStore)?
    static let displayName = ADBKit.AndroidDevicesLocation.displayName

    static func browseStore() throws -> AndroidBrowseStore { try XCTUnwrap(fixture?.0) }
    static func deviceFolderStore() throws -> DeviceFolderStore { try XCTUnwrap(fixture?.1) }
}

private final class M11ChangeObserver: NSObject, NSFileProviderChangeObserver {
    let complete: XCTestExpectation
    var updated: [NSFileProviderItem] = []
    var removed: [NSFileProviderItemIdentifier] = []
    var anchor: NSFileProviderSyncAnchor?

    init(complete: XCTestExpectation) { self.complete = complete }

    func didUpdate(_ items: [NSFileProviderItem]) { updated += items }
    func didDeleteItems(withIdentifiers identifiers: [NSFileProviderItemIdentifier]) { removed += identifiers }
    func finishEnumeratingChanges(upTo anchor: NSFileProviderSyncAnchor, moreComing: Bool) {
        XCTAssertFalse(moreComing)
        self.anchor = anchor
        complete.fulfill()
    }
    func finishEnumeratingWithError(_ error: Error) {
        XCTFail("Extension folder refresh failed: \(error)")
        complete.fulfill()
    }
}

extension ADBFileSystemTests {
    func testM11ExtensionDeliversRefreshedSizeAndVersionThroughItemCallback() async throws {
        try await assertM11ExtensionLookup(reconfirmed: false)
    }

    func testM11ExtensionPreservesReconfirmedVersionWhenTheFolderPublishesASibling() async throws {
        try await assertM11ExtensionLookup(reconfirmed: true)
    }

    private func assertM11ExtensionLookup(reconfirmed: Bool) async throws {
        let root = "/storage/emulated/0"
        let filename = "photo.jpg"
        let name = Data(filename.utf8)
        let flags = "stat_v2,ls_v2"
        let refresh = storageRefresh(withCard: false)
        let ancestors = ["/storage", "/storage/emulated", root]
        let newRow = v2("DNT2", mode: 0o100444, size: 5, time: 43, name: name)
        let sibling = reconfirmed ? v2("DNT2", mode: 0o100444, size: 1, name: Data("sibling.jpg".utf8)) : Data()
        let listing = storageListing(path: Data(root.utf8), ancestors: Array(ancestors.dropLast()),
                                     reply: newRow + sibling + v2("DONE", name: Data()))
        let statReceived = expectation(description: "ADB received the extension's old stat request")
        let releaseStat = DispatchGroup()
        var oldStat = step(request("LST2", "\(root)/\(filename)"), v2("LST2", mode: 0o100444, size: 3, time: 42))
        oldStat.didReceive = { statReceived.fulfill() }
        oldStat.replyAfter = releaseStat
        let parents = ancestors.map { step(request("LST2", $0), v2("LST2", mode: 0o40555)) }
        let peer = try ScriptedADBPeer(refresh + storageSync(parents + [oldStat], flags: flags) + refresh + listing)
        var baseline: AndroidBrowseState.Snapshot?
        try await withStorageBrowser(on: peer, seed: { state, device in
            _ = state.migrateToStorageView()
            let mounts = try ADBStorageVolume.parse(Data(self.inventory(withCard: false).utf8))
            let volume = try XCTUnwrap(state.recordVolumes(for: device, mounts: mounts.map { ($0, self.storageDirectory) }).items.first)
            let cachedMetadata = ADBFileMetadata(mode: 0o100444, size: reconfirmed ? 5 : 3,
                                                 modificationTime: reconfirmed ? 43 : 42, changeTime: 150,
                                                 filesystem: 27, inode: 87)
            baseline = try state.recordContents(of: volume, entries: [ADBDirectoryEntry(name: name, metadata: cachedMetadata)])
        }) { _, _, browseStore, deviceStore, _ in
            let baseline = try XCTUnwrap(baseline)
            let old = try XCTUnwrap(baseline.items.first)
            AndroidDevicesLocation.fixture = (browseStore, deviceStore)
            defer { AndroidDevicesLocation.fixture = nil }
            let domain = NSFileProviderDomain(identifier: .init(rawValue: "m11-fixture"), displayName: "M11 fixture")
            let provider = FileProviderExtension(domain: domain)
            let request = NSFileProviderRequest()
            let id = NSFileProviderItemIdentifier(rawValue: old.id)
            let enumeration = try provider.enumerator(for: .init(rawValue: old.parentID), request: request)
            let enumerateChanges = try XCTUnwrap(enumeration.enumerateChanges(for:from:))
            let lookupComplete = expectation(description: "Extension item callback returned")
            var item: NSFileProviderItem?
            releaseStat.enter()
            let progress = provider.item(for: id, request: request) { returned, error in
                XCTAssertNil(error)
                item = returned
                lookupComplete.fulfill()
            }
            defer { progress.cancel() }

            let observer = M11ChangeObserver(complete: expectation(description: "Extension folder refresh returned"))
            do {
                defer { releaseStat.leave() }
                await fulfillment(of: [statReceived], timeout: 3)
                enumerateChanges(observer, NSFileProviderSyncAnchor(Data(baseline.anchor.uuidString.utf8)))
                await fulfillment(of: [observer.complete], timeout: 3)
            }
            await fulfillment(of: [lookupComplete], timeout: 3)
            XCTAssertTrue(observer.removed.isEmpty)
            let publishedAnchor = try XCTUnwrap(observer.anchor)
            let raw = try XCTUnwrap(String(data: publishedAnchor.rawValue, encoding: .utf8))
            let anchor = try XCTUnwrap(UUID(uuidString: raw))
            XCTAssertNotEqual(anchor, baseline.anchor)
            let returned = try XCTUnwrap(item)
            XCTAssertEqual(returned.itemIdentifier, id)
            XCTAssertEqual((returned.documentSize ?? nil)?.intValue, 5)
            if reconfirmed {
                XCTAssertEqual(observer.updated.map(\.filename), ["sibling.jpg"])
                XCTAssertEqual(returned.itemVersion?.contentVersion, old.contentVersion)
            } else {
                XCTAssertEqual(observer.updated.map(\.itemIdentifier), [id])
                let refreshed = try XCTUnwrap(observer.updated.first)
                XCTAssertEqual((refreshed.documentSize ?? nil)?.intValue, 5)
                XCTAssertEqual(returned.itemVersion?.contentVersion, refreshed.itemVersion?.contentVersion)
                XCTAssertNotEqual(returned.itemVersion?.contentVersion, old.contentVersion)
            }
            let persisted = try browseStore.load()
            XCTAssertEqual(persisted.item(for: old.id)?.contentVersion, returned.itemVersion?.contentVersion)
            XCTAssertEqual(persisted.changes(for: old.parentID, from: anchor)?.anchor, anchor)
            XCTAssertEqual(persisted.changes(for: old.parentID, from: anchor)?.updated, [])
        }
    }
}
