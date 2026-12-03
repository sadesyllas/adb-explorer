import ADBKit
import CryptoKit
import FileProvider
import UniformTypeIdentifiers

final class AndroidFileProviderItem: NSObject, NSFileProviderItem {
    private let item: AndroidBrowseItem

    init(_ item: AndroidBrowseItem) {
        self.item = item
    }

    var itemIdentifier: NSFileProviderItemIdentifier { NSFileProviderItemIdentifier(item.id) }
    var parentItemIdentifier: NSFileProviderItemIdentifier { NSFileProviderItemIdentifier(item.parentID) }
    var filename: String { item.filename }

    var contentType: UTType {
        switch item.metadata.kind {
        case .directory: return .folder
        case .regularFile:
            return UTType(filenameExtension: item.filenameExtension, conformingTo: .data) ?? .data
        // Declaring public.symlink would ask macOS to create a native link.
        case .symbolicLink: return UTType(exportedAs: "org.adbexplorer.android-link", conformingTo: .data)
        case .special: return UTType(exportedAs: "org.adbexplorer.android-special-file", conformingTo: .data)
        case .unknown: return .data
        }
    }

    var capabilities: NSFileProviderItemCapabilities {
        let writable = item.volumeID != nil && item.isReadOnlyVolume != true
        let mutations: NSFileProviderItemCapabilities = writable && item.id != item.volumeID
            ? [.allowsDeleting, .allowsRenaming, .allowsReparenting] : []
        switch item.metadata.kind {
        case .directory:
            return writable ? mutations.union([.allowsContentEnumerating, .allowsAddingSubItems]) : [.allowsContentEnumerating]
        case .regularFile:
            return writable ? mutations.union([.allowsReading, .allowsWriting]) : [.allowsReading]
        case .symbolicLink, .special, .unknown: return []
        }
    }

    var documentSize: NSNumber? {
        guard item.metadata.kind == .regularFile, let size = item.metadata.size, size <= Int64.max else { return nil }
        return NSNumber(value: size)
    }

    var contentModificationDate: Date? {
        item.metadata.modificationTime.map { Date(timeIntervalSince1970: TimeInterval($0)) }
    }

    var itemVersion: NSFileProviderItemVersion {
        let metadata = item.metadata
        let access = item.isReadOnlyVolume == true ? ":read-only" : ""
        let attributes = "\(metadata.mode ?? 0):\(item.parentID):\(filename)\(access)"
        let attributesHash = Data(SHA256.hash(data: Data(attributes.utf8)))
        return NSFileProviderItemVersion(contentVersion: item.contentVersion, metadataVersion: attributesHash)
    }
}

extension AndroidBrowseItem {
    /// Use the Android suffix even when Finder needs a different display name.
    var filenameExtension: String {
        let name = path.components.last.flatMap { String(data: $0, encoding: .utf8) } ?? filename
        return (name as NSString).pathExtension
    }
}
