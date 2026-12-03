import CryptoKit
import Foundation

/// Finder-facing metadata paired with the exact device and byte path it describes.
public struct AndroidBrowseItem: Codable, Equatable, Sendable {
    public let id: String
    public let parentID: String
    public let deviceID: UUID
    public fileprivate(set) var path: AndroidPath
    public let filename: String
    public let metadata: ADBFileMetadata
    public private(set) var volumeID: String? = nil
    // Older persisted rows get their updated mount policy at the next scan.
    public private(set) var isReadOnlyVolume: Bool? = nil
    fileprivate var mountIdentity: String? = nil
    fileprivate var observedMetadata: ADBFileMetadata? = nil
    fileprivate var versionFingerprint: Data? = nil
    fileprivate var relocatedContentVersion: Data? = nil

    /// Full metadata can distinguish two items with the same legacy token.
    public var contentVersion: Data {
        if metadata.kind == .regularFile, let relocatedContentVersion { return relocatedContentVersion }
        return metadata.contentVersion + (versionFingerprint ?? Data())
    }

    func matchesMoveBase(_ version: Data) -> Bool {
        contentVersion == version || relocatedContentVersion == version
    }

    var bestKnownMetadata: ADBFileMetadata { observedMetadata ?? metadata }

    public static func == (first: Self, second: Self) -> Bool {
        // A first compatible full observation is useful for fetches but
        // leaves the Finder item and its enumeration anchors intact.
        first.id == second.id && first.parentID == second.parentID && first.deviceID == second.deviceID &&
            first.path == second.path && first.filename == second.filename && first.metadata == second.metadata &&
            first.volumeID == second.volumeID && first.isReadOnlyVolume == second.isReadOnlyVolume &&
            first.mountIdentity == second.mountIdentity &&
            first.versionFingerprint == second.versionFingerprint &&
            first.relocatedContentVersion == second.relocatedContentVersion
    }

    public func withMetadata(_ metadata: ADBFileMetadata) -> Self {
        Self(id: id, parentID: parentID, deviceID: deviceID, path: path, filename: filename, metadata: metadata,
             volumeID: volumeID, isReadOnlyVolume: isReadOnlyVolume, mountIdentity: mountIdentity)
    }

    fileprivate func withVolumePolicy(_ isReadOnly: Bool?) -> Self {
        var item = self
        item.isReadOnlyVolume = isReadOnly
        return item
    }

    fileprivate func withVersionEvidence(from former: Self?, observing live: ADBFileMetadata) -> Self {
        let compatible = former.map { live.agreesWithObservation($0.metadata) } ?? false
        let previous = compatible ? former?.bestKnownMetadata : nil
        var item = self
        if metadata.kind == .directory, let former, former.metadata.kind == .directory,
           metadata.usesLegacyContentVersion == true || former.metadata.usesLegacyContentVersion == true,
           metadata.hasInodeIdentity {
            if former.bestKnownMetadata.hasInodeIdentity && metadata.fullContentVersion == former.bestKnownMetadata.fullContentVersion {
                // A recheck or relaunch must keep the exact version Finder received.
                var presented = metadata
                presented.usesLegacyContentVersion = former.metadata.usesLegacyContentVersion
                item = withMetadata(presented)
                item.versionFingerprint = former.versionFingerprint
            } else if metadata.usesLegacyContentVersion == true {
                // A former weak-only version cannot authorize this inode.
                // Different known inodes or ctimes can also share a legacy mtime.
                item.versionFingerprint = metadata.fullContentVersion
            }
        }
        if compatible { item.relocatedContentVersion = former?.relocatedContentVersion }
        guard metadata.usesLegacySizeInContentVersion == true else { return item }
        let full = live.size != nil ? live : previous.flatMap { $0.size != nil ? $0 : nil }
        item.observedMetadata = metadata.size == nil ? full : nil
        let fullVersion = full?.fullContentVersion
        let provedChange = previous.map { $0.size != nil && $0.fullContentVersion != fullVersion } ?? false
        if metadata.size != nil || (compatible && former?.versionFingerprint != nil) || provedChange {
            item.versionFingerprint = fullVersion
        }
        return item
    }
}

/// Durable directory snapshots. IDs are independent of labels, device transport
/// numbers, and the order the daemon returns its entries.
public struct AndroidBrowseState: Codable, Sendable {
    public struct Snapshot: Codable, Sendable {
        public let anchor: UUID
        public let items: [AndroidBrowseItem]
    }

