import Darwin
import Foundation

/// A verified local smart socket and the listener instance observed during verification.
public struct ADBLocalServer: Equatable, Identifiable, Sendable {
    public var id: UInt16 { port }
    public let port: UInt16
    let listener: ADBLocalListener

    /// Queries only the observed local listener instance.
    public func devices() async throws -> [ADBDevice] {
        try await ADBHostClient(port: port).devices(includingDetails: true, validating: listener)
    }

    /// Requests shutdown only while the original listener is still present.
    public func stopIfPresent() async throws -> Bool {
        guard listener.isCurrent() else { return false }
        return try await ADBHostClient(port: port).stopServer { listener.isCurrent() }
    }
}
