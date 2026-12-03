import Foundation

/// Exercises the File Provider's transfer and publication through ADBKit
/// without installing an app or changing the registered Finder domain.
@main
struct Publication {
    static func main() async throws {
        let arguments = CommandLine.arguments
        guard arguments.count == 7, let port = UInt16(arguments[1]),
              arguments[3].hasPrefix("/storage/emulated/0/Download/ADBExplorer-M5-"),
              arguments[3].contains("/.m5-controlled/") else {
            throw ProbeError.invalidFixture
        }
        let serial = arguments[2]
        let path = try arguments[3].split(separator: "/").reduce(AndroidPath.root) {
            try $0.appending(Data($1.utf8))
        }
        guard let parent = path.parent else { throw ProbeError.invalidFixture }
        let volume = try ["storage", "emulated", "0"].reduce(AndroidPath.root) {
            try $0.appending(Data($1.utf8))
        }
        let local = URL(fileURLWithPath: arguments[4])
        let record = URL(fileURLWithPath: arguments[5])
        let mode = arguments[6]
        guard ["import", "save", "collision", "interrupted", "unconfirmed", "unsupported"].contains(mode) else {
            throw ProbeError.invalidFixture
        }
        // The trial can intentionally use its own acknowledgement relay.
        let listeners = ADBLocalListener.inventory().filter { $0.port == port }
        guard listeners.count == 1, let listener = listeners.first?.identity else { throw ProbeError.unavailable }
        let host = ADBHostClient(listener: listener)
        let devices = try await host.devices(includingDetails: true)
        guard let phone = devices.first(where: { $0.serial == serial && $0.isUSB && $0.state == .device }) else {
            throw ProbeError.unavailable
        }
        var state = DeviceFolderState()
        state.setServerPort(port)
        state.listenerIdentity = listener
        state.reconcile([phone], trackingSession: UUID())
        let store = DeviceFolderStore(url: record.appendingPathExtension("devices.json"))
        try store.save(state)
        guard let deviceID = state.current.folders.first?.id else { throw ProbeError.unavailable }
        let device = try ADBFileSystem(deviceID: deviceID, store: store)
        let file = try FileHandle(forReadingFrom: local)
        defer { try? file.close() }
        let size = try file.seekToEnd()
        try file.seek(toOffset: 0)
        let base = mode == "save" ? try await device.stat(path) : nil
        let scope = try await ADBWriteScope(volume: volume, volumeMetadata: device.stat(volume),
                                            parentMetadata: device.stat(parent))
        let stage = UUID()
        try Data(stage.uuidString.utf8).write(to: record, options: .withoutOverwriting)
        do {
            let result = try await device.upload(path, from: file, size: size,
                                                 modificationTime: UInt32(Date().timeIntervalSince1970),
                                                 replacing: base, stageID: stage, scope: scope,
                                                 revalidate: {}, progress: { _, _ in })
            guard mode == "import" || mode == "save", result.size == size else { throw ProbeError.unexpectedResult }
            print("confirmed \(mode): \(size) bytes, device \(result.filesystem ?? 0), inode \(result.inode ?? 0)")
        } catch let error as ADBFileError {
            print("publication error: \(error)")
            switch (mode, error) {
            case ("collision", .destinationExists), ("interrupted", .importCopyFailed),
                 ("unconfirmed", .importUnconfirmed), ("unsupported", .unsupportedImport): break
            default: throw error
            }
        }
    }

    private enum ProbeError: LocalizedError {
        case invalidFixture, unavailable, unexpectedResult

        var errorDescription: String? {
            switch self {
            case .invalidFixture: return "Pass a fresh M5 controlled fixture, USB serial, listener, payload, record and mode."
            case .unavailable: return "The selected USB phone is unavailable."
            case .unexpectedResult: return "Unexpected confirmation from publication."
            }
        }
    }
}
