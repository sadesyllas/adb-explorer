import ADBKit
import FileProvider
import OSLog

/// Publishes the running app's awake session to the signed File Provider.
@MainActor
final class FinderListenerVerification {
    private let logger = Logger(subsystem: "org.adbexplorer.ADBExplorer", category: "ListenerVerification")
    private var connection: NSXPCConnection?
    private var host: Host?
    private var setup: Task<Void, Never>?

    func start(on domain: NSFileProviderDomain, session: UUID,
               isCurrent: @escaping @MainActor () -> Bool, selectedServer: @escaping @MainActor () -> ADBLocalServer?,
               didConnect: @escaping @MainActor () -> Void) {
        guard isCurrent(), connection == nil, setup == nil, let manager = NSFileProviderManager(for: domain),
              let requirement = ADBListenerVerification.codeRequirement(forProvider: true) else { return }
        let reconnect: @MainActor () -> Void = { [weak self] in
            self?.start(on: domain, session: session, isCurrent: isCurrent, selectedServer: selectedServer, didConnect: didConnect)
        }
        setup = Task {
            defer { if !Task.isCancelled { setup = nil } }
            var delay = Duration.seconds(1)
            while !Task.isCancelled {
                do {
                    let name = NSFileProviderServiceName(rawValue: ADBListenerVerification.serviceName)
                    guard let service = try await manager.service(named: name, for: .rootContainer) else {
                        throw ADBHostError.listenerVerificationRequiresApp
                    }
                    try Task.checkCancellation()
                    let next = try await service.fileProviderConnection()
                    guard !Task.isCancelled else {
                        next.invalidate()
                        return
                    }
                    let host = Host(store: try AndroidDevicesLocation.deviceFolderStore(), session: session,
                                    isCurrent: isCurrent, selectedServer: selectedServer)
                    next.setCodeSigningRequirement(requirement)
                    next.remoteObjectInterface = NSXPCInterface(with: ADBListenerVerificationProvider.self)
                    next.exportedInterface = NSXPCInterface(with: ADBListenerVerificationHost.self)
                    next.exportedObject = host
                    let identity = ObjectIdentifier(next)
                    next.invalidationHandler = invalidationHandler(for: identity, reconnect: reconnect)
                    next.interruptionHandler = { [weak next] in next?.invalidate() }
                    connection = next
                    self.host = host
                    next.resume()
                    try await register(with: next, session: session)
                    try Task.checkCancellation()
                    guard isCurrent(), connection === next else { throw ADBHostError.liveWorkPaused }
                    logger.notice("Connected listener verification to the File Provider")
                    manager.signalErrorResolved(NSFileProviderError(.serverUnreachable)) { _ in }
                    didConnect()
                    return
                } catch {
                    guard !Task.isCancelled else { return }
                    _ = disconnect()
                    logger.error("Could not connect listener verification to the File Provider: \(error.localizedDescription, privacy: .public)")
                    try? await Task.sleep(for: delay)
                    delay = min(delay * 2, .seconds(30))
                }
            }
        }
    }

    func stop() -> [Task<Void, Never>] {
        let pending = setup
        pending?.cancel()
        setup = nil
        return [pending].compactMap { $0 } + disconnect()
    }

    private func disconnect() -> [Task<Void, Never>] {
        let pending = host?.stop() ?? []
        host = nil
        connection?.invalidate()
        connection = nil
        return pending
    }

    private func invalidationHandler(
        for identity: ObjectIdentifier, reconnect: @escaping @MainActor () -> Void
    ) -> @Sendable () -> Void {
        { [weak self] in
            Task { @MainActor in
                guard let self, let connection = self.connection,
                      ObjectIdentifier(connection) == identity else { return }
                _ = self.disconnect()
                reconnect()
            }
        }
    }

    private func register(with connection: NSXPCConnection, session: UUID) async throws {
        try await withCheckedThrowingContinuation { (reply: CheckedContinuation<Void, Error>) in
            let proxy = connection.remoteObjectProxyWithErrorHandler { reply.resume(throwing: $0) }
            guard let provider = proxy as? ADBListenerVerificationProvider else {
                reply.resume(throwing: ADBHostError.listenerVerificationRequiresApp)
                return
            }
            provider.registerVerificationHost(in: session as NSUUID) { accepted in
                if accepted {
                    reply.resume()
                } else {
                    reply.resume(throwing: ADBHostError.liveWorkPaused)
                }
            }
        }
    }

    @MainActor
    private final class Host: NSObject, ADBListenerVerificationHost {
        private let store: DeviceFolderStore
        private let session: UUID
        private let isCurrent: @MainActor () -> Bool
        private let selectedServer: @MainActor () -> ADBLocalServer?
        private var verifications: [UUID: Task<Void, Never>] = [:]
        private var stopped = false

        init(store: DeviceFolderStore, session: UUID, isCurrent: @escaping @MainActor () -> Bool,
             selectedServer: @escaping @MainActor () -> ADBLocalServer?) {
            self.store = store
            self.session = session
            self.isCurrent = isCurrent
            self.selectedServer = selectedServer
        }

        nonisolated func authorizeLiveWork(in session: NSUUID, reply: @escaping (Bool) -> Void) {
            Task { @MainActor in reply(authorizes(session)) }
        }

        private func authorizes(_ session: NSUUID) -> Bool {
            !stopped && self.session == session as UUID && isCurrent()
        }

        nonisolated func verifyListener(_ proof: Data, in session: NSUUID, reply: @escaping (Bool) -> Void) {
            Task { @MainActor in
                guard authorizes(session) else {
                    reply(false)
                    return
                }
                let id = UUID()
                verifications[id] = Task {
                    defer { verifications.removeValue(forKey: id) }
                    guard !Task.isCancelled, authorizes(session), let server = selectedServer() else {
                        reply(false)
                        return
                    }
                    let confirmed = await store.confirmsCurrentListener(proof, on: server)
                    reply(!Task.isCancelled && confirmed && authorizes(session))
                }
            }
        }

        func stop() -> [Task<Void, Never>] {
            stopped = true
            let pending = Array(verifications.values)
            pending.forEach { $0.cancel() }
            return pending
        }
    }
}
