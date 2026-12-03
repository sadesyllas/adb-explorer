import CryptoKit
import Foundation

public struct ADBFileMetadata: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case directory, regularFile, symbolicLink, special, unknown
    }

    public let mode: UInt32?
    public let size: UInt64?
    public let modificationTime: Int64?
    public let changeTime: Int64?
    public let filesystem: UInt64?
    public let inode: UInt64?
    // Optional so old snapshots retain the version Finder had already seen.
    var usesLegacyContentVersion: Bool? = nil
    var legacySizeLowWord: UInt32? = nil
    var usesLegacySizeInContentVersion: Bool? = nil

    /// Identifies content using metadata available to both listing and lookup.
    /// If either reply is legacy, both can supply the low words of the length
    /// and modification time. These bits do not describe an absolute length.
    public var contentVersion: Data {
        guard usesLegacyVersion else { return fullContentVersion }
        let length = usesLegacySizeInContentVersion == true ? receiveLength.lowWord : nil
        return Self.version([length.map(String.init), legacyModificationTime.map(String.init), nil, nil, nil])
    }

    var fullContentVersion: Data {
        Self.version([size.map(String.init), modificationTime.map(String.init), changeTime.map(String.init),
                      filesystem.map(String.init), inode.map(String.init)])
    }

    private static func version(_ fields: [String?]) -> Data {
        let content = fields.map { $0 ?? "-" }.joined(separator: ":")
        return Data(SHA256.hash(data: Data(content.utf8)))
    }

    private var legacyModificationTime: UInt32? {
        modificationTime.map { UInt32(truncatingIfNeeded: $0) }
    }

    private var usesLegacyVersion: Bool {
        usesLegacyContentVersion == true || usesLegacySizeInContentVersion == true
    }

    public var kind: Kind {
        guard let mode else { return .unknown }
        switch mode & 0o170000 {
        case 0o040000: return .directory
        case 0o100000: return .regularFile
        case 0o120000: return .symbolicLink
        case 0: return .unknown
        default: return .special
        }
    }

    var receiveLength: ADBReceiveLength {
        if let size { return .exact(size) }
        if let legacySizeLowWord { return .lowWord(legacySizeLowWord) }
        return .unknown
    }

    func agreesWithObservation(_ prior: Self) -> Bool {
        guard kind == prior.kind, receiveLength.agrees(with: prior.receiveLength) else { return false }
        if size != nil, prior.size != nil { return fullContentVersion == prior.fullContentVersion }
        if usesLegacyVersion || prior.usesLegacyVersion {
            return legacyModificationTime == prior.legacyModificationTime
        }
        return contentVersion == prior.contentVersion
    }

    /// Directory timestamps and lengths can change when a sibling is written.
    /// Comparable filesystem and inode values still identify the directory.
    func agreesWithDirectoryIdentity(_ prior: Self) -> Bool {
        guard kind == .directory, prior.kind == .directory else { return false }
        if let filesystem, let expected = prior.filesystem, filesystem != expected { return false }
        if let inode, let expected = prior.inode, inode != expected { return false }
        return true
    }

    /// Rename can change ctime while preserving the inode and contents.
    func agreesAfterMove(with prior: Self) -> Bool {
        // Reparenting can update a directory's own metadata as well as that
        // of its two parents. Device and inode still identify the directory.
        if kind == .directory { return agreesWithDirectoryIdentity(prior) }
        return kind == prior.kind && receiveLength.agrees(with: prior.receiveLength) &&
            modificationTime == prior.modificationTime &&
            (prior.filesystem.map { $0 == filesystem } ?? true) &&
            (prior.inode.map { $0 == inode } ?? true)
    }

    var hasInodeIdentity: Bool { filesystem != nil && inode != nil }

    func identifiesSameInode(as prior: Self) -> Bool {
        guard let filesystem = prior.filesystem, let inode = prior.inode else { return false }
        return self.filesystem == filesystem && self.inode == inode && kind == prior.kind
    }

    /// Comparable remote identities distinguish replacement from an update.
    func provesReplacement(of prior: Self) -> Bool {
        guard hasInodeIdentity, prior.hasInodeIdentity else { return false }
        return !identifiesSameInode(as: prior)
    }

    /// Legacy LIST gives Finder a directory version based on mtime. A direct
    /// stat at that name can retain its full identity with the same version
    /// convention, including when enumeration and lookup negotiate differently.
    func directoryStat(forLegacyListing listed: Self) -> Self? {
        guard kind == .directory, listed.kind == .directory, !listed.hasInodeIdentity, hasInodeIdentity else { return nil }
        var checked = self
        checked.usesLegacyContentVersion = true
        return checked
    }

    /// Preserve the listing's metadata shape when the lookup used a different
    /// wire format to describe the same version. The live mode still applies.
    func reconciledWithListing(_ listed: Self) -> Self {
        if let directory = directoryStat(forLegacyListing: listed) { return directory }
        guard (size == nil) != (listed.size == nil), agreesWithObservation(listed) else { return self }
        return Self(mode: mode, size: listed.size, modificationTime: listed.modificationTime,
                    changeTime: listed.changeTime, filesystem: listed.filesystem, inode: listed.inode,
                    usesLegacyContentVersion: listed.usesLegacyContentVersion,
                    legacySizeLowWord: listed.size == nil ? listed.legacySizeLowWord ?? receiveLength.lowWord : nil,
                    usesLegacySizeInContentVersion: usesLegacySizeInContentVersion)
    }

    static let unavailable = ADBFileMetadata(
        mode: nil, size: nil, modificationTime: nil, changeTime: nil, filesystem: nil, inode: nil
    )
}

