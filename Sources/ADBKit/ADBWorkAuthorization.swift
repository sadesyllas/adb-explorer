import Foundation
import os

/// Permission to use the device during one awake File Provider session.
/// Child tasks inherit the permission. Detached work must explicitly carry it.
public final class ADBWorkAuthorization: Sendable {
    @TaskLocal public static var current: ADBWorkAuthorization?

    private typealias Cancellation = @Sendable () -> Void
    // A nil state is terminal. A revoked authorization is never reused.
    private let work = OSAllocatedUnfairLock(initialState: Optional([UUID: Cancellation]()))

    public init() {}

    public func requireValid() throws {
        try whileValid {}
    }

    /// Marks all work as revoked before requesting cancellation. Does not wait
    /// for any registered task, callback or socket to finish.
    public func revoke() {
        let pending = work.withLock { state in
            defer { state = nil }
            return state
        }
        pending?.values.forEach { $0() }
    }

    /// Invalidation cancels the task even if the request itself is still alive.
    public func value<T>(of task: Task<T, Error>, onRevoked: @escaping @Sendable () -> Void) async throws -> T {
        let id = try registerCancellation {
            task.cancel()
            onRevoked()
        }
        defer { removeCancellation(id) }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    func registerCancellation(_ cancel: @escaping @Sendable () -> Void) throws -> UUID {
        let id = UUID()
        let registered = work.withLock { state in
            guard state != nil else { return false }
            state?[id] = cancel
            return true
        }
        guard registered else {
            cancel()
            throw ADBHostError.liveWorkPaused
        }
        return id
    }

    func removeCancellation(_ id: UUID) {
        work.withLock { $0?[id] = nil }
    }

    /// Commits a synchronous I/O enqueue before revocation, or declines it
    /// after revocation. The body must not wait for the I/O result.
    func whileValid(_ enqueue: () -> Void) throws {
        try work.withLock { state in
            guard state != nil else { throw ADBHostError.liveWorkPaused }
            enqueue()
        }
    }
}
