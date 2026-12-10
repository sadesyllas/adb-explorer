import Foundation

/// Finds candidates among observable TCP listeners. Forward evidence belongs
/// to the original listener instance and survives a temporarily failed probe.
public actor ADBLocalServerDiscovery {
    private let allowedPorts: Set<UInt16>?
    private var revision: UInt64 = 0
    private var evidence: [ADBLocalListener: Evidence] = [:]

    /// A restricted inventory can be used to exercise controls on disposable servers.
    public init(allowedPorts: Set<UInt16>? = nil) {
        self.allowedPorts = allowedPorts
    }

    public func servers(knownPorts: Set<UInt16>) async -> [ADBLocalServer] {
        await scan(knownPorts: knownPorts).servers
    }

    /// Manual and saved choices use the same verification as the candidate
    /// list. Only a genuinely refused connection permits automatic startup.
    public func selectedServer(port: UInt16, knownPorts: Set<UInt16>) async throws -> ADBLocalServer {
        guard allowedPorts?.contains(port) ?? true else { throw ADBHostError.unverifiedServer }
        let result = await scan(knownPorts: knownPorts.union([port]))
        try Task.checkCancellation()
        if let server = result.servers.first(where: { $0.port == port }) { return server }
        guard !result.listeningPorts.contains(port) else { throw ADBHostError.unverifiedServer }
        try await ADBHostClient(port: port).requireRefusedConnection()
    }

    /// Revalidates the displayed list without substituting new listeners on reused ports.
    public func stopTargets(in shown: [ADBLocalServer], knownPorts: Set<UInt16>) async -> [ADBLocalServer] {
        guard !shown.isEmpty else { return [] }
        let current = await servers(knownPorts: knownPorts.union(shown.map(\.port)))
        return shown.filter(current.contains)
    }

    private func scan(knownPorts: Set<UInt16>) async -> Inventory {
        let empty = Inventory(servers: [], listeningPorts: [])
        guard !Task.isCancelled else { return empty }
        revision &+= 1
        let observation = revision
        let allowedPorts = self.allowedPorts
        let snapshot = Task.detached(priority: .utility) { ADBLocalListener.inventory() }
        let inventory = await withTaskCancellationHandler {
            await snapshot.value
        } onCancel: {
            snapshot.cancel()
        }
        guard !Task.isCancelled else { return empty }
        let byPort = Dictionary(grouping: inventory, by: \.port)
        let listeners = byPort.values.compactMap { sockets -> ADBLocalListener? in
            guard sockets.count == 1, let listener = sockets.first,
                  allowedPorts?.contains(listener.port) ?? true,
                  listener.isADBProcess || knownPorts.contains(listener.port) else { return nil }
            return listener
        }
        let owners = Dictionary(grouping: listeners, by: \.owner)
        var launches: [ADBLocalListener.Owner: ADBServerLaunch] = [:]
        for (owner, sockets) in owners {
            guard !Task.isCancelled else { return empty }
            launches[owner] = ADBServerLaunch.read(owner: owner, namedADB: sockets[0].isADBProcess)
        }
        let localGroups = Dictionary(grouping: inventory, by: \.owner)
        let candidates = Set(listeners)
        let query = inventory.filter { listener in
            guard allowedPorts?.contains(listener.port) ?? true, byPort[listener.port]?.count == 1 else { return false }
            switch launches[listener.owner] {
            case .tcp(let port): return port == listener.port && candidates.contains(listener)
            case .otherProcess: return true
            default: return false
            }
        }
        let probes = await withTaskGroup(of: Probe.self) { group in
            for listener in query {
                if !group.addTaskUnlessCancelled(operation: { await Self.probe(listener) }) { break }
            }
            return await group.reduce(into: [Probe]()) { $0.append($1) }
        }
        let listeningPorts = Set(byPort.keys)
        guard !Task.isCancelled else { return Inventory(servers: [], listeningPorts: listeningPorts) }

        evidence = evidence.filter { $0.key.isCurrent() }
        for probe in probes where probe.listener.isCurrent() {
            if let previous = evidence[probe.listener], previous.revision > observation { continue }
            let previous = evidence[probe.listener]
            evidence[probe.listener] = Evidence(
                revision: observation,
                speaksADB: probe.speaksADB || previous?.speaksADB == true,
                forwardPorts: probe.forwardPorts ?? previous?.forwardPorts ?? [],
                hasCurrentTable: probe.forwardPorts != nil,
                inconclusive: probe.inconclusive
            )
        }

        var verified: [ADBLocalServer] = []
        for (owner, sockets) in Dictionary(grouping: query, by: \.owner) {
            let current = sockets.filter { (evidence[$0]?.revision ?? 0) >= observation && $0.isCurrent() }
            guard current.count == sockets.count else { continue }
            if case .tcp = launches[owner] {
                // A local kernel owner and the daemon's exact configured socket
                // anchor this table. Never ask a forwarded backend to identify it.
                verified += current.filter { evidence[$0]?.hasCurrentTable == true }.map { ADBLocalServer(port: $0.port, listener: $0) }
                continue
            }
            guard current.count == localGroups[owner]?.count else { continue }
            // Opaque/manual peers lack a launch declaration. A sibling with
            // missing evidence can be the origin. No other peer's reply can
            // dismiss it by reporting a coincident port on a different host.
            guard !current.contains(where: {
                guard let proof = evidence[$0] else { return true }
                return !proof.hasCurrentTable && (proof.speaksADB || proof.inconclusive)
            }) else { continue }
            let excluded = current.reduce(into: Set<UInt16>()) { ports, listener in
                if let proof = evidence[listener] { ports.formUnion(proof.forwardPorts) }
            }
            for listener in current where candidates.contains(listener) && evidence[listener]?.hasCurrentTable == true && !excluded.contains(listener.port) {
                verified.append(ADBLocalServer(port: listener.port, listener: listener))
            }
        }
        return Inventory(servers: verified.sorted { $0.port < $1.port }, listeningPorts: listeningPorts)
    }

    private static func probe(_ listener: ADBLocalListener) async -> Probe {
        let client = ADBHostClient(port: listener.port)
        do {
            _ = try await client.protocolVersion(timeout: .milliseconds(750), validating: listener)
        } catch {
            return Probe(listener: listener, speaksADB: false, forwardPorts: nil,
                         inconclusive: error as? ADBHostError != .invalidReply)
        }
        let data = try? await client.hostPayload("host:list-forward", timeout: .milliseconds(750), validating: listener)
        return Probe(listener: listener, speaksADB: true, forwardPorts: data.map(tcpForwardPorts), inconclusive: data == nil)
    }

    private static func tcpForwardPorts(in forwards: Data) -> Set<UInt16> {
        Set(String(decoding: forwards, as: UTF8.self).split(separator: "\n").compactMap { row in
            // Serial numbers can contain spaces. Read the local TCP source
            // from the suffix rather than splitting at the first space.
            let fields = row.split(separator: " ")
            guard fields.count >= 3 else { return nil }
            let source = fields[fields.count - 2]
            guard source.hasPrefix("tcp:") else { return nil }
            return UInt16(source.dropFirst("tcp:".count))
        })
    }

    private struct Probe: Sendable {
        let listener: ADBLocalListener
        let speaksADB: Bool
        let forwardPorts: Set<UInt16>?
        let inconclusive: Bool
    }

    private struct Evidence {
        let revision: UInt64
        let speaksADB: Bool
        let forwardPorts: Set<UInt16>
        let hasCurrentTable: Bool
        let inconclusive: Bool
    }

    private struct Inventory {
        let servers: [ADBLocalServer]
        let listeningPorts: Set<UInt16>
    }
}
