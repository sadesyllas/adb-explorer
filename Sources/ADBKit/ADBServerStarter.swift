import Darwin
import Dispatch
import Foundation

/// Runs the installed `adb start-server` client for a localhost port. Cancellation
/// and startup timeouts terminate and reap that client before returning.
public enum ADBServerStarter {
    /// Returns true if the startup client ran successfully and false if a daemon
    /// was already responding. A slow or non-ADB listener also blocks startup.
    @discardableResult
    public static func startIfMissing(executable: URL?, port: UInt16) async throws -> Bool {
        do {
            _ = try await ADBHostClient(port: port).protocolVersion()
            return false
        } catch ADBHostError.serverNotRunning {
            guard let executable else { throw MissingExecutable() }
            try await start(executable: executable, port: port)
            return true
        }
    }

    public struct MissingExecutable: LocalizedError {
        public let errorDescription: String? = "Android Platform Tools adb could not be found."
    }

    public static func start(executable: URL, port: UInt16) async throws {
        try await start(executable: executable, port: port, timeout: .seconds(10))
    }

    static func start(executable: URL, port: UInt16, timeout: DispatchTimeInterval) async throws {
        try Task.checkCancellation()
        let command = StartServerCommand()
        try await withTaskCancellationHandler {
            try await command.run(executable: executable, port: port, timeout: timeout)
        } onCancel: {
            command.cancel()
        }
        try Task.checkCancellation()
    }
}

/// Owns the child through waitid. A serial queue orders signaling and reaping
/// so cancellation can only signal an unreaped child.
private final class StartServerCommand: @unchecked Sendable {
    private let queue = DispatchQueue(label: "org.adbexplorer.ADBServerStarter")
    private var child: pid_t?
    private var exitSource: DispatchSourceProcess?
    private var timer: DispatchSourceTimer?
    private var interruption: Error?

    func run(executable: URL, port: UInt16, timeout: DispatchTimeInterval) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async { [self] in
                if let interruption = self.interruption {
                    continuation.resume(throwing: interruption)
                    return
                }

                do {
                    let pid = try Self.spawn(executable: executable, port: port)
                    self.child = pid

                    let exitSource = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: self.queue)
                    exitSource.setEventHandler {
                        self.finish(pid: pid, continuation: continuation)
                    }
                    self.exitSource = exitSource
                    exitSource.activate()

                    let timer = DispatchSource.makeTimerSource(queue: self.queue)
                    timer.schedule(deadline: .now() + timeout)
                    timer.setEventHandler { [weak self] in self?.interrupt(with: StartupError.timedOut) }
                    self.timer = timer
                    timer.activate()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func cancel() {
        queue.async { self.interrupt(with: CancellationError()) }
    }

    private func interrupt(with error: Error) {
        guard interruption == nil else { return }
        interruption = error
        // The startup client and ADB's daemon are separate processes. Signal
        // the one child we own, without signaling the shared server or a group.
        if let child { _ = kill(child, SIGKILL) }
    }

    private func finish(pid: pid_t, continuation: CheckedContinuation<Void, Error>) {
        let result = Result { try Self.reap(pid) }
        child = nil
        exitSource?.cancel()
        exitSource = nil
        timer?.cancel()
        timer = nil
        if let interruption {
            continuation.resume(throwing: interruption)
        } else {
            continuation.resume(with: result)
        }
    }

    private static func spawn(executable: URL, port: UInt16) throws -> pid_t {
        var actions: posix_spawn_file_actions_t?
        try check(posix_spawn_file_actions_init(&actions))
        defer { posix_spawn_file_actions_destroy(&actions) }

        try check(posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0))
        for fd in [STDOUT_FILENO, STDERR_FILENO] {
            try check(posix_spawn_file_actions_addopen(&actions, fd, "/dev/null", O_WRONLY, 0))
        }

        var attributes: posix_spawnattr_t?
        try check(posix_spawnattr_init(&attributes))
        defer { posix_spawnattr_destroy(&attributes) }
        try check(posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT)))

        let arguments = [executable.path, "-L", "tcp:localhost:\(port)", "start-server"]
        let environment = ProcessInfo.processInfo.environment.map { "\($0.key)=\($0.value)" }
        let strings = (arguments + environment).map { strdup($0) }
        defer { strings.forEach { free($0) } }
        guard strings.allSatisfy({ $0 != nil }) else { throw POSIXError(.ENOMEM) }
        var argv = Array(strings.prefix(arguments.count)) + [nil]
        var envp = Array(strings.dropFirst(arguments.count)) + [nil]

        var pid: pid_t = 0
        try check(posix_spawn(&pid, executable.path, &actions, &attributes, &argv, &envp))
        return pid
    }

    private static func reap(_ pid: pid_t) throws {
        var info = siginfo_t()
        while waitid(P_PID, id_t(pid), &info, WEXITED) == -1 {
            if errno != EINTR {
                try check(errno)
            }
        }
        if info.si_code != CLD_EXITED || info.si_status != 0 {
            throw StartupError.failed(status: info.si_status, signaled: info.si_code != CLD_EXITED)
        }
    }

    private static func check(_ result: Int32) throws {
        if result != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: result) ?? .EIO)
        }
    }

    private enum StartupError: LocalizedError {
        case timedOut
        case failed(status: Int32, signaled: Bool)

        var errorDescription: String? {
            switch self {
            case .timedOut: return "adb start-server did not finish in time."
            case .failed(let status, let signaled):
                return signaled
                    ? "adb start-server was interrupted (signal \(status))."
                    : "adb start-server failed (status \(status))."
            }
        }
    }
}
