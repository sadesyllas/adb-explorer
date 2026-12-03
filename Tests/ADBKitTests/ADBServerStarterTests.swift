import Darwin
import XCTest
@testable import ADBKit

final class ADBServerStarterTests: XCTestCase {
    func testCancellationTerminatesAndReapsAnUnresponsiveClient() async throws {
        let fixture = try StalledClient()
        defer { fixture.remove() }
        let start = Task {
            try await ADBServerStarter.start(executable: fixture.executable, port: 15037)
        }

        let pid = try await fixture.waitForPID()
        start.cancel()

        do {
            try await start.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {
            XCTAssertEqual(kill(pid, 0), -1)
            XCTAssertEqual(errno, ESRCH)
        }
    }

    func testTimeoutTerminatesAndReapsAnUnresponsiveClient() async throws {
        let fixture = try StalledClient()
        defer { fixture.remove() }
        do {
            try await ADBServerStarter.start(executable: fixture.executable, port: 15037, timeout: .seconds(1))
            XCTFail("Expected a startup timeout")
        } catch {
            XCTAssertEqual(error.localizedDescription, "adb start-server did not finish in time.")
            let pid = try fixture.readPID()
            XCTAssertEqual(kill(pid, 0), -1)
            XCTAssertEqual(errno, ESRCH)
        }
    }

    private struct StalledClient {
        let directory: URL
        let executable: URL
        private let identity: URL

        init() throws {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            executable = directory.appendingPathComponent("adb")
            identity = directory.appendingPathComponent("adb.pid")
            let script = """
                #!/bin/sh
                trap '' TERM
                echo "$$" > "$0.pid.tmp"
                /bin/mv "$0.pid.tmp" "$0.pid"
                exec /bin/sleep 10
                """
            try script.write(to: executable, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        }

        func waitForPID() async throws -> pid_t {
            let deadline = ContinuousClock.now + .seconds(2)
            while !FileManager.default.fileExists(atPath: identity.path) {
                guard ContinuousClock.now < deadline else { throw POSIXError(.ETIMEDOUT) }
                try await Task.sleep(for: .milliseconds(10))
            }
            return try readPID()
        }

        func readPID() throws -> pid_t {
            let contents = try String(contentsOf: identity, encoding: .utf8)
            return try XCTUnwrap(pid_t(contents.trimmingCharacters(in: .whitespacesAndNewlines)))
        }

        func remove() {
            try? FileManager.default.removeItem(at: directory)
        }
    }
}
