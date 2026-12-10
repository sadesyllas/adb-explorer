import Foundation
import OSLog

/// Shared read access and a single-writer, atomic replacement for device state.
public struct DeviceFolderStore: Sendable {
    public let url: URL
    let confirmListener: ADBListenerConfirmation?
    private let requiresWorkAuthorization: Bool

    public init(url: URL, requiresWorkAuthorization: Bool = false, confirmListener: ADBListenerConfirmation? = nil) {
        self.url = url
        self.requiresWorkAuthorization = requiresWorkAuthorization
        self.confirmListener = confirmListener
    }

    func workAuthorization() throws -> ADBWorkAuthorization? {
        let authorization = ADBWorkAuthorization.current
        guard authorization != nil || !requiresWorkAuthorization else { throw ADBHostError.liveWorkPaused }
        try authorization?.requireValid()
        return authorization
    }

    public func load() throws -> DeviceFolderState {
        do {
            return try JSONDecoder().decode(DeviceFolderState.self, from: Data(contentsOf: url))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return DeviceFolderState()
        }
    }

    public func save(_ state: DeviceFolderState) throws {
        try JSONEncoder().encode(state).write(to: url, options: .atomic)
    }

    /// Verifies the exact connection only against the host's confirmed server
    /// and the published selection. The TCP handshake can finish before ADB
    /// accepts the socket, so retry the descriptor check briefly.
    public func confirmsCurrentListener(_ proof: Data, on server: ADBLocalServer) async -> Bool {
        guard !Task.isCancelled else { return false }
        let logger = Logger(subsystem: "org.adbexplorer.ADBExplorer", category: "ListenerVerification")
        guard proof.count <= 256,
              let request = try? JSONDecoder().decode(ADBListenerVerificationRequest.self, from: proof),
              request.clientPort != 0 else {
            logger.info("Listener confirmation request had no usable loopback connection")
            return false
        }
        guard let endpoint = try? load().endpoint, endpoint.port == request.listener.port,
              endpoint.listener == request.listener else {
            logger.info("Listener confirmation request did not match the published selection")
            return false
        }
        guard server.listener.identity == request.listener else {
            logger.info("Listener confirmation request did not match the running host's selected listener")
            return false
        }
        for _ in 0..<8 {
            guard !Task.isCancelled, (try? load().endpoint) == endpoint else { return false }
            switch server.listener.confirmLoopbackConnection(from: request.clientPort) {
            case .confirmed:
                return (try? load().endpoint) == endpoint
            case .unverified:
                logger.info("Selected listener could not be established as the owner of the loopback connection")
                return false
            case .pending:
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
        logger.info("Selected process did not own the proposed established loopback connection")
        return false
    }

    /// Retires the previous view before the host starts a tracker on a different port.
    /// Reopening the same selection preserves its last confirmed snapshot.
    @MainActor
    public func selectServer(port: UInt16?) throws -> UUID {
        let previous = try load()
        var state = previous
        let selection = state.selectServer(port)
        if state != previous { try save(state) }
        return selection.id
    }
}
