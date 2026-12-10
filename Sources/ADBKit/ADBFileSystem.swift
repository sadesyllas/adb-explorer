import Foundation

/// Filesystem operations bound to a transport checked against a live device
/// listing. A new socket selects that exact ADB transport for each operation.
public struct ADBFileSystem: Sendable {
    typealias DeviceTransport = DeviceFolderState.DeviceTransport
    let host: ADBHostClient
    let endpoint: DeviceFolderState.Endpoint
    let resolveTransport: @Sendable (Bool) async throws -> DeviceTransport

    /// Binds filesystem paths to the Finder device ID persisted by discovery.
    /// A retired device ID or a changed server port rejects the operation.
    public init(deviceID: UUID, store: DeviceFolderStore) throws {
        try self.init(deviceID: deviceID, store: store, endpoint: store.load().endpoint)
    }

    init(deviceID: UUID, store: DeviceFolderStore, endpoint: DeviceFolderState.Endpoint) throws {
        try endpoint.check(store.load())
        guard let listener = endpoint.listener, endpoint.port == listener.port else { throw ADBFileError.deviceUnavailable }
        let host = ADBHostClient(listener: listener, confirmListener: store.confirmListener,
                                 authorization: try store.workAuthorization())
        self.host = host
        self.endpoint = endpoint
        resolveTransport = { checkMarker in
            try endpoint.check(store.load())
            let devices = try await host.devices(includingDetails: true)
            let state = try store.load()
            try endpoint.check(state)
            let transport = try state.authorizedTransport(for: deviceID, in: devices)
            if checkMarker, let marker = transport.marker {
                guard try await marker.isPresent(in: host.forwardRecords()) else {
                    throw ADBFileError.deviceIdentityUnconfirmed
                }
                let current = try store.load()
                try endpoint.check(current)
                guard try current.authorizedTransport(for: deviceID, in: devices) == transport else {
                    throw ADBFileError.deviceUnavailable
                }
            }
            return transport
        }
    }

    init(host: ADBHostClient, transportID: UInt64) {
        self.host = host
        endpoint = .init(port: host.port, selection: nil)
        resolveTransport = { _ in DeviceTransport(id: transportID, marker: nil) }
    }

    /// Looks up metadata without following the final component or traversing a
    /// known symbolic-link ancestor.
    public func stat(_ path: AndroidPath) async throws -> ADBFileMetadata {
        let transport = try await resolveTransport(false)
        return try await withSync(on: transport) { sync in
            try await sync.checkAncestors(of: path)
            return try await sync.stat(path)
        }
    }

    /// Returns exactly one level. Per-entry metadata failures do not invalidate
    /// sibling entries. Some adbd versions return DONE for a failed opendir().
    public func list(_ path: AndroidPath) async throws -> [ADBDirectoryEntry] {
        try await directoryContents(at: path).entries
    }

    func directoryContents(at path: AndroidPath) async throws -> (metadata: ADBFileMetadata, entries: [ADBDirectoryEntry]) {
        let listing = try await inspect(path, mode: .children).requiringAccess()
        return (listing.metadata, listing.entries)
    }

    /// Proves this directory can be listed, including an empty directory. Stops
    /// as soon as the daemon proves it opened the directory.
    public func checkListable(_ path: AndroidPath) async throws -> ADBFileMetadata {
        try await inspect(path, mode: .directoryProbe).requiringAccess().metadata
    }

    /// Stats the current item without following links. If it is a directory,
    /// also verifies that this identity can enumerate it before returning it.
    public func visibleMetadata(for path: AndroidPath) async throws -> ADBFileMetadata {
        try await inspect(path, mode: .itemLookup).requiringAccess().metadata
    }

    enum InspectionMode { case children, directoryProbe, itemLookup }

    /// A denied listing can follow a successful stat. Keep that identity for
    /// the provider while ordinary callers continue receiving a permission error.
    struct Inspection {
        let metadata: ADBFileMetadata
        var entries: [ADBDirectoryEntry] = []
        var listDenied = false

