import Foundation

/// Publishes the latest confirmed ADB snapshot to the shared store. Retries a
/// failed commit independently of the tracker and signals changes only after a
/// visible snapshot is durable.
@MainActor
public final class DeviceFolderPublisher {
    private let openStore: () throws -> DeviceFolderStore
    private let didCommit: () -> Void
    private let didFail: (Error) -> Void
    private let port: UInt16
    private let selectionID: UUID?
    private let markerHost: ADBHostClient?
    private let devicesAtFormerPort: @MainActor (UInt16) async throws -> [ADBDevice]
    private let verifiedServer: (@MainActor () -> ADBLocalServer?)?
    private var trackingSession = UUID()
    private var pending: PendingSnapshot?
    private var retryTask: Task<Void, Never>?
    private var stopped = false
    private var needsReconnectSignal = false
    private var confirmedSession: UUID?
    private var markerRefreshRequested = false
    private var markerTask: Task<Void, Never>?
    private var lastDevices: [ADBDevice]?
    private var handoffCollisions: Set<String> = []

    public init(
        openStore: @escaping () throws -> DeviceFolderStore,
        port: UInt16 = ADBHostClient.defaultPort,
        selectionID: UUID? = nil,
        markerHost: ADBHostClient? = nil,
        devicesAtFormerPort: @escaping @MainActor (UInt16) async throws -> [ADBDevice] = {
            try await ADBHostClient(port: $0).devices(includingDetails: true)
        },
        verifiedServer: (@MainActor () -> ADBLocalServer?)? = nil,
        didCommit: @escaping () -> Void,
        didFail: @escaping (Error) -> Void
    ) {
        self.openStore = openStore
        self.port = port
        self.selectionID = selectionID
        precondition(markerHost == nil || markerHost?.port == port)
        self.markerHost = markerHost
        self.devicesAtFormerPort = devicesAtFormerPort
        self.verifiedServer = verifiedServer
        self.didCommit = didCommit
        self.didFail = didFail
    }

    public func receive(_ state: ADBDeviceMonitor.State) {
        guard !stopped else { return }
        switch state {
        case .connecting:
            suspendSelectedEndpoint()
        case .unavailable:
            // Keep any last confirmed snapshot. Future transport IDs belong
            // to a different tracking session when the socket reconnects.
            trackingSession = UUID()
            needsReconnectSignal = true
            confirmedSession = nil
            lastDevices = nil
            if selectionID != nil { pending = nil }
            suspendSelectedEndpoint()
        case .devices(let devices):
            lastDevices = devices
            let collisions = DeviceFolderState.usbSerialCollisions(in: devices)
            let snapshot = PendingSnapshot(devices: devices, session: trackingSession,
                                           collisions: (pending?.collisions ?? []).union(collisions))
            pending = snapshot
            if retryTask == nil, selectionID != nil || !commitPending(snapshot) {
                retryTask = Task { [weak self] in await self?.retryPending() }
            }
        }
    }

    /// A user refresh can retry a former-port check without waiting for a topology event.
    public func refreshDeviceIdentities() {
        if selectionID != nil, let lastDevices { receive(.devices(lastDevices)) }
        refreshTransportProofs()
    }

    private func suspendSelectedEndpoint() {
        guard let selectionID else { return }
        do {
            let store = try openStore()
            var state = try store.load()
            if state.suspendSelection(selectionID) { try store.save(state) }
        } catch { didFail(error) }
    }

    /// Cancels pending publication at host shutdown. A relaunch reconciles the
    /// first confirmed snapshot against the state that is already on disk.
    @discardableResult
    public func stop() -> [Task<Void, Never>] {
        stopped = true
        pending = nil
        retryTask?.cancel()
        markerTask?.cancel()
        return [retryTask, markerTask].compactMap { $0 }
    }

    /// Rechecks session-scoped folders independently of topology publication.
    /// A missing marker can give the current transport a fresh Finder ID.
    public func refreshTransportProofs() {
        guard let markerHost, !stopped, confirmedSession != nil else { return }
        markerRefreshRequested = true
        guard markerTask == nil else { return }
        markerTask = Task { [weak self] in await self?.refreshMarkers(using: markerHost) }
    }

    private func commitPending(_ snapshot: PendingSnapshot, handoff: USBHandoff = USBHandoff()) -> Bool {
        let listener = verifiedServer?()?.listener
        guard verifiedServer == nil || (listener?.port == port && listener?.identity != nil) else {
            pending = nil
            lastDevices = nil
            suspendSelectedEndpoint()
            return true
        }
        do {
            let store = try openStore()
            let previous = try store.load()
            guard previous.serverSelection?.id == selectionID,
                  selectionID == nil || previous.serverSelection?.port == port else { return true }
            var updated = previous
            updated.rememberLegacyUSBOrigins()
            updated.setServerPort(port)
            updated.listenerIdentity = listener?.identity
            updated.reconcile(snapshot.devices, trackingSession: snapshot.session,
                              recording: snapshot.collisions.union(handoffCollisions), movedUSB: handoff.moved)
            updated.completeHandoff()
            if updated != previous { try store.save(updated) }
            pending = nil
            handoffCollisions.removeAll()
            let reconnected = snapshot.session == trackingSession && needsReconnectSignal
            if snapshot.session == trackingSession { confirmedSession = snapshot.session }
            if updated.current != previous.current || updated.selectedPort != previous.selectedPort || reconnected {
                didCommit()
            }
            if reconnected { needsReconnectSignal = false }
            refreshTransportProofs()
            return true
        } catch {
            didFail(error)
            return false
        }
    }

