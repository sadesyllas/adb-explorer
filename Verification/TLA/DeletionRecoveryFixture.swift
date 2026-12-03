
extension ADBFileSystemTests {
    @MainActor
    func testM13HiddenDirectoryStillDeniedAfterRelaunch() async throws {
        let refresh = storageRefresh(withCard: false)
        let denied = m6FixtureListing(access: "D")
        let stat = m6FileStat("Fixture", reply: v2("LST2", mode: 0o40555))
        let exchanges = refresh + denied + refresh + m6ParentProbe() + denied + stat
        try await m6Fixture(exchanges, directory: true, withChild: true) { _, item, root, before, store, devices, provider in
            await self.m6HideByLookup(item, using: provider)
            XCTAssertNil(try store.load().item(for: item.itemIdentifier.rawValue))

            let error = await self.m6Delete(item, using: self.m6ReopenedProvider())
            XCTAssertEqual(error?.code, NSFileProviderError.cannotSynchronize.rawValue)
            XCTAssertNil(try store.load().item(for: item.itemIdentifier.rawValue))

            let original = try XCTUnwrap(before.item(for: item.itemIdentifier.rawValue))
            let fs = try ADBFileSystem(deviceID: root.deviceID, store: devices)
            let remaining = try await fs.stat(original.path)
            XCTAssertTrue(remaining.identifiesSameInode(as: original.bestKnownMetadata))
        }
    }
}
