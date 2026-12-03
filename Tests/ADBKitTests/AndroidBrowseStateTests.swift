import Foundation
import XCTest
@testable import ADBKit

final class AndroidBrowseStateTests: XCTestCase {
    func testDeletedSubtreeNeverReusesItsIDsAfterRelaunch() throws {
        let device = UUID()
        let path = try AndroidPath.root.appending(Data("volume".utf8))
        let volume = ADBStorageVolume(path: path, name: "Volume", identity: "fixture", isReadOnly: false)
        var state = AndroidBrowseState()
        let mount = try XCTUnwrap(state.recordVolumes(for: device, mounts: [(volume, metadata(mode: 0o40755))]).items.first)
        let folder = ADBDirectoryEntry(name: Data("Archive '26".utf8), metadata: metadata(mode: 0o40755))
        let file = ADBDirectoryEntry(name: Data("Child 'file".utf8), metadata: metadata())
        let before = try state.recordContents(of: mount, entries: [folder])
        let originalFolder = try XCTUnwrap(before.items.first)
        let originalFile = try XCTUnwrap(state.recordContents(of: originalFolder, entries: [file]).items.first)
        let workingSet = state.recordWorkingSet(on: [device])

        state.recordDeletion(originalFolder)
        state = try reloaded(state)
        XCTAssertNil(state.item(for: originalFolder.id))
        XCTAssertNil(state.item(for: originalFile.id))
        XCTAssertEqual(state.changes(for: mount.id, from: before.anchor)?.removed, [originalFolder.id])
        _ = state.recordWorkingSet(on: [device])
        XCTAssertEqual(Set(try XCTUnwrap(state.workingSetChanges(from: workingSet.anchor)).removed), [originalFolder.id, originalFile.id])

        let recreatedFolder = try state.recordCreated(folder, in: mount)
        let recreatedFile = try state.recordCreated(file, in: recreatedFolder)
        XCTAssertNotEqual(recreatedFolder.id, originalFolder.id)
        XCTAssertNotEqual(recreatedFile.id, originalFile.id)
        XCTAssertEqual(try reloaded(state).item(for: recreatedFile.id), recreatedFile)
    }

    func testMovedSubtreeKeepsIDsAndBothFolderChangesAcrossRelaunch() throws {
        let device = UUID()
        let path = try AndroidPath.root.appending(Data("volume".utf8))
        let volume = ADBStorageVolume(path: path, name: "Volume", identity: "fixture", isReadOnly: false)
        var state = AndroidBrowseState()
        let mount = try XCTUnwrap(state.recordVolumes(for: device, mounts: [(volume, metadata(mode: 0o40755))]).items.first)
        let origin = ADBDirectoryEntry(name: Data("Archive '26".utf8), metadata: metadata(mode: 0o40755))
        let target = ADBDirectoryEntry(name: Data("Destination".utf8), metadata: metadata(mode: 0o40755))
        let file = ADBDirectoryEntry(name: Data("Child 'file".utf8), metadata: metadata())
        let oldParent = try state.recordContents(of: mount, entries: [origin, target])
        let original = try XCTUnwrap(oldParent.items.first { $0.filename == "Archive '26" })
        let destination = try XCTUnwrap(oldParent.items.first { $0.filename == "Destination" })
        let destinationBefore = try state.recordContents(of: destination, entries: [])
        let childrenBefore = try state.recordContents(of: original, entries: [file])
        let child = try XCTUnwrap(childrenBefore.items.first)
        let workingSet = state.recordWorkingSet(on: [device])
        let newName = Data("Moved '26".utf8)

        let moved = try state.recordMove(original, to: destination, name: newName, metadata: origin.metadata)
        state = try reloaded(state)
        let movedChild = try XCTUnwrap(state.item(for: child.id))
        XCTAssertEqual(moved.id, original.id)
        XCTAssertEqual(moved.path, try destination.path.appending(newName))
        XCTAssertEqual(movedChild.path, try moved.path.appending(file.name))
        XCTAssertEqual(state.changes(for: mount.id, from: oldParent.anchor)?.removed, [original.id])
        XCTAssertEqual(state.changes(for: destination.id, from: destinationBefore.anchor)?.updated, [moved])
        XCTAssertEqual(state.changes(for: moved.id, from: childrenBefore.anchor)?.updated, [movedChild])
        _ = state.recordWorkingSet(on: [device])
        XCTAssertEqual(Set(try XCTUnwrap(state.workingSetChanges(from: workingSet.anchor)).updated.map(\.id)), [moved.id, child.id])
        XCTAssertEqual(try state.recordContents(of: moved, entries: [file]).items, [movedChild])
        let replacement = try state.recordCreated(origin, in: mount)
        XCTAssertNotEqual(replacement.id, original.id)
        XCTAssertEqual(state.item(for: original.id)?.path, moved.path)

        state.recordDeletion(moved)
        state = try reloaded(state)
        XCTAssertNil(state.item(for: moved.id))
        XCTAssertNil(state.item(for: child.id))
        XCTAssertEqual(state.item(for: replacement.id), replacement)
        let recreated = try state.recordCreated(ADBDirectoryEntry(name: newName, metadata: origin.metadata), in: destination)
        XCTAssertNotEqual(recreated.id, moved.id)
    }

