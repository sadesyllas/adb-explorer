import ADBKit
import FileProvider
import OSLog

/// Keeps the menu host available to the system's provider for listener checks.
@MainActor
final class FinderListenerVerification {
    private let logger = Logger(subsystem: "org.adbexplorer.ADBExplorer", category: "ListenerVerification")
    private var connection: NSXPCConnection?
    private var setup: Task<Void, Never>?

    func start(on domain: NSFileProviderDomain, selectedServer: @escaping @MainActor () -> ADBLocalServer?,
               didConnect: @escaping @MainActor () -> Void) {
        guard connection == nil, setup == nil, let manager = NSFileProviderManager(for: domain),
              let requirement = ADBListenerVerification.codeRequirement(forProvider: true) else { return }
        let reconnect: @MainActor () -> Void = { [weak self] in
            self?.start(on: domain, selectedServer: selectedServer, didConnect: didConnect)
        }
        setup = Task {
            defer { setup = nil }
            var delay = Duration.seconds(1)
            while !Task.isCancelled {
                do {
                    let name = NSFileProviderServiceName(rawValue: ADBListenerVerification.serviceName)
                    guard let service = try await manager.service(named: name, for: .rootContainer) else {
                        throw ADBHostError.listenerVerificationRequiresApp
                    }
                    let next = try await service.fileProviderConnection()
                    try Task.checkCancellation()
                    next.setCodeSigningRequirement(requirement)
                    next.remoteObjectInterface = NSXPCInterface(with: ADBListenerVerificationProvider.self)
                    next.exportedInterface = NSXPCInterface(with: ADBListenerVerificationHost.self)
                    next.exportedObject = Host(store: try AndroidDevicesLocation.deviceFolderStore(),
                                               selectedServer: selectedServer)
                    let identity = ObjectIdentifier(next)
                    next.invalidationHandler = invalidationHandler(for: identity, reconnect: reconnect)
                    next.interruptionHandler = { [weak next] in next?.invalidate() }
                    connection = next
                    next.resume()
                    try await register(with: next)
                    try Task.checkCancellation()
                    guard connection === next else { throw ADBHostError.listenerVerificationRequiresApp }
                    logger.notice("Connected listener verification to the File Provider")
                    manager.signalErrorResolved(NSFileProviderError(.serverUnreachable)) { _ in }
                    didConnect()
                    return
                } catch {
                    connection?.invalidate()
                    connection = nil
                    guard !Task.isCancelled else { return }
                    logger.error("Could not connect listener verification to the File Provider: \(error.localizedDescription, privacy: .public)")
                    try? await Task.sleep(for: delay)
                    delay = min(delay * 2, .seconds(30))
                }
            }
        }
    }

    func stop() -> Task<Void, Never>? {
        setup?.cancel()
        connection?.invalidate()
        connection = nil
        return setup
    }

    private func invalidationHandler(
        for identity: ObjectIdentifier, reconnect: @escaping @MainActor () -> Void
    ) -> @Sendable () -> Void {
        { [weak self] in
            Task { @MainActor in
                guard let self, let connection = self.connection,
                      ObjectIdentifier(connection) == identity else { return }
                self.connection = nil
                reconnect()
            }
        }
    }

    private func register(with connection: NSXPCConnection) async throws {
        try await withCheckedThrowingContinuation { (reply: CheckedContinuation<Void, Error>) in
            let proxy = connection.remoteObjectProxyWithErrorHandler { reply.resume(throwing: $0) }
            guard let provider = proxy as? ADBListenerVerificationProvider else {
                reply.resume(throwing: ADBHostError.listenerVerificationRequiresApp)
                return
            }
            provider.registerVerificationHost { reply.resume() }
        }
    }

    private final class Host: NSObject, ADBListenerVerificationHost {
        private let store: DeviceFolderStore
        private let selectedServer: @MainActor () -> ADBLocalServer?

        init(store: DeviceFolderStore, selectedServer: @escaping @MainActor () -> ADBLocalServer?) {
            self.store = store
            self.selectedServer = selectedServer
        }

        func verifyListener(_ proof: Data, reply: @escaping (Bool) -> Void) {
            Task {
                guard let server = await selectedServer() else {
                    reply(false)
                    return
                }
                reply(await store.confirmsCurrentListener(proof, on: server))
            }
        }
    }
}
