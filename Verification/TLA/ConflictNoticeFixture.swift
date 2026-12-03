import FileProvider
import Foundation
import os
import XCTest

// Appended to the real extension source in the temporary replay target.
extension FileProviderExtension {
    fileprivate func fixtureReportConflict(item: String, base: UInt8) {
        showSaveConflict(for: item, baseVersion: Data([base]), message: item)
    }
}

final class ConflictNoticeTests: XCTestCase {
    @MainActor
    func testNoticeCoalescesSameBaseAndPresentsDifferentBase() async throws {
        try withProvider { provider, messages in
            provider.fixtureReportConflict(item: "document", base: 1)
            provider.fixtureReportConflict(item: "document", base: 1)
            XCTAssertEqual(messages.withLock { $0 }, ["document"])
            provider.fixtureReportConflict(item: "document", base: 2)
            provider.fixtureReportConflict(item: "document", base: 2)
            provider.fixtureReportConflict(item: "other", base: 2)
            XCTAssertEqual(messages.withLock { $0 }, ["document", "document", "other"])
        }
    }

    @MainActor
    func testExpiredNoticeHistoryAllowsTheSameConflictAgain() async throws {
        try withProvider { provider, messages in
            for id in 0..<64 { provider.fixtureReportConflict(item: String(id), base: 1) }
            provider.fixtureReportConflict(item: "0", base: 1)
            XCTAssertEqual(messages.withLock { $0.count }, 64)
            provider.fixtureReportConflict(item: "64", base: 1)
            provider.fixtureReportConflict(item: "0", base: 1)
            XCTAssertEqual(messages.withLock { Array($0.suffix(2)) }, ["64", "0"])
            XCTAssertEqual(messages.withLock { $0.count }, 66)
        }
    }

    @MainActor
    private func withProvider(_ test: (FileProviderExtension, OSAllocatedUnfairLock<[String]>) -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        AndroidDevicesLocation.fixture = (
            AndroidBrowseStore(url: directory.appendingPathComponent("browse.json")),
            DeviceFolderStore(url: directory.appendingPathComponent("devices.json"))
        )
        defer { AndroidDevicesLocation.fixture = nil }

        let messages = OSAllocatedUnfairLock(initialState: [String]())
        let provider = FileProviderExtension(domain: .init(identifier: .init("m13-conflict"), displayName: "Conflict replay"),
            presentSaveConflict: { item in messages.withLock { $0.append(item) } }) { _, _ in nil }
        test(provider, messages)
    }
}