    func testRenamedFileKeepsItsContentVersionUntilTheObservedBytesChange() throws {
        let device = UUID()
        let path = try AndroidPath.root.appending(Data("volume".utf8))
        let volume = ADBStorageVolume(path: path, name: "Volume", identity: "fixture", isReadOnly: false)
        var state = AndroidBrowseState()
        let mount = try XCTUnwrap(state.recordVolumes(for: device, mounts: [(volume, metadata(mode: 0o40755))]).items.first)
        let original = try state.recordCreated(ADBDirectoryEntry(name: Data("Before".utf8), metadata: metadata()), in: mount)
        let renamed = ADBFileMetadata(mode: original.metadata.mode, size: original.metadata.size,
                                      modificationTime: original.metadata.modificationTime, changeTime: 9,
                                      filesystem: original.metadata.filesystem, inode: original.metadata.inode)
        let name = Data("After".utf8)
        let moved = try state.recordMove(original, to: mount, name: name, metadata: renamed)
        XCTAssertEqual(moved.id, original.id)
        XCTAssertEqual(moved.contentVersion, original.contentVersion)
        state = try reloaded(state)
        let unchanged = try state.recordContents(of: mount, entries: [.init(name: name, metadata: renamed)])
        XCTAssertEqual(unchanged.items.first?.contentVersion, original.contentVersion)
        let edited = try state.recordContents(of: mount, entries: [.init(name: name, metadata: metadata(size: 6))])
        XCTAssertEqual(edited.items.first?.id, original.id)
        XCTAssertNotEqual(edited.items.first?.contentVersion, original.contentVersion)
    }

