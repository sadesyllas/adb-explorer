import Foundation

/// A pre-command check for one established TCP connection. A successful
/// result authorizes that connection only. Never reuse it for another socket.
public typealias ADBListenerConfirmation = @Sendable (Data) async throws -> Void

struct ADBListenerVerificationRequest: Codable {
    let listener: ADBListenerIdentity
    let clientPort: UInt16
}

@objc public protocol ADBListenerVerificationHost {
    func authorizeLiveWork(in session: NSUUID, reply: @escaping (Bool) -> Void)
    func verifyListener(_ proof: Data, in session: NSUUID, reply: @escaping (Bool) -> Void)
}

@objc public protocol ADBListenerVerificationProvider {
    func registerVerificationHost(in session: NSUUID, reply: @escaping (Bool) -> Void)
}

/// Shared IPC contract. The build sets the group to the signing team followed
/// by the host bundle identifier. Both signed targets require the exact peer.
public enum ADBListenerVerification {
    public static let serviceName = "org.adbexplorer.ADBExplorer.ListenerVerification"

    public static func codeRequirement(forProvider: Bool) -> String? {
        guard let group = AndroidDevicesLocation.appGroup else { return nil }
        let parts = group.split(separator: ".", maxSplits: 1)
        let identifierCharacters = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-.")
        guard parts.count == 2, group.unicodeScalars.allSatisfy(identifierCharacters.contains) else { return nil }
        let bundleID = forProvider ? "\(parts[1]).FileProvider" : String(parts[1])
        return "anchor apple generic and identifier \"\(bundleID)\" and certificate leaf[subject.OU] = \"\(parts[0])\""
    }
}