    public struct Changes: Sendable {
        public let anchor: UUID
        public let updated: [AndroidBrowseItem]
        public let removed: [String]
    }

    private struct History: Codable, Sendable {
        let deviceID: UUID
        var path: AndroidPath
        var snapshots: [Snapshot]
    }

    private var directories: [String: History] = [:]
    // The old workingHistory only tracked removals. Its anchors must expire
    // on upgrade because they cannot describe intervening metadata changes.
    private var workingVersions: [WorkingVersion]?
    private var pendingSupersededIDs: Set<String>?
    private var usesStorageView: Bool?
    // Keep an item's ID at its new path and reserve fresh IDs for vacated
    // names across relaunch. The persisted key includes older deletions.
    private var vacatedPathIDs: [String: String]?
    private var uncertainMoves: [String: PendingMove]?
    /// A known directory may disappear from Finder before its first deletion.
    /// Older observations describe a deletion request that already ran.
    struct DeletionObservation: Codable, Equatable, Sendable {
        let item: AndroidBrowseItem
        let parent: AndroidBrowseItem
        var hiddenBeforeRequest: Bool? = nil
    }
    // Keep the persisted key used by earlier stores for explicit refusals.
    private var refusedDeletions: [String: DeletionObservation]?

    /// Evidence saved before dispatch helps a later read recover the original
    /// Finder ID. It contains no work to perform automatically.
    struct PendingMove: Codable, Equatable, Sendable {
        let item: AndroidBrowseItem
        let source: AndroidBrowseItem
        let destination: AndroidBrowseItem
        let path: AndroidPath
        // Retiring the old directory removes these rows from browsing. A
        // confirmed move can rebind their IDs after checking each new path.
        fileprivate(set) var retiredDescendants: [AndroidBrowseItem]?
    }

    private struct WorkingVersion: Codable, Sendable {
        let snapshot: Snapshot
        let supersededIDs: Set<String>
    }

    public init() {}

    public var visitedDirectories: [String: UUID] {
        directories.mapValues(\.deviceID)
    }

    public var currentWorkingSetAnchor: UUID? { workingVersions?.last?.snapshot.anchor }

    /// Parents come before children so stale descendants can be pruned before
    /// the provider spends a request on them.
    public func visitedDirectories(on devices: Set<UUID>) -> [String] {
        directories.filter { devices.contains($0.value.deviceID) }.sorted { lhs, rhs in
            (lhs.value.path.components.count, lhs.key) < (rhs.value.path.components.count, rhs.key)
        }.map(\.key)
    }

    public func item(for id: String) -> AndroidBrowseItem? {
        directories.values.lazy.compactMap { $0.snapshots.last?.items.first { $0.id == id } }.first
    }

    /// Retires the former Android-root tree but preserves root and working-set
    /// anchors so Finder can receive removals for entries it already knows.
    public mutating func migrateToStorageView() -> Bool {
        guard usesStorageView != true else { return false }
        usesStorageView = true
        let oldItems = directories.values.flatMap { $0.snapshots.last?.items ?? [] }
        pendingSupersededIDs = (pendingSupersededIDs ?? []).union(oldItems.map(\.id))
        let roots = directories.filter { $0.value.path == .root }
        directories = roots
        for (id, history) in roots where history.snapshots.last?.items.isEmpty == false {
            _ = record([], for: id, in: history)
        }
        return true
    }

    /// Publishes the confirmed mounts directly under the stable device folder.
    /// A retired mount's generation is never reused for a later observation.
    public mutating func recordVolumes(
        for deviceID: UUID, mounts: [(volume: ADBStorageVolume, metadata: ADBFileMetadata)]
    ) -> Snapshot {
        let parentID = Self.identifier(deviceID: deviceID)
        let history = directories[parentID] ?? History(deviceID: deviceID, path: .root, snapshots: [])
        let current = history.snapshots.last
        let items = mounts.map { mounted in
            let volume = mounted.volume
            let previous = current?.items.first {
                $0.path == volume.path && $0.mountIdentity == volume.identity &&
                    $0.metadata.filesystem == mounted.metadata.filesystem && $0.metadata.inode == mounted.metadata.inode
            }
            let id = previous?.id ?? "\(parentID)-storage-\(UUID().uuidString)"
            return AndroidBrowseItem(id: id, parentID: parentID, deviceID: deviceID, path: volume.path,
                                     filename: volume.name, metadata: mounted.metadata, volumeID: id,
                                     isReadOnlyVolume: volume.isReadOnly,
                                     mountIdentity: volume.identity)
        }
        if let current, current.items == items { return current }
        let retired = Set(current?.items.map(\.id) ?? []).subtracting(items.map(\.id))
        if !retired.isEmpty {
            vacatedPathIDs = vacatedPathIDs?.filter { key, _ in !retired.contains { key.hasPrefix($0 + "-") } }
            uncertainMoves = uncertainMoves?.filter { _, move in
                move.item.volumeID.map { !retired.contains($0) } ?? false
            }
        }
        return record(items, for: parentID, in: history)
    }