    func testConfirmedImportPublishesFullSizeOverALegacyListingForOnlyThatItem() throws {
        let device = UUID()
        let path = try AndroidPath.root.appending(Data("volume".utf8))
        let volume = ADBStorageVolume(path: path, name: "Volume", identity: "fixture", isReadOnly: false)
        var state = AndroidBrowseState()
        let mounts = state.recordVolumes(for: device, mounts: [(volume, metadata(mode: 0o40755))])
        let parent = try XCTUnwrap(mounts.items.first)
        let name = Data("Import.txt".utf8)
        var legacy = legacyMetadata(time: 1)
        legacy.usesLegacySizeInContentVersion = true
        legacy.legacySizeLowWord = 5
        let sibling = ADBDirectoryEntry(name: Data("Sibling.txt".utf8), metadata: legacy)
        let partial = try state.recordContents(of: parent, entries: [ADBDirectoryEntry(name: name, metadata: legacy), sibling])
        let originalSibling = try XCTUnwrap(partial.items.first { $0.path.components.last == sibling.name })
        var siblingEvidence = metadata()
        siblingEvidence.usesLegacyContentVersion = true
        siblingEvidence.usesLegacySizeInContentVersion = true
        let observedSibling = state.recordLookup(siblingEvidence, for: originalSibling).item
        XCTAssertEqual(observedSibling?.bestKnownMetadata, siblingEvidence)
        var full = metadata(size: (1 << 32) + 5)
        full.usesLegacyContentVersion = true
        full.usesLegacySizeInContentVersion = true

        let confirmed = try state.recordCreated(ADBDirectoryEntry(name: name, metadata: full), in: parent)
        XCTAssertEqual(confirmed.id, partial.items.first { $0.path.components.last == name }?.id)
        XCTAssertEqual(confirmed.metadata, full)
        XCTAssertEqual(try reloaded(state).item(for: confirmed.id)?.bestKnownMetadata, full)
        XCTAssertEqual(state.changes(for: parent.id, from: partial.anchor)?.updated, [confirmed])
        XCTAssertEqual(try reloaded(state).item(for: originalSibling.id)?.bestKnownMetadata, siblingEvidence)
    }

    func testRemovingCaseTwinRestoresSurvivingLabelAcrossRelaunch() throws {
        let device = UUID()
        let root = AndroidBrowseState.identifier(deviceID: device)
        let original = ADBDirectoryEntry(name: Data("name.txt".utf8), metadata: metadata())
        let twin = ADBDirectoryEntry(name: Data("Name.txt".utf8), metadata: metadata())
        let sibling = ADBDirectoryEntry(name: Data("other.txt".utf8), metadata: metadata())
        var state = AndroidBrowseState()
        let initial = try state.record(deviceID: device, path: .root, entries: [original, sibling])
        let survivor = try XCTUnwrap(initial.items.first { $0.filename == "name.txt" })
        let baseline = state.recordWorkingSet(on: [device])

        _ = try state.record(deviceID: device, path: .root, entries: [original, twin, sibling])
        let visible = try XCTUnwrap(state.changes(for: root, from: initial.anchor))
        let relabeled = try XCTUnwrap(visible.updated.first { $0.id == survivor.id })
        XCTAssertNotEqual(relabeled.filename, "name.txt")
        let twinID = try XCTUnwrap(visible.updated.first { $0.filename == "Name.txt" }).id
        _ = try state.record(deviceID: device, path: .root, entries: [original, sibling])
        state = try reloaded(state)
        let current = state.recordWorkingSet(on: [device])
        let changes = try XCTUnwrap(reloaded(state).workingSetChanges(from: baseline.anchor))
        XCTAssertEqual(changes.updated, [survivor])
        XCTAssertEqual(changes.removed, [twinID])
        XCTAssertEqual(state.recordWorkingSet(on: [device]).anchor, current.anchor)
    }

