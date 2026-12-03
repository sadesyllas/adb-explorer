import Foundation

/// Tracks device snapshots and serializes any server start with monitor shutdown.
@MainActor
public final class ADBDeviceMonitor {
    public enum State: Equatable, Sendable {
        case connecting
        case unavailable
        case devices([ADBDevice])
    }

    public var automaticallyRestartsServer = false {
        didSet {
            if oldValue != automaticallyRestartsServer { retryDelay?.cancel() }
        }
    }

    public var onStateChange: ((State) -> Void)?
    public var onServerStartFailure: ((Error) -> Void)?

    /// Called for a new snapshot, including the first one. A transport error
    /// does not imply that the previous devices disappeared from the server.
    public var onDevicesChanged: (([ADBDevice]) -> Void)?

    private var state: State = .connecting
    private var lastDevices: [ADBDevice]?
    private let host: ADBHostClient
    private let includesDetails: Bool
    private let serverValidation: @MainActor () async throws -> ADBLocalServer?
    private let startServer: @MainActor () async throws -> Void
    private let waitBeforeRetry: @MainActor (Duration) async throws -> Void
    private var watcher: Task<Void, Never>?
    private var retryDelay: Task<Void, Error>?
    private var startRequested = false
    private var isShuttingDown = false
    private var backoff = Duration.seconds(1)

    /// The startup operation must return after cancellation so shutdown can wait for its cleanup.
    public convenience init(
        host: ADBHostClient,
        includingDetails: Bool = false,
        serverValidation: @escaping @MainActor () async throws -> ADBLocalServer? = { nil },
        startServer: @escaping @MainActor () async throws -> Void
    ) {
        self.init(host: host, includingDetails: includingDetails, serverValidation: serverValidation, startServer: startServer,
                  waitBeforeRetry: { try await Task.sleep(for: $0) })
    }

    init(
        host: ADBHostClient,
        includingDetails: Bool = false,
        serverValidation: @escaping @MainActor () async throws -> ADBLocalServer? = { nil },
        startServer: @escaping @MainActor () async throws -> Void,
        waitBeforeRetry: @escaping @MainActor (Duration) async throws -> Void
    ) {
        self.host = host
        includesDetails = includingDetails
        self.serverValidation = serverValidation
        self.startServer = startServer
        self.waitBeforeRetry = waitBeforeRetry
    }

    public func start() {
        guard watcher == nil, !isShuttingDown else { return }
        watcher = Task { await watch() }
    }

    /// Allows one explicit start when no server is listening, regardless of the preference.
    public func requestServerStart() {
        guard state == .unavailable, !isShuttingDown else { return }
        startRequested = true
        retryDelay?.cancel()
    }

    /// Cancels tracking and all future retries synchronously. Wait for the returned task
    /// before requesting server shutdown so an interrupted start has finished cleaning up.
    public func beginShutdown() -> Task<Void, Never>? {
        isShuttingDown = true
        retryDelay?.cancel()
        watcher?.cancel()
        return watcher
    }

    private func watch() async {
        defer { watcher = nil }
        var confirmingStart = false
        while !Task.isCancelled {
            do {
                let server = try await serverValidation()
                if let server, server.port != host.port { throw ADBHostError.unverifiedServer }
                try await host.trackDevices(includingDetails: includesDetails, validating: server?.listener) { [weak self] devices in
                    await self?.received(devices)
                }
            } catch {
                guard !Task.isCancelled else { return }
                publish(.unavailable)
                let shouldStart = !confirmingStart && (automaticallyRestartsServer || startRequested)
                confirmingStart = false
                // A refused connection means the server is absent. A malformed
                // reply or a sluggish server must not trigger a replacement.
                if shouldStart, error as? ADBHostError == .serverNotRunning {
                    startRequested = false
                    do {
                        try Task.checkCancellation()
                        try await startServer()
                        // A successful start can be verified immediately. A
                        // second absent-server result goes through backoff.
                        confirmingStart = true
                        continue
                    } catch {
                        if !Task.isCancelled { onServerStartFailure?(error) }
                    }
                }
            }

            guard !Task.isCancelled else { return }
            let delay = backoff
            backoff = min(backoff * 2, .seconds(30))
            let pending = Task { try await waitBeforeRetry(delay) }
            retryDelay = pending
            _ = await pending.result
            retryDelay = nil
        }
    }

    private func received(_ devices: [ADBDevice]) {
        guard !isShuttingDown else { return }
        backoff = .seconds(1)
        startRequested = false
        if lastDevices != devices {
            lastDevices = devices
            onDevicesChanged?(devices)
        }
        publish(.devices(devices))
    }

    private func publish(_ newState: State) {
        guard newState != state else { return }
        state = newState
        onStateChange?(newState)
    }
}
