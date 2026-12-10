import ADBKit
import FileProvider
import os

/// Publishes one awake grant from the current signed host connection. The
/// control service remains reachable when no grant is available.
final class FinderListenerVerification: NSObject, NSFileProviderServiceSource, NSXPCListenerDelegate, @unchecked Sendable {
    let serviceName = NSFileProviderServiceName(rawValue: ADBListenerVerification.serviceName)
    let isRestricted = true
    private let listener = NSXPCListener.anonymous()
    private static let log = Logger(subsystem: "org.adbexplorer.ADBExplorer", category: "ProviderAdmission")

    private struct Peer {
        let connection: NSXPCConnection
        var grant: Grant?
    }

    private struct State {
        var peer: Peer?
        var stopped = false
    }

    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    override convenience init() {
        self.init(requirement: ADBListenerVerification.codeRequirement(forProvider: false))
    }

    init(requirement: String?) {
        super.init()
        guard let requirement else { return }
        listener.setConnectionCodeSigningRequirement(requirement)
        listener.delegate = self
        listener.resume()
    }

    func makeListenerEndpoint() throws -> NSXPCListenerEndpoint { listener.endpoint }

    func stop() {
        let connection = state.withLockUnchecked { state in
            state.stopped = true
            state.peer?.grant?.authorization.revoke()
            defer { state.peer = nil }
            return state.peer?.connection
        }
        listener.invalidate()
        connection?.invalidate()
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.remoteObjectInterface = NSXPCInterface(with: ADBListenerVerificationHost.self)
        connection.exportedInterface = NSXPCInterface(with: ADBListenerVerificationProvider.self)
        connection.exportedObject = Registration(owner: self, connection: connection)
        let identity = ObjectIdentifier(connection)
        let close: @Sendable () -> Void = { [weak self] in self?.close(identity) }
        connection.invalidationHandler = close
        connection.interruptionHandler = close
        let accepted = state.withLockUnchecked { state -> (Bool, NSXPCConnection?) in
            guard !state.stopped else { return (false, nil) }
            state.peer?.grant?.authorization.revoke()
            defer { state.peer = Peer(connection: connection) }
            return (true, state.peer?.connection)
        }
        accepted.1?.invalidate()
        guard accepted.0 else { return false }
        connection.resume()
        return true
    }

    private func close(_ identity: ObjectIdentifier) {
        let connection = state.withLockUnchecked { state -> NSXPCConnection? in
            guard let peer = state.peer, ObjectIdentifier(peer.connection) == identity else { return nil }
            peer.grant?.authorization.revoke()
            state.peer = nil
            return peer.connection
        }
        connection?.invalidate()
        if connection != nil { Self.log.notice("Revoked the Finder session after loss of the menu host") }
    }

    private func register(_ session: UUID, on connection: NSXPCConnection) -> Bool {
        let identity = ObjectIdentifier(connection)
        return state.withLockUnchecked { state in
            // Registration is single-use and can only publish on the most
            // recently accepted connection. An old peer cannot replace it.
            guard let peer = state.peer, peer.connection === connection, peer.grant == nil else { return false }
            state.peer?.grant = Grant(session: session, connection: connection) { [weak self] in
                self?.close(identity)
            }
            return true
        }
    }

    /// Take the grant at the system callback's entry. A request received
    /// paused must not inherit a later grant while waiting to be scheduled.
    func currentGrant() throws -> Grant {
        guard let grant = state.withLockUnchecked({ $0.peer?.grant }) else {
            Self.log.debug("Declined a live Finder request while paused")
            throw ADBHostError.liveWorkPaused
        }
        try grant.authorization.requireValid()
        return grant
    }

    func confirm(_ proof: Data) async throws {
        let grant = try currentGrant()
        guard ADBWorkAuthorization.current === grant.authorization else { throw ADBHostError.liveWorkPaused }
        let accepted = try await grant.query { host, session, reply in
            host.verifyListener(proof, in: session, reply: reply)
        }
        guard accepted else { throw ADBHostError.unverifiedServer }
    }

    /// Performs one File Provider callback's live work. A discarded result
    /// may still own local resources, such as a staged download.
    @discardableResult
    func begin<T: Sendable>(
        onRevoked: @escaping @Sendable () -> Void = {},
        discard: @escaping (T) -> Void = { _ in },
        _ operation: @escaping @Sendable (Grant) async throws -> T,
        completion: @escaping (Grant?, Result<T, Error>) -> Void
    ) -> Task<Void, Never>? {
        let grant: Grant
        do {
            grant = try currentGrant()
        } catch {
            completion(nil, .failure(error))
            return nil
        }
        return Task {
            do {
                let result = try await grant.run(onRevoked: onRevoked) { try await operation(grant) }
                do {
                    try grant.check()
                } catch {
                    discard(result)
                    throw error
                }
                completion(grant, .success(result))
            } catch {
                completion(grant, .failure(error))
            }
        }
    }

    final class Grant: @unchecked Sendable {
        let authorization = ADBWorkAuthorization()
        private let session: UUID
        private let connection: NSXPCConnection
        private let close: @Sendable () -> Void

        init(session: UUID, connection: NSXPCConnection, close: @escaping @Sendable () -> Void) {
            self.session = session
            self.connection = connection
            self.close = close
        }

        func check() throws {
            try authorization.requireValid()
            try Task.checkCancellation()
        }

        fileprivate func run<T: Sendable>(onRevoked: @escaping @Sendable () -> Void,
                                          _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
            let task = Task {
                let allowed = try await query { host, session, reply in
                    host.authorizeLiveWork(in: session, reply: reply)
                }
                guard allowed else {
                    close()
                    throw ADBHostError.liveWorkPaused
                }
                return try await ADBWorkAuthorization.$current.withValue(authorization) {
                    try check()
                    return try await operation()
                }
            }
            do {
                return try await authorization.value(of: task, onRevoked: onRevoked)
            } catch {
                // A failed operation may have translated cancellation to an
                // I/O error. Give session loss priority over those failures.
                try authorization.requireValid()
                throw error
            }
        }

        fileprivate func query(
            _ send: (ADBListenerVerificationHost, NSUUID, @escaping (Bool) -> Void) -> Void
        ) async throws -> Bool {
            try check()
            let (replies, reply) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingOldest(1))
            let proxy = connection.remoteObjectProxyWithErrorHandler { _ in reply.finish() }
            guard let host = proxy as? ADBListenerVerificationHost else {
                close()
                throw ADBHostError.liveWorkPaused
            }
            let timeout = Task {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                reply.finish()
            }
            defer { timeout.cancel() }
            send(host, session as NSUUID) { result in
                reply.yield(result)
                reply.finish()
            }
            var iterator = replies.makeAsyncIterator()
            let answer = await iterator.next()
            try check()
            guard let answer else {
                close()
                throw ADBHostError.liveWorkPaused
            }
            return answer
        }
    }

    private final class Registration: NSObject, ADBListenerVerificationProvider {
        private weak var owner: FinderListenerVerification?
        private weak var connection: NSXPCConnection?

        init(owner: FinderListenerVerification, connection: NSXPCConnection) {
            self.owner = owner
            self.connection = connection
        }

        func registerVerificationHost(in session: NSUUID, reply: @escaping (Bool) -> Void) {
            guard let owner, let connection else {
                reply(false)
                return
            }
            reply(owner.register(session as UUID, on: connection))
        }
    }
}