    private func refreshMarkers(using host: ADBHostClient) async {
        defer { markerTask = nil }
        while markerRefreshRequested, !Task.isCancelled, let session = confirmedSession {
            markerRefreshRequested = false
            do {
                try await refreshMarkers(using: host, session: session)
            } catch {
                if !Task.isCancelled { didFail(error) }
            }
        }
    }

    private func refreshMarkers(using host: ADBHostClient, session: UUID) async throws {
        let store = try openStore()
        let initial = try store.load()
        let reservations = initial.pendingAndPublishedMarkers
        guard !initial.sessionTargets.isEmpty || !reservations.isEmpty else { return }
        let records = try await host.forwardRecords()
        let valid = initial.sessionTargets.compactMap(\.marker).filter {
            $0.port == host.port && $0.isPresent(in: records)
        }
        for marker in reservations where !valid.contains(marker) {
            try requireCurrent(session)
            do {
                try await ADBHostClient(port: marker.port).retire(marker)
            } catch ADBHostError.serverNotRunning {
                // A stopped server cannot retain a forward.
            } catch {
                if !Task.isCancelled { didFail(error) }
                continue
            }
            try requireCurrent(session)
            var current = try store.load()
            current.releaseMarker(marker)
            try store.save(current)
        }

        // Any unresolved install on this server must be accounted for before
        // adding another. Repeated failed replies or relaunches cannot leak
        // new marker entries while an old reservation is still uncertain.
        if try store.load().pendingAndPublishedMarkers.contains(where: { $0.port == host.port && !valid.contains($0) }) {
            return
        }
        for target in initial.sessionTargets where target.marker.map({ !valid.contains($0) }) ?? true {
            try requireCurrent(session)
            var current = try store.load()
            guard current.sessionTargets.contains(target),
                  !current.pendingAndPublishedMarkers.contains(where: {
                      $0.port == host.port && $0.transportID == target.transportID
                  }) else { continue }
            let marker = ADBTransportMarker(port: host.port, transportID: target.transportID, serial: target.serial)
            try marker.makePrivateDirectory()
            current.reserveMarker(marker)
            do {
                try store.save(current)
            } catch {
                try? marker.removeLocalPath()
                throw error
            }
            do {
                try await host.install(marker)
                try requireCurrent(session)
                current = try store.load()
                if current.publishMarker(marker, for: target) {
                    try store.save(current)
                    didCommit()
                }
            } catch {
                // A missing reply does not prove the install failed. Keep the
                // reservation for exact cleanup before issuing another marker.
                if !Task.isCancelled { didFail(error) }
                return
            }
        }
    }

    private func requireCurrent(_ session: UUID) throws {
        try Task.checkCancellation()
        guard confirmedSession == session, verifiedServer == nil || verifiedServer?()?.port == port else { throw CancellationError() }
    }

    private func retryPending() async {
        defer { retryTask = nil }
        var delay = Duration.seconds(1)
        var retrying = selectionID == nil
        while !Task.isCancelled {
            if retrying {
                do { try await Task.sleep(for: delay) } catch { return }
                delay = min(delay * 2, .seconds(30))
            }
            do {
                guard let snapshot = pending else { return }
                let handoff = try await inspectFormerPorts(for: snapshot)
                guard !Task.isCancelled else { return }
                handoffCollisions.formUnion(handoff.overlap)
                // A proof belongs to the exact snapshot read before suspension.
                guard pending?.id == snapshot.id else { continue }
                if commitPending(snapshot, handoff: handoff) { return }
            } catch {
                if !Task.isCancelled { didFail(error) }
            }
            retrying = true
        }
    }

    private func inspectFormerPorts(for snapshot: PendingSnapshot) async throws -> USBHandoff {
        guard selectionID != nil else { return USBHandoff() }
        var state = try openStore().load()
        guard state.serverSelection?.id == selectionID else { return USBHandoff() }
        state.rememberLegacyUSBOrigins()
        var handoff = USBHandoff()
        for (formerPort, serials) in state.usbOrigins(for: snapshot.devices, at: port) {
            do {
                let devices = try await devicesAtFormerPort(formerPort)
                let stillPresent = DeviceFolderState.usbSerials(in: devices)
                handoff.overlap.formUnion(serials.intersection(stillPresent))
                handoff.moved.formUnion(serials.subtracting(stillPresent))
            } catch ADBHostError.serverNotRunning {
                handoff.moved.formUnion(serials)
            } catch {
                try Task.checkCancellation()
                // Keep the earlier assignment bound there until the source can be checked.
            }
            guard pending?.id == snapshot.id else { break }
        }
        return handoff
    }

    private struct PendingSnapshot {
        let id = UUID()
        let devices: [ADBDevice]
        let session: UUID
        let collisions: Set<String>
    }

    private struct USBHandoff {
        var moved: Set<String> = []
        var overlap: Set<String> = []
    }
}