        func requiringAccess() throws -> Self {
            guard !listDenied else { throw ADBFileError.noPermission }
            return self
        }
    }

    func inspect(_ path: AndroidPath, mode: InspectionMode) async throws -> Inspection {
        let transport = try await resolveTransport(false)
        let (inspection, needsEmptyProbe) = try await withSync(on: transport) { sync in
            try await sync.checkAncestors(of: path)
            let metadata = try await sync.stat(path)
            guard metadata.kind == .directory else {
                guard mode == .itemLookup else { throw ADBFileError.notDirectory }
                return (Inspection(metadata: metadata), false)
            }
            do {
                let contents = try await sync.list(path, probing: mode != .children)
                return (Inspection(metadata: metadata, entries: contents.entries), !contents.sawEntry)
            } catch ADBFileError.noPermission {
                return (Inspection(metadata: metadata, listDenied: true), false)
            }
        }
        if needsEmptyProbe {
            do {
                try await checkEmptyListing(path, on: transport)
            } catch ADBFileError.noPermission {
                return Inspection(metadata: inspection.metadata, listDenied: true)
            }
        }
        return inspection
    }

    /// Reads the Android service's mounted volume inventory on this transport.
    /// Listing each candidate separately establishes actual filesystem access.
    public func storageVolumes() async throws -> [ADBStorageVolume] {
        let transport = try await resolveTransport(false)
        let shellV2 = try await features(on: transport).contains("shell_v2")
        return try await host.initialReply {
            try await host.withConnection { socket in
                try await select(transport, on: socket)
                let command = ADBStorageVolume.inventoryCommand
                let limit = 256 * 1024
                if shellV2 {
                    try await socket.request(Data(("shell,v2,raw:" + command).utf8), newConnection: false)
                    return try ADBStorageVolume.parse(try await socket.readShellOutput(limit: limit))
                }
                // Legacy shells close the stream both on success and on a
                // disconnect. Only the success branch emits the terminal NUL.
                let service = "shell:" + command + #" && printf '\000'"#
                try await socket.request(Data(service.utf8), newConnection: false)
                var output = try await socket.readUntilEOF(limit: limit)
                guard output.popLast() == 0, !output.contains(0) else { throw ADBFileError.storageInventoryUnavailable }
                return try ADBStorageVolume.parse(output)
            }
        }
    }

    /// Streams a regular file to an empty, exclusively owned local file. The
    /// caller owns its handle and must discard any output after an error. A
    /// non-nil version must match before reading. Successful reads require DONE
    /// and matching metadata before and after the stream. ADB exposes timestamps
    /// at second resolution.
    /// Pass `allowNominalSize` only for a source whose stat size is advisory.
    /// Framing and completion checks still apply and progress has no byte total.
    public func receive(
        _ path: AndroidPath, to file: FileHandle,
        version: Data? = nil,
        allowNominalSize: Bool = false,
        progress: @escaping @Sendable (UInt64, UInt64?) -> Void = { _, _ in }
    ) async throws -> ADBFileMetadata {
        try await receive(path, to: file, version: version, observedMetadata: nil,
                          allowNominalSize: allowNominalSize, progress: progress)
    }

    func receive(
        _ path: AndroidPath, to file: FileHandle, version: Data?, observedMetadata: ADBFileMetadata?,
        allowNominalSize: Bool = false, maximumBytes: UInt64? = nil,
        progress: @escaping @Sendable (UInt64, UInt64?) -> Void
    ) async throws -> ADBFileMetadata {
        let transport = try await resolveTransport(false)
        return try await withSync(on: transport, streaming: true) { sync in
            let initial = try await host.initialReply(on: sync.socket, timeout: .seconds(30)) {
                try await sync.checkAncestors(of: path)
                return try await sync.stat(path)
            }
            guard initial.kind == .regularFile else { throw ADBFileError.notRegularFile }
            let matchesObservation = observedMetadata.map(initial.agreesWithObservation) ?? true
            if let version {
                guard initial.contentVersion == version, matchesObservation else { throw ADBFileError.contentsChanged }
            }
            var length = initial.receiveLength
            if allowNominalSize {
                length = .unknown
            } else if let size = observedMetadata?.size, matchesObservation {
                length = .exact(size)
            }
            try await sync.receive(path, to: file, length: length, maximumBytes: maximumBytes, progress: progress)
            let final = try await host.initialReply(on: sync.socket, timeout: .seconds(30)) {
                try await sync.checkAncestors(of: path)
                return try await sync.stat(path)
            }
            guard initial == final else { throw ADBFileError.contentsChanged }
            try Task.checkCancellation()
            return final
        }
    }

