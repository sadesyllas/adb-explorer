import ADBKit
import FileProvider
import OSLog

extension FileProviderExtension: NSFileProviderThumbnailing {
    private static let thumbnailWorkers = ThumbnailWorkers()
    private static let maximumThumbnailOriginalBytes: UInt64 = 256 * 1_024 * 1_024
    private static let thumbnailLog = Logger(subsystem: "org.adbexplorer.ADBExplorer", category: "Thumbnails")

    func fetchThumbnails(
        for itemIdentifiers: [NSFileProviderItemIdentifier],
        requestedSize requested: CGSize,
        perThumbnailCompletionHandler: @escaping (NSFileProviderItemIdentifier, Data?, Error?) -> Void,
        completionHandler: @escaping (Error?) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: Int64(itemIdentifiers.count))
        guard let size = MediaThumbnail.Size(requested) else {
            completionHandler(CocoaError(.fileReadUnknown))
            return progress
        }
        let batchID = String(UUID().uuidString.prefix(8))
        let batchStart = ContinuousClock.now
        let batch = ThumbnailBatch(progress: progress, perItem: perThumbnailCompletionHandler) { error in
            #if DEBUG
            Self.thumbnailLog.notice("batch end id=\(batchID, privacy: .public) completed=\(progress.completedUnitCount) ms=\(Self.milliseconds(since: batchStart)) failed=\(error != nil)")
            #endif
            completionHandler(error)
        }
        let request = listenerVerification.begin(onRevoked: {
            // A local decoder may still be unwinding. Release the batch
            // callback while its worker retains and cleans the staged original.
            Task { batch.finish(browseError(ADBHostError.liveWorkPaused, for: .workingSet)) }
        }) { [self] grant in
            let browser = try browser.get()
            try await browser.withBoundServer {
                // The thumbnail protocol carries identifiers and a size. Pin
                // the published versions before any queued reads can start.
                let items = await browser.publishedItems(for: itemIdentifiers.map(\.rawValue))
                #if DEBUG
                Self.thumbnailLog.notice("batch start id=\(batchID, privacy: .public) items=\(itemIdentifiers.count) requested_width=\(Double(requested.width)) requested_height=\(Double(requested.height)) width=\(Int(size.pixels.width)) height=\(Int(size.pixels.height))")
                #endif
                await withTaskGroup(of: (NSFileProviderItemIdentifier, Data?, Error?).self) { group in
                    var pending = itemIdentifiers.makeIterator()
                    for _ in 0..<ThumbnailWorkers.limit {
                        guard let id = pending.next() else { break }
                        group.addTask {
                            await self.thumbnailResult(id, item: items[id.rawValue], size: size, batchID: batchID)
                        }
                    }
                    while let (id, data, error) = await group.next() {
                        guard (try? grant.check()) != nil, !progress.isCancelled else {
                            group.cancelAll()
                            break
                        }
                        if error == nil {
                            let observed = items[id.rawValue]
                            do {
                                // The reason for a fallback (including a link or
                                // an absent entry) can also change while queued.
                                try await browser.withCurrentVersion(of: id.rawValue, version: observed?.contentVersion,
                                                                     kind: observed?.metadata.kind) {
                                    try grant.check()
                                    batch.deliver(id, data: data, error: nil)
                                }
                            } catch {
                                guard (try? grant.check()) != nil, !progress.isCancelled else {
                                    group.cancelAll()
                                    break
                                }
                                batch.deliver(id, data: nil, error: browseError(error, for: id))
                            }
                        } else {
                            batch.deliver(id, data: nil, error: error)
                        }
                        if let next = pending.next() {
                            _ = group.addTaskUnlessCancelled {
                                await self.thumbnailResult(next, item: items[next.rawValue], size: size, batchID: batchID)
                            }
                        }
                    }
                }
            }
        } completion: { _, result in
            switch result {
            case .success: batch.finish(nil)
            case .failure(let error): batch.finish(browseError(error, for: .workingSet))
            }
        }
        progress.cancellationHandler = { [weak batch] in
            request?.cancel()
            batch?.finish(CocoaError(.userCancelled))
        }
        return progress
    }

    private func thumbnailResult(
        _ id: NSFileProviderItemIdentifier, item: AndroidBrowseItem?, size: MediaThumbnail.Size, batchID: String
    ) async -> (NSFileProviderItemIdentifier, Data?, Error?) {
        guard let item, item.metadata.kind == .regularFile else { return (id, nil, nil) }
        do {
            let data = try await Self.thumbnailWorkers.run {
                try await withThrowingTaskGroup(of: Data?.self) { group in
                    group.addTask { try await self.thumbnail(item, size: size, batchID: batchID) }
                    group.addTask {
                        try await Task.sleep(for: .seconds(30))
                        throw ThumbnailDeadline.exceeded
                    }
                    defer { group.cancelAll() }
                    return try await group.next() ?? nil
                }
            }
            return (id, data, nil)
        } catch ADBFileError.receiveLimitExceeded {
            return (id, nil, nil)
        } catch ThumbnailDeadline.exceeded {
            return (id, nil, nil)
        } catch is CancellationError {
            return (id, nil, CocoaError(.userCancelled))
        } catch {
            return (id, nil, browseError(error, for: id))
        }
    }

    private func thumbnail(_ item: AndroidBrowseItem, size: MediaThumbnail.Size, batchID: String) async throws -> Data? {
        let start = ContinuousClock.now
        let browser = try browser.get()
        let url = try stagingURL(withExtension: item.filenameExtension)
        let bytes = ThumbnailBytes()
        var decoder = "none"
        var downloadMS = 0
        var decodeMS = 0
        var encodeMS = 0
        var encodedBytes = 0
        // Only remove this URL after the shared staging function reports
        // ownership. It deletes any incomplete stage before throwing.
        var ownsStage = false
        defer {
            if ownsStage {
                do { try FileManager.default.removeItem(at: url) }
                catch { Self.thumbnailLog.error("Could not remove a thumbnail original") }
            }
            #if DEBUG
            let stageRemoved = !FileManager.default.fileExists(atPath: url.path)
            Self.thumbnailLog.notice("item end id=\(batchID, privacy: .public) adb=\(bytes.count) staged=\(ownsStage) removed=\(stageRemoved) download_ms=\(downloadMS) decoder=\(decoder, privacy: .public) decode_ms=\(decodeMS) encode_ms=\(encodeMS) output=\(encodedBytes) total_ms=\(Self.milliseconds(since: start))")
            #endif
        }

        _ = try await browser.stageDownload(item.id, version: item.contentVersion, at: url,
                                            maximumBytes: Self.maximumThumbnailOriginalBytes) { received, _ in
            bytes.count = received
        }
        ownsStage = true
        downloadMS = Self.milliseconds(since: start)
        try ADBWorkAuthorization.current?.requireValid()
        try Task.checkCancellation()
        let decodeStart = ContinuousClock.now
        let frame = try await renderThumbnail(url, size)
        decodeMS = Self.milliseconds(since: decodeStart)
        try ADBWorkAuthorization.current?.requireValid()
        try Task.checkCancellation()
        let data = frame.flatMap { frame in
            decoder = frame.decoder
            let encodeStart = ContinuousClock.now
            defer { encodeMS = Self.milliseconds(since: encodeStart) }
            return MediaThumbnail.encode(frame, size: size)
        }
        // The file or its enclosing volume can change during local decoding.
        let current = try await browser.item(for: item.id)
        guard current.metadata.kind == .regularFile, current.contentVersion == item.contentVersion else {
            throw ADBFileError.contentsChanged
        }
        try Task.checkCancellation()
        encodedBytes = data?.count ?? 0
        return data
    }

    private static func milliseconds(since start: ContinuousClock.Instant) -> Int {
        let elapsed = start.duration(to: .now).components
        return Int(elapsed.seconds) * 1_000 + Int(elapsed.attoseconds / 1_000_000_000_000_000)
    }
}

