import Darwin
import Foundation

/// An ADB-owned forward used only as a witness for one transport. Its
/// pathname is private and transient. Filesystem operations never connect
/// to the forward or send the nonce to a shell on the device.
struct ADBTransportMarker: Codable, Equatable, Sendable {
    let nonce: UUID
    let port: UInt16
    let transportID: UInt64
    let serial: Data

    init(port: UInt16, transportID: UInt64, serial: Data, nonce: UUID = UUID()) {
        self.nonce = nonce
        self.port = port
        self.transportID = transportID
        self.serial = serial
    }

    var directory: String { "/private/tmp/adb-explorer-\(nonce.uuidString)" }
    var socketPath: String { directory + "/s" }
    var source: String { "localfilesystem:\(socketPath)" }
    var destination: String { "localabstract:org.adbexplorer.marker.\(nonce.uuidString)" }

    func isPresent(in forwards: Data) -> Bool {
        // ADB emits serials verbatim, including spaces. Compare the entire
        // record as bytes, including the random source and destination.
        let listedSerial = serial.isEmpty ? Data("(reverse)".utf8) : serial
        let record = listedSerial + Data(" \(source) \(destination)".utf8)
        return forwards.split(separator: 10).contains { record.elementsEqual($0) }
    }

    func makePrivateDirectory() throws {
        // ADB unlinks a filesystem socket's path before binding. Only give it
        // a new directory we created exclusively, with no existing entries.
        guard mkdir(directory, 0o700) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard try privateDirectoryExists() else { throw ADBFileError.deviceIdentityUnconfirmed }
    }

    func checkUnusedPath() throws {
        guard try privateDirectoryExists() else { throw ADBFileError.deviceIdentityUnconfirmed }
        var info = stat()
        guard lstat(socketPath, &info) != 0, errno == ENOENT else { throw ADBFileError.deviceIdentityUnconfirmed }
    }

    func removeLocalPath(requireSocket: Bool = false) throws {
        guard try privateDirectoryExists() else {
            if requireSocket { throw ADBFileError.deviceIdentityUnconfirmed }
            return
        }
        var info = stat()
        if lstat(socketPath, &info) == 0 {
            guard info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == geteuid() else {
                throw ADBFileError.deviceIdentityUnconfirmed
            }
            guard unlink(socketPath) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        } else if errno != ENOENT || requireSocket {
            throw ADBFileError.deviceIdentityUnconfirmed
        }
        // A successful rmdir also confirms the pathname is gone.
        guard rmdir(directory) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    private func privateDirectoryExists() throws -> Bool {
        var info = stat()
        if lstat(directory, &info) == 0 {
            guard info.st_mode & S_IFMT == S_IFDIR, info.st_mode & 0o777 == 0o700, info.st_uid == geteuid() else {
                throw ADBFileError.deviceIdentityUnconfirmed
            }
            return true
        }
        if errno == ENOENT { return false }
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}

extension ADBHostClient {
    func forwardRecords() async throws -> Data {
        try await hostPayload("host:list-forward")
    }

    /// Installs just the reservation named by marker. The caller must record
    /// it durably and create its private directory before calling, since
    /// ADB could act before a lost reply.
    func install(_ marker: ADBTransportMarker) async throws {
        precondition(marker.port == port)
        try marker.checkUnusedPath()
        defer { try? marker.removeLocalPath() }
        try await forwardCommand("forward:norebind:\(marker.source);\(marker.destination)", transport: marker.transportID)
        try marker.removeLocalPath(requireSocket: true)
        guard try await marker.isPresent(in: forwardRecords()) else { throw ADBFileError.deviceIdentityUnconfirmed }
    }

    /// Removes one recorded marker. A missing or changed row is already
    /// retired from our perspective. ADB removal by source is global, so
    /// an exact row check must precede the removal.
    func retire(_ marker: ADBTransportMarker) async throws {
        precondition(marker.port == port)
        try marker.removeLocalPath()
        guard try await marker.isPresent(in: forwardRecords()) else { return }
        do {
            try await forwardCommand("killforward:\(marker.source)", transport: marker.transportID)
        } catch {
            // A transport can disconnect between inspection and removal.
            guard try await !marker.isPresent(in: forwardRecords()) else { throw error }
        }
    }

    private func forwardCommand(_ command: String, transport: UInt64) async throws {
        try await initialReply {
            try await withConnection { socket in
                try await socket.request("host-transport-id:\(transport):\(command)")
                try await socket.readStatus()
            }
        }
    }
}