    func features(on transport: DeviceTransport) async throws -> Set<Substring> {
        // Keep the socket inside the timed task so cancellation interrupts
        // both the status reply and the following feature payload.
        try await host.initialReply {
            try await host.withConnection { socket in
                try await socket.request("host-transport-id:\(transport.id):features")
                return Set(String(decoding: try await socket.readPayload(), as: UTF8.self).split(separator: ","))
            }
        }
    }

    func withSync<Result: Sendable>(
        on transport: DeviceTransport,
        streaming: Bool = false,
        _ operation: @escaping @Sendable (ADBSyncConnection) async throws -> Result
    ) async throws -> Result {
        let features = try await features(on: transport)
        return try await host.withConnection { socket in
            let openSync: @Sendable () async throws -> ADBSyncConnection = {
                try await select(transport, on: socket)
                try await socket.request(Data("sync:".utf8), newConnection: false)
                return ADBSyncConnection(socket: socket, features: features)
            }
            if streaming {
                // A transfer may legitimately exceed a metadata request's deadline.
                let sync = try await host.initialReply(on: socket, timeout: .seconds(30), openSync)
                return try await operation(sync)
            }
            return try await host.initialReply(on: socket, timeout: .seconds(30)) {
                try await operation(openSync())
            }
        }
    }

    func select(_ transport: DeviceTransport, on socket: ADBHostConnection) async throws {
        try await socket.request("host:transport-id:\(transport.id)")
        // ADB pins the selected transport to this socket. Recheck identity
        // after pinning so an ID reused before selection cannot direct path
        // I/O to the replacement. After selection, disconnect closes the socket.
        guard try await resolveTransport(true) == transport else { throw ADBFileError.deviceUnavailable }
    }

    private func checkEmptyListing(_ path: AndroidPath, on transport: DeviceTransport) async throws {
        // Legacy and current LIST responses can both hide an opendir error.
        // A fixed shell probe emits one byte according to ls's exit status.
        // Quoting raw bytes preserves the exact path even on legacy devices.
        let command = Data("shell:if ls -a -- ".utf8) + path.bytes.shellQuoted
            + Data(" >/dev/null 2>&1; then printf R; else printf D; fi".utf8)
        try await host.initialReply {
            try await host.withConnection { socket in
                try await select(transport, on: socket)
                try await socket.request(command, newConnection: false)
                switch try await socket.readExactly(1).first {
                case 82: return
                case 68: throw ADBFileError.noPermission
                default: throw ADBHostError.invalidReply
                }
            }
        }
    }
}

struct ADBSyncConnection: Sendable {
    let socket: ADBHostConnection
    let features: Set<Substring>

    private var modernStat: Bool { features.contains("stat_v2") }
    private var modernList: Bool { features.contains("ls_v2") }

    @discardableResult
    func checkAncestors(of path: AndroidPath) async throws -> ADBFileMetadata? {
        var ancestor = AndroidPath.root
        var parent: ADBFileMetadata?
        for name in path.components.dropLast() {
            ancestor = try ancestor.appending(name)
            let metadata = try await stat(ancestor)
            guard metadata.kind == .directory else { throw ADBFileError.notDirectory }
            parent = metadata
        }
        return parent
    }

    func stat(_ path: AndroidPath) async throws -> ADBFileMetadata {
        let modern = modernStat
        let verb = modern ? "LST2" : "STAT"
        try await send(verb, path: path)
        let packet = try await readPacket(expected: verb, bodyLength: modern ? 68 : 12)
        if modern {
            let error = packet.u32(at: 0)
            guard error == 0 else { throw Self.fileError(error) }
        }
        let metadata = decodeMetadata(packet, modern: modern)
        guard metadata.kind != .unknown else { throw ADBFileError.metadataUnavailable }
        return metadata
    }