/// Batch completion is independent of the worker lifetime. A per-item callback
/// already reserved before cancellation can finish before the terminal callback.
private final class ThumbnailBatch: @unchecked Sendable {
    private let lock = NSLock()
    private let progress: Progress
    private let perItem: (NSFileProviderItemIdentifier, Data?, Error?) -> Void
    private var completion: ((Error?) -> Void)?
    private var delivering = false
    private var outcome: Result<Void, Error>?

    init(progress: Progress, perItem: @escaping (NSFileProviderItemIdentifier, Data?, Error?) -> Void,
         completion: @escaping (Error?) -> Void) {
        self.progress = progress
        self.perItem = perItem
        self.completion = completion
    }

    func deliver(_ id: NSFileProviderItemIdentifier, data: Data?, error: Error?) {
        guard !progress.isCancelled else { return }
        let allowed = lock.withLock {
            guard completion != nil, outcome == nil else { return false }
            delivering = true
            return true
        }
        guard allowed else { return }
        if !progress.isCancelled {
            perItem(id, data, error)
            progress.completedUnitCount += 1
        }
        let pending = lock.withLock {
            delivering = false
            return takeCompletion()
        }
        pending?()
    }

    func finish(_ error: Error?) {
        let terminal = lock.withLock {
            guard outcome == nil else { return nil as (() -> Void)? }
            let failure = progress.isCancelled ? CocoaError(.userCancelled) : error
            outcome = failure.map { .failure($0) } ?? .success(())
            return takeCompletion()
        }
        terminal?()
    }

    /// Called under the lock. A reserved per-item delivery finishes first.
    private func takeCompletion() -> (() -> Void)? {
        guard !delivering, let completion, let outcome else { return nil }
        self.completion = nil
        return {
            switch outcome {
            case .success: completion(nil)
            case .failure(let error): completion(error)
            }
        }
    }
}

private enum ThumbnailDeadline: Error {
    case exceeded
}

/// The ADB stream updates the count on its own task. Debug logging reads it
/// after a successful stage or after the throwing stage has finished.
private final class ThumbnailBytes: @unchecked Sendable {
    private let lock = NSLock()
    private var received: UInt64 = 0

    var count: UInt64 {
        get { lock.withLock { received } }
        set { lock.withLock { received = newValue } }
    }
}

/// A process-wide limit covers overlapping system batches. A cancelled
/// waiter is removed without delaying or cancelling an independent request.
private actor ThumbnailWorkers {
    static let limit = 2
    private var available = limit
    private var waiting: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []

    func run<T: Sendable>(_ operation: @Sendable () async throws -> T) async throws -> T {
        try await acquire()
        defer { release() }
        try Task.checkCancellation()
        return try await operation()
    }

    private func acquire() async throws {
        if available > 0 {
            available -= 1
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { continuation in
                waiting.append((id, continuation))
            }
        } onCancel: {
            Task { await self.cancel(id) }
        }
    }

    private func release() {
        if waiting.isEmpty {
            available += 1
        } else {
            waiting.removeFirst().continuation.resume()
        }
    }

    private func cancel(_ id: UUID) {
        guard let index = waiting.firstIndex(where: { $0.id == id }) else { return }
        waiting.remove(at: index).continuation.resume(throwing: CancellationError())
    }
}
