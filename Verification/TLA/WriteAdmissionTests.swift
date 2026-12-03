import Foundation
import XCTest
@testable import ADBKit

final class WriteAdmissionTests: XCTestCase {
    func testRealAdmissionBoundsOneDeviceAndCancelsWithoutBlockingAnotherDevice() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let browser = try AndroidStorageBrowser(
            browseStore: AndroidBrowseStore(url: root.appendingPathComponent("browse.json")),
            deviceStore: DeviceFolderStore(url: root.appendingPathComponent("devices.json"))
        )
        let first = UUID()
        let other = UUID()
        let folders = try fixtureParents(on: first)
        let unrelated = try fixtureParents(on: other)[0]
        let gates = (0..<5).map { _ in AsyncStream<Void>.makeStream() }
        defer { gates.forEach { $0.continuation.finish() } }

        let firstWrite = Task { try await browser.holdFixtureWrite(in: folders[0], until: gates[0].stream) }
        try await waitForCounts((1, 0), in: browser, on: first)
        let overlap = Task { try await browser.holdFixtureWrite(in: folders[0], until: gates[1].stream) }
        try await waitForCounts((1, 1), in: browser, on: first)
        let independent = Task { try await browser.holdFixtureWrite(in: folders[1], until: gates[2].stream) }
        try await waitForCounts((2, 1), in: browser, on: first)
        let thirdAtLimit = Task { try await browser.holdFixtureWrite(in: folders[2], until: gates[3].stream) }
        try await waitForCounts((2, 2), in: browser, on: first)
        let otherDevice = Task { try await browser.holdFixtureWrite(in: unrelated, until: gates[4].stream) }
        try await waitForCounts((1, 0), in: browser, on: other)

        overlap.cancel()
        switch await overlap.result {
        case .failure(let error): XCTAssertTrue(error is CancellationError)
        case .success: XCTFail("An overlapping request acquired a slot while the earlier write held it")
        }
        try await waitForCounts((2, 1), in: browser, on: first)

        gates.forEach { $0.continuation.finish() }
        for request in [firstWrite, independent, thirdAtLimit, otherDevice] {
            try await request.value
        }
        try await waitForCounts((0, 0), in: browser, on: first)
        try await waitForCounts((0, 0), in: browser, on: other)
    }

    private func fixtureParents(on device: UUID) throws -> [AndroidBrowseItem] {
        let mounts = try ["first", "second", "third"].map { name in
            let path = try AndroidPath.root.appending(Data(name.utf8))
            let volume = ADBStorageVolume(path: path, name: name, identity: name, isReadOnly: false)
            let metadata = ADBFileMetadata(mode: 0o40755, size: 0, modificationTime: 0, changeTime: nil,
                                           filesystem: nil, inode: nil)
            return (volume, metadata)
        }
        var state = AndroidBrowseState()
        return state.recordVolumes(for: device, mounts: mounts).items
    }

    private func waitForCounts(_ counts: (Int, Int), in browser: AndroidStorageBrowser, on device: UUID)
        async throws {
        let limit = ContinuousClock.now.advanced(by: .seconds(3))
        repeat {
            let actual = await browser.fixtureWriteCounts(on: device)
            if actual == counts { return }
            try await Task.sleep(for: .milliseconds(5))
        } while ContinuousClock.now < limit
        let actual = await browser.fixtureWriteCounts(on: device)
        XCTFail("Expected write counts \(counts), observed \(actual)")
        throw CocoaError(.coderInvalidValue)
    }
}
