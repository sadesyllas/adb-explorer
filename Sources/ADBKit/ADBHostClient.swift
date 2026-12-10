import Foundation
import Network
import os

/// One ADB transport. Model, USB status, and transport ID are reported by
/// the long listing. A transport ID belongs to a single running ADB server.
public struct ADBDevice: Equatable, Sendable {
    public enum State: Equatable, Sendable {
        case device
        case unauthorized
        case offline
        case other(String)

        fileprivate init(_ value: String) {
            switch value {
            case "device": self = .device
            case "unauthorized": self = .unauthorized
            case "offline": self = .offline
            default: self = .other(value)
            }
        }
    }

    public let serial: String
    public let state: State
    public let model: String?
    public let isUSB: Bool
    public let transportID: UInt64?

    init(serial: String, state: State, model: String? = nil, isUSB: Bool = false, transportID: UInt64? = nil) {
        self.serial = serial
        self.state = state
        self.model = model
        self.isUSB = isUSB
        self.transportID = transportID
    }
}

public enum ADBHostError: LocalizedError, Equatable {
    case serverNotRunning
    case disconnected
    case timedOut
    case rejected(String)
    case invalidReply
    case unverifiedServer
    case listenerVerificationRequiresApp
    case liveWorkPaused

    public var errorDescription: String? {
        switch self {
        case .serverNotRunning: return "No ADB server is listening on the local port."
        case .disconnected: return "The ADB server closed the connection."
        case .timedOut: return "The ADB server did not reply in time."
        case .rejected(let message): return message
        case .invalidReply: return "The ADB server sent an invalid reply."
        case .unverifiedServer: return "The port could not be verified as a local ADB server."
        case .listenerVerificationRequiresApp: return "Reopen ADB Explorer to access live files on this device."
        case .liveWorkPaused: return "Open the ADB Explorer menu and choose Refresh Android Devices to resume access."
        }
    }
}

/// Issues host services over independent connections to the local ADB smart socket.
public struct ADBHostClient: Sendable {
    public static let defaultPort: UInt16 = 5037
    public let port: UInt16

    private let expectedListener: ADBListenerIdentity?
    private let confirmListener: ADBListenerConfirmation?
    private let authorization: ADBWorkAuthorization?

    init(listener: ADBListenerIdentity, confirmListener: ADBListenerConfirmation? = nil,
         authorization: ADBWorkAuthorization? = nil) {
        port = listener.port
        expectedListener = listener
        self.confirmListener = confirmListener
        self.authorization = authorization
    }

    public init(port: UInt16 = Self.defaultPort) {
        precondition(port > 0)
        self.port = port
        expectedListener = nil
        confirmListener = nil
        authorization = nil
    }

    /// Fetches the current snapshot without starting the server or selecting a transport.
    public func devices(includingDetails: Bool = false) async throws -> [ADBDevice] {
        try await devices(includingDetails: includingDetails, validating: nil)
    }

    func devices(includingDetails: Bool, validating listener: ADBLocalListener?) async throws -> [ADBDevice] {
        try await withConnection { socket in
            try await initialReply(on: socket) {
                try await socket.request(includingDetails ? "host:devices-l" : "host:devices", validating: listener)
                let devices = try await socket.readDevices(includingDetails: includingDetails)
                try listener?.requireCurrent()
                return devices
            }
        }
    }

    /// Delivers the initial snapshot and complete replacement snapshots until the socket
    /// fails or the calling task is cancelled. Waiting for subsequent events has no timeout.
    /// The long form includes model and transport identity in the same snapshot.
    public func trackDevices(
        includingDetails: Bool = false,
        _ receive: @Sendable ([ADBDevice]) async -> Void
    ) async throws {
        try await trackDevices(includingDetails: includingDetails, validating: nil, receive)
    }

