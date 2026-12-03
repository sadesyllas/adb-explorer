import Foundation
import CryptoKit
import os
import XCTest
@testable import ADBKit

final class ADBFileWriteTests: XCTestCase {
    private typealias Exchange = ScriptedADBPeer.Exchange
    private typealias Step = Exchange.Step

    private enum Fault {
        case none, diskFull, permission, disconnectedDuringStaging, cancelledDuringStaging
        case staleAtReservation, staleAfterStaging, collisionDuringPublication, lostPublicationReply, publicationTimeout
    }

    private struct PhoneFiles {
        var original: Data?
        var staged: Data?
        var sibling = Data("unrelated fixture".utf8)
    }

    private let flags = "stat_v2,ls_v2,shell_v2"
    private let stageID = UUID(uuidString: "49B291A2-56B5-4A43-859C-08C05188D7A5")!
    private let former = Data("old phone bytes".utf8)
    private let edited = Data("new Mac bytes and a different length".utf8)
    private let phoneEdit = Data("independent new phone bytes".utf8)

    func testZeroByteImportAndSavePreserveExactNames() async throws {
        try await assertWrite(contents: Data(), replacing: false)
        try await assertWrite(contents: edited, replacing: true)
    }

    func testExclusiveImportStagesOneArchiveAndConfirmsTheExactPayload() async throws {
        try await assertWrite(contents: Data(), replacing: false, exclusive: true)
        try await assertWrite(contents: edited, replacing: false, exclusive: true)
        try await assertWrite(contents: edited, replacing: false, fault: .collisionDuringPublication, exclusive: true)
        try await assertWrite(contents: edited, replacing: false, fault: .lostPublicationReply, exclusive: true)
    }

    func testZIP64DescriptorAndDirectoryUseTheFullSize() throws {
        let name = Data("Large.zip".utf8)
        let largestZIP32Payload = UInt64(UInt32.max) - UInt64(114 + 2 * name.count)
        let zip32 = try ADBImportArchive(name: name, size: largestZIP32Payload)
        XCTAssertEqual(zip32.stagedSize, UInt64(UInt32.max))
        XCTAssertFalse(ADBImportArchive.requiresZIP64(name: name, size: largestZIP32Payload))
        XCTAssertTrue(ADBImportArchive.requiresZIP64(name: name, size: largestZIP32Payload + 1))
        let size = UInt64(UInt32.max) + 71
        let archive = try ADBImportArchive(name: name, size: size)
        let footer = archive.footer
        XCTAssertEqual(footer.u32(at: 0), 0x08074b50)
        XCTAssertEqual(footer.u64(at: 8), size)
        XCTAssertEqual(footer.u64(at: 16), size)
        XCTAssertEqual(footer.u32(at: 24), 0x02014b50)
        XCTAssertEqual(archive.stagedSize, UInt64(archive.header.count + footer.count) + size)
    }

