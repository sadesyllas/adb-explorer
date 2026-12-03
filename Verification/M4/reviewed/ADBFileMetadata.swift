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

    /// Preserve the listing's metadata shape when the lookup used a different
    /// wire format to describe the same version. The live mode still applies.
    func reconciledWithListing(_ listed: Self) -> Self {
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
    case notRegularFile
    case contentsChanged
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
        case .notRegularFile: return "This Android item does not provide regular file contents."
        case .contentsChanged: return "The file changed on the Android device. Refresh the folder and try again."
        case .storageInventoryUnavailable: return "Android could not report its mounted storage. Unlock the phone and try again."
        case .metadataUnavailable: return "This Android device could not report the item's metadata."
        case .remoteFailure(let message): return message
        }
    }
}