    func trackDevices(
        includingDetails: Bool, validating listener: ADBLocalListener?,
        _ receive: @Sendable ([ADBDevice]) async -> Void
    ) async throws {
        try await withConnection { socket in
            let first = try await initialReply(on: socket) {
                try await socket.request(includingDetails ? "host:track-devices-l" : "host:track-devices", validating: listener)
                return try await socket.readDevices(includingDetails: includingDetails)
            }
            try Task.checkCancellation()
            try listener?.requireCurrent()
            await receive(first)
            while true {
                try Task.checkCancellation()
                let devices = try await socket.readDevices(includingDetails: includingDetails)
                try Task.checkCancellation()
                try listener?.requireCurrent()
                await receive(devices)
            }
        }
    }

    /// Requests shutdown without requiring an adb executable or starting a missing server.
    public func stopServer() async throws {
        _ = try await stopServer(ifCurrent: { true })
    }

    /// Checks the listener after establishing the socket. Rebinding the port
    /// after the check cannot redirect a command on this connection.
    func stopServer(ifCurrent: @escaping @Sendable () -> Bool) async throws -> Bool {
        do {
            return try await withConnection { socket in
                try await initialReply(on: socket) {
                    try await socket.connect()
                    guard ifCurrent() else { return false }
                    try await socket.request(Data("host:kill".utf8), newConnection: false)
                    return true
                }
            }
        } catch ADBHostError.serverNotRunning {
            return false
        }
    }

    func hostPayload(
        _ service: String, timeout: Duration = .seconds(5), validating listener: ADBLocalListener? = nil
    ) async throws -> Data {
        try await withConnection { socket in
            try await initialReply(on: socket, timeout: timeout) {
                try await socket.request(service, validating: listener)
                let payload = try await socket.readPayload()
                try listener?.requireCurrent()
                return payload
            }
        }
    }

    /// Validates the smart socket without letting the CLI start or replace a daemon.
    func protocolVersion(timeout: Duration = .seconds(2), validating listener: ADBLocalListener? = nil) async throws -> UInt16 {
        let payload = try await hostPayload("host:version", timeout: timeout, validating: listener)
        guard payload.count == 4,
              let version = UInt16(String(decoding: payload, as: UTF8.self), radix: 16), version > 0 else {
            throw ADBHostError.invalidReply
        }
        return version
    }

    /// An invisible listener can still accept a connection. Confirm refusal
    /// without sending protocol bytes before recovery treats a port as absent.
    func requireRefusedConnection() async throws -> Never {
        try await withConnection { socket in
            try await initialReply(on: socket, timeout: .milliseconds(750)) {
                try await socket.connect()
                throw ADBHostError.unverifiedServer
            }
        }
    }