    func testZIP64ImportOnZIP32OnlyVolumeStopsBeforeSending() async throws {
        let path = try AndroidPath.root.appending(Data("Large.zip".utf8))
        let reserve = shell(output: "1b:87\n1b:88\n\nunsupported") { command in
            XCTAssertTrue(command.contains(#"[ "$(getprop ro.build.version.sdk)" -ge 31 ]; then method=zip"#))
        }
        let peer = try ScriptedADBPeer([features(), reserve, shell { _ in }])
        let local = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data().write(to: local, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: local) }
        let file = try FileHandle(forReadingFrom: local)
        defer { try? file.close() }
        try await peer.start()
        do {
            _ = try await fileSystem(on: peer).upload(path, from: file, size: UInt64(UInt32.max),
                                                     modificationTime: 87, replacing: nil, stageID: stageID,
                                                     revalidate: {}, progress: { _, _ in XCTFail("Started unsupported upload") })
            XCTFail("Expected an unsupported import")
        } catch {
            XCTAssertEqual(error as? ADBFileError, .unsupportedImport)
        }
        await peer.close()
    }

    func testDiskFullAndPermissionFailuresKeepOriginalAndCleanOnlyTheStage() async throws {
        try await assertWrite(contents: edited, replacing: true, fault: .diskFull)
        try await assertWrite(contents: edited, replacing: true, fault: .permission)
    }

    func testStagingDisconnectAndCancellationNeverPublish() async throws {
        try await assertWrite(contents: edited, replacing: true, fault: .disconnectedDuringStaging)
        try await assertWrite(contents: edited, replacing: true, fault: .cancelledDuringStaging)
    }

    func testLostPublicationReplyFailsButKeepsThePublishedBytes() async throws {
        try await assertWrite(contents: edited, replacing: false, fault: .lostPublicationReply)
        try await assertWrite(contents: edited, replacing: true, fault: .lostPublicationReply)
        try await assertWrite(contents: edited, replacing: true, fault: .publicationTimeout)
    }

    func testACompetingCreateAndPhoneEditSurvive() async throws {
        try await assertWrite(contents: edited, replacing: false, fault: .collisionDuringPublication)
        try await assertWrite(contents: edited, replacing: true, fault: .staleAfterStaging)
    }

    func testFirstSaveUsesVersionAfterUnlinkingTheImportedStage() async throws {
        let result = try await assertWrite(contents: former, replacing: false)
        let base = try XCTUnwrap(result)
        XCTAssertEqual(base.changeTime, 153)
        try await assertWrite(contents: edited, replacing: true, suppliedBase: base)
        try await assertWrite(contents: edited, replacing: true, fault: .staleAfterStaging, suppliedBase: base)
    }

    func testSaveComparesTheFullListingBaseWhenSyncStatIsLegacy() async throws {
        try await assertWrite(contents: edited, replacing: true, legacyStat: true)
        // The same version is rejected on both presentations after the
        // phone has replaced the file with the same size and mtime.
        try await assertWrite(contents: edited, replacing: true, fault: .staleAtReservation, legacyStat: true)
        try await assertWrite(contents: edited, replacing: true, fault: .staleAtReservation, legacyStat: true)
    }

    func testCancellingBeforeTheReservationReplyCleansOnlyAnOwnedEmptyStage() async throws {
        try await assertInterruptedReservation(stageWasReplaced: false)
        try await assertInterruptedReservation(stageWasReplaced: true)
    }

    func testCreateFolderWaitsForExitAndRetainsShellSignificantName() async throws {
        let path = try AndroidPath.root.appending(Data("Archive '26 [notes]".utf8))
        let create = shell(output: "4096:150:151:1b:59:41ed\n") { command in
            XCTAssertTrue(command.contains("target='./Archive '\\''26 [notes]'"))
            XCTAssertTrue(command.contains("mkdir -- \"$target\""))
            XCTAssertTrue(command.contains("[ ! -L \"$target\" ]"))
        }
        let peer = try ScriptedADBPeer([features(), create])
        try await peer.start()
        do {
            let item = try await fileSystem(on: peer).createDirectory(path)
            XCTAssertEqual(item.kind, .directory)
            XCTAssertEqual(item.inode, 59)
        } catch {
            await peer.close()
            throw error
        }
        await peer.close()
    }

    func testPermanentRemovePinsScopeAndRechecksSourceAfterLostReply() async throws {
        let mount = try AndroidPath.root.appending(Data("storage".utf8))
        let path = try mount.appending(Data("Archive '26".utf8))
        let directory = ADBFileMetadata(mode: 0o40755, size: 4096, modificationTime: 42, changeTime: 150,
                                        filesystem: 27, inode: 87)
        let scope = ADBWriteScope(volume: mount, volumeMetadata: directory, parentMetadata: directory)
        let source = OSAllocatedUnfairLock(initialState: true)
        let first = shell(disconnect: true) { command in
            XCTAssertTrue(command.contains("target='./Archive '\\''26'"))
            XCTAssertTrue(command.contains(#"[ "$(mounted_id)" = '1b:87' ] || exit 20"#))
            XCTAssertTrue(command.contains(#"[ ! -L "$target" ] && [ -d "$target" ] || exit 25"#))
            XCTAssertTrue(command.contains(#"find "$target" -xdev -depth -delete >/dev/null || exit 1"#))
            XCTAssertTrue(command.contains("/proc/self/mountinfo"))
            XCTAssertTrue(command.contains(#"/storage/Archive\040"#))
            XCTAssertTrue(source.withLock { exists in
                defer { exists = false }
                return exists
            })
        }
        let replay = shell { command in
            XCTAssertTrue(command.contains(#"[ -L "$target" ] || [ -e "$target" ] || exit 0"#))
            XCTAssertFalse(source.withLock { $0 })
        }
        let peer = try ScriptedADBPeer([features(), first, features(), replay])
        try await peer.start()
        do {
            try await fileSystem(on: peer).delete(path, expecting: directory, scope: scope, recursive: true)
            XCTFail("A lost exit frame cannot confirm deletion")
        } catch { XCTAssertEqual(error as? ADBFileError, .writeUnconfirmed) }
        try await fileSystem(on: peer).delete(path, expecting: directory, scope: scope, recursive: true)
        await peer.close()
    }

    func testMovePinsAnExactTargetAndReportsCrossFilesystemAndCollision() async throws {
        let mount = try AndroidPath.root.appending(Data("storage".utf8))
        let source = try mount.appending(Data("File 'one'.txt".utf8))
        let parent = try mount.appending(Data("Other 'folder".utf8))
        let target = try parent.appending(Data("File 'two'.txt".utf8))
        let sourceParent = ADBFileMetadata(mode: 0o40755, size: 4096, modificationTime: 42, changeTime: 150,
                                           filesystem: 27, inode: 87)
        let destinationParent = ADBFileMetadata(mode: 0o40755, size: 4096, modificationTime: 42, changeTime: 150,
                                                filesystem: 27, inode: 91)
        let item = ADBFileMetadata(mode: 0o100644, size: 12, modificationTime: 55, changeTime: 77,
                                   filesystem: 27, inode: 88)
        let from = ADBWriteScope(volume: mount, volumeMetadata: sourceParent, parentMetadata: sourceParent)
        let into = ADBWriteScope(volume: mount, volumeMetadata: sourceParent, parentMetadata: destinationParent)
        let confirmed = shell(output: "12:55:88:1b:88:81a4\n") { command in
            XCTAssertTrue(command.contains("target='./File '\\''one'\\''.txt'"))
            XCTAssertTrue(command.contains("target='./File '\\''two'\\''.txt'"))
            XCTAssertTrue(command.contains(#"[ "$source_mount" = "$dest_mount" ] || exit 29"#))
            XCTAssertTrue(command.contains(#"[ ! -L "$destination" ] && [ ! -e "$destination" ] || exit 22"#))
            XCTAssertTrue(command.contains(#"toybox mv -nT -- "$target" "$destination""#))
            XCTAssertTrue(command.contains(#"[ "${installed_id%:*}" = "$source_id" ] || exit 26"#))
        }
        let peer = try ScriptedADBPeer([features(), confirmed, features(), shell(status: 22) { _ in },
                                       features(), shell(status: 29) { _ in }])
        try await peer.start()
        let fs = fileSystem(on: peer)
        let moved = try await fs.move(source, to: target, expecting: item, from: from, into: into)
        XCTAssertEqual(moved.inode, item.inode)
        XCTAssertEqual(moved.changeTime, 88)
        for expected: ADBFileError in [.destinationExists, .crossFilesystem] {
            do {
                _ = try await fs.move(source, to: target, expecting: item, from: from, into: into)
                XCTFail("The rejected move reported success")
            } catch { XCTAssertEqual(error as? ADBFileError, expected) }
        }
        await peer.close()
    }

    func testDirectoryMoveReplayConfirmsIdentityAfterAndroidUpdatesTimestamps() async throws {
        let mount = try AndroidPath.root.appending(Data("storage".utf8))
        let source = try mount.appending(Data("Archive".utf8))
        let target = try mount.appending(Data("Moved Archive".utf8))
        let parent = ADBFileMetadata(mode: 0o40755, size: 4096, modificationTime: 42, changeTime: 150,
                                     filesystem: 27, inode: 87)
        let directory = ADBFileMetadata(mode: 0o40755, size: 4096, modificationTime: 45, changeTime: 151,
                                        filesystem: 27, inode: 89)
        let scope = ADBWriteScope(volume: mount, volumeMetadata: parent, parentMetadata: parent)
        let lost = shell(disconnect: true) { _ in }
        let confirmed = shell(output: "4096:51:158:1b:89:41ed\n") { command in
            XCTAssertTrue(command.contains(#"[ -e "$destination" ] && [ ! -L "$destination" ] || exit 28"#))
            XCTAssertTrue(command.contains(#"stat_value '%s:%Y:%Z:%D:%i:%f' "$destination" pinned || exit 26"#))
        }
        let peer = try ScriptedADBPeer([features(), lost, features(), confirmed])
        try await peer.start()
        let fs = fileSystem(on: peer)
        do {
            _ = try await fs.move(source, to: target, expecting: directory, from: scope, into: scope)
            XCTFail("The missing exit acknowledgement reported success")
        } catch { XCTAssertEqual(error as? ADBFileError, .writeUnconfirmed) }
        let moved = try await fs.move(source, to: target, expecting: directory, from: scope, into: scope)
        XCTAssertEqual(moved.inode, directory.inode)
        XCTAssertEqual(moved.modificationTime, 51)
        await peer.close()
    }

    func testPermanentRemoveRefusesWrongKindOrIdentityAndSurfacesWriteDenial() async throws {
        let mount = try AndroidPath.root.appending(Data("storage".utf8))
        let path = try mount.appending(Data("file".utf8))
        let directory = ADBFileMetadata(mode: 0o40755, size: 4096, modificationTime: 42, changeTime: 150,
                                        filesystem: 27, inode: 87)
        let expected = ADBFileMetadata(mode: 0o100644, size: 12, modificationTime: 55, changeTime: 77,
                                       filesystem: 27, inode: 88)
        let scope = ADBWriteScope(volume: mount, volumeMetadata: directory, parentMetadata: directory)
        let refused = shell(status: 25) { command in
            XCTAssertTrue(command.contains(#"[ ! -L "$target" ] && [ -f "$target" ] || exit 25"#))
            XCTAssertTrue(command.contains(#"case "$before" in 12:55:77:1b:88:*)"#))
            XCTAssertTrue(command.contains(#"rm -- "$target""#))
        }
        let denied = shell(status: 21) { _ in }
        let peer = try ScriptedADBPeer([features(), refused, features(), denied])
        try await peer.start()
        for failure: ADBFileError in [.contentsChanged, .writePermissionDenied] {
            do {
                try await fileSystem(on: peer).delete(path, expecting: expected, scope: scope)
                XCTFail("A refused mutation cannot report success")
            } catch { XCTAssertEqual(error as? ADBFileError, failure) }
        }
        await peer.close()
    }

    @discardableResult
    private func assertWrite(
        contents: Data, replacing: Bool, fault: Fault = .none, legacyStat: Bool = false, exclusive: Bool = false,
        suppliedBase: ADBFileMetadata? = nil
    ) async throws -> ADBFileMetadata? {
        let parent = try AndroidPath.root.appending(Data("edits".utf8))
        let path = try parent.appending(Data("Editor 'working, copy.txt".utf8))
        let name = path.components.last!
        let stage = try parent.appending(Data((".adb-explorer-upload-" + stageID.uuidString).utf8))
        let upload = try stage.appending(exclusive ? Data("contents.zip".utf8) : name)
        var archive = exclusive ? try ADBImportArchive(name: name, size: UInt64(contents.count)) : nil
        archive?.record(contents)
        let equalLengthPhoneEdit = Data(repeating: 88, count: former.count)
        let initialBytes = fault == .staleAtReservation ? equalLengthPhoneEdit : former
        let state = OSAllocatedUnfairLock(initialState: PhoneFiles(original: replacing ? initialBytes : nil))
        let progress = OSAllocatedUnfairLock(initialState: [UInt64]())
        let features = features(legacyStat ? "ls_v2,shell_v2" : flags)
        let verb = legacyStat ? "STAT" : "LST2"
        let directoryStat = stat(mode: 0o40755, legacy: legacyStat)
        // The linked fixture has ctime 152 when installed and 153 when its
        // staged name is removed. A later save observes that final version.
        let oldStat = suppliedBase == nil ? stat(mode: 0o100644, size: former.count, legacy: legacyStat)
            : stat(mode: 0o100644, size: former.count, inode: 100, modified: 87, changed: 153)
        let callerSawChunk = contents.isEmpty || fault == .staleAtReservation
            ? nil : expectation(description: "ADB received the SEND chunk")
        let cleanupComplete = fault == .disconnectedDuringStaging ? nil : expectation(description: "Cleanup examined the operation's stage")
        let previous = suppliedBase == nil ? "15:42:150:1b:87:81a4" : "15:87:153:1b:100:81a4"
        let prior = fault == .staleAtReservation ? "15:42:151:1b:88:81a4" : replacing ? previous : ""
        let method = replacing ? "replace" : exclusive ? "zip" : "link"
        let prepare = shell(output: "1b:87\n1b:87\n\(prior)\n\(method)") { command in
            XCTAssertTrue(command.contains("cd -P -- \"$parent\""))
            XCTAssertTrue(command.contains("target='./Editor '\\''working, copy.txt'"))
            XCTAssertTrue(command.contains("mkdir -- \"$stage\""))
            state.withLock { $0.staged = Data() }
        }
        let cleanup = shell { command in
            XCTAssertTrue(command.contains("stage='./.adb-explorer-upload-\(self.stageID.uuidString)'"))
            XCTAssertEqual(command.contains("rm -f -- \"./$payload\""), exclusive || fault != .none)
            XCTAssertTrue(command.contains("rmdir -- \"$stage\""))
            XCTAssertFalse(command.contains("rm -r"))
            state.withLock { $0.staged = nil }
            cleanupComplete?.fulfill()
        }
        let listing = Data("DNT2".utf8) + stat(mode: 0o100644, size: former.count).dropFirst(4)
            + word(UInt32(name.count)) + name + Data("DONE".utf8) + Data(repeating: 0, count: 72)
        var exchanges: [Exchange] = []
        if replacing && suppliedBase == nil {
            exchanges += [features, sync([request(verb, parent, directoryStat), request("LIS2", parent, listing)])]
        }
        exchanges.append(features)
        if replacing {
            exchanges += [features, sync([request(verb, parent, directoryStat), request(verb, path, oldStat)])]
        }
        exchanges.append(prepare)

        var stream = [request(verb, parent, directoryStat), request(verb, stage, stat(mode: 0o40700, legacy: legacyStat))]
        stream.append(step(packet("SEND", upload.bytes + Data(",0644".utf8))))
        if let archive { stream.append(step(packet("DATA", archive.header))) }
        if contents.isEmpty == false {
            var data = step(packet("DATA", contents))
            data.didReceive = {
                state.withLock { $0.staged = contents }
                callerSawChunk?.fulfill()
            }
            stream.append(data)
        }
        if let archive { stream.append(step(packet("DATA", archive.footer))) }
        switch fault {
        case .diskFull, .permission:
            let message = fault == .diskFull ? "write failed: No space left on device" : "couldn't create file: Permission denied"
            stream.append(step(header("DONE", 87), packet("FAIL", Data(message.utf8))))
        case .disconnectedDuringStaging, .cancelledDuringStaging:
            stream.append(step(header("DONE", 87)))
        default:
            stream.append(step(header("DONE", 87), header("OKAY", 0)))
            let stagedSize = archive.map { Int($0.stagedSize) } ?? contents.count
            stream.append(request(verb, upload, stat(mode: 0o100644, size: stagedSize, legacy: legacyStat)))
        }
        if fault != .staleAtReservation {
            exchanges += [features, sync(stream, disconnect: fault == .disconnectedDuringStaging)]
        }
        switch fault {
        case .diskFull, .permission, .cancelledDuringStaging, .staleAtReservation:
            exchanges.append(cleanup)
        case .disconnectedDuringStaging:
            // No selected transport survives the unplug, even for cleanup.
            exchanges.append(.init(steps: [host("host:transport-id:9", reply: "FAIL000cno transport")]))
        default:
            if replacing {
                let current = fault == .staleAfterStaging
                    ? stat(mode: 0o100644, size: phoneEdit.count, legacy: legacyStat) : oldStat
                exchanges += [features, sync([request(verb, parent, directoryStat), request(verb, path, current)])]
            }
            if fault != .staleAfterStaging {
                let finalChangeTime = method == "link" ? 153 : 152
                exchanges.append(shell(output: "\(contents.count):87:\(finalChangeTime):1b:100:81a4\n",
                                       status: fault == .collisionDuringPublication ? 22 : 0,
                                       disconnect: fault == .lostPublicationReply,
                                       omitExit: fault == .publicationTimeout) { command in
                    if exclusive {
                        // Android 11 accepts this exact-name selection and
                        // no-clobber flag. It rejects the later -j option.
                        XCTAssertTrue(command.contains(#"/system/bin/unzip -n /proc/self/fd/0 "$pattern" <&3 2>&1"#))
                        let digest = SHA256.hash(data: contents).map { String(format: "%02x", $0) }.joined()
                        XCTAssertTrue(command.contains(digest))
                    } else {
                        XCTAssertTrue(command.contains(replacing ? "mv -f -- \"$source\" ." : "ln -- \"$source\" ."))
                        if !replacing {
                            let link = command.range(of: #"ln -- "$source" ."#)
                            let unlink = command.range(of: #"rm -- "$source" || exit 26"#)
                            let finalStat = command.range(of: #"result=$(stat_value"#)
                            if let link, let unlink, let finalStat {
                                XCTAssertLessThan(link.lowerBound, unlink.lowerBound)
                                XCTAssertLessThan(unlink.lowerBound, finalStat.lowerBound)
                            } else {
                                XCTFail("Hard-link publication must remove the stage before sampling its final version")
                            }
                        }
                    }
                    XCTAssertTrue(command.contains("[ ! -L \"$stage\" ]"))
                    if replacing { XCTAssertTrue(command.contains("= \"$prior\" ] || exit 23")) }
                    state.withLock { files in
                        files.original = fault == .collisionDuringPublication ? self.phoneEdit : files.staged
                        if fault != .collisionDuringPublication { files.staged = nil }
                    }
                })
            }
            exchanges.append(cleanup)
        }
        let peer = try ScriptedADBPeer(exchanges)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try contents.write(to: url, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        try await peer.start()
        let fs = fileSystem(on: peer)
        let base: ADBFileMetadata?
        if let suppliedBase {
            base = suppliedBase
        } else if replacing {
            let entries = try await fs.list(parent)
            base = try XCTUnwrap(entries.first?.metadata)
            XCTAssertEqual(base?.inode, 87)
            XCTAssertEqual(base?.changeTime, 150)
        } else {
            base = nil
        }
        let task = Task {
            try await fs.upload(path, from: file, size: UInt64(contents.count), modificationTime: 87,
                                replacing: base, stageID: stageID, revalidate: {
                if fault == .staleAfterStaging { state.withLock { $0.original = self.phoneEdit } }
            }, progress: { count, size in
                XCTAssertEqual(size, UInt64(contents.count))
                progress.withLock { $0.append(count) }
            })
        }
        if let callerSawChunk { await fulfillment(of: [callerSawChunk], timeout: 3) }
        if fault == .cancelledDuringStaging { task.cancel() }
        var confirmed: ADBFileMetadata?
        do {
            let metadata = try await task.value
            confirmed = metadata
            XCTAssertEqual(fault, .none)
            XCTAssertEqual(metadata.size, UInt64(contents.count))
            XCTAssertEqual(metadata.inode, 100)
            XCTAssertEqual(progress.withLock({ $0 }), contents.isEmpty ? [0] : [0, UInt64(contents.count)])
        } catch {
            switch fault {
            case .none: XCTFail("Unexpected upload error \(error)")
            case .diskFull: XCTAssertEqual(error as? ADBFileError, .insufficientSpace)
            case .permission: XCTAssertEqual(error as? ADBFileError, .writePermissionDenied)
            case .cancelledDuringStaging: XCTAssertTrue(error is CancellationError)
            case .disconnectedDuringStaging: XCTAssertEqual(error as? ADBHostError, .disconnected)
            case .lostPublicationReply, .publicationTimeout:
                XCTAssertEqual(error as? ADBFileError, exclusive ? .importUnconfirmed : .writeUnconfirmed)
            case .staleAtReservation, .staleAfterStaging: XCTAssertEqual(error as? ADBFileError, .saveConflict)
            case .collisionDuringPublication: XCTAssertEqual(error as? ADBFileError, .destinationExists)
            }
        }
        if let cleanupComplete { await fulfillment(of: [cleanupComplete], timeout: 3) }
        await peer.close()
        let remote = state.withLock { $0 }
        switch fault {
        case .none, .lostPublicationReply, .publicationTimeout: XCTAssertEqual(remote.original, contents)
        case .staleAtReservation: XCTAssertEqual(remote.original, equalLengthPhoneEdit)
        case .staleAfterStaging, .collisionDuringPublication: XCTAssertEqual(remote.original, phoneEdit)
        default: XCTAssertEqual(remote.original, former)
        }
        XCTAssertEqual(remote.staged, fault == .disconnectedDuringStaging ? contents : nil)
        XCTAssertEqual(remote.sibling, Data("unrelated fixture".utf8))
        return confirmed
    }

    private func assertInterruptedReservation(stageWasReplaced: Bool) async throws {
        let parent = try AndroidPath.root.appending(Data("edits".utf8))
        let path = try parent.appending(Data("new.txt".utf8))
        let reserved = expectation(description: "The phone processed reservation before sending its reply")
        let cleaned = expectation(description: "Cleanup checked the operation marker on a reachable phone")
        let replyGate = DispatchGroup()
        replyGate.enter()
        defer { replyGate.leave() }
        let ownerAssignment = OSAllocatedUnfairLock(initialState: String?.none)
        let stageExists = OSAllocatedUnfairLock(initialState: false)
        let reserve = shell(output: "1b:87\n1b:88\n\nlink", replyAfter: replyGate) { command in
            XCTAssertTrue(command.contains("mkdir -- \"$stage\""))
            XCTAssertTrue(command.contains("printf '%s' \"$owner\" > \"$stage/$owner\""))
            let assignment = command.split(separator: "\n").first { $0.hasPrefix("owner=") }
            XCTAssertNotNil(assignment)
            ownerAssignment.withLock { $0 = assignment.map(String.init) }
            stageExists.withLock { $0 = true }
            reserved.fulfill()
        }
        let cleanup = shell(status: stageWasReplaced ? 24 : 0) { command in
            let assignment = ownerAssignment.withLock { $0 }
            XCTAssertTrue(assignment.map(command.contains) ?? false)
            XCTAssertTrue(command.contains("[ ! -L \"./$owner\" ] && [ -f \"./$owner\" ]"))
            XCTAssertTrue(command.contains("[ \"$(cat -- \"./$owner\")\" = \"$owner\" ]"))
            XCTAssertTrue(command.contains("rmdir -- \"$stage\""))
            XCTAssertFalse(command.contains("rm -f -- \"./$payload\""))
            if !stageWasReplaced { stageExists.withLock { $0 = false } }
            cleaned.fulfill()
        }
        let peer = try ScriptedADBPeer([features(), reserve, cleanup])
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try edited.write(to: url, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        try await peer.start()
        let fs = fileSystem(on: peer)
        let task = Task {
            try await fs.upload(path, from: file, size: UInt64(edited.count), modificationTime: 87,
                                replacing: nil, stageID: stageID, revalidate: {},
                                progress: { _, _ in XCTFail("SEND began without a reservation acknowledgement") })
        }
        await fulfillment(of: [reserved], timeout: 3)
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("A cancelled reservation reported success")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        await fulfillment(of: [cleaned], timeout: 3)
        await peer.close()
        XCTAssertEqual(stageExists.withLock { $0 }, stageWasReplaced)
    }

    private func fileSystem(on peer: ScriptedADBPeer) -> ADBFileSystem {
        ADBFileSystem(host: ADBHostClient(port: peer.port), transportID: 9)
    }

    private func features(_ features: String? = nil) -> Exchange {
        .init(steps: [host("host-transport-id:9:features", reply: "OKAY" + framed(features ?? flags))])
    }

    private func sync(_ steps: [Step], disconnect: Bool = false) -> Exchange {
        .init(steps: [host("host:transport-id:9"), host("sync:")] + steps, disconnect: disconnect)
    }

    private func shell(
        output: String = "", status: UInt8 = 0, disconnect: Bool = false, omitExit: Bool = false,
        replyAfter: DispatchGroup? = nil,
        inspect: @escaping (String) -> Void
    ) -> Exchange {
        let payload = Data(output.utf8)
        var result: [Data] = []
        if !disconnect {
            result.append(Data([1]) + word(UInt32(payload.count)) + payload)
            if !omitExit { result.append(Data([3]) + word(UInt32(1)) + Data([status])) }
        }
        var service = Step(request: Data(), fragments: [Data("OKAY".utf8)] + result)
        service.replyAfter = replyAfter
        service.inspectHostService = { body in
            let command = String(decoding: body, as: UTF8.self)
            XCTAssertTrue(command.hasPrefix("shell,v2,raw:"))
            inspect(command)
        }
        return .init(steps: [host("host:transport-id:9"), service], disconnect: disconnect)
    }

    private func host(_ service: String, reply: String = "OKAY") -> Step {
        step(Data(framed(service).utf8), Data(reply.utf8))
    }

    private func framed(_ payload: String) -> String {
        String(format: "%04x", payload.utf8.count) + payload
    }

    private func request(_ id: String, _ path: AndroidPath, _ reply: Data) -> Step {
        step(packet(id, path.bytes), reply)
    }

    private func stat(
        mode: UInt32, size: Int = 0, inode: UInt64 = 87, modified: UInt64 = 42, changed: UInt64 = 150,
        legacy: Bool = false
    ) -> Data {
        if legacy { return Data("STAT".utf8) + word(mode) + word(UInt32(size)) + word(UInt32(modified)) }
        return Data("LST2".utf8) + word(UInt32(0)) + word(UInt64(27)) + word(inode) + word(mode) + Data(count: 12)
            + word(UInt64(size)) + word(UInt64(0)) + word(modified) + word(changed)
    }

    private func step(_ request: Data, _ fragments: Data...) -> Step {
        .init(request: request, fragments: fragments)
    }

    private func packet(_ id: String, _ bytes: Data) -> Data {
        header(id, UInt32(bytes.count)) + bytes
    }

    private func header(_ id: String, _ argument: UInt32) -> Data {
        Data(id.utf8) + word(argument)
    }

    private func word<T: FixedWidthInteger>(_ number: T) -> Data {
        withUnsafeBytes(of: number.littleEndian) { Data($0) }
    }
}
