import Foundation
import Darwin

/// A refused deletion needs the current item to restore it in Finder.
public struct AndroidDeleteRejected: Error, Sendable {
    public let item: AndroidBrowseItem
}

/// Serializes persistent cache writes and shares concurrent listings of one
/// directory. Listings of independent directories use independent sockets.
public actor AndroidStorageBrowser {
    private typealias Endpoint = DeviceFolderState.Endpoint
    private struct BoundRequest: Sendable {
        let storeURL: URL
        let endpoint: Endpoint
    }
    @TaskLocal private static var boundRequest: BoundRequest?

    private struct ScanKey: Hashable, Sendable {
        enum Target: Hashable, Sendable {
            case directory(String)
            case volumes(UUID)
        }
        let target: Target
        let endpoint: Endpoint
        let authorization = ADBWorkAuthorization.current.map(ObjectIdentifier.init)
    }
    private let browseStore: AndroidBrowseStore
    private let deviceStore: DeviceFolderStore
    private var state: AndroidBrowseState

    // A successful refresh can reconfirm a directory without changing Finder
    // anchors. In-flight lookups and listings need these independent observations.
    private struct DirectoryObservation {
        var listing = UUID()
        var access = UUID()
        var mutation = UUID()
        var childLookups: [Data: UUID] = [:]
        var requestedFollowUp = false
        var watchers = 0
        var publishedImport: PublishedImport?
    }

    // Kept only for overlapping observations. A reply that crossed another
    // mutation cannot be reconciled using evidence from this import alone.
    private struct PublishedImport {
        let item: AndroidBrowseItem
        let scope: ADBWriteScope
        let stage: AndroidPath
        let mutationsBeforeConfirmation: Set<UUID>
        let listingBeforeConfirmation: UUID
        let listingAfterConfirmation: UUID
        var reconciliation = UUID()
    }
    private var observedDirectories: [String: DirectoryObservation] = [:]
    private var followUpDirectories: Set<String> = []
    private struct WriteSlot: Sendable {
        let token = UUID()
        let device: UUID
        let folders: Set<AndroidPath>
        let subtree: AndroidPath?

        func overlaps(_ other: Self) -> Bool {
            !folders.isDisjoint(with: other.folders) ||
                other.folders.contains(where: contains) || folders.contains(where: other.contains)
        }

        private func contains(_ path: AndroidPath) -> Bool {
            subtree.map { path.components.starts(with: $0.components) } ?? false
        }
    }
    private var activeWrites: [UUID: [WriteSlot]] = [:]
    private struct Relocation {
        let item: AndroidBrowseItem
        let parents: Set<String>
    }
    private var activeRelocations: [String: Relocation] = [:]
    private var activeStages: [UUID: Set<AndroidPath>] = [:]

    private struct WaitingWrite {
        let slot: WriteSlot
        let continuation: CheckedContinuation<Void, Error>
    }
    // These are still-running File Provider calls waiting for a local transfer
    // slot. Releasing a slot never starts a new or previously completed call.
    private var waitingWrites: [UUID: [WaitingWrite]] = [:]

    private struct SharedScan {
        let generation: UUID
        let task: Task<Void, Never>
        var waiters: [UUID: CheckedContinuation<AndroidBrowseState.Snapshot, Error>]
    }
    private var scans: [ScanKey: SharedScan] = [:]

    public init(browseStore: AndroidBrowseStore, deviceStore: DeviceFolderStore) throws {
        self.browseStore = browseStore
        self.deviceStore = deviceStore
        var state = try browseStore.load()
        if state.migrateToStorageView() { try browseStore.save(state) }
        self.state = state
    }

    /// Pins related browser calls in one provider request, including child
    /// tasks, to the endpoint visible when the request starts.
    public nonisolated func withBoundServer<Result>(
        _ operation: () async throws -> Result
    ) async throws -> Result {
        try ADBWorkAuthorization.current?.requireValid()
        if Self.boundRequest?.storeURL == deviceStore.url { return try await operation() }
        let binding = BoundRequest(storeURL: deviceStore.url, endpoint: try deviceStore.load().endpoint)
        return try await Self.$boundRequest.withValue(binding) { try await operation() }
    }

    private func requestEndpoint() throws -> Endpoint {
        try ADBWorkAuthorization.current?.requireValid()
        try Task.checkCancellation()
        let state = try deviceStore.load()
        if let binding = Self.boundRequest, binding.storeURL == deviceStore.url {
            try binding.endpoint.check(state)
            return binding.endpoint
        }
        return state.endpoint
    }

    /// Selects metadata from the current eligible entry when a cache update
    /// supersedes this lookup's observation while its ADB requests are pending.
    public func item(for id: String) async throws -> AndroidBrowseItem {
        try await item(for: id, at: requestEndpoint())
    }

    private func item(for id: String, at endpoint: Endpoint) async throws -> AndroidBrowseItem {
        let (item, volume, fs) = try await resolve(id, at: endpoint)
        if item.id == volume.id { return item }
        guard !isRelocating(item) else { throw ADBFileError.deviceUnavailable }
        guard let anchor = state.lookupAnchor(for: item) else { throw ADBFileError.notFound }
        let observation = observeDirectory(item.parentID)
        defer { stopObservingDirectory(item.parentID) }
        try await validateParents(of: item, in: volume, using: fs, lookupAnchor: anchor)
        // Listing the folder itself confirms its kind and access, even if its
        // entry in the enclosing directory never changes.
        let folderProbe = item.metadata.kind == .directory ? observeDirectory(id) : nil
        defer { if folderProbe != nil { stopObservingDirectory(id) } }
        let metadata = try await inspectForBrowsing(item.path, mode: .itemLookup, in: volume, using: fs)?.metadata
        try Task.checkCancellation()
        guard !isRelocating(item) else { throw ADBFileError.deviceUnavailable }
        let devices = try deviceStore.load()
        try endpoint.check(devices)
        guard devices.current.folders.contains(where: { $0.id == item.deviceID }) else {
            throw ADBFileError.deviceUnavailable
        }
        // There is no suspension between checking the current cache and
        // selecting the result or publishing unsuperseded metadata.
        let current = try state.lookupState(for: item, since: anchor)
        let wouldRetireConfirmedFolder = metadata?.kind != .directory && accessWasConfirmed(to: id, since: folderProbe)
        let resolved: AndroidBrowseItem
        if current.superseded || observedDirectories[item.parentID]?.listing != observation.listing || wouldRetireConfirmedFolder {
            guard metadata != nil else { throw ADBFileError.notFound }
            resolved = state.applyingMountPolicy(to: current.item)
        } else {
            resolved = try recordLookup(metadata, for: item)
        }
        if metadata?.kind == .directory, resolved.metadata.kind == .directory { confirmListAccess(to: id) }
        return resolved
    }

    public func download(
        _ id: String, version: Data?, to file: FileHandle, maximumBytes: UInt64? = nil,
        progress: @escaping @Sendable (UInt64, UInt64?) -> Void
    ) async throws -> AndroidBrowseItem {
        let endpoint = try requestEndpoint()
        let (item, volume, fs) = try await resolve(id, at: endpoint)
        guard item.metadata.kind == .regularFile else { throw ADBFileError.notRegularFile }
        let requestedVersion = try version.map { requested in
            guard requested == item.contentVersion else { throw ADBFileError.contentsChanged }
            return item.metadata.contentVersion
        }
        try await validateParents(of: item, in: volume, using: fs)
        let metadata = try await fs.receive(item.path, to: file, version: requestedVersion,
                                            observedMetadata: item.bestKnownMetadata, maximumBytes: maximumBytes,
                                            progress: progress)
        try Task.checkCancellation()
        // A mount or parent can disappear while the stream is open. Recheck
        // the original generation before making the completed bytes available.
        let (current, currentVolume, currentFS) = try await resolve(id, at: endpoint)
        try await validateParents(of: current, in: currentVolume, using: currentFS)
        guard let current = state.item(for: id),
              current.bestKnownMetadata == item.bestKnownMetadata || current.bestKnownMetadata == metadata else {
            throw ADBFileError.contentsChanged
        }
        if let version {
            guard current.contentVersion == version, metadata.agreesWithObservation(current.bestKnownMetadata) else {
                throw ADBFileError.contentsChanged
            }
        }
        let downloaded = try recordLookup(metadata, for: current)
        if let version, downloaded.contentVersion != version { throw ADBFileError.contentsChanged }
        return downloaded
    }

    /// Creates an exclusive stage at a new URL. Ownership passes to the
    /// caller after a verified download and close. An error removes the stage.
    /// A byte ceiling applies even when the device cannot report an exact size.
    public func stageDownload(
        _ id: String, version: Data?, at url: URL, maximumBytes: UInt64? = nil,
        progress: @escaping @Sendable (UInt64, UInt64?) -> Void
    ) async throws -> AndroidBrowseItem {
        try Task.checkCancellation()
        try Data().write(to: url, options: .withoutOverwriting)
        do {
            let file = try FileHandle(forWritingTo: url)
            defer { try? file.close() }
            let item = try await download(id, version: version, to: file, maximumBytes: maximumBytes, progress: progress)
            try file.close()
            try Task.checkCancellation()
            return item
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    /// Creates a directory or imports a regular file in a current export.
    /// A dataless import can recover a matching item during reconciliation.
    /// An absent folder still needs an identity so Finder can import children.
    public func create(
        named filename: String, in parentID: String, kind: ADBFileMetadata.Kind,
        contents: URL?, mayAlreadyExist: Bool,
        progress: @escaping @Sendable (UInt64, UInt64) -> Void
    ) async throws -> AndroidBrowseItem? {
        let endpoint = try requestEndpoint()
        let name = try AndroidBrowseState.finderWriteName(filename)
        guard let queuedParent = state.item(for: parentID), queuedParent.metadata.kind == .directory else {
            throw ADBFileError.notDirectory
        }
        let slot = try await beginWrite(in: queuedParent)
        defer { endWrite(slot) }
        try Task.checkCancellation()
        let (parent, volume, fs) = try await resolve(parentID, at: endpoint)
        guard parent.path == queuedParent.path,
              parent.bestKnownMetadata.agreesWithDirectoryIdentity(queuedParent.bestKnownMetadata) else {
            throw ADBFileError.notDirectory
        }
        let listing = try await refreshDirectory(parent, using: fs, requiringStableIdentity: true)
        if let collision = state.collidingItem(named: filename, in: parentID) {
            if mayAlreadyExist, contents == nil, collision.metadata.kind == kind { return collision }
            throw AndroidWriteCollision(item: collision)
        }
        if mayAlreadyExist, contents == nil, kind == .regularFile { return nil }
        guard volume.isReadOnlyVolume != true else { throw ADBFileError.writePermissionDenied }
        let path = try parent.path.appending(name)
        let scope = try await writeScope(in: parent, volume: volume, using: fs, observedParent: listing.metadata)
        let importStart = kind == .regularFile ? observeDirectory(parentID) : nil
        defer { if importStart != nil { stopObservingDirectory(parentID) } }
        let stageID = UUID()
        let stage = kind == .regularFile ? try ADBFileSystem.uploadStage(in: parent.path, id: stageID) : nil
        let metadata: ADBFileMetadata
        do {
            switch kind {
            case .directory where contents == nil:
                metadata = try await fs.createDirectory(path, scope: scope)
            case .regularFile:
                guard let contents else { throw ADBFileError.notRegularFile }
                metadata = try await upload(path, in: parent, using: fs, scope: scope, contents: contents,
                                            stageID: stageID, progress: progress) {
                    try await self.checkWriteParent(parentID, at: endpoint)
                }
            default:
                throw ADBFileError.notRegularFile
            }
        } catch ADBFileError.destinationExists {
            _ = try? await refreshDirectory(parent, using: fs)
            if let collision = state.collidingItem(named: filename, in: parentID) {
                throw AndroidWriteCollision(item: collision)
            }
            throw ADBFileError.destinationExists
        }
        let id = state.identifier(in: volume, path: path)
        if let existing = state.item(for: id), !metadata.agreesWithObservation(existing.bestKnownMetadata) {
            guard kind == .regularFile else { throw ADBFileError.writeUnconfirmed }
            try await reconcileImport(metadata, observed: existing, scope: scope, using: fs)
        }
        guard let current = state.item(for: parentID),
              current.bestKnownMetadata.agreesWithDirectoryIdentity(scope.parentMetadata),
              state.volume(containing: current)?.id == volume.id else {
            throw ADBFileError.writeUnconfirmed
        }
        var updated = state
        let created = try updated.recordCreated(ADBDirectoryEntry(name: name, metadata: metadata), in: current)
        let beforeConfirmation = observedDirectories[parentID]
        try saveConfirmedWrite(updated, in: parentID)
        if let importStart, let stage, let beforeConfirmation, let confirmed = observedDirectories[parentID] {
            observedDirectories[parentID]?.publishedImport = PublishedImport(
                item: created, scope: scope, stage: stage,
                mutationsBeforeConfirmation: [importStart.mutation, stageID, beforeConfirmation.mutation],
                listingBeforeConfirmation: beforeConfirmation.listing, listingAfterConfirmation: confirmed.listing
            )
        }
        return created
    }

    private func reconcileImport(
        _ confirmed: ADBFileMetadata, observed cached: AndroidBrowseItem, scope: ADBWriteScope, using fs: ADBFileSystem
    ) async throws {
        // A listing may see the extractor's destination while it is still
        // being filled, even at its final length. A separate edit can look
        // similar. Check just this name and compare the full publication stamp.
        guard let anchor = state.lookupAnchor(for: cached),
              let live = try? await fs.inspectPublishedImport(cached.path, scope: scope),
              let parent = state.item(for: cached.parentID),
              parent.bestKnownMetadata.agreesWithDirectoryIdentity(scope.parentMetadata),
              let newer = try? state.lookupState(for: cached, since: anchor) else {
            throw ADBFileError.writeUnconfirmed
        }
        if newer.superseded {
            // A refresh published a different observation while stat was in
            // flight. The delayed reply must not replace that cache entry.
            guard confirmed.agreesWithObservation(newer.item.bestKnownMetadata) else {
                throw ADBFileError.writeUnconfirmed
            }
        }
        guard confirmed.agreesWithObservation(live) else {
            if !newer.superseded, live.kind == .regularFile {
                var updated = state
                _ = updated.recordLookup(live, for: newer.item)
                try saveConfirmedWrite(updated, in: cached.parentID)
            }
            // Finder must not associate the Mac upload with a later edit or
            // a different inode at the same path.
            throw ADBFileError.writeUnconfirmed
        }
    }

    /// Uses the URL owned by File Provider for the duration of this call.
    /// The caller can keep its unsynced copy when this operation throws.
    public func save(
        _ id: String, baseVersion: Data, contents: URL, proposedName: String? = nil, proposedParent: String? = nil,
        progress: @escaping @Sendable (UInt64, UInt64) -> Void
    ) async throws -> AndroidBrowseItem {
        let endpoint = try requestEndpoint()
        guard let deviceID = AndroidBrowseState.deviceID(ofEstablishedStorageSave: id, baseVersion: baseVersion) else {
            throw ADBFileError.writePermissionDenied
        }
        do {
            return try await saveExisting(id, baseVersion: baseVersion, contents: contents,
                                          proposedName: proposedName, proposedParent: proposedParent,
                                          at: endpoint, progress: progress)
        } catch ADBFileError.notFound, ADBFileError.notDirectory {
            // Returning noSuchItem can make File Provider remove the Mac edit.
            // Resolve the phone independently even if refresh retired the item
            // and its former ancestors from the persisted directory snapshots.
            try await missingSaveTarget(on: deviceID, at: endpoint)
        }
    }

    private func missingSaveTarget(on deviceID: UUID, at endpoint: Endpoint) async throws -> Never {
        let fs = try ADBFileSystem(deviceID: deviceID, store: deviceStore, endpoint: endpoint)
        _ = try await fs.resolveTransport(false)
        throw ADBFileError.saveConflict
    }

    private func saveExisting(
        _ id: String, baseVersion: Data, contents: URL, proposedName: String?, proposedParent: String?,
        at endpoint: Endpoint,
        progress: @escaping @Sendable (UInt64, UInt64) -> Void
    ) async throws -> AndroidBrowseItem {
        guard let queuedItem = state.item(for: id), let queuedParent = state.item(for: queuedItem.parentID) else {
            throw ADBFileError.notFound
        }
        let slot = try await beginWrite(in: queuedParent)
        defer { endWrite(slot) }
        try Task.checkCancellation()
        let (item, volume, fs) = try await resolve(id, at: endpoint)
        guard item.metadata.kind == .regularFile else { throw ADBFileError.saveConflict }
        guard proposedName.map({ $0 == item.filename }) ?? true,
              proposedParent.map({ $0 == item.parentID }) ?? true else {
            throw ADBFileError.writePermissionDenied
        }
        guard item.contentVersion == baseVersion else { throw ADBFileError.saveConflict }
        guard volume.isReadOnlyVolume != true else {
            throw ADBFileError.writePermissionDenied
        }
        guard item.parentID == queuedParent.id, let parent = state.item(for: item.parentID),
              parent.path == queuedParent.path,
              parent.bestKnownMetadata.agreesWithDirectoryIdentity(queuedParent.bestKnownMetadata) else {
            throw ADBFileError.notFound
        }
        let scope = try await writeScope(in: parent, volume: volume, using: fs)
        let metadata = try await upload(item.path, in: parent, using: fs, scope: scope, contents: contents,
                                        replacing: item.bestKnownMetadata,
                                        progress: progress) {
            let (current, mount, device) = try await self.resolve(id, at: endpoint)
            guard current.contentVersion == baseVersion, current.bestKnownMetadata.agreesWithObservation(item.bestKnownMetadata) else {
                throw ADBFileError.saveConflict
            }
            guard mount.isReadOnlyVolume != true else { throw ADBFileError.writePermissionDenied }
            try await self.validateParents(of: current, in: mount, using: device)
        }
        guard let current = state.item(for: id), state.volume(containing: current) != nil,
              current.contentVersion == baseVersion || metadata.agreesWithObservation(current.bestKnownMetadata) else {
            throw ADBFileError.writeUnconfirmed
        }
        var updated = state
        let lookup = updated.recordLookup(metadata, for: current)
        guard let saved = lookup.item else { throw ADBFileError.writeUnconfirmed }
        try saveConfirmedWrite(updated, in: item.parentID)
        return saved
    }

    private func checkWriteParent(_ id: String, at endpoint: Endpoint) async throws {
        let (parent, volume, fs) = try await resolve(id, at: endpoint)
        guard volume.isReadOnlyVolume != true else { throw ADBFileError.writePermissionDenied }
        try await validateParents(of: parent, in: volume, using: fs)
        _ = try await fs.checkListable(parent.path)
    }

    /// Confirms permanent removal of one Finder item and retires its cached
    /// subtree. The caller signals the returned parent after the callback.
    public func delete(_ id: String, baseVersion: Data, recursive: Bool) async throws -> String? {
        let endpoint = try requestEndpoint()
        guard let item = try await deletionCandidate(id, baseVersion: baseVersion, at: endpoint) else { return nil }
        if item.id == item.volumeID { throw AndroidDeleteRejected(item: state.applyingMountPolicy(to: item)) }
        guard let parent = state.item(for: item.parentID) else { throw ADBFileError.notFound }
        // A callback or a later browsing lookup can hide the row while a
        // deletion is in flight. Preserve its identity before suspending.
        let observation = AndroidBrowseState.DeletionObservation(item: item, parent: parent)
        if state.deletionObservation(for: id) != observation {
            var updated = state
            updated.rememberDeletion(observation)
            try save(updated)
        }
        do {
            return try await deleteExisting(id, baseVersion: baseVersion, recursive: recursive, at: endpoint)
        } catch ADBFileError.contentsChanged, ADBFileError.writePermissionDenied, ADBFileError.noPermission {
            throw AndroidDeleteRejected(item: try await self.item(for: id, at: endpoint))
        }
    }

    /// Resolve Finder's original ID, including one hidden by a denied lookup.
    /// A nil result acknowledges a genuinely unknown or confirmed retired ID.
    private func deletionCandidate(_ id: String, baseVersion: Data, at endpoint: Endpoint) async throws -> AndroidBrowseItem? {
        let cached = state.item(for: id)
        let evidence = state.deletionObservation(for: id)
        if let cached, evidence?.hiddenBeforeRequest != true { return cached }
        guard let observation = evidence else { return nil }
        let (parent, volume, fs) = try await resolve(observation.parent.id, at: endpoint)
        guard currentParent(matching: observation.parent) != nil, state.volume(containing: observation.item)?.id == volume.id else {
            throw ADBFileError.writeUnconfirmed
        }
        let inspected = try await inspectChild(at: observation.item.path, in: parent, volume: volume, using: fs)
        let prior = observation.item.bestKnownMetadata
        guard state.deletionObservation(for: id) == observation, state.item(for: id) == cached,
              state.item(for: id)?.bestKnownMetadata == cached?.bestKnownMetadata, currentParent(matching: observation.parent) != nil else {
            throw ADBFileError.writeUnconfirmed
        }
        var updated = state
        if let inspected, !inspected.metadata.provesReplacement(of: prior) {
            if inspected.listDenied, let cached {
                _ = updated.recordLookup(nil, for: cached)
                try saveChildLookup(updated, for: cached)
            }
            let observed = try inspected.requiringAccess().metadata
            let originalInode = observed.identifiesSameInode(as: prior)
            let mayResume = observation.hiddenBeforeRequest == true
            guard originalInode || (!mayResume && observed.agreesWithObservation(prior)),
                  let name = observation.item.path.components.last else { throw ADBFileError.writeUnconfirmed }
            let current = try updated.recordCreated(.init(name: name, metadata: observed), in: parent)
            guard current.id == id else { throw ADBFileError.writeUnconfirmed }
            try save(updated)
            // The recheck already supplies the current item for a stale base.
            // Retain the recovery observation until a matching request resumes.
            if mayResume, current.contentVersion == baseVersion { return current }
            throw AndroidDeleteRejected(item: current)
        }
        updated.recordDeletion(observation.item)
        try save(updated)
        return nil
    }

    private func deleteExisting(_ id: String, baseVersion: Data, recursive: Bool, at endpoint: Endpoint) async throws -> String? {
        let queued = try mutableItem(id)
        guard let parent = state.item(for: queued.parentID) else { throw ADBFileError.notFound }
        let slot = try await beginWrite(in: parent, removing: queued)
        defer { endWrite(slot) }
        guard try await deletionCandidate(id, baseVersion: baseVersion, at: endpoint) != nil else { return nil }
        let (item, volume, fs) = try await resolve(id, at: endpoint)
        guard item.path == queued.path, item.contentVersion == baseVersion,
              item.metadata.kind == queued.metadata.kind else { throw ADBFileError.contentsChanged }
        guard let current = state.item(for: parent.id), current.path == parent.path else { throw ADBFileError.notFound }
        let scope = try await writeScope(in: current, volume: volume, using: fs)
        try await fs.delete(item.path, expecting: item.bestKnownMetadata, scope: scope, recursive: recursive)
        let stillRepresentsDeletedItem = state.item(for: id).map {
            $0.path == item.path && $0.bestKnownMetadata.agreesWithObservation(item.bestKnownMetadata)
        } ?? true
        if stillRepresentsDeletedItem {
            var updated = state
            updated.recordDeletion(item)
            try saveConfirmedWrite(updated, in: parent.id)
        }
        return parent.id
    }

    /// Performs a metadata-only rename or move within one mounted volume and
    /// returns the directory identifiers whose change enumerators need a signal.
    public func move(
        _ id: String, baseVersion: Data, proposedName: String?, proposedParent: String?, requiringRegularFile: Bool = false
    ) async throws -> (item: AndroidBrowseItem, folders: [String]) {
        let endpoint = try requestEndpoint()
        do {
            return try await moveExisting(id, baseVersion: baseVersion, proposedName: proposedName,
                                          proposedParent: proposedParent, requiringRegularFile: requiringRegularFile, at: endpoint)
        } catch let failure as ADBFileError where requiringRegularFile && [.notFound, .notDirectory].contains(failure) {
            guard let deviceID = AndroidBrowseState.deviceID(ofEstablishedStorageSave: id, baseVersion: baseVersion) else {
                throw failure
            }
            try await missingSaveTarget(on: deviceID, at: endpoint)
        }
    }

    private func moveExisting(
        _ id: String, baseVersion: Data, proposedName: String?, proposedParent: String?, requiringRegularFile: Bool,
        at endpoint: Endpoint
    ) async throws -> (item: AndroidBrowseItem, folders: [String]) {
        let rename = try proposedName.map(AndroidBrowseState.finderWriteName)
        if state.item(for: id) == nil, let pending = state.pendingMove(for: id),
           pending.item.matchesMoveBase(baseVersion),
           (proposedParent ?? pending.source.id) == pending.destination.id,
           (rename ?? pending.item.path.components.last) == pending.path.components.last {
            // A previous listing could retire the source before the target
            // could be checked. Reconciling an exact folder never moves data.
            _ = try await snapshot(for: pending.destination.id, at: endpoint)
        }
        let queued = try mutableItem(id, requiringWritableVolume: false)
        if requiringRegularFile, queued.metadata.kind != .regularFile { throw ADBFileError.notRegularFile }
        let newParentID = proposedParent ?? queued.parentID
        guard let source = state.item(for: queued.parentID), let target = state.item(for: newParentID),
              target.metadata.kind == .directory else { throw ADBFileError.notDirectory }
        guard target.deviceID == queued.deviceID, target.volumeID == queued.volumeID else { throw ADBFileError.crossFilesystem }
        let slot = try await beginWrite(in: source, and: target, removing: queued)
        defer { endWrite(slot) }
        let (item, volume, fs) = try await resolve(id, at: endpoint)
        if requiringRegularFile, item.metadata.kind != .regularFile { throw ADBFileError.saveConflict }
        guard let destination = state.item(for: newParentID), state.volume(containing: destination)?.id == volume.id,
              let currentSource = state.item(for: item.parentID), let originalName = item.path.components.last else {
            throw ADBFileError.notFound
        }
        let name = rename ?? originalName
        let targetPath = try destination.path.appending(name)
        if targetPath == item.path {
            return (try await confirmMoveTarget(item, baseVersion: baseVersion, in: volume, using: fs), [])
        }
        guard item.path == queued.path, item.contentVersion == baseVersion,
              currentSource.path == source.path, destination.path == target.path else { throw ADBFileError.contentsChanged }
        guard !targetPath.components.starts(with: item.path.components) else { throw ADBFileError.invalidPath }
        guard volume.isReadOnlyVolume != true else { throw ADBFileError.writePermissionDenied }

        // The target listing can already contain the original inode after a
        // lost reply. Let the scoped shell distinguish that case from a clash.
        let targetScope = try await writeScope(in: destination, volume: volume, using: fs)
        let sourceScope = source.id == target.id ? targetScope : try await writeScope(in: currentSource, volume: volume, using: fs)
        if let collision = state.collidingItem(named: proposedName ?? item.filename, in: destination.id),
           collision.id != id, collision.path != targetPath {
            throw AndroidWriteCollision(item: collision)
        }
        guard state.item(for: id)?.path == item.path else { throw ADBFileError.contentsChanged }
        let parents: Set<String> = [source.id, target.id]
        activeRelocations[id] = Relocation(item: item, parents: parents)
        defer { activeRelocations[id] = nil }
        if item.bestKnownMetadata.inode != nil, item.bestKnownMetadata.filesystem != nil {
            let pending = AndroidBrowseState.PendingMove(item: item, source: currentSource, destination: destination, path: targetPath)
            if let previous = state.pendingMove(for: id), previous.path != targetPath {
                // Two unrelated targets cannot share the same outstanding
                // identity evidence. Confirm the original before replacing it.
                _ = try await confirmMoveTarget(item, baseVersion: baseVersion, in: volume, using: fs)
            }
            var updated = state
            updated.recordPendingMove(pending)
            try save(updated)
        }
        for parent in parents { observedDirectories[parent]?.mutation = UUID() }
        let metadata: ADBFileMetadata
        do {
            metadata = try await fs.move(item.path, to: targetPath, expecting: item.bestKnownMetadata,
                                         from: sourceScope, into: targetScope)
        } catch ADBFileError.destinationExists {
            try? forgetPendingMove(id)
            if let collision = state.collidingItem(named: proposedName ?? item.filename, in: destination.id), collision.id != id {
                throw AndroidWriteCollision(item: collision)
            }
            throw ADBFileError.destinationExists
        } catch let failure as ADBFileError where [ADBFileError.contentsChanged, .writePermissionDenied, .crossFilesystem,
                                                   .unsupportedMove].contains(failure) {
            try? forgetPendingMove(id)
            throw failure
        }
        let descendants = try await verifyMovedDirectory(at: targetPath, matching: metadata, recovering: state.pendingMove(for: id), using: fs)
        guard let visibleDestination = state.item(for: destination.id), visibleDestination.path == destination.path,
              state.volume(containing: visibleDestination)?.id == volume.id,
              state.item(for: id)?.path == item.path else { throw ADBFileError.writeUnconfirmed }
        var updated = state
        let moved = try updated.recordMove(item, to: visibleDestination, name: name, metadata: metadata, verifiedDescendants: descendants)
        try saveConfirmedWrite(updated, in: parents)
        return (moved, parents.sorted())
    }

    private func confirmMoveTarget(
        _ item: AndroidBrowseItem, baseVersion: Data, in volume: AndroidBrowseItem, using fs: ADBFileSystem
    ) async throws -> AndroidBrowseItem {
        guard item.matchesMoveBase(baseVersion) else { throw ADBFileError.contentsChanged }
        try await validateParents(of: item, in: volume, using: fs)
        let observed = try await fs.visibleMetadata(for: item.path)
        try Task.checkCancellation()
        guard let current = state.item(for: item.id), current.path == item.path,
              state.volume(containing: current)?.id == volume.id, current.matchesMoveBase(baseVersion) else {
            throw ADBFileError.contentsChanged
        }
        let expected = current.bestKnownMetadata
        guard observed.agreesWithObservation(expected) ||
                (expected.kind == .directory && observed.identifiesSameInode(as: expected)) else {
            throw ADBFileError.contentsChanged
        }
        return state.applyingMountPolicy(to: current)
    }

    private func forgetPendingMove(_ id: String) throws {
        guard state.pendingMove(for: id) != nil else { return }
        var updated = state
        updated.clearPendingMove(for: id)
        try save(updated)
    }

    private func isRelocating(_ item: AndroidBrowseItem) -> Bool {
        activeRelocations.values.contains { relocation in
            relocation.item.deviceID == item.deviceID &&
                (relocation.parents.contains(item.id) || item.path.components.starts(with: relocation.item.path.components))
        }
    }

    private func mutableItem(_ id: String, requiringWritableVolume: Bool = true) throws -> AndroidBrowseItem {
        guard let item = state.item(for: id) else { throw ADBFileError.notFound }
        guard let volume = state.volume(containing: item), id != volume.id,
              item.metadata.kind == .directory || item.metadata.kind == .regularFile else {
            throw ADBFileError.writePermissionDenied
        }
        if requiringWritableVolume, volume.isReadOnlyVolume == true { throw ADBFileError.writePermissionDenied }
        return item
    }

    private func writeScope(
        in parent: AndroidBrowseItem, volume: AndroidBrowseItem, using fs: ADBFileSystem,
        observedParent: ADBFileMetadata? = nil
    ) async throws -> ADBWriteScope {
        let observation: ADBFileMetadata
        if let observedParent {
            observation = observedParent
        } else if parent.id == volume.id {
            observation = volume.bestKnownMetadata
        } else {
            try await validateParents(of: parent, in: volume, using: fs)
            observation = try await fs.checkListable(parent.path)
        }
        guard observation.agreesWithDirectoryIdentity(parent.bestKnownMetadata),
              let current = state.item(for: parent.id),
              current.bestKnownMetadata.agreesWithDirectoryIdentity(parent.bestKnownMetadata),
              let currentVolume = state.volume(containing: current), currentVolume.id == volume.id else {
            throw ADBFileError.notDirectory
        }
        guard currentVolume.isReadOnlyVolume != true else { throw ADBFileError.writePermissionDenied }
        let expectedParent = observation.filesystem != nil ? observation : parent.bestKnownMetadata
        return ADBWriteScope(volume: volume.path, volumeMetadata: volume.bestKnownMetadata, parentMetadata: expectedParent)
    }

    private func upload(
        _ path: AndroidPath, in parent: AndroidBrowseItem, using fs: ADBFileSystem, scope: ADBWriteScope,
        contents: URL, replacing base: ADBFileMetadata? = nil, stageID: UUID = UUID(),
        progress: @escaping @Sendable (UInt64, UInt64) -> Void,
        revalidate: @escaping @Sendable () async throws -> Void
    ) async throws -> ADBFileMetadata {
        guard contents.isFileURL else { throw ADBFileError.notRegularFile }
        let fd = contents.withUnsafeFileSystemRepresentation {
            guard let path = $0 else { return Int32(-1) }
            return Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        }
        guard fd >= 0 else { throw CocoaError(.fileReadNoPermission) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var attributes = stat()
        guard fstat(fd, &attributes) == 0, attributes.st_mode & S_IFMT == S_IFREG, attributes.st_size >= 0 else {
            throw ADBFileError.notRegularFile
        }
        let stage = try ADBFileSystem.uploadStage(in: parent.path, id: stageID)
        activeStages[parent.deviceID, default: []].insert(stage)
        observedDirectories[parent.id]?.mutation = stageID
        observedDirectories[parent.id]?.publishedImport = nil
        defer {
            activeStages[parent.deviceID]?.remove(stage)
            if activeStages[parent.deviceID]?.isEmpty == true { activeStages.removeValue(forKey: parent.deviceID) }
            observedDirectories[parent.id]?.mutation = UUID()
        }
        return try await fs.upload(path, from: file, size: UInt64(attributes.st_size),
                                   modificationTime: UInt32(clamping: attributes.st_mtimespec.tv_sec), replacing: base,
                                   stageID: stageID, scope: scope, revalidate: revalidate, progress: progress)
    }

    private func beginWrite(
        in parent: AndroidBrowseItem, and other: AndroidBrowseItem? = nil, removing item: AndroidBrowseItem? = nil
    ) async throws -> WriteSlot {
        let slot = WriteSlot(device: parent.deviceID, folders: [parent.path, other?.path ?? parent.path],
                             subtree: item?.metadata.kind == .directory ? item?.path : nil)
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { continuation in
                waitingWrites[parent.deviceID, default: []].append(
                    WaitingWrite(slot: slot, continuation: continuation)
                )
                admitWaitingWrites(on: parent.deviceID)
            }
        } onCancel: {
            Task { await self.cancelWaitingWrite(slot.token, on: slot.device) }
        }
        return slot
    }

    private func endWrite(_ slot: WriteSlot) {
        activeWrites[slot.device]?.removeAll { $0.token == slot.token }
        if activeWrites[slot.device]?.isEmpty == true { activeWrites.removeValue(forKey: slot.device) }
        admitWaitingWrites(on: slot.device)
    }

    private func admitWaitingWrites(on deviceID: UUID) {
        var active = activeWrites[deviceID] ?? []
        guard var waiting = waitingWrites[deviceID] else { return }
        while active.count < 2, let next = waiting.firstIndex(where: { request in !active.contains { $0.overlaps(request.slot) } }) {
            let write = waiting.remove(at: next)
            active.append(write.slot)
            write.continuation.resume()
        }
        activeWrites[deviceID] = active
        waitingWrites[deviceID] = waiting.isEmpty ? nil : waiting
    }

    private func cancelWaitingWrite(_ token: UUID, on deviceID: UUID) {
        guard var waiting = waitingWrites[deviceID], let index = waiting.firstIndex(where: { $0.slot.token == token }) else { return }
        let cancelled = waiting.remove(at: index)
        waitingWrites[deviceID] = waiting.isEmpty ? nil : waiting
        cancelled.continuation.resume(throwing: CancellationError())
    }

    private func saveConfirmedWrite(_ updated: AndroidBrowseState, in parentID: String) throws {
        try saveConfirmedWrite(updated, in: [parentID])
    }

    private func saveConfirmedWrite(_ updated: AndroidBrowseState, in parents: Set<String>) throws {
        do { try save(updated) }
        catch { throw ADBFileError.writeUnconfirmed }
        for parent in parents {
            observedDirectories[parent]?.mutation = UUID()
            observedDirectories[parent]?.listing = UUID()
            observedDirectories[parent]?.publishedImport = nil
        }
    }

    /// Captures the versions currently published to Finder without device I/O.
    /// As with the normal fetch path, staging must revalidate access and version.
    public func publishedItems(for ids: [String]) -> [String: AndroidBrowseItem] {
        var items: [String: AndroidBrowseItem] = [:]
        for id in ids {
            items[id] = state.item(for: id)
        }
        return items
    }

    /// Performs a synchronous handoff if the captured kind and version are still
    /// published. A nil version requires the ID to still have no browse entry.
    /// Callers returning content must validate its remote source first.
    public func withCurrentVersion(
        of id: String, version: Data?, kind: ADBFileMetadata.Kind? = .regularFile,
        perform handoff: @Sendable () throws -> Void
    ) throws {
        try Task.checkCancellation()
        _ = try requestEndpoint()
        if let item = state.item(for: id) {
            guard state.volume(containing: item) != nil else { throw ADBFileError.notFound }
            guard item.metadata.kind == kind, item.contentVersion == version else {
                throw ADBFileError.contentsChanged
            }
            guard try deviceStore.load().current.folders.contains(where: { $0.id == item.deviceID }) else {
                throw ADBFileError.deviceUnavailable
            }
        } else if version != nil {
            throw ADBFileError.notFound
        }
        try handoff()
    }

    private func recordLookup(_ metadata: ADBFileMetadata?, for item: AndroidBrowseItem) throws -> AndroidBrowseItem {
        var updated = state
        let lookup = updated.recordLookup(metadata, for: item)
        if lookup.changed { try saveChildLookup(updated, for: item) }
        guard let resolved = lookup.item else { throw ADBFileError.notFound }
        return resolved
    }

    private func saveChildLookup(_ updated: AndroidBrowseState, for item: AndroidBrowseItem) throws {
        try save(updated)
        if let name = item.path.components.last {
            observedDirectories[item.parentID]?.childLookups[name] = UUID()
        }
    }

    private func requestFollowUp(in id: String) {
        guard observedDirectories[id]?.requestedFollowUp == false else { return }
        observedDirectories[id]?.requestedFollowUp = true
        followUpDirectories.insert(id)
    }

    /// Consumes the follow-up after the current enumeration has completed.
    /// A nil directory selects the working set's affected folders.
    public func takeFollowUpRefreshes(for directory: String?) -> (folders: [String], workingSet: Bool) {
        let listing = Set(scans.keys.compactMap { key -> String? in
            if case .directory(let id) = key.target { return id }
            return nil
        })
        let ready = followUpDirectories.filter { (directory == nil || directory == $0) && !listing.contains($0) }
        followUpDirectories.subtract(ready)
        return (ready.sorted(), !ready.isEmpty && (directory == nil || state.currentWorkingSetAnchor != nil))
    }

    public func snapshot(for id: String) async throws -> AndroidBrowseState.Snapshot {
        try await snapshot(for: id, at: requestEndpoint())
    }

    private func snapshot(for id: String, at endpoint: Endpoint) async throws -> AndroidBrowseState.Snapshot {
        try endpoint.check(deviceStore.load())
        return try await sharedScan(.init(target: .directory(id), endpoint: endpoint)) {
            try await self.refresh(id, at: endpoint)
        }
    }

    public func changes(for id: String, from anchor: UUID) async throws -> AndroidBrowseState.Changes? {
        let endpoint = try requestEndpoint()
        _ = try await snapshot(for: id, at: endpoint)
        try endpoint.check(deviceStore.load())
        return state.changes(for: id, from: anchor)
    }

    public func refreshWorkingSet(from anchor: UUID? = nil) async throws -> (
        DeviceFolderState, AndroidBrowseState.Snapshot, AndroidBrowseState.Changes?
    ) {
        let endpoint = try requestEndpoint()
        let initial = try deviceStore.load()
        try endpoint.check(initial)
        let active = Set(initial.current.folders.map(\.id))
        var checked: [UUID: ADBFileSystem] = [:]
        for deviceID in active {
            do {
                let fs = try ADBFileSystem(deviceID: deviceID, store: deviceStore, endpoint: endpoint)
                _ = try await refreshVolumes(on: deviceID, using: fs)
                checked[deviceID] = fs
            } catch ADBFileError.deviceUnavailable {
                // A tracker-confirmed disconnect removes the phone from the
                // working set. A failed request while it is listed is an error.
                let current = try deviceStore.load()
                try endpoint.check(current)
                guard !current.current.folders.contains(where: { $0.id == deviceID }) else {
                    throw ADBFileError.deviceUnavailable
                }
            }
        }
        for id in state.visitedDirectories(on: Set(checked.keys)) {
            try Task.checkCancellation()
            guard let item = state.item(for: id), let fs = checked[item.deviceID], state.volume(containing: item) != nil else { continue }
            do {
                _ = try await refreshDirectory(item, using: fs)
            } catch ADBFileError.notFound {
                // The branch was retired while proving its visibility.
            }
        }
        let devices = try deviceStore.load()
        try endpoint.check(devices)
        var updated = state
        let visibleDevices = Set(devices.current.folders.map(\.id)).intersection(checked.keys)
        let snapshot = updated.recordWorkingSet(on: visibleDevices)
        if state.currentWorkingSetAnchor != snapshot.anchor { try save(updated) }
        return (devices, snapshot, updated.workingSetChanges(from: anchor))
    }

    private func refresh(_ id: String, at endpoint: Endpoint) async throws -> AndroidBrowseState.Snapshot {
        let initial = try deviceStore.load()
        try endpoint.check(initial)
        let devices = initial.current.folders
        if let device = devices.first(where: { AndroidBrowseState.identifier(deviceID: $0.id) == id }) {
            let fs = try ADBFileSystem(deviceID: device.id, store: deviceStore, endpoint: endpoint)
            return try await refreshVolumes(on: device.id, using: fs)
        }
        if let deviceID = state.visitedDirectories[id], AndroidBrowseState.identifier(deviceID: deviceID) == id {
            throw ADBFileError.deviceUnavailable
        }
        let (item, _, fs) = try await resolve(id, at: endpoint)
        return try await refreshDirectory(item, using: fs).snapshot
    }

    private func resolve(_ id: String, at endpoint: Endpoint) async throws -> (AndroidBrowseItem, AndroidBrowseItem, ADBFileSystem) {
        // Reject ids from the former Android-root tree before opening a socket.
        guard let cached = state.item(for: id), state.volume(containing: cached) != nil else { throw ADBFileError.notFound }
        let fs = try ADBFileSystem(deviceID: cached.deviceID, store: deviceStore, endpoint: endpoint)
        _ = try await refreshVolumes(on: cached.deviceID, using: fs)
        try Task.checkCancellation()
        try endpoint.check(deviceStore.load())
        guard let item = state.item(for: id), let volume = state.volume(containing: item) else { throw ADBFileError.notFound }
        return (item, volume, fs)
    }

    private func refreshVolumes(on deviceID: UUID, using fs: ADBFileSystem) async throws -> AndroidBrowseState.Snapshot {
        try await sharedScan(.init(target: .volumes(deviceID), endpoint: fs.endpoint)) {
            try await self.scanVolumes(on: deviceID, using: fs)
        }
    }

    /// Cancel the scan when its last client leaves. A new awake session never
    /// joins a scan created by an earlier grant, even on the same endpoint.
    private func sharedScan(
        _ key: ScanKey, operation: @escaping @Sendable () async throws -> AndroidBrowseState.Snapshot
    ) async throws -> AndroidBrowseState.Snapshot {
        let waiter = UUID()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try ADBWorkAuthorization.current?.requireValid()
            return try await withCheckedThrowingContinuation { continuation in
                if scans[key] != nil {
                    scans[key]?.waiters[waiter] = continuation
                    return
                }
                let task = Task {
                    let result: Result<AndroidBrowseState.Snapshot, Error>
                    do { result = .success(try await operation()) }
                    catch { result = .failure(error) }
                    // A cancelled last waiter can already have started a new scan.
                    guard scans[key]?.generation == waiter, let scan = scans.removeValue(forKey: key) else { return }
                    for client in scan.waiters.values { client.resume(with: result) }
                }
                scans[key] = SharedScan(generation: waiter, task: task, waiters: [waiter: continuation])
            }
        } onCancel: {
            Task { await self.cancelScanWaiter(waiter, in: key) }
        }
    }

    private func cancelScanWaiter(_ waiter: UUID, in key: ScanKey) {
        guard let client = scans[key]?.waiters.removeValue(forKey: waiter) else { return }
        if scans[key]?.waiters.isEmpty == true {
            scans.removeValue(forKey: key)?.task.cancel()
        }
        client.resume(throwing: CancellationError())
    }

    private func scanVolumes(on deviceID: UUID, using fs: ADBFileSystem) async throws -> AndroidBrowseState.Snapshot {
        var mounts: [(volume: ADBStorageVolume, metadata: ADBFileMetadata)] = []
        for candidate in try await fs.storageVolumes() {
            try Task.checkCancellation()
            if let metadata = try await visible({ try await fs.checkListable(candidate.path) }) {
                mounts.append((candidate, metadata))
            }
        }
        try Task.checkCancellation()
        try fs.endpoint.check(deviceStore.load())
        let parent = AndroidBrowseState.identifier(deviceID: deviceID)
        var updated = state
        let snapshot = updated.recordVolumes(for: deviceID, mounts: mounts)
        if state.changes(for: parent, from: snapshot.anchor) == nil { try save(updated) }
        return snapshot
    }

    private func refreshDirectory(
        _ item: AndroidBrowseItem, using fs: ADBFileSystem, requiringStableIdentity: Bool = false
    ) async throws -> (snapshot: AndroidBrowseState.Snapshot, metadata: ADBFileMetadata) {
        guard item.metadata.kind == .directory else { throw ADBFileError.notDirectory }
        guard let volume = state.volume(containing: item) else { throw ADBFileError.notFound }
        if isRelocating(item) { return try retainedListing(for: item) }
        let observation = observeDirectory(item.id)
        defer { stopObservingDirectory(item.id) }
        try await validateParents(of: item, in: volume, using: fs)
        let listing = try await inspectForBrowsing(item.path, mode: .children, in: volume, using: fs)
        try fs.endpoint.check(deviceStore.load())
        if let current = state.item(for: item.id), current.path != item.path || isRelocating(item) {
            return try retainedListing(for: current)
        }
        guard let listing else {
            _ = try recordLookup(nil, for: item)
            throw ADBFileError.notFound
        }
        if requiringStableIdentity, !listing.metadata.agreesWithDirectoryIdentity(item.bestKnownMetadata) {
            throw ADBFileError.notDirectory
        }
        confirmListAccess(to: item.id)
        var entries: [ADBDirectoryEntry] = []
        for entry in listing.entries {
            try Task.checkCancellation()
            guard entry.metadata.kind != .unknown else { continue }
            let child = try item.path.appending(entry.name)
            if activeStages[item.deviceID]?.contains(child) == true { continue }
            if let published = observedDirectories[item.id]?.publishedImport,
               published.mutationsBeforeConfirmation.contains(observation.mutation), published.stage == child { continue }
            if entry.metadata.kind == .directory {
                guard let checked = try await inspectForBrowsing(child, mode: .directoryProbe, in: volume, using: fs) else { continue }
                confirmListAccess(to: state.identifier(in: volume, path: child))
                let metadata = checked.metadata.directoryStat(forLegacyListing: entry.metadata) ?? entry.metadata
                entries.append(.init(name: entry.name, metadata: metadata))
            } else {
                entries.append(entry)
            }
        }
        try fs.endpoint.check(deviceStore.load())
        guard let current = state.item(for: item.id), current.metadata.kind == .directory,
              state.volume(containing: current) != nil else { throw ADBFileError.notFound }
        if current.path != item.path || isRelocating(item) { return try retainedListing(for: current) }
        let latest = observedDirectories[item.id]
        let crossedMutation = observation.mutation != latest?.mutation
        let crossedImportRecheck = observation.publishedImport?.reconciliation != latest?.publishedImport?.reconciliation
        if (crossedMutation || crossedImportRecheck), state.currentSnapshot(for: item.id) != nil {
            let reconciled = try await reconcileDelayedImport(
                in: current, listing: listing.metadata, entries: entries, started: observation, using: fs
            )
            return (reconciled, listing.metadata)
        }
        try await reconcilePendingMoves(observedIn: current, metadata: listing.metadata, entries: entries, using: fs)
        try fs.endpoint.check(deviceStore.load())
        return (try publishDirectory(entries, in: current), listing.metadata)
    }

    private func reconcilePendingMoves(
        observedIn directory: AndroidBrowseItem, metadata: ADBFileMetadata, entries: [ADBDirectoryEntry], using fs: ADBFileSystem
    ) async throws {
        for pending in state.pendingMoves(in: directory.id) {
            guard activeRelocations[pending.item.id] == nil,
                  let volume = state.volume(containing: pending.source), volume.id == pending.item.volumeID,
                  let source = currentParent(matching: pending.source), let destination = currentParent(matching: pending.destination),
                  metadata.agreesWithDirectoryIdentity(directory.id == source.id ? pending.source.bestKnownMetadata
                                                       : pending.destination.bestKnownMetadata),
                  let formerName = pending.item.path.components.last, let newName = pending.path.components.last else { continue }
            let expected = pending.item.bestKnownMetadata
            let started = observedDirectories[directory.id]
            let arrived: ADBFileMetadata?
            let former: ADBFileMetadata?
            if directory.id == destination.id {
                arrived = entries.first(where: { $0.name == newName })?.metadata
                guard arrived?.identifiesSameInode(as: expected) == true else { continue }
                former = source.id == directory.id ? entries.first(where: { $0.name == formerName })?.metadata
                    : try await observedChild(at: pending.item.path, in: source, volume: volume, using: fs)
            } else {
                former = entries.first(where: { $0.name == formerName })?.metadata
                guard former?.identifiesSameInode(as: expected) != true else { continue }
                arrived = try await observedChild(at: pending.path, in: destination, volume: volume, using: fs)
            }
            let sourceWasVacated = former.map {
                $0.filesystem != nil && $0.inode != nil && !$0.identifiesSameInode(as: expected)
            } ?? true
            let confirmed = arrived.map { $0.identifiesSameInode(as: expected) && $0.agreesAfterMove(with: expected) } == true && sourceWasVacated
            let descendants = confirmed ? try await verifyMovedDirectory(at: pending.path, matching: expected, recovering: pending, using: fs) : [:]
            try Task.checkCancellation()
            guard observedDirectories[directory.id]?.mutation == started?.mutation,
                  observedDirectories[directory.id]?.listing == started?.listing,
                  observedDirectories[directory.id]?.childLookups == started?.childLookups,
                  state.pendingMove(for: pending.item.id) == pending, activeRelocations[pending.item.id] == nil,
                  currentParent(matching: pending.source) != nil, let destination = currentParent(matching: pending.destination) else {
                // The caller must not publish the older listing after another
                // request settled or changed this same move.
                throw ADBFileError.contentsChanged
            }
            guard confirmed, let arrived else { continue }
            var updated = state
            _ = try updated.recordMove(pending.item, to: destination, name: newName, metadata: arrived, verifiedDescendants: descendants)
            try saveConfirmedWrite(updated, in: [source.id, destination.id])
        }
    }

    /// Shell stat identifies a relocated directory even when adbd cannot list it.
    /// Check Finder visibility before publication, then recover eligible children
    /// in parent-first order when a previous lookup retired their rows.
    private func verifyMovedDirectory(
        at path: AndroidPath, matching expected: ADBFileMetadata, recovering move: AndroidBrowseState.PendingMove?, using fs: ADBFileSystem
    ) async throws -> [String: ADBFileMetadata] {
        guard expected.kind == .directory else { return [:] }
        let root = try await fs.checkListable(path)
        guard root.agreesWithDirectoryIdentity(expected) else { throw ADBFileError.contentsChanged }
        guard let move, let retired = move.retiredDescendants, !retired.isEmpty else { return [:] }
        guard root.identifiesSameInode(as: move.item.bestKnownMetadata) else { throw ADBFileError.contentsChanged }
        var directories: Set<String> = [move.item.id]
        var verified: [String: ADBFileMetadata] = [:]
        for child in retired where directories.contains(child.parentID) {
            let path = child.path.rebased(from: move.item.path, to: move.path)
            if let live = try await visible({ try await fs.visibleMetadata(for: path) }),
               live.identifiesSameInode(as: child.bestKnownMetadata) {
                verified[child.id] = live
                if live.kind == .directory { directories.insert(child.id) }
            }
        }
        return verified
    }

    private func currentParent(matching previous: AndroidBrowseItem) -> AndroidBrowseItem? {
        guard let current = state.item(for: previous.id), current.path == previous.path,
              state.volume(containing: current)?.id == previous.volumeID,
              current.bestKnownMetadata.agreesWithDirectoryIdentity(previous.bestKnownMetadata) else { return nil }
        return current
    }

    private func observedChild(
        at path: AndroidPath, in parent: AndroidBrowseItem, volume: AndroidBrowseItem, using fs: ADBFileSystem
    ) async throws -> ADBFileMetadata? {
        try await inspectChild(at: path, in: parent, volume: volume, using: fs)?.requiringAccess().metadata
    }

    private func inspectChild(
        at path: AndroidPath, in parent: AndroidBrowseItem, volume: AndroidBrowseItem, using fs: ADBFileSystem
    ) async throws -> ADBFileSystem.Inspection? {
        try await validateParents(of: parent, in: volume, using: fs)
        let metadata = try await fs.checkListable(parent.path)
        guard metadata.agreesWithDirectoryIdentity(parent.bestKnownMetadata) else { throw ADBFileError.contentsChanged }
        do { return try await fs.inspect(path, mode: .itemLookup) }
        catch ADBFileError.notFound { return nil }
    }

    private func retainedListing(for directory: AndroidBrowseItem) throws -> (AndroidBrowseState.Snapshot, ADBFileMetadata) {
        guard let snapshot = state.currentSnapshot(for: directory.id) else { throw ADBFileError.deviceUnavailable }
        requestFollowUp(in: directory.id)
        return (snapshot, directory.bestKnownMetadata)
    }

    private func reconcileDelayedImport(
        in directory: AndroidBrowseItem, listing: ADBFileMetadata, entries: [ADBDirectoryEntry],
        started: DirectoryObservation, using fs: ADBFileSystem
    ) async throws -> AndroidBrowseState.Snapshot {
        let id = directory.id
        guard let snapshot = state.currentSnapshot(for: id) else { throw ADBFileError.notFound }
        guard let observation = observedDirectories[id], let published = observation.publishedImport,
              started.mutation == observation.mutation || published.mutationsBeforeConfirmation.contains(started.mutation),
              listing.agreesWithDirectoryIdentity(published.scope.parentMetadata),
              directory.bestKnownMetadata.agreesWithDirectoryIdentity(published.scope.parentMetadata),
              let volume = state.volume(containing: directory), volume.id == published.item.volumeID,
              let name = published.item.path.components.last,
              let cached = state.item(for: published.item.id) else {
            requestFollowUp(in: id)
            return snapshot
        }

        let confirmed = published.item.bestKnownMetadata
        // An agreeing reply needs no recheck. Keep any newer per-item
        // observation already in the cache.
        var target: ADBFileMetadata? = cached.bestKnownMetadata
        let agreesWithPublication = entries.first(where: { $0.name == name }).map {
            $0.metadata.mode == confirmed.mode && confirmed.agreesWithObservation($0.metadata)
        } ?? false
        if !agreesWithPublication {
            let reply: Result<ADBFileMetadata?, Error>
            do {
                let live = try await fs.inspectPublishedImport(cached.path, scope: published.scope)
                if live.kind == .directory {
                    // A directory that replaced the file still needs the
                    // ordinary visibility proof before Finder can see it.
                    let checked = try await inspectForBrowsing(cached.path, mode: .directoryProbe, in: volume, using: fs)
                    reply = .success(checked?.metadata.agreesWithDirectoryIdentity(live) == true ? live : nil)
                } else {
                    reply = .success(live)
                }
            } catch ADBFileError.notFound, ADBFileError.noPermission, ADBFileError.writePermissionDenied {
                reply = .success(nil)
            } catch {
                reply = .failure(error)
            }
            try Task.checkCancellation()
            guard let latest = state.currentSnapshot(for: id),
                  let current = state.item(for: id), state.volume(containing: current)?.id == published.item.volumeID else {
                throw ADBFileError.notFound
            }
            guard observedDirectories[id]?.mutation == observation.mutation,
                  observedDirectories[id]?.listing == observation.listing,
                  observedDirectories[id]?.publishedImport?.reconciliation == published.reconciliation,
                  current.bestKnownMetadata.agreesWithDirectoryIdentity(published.scope.parentMetadata),
                  let checked = try? state.lookupState(for: cached, since: snapshot.anchor), !checked.superseded else {
                requestFollowUp(in: id)
                return latest
            }
            target = try reply.get()
        }

        guard let latest = state.currentSnapshot(for: id), let current = state.item(for: id) else { throw ADBFileError.notFound }
        let result: AndroidBrowseState.Snapshot
        if started.listing == published.listingBeforeConfirmation, observation.listing == published.listingAfterConfirmation {
            let lookups = observedDirectories[id]?.childLookups ?? [:]
            // Only the names looked up since the listing started can have
            // newer per-item evidence. Other siblings still use the listing.
            let protected = Set(lookups.keys.filter { $0 != name && lookups[$0] != started.childLookups[$0] })
            let newer = latest.items.compactMap { item -> ADBDirectoryEntry? in
                guard let name = item.path.components.last, protected.contains(name) else { return nil }
                return ADBDirectoryEntry(name: name, metadata: item.metadata)
            }
            let listedProtected = Dictionary(uniqueKeysWithValues: entries.filter { protected.contains($0.name) }
                .map { ($0.name, $0.metadata) })
            if listedProtected != Dictionary(uniqueKeysWithValues: newer.map { ($0.name, $0.metadata) }) {
                requestFollowUp(in: id)
            }
            var reconciled = entries.filter {
                $0.name != name && $0.name != published.stage.components.last && !protected.contains($0.name)
            }
            reconciled += newer
            if let target { reconciled.append(ADBDirectoryEntry(name: name, metadata: target)) }
            result = try publishDirectory(reconciled, in: current)
        } else {
            requestFollowUp(in: id)
            var updated = state
            if updated.recordLookup(target, for: cached).changed { try saveChildLookup(updated, for: cached) }
            result = state.currentSnapshot(for: id) ?? latest
        }
        // A listing begun after publication can also outlive this stat. Keep
        // it from restoring an older value for the same target.
        if !agreesWithPublication { observedDirectories[id]?.publishedImport?.reconciliation = UUID() }
        return result
    }

    private func publishDirectory(_ entries: [ADBDirectoryEntry], in current: AndroidBrowseItem) throws -> AndroidBrowseState.Snapshot {
        var updated = state
        let snapshot = try updated.recordContents(of: current, entries: entries)
        if state.changes(for: current.id, from: snapshot.anchor) == nil { try save(updated) }
        // Even an equal snapshot publishes a fresh observation of its entries.
        observedDirectories[current.id]?.listing = UUID()
        confirmListAccess(to: current.id)
        return snapshot
    }

    /// Verify list access as well as lexical containment. An exact cached file
    /// can still be stat-able when the user has lost list access to its parent.
    private func validateParents(
        of item: AndroidBrowseItem, in volume: AndroidBrowseItem, using fs: ADBFileSystem, lookupAnchor: UUID? = nil
    ) async throws {
        let components = item.path.components.dropLast()
        var path = volume.path
        for component in components.dropFirst(volume.path.components.count) {
            path = try path.appending(component)
            let id = state.identifier(in: volume, path: path)
            guard let parent = state.item(for: id), state.volume(containing: parent) != nil else { throw ADBFileError.notFound }
            let parentAnchor = lookupAnchor.flatMap { _ in state.lookupAnchor(for: parent) }
            let observation = lookupAnchor.map { _ in observeDirectory(id) }
            defer { if observation != nil { stopObservingDirectory(id) } }
            let directory = path
            guard try await inspectForBrowsing(directory, mode: .directoryProbe, in: volume, using: fs) != nil else {
                guard state.item(for: id)?.path == directory, !isRelocating(parent) else { throw ADBFileError.notFound }
                // A lookup must fail closed on a denied parent, but an old
                // probe must not retire newer metadata published in its branch.
                if let lookupAnchor {
                    guard let parentAnchor,
                          !accessWasConfirmed(to: id, since: observation),
                          try !state.lookupState(for: item, since: lookupAnchor).superseded,
                          try !state.lookupState(for: parent, since: parentAnchor).superseded else {
                        throw ADBFileError.notFound
                    }
                }
                _ = try recordLookup(nil, for: parent)
                throw ADBFileError.notFound
            }
            confirmListAccess(to: id)
        }
    }

    private func observeDirectory(_ id: String) -> DirectoryObservation {
        var observation = observedDirectories[id] ?? DirectoryObservation()
        observation.watchers += 1
        observedDirectories[id] = observation
        return observation
    }

    private func stopObservingDirectory(_ id: String) {
        observedDirectories[id]?.watchers -= 1
        if observedDirectories[id]?.watchers == 0 { observedDirectories.removeValue(forKey: id) }
    }

    private func confirmListAccess(to id: String) {
        observedDirectories[id]?.access = UUID()
    }

    private func accessWasConfirmed(to id: String, since observation: DirectoryObservation?) -> Bool {
        guard let observation else { return false }
        return observation.access != observedDirectories[id]?.access
    }

    /// Browsing hides an unlistable directory. Preserve the previously published
    /// identity when stat succeeded, so a later delete can recheck the same name.
    private func inspectForBrowsing(
        _ path: AndroidPath, mode: ADBFileSystem.InspectionMode, in volume: AndroidBrowseItem, using fs: ADBFileSystem
    ) async throws -> ADBFileSystem.Inspection? {
        let before = state
        let inspection = try await visible { try await fs.inspect(path, mode: mode) }
        guard inspection?.listDenied == true else { return inspection }
        let id = before.identifier(in: volume, path: path)
        if id != volume.id, state.deletionObservation(for: id) == nil,
           let item = before.item(for: id), item.metadata.kind == .directory, state.volume(containing: item)?.id == volume.id,
           let parent = before.item(for: item.parentID) {
            var updated = state
            updated.rememberDeletion(.init(item: item, parent: parent, hiddenBeforeRequest: true))
            try save(updated)
        }
        return nil
    }

    /// A confirmed absence or denial can retire an entry. Transport and
    /// protocol failures leave the last confirmed snapshot intact.
    private func visible<Value>(_ operation: () async throws -> Value) async throws -> Value? {
        do {
            return try await operation()
        } catch ADBFileError.notFound, ADBFileError.notDirectory, ADBFileError.noPermission, ADBFileError.metadataUnavailable {
            return nil
        }
    }

    private func save(_ updated: AndroidBrowseState) throws {
        try ADBWorkAuthorization.current?.requireValid()
        try browseStore.save(updated)
        state = updated
    }
}

/// A live, Finder-visible name collision can include the item for system UI.
public struct AndroidWriteCollision: Error, Sendable {
    public let item: AndroidBrowseItem
}