    func testTimestampReversionFromListingOrLookupUpdatesOnlyTheChangedItem() throws {
        let device = UUID()
        let root = AndroidBrowseState.identifier(deviceID: device)
        let original = ADBDirectoryEntry(name: Data("file".utf8), metadata: legacyMetadata(time: 100))
        let modified = ADBDirectoryEntry(name: original.name, metadata: legacyMetadata(time: 200))
        let sibling = ADBDirectoryEntry(name: Data("sibling".utf8), metadata: metadata())
        for exposeThroughLookup in [false, true] {
            var state = AndroidBrowseState()
            let initial = try state.record(deviceID: device, path: .root, entries: [original, sibling])
            let file = try XCTUnwrap(initial.items.first { $0.filename == "file" })
            let baseline = state.recordWorkingSet(on: [device])
            if exposeThroughLookup {
                let lookup = state.recordLookup(modified.metadata, for: file)
                XCTAssertTrue(lookup.changed)
                XCTAssertEqual(lookup.item?.metadata.modificationTime, 200)
            } else {
                _ = try state.record(deviceID: device, path: .root, entries: [modified, sibling])
                let observed = try XCTUnwrap(state.changes(for: root, from: initial.anchor))
                XCTAssertEqual(observed.updated.map(\.metadata.modificationTime), [200])
            }
            state = try reloaded(state)
            _ = try state.record(deviceID: device, path: .root, entries: [original, sibling])
            let current = state.recordWorkingSet(on: [device])
            state = try reloaded(state)
            let changes = try XCTUnwrap(state.workingSetChanges(from: baseline.anchor))
            XCTAssertEqual(changes.updated, [file])
            XCTAssertTrue(changes.removed.isEmpty)
            XCTAssertTrue(try XCTUnwrap(state.workingSetChanges(from: current.anchor)).updated.isEmpty)
            XCTAssertEqual(try XCTUnwrap(state.changes(for: root, from: initial.anchor)).updated, [file])
        }
    }

    func testWorkingSetReplaysDeviceVisibilityFromEachRetainedAnchor() throws {
        let phone = UUID()
        let other = UUID()
        let entry = ADBDirectoryEntry(name: Data("file".utf8), metadata: metadata())
        var state = AndroidBrowseState()
        let listing = try state.record(deviceID: phone, path: .root, entries: [entry])
        _ = try state.record(deviceID: other, path: .root, entries: [entry])
        let connected = state.recordWorkingSet(on: [phone, other])
        let disconnected = state.recordWorkingSet(on: [other])
        let deletion = try XCTUnwrap(state.workingSetChanges(from: connected.anchor))
        XCTAssertEqual(deletion.removed, listing.items.map(\.id))
        state = try reloaded(state)
        _ = state.recordWorkingSet(on: [phone, other])
        for anchor in [connected.anchor, disconnected.anchor] {
            let changes = try XCTUnwrap(state.workingSetChanges(from: anchor))
            XCTAssertEqual(changes.updated, listing.items)
            XCTAssertTrue(changes.removed.isEmpty)
        }
    }

    func testMissingStatThenRestoredEntryAcrossMultipleWorkingSetAnchors() throws {
        var state = AndroidBrowseState()
        let device = UUID()
        let entry = ADBDirectoryEntry(name: Data("restored".utf8), metadata: legacyMetadata(time: 100))
        let listed = try state.record(deviceID: device, path: .root, entries: [entry])
        let file = try XCTUnwrap(listed.items.first)
        let original = state.recordWorkingSet(on: [device])
        let missing = state.recordLookup(nil, for: file)
        XCTAssertTrue(missing.changed)
        XCTAssertNil(missing.item)
        let absent = state.recordWorkingSet(on: [device])
        XCTAssertEqual(try XCTUnwrap(state.workingSetChanges(from: original.anchor)).removed, [file.id])
        state = try reloaded(state)
        _ = try state.record(deviceID: device, path: .root, entries: [entry])
        _ = state.recordWorkingSet(on: [device])
        for anchor in [original.anchor, absent.anchor] {
            let changes = try XCTUnwrap(state.workingSetChanges(from: anchor))
            XCTAssertEqual(changes.updated, [file])
            XCTAssertTrue(changes.removed.isEmpty)
        }
    }

