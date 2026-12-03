import Foundation

/// The persistent location shared by the menu app and its Finder extension.
public enum AndroidDevicesLocation {
    public static let identifier = "android-devices"
    public static let displayName = "ADB Explorer"

    /// Both signed targets expand the same build setting in their Info.plists.
    public static func deviceFolderStore() throws -> DeviceFolderStore {
        DeviceFolderStore(url: try containerURL().appendingPathComponent("device-folders-v1.json"))
    }

    public static func browseStore() throws -> AndroidBrowseStore {
        AndroidBrowseStore(url: try containerURL().appendingPathComponent("android-browse-v1.json"))
    }

    static var appGroup: String? { Bundle.main.object(forInfoDictionaryKey: "ADBExplorerAppGroup") as? String }

    private static func containerURL() throws -> URL {
        guard let group = appGroup,
              let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) else {
            throw CocoaError(.fileReadNoPermission)
        }
        return container
    }
}
