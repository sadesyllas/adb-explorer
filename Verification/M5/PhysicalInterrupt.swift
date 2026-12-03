import Foundation
import Darwin
import Network

private struct ProbeFailure: LocalizedError {
    let details: String
    var errorDescription: String? { details }
}

@main
struct PhysicalInterrupt {
    static func main() async throws {
        let arguments = CommandLine.arguments
        guard arguments.count == 7, let port = UInt16(arguments[1]), port > 0 else {
            throw ProbeFailure(details: "Pass the ADB port, USB serial, remote fixture, local payload, marker path and trial mode.")
        }
        let serial = arguments[2]
        let android = arguments[3]
        let local = URL(fileURLWithPath: arguments[4])
        let ready = URL(fileURLWithPath: arguments[5])
        let mode = arguments[6]
        guard ["cancel", "unplug", "ack", "retry"].contains(mode),
              android.hasPrefix("/storage/emulated/0/Download/ADBExplorer-M5-"),
              android.contains("/.m5-controlled/") else {
            throw ProbeFailure(details: "Use a fresh disposable M5 controlled fixture and a supported trial mode.")
        }
        let path = try android.split(separator: "/").reduce(AndroidPath.root) {
            try $0.appending(Data($1.utf8))
        }
        // The trial can intentionally use its own acknowledgement relay.
        let listeners = ADBLocalListener.inventory().filter { $0.port == port }
        guard listeners.count == 1, let listener = listeners.first?.identity else { throw ProbeFailure(details: "The test listener could not be identified") }
        let host = ADBHostClient(listener: listener)
        let devices = try await host.devices(includingDetails: true)
        guard let phone = devices.first(where: { $0.serial == serial && $0.isUSB && $0.state == .device }) else {
            throw ProbeFailure(details: "The authorized USB phone is unavailable")
        }
        var state = DeviceFolderState()
        state.setServerPort(port)
        state.listenerIdentity = listener
        state.reconcile([phone], trackingSession: UUID())
        let store = DeviceFolderStore(url: ready.deletingLastPathComponent().appendingPathComponent("physical-devices.json"))
        try store.save(state)
        guard let folder = state.current.folders.first else {
            throw ProbeFailure(details: "The probe could not identify the authorized USB phone")
        }
        let device = try ADBFileSystem(deviceID: folder.id, store: store)
        let base = try await device.stat(path)
        let contents = try FileHandle(forReadingFrom: local)
        defer { try? contents.close() }
        let size = try contents.seekToEnd()
        try contents.seek(toOffset: 0)
        let task = Task {
            try await device.upload(path, from: contents, size: size, modificationTime: UInt32(Date().timeIntervalSince1970),
                                    replacing: base, stageID: UUID(), revalidate: {}, progress: { sent, _ in
                guard mode == "cancel" || mode == "unplug", sent == 65_536 else { return }
                try? Data("first data chunk forwarded\n".utf8).write(to: ready, options: .withoutOverwriting)
                // Keep the SEND stream open while an observer unplugs the cable.
                // The ADB reader cancels this writer even while progress is paused.
                let deadline = Date().addingTimeInterval(85)
                while !Task.isCancelled && Date() < deadline {
                    usleep(50_000)
                }
                if !Task.isCancelled { try? contents.close() }
            })
        }
        if mode == "cancel" {
            let deadline = Date().addingTimeInterval(10)
            while !FileManager.default.fileExists(atPath: ready.path) && Date() < deadline {
                try await Task.sleep(for: .milliseconds(50))
            }
            guard FileManager.default.fileExists(atPath: ready.path) else {
                task.cancel()
                throw ProbeFailure(details: "The transfer did not reach its first data chunk")
            }
            task.cancel()
        }
        if mode == "retry" {
            _ = try await task.value
            print("Upload confirmed after rechecking the connected phone")
            return
        }
        do {
            _ = try await task.value
            throw ProbeFailure(details: "An interrupted transfer reported success")
        } catch {
            if error is ProbeFailure { throw error }
            let started = try? ready.resourceValues(forKeys: [.creationDateKey]).creationDate
            print("result: \(type(of: error)) \(error.localizedDescription)")
            if let started { print("elapsed after first chunk: \(Date().timeIntervalSince(started)) seconds") }
            if mode == "cancel", !(error is CancellationError) { throw error }
            if mode == "unplug", !(error is ADBHostError) && !(error is NWError) { throw error }
            if mode == "ack", error as? ADBFileError != .writeUnconfirmed { throw error }
        }
    }
}
