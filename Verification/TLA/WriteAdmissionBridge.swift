// Appended only to the temporary copy so the test observes the real actor's private queue.
extension AndroidStorageBrowser {
    func holdFixtureWrite(in parent: AndroidBrowseItem, until released: AsyncStream<Void>) async throws {
        let slot = try await beginWrite(in: parent)
        defer { endWrite(slot) }
        for await _ in released {}
    }

    func fixtureWriteCounts(on device: UUID) -> (active: Int, waiting: Int) {
        (activeWrites[device]?.count ?? 0, waitingWrites[device]?.count ?? 0)
    }
}