/// A legacy length gives a check at DONE but no upper bound or progress total.
enum ADBReceiveLength: Sendable {
    case exact(UInt64)
    case lowWord(UInt32)
    case unknown

    var exactSize: UInt64? {
        if case .exact(let size) = self { return size }
        return nil
    }

    var lowWord: UInt32? {
        switch self {
        case .exact(let size): return UInt32(truncatingIfNeeded: size)
        case .lowWord(let size): return size
        case .unknown: return nil
        }
    }

    func matches(_ count: UInt64) -> Bool {
        switch self {
        case .exact(let size): return count == size
        case .lowWord(let size): return UInt32(truncatingIfNeeded: count) == size
        case .unknown: return true
        }
    }

    func agrees(with other: Self) -> Bool {
        if let exactSize { return other.matches(exactSize) }
        if let exactSize = other.exactSize { return matches(exactSize) }
        if case .lowWord(let size) = self, case .lowWord(let otherSize) = other { return size == otherSize }
        return true
    }
}

public struct ADBDirectoryEntry: Equatable, Sendable {
    public let name: Data
    public let metadata: ADBFileMetadata
}

public enum ADBFileError: LocalizedError, Equatable {
    case deviceUnavailable
    case deviceIdentityUnconfirmed
    case invalidPath
    case pathTooLong
    case notFound
    case noPermission
    case notDirectory
    case directoryNotEmpty
    case notRegularFile
    case contentsChanged
    case saveConflict
    case destinationExists
    case crossFilesystem
    case unsupportedMove
    case writePermissionDenied
    case insufficientSpace
    case writeUnconfirmed
    case unsupportedImport
    case importUnconfirmed
    case importCopyFailed(String)
    case receiveLimitExceeded
    case storageInventoryUnavailable
    case metadataUnavailable
    case remoteFailure(String)

    public var errorDescription: String? {
        switch self {
        case .deviceUnavailable: return "Connect and authorize this Android device, then try again."
        case .deviceIdentityUnconfirmed: return "ADB could not confirm this Android device’s identity. Try Refresh Android Devices or reconnect by USB."
        case .invalidPath: return "The Android path is invalid."
        case .pathTooLong: return "The Android path is too long for ADB."
        case .notFound: return "The item no longer exists on the Android device."
        case .noPermission: return "ADB cannot read this Android folder or item. Choose a readable folder, such as shared storage."
        case .notDirectory: return "This Android item is not a directory."
        case .directoryNotEmpty: return "This Android folder still contains items."
        case .notRegularFile: return "This Android item does not provide regular file contents."
        case .contentsChanged: return "The file changed on the Android device. Refresh the folder and try again."
        case .saveConflict: return "This file changed on the phone. You can save your Mac copy under another name."
        case .destinationExists: return "An item with that name already exists on the phone."
        case .crossFilesystem: return "This item can only be moved within its Android storage volume."
        case .unsupportedMove: return "Android could not provide an exact rename on this storage volume."
        case .writePermissionDenied: return "ADB cannot write to this location on the Android device."
        case .insufficientSpace: return "There is not enough free space on the Android device."
        case .writeUnconfirmed: return "ADB could not confirm the change. Reconnect and check the file on the phone before trying again."
        case .unsupportedImport: return "This Android location has no supported way to create a file without overwriting an existing item."
        case .importUnconfirmed: return "ADB could not confirm the new file. A complete or partial copy may be on the phone. Check that name before retrying."
        case .importCopyFailed(let reason):
            let guidance = "The copy did not finish. A partial new file may remain. Check the phone or retry under another name."
            return reason.isEmpty ? guidance : "\(guidance) \(reason)"
        case .receiveLimitExceeded: return "The file exceeds the byte limit for this request."
        case .storageInventoryUnavailable: return "Android could not report its mounted storage. Unlock the phone and try again."
        case .metadataUnavailable: return "This Android device could not report the item's metadata."
        case .remoteFailure(let message): return message
        }
    }

    static func remoteWriteFailure(_ message: String) -> Self {
        let normalized = message.lowercased()
        if normalized.contains("no space left") || normalized.contains("disk quota exceeded") { return .insufficientSpace }
        if normalized.contains("permission denied") || normalized.contains("operation not permitted")
            || normalized.contains("read-only file system") { return .writePermissionDenied }
        if normalized.contains("file exists") { return .destinationExists }
        if normalized.contains("directory not empty") { return .directoryNotEmpty }
        if normalized.contains("cross-device link") { return .crossFilesystem }
        if normalized.contains("no such file") { return .notFound }
        return .remoteFailure(message.isEmpty ? "Android could not complete the write." : message)
    }
}
