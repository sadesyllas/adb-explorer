import ADBKit
import FileProvider
import os

/// Receives the running menu app's signed connection on the existing domain.
/// The lock protects publication of the active connection. Each connection is
/// configured before resume, then used only for proxy calls and invalidation.
final class FinderListenerVerification: NSObject, NSFileProviderServiceSource, NSXPCListenerDelegate, @unchecked Sendable {
    let serviceName = NSFileProviderServiceName(rawValue: ADBListenerVerification.serviceName)
    let isRestricted = true
    private let listener = NSXPCListener.anonymous()
    private let host = OSAllocatedUnfairLock(uncheckedState: Optional<NSXPCConnection>.none)

    override init() {
        super.init()
        guard let requirement = ADBListenerVerification.codeRequirement(forProvider: false) else { return }
        listener.setConnectionCodeSigningRequirement(requirement)
        listener.delegate = self
        listener.resume()
    }

    func makeListenerEndpoint() throws -> NSXPCListenerEndpoint { listener.endpoint }

    func stop() {
        listener.invalidate()
        let current = host.withLockUnchecked { state in
            defer { state = nil }
            return state
        }
        current?.invalidate()
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.remoteObjectInterface = NSXPCInterface(with: ADBListenerVerificationHost.self)
        connection.exportedInterface = NSXPCInterface(with: ADBListenerVerificationProvider.self)
        connection.exportedObject = Registration(owner: self, connection: connection)
        let identity = ObjectIdentifier(connection)
        connection.invalidationHandler = { [weak self] in
            self?.host.withLockUnchecked { state in
                if state.map(ObjectIdentifier.init) == identity { state = nil }
            }
        }
        connection.interruptionHandler = { [weak connection] in connection?.invalidate() }
        connection.resume()
        return true
    }

    func confirm(_ proof: Data) async throws {
        guard let connection = host.withLockUnchecked({ $0 }) else { throw ADBHostError.listenerVerificationRequiresApp }
        try await withCheckedThrowingContinuation { (reply: CheckedContinuation<Void, Error>) in
            // NSXPC calls either its error handler or the response. A timeout
            // also bounds the call if the authenticated process stops replying.
            let pending = OSAllocatedUnfairLock(initialState: Optional(reply))
            let finish: @Sendable (Result<Void, Error>) -> Void = { result in
                let continuation = pending.withLock { state in
                    defer { state = nil }
                    return state
                }
                continuation?.resume(with: result)
            }
            let proxy = connection.remoteObjectProxyWithErrorHandler { _ in
                finish(.failure(ADBHostError.listenerVerificationRequiresApp))
            }
            guard let verifier = proxy as? ADBListenerVerificationHost else {
                finish(.failure(ADBHostError.listenerVerificationRequiresApp))
                return
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(2)) {
                finish(.failure(ADBHostError.listenerVerificationRequiresApp))
            }
            verifier.verifyListener(proof) { accepted in
                finish(accepted ? .success(()) : .failure(ADBHostError.unverifiedServer))
            }
        }
    }

    private final class Registration: NSObject, ADBListenerVerificationProvider {
        private weak var owner: FinderListenerVerification?
        private weak var connection: NSXPCConnection?

        init(owner: FinderListenerVerification, connection: NSXPCConnection) {
            self.owner = owner
            self.connection = connection
        }

        func registerVerificationHost(reply: @escaping () -> Void) {
            if let owner, let connection {
                let old = owner.host.withLockUnchecked { state in
                    defer { state = connection }
                    return state
                }
                if old !== connection { old?.invalidate() }
            }
            reply()
        }
    }
}
