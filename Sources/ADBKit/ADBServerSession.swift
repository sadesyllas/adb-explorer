import Foundation

/// Owns the one active tracker and the restart settings for the menu app's lifetime.
@MainActor
public final class ADBServerSession {
    public private(set) var port: UInt16?
    public private(set) var restartPorts: Set<UInt16> = []
    public var onStateChange: ((ADBDeviceMonitor.State) -> Void)?
    public var onStartFailure: ((UInt16, Error) -> Void)?

    private let startServer: @MainActor (UInt16) async throws -> Void
    private let verifyServer: (@MainActor (UInt16) async throws -> ADBLocalServer)?
    private var watchTask: Task<Void, Never>?
    private var retiredWatcher: Task<Void, Never>?
    private var monitor: ADBDeviceMonitor?
    private var verifiedListener: ADBLocalServer?
    private var starts: [UInt16: Start] = [:]
    private var suspendedPorts: Set<UInt16> = []
    private var isPaused = false
    private var isShuttingDown = false

    private var canStartWork: Bool { !isPaused && !isShuttingDown }

    public init(
        verifyServer: (@MainActor (UInt16) async throws -> ADBLocalServer)? = nil,
        startServer: @escaping @MainActor (UInt16) async throws -> Void
    ) {
        self.verifyServer = verifyServer
        self.startServer = startServer
    }

    /// Replaces the active tracker after its previous start and retry work is cancelled.
    public func select(_ port: UInt16?) {
        guard !isShuttingDown, self.port != port else { return }
        if let former = self.port, let start = starts[former], start.isRecovery {
            start.task.cancel()
        }
        retireTracker()
        self.port = port
        watchSelected()
    }

    public func setAutomaticRestart(_ enabled: Bool, for port: UInt16) {
        guard !isShuttingDown, !suspendedPorts.contains(port) else { return }
        if enabled { restartPorts.insert(port) } else { restartPorts.remove(port) }
        if self.port == port {
            monitor?.automaticallyRestartsServer = enabled
            if !enabled, let start = starts[port], start.isRecovery { start.task.cancel() }
        }
    }

    /// With no active or available server the restart control establishes the default port.
    public func initialRestartPort(hasAvailableServer: Bool) -> UInt16? {
        guard port == nil, !hasAvailableServer, !isShuttingDown else { return nil }
        return ADBHostClient.defaultPort
    }

    public func currentServer(on port: UInt16) -> ADBLocalServer? {
        guard canStartWork, let verifiedListener, verifiedListener.port == port,
              verifiedListener.listener.isCurrent() else { return nil }
        return verifiedListener
    }

    /// An inventory refresh can withdraw verification even before the
    /// tracking stream breaks, for example when it discovers a forward.
    public func revalidateSelection(against servers: [ADBLocalServer]) {
        guard let verifiedListener, !servers.contains(verifiedListener) else { return }
        retireTracker()
        watchSelected()
    }

    /// Queues a single explicit start, independently of selection or recovery.
    /// An override runs only when this request owns the start for the port.
    @discardableResult
    public func start(_ port: UInt16, operation: (@MainActor () async throws -> Void)? = nil) -> Task<Void, Error>? {
        guard canStartWork, !suspendedPorts.contains(port) else { return nil }
        return startTask(for: port, isRecovery: false, operation: operation)
    }

    /// Disables and drains startup before a caller stops this endpoint. Call
    /// `finishStopping` after the stop attempt to restore passive tracking.
    public func beginStopping(_ port: UInt16) -> Task<Void, Never> {
        suspendedPorts.insert(port)
        restartPorts.remove(port)
        let start = starts[port]?.task
        start?.cancel()
        if self.port == port { retireTracker() }
        let watcher = retiredWatcher
        return Task {
            _ = await start?.result
            await watcher?.value
        }
    }

    public func finishStopping(_ port: UInt16) {
        guard suspendedPorts.remove(port) != nil, self.port == port else { return }
        watchSelected()
    }

    /// Cancels live work without waiting for cleanup or discarding selection and restart preferences.
    public func pause() {
        guard !isPaused else { return }
        isPaused = true
        retireTracker()
        starts.values.forEach { $0.task.cancel() }
    }

    public func resume() {
        guard isPaused, !isShuttingDown else { return }
        isPaused = false
        watchSelected()
    }

    /// Stops scheduling new work synchronously and returns the outstanding cleanup.
    public func beginShutdown() -> Task<Void, Never> {
        pause()
        isShuttingDown = true
        restartPorts.removeAll()
        let watcher = retiredWatcher
        let tasks = starts.values.map(\.task)
        return Task {
            await watcher?.value
            for task in tasks { _ = await task.result }
        }
    }

    private func retireTracker() {
        watchTask?.cancel()
        watchTask = nil
        if let watcher = monitor?.beginShutdown() {
            retiredWatcher = watcher
        }
        monitor = nil
        verifiedListener = nil
    }

    private func watchSelected() {
        guard canStartWork, let port, !suspendedPorts.contains(port) else { return }
        let retiredWatcher = self.retiredWatcher
        onStateChange?(.connecting)
        watchTask = Task { [weak self] in
            await retiredWatcher?.value
            guard !Task.isCancelled, let self else { return }
            let monitor = ADBDeviceMonitor(host: ADBHostClient(port: port), includingDetails: true,
                                           serverValidation: { [weak self] in
                guard let self else { throw CancellationError() }
                let server = try await self.verifyServer?(port)
                try Task.checkCancellation()
                self.verifiedListener = server
                return server
            }) { [weak self] in
                guard let self, self.canStartWork, self.port == port, self.restartPorts.contains(port),
                      !self.suspendedPorts.contains(port) else { throw CancellationError() }
                try await self.startTask(for: port, isRecovery: true).value
                try Task.checkCancellation()
            }
            monitor.automaticallyRestartsServer = self.restartPorts.contains(port)
            monitor.onStateChange = { [weak self] state in
                if state == .unavailable { self?.verifiedListener = nil }
                self?.onStateChange?(state)
            }
            self.monitor = monitor
            monitor.start()
        }
    }

    private func startTask(for port: UInt16, isRecovery: Bool,
                           operation: (@MainActor () async throws -> Void)? = nil) -> Task<Void, Error> {
        let previous = starts[port]?.task
        if let previous, !previous.isCancelled { return previous }
        let id = UUID()
        let task = Task { [weak self] in
            guard let self else { throw CancellationError() }
            defer { if self.starts[port]?.id == id { self.starts.removeValue(forKey: port) } }
            // A new start on this port must wait for the cancelled client to finish cleanup.
            _ = await previous?.result
            do {
                try Task.checkCancellation()
                if let operation {
                    try await operation()
                } else {
                    try await self.startServer(port)
                }
                try Task.checkCancellation()
            } catch {
                if !Task.isCancelled { self.onStartFailure?(port, error) }
                throw error
            }
        }
        starts[port] = Start(id: id, task: task, isRecovery: isRecovery)
        return task
    }

    private struct Start {
        let id: UUID
        let task: Task<Void, Error>
        let isRecovery: Bool
    }
}
