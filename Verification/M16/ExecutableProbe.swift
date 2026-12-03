import ADBKit
import Darwin
import Foundation

@main
struct ExecutableProbe {
    static func main() async throws {
        let adb = URL(fileURLWithPath: CommandLine.arguments[1]).standardizedFileURL
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let bin = scratch.appendingPathComponent("bin")
        let symlink = bin.appendingPathComponent("adb")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: adb)
        let minimal = ["PATH": "/usr/bin:/bin"]
        let sdk = adb.deletingLastPathComponent().deletingLastPathComponent()
        let installations: [(name: String, executable: URL?, expected: URL)] = [
            ("SDK", ADBExecutableLocation.find(fallback: nil, environment: minimal.merging(["ANDROID_HOME": sdk.path]) { _, sdk in sdk },
                                               home: scratch, brewBins: []), adb),
            ("Homebrew bin symlink", ADBExecutableLocation.find(fallback: nil, environment: minimal, home: scratch, brewBins: [bin.path]), symlink),
            ("remembered picker", ADBExecutableLocation.find(fallback: symlink.path, environment: minimal, home: scratch, brewBins: []), symlink)
        ]
        for installation in installations {
            guard let executable = installation.executable, executable == installation.expected else {
                throw Check.failed("wrong executable for \(installation.name)")
            }
            if installation.name == "remembered picker" { continue }
            let port = try unusedPort()
            try await ADBServerStarter.startIfMissing(executable: executable, port: port)
            let discovery = ADBLocalServerDiscovery()
            guard let daemon = await discovery.servers(knownPorts: []).first(where: { $0.port == port }) else {
                throw Check.failed("started \(installation.name) listener did not discover itself")
            }
            guard try await daemon.stopIfPresent() else { throw Check.failed("owned daemon was already gone") }
            print("\(installation.name) resolved with a minimal PATH, started on \(port), discovered without a port hint, and stopped.")
        }
        let missing = ADBExecutableLocation.find(fallback: nil, environment: minimal, home: scratch, brewBins: [])
        guard missing == nil else { throw Check.failed("expected missing adb") }
        do {
            try await ADBServerStarter.startIfMissing(executable: missing, port: unusedPort())
            throw Check.failed("startup accepted an absent executable")
        } catch is ADBServerStarter.MissingExecutable {
            print("A missing adb produced the condition used to show the optional picker.")
        }
        try await rejectNamedNonServer(URL(fileURLWithPath: CommandLine.arguments[2]))
    }

    private static func rejectNamedNonServer(_ executable: URL) async throws {
        let port = try unusedPort()
        let unrelated = Process()
        unrelated.executableURL = executable
        unrelated.arguments = [String(port)]
        unrelated.standardInput = FileHandle.nullDevice
        unrelated.standardOutput = FileHandle.nullDevice
        try unrelated.run()
        defer { if unrelated.isRunning { unrelated.terminate() }; unrelated.waitUntilExit() }
        let discovery = ADBLocalServerDiscovery()
        for _ in 0..<50 {
            guard unrelated.isRunning else { throw Check.failed("named non-server did not listen") }
            do {
                _ = try await discovery.selectedServer(port: port, knownPorts: [])
                throw Check.failed("named non-server passed listener verification")
            } catch ADBHostError.unverifiedServer {
                let listed = await discovery.servers(knownPorts: [])
                guard !listed.contains(where: { $0.port == port }) else { throw Check.failed("named non-server appeared in the list") }
                print("An executable named adb with a listening TCP socket was refused at port \(port).")
                return
            } catch ADBHostError.serverNotRunning {
                try await Task.sleep(for: .milliseconds(50))
            }
        }
        throw Check.failed("named non-server never reported a listener")
    }

    private static func unusedPort() throws -> UInt16 {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw Check.failed("could not create fixture socket") }
        defer { close(descriptor) }
        var address = sockaddr_in(sin_len: UInt8(MemoryLayout<sockaddr_in>.size), sin_family: sa_family_t(AF_INET),
                                  sin_port: 0, sin_addr: in_addr(s_addr: INADDR_LOOPBACK.bigEndian),
                                  sin_zero: (0, 0, 0, 0, 0, 0, 0, 0))
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, size) == 0 && getsockname(descriptor, $0, &size) == 0
            }
        }
        guard bound else { throw Check.failed("could not reserve fixture port") }
        return UInt16(bigEndian: address.sin_port)
    }

    enum Check: Error {
        case failed(String)
    }
}