    func list(_ path: AndroidPath, probing: Bool) async throws -> (entries: [ADBDirectoryEntry], sawEntry: Bool) {
        let modern = modernList
        try await send(modern ? "LIS2" : "LIST", path: path)
        let bodyLength = modern ? 72 : 16
        var entries: [ADBDirectoryEntry] = []
        var names: Set<Data> = []
        var sawEntry = false
        while true {
            try Task.checkCancellation()
            let id = try await readID()
            if id == "DONE" {
                _ = try await socket.readExactly(bodyLength)
                return (entries, sawEntry)
            }
            let packet = try await readPacket(id: id, expected: modern ? "DNT2" : "DENT", bodyLength: bodyLength)
            let length = packet.u32(at: bodyLength - 4)
            guard (1...1024).contains(length) else { throw ADBHostError.invalidReply }
            let name = try await socket.readExactly(Int(length))
            if probing { return ([], true) }
            if name == Data([46]) || name == Data([46, 46]) {
                sawEntry = true
                continue
            }
            _ = try path.appending(name)
            guard names.insert(name).inserted else { throw ADBHostError.invalidReply }
            sawEntry = true
            let error = modern ? packet.u32(at: 0) : 0
            if error == 2 { continue } // The entry vanished between readdir and lstat.
            let metadata = error == 0 ? decodeMetadata(packet, modern: modern) : .unavailable
            entries.append(ADBDirectoryEntry(name: name, metadata: metadata))
        }
    }

    func receive(
        _ path: AndroidPath, to file: FileHandle, length: ADBReceiveLength, maximumBytes: UInt64?,
        progress: @Sendable (UInt64, UInt64?) -> Void
    ) async throws {
        try Task.checkCancellation()
        let expectedSize = length.exactSize
        if let maximumBytes, let expectedSize, expectedSize > maximumBytes {
            throw ADBFileError.receiveLimitExceeded
        }
        try await send("RECV", path: path)
        var received: UInt64 = 0
        progress(received, expectedSize)
        while true {
            try Task.checkCancellation()
            let id = try await readID()
            if id == "FAIL" { throw try await readFailure() }
            let packetSize = try await socket.readExactly(4).u32(at: 0)
            if id == "DONE", packetSize == 0 {
                guard length.matches(received) else { throw ADBFileError.contentsChanged }
                return
            }
            guard id == "DATA", (1...65_536).contains(packetSize) else { throw ADBHostError.invalidReply }
            received += UInt64(packetSize)
            guard expectedSize.map({ received <= $0 }) ?? true else { throw ADBFileError.contentsChanged }
            if let maximumBytes, received > maximumBytes { throw ADBFileError.receiveLimitExceeded }
            let bytes = try await socket.readExactly(Int(packetSize))
            try Task.checkCancellation()
            try file.write(contentsOf: bytes)
            progress(received, expectedSize)
        }
    }

    private func send(_ verb: String, path: AndroidPath) async throws {
        try await send(verb, bytes: path.bytes)
    }

    func send(_ verb: String, bytes: Data) async throws {
        guard bytes.count <= 1024 else { throw ADBFileError.pathTooLong }
        var message = Self.header(verb, UInt32(bytes.count))
        message.append(bytes)
        try await socket.send(message)
    }

    static func header(_ verb: String, _ argument: UInt32) -> Data {
        var message = Data(verb.utf8)
        withUnsafeBytes(of: argument.littleEndian) { message.append(contentsOf: $0) }
        return message
    }

    func readID() async throws -> String {
        String(decoding: try await socket.readExactly(4), as: UTF8.self)
    }

    private func readPacket(expected: String, bodyLength: Int) async throws -> Data {
        try await readPacket(id: readID(), expected: expected, bodyLength: bodyLength)
    }