    /// Resolves the published mount for an item, checking its exact path and
    /// generation. An identifier from the old Android-root view cannot match.
    public func volume(containing item: AndroidBrowseItem) -> AndroidBrowseItem? {
        guard let volumeID = item.volumeID,
              let volume = directories[Self.identifier(deviceID: item.deviceID)]?.snapshots.last?.items.first(where: {
                  $0.id == volumeID && $0.mountIdentity != nil
              }), item.path.components.starts(with: volume.path.components),
              item.id == identifier(in: volume, path: item.path) else { return nil }
        return volume
    }

    public static func identifier(in volume: AndroidBrowseItem, path: AndroidPath) -> String {
        path == volume.path ? volume.id : "\(volume.id)-\(SHA256.hash(data: path.bytes).hex)"
    }

    func identifier(in volume: AndroidBrowseItem, path: AndroidPath) -> String {
        let canonical = Self.identifier(in: volume, path: path)
        return vacatedPathIDs?[canonical] ?? canonical
    }

    /// Recognizes the device portion of a former Finder file's identifier so a
    /// save can distinguish a retired item from a disconnected phone. This
    /// identifier supplies neither a path nor permission to access one.
    static func deviceID(ofEstablishedStorageSave id: String, baseVersion: Data) -> UUID? {
        guard baseVersion.count == SHA256.Digest.byteCount || baseVersion.count == 2 * SHA256.Digest.byteCount,
              let marker = id.range(of: "-storage-"), id.hasPrefix("device-"),
              let deviceID = UUID(uuidString: String(id[..<marker.lowerBound].dropFirst("device-".count))) else {
            return nil
        }
        let descendant = id[marker.upperBound...]
        let volumeLength = 36
        guard descendant.utf8.count == volumeLength + 1 + 2 * SHA256.Digest.byteCount,
              UUID(uuidString: String(descendant.prefix(volumeLength))) != nil,
              descendant.dropFirst(volumeLength).first == "-",
              descendant.dropFirst(volumeLength + 1).utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            return nil
        }
        return deviceID
    }

    func applyingMountPolicy(to item: AndroidBrowseItem) -> AndroidBrowseItem {
        guard let volume = volume(containing: item) else { return item }
        return item.withVolumePolicy(volume.isReadOnlyVolume)
    }

    /// Publishes a directory already verified inside a current mount.
    public mutating func recordContents(of directory: AndroidBrowseItem, entries: [ADBDirectoryEntry]) throws -> Snapshot {
        try recordContents(of: directory, entries: entries, moved: nil)
    }

    private mutating func recordContents(
        of directory: AndroidBrowseItem, entries: [ADBDirectoryEntry], moved: AndroidBrowseItem?
    ) throws -> Snapshot {
        guard let volume = volume(containing: directory) else { throw ADBFileError.notFound }
        // A newly visible replacement at a previously hidden name needs its
        // own Finder ID before the listing can publish it.
        if let observations = refusedDeletions, observations.values.contains(where: { $0.parent.id == directory.id }) {
            for entry in entries {
                let path = try directory.path.appending(entry.name)
                let id = identifier(in: volume, path: path)
                if let original = observations[id], entry.metadata.provesReplacement(of: original.item.bestKnownMetadata) {
                    recordDeletion(original.item)
                }
            }
        }
        for move in pendingMoves(in: directory.id) where move.source.id == directory.id {
            let live = entries.first { $0.name == move.item.path.components.last }?.metadata
            detachMoveSource(move.item, observing: live, in: volume)
        }
        let history = directories[directory.id] ?? History(deviceID: directory.deviceID, path: directory.path, snapshots: [])
        let former = Dictionary(uniqueKeysWithValues: (history.snapshots.last?.items ?? []).map { ($0.id, $0) })
        let items = try Self.items(entries, deviceID: directory.deviceID, path: directory.path,
                                   parentID: directory.id, volume: volume, overrides: vacatedPathIDs).map { item in
            // A denied listing may have hidden this lifetime before its current
            // metadata was restored. Proven replacements already have fresh IDs.
            let hidden = item.metadata.kind == .directory ? deletionObservation(for: item.id) : nil
            let previous = former[item.id] ?? hidden?.item
            let metadata = item.metadata.size == nil
                ? previous.map { item.metadata.reconciledWithListing($0.metadata) } ?? item.metadata
                : item.metadata
            var listed = item.withMetadata(metadata).withVersionEvidence(from: previous, observing: item.metadata)
            if let hidden, hidden.hiddenBeforeRequest == true, !hidden.item.bestKnownMetadata.hasInodeIdentity,
               listed.bestKnownMetadata.hasInodeIdentity, listed.contentVersion != hidden.item.contentVersion {
                // Enumeration is issuing a distinct version for the first
                // provable lifetime at an old, previously hidden name.
                rememberDeletion(.init(item: listed, parent: directory, hiddenBeforeRequest: true))
            }
            if let moved, moved.id == listed.id {
                listed.relocatedContentVersion = moved.contentVersion
            }
            return listed
        }
        if let current = history.snapshots.last, current.items == items { return current }
        return record(items, for: directory.id, in: history)
    }

    func currentSnapshot(for directoryID: String) -> Snapshot? {
        directories[directoryID]?.snapshots.last
    }

    func pendingMove(for id: String) -> PendingMove? { uncertainMoves?[id] }

    func pendingMoves(in parent: String) -> [PendingMove] {
        (uncertainMoves?.values.filter { $0.source.id == parent || $0.destination.id == parent } ?? [])
            .sorted { $0.item.id < $1.item.id }
    }

    mutating func recordPendingMove(_ move: PendingMove) {
        var move = move
        if let prior = pendingMove(for: move.item.id), prior.item.bestKnownMetadata.identifiesSameInode(as: move.item.bestKnownMetadata) {
            move.retiredDescendants = prior.retiredDescendants
        }
        uncertainMoves = uncertainMoves ?? [:]
        uncertainMoves?[move.item.id] = move
    }

    mutating func clearPendingMove(for id: String) { uncertainMoves?[id] = nil }

    /// Reserve the original IDs before a separately created source name can
    /// be enumerated. The detached evidence stays out of the visible store.
    @discardableResult
    private mutating func detachMoveSource(_ item: AndroidBrowseItem, observing live: ADBFileMetadata?, in volume: AndroidBrowseItem) -> Bool {
        guard let move = pendingMove(for: item.id), move.item.path == item.path,
              identifier(in: volume, path: item.path) == item.id else { return false }
        if let live {
            guard live.inode != nil, live.filesystem != nil, !live.identifiesSameInode(as: move.item.bestKnownMetadata) else { return false }
        }
        let descendants = directoryHistories(below: item).values.flatMap { $0.snapshots.last?.items ?? [] }
        if !descendants.isEmpty {
            uncertainMoves?[item.id]?.retiredDescendants = descendants.sorted { $0.path.components.count < $1.path.components.count }
        }
        for child in [item] + descendants { reserveVacatedPath(child.path, in: volume) }
        return true
    }

    func deletionObservation(for id: String) -> DeletionObservation? { refusedDeletions?[id] }

    mutating func rememberDeletion(_ observation: DeletionObservation) {
        if refusedDeletions == nil { refusedDeletions = [:] }
        refusedDeletions?[observation.item.id] = observation
    }

    /// Commits both parent listings and rebinds visited descendants to their
    /// new byte paths. The original snapshots still describe older anchors.
    mutating func recordMove(
        _ item: AndroidBrowseItem, to destination: AndroidBrowseItem, name: Data, metadata: ADBFileMetadata,
        verifiedDescendants: [String: ADBFileMetadata] = [:]
    ) throws -> AndroidBrowseItem {
        let target = try destination.path.appending(name)
        let pending = pendingMove(for: item.id)
        guard let source = self.item(for: item.parentID), let volume = volume(containing: source),
              self.volume(containing: destination)?.id == volume.id, item.volumeID == volume.id,
              self.volume(containing: item) != nil || (pending?.item == item && pending?.path == target) else {
            throw ADBFileError.notFound
        }
        if let displaced = currentSnapshot(for: destination.id)?.items.first(where: { $0.path == target && $0.id != item.id }) {
            _ = recordLookup(nil, for: displaced)
        }
        let sourceWasReplaced = currentSnapshot(for: source.id)?.items.first { $0.id == item.id }.map {
            !$0.bestKnownMetadata.agreesAfterMove(with: item.bestKnownMetadata)
        } ?? false
        let detached = pending?.retiredDescendants ?? []
        let ownsSource = identifier(in: volume, path: item.path) == item.id
        let subtree = ownsSource && !sourceWasReplaced ? directoryHistories(below: item) : [:]
        rebind(item, to: target, in: volume)
        for (id, history) in subtree {
            guard let snapshot = history.snapshots.last else { continue }
            var relocated = history
            relocated.path = history.path.rebased(from: item.path, to: target)
            let children = snapshot.items.map { child in
                let path = child.path.rebased(from: item.path, to: target)
                rebind(child, to: path, in: volume)
                var moved = child
                moved.path = path
                return moved
            }
            _ = record(children, for: id, in: relocated)
        }
        let sourceEntries = entries(in: source, excluding: sourceWasReplaced ? nil : item.id)
        if source.id != destination.id { _ = try recordContents(of: source, entries: sourceEntries) }
        let targetEntries = source.id == destination.id ? sourceEntries : entries(in: destination, excluding: item.id)
        let snapshot = try recordContents(of: destination, entries: targetEntries + [.init(name: name, metadata: metadata)], moved: item)
        guard let moved = snapshot.items.first(where: { $0.id == item.id }) else { throw ADBFileError.notFound }
        // A missing-source lookup can retire the entire branch before its
        // new location is known. Rebuild only rows verified at that location.
        let children = Dictionary(grouping: detached, by: \.parentID)
        for parentID in [item.id] + detached.filter({ $0.metadata.kind == .directory }).map(\.id) {
            guard let former = children[parentID] else { continue }
            let entries = former.compactMap { child -> ADBDirectoryEntry? in
                let path = child.path.rebased(from: item.path, to: target)
                guard let live = verifiedDescendants[child.id], let name = path.components.last else { return nil }
                rebind(child, to: path, in: volume)
                return ADBDirectoryEntry(name: name, metadata: live)
            }
            if let parent = self.item(for: parentID), parent.path.components.starts(with: target.components) {
                _ = try recordContents(of: parent, entries: entries)
            }
        }
        clearPendingMove(for: item.id)
        return moved
    }

    /// Retires the deleted item and its cached descendants. Reusing the byte
    /// path later must not let Finder replay the deletion against a new item.
    mutating func recordDeletion(_ item: AndroidBrowseItem) {
        guard let volume = volume(containing: item) else { return }
        let descendants = directoryHistories(below: item).values.flatMap { $0.snapshots.last?.items.map(\.path) ?? [] }
        for path in [item.path] + descendants { reserveVacatedPath(path, in: volume) }
        _ = recordLookup(nil, for: item)
        clearPendingMove(for: item.id)
        refusedDeletions?[item.id] = nil
    }

    private func directoryHistories(below item: AndroidBrowseItem) -> [String: History] {
        directories.filter { _, history in
            history.deviceID == item.deviceID && history.path.components.starts(with: item.path.components)
        }
    }

    private func entries(in directory: AndroidBrowseItem, excluding excludedID: String?) -> [ADBDirectoryEntry] {
        (currentSnapshot(for: directory.id)?.items ?? []).compactMap { item in
            guard item.id != excludedID, let name = item.path.components.last else { return nil }
            return ADBDirectoryEntry(name: name, metadata: item.metadata)
        }
    }

    private mutating func rebind(_ item: AndroidBrowseItem, to path: AndroidPath, in volume: AndroidBrowseItem) {
        // A confirmed move supersedes deletion evidence for the old name.
        refusedDeletions?[item.id] = nil
        if identifier(in: volume, path: item.path) == item.id { reserveVacatedPath(item.path, in: volume) }
        vacatedPathIDs?[Self.identifier(in: volume, path: path)] = item.id
    }

    private mutating func reserveVacatedPath(_ path: AndroidPath, in volume: AndroidBrowseItem) {
        let canonical = Self.identifier(in: volume, path: path)
        let identity = SHA256.hash(data: Data(UUID().uuidString.utf8)).hex
        vacatedPathIDs = vacatedPathIDs ?? [:]
        vacatedPathIDs?[canonical] = "\(volume.id)-\(identity)"
    }

    /// Adds the confirmed child to the latest listing without removing siblings
    /// that another request may have published during the write.
    mutating func recordCreated(
        _ entry: ADBDirectoryEntry, in directory: AndroidBrowseItem
    ) throws -> AndroidBrowseItem {
        let current = currentSnapshot(for: directory.id)?.items ?? []
        if entry.metadata.kind == .regularFile, volume(containing: directory) != nil,
           let observed = current.first(where: { $0.path.components.last == entry.name }),
           let confirmed = recordLookup(entry.metadata, for: observed, preservingListingShape: false).item {
            return confirmed
        }
        let siblings = current.compactMap { item -> ADBDirectoryEntry? in
            guard let name = item.path.components.last, name != entry.name else { return nil }
            return ADBDirectoryEntry(name: name, metadata: item.metadata)
        }
        let snapshot = try recordContents(of: directory, entries: siblings + [entry])
        guard let item = snapshot.items.first(where: { $0.path.components.last == entry.name }) else {
            throw ADBFileError.notFound
        }
        return item
    }

    static func finderWriteName(_ filename: String) throws -> Data {
        let bytes = Data(filename.utf8)
        guard usableName(bytes) != nil else { throw ADBFileError.invalidPath }
        _ = try AndroidPath.root.appending(bytes)
        return bytes
    }

    func collidingItem(named filename: String, in directoryID: String) -> AndroidBrowseItem? {
        let key = Self.nameKey(filename)
        return currentSnapshot(for: directoryID)?.items.first { Self.nameKey($0.filename) == key }
    }

    /// Records a complete listing and retires descendant scopes when a
    /// directory disappears or becomes another kind of item.
    public mutating func record(
        deviceID: UUID,
        path: AndroidPath,
        entries: [ADBDirectoryEntry]
    ) throws -> Snapshot {
        let parentID = Self.identifier(deviceID: deviceID, path: path)
        let items = try Self.items(entries, deviceID: deviceID, path: path, parentID: parentID)
        let history = directories[parentID] ?? History(deviceID: deviceID, path: path, snapshots: [])
        if let current = history.snapshots.last, current.items == items { return current }
        return record(items, for: parentID, in: history)
    }

    func lookupAnchor(for item: AndroidBrowseItem) -> UUID? {
        directories[item.parentID]?.snapshots.last?.anchor
    }

    /// Validates that a lookup still refers to the same entry and reports any
    /// intervening metadata change. Missing history can conceal a retirement.
    func lookupState(for item: AndroidBrowseItem, since anchor: UUID) throws -> (item: AndroidBrowseItem, superseded: Bool) {
        guard let snapshots = directories[item.parentID]?.snapshots,
              let baseline = snapshots.firstIndex(where: { $0.anchor == anchor }) else { throw ADBFileError.notFound }
        var current = item
        var superseded = false
        for snapshot in snapshots[baseline...] {
            guard let entry = snapshot.items.first(where: { $0.id == item.id }) else { throw ADBFileError.notFound }
            // Compatible extra stat evidence can change without advancing an anchor.
            superseded = superseded || entry != item || entry.bestKnownMetadata != item.bestKnownMetadata
            current = entry
        }
        guard volume(containing: current) != nil else { throw ADBFileError.notFound }
        return (current, superseded)
    }

    /// Records live metadata, or nil for a confirmed absence, under the
    /// current entry's identity and Finder label.
    public mutating func recordLookup(
        _ metadata: ADBFileMetadata?, for item: AndroidBrowseItem
    ) -> (item: AndroidBrowseItem?, changed: Bool) {
        recordLookup(metadata, for: item, preservingListingShape: true)
    }

    private mutating func recordLookup(
        _ metadata: ADBFileMetadata?, for item: AndroidBrowseItem, preservingListingShape: Bool
    ) -> (item: AndroidBrowseItem?, changed: Bool) {
        guard var history = directories[item.parentID], let snapshot = history.snapshots.last,
              let index = snapshot.items.firstIndex(where: { $0.id == item.id }) else { return (nil, false) }
        var items = snapshot.items
        let current = items[index]
        let detached = pendingMove(for: current.id) != nil && volume(containing: current).map {
            detachMoveSource(current, observing: metadata, in: $0)
        } == true
        let updated = (detached ? nil : metadata).map {
            let presented = preservingListingShape ? $0.reconciledWithListing(current.metadata) : $0
            let observed = current.withMetadata(presented)
                .withVersionEvidence(from: current, observing: $0)
            return applyingMountPolicy(to: observed)
        }
        if let updated {
            items[index] = updated
            if current == updated {
                guard current.observedMetadata != updated.observedMetadata else { return (current, false) }
                history.snapshots[history.snapshots.count - 1] = Snapshot(anchor: snapshot.anchor, items: items)
                directories[item.parentID] = history
                return (updated, true)
            }
        } else {
            items.remove(at: index)
        }
        _ = record(items, for: item.parentID, in: history)
        return (updated, true)
    }

    private mutating func record(_ items: [AndroidBrowseItem], for parentID: String, in history: History) -> Snapshot {
        var history = history
        if let previous = history.snapshots.last {
            var superseded = Self.supersededIDs(in: previous.items, by: items)
            let childDirectories = Set(items.filter { $0.metadata.kind == .directory }.map(\.id))
            for deleted in previous.items where deleted.metadata.kind == .directory && !childDirectories.contains(deleted.id) {
                let retired = directoryHistories(below: deleted)
                let descendants = retired.values.flatMap { $0.snapshots.last?.items ?? [] }
                superseded.formUnion(descendants.map(\.id))
                for id in retired.keys { directories.removeValue(forKey: id) }
            }
            if !superseded.isEmpty {
                pendingSupersededIDs = (pendingSupersededIDs ?? []).union(superseded)
            }
        }
        let snapshot = Snapshot(anchor: UUID(), items: items)
        history.snapshots = Array((history.snapshots + [snapshot]).suffix(8))
        directories[parentID] = history
        return snapshot
    }

    /// Reconciles a directory from a retained anchor, including intermediate
    /// versions Finder could have observed through the working set.
    public func changes(for directoryID: String, from anchor: UUID) -> Changes? {
        guard let snapshots = directories[directoryID]?.snapshots, let current = snapshots.last,
              let index = snapshots.firstIndex(where: { $0.anchor == anchor }) else { return nil }
        let versions = snapshots[index...]
        var superseded: Set<String> = []
        for (older, newer) in zip(versions, versions.dropFirst()) {
            superseded.formUnion(Self.supersededIDs(in: older.items, by: newer.items))
        }
        return Self.changes(from: snapshots[index].items, to: current, superseded: superseded)
    }

    /// Capture all versions that Finder could have seen in a visited folder
    /// since the last working-set anchor, including changes of device visibility.
    public mutating func recordWorkingSet(on devices: Set<UUID>) -> Snapshot {
        let items = directories.values
            .filter { devices.contains($0.deviceID) }
            .flatMap { $0.snapshots.last?.items ?? [] }
            .sorted { $0.id < $1.id }
        var superseded = pendingSupersededIDs ?? []
        pendingSupersededIDs = nil
        let history = workingVersions ?? []
        if let previous = history.last?.snapshot {
            if previous.items == items, superseded.isEmpty { return previous }
            superseded.formUnion(Self.supersededIDs(in: previous.items, by: items))
        }
        let snapshot = Snapshot(anchor: UUID(), items: items)
        workingVersions = Array((history + [WorkingVersion(snapshot: snapshot, supersededIDs: superseded)]).suffix(8))
        return snapshot
    }

    /// A nil baseline includes every current item. An unknown or expired
    /// anchor returns nil so File Provider can enumerate the working set again.
    public func workingSetChanges(from anchor: UUID?) -> Changes? {
        guard let history = workingVersions, let current = history.last?.snapshot else { return nil }
        let previousItems: [AndroidBrowseItem]
        let changes: ArraySlice<WorkingVersion>
        if let anchor {
            guard let index = history.firstIndex(where: { $0.snapshot.anchor == anchor }) else { return nil }
            previousItems = history[index].snapshot.items
            changes = history.suffix(from: index + 1)
        } else {
            previousItems = []
            changes = history[...]
        }
        let superseded = changes.reduce(into: Set<String>()) { $0.formUnion($1.supersededIDs) }
        return Self.changes(from: previousItems, to: current, superseded: superseded)
    }

    /// An older version is superseded when its item disappears or any of its
    /// Finder-facing fields change, even if a later version restores them.
    private static func supersededIDs(in older: [AndroidBrowseItem], by newer: [AndroidBrowseItem]) -> Set<String> {
        let byID = Dictionary(uniqueKeysWithValues: newer.map { ($0.id, $0) })
        return Set(older.lazy.filter { byID[$0.id] != $0 }.map(\.id))
    }

    private static func changes(
        from previous: [AndroidBrowseItem], to current: Snapshot, superseded: Set<String>
    ) -> Changes {
        let previousIDs = Set(previous.map(\.id))
        let removed = superseded.subtracting(current.items.map(\.id))
        let updated = current.items.filter { !previousIDs.contains($0.id) || superseded.contains($0.id) }
        return Changes(anchor: current.anchor, updated: updated, removed: removed.sorted())
    }

    public static func identifier(deviceID: UUID, path: AndroidPath = .root) -> String {
        let device = "device-\(deviceID.uuidString)"
        return path == .root ? device : "\(device)-\(SHA256.hash(data: path.bytes).hex)"
    }

    private static func items(
        _ entries: [ADBDirectoryEntry], deviceID: UUID, path: AndroidPath, parentID: String, volume: AndroidBrowseItem? = nil,
        overrides: [String: String]? = nil
    ) throws -> [AndroidBrowseItem] {
        let entries = entries.sorted { $0.name.lexicographicallyPrecedes($1.name) }
        let names = entries.map { usableName($0.name) }
        let reserved = Set(names.compactMap { $0 }.map(nameKey))
        var used: Set<String> = []
        return try zip(entries, names).map { entry, proposed in
            let child = try path.appending(entry.name)
            let canonical = volume.map { identifier(in: $0, path: child) } ?? identifier(deviceID: deviceID, path: child)
            let id = overrides?[canonical] ?? canonical
            var label: String
            if let proposed, used.insert(nameKey(proposed)).inserted {
                label = proposed
            } else {
                let stem = proposed ?? "Android item"
                let suffix = String(SHA256.hash(data: entry.name).hex.prefix(12))
                label = availableName(stem, suffix: suffix, reserved: reserved, used: &used)
            }
            return AndroidBrowseItem(
                id: id, parentID: parentID, deviceID: deviceID, path: child, filename: label, metadata: entry.metadata,
                volumeID: volume?.id, isReadOnlyVolume: volume?.isReadOnlyVolume
            )
        }
    }

    private static func usableName(_ bytes: Data) -> String? {
        guard let name = String(data: bytes, encoding: .utf8),
              name.utf8.count <= 255, name.utf16.count <= 255,
              !name.unicodeScalars.contains(where: {
                  $0 == ":" || $0 == "/" || CharacterSet.controlCharacters.contains($0)
              }) else { return nil }
        return name
    }

    private static func nameKey(_ name: String) -> String {
        name.precomposedStringWithCanonicalMapping.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
    }

    private static func availableName(_ name: String, suffix: String, reserved: Set<String>, used: inout Set<String>) -> String {
        // Keep room for the suffix even when the device name is at the local
        // filesystem's name-length limit.
        let stem = String(name.unicodeScalars.prefix(50))
        var index = 1
        while true {
            let qualifier = index == 1 ? suffix : "\(suffix)-\(index)"
            let candidate = "\(stem) [\(qualifier)]"
            let key = nameKey(candidate)
            if !reserved.contains(key), used.insert(key).inserted { return candidate }
            index += 1
        }
    }
}

private extension SHA256.Digest {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}

/// The provider writes whole snapshots. The menu reads their visited-directory
/// identifiers for reconnect and explicit refresh signals.
public struct AndroidBrowseStore: Sendable {
    public let url: URL

    public init(url: URL) {
        self.url = url
    }

    public func load() throws -> AndroidBrowseState {
        do {
            return try JSONDecoder().decode(AndroidBrowseState.self, from: Data(contentsOf: url))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return AndroidBrowseState()
        }
    }

    public func save(_ state: AndroidBrowseState) throws {
        try JSONEncoder().encode(state).write(to: url, options: .atomic)
    }
}