    func testRemovalOnlyHistoryExpiresWithoutLosingDirectoryIdentities() throws {
        let device = UUID()
        var state = AndroidBrowseState()
        let entry = ADBDirectoryEntry(name: Data("file".utf8), metadata: metadata())
        let listed = try state.record(deviceID: device, path: .root, entries: [entry])
        let oldAnchor = UUID()
        var oldStore = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(state)) as? [String: Any])
        oldStore["workingHistory"] = [["snapshot": ["anchor": oldAnchor.uuidString, "items": []], "removals": []]]
        state = try JSONDecoder().decode(AndroidBrowseState.self, from: JSONSerialization.data(withJSONObject: oldStore))
        XCTAssertNil(state.currentWorkingSetAnchor)
        let refreshed = state.recordWorkingSet(on: [device])
        XCTAssertNil(state.workingSetChanges(from: oldAnchor))
        XCTAssertEqual(refreshed.items, listed.items)
        XCTAssertEqual(state.item(for: try XCTUnwrap(listed.items.first).id), listed.items.first)
    }

    func testWorkingSetReportsAFileRestoredWithIdenticalLegacyMetadata() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = AndroidBrowseStore(url: directory.appendingPathComponent("browse.json"))
        var state = AndroidBrowseState()
        let device = UUID()
        let rootID = AndroidBrowseState.identifier(deviceID: device)
        let legacy = legacyMetadata(time: 100)
        let restored = ADBDirectoryEntry(name: Data("restored.txt".utf8), metadata: legacy)
        let unchanged = ADBDirectoryEntry(name: Data("unchanged.txt".utf8), metadata: legacy)
        let original = try state.record(deviceID: device, path: .root, entries: [restored, unchanged])
        let restoredItem = try XCTUnwrap(original.items.first { $0.filename == "restored.txt" })
        let baseline = state.recordWorkingSet(on: [device])

        _ = try state.record(deviceID: device, path: .root, entries: [unchanged])
        XCTAssertEqual(try XCTUnwrap(state.changes(for: rootID, from: original.anchor)).removed, [restoredItem.id])
        _ = try state.record(deviceID: device, path: .root, entries: [restored, unchanged])
        try store.save(state)
        state = try store.load()
        let current = state.recordWorkingSet(on: [device])
        try store.save(state)

        let reloaded = try store.load()
        XCTAssertNotEqual(current.anchor, baseline.anchor)
        let changes = try XCTUnwrap(reloaded.workingSetChanges(from: baseline.anchor))
        XCTAssertEqual(changes.anchor, current.anchor)
        XCTAssertEqual(changes.updated, [restoredItem])
        XCTAssertTrue(changes.removed.isEmpty)
        let next = try XCTUnwrap(reloaded.workingSetChanges(from: current.anchor))
        XCTAssertTrue(next.updated.isEmpty)
        XCTAssertTrue(next.removed.isEmpty)
    }

    func testWorkingSetRemovesItemFirstSeenInASeparateFolderEnumeration() throws {
        var state = AndroidBrowseState()
        let first = UUID()
        let other = UUID()
        let baseline = state.recordWorkingSet(on: [first])
        let removed = ADBDirectoryEntry(name: Data("removed".utf8), metadata: metadata())
        let added = ADBDirectoryEntry(name: Data("added".utf8), metadata: metadata(size: 50))
        let initial = try state.record(deviceID: first, path: .root, entries: [removed])
        let otherItem = try state.record(deviceID: other, path: .root, entries: [added])
        _ = try state.record(deviceID: first, path: .root, entries: [added])
        state = try reloaded(state)
        let current = state.recordWorkingSet(on: [first])
        let changes = try XCTUnwrap(state.workingSetChanges(from: baseline.anchor))
        XCTAssertEqual(changes.anchor, current.anchor)
        XCTAssertEqual(changes.removed, initial.items.map(\.id))
        XCTAssertEqual(changes.updated, current.items)
        XCTAssertFalse(current.items.contains { $0.id == otherItem.items.first?.id })
    }
    func testLookupRemainsByteExactAcrossCaseUnicodeParentsDevicesAndRelaunch() throws {
        var state = AndroidBrowseState()
        let first = UUID()
        let second = UUID()
        let left = try AndroidPath.root.appending(Data("left".utf8))
        let right = try AndroidPath.root.appending(Data("right".utf8))
        let names = ["Name.txt", "name.txt", "é.txt", "e\u{301}.txt", "spaces '$.txt"].map { Data($0.utf8) } + [Data([255])]
        let entries = names.map { ADBDirectoryEntry(name: $0, metadata: metadata()) }
        let leftListing = try state.record(deviceID: first, path: left, entries: entries)
        let rightListing = try state.record(deviceID: first, path: right, entries: entries)
        let secondListing = try state.record(deviceID: second, path: left, entries: entries)
        let relaunched = try reloaded(state)

        XCTAssertEqual(Set(leftListing.items.map { $0.filename.precomposedStringWithCanonicalMapping.lowercased() }).count, names.count)
        XCTAssertTrue(leftListing.items.contains { $0.filename == "spaces '$.txt" })
        XCTAssertEqual(Set((leftListing.items + rightListing.items + secondListing.items).map(\.id)).count, names.count * 3)
        for (device, parent, listing) in [(first, left, leftListing), (first, right, rightListing), (second, left, secondListing)] {
            for name in names {
                let item = try XCTUnwrap(listing.items.first { $0.path.components.last == name })
                let resolved = try XCTUnwrap(relaunched.item(for: item.id))
                XCTAssertEqual(resolved.deviceID, device)
                XCTAssertEqual(resolved.path, try parent.appending(name))
                XCTAssertEqual(resolved.parentID, AndroidBrowseState.identifier(deviceID: device, path: parent))
            }
        }

        let reordered = try state.record(deviceID: first, path: left, entries: entries.reversed())
        XCTAssertEqual(reordered.anchor, leftListing.anchor)
    }

    func testRefreshUpdatesMetadataAndRemovesDeletedDirectoryDescendants() throws {
        var state = AndroidBrowseState()
        let device = UUID()
        let directoryName = Data("old folder".utf8)
        let retainedName = Data("retained.txt".utf8)
        let newName = Data("new.txt".utf8)
        let base = try state.record(deviceID: device, path: .root, entries: [
            ADBDirectoryEntry(name: directoryName, metadata: metadata(mode: 0o40755)),
            ADBDirectoryEntry(name: retainedName, metadata: metadata(size: 5))
        ])
        let folder = try AndroidPath.root.appending(directoryName)
        let childListing = try state.record(deviceID: device, path: folder, entries: [
            ADBDirectoryEntry(name: Data("child.txt".utf8), metadata: metadata())
        ])
        let rootID = AndroidBrowseState.identifier(deviceID: device)
        let newRoot = try state.record(deviceID: device, path: .root, entries: [
            ADBDirectoryEntry(name: retainedName, metadata: metadata(size: 16)),
            ADBDirectoryEntry(name: newName, metadata: metadata())
        ])
        let changes = try XCTUnwrap(state.changes(for: rootID, from: base.anchor))
        XCTAssertEqual(changes.anchor, newRoot.anchor)
        XCTAssertEqual(Set(changes.updated.compactMap { $0.path.components.last }), [retainedName, newName])
        XCTAssertEqual(changes.removed, [AndroidBrowseState.identifier(deviceID: device, path: folder)])
        XCTAssertNil(state.item(for: try XCTUnwrap(childListing.items.first).id))
        XCTAssertEqual(state.visitedDirectories, [rootID: device])
    }

    private func reloaded(_ state: AndroidBrowseState) throws -> AndroidBrowseState {
        try JSONDecoder().decode(AndroidBrowseState.self, from: JSONEncoder().encode(state))
    }

    private func legacyMetadata(time: Int64) -> ADBFileMetadata {
        ADBFileMetadata(mode: 0o100644, size: nil, modificationTime: time, changeTime: nil, filesystem: nil, inode: nil)
    }

    private func metadata(mode: UInt32 = 0o100644, size: UInt64 = 5) -> ADBFileMetadata {
        ADBFileMetadata(mode: mode, size: size, modificationTime: 1, changeTime: 2, filesystem: 3, inode: 4)
    }
}