    private func readPacket(id: String, expected: String, bodyLength: Int) async throws -> Data {
        if id == "FAIL" { throw try await readFailure() }
        guard id == expected else { throw ADBHostError.invalidReply }
        return try await socket.readExactly(bodyLength)
    }

    func readFailure(writing: Bool = false) async throws -> ADBFileError {
        let length = try await socket.readExactly(4).u32(at: 0)
        guard length <= 65_536 else { throw ADBHostError.invalidReply }
        let message = String(decoding: try await socket.readExactly(Int(length)), as: UTF8.self)
        if writing { return .remoteWriteFailure(message) }
        let normalized = message.lowercased()
        if normalized.contains("permission denied") || normalized.contains("operation not permitted") { return .noPermission }
        if normalized.contains("no such file") { return .notFound }
        return .remoteFailure(message)
    }

    private func decodeMetadata(_ packet: Data, modern: Bool) -> ADBFileMetadata {
        let legacyVersion = !modernStat || !modernList
        if modern {
            let mode = packet.u32(at: 20)
            guard mode != 0 else { return .unavailable }
            return ADBFileMetadata(
                mode: mode, size: packet.u64(at: 36),
                modificationTime: Int64(bitPattern: packet.u64(at: 52)),
                changeTime: Int64(bitPattern: packet.u64(at: 60)),
                filesystem: packet.u64(at: 4), inode: packet.u64(at: 12),
                usesLegacyContentVersion: legacyVersion ? true : nil,
                usesLegacySizeInContentVersion: legacyVersion && mode & 0o170000 == 0o100000 ? true : nil
            )
        }
        let mode = packet.u32(at: 0)
        guard mode != 0 else { return .unavailable }
        // The wire value may have wrapped. Retain only its low-word evidence.
        return ADBFileMetadata(
            mode: mode, size: nil, modificationTime: Int64(packet.u32(at: 8)),
            changeTime: nil, filesystem: nil, inode: nil, legacySizeLowWord: packet.u32(at: 4),
            usesLegacySizeInContentVersion: mode & 0o170000 == 0o100000 ? true : nil
        )
    }

    private static func fileError(_ code: UInt32) -> ADBFileError {
        // ADB's wire errno uses Linux values on every host.
        switch code {
        case 1, 13: return .noPermission
        case 2: return .notFound
        case 20, 40: return .notDirectory
        case 36: return .pathTooLong
        default: return .remoteFailure("Android could not read this item (error \(code)).")
        }
    }
}

extension Data {
    func u32(at offset: Int) -> UInt32 {
        withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
    }

    func u64(at offset: Int) -> UInt64 {
        withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt64.self)) }
    }

    /// Quotes an exact shell word without round-tripping invalid UTF-8 bytes.
    var shellQuoted: Data {
        var quoted = Data([39])
        for byte in self {
            if byte == 39 { quoted.append(contentsOf: "'\\''".utf8) }
            else { quoted.append(byte) }
        }
        quoted.append(39)
        return quoted
    }
}

extension ADBHostConnection {
    /// Shell v2 supplies a channel and length with each frame and an explicit
    /// command exit status. Keep both the frames and the whole response bounded.
    func readShellOutput(limit: Int) async throws -> Data {
        let result = try await readShellResult(limit: limit)
        guard result.status == 0 else { throw ADBFileError.storageInventoryUnavailable }
        return result.output
    }

    func readShellResult(limit: Int) async throws -> (output: Data, diagnostics: Data, status: UInt8) {
        var output = Data()
        var diagnostics = Data()
        var received = 0
        while true {
            let header = try await readExactly(5)
            let length = Int(header.u32(at: 1))
            guard length <= limit - received else { throw ADBHostError.invalidReply }
            received += length
            let payload = try await readExactly(length)
            switch header[0] {
            case 1: output.append(payload)
            case 2: diagnostics.append(payload)
            case 3:
                guard payload.count == 1, let status = payload.first else { throw ADBHostError.invalidReply }
                return (output, diagnostics, status)
            default: throw ADBHostError.invalidReply
            }
        }
    }
}
