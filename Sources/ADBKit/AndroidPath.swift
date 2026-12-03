import Foundation

/// An absolute path on one Android device. Path components retain the bytes
/// sent by adbd, including invalid UTF-8 and distinct Unicode spellings.
public struct AndroidPath: Codable, Hashable, Sendable {
    public static let root = AndroidPath(components: [])
    public let components: [Data]

    private init(components: [Data]) {
        self.components = components
    }

    public var parent: AndroidPath? {
        guard !components.isEmpty else { return nil }
        return AndroidPath(components: Array(components.dropLast()))
    }

    public var bytes: Data {
        if components.isEmpty { return Data([47]) }
        var path = Data()
        for component in components {
            path.append(47)
            path.append(component)
        }
        return path
    }

    public func appending(_ component: Data) throws -> AndroidPath {
        guard Self.validComponent(component) else { throw ADBFileError.invalidPath }
        return AndroidPath(components: components + [component])
    }

    func rebased(from prefix: AndroidPath, to replacement: AndroidPath) -> AndroidPath {
        AndroidPath(components: replacement.components + components.dropFirst(prefix.components.count))
    }

    public init(from decoder: Decoder) throws {
        let components = try decoder.singleValueContainer().decode([Data].self)
        guard components.allSatisfy(Self.validComponent) else { throw ADBFileError.invalidPath }
        self.components = components
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(components)
    }

    private static func validComponent(_ name: Data) -> Bool {
        !name.isEmpty && !name.contains(0) && !name.contains(47) && name != Data([46]) && name != Data([46, 46])
    }
}
