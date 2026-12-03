
extension ADBFileSystemTests {
    @MainActor
    func testM8ExtensionKeepsCombinedEditOnTheMoveEndpoint() async throws {
        let renamed = "Renamed"
        let payload = Data("new editor bytes".utf8)
        let published = OSAllocatedUnfairLock(initialState: Data())
        let retryStarted = OSAllocatedUnfairLock(initialState: false)
        let moveArrived = expectation(description: "The original endpoint received the move")
        let releaseMove = DispatchGroup()
        releaseMove.enter()
        var move = m6MutationReply(output: "5:0:151:1b:87:8124\n") { command in
            XCTAssertTrue(command.contains(#"toybox mv -nT"#))
        }
        var heldReply = move[2].steps()
        heldReply[1].didReceive = { moveArrived.fulfill() }
        heldReply[1].replyAfter = releaseMove
        move[2] = .init(steps: heldReply)
        var retry = m6SaveAfterMove(named: renamed, bytes: payload, published: published)
        var firstNewRequest = retry[0].steps()
        firstNewRequest[0].didReceive = {
            XCTAssertTrue(retryStarted.withLock { $0 }, "The original compound request addressed the new server")
        }
        retry[0] = .init(steps: firstNewRequest)
        let newPeer = try ScriptedADBPeer(retry)
        try await newPeer.start()
        let phone = ADBDevice(serial: "storage-phone", state: .device, isUSB: true, transportID: 9)

        try await m6Fixture(storageRefresh(withCard: false) + move + [detailedDevices("")]) {
            _, item, root, _, store, devices, provider in
            let contents = store.url.deletingLastPathComponent().appendingPathComponent("pending-edit")
            try payload.write(to: contents, options: .withoutOverwriting)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 42)], ofItemAtPath: contents.path)
            let template = M6MoveTemplate(itemIdentifier: item.itemIdentifier, filename: renamed,
                                          parentItemIdentifier: .init(rawValue: root.id))
            let partial = self.expectation(description: "Finder retains the edit after a confirmed move on A")
            _ = provider.modifyItem(template, baseVersion: item.itemVersion, changedFields: [.filename, .contents],
                                    contents: contents, options: [], request: NSFileProviderRequest()) { result, pending, fetch, error in
                XCTAssertEqual(result?.itemIdentifier, item.itemIdentifier)
                XCTAssertEqual(result?.filename, renamed)
                XCTAssertEqual(pending, [.contents])
                XCTAssertFalse(fetch)
                XCTAssertEqual((error as NSError?)?.code, NSFileProviderError.serverUnreachable.rawValue)
                partial.fulfill()
            }
            await self.fulfillment(of: [moveArrived], timeout: 5)
            let selection = try devices.selectServer(port: newPeer.port)
            let confirmed = self.expectation(description: "B confirmed the moved USB phone")
            let publisher = DeviceFolderPublisher(openStore: { devices }, port: newPeer.port, selectionID: selection,
                                                  verifiedServer: { newPeer.server }, didCommit: { confirmed.fulfill() }, didFail: { XCTFail("\($0)") })
            publisher.receive(.devices([phone]))
            await self.fulfillment(of: [confirmed], timeout: 3)
            releaseMove.leave()
            await self.fulfillment(of: [partial], timeout: 5)
            XCTAssertEqual(published.withLock { $0 }, Data())
            XCTAssertEqual(try store.load().item(for: item.itemIdentifier.rawValue)?.filename, renamed)

            let completed = self.expectation(description: "A new callback can apply the pending edit on B")
            retryStarted.withLock { $0 = true }
            _ = provider.modifyItem(template, baseVersion: item.itemVersion, changedFields: [.contents],
                                    contents: contents, options: [], request: NSFileProviderRequest()) { result, pending, fetch, error in
                XCTAssertNil(error)
                XCTAssertTrue(pending.isEmpty)
                XCTAssertFalse(fetch)
                XCTAssertEqual(result?.itemIdentifier, item.itemIdentifier)
                completed.fulfill()
            }
            await self.fulfillment(of: [completed], timeout: 5)
            XCTAssertEqual(published.withLock { $0 }, payload)
            publisher.stop()
        }
        await newPeer.close()
    }
}
