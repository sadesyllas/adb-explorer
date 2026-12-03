import ADBKit
import CryptoKit
import FileProvider
import UniformTypeIdentifiers

final class DeviceFolderItem: NSObject, NSFileProviderItem {
    let itemIdentifier: NSFileProviderItemIdentifier
    let filename: String

    init(folder: DeviceFolder? = nil) {
        itemIdentifier = folder.map { Self.identifier(for: $0.id) } ?? .rootContainer
        filename = folder?.filename ?? AndroidDevicesLocation.displayName
    }

    static func identifier(for id: UUID) -> NSFileProviderItemIdentifier {
        NSFileProviderItemIdentifier(AndroidBrowseState.identifier(deviceID: id))
    }

    var parentItemIdentifier: NSFileProviderItemIdentifier { .rootContainer }
    var contentType: UTType { .folder }
    var capabilities: NSFileProviderItemCapabilities { [.allowsReading, .allowsContentEnumerating] }

    var itemVersion: NSFileProviderItemVersion {
        NSFileProviderItemVersion(contentVersion: Data([1]), metadataVersion: Data(SHA256.hash(data: Data(filename.utf8))))
    }
}