    func withConnection<Result>(
        _ operation: (ADBHostConnection) async throws -> Result
    ) async throws -> Result {
        try authorization?.requireValid()
        let socket = ADBHostConnection(port: port, expectedListener: expectedListener, confirmListener: confirmListener,
                                       authorization: authorization)
        let cancellation = try authorization?.registerCancellation { socket.cancel() }
        defer {
            socket.cancel()
            if let cancellation { authorization?.removeCancellation(cancellation) }
        }
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            do {
                let result = try await operation(socket)
                try authorization?.requireValid()
                return result
            } catch {
                try Task.checkCancellation()
                throw error
            }
        } onCancel: {
            socket.cancel()
        }
    }

    func initialReply<Result: Sendable>(
        on socket: ADBHostConnection? = nil,
        timeout: Duration = .seconds(5),
        _ operation: @escaping @Sendable () async throws -> Result
    ) async throws -> Result {
        try await withThrowingTaskGroup(of: Result.self) { group in
            group.addTask {
                try await withTaskCancellationHandler(operation: operation) {
                    socket?.cancel()
                }
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw ADBHostError.timedOut
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }
}

/// Each connection has one reader. Network serializes its state callbacks and
/// buffers receives up to the requested minimum length across TCP segments.
struct ADBHostConnection: Sendable {
    private static let queue = DispatchQueue(label: "org.adbexplorer.ADBHostConnection")
    private let connection: NWConnection

    private let expectedListener: ADBListenerIdentity?
    private let confirmListener: ADBListenerConfirmation?
    private let authorization: ADBWorkAuthorization?

    init(port: UInt16, expectedListener: ADBListenerIdentity?, confirmListener: ADBListenerConfirmation?,
         authorization: ADBWorkAuthorization? = nil) {
        self.expectedListener = expectedListener
        self.confirmListener = confirmListener
        self.authorization = authorization
        connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
    }

    func cancel() {
        connection.cancel()
    }

    var loopbackClientPort: UInt16? {
        guard case let .hostPort(.ipv4(address), clientPort)? = connection.currentPath?.localEndpoint,
              address == IPv4Address("127.0.0.1") else { return nil }
        return clientPort.rawValue
    }

    func request(_ service: String) async throws {
        try await request(Data(service.utf8), newConnection: true)
    }

    func request(_ service: String, validating listener: ADBLocalListener?) async throws {
        try await connect()
        try listener?.requireCurrent()
        try await request(Data(service.utf8), newConnection: false)
    }

    func request(_ service: Data, newConnection: Bool) async throws {
        // Cancelling a timed-out negotiation closes the socket and releases an in-flight read.
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            guard service.count <= UInt16.max else { throw ADBHostError.invalidReply }
            if newConnection { try await connect() }
            var frame = Data(String(format: "%04x", service.count).utf8)
            frame.append(service)
            try await send(frame)
            try await readStatus()
        } onCancel: {
            cancel()
        }
    }

    func readStatus() async throws {
        let status = try await readExactly(4)
        switch String(decoding: status, as: UTF8.self) {
        case "OKAY": return
        case "FAIL":
            let message = try await readPayload()
            throw ADBHostError.rejected(String(decoding: message, as: UTF8.self))
        default: throw ADBHostError.invalidReply
        }
    }

    func readDevices(includingDetails: Bool) async throws -> [ADBDevice] {
        let payload = try await withTaskCancellationHandler {
            try await readPayload()
        } onCancel: {
            cancel()
        }
        guard let listing = String(data: payload, encoding: .utf8) else {
            throw ADBHostError.invalidReply
        }
        let rows = listing.split(separator: "\n")
        if includingDetails {
            let devices = try rows.map(Self.detailedDevice)
            guard Set(devices.compactMap(\.transportID)).count == devices.count else {
                throw ADBHostError.invalidReply
            }
            return devices.sorted { ($0.serial, $0.transportID ?? 0) < ($1.serial, $1.transportID ?? 0) }
        }
        return try rows.map { row in
            let columns = row.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
            guard columns.count == 2, !columns[0].isEmpty, !columns[1].isEmpty else {
                throw ADBHostError.invalidReply
            }
            return (serial: String(columns[0]), state: String(columns[1]))
        }
        .sorted { ($0.serial, $0.state) < ($1.serial, $1.state) }
        .map { ADBDevice(serial: $0.serial, state: .init($0.state)) }
    }

    private static func detailedDevice(_ row: Substring) throws -> ADBDevice {
        // ADB writes the serial verbatim in a padded field. Read the ordered
        // suffix first so whitespace and words in the serial survive intact.
        var fields = row.split(whereSeparator: Self.isListingSeparator)[...]
        guard let idField = fields.popLast(),
              idField.hasPrefix("transport_id:"), let id = UInt64(idField.dropFirst("transport_id:".count)), id > 0 else {
            throw ADBHostError.invalidReply
        }
        _ = popField("device:", from: &fields)
        let model = popField("model:", from: &fields)
        _ = popField("product:", from: &fields)

        // Native ADB prefixes its path with usb:. Libusb can emit just the
        // numeric bus and port chain, for example 1-2.3.
        let isUSB = fields.last.map { path in
            path.hasPrefix("usb:") || path.range(of: #"^[0-9]+-[0-9]+(?:\.[0-9]+)*$"#, options: .regularExpression) != nil
        } ?? false
        if isUSB { fields.removeLast() }

        guard let last = fields.last else { throw ADBHostError.invalidReply }
        let header = row[..<last.endIndex]
        // ADB may append a diagnostic and help link to this multiword state.
        let noPermissions = header.range(
            of: #"[ \t]no permissions(?: \([^\r\n]*\))?(?:; see \[[^\]\r\n]+\])?$"#,
            options: .regularExpression
        )
        let serialField = row[..<(noPermissions?.lowerBound ?? last.startIndex)]
        guard let end = serialField.lastIndex(where: { !Self.isListingSeparator($0) }) else {
            throw ADBHostError.invalidReply
        }
        let serial = String(serialField[...end])
        return ADBDevice(
            serial: serial == "(no serial number)" ? "" : serial,
            state: .init(noPermissions == nil ? String(last) : "no permissions"),
            model: model,
            isUSB: isUSB,
            transportID: id
        )
    }

    private static func popField(_ prefix: String, from fields: inout ArraySlice<Substring>) -> String? {
        guard let field = fields.last, field.hasPrefix(prefix) else { return nil }
        fields.removeLast()
        return String(field.dropFirst(prefix.count))
    }

    private static func isListingSeparator(_ character: Character) -> Bool {
        character == " " || character == "\t"
    }

    static func connectStateHandler(
        _ completion: @escaping @Sendable (Result<Void, Error>) -> Void
    ) -> @Sendable (NWConnection.State) -> Void {
        let pending = OSAllocatedUnfairLock(initialState: Optional(completion))
        return { state in
            let result: Result<Void, Error>
            switch state {
            case .ready:
                result = .success(())
            case .waiting(let error), .failed(let error):
                result = .failure(error == .posix(.ECONNREFUSED) ? ADBHostError.serverNotRunning : error)
            case .cancelled:
                result = .failure(CancellationError())
            default:
                return
            }
            // Network may have queued another state before the handler is removed.
            let finish = pending.withLock { callback in
                defer { callback = nil }
                return callback
            }
            finish?(result)
        }
    }

    func connect() async throws {
        try await enqueue { continuation in
            connection.stateUpdateHandler = Self.connectStateHandler { result in
                connection.stateUpdateHandler = nil
                continuation.resume(with: result)
            }
            connection.start(queue: Self.queue)
        }
        do {
            try expectedListener?.requireCurrent()
        } catch ADBHostError.unverifiedServer {
            guard let expectedListener, let confirmListener, let clientPort = loopbackClientPort else {
                throw ADBHostError.unverifiedServer
            }
            let request = ADBListenerVerificationRequest(listener: expectedListener, clientPort: clientPort)
            try await confirmListener(JSONEncoder().encode(request))
        }
        try Task.checkCancellation()
        try authorization?.requireValid()
    }

    func send(_ bytes: Data) async throws {
        try await enqueue { continuation in
            connection.send(content: bytes, completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            })
        }
    }

    private func enqueue(_ action: (CheckedContinuation<Void, Error>) -> Void) async throws {
        try Task.checkCancellation()
        try await withCheckedThrowingContinuation { continuation in
            do {
                if let authorization {
                    try authorization.whileValid { action(continuation) }
                } else {
                    action(continuation)
                }
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }

    func readPayload() async throws -> Data {
        let header = try await readExactly(4)
        guard header.allSatisfy({
            (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
        }), let length = Int(String(decoding: header, as: UTF8.self), radix: 16) else {
            throw ADBHostError.invalidReply
        }
        return try await readExactly(length)
    }

    func readExactly(_ length: Int) async throws -> Data {
        if length == 0 { return Data() }
        return try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: length, maximumLength: length) { data, _, _, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let data, data.count == length {
                    continuation.resume(returning: data)
                } else {
                    continuation.resume(throwing: ADBHostError.disconnected)
                }
            }
        }
    }

    /// Reads an unframed reply through orderly EOF with a bounded buffer.
    /// The caller must validate any service-specific completion record.
    func readUntilEOF(limit: Int) async throws -> Data {
        var output = Data()
        while true {
            try Task.checkCancellation()
            let (chunk, complete): (Data, Bool) = try await withCheckedThrowingContinuation { continuation in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, complete, error in
                    if let error { continuation.resume(throwing: error) }
                    else { continuation.resume(returning: (data ?? Data(), complete)) }
                }
            }
            guard chunk.count <= limit - output.count, complete || !chunk.isEmpty else { throw ADBHostError.invalidReply }
            output.append(chunk)
            if complete { return output }
        }
    }
}
