
extension DeviceFolderPublisherTests {
    @MainActor
    func testM13RetiredPublisherCannotOverwriteSuccessorSnapshot() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DeviceFolderStore(url: directory.appendingPathComponent("folders.json"))
        let former = ADBDevice(serial: "formerly-visible", state: .device, model: "Former", isUSB: true, transportID: 9)
        let successor = ADBDevice(serial: "successor-only", state: .device, model: "Successor", isUSB: true, transportID: 9)
        let originalPort: UInt16 = 16000
        let oldPort: UInt16 = 16001
        let newPort: UInt16 = 16002
        var state = DeviceFolderState()
        state.setServerPort(originalPort)
        state.reconcile([former], trackingSession: UUID())
        let formerID = try XCTUnwrap(state.current.folders.first?.id)
        try store.save(state)

        let oldSelection = try store.selectServer(port: oldPort)
        let held = expectation(description: "The former publisher has captured devices and waits for provenance")
        let reachedOldCommit = expectation(description: "The delayed commit entered the real selection guard")
        var returnFormerProof: CheckedContinuation<[ADBDevice], Never>?
        var successorAlreadyPublished = false
        let oldPublisher = DeviceFolderPublisher(openStore: {
            if successorAlreadyPublished { reachedOldCommit.fulfill() }
            return store
        }, port: oldPort, selectionID: oldSelection, devicesAtFormerPort: { port in
            XCTAssertEqual(port, originalPort)
            return await withCheckedContinuation { continuation in
                returnFormerProof = continuation
                held.fulfill()
            }
        }, didCommit: { XCTFail("The retired generation wrote to the store") },
           didFail: { XCTFail($0.localizedDescription) })
        defer {
            returnFormerProof?.resume(returning: [])
            oldPublisher.stop()
        }
        oldPublisher.receive(.devices([former]))
        await fulfillment(of: [held], timeout: 2)
        let release = try XCTUnwrap(returnFormerProof)

        let newSelection = try store.selectServer(port: newPort)
        let newCommit = expectation(description: "The second generation publishes its different snapshot")
        let newPublisher = DeviceFolderPublisher(openStore: { store }, port: newPort, selectionID: newSelection,
                                                 didCommit: { newCommit.fulfill() }, didFail: { XCTFail($0.localizedDescription) })
        defer { newPublisher.stop() }
        newPublisher.receive(.devices([successor]))
        await fulfillment(of: [newCommit], timeout: 2)
        let committed = try store.load()
        XCTAssertEqual(committed.serverSelection?.id, newSelection)
        XCTAssertEqual(committed.selectedPort, newPort)
        XCTAssertEqual(committed.current.folders.count, 1)
        let successorID = try XCTUnwrap(committed.current.folders.first?.id)
        XCTAssertNotEqual(successorID, formerID)
        XCTAssertNoThrow(try committed.authorizedTransport(for: successorID, in: [successor]))

        // Keep the retired task alive on purpose to test the store's guard
        // independently of the app controller's ordinarily earlier cancellation.
        successorAlreadyPublished = true
        returnFormerProof = nil
        release.resume(returning: [])
        await fulfillment(of: [reachedOldCommit], timeout: 2)
        XCTAssertEqual(try store.load(), committed)
    }
}
