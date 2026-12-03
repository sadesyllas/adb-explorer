import ADBKit
import FileProvider
import OSLog

final class DeviceFolderEnumerator: NSObject, NSFileProviderEnumerator {
    // This identifier and anchor belong to the fixture shipped before M2.
    static let fixtureID = NSFileProviderItemIdentifier("m0-fixture")
    static let fixtureAnchor = NSFileProviderSyncAnchor(Data([1]))

    private let container: NSFileProviderItemIdentifier
    private let store: DeviceFolderStore?
    private let lock = NSLock()
    private var initialSnapshot: DeviceFolderSnapshot?
    private let logger = Logger(subsystem: "org.adbexplorer.ADBExplorer", category: "FileProvider")

    init(container: NSFileProviderItemIdentifier, store: DeviceFolderStore? = nil) {
        self.container = container
        self.store = store
    }

    func invalidate() {}

    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        let token = page.rawValue as NSData
        guard token == NSFileProviderPage.initialPageSortedByName || token == NSFileProviderPage.initialPageSortedByDate else {
            observer.finishEnumeratingWithError(NSFileProviderError(.pageExpired))
            return
        }

        do {
            let snapshot = try lock.withLock {
                defer { initialSnapshot = nil }
                return try initialSnapshot ?? loadState().current
            }
            observer.didEnumerate(snapshot.folders.map { DeviceFolderItem(folder: $0) })
            if store != nil {
                logger.notice("Enumerated \(snapshot.folders.count) device folders in \(self.container.rawValue, privacy: .public)")
            }
            observer.finishEnumerating(upTo: nil)
        } catch {
            observer.finishEnumeratingWithError(error)
        }
    }

    func enumerateChanges(for observer: NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor) {
        do {
            let state = try loadState()
            let changes: DeviceFolderChanges
            if anchor == Self.fixtureAnchor {
                if store != nil { observer.didDeleteItems(withIdentifiers: [Self.fixtureID]) }
                observer.didUpdate(state.current.folders.map { DeviceFolderItem(folder: $0) })
                observer.finishEnumeratingChanges(upTo: Self.anchor(for: state.current.anchor), moreComing: false)
                return
            } else if let rawValue = String(data: anchor.rawValue, encoding: .utf8), let delta = state.changes(since: rawValue) {
                changes = delta
            } else {
                observer.finishEnumeratingWithError(NSFileProviderError(.syncAnchorExpired))
                return
            }
            if !changes.removed.isEmpty {
                observer.didDeleteItems(withIdentifiers: changes.removed.map(DeviceFolderItem.identifier(for:)))
            }
            if !changes.updated.isEmpty {
                observer.didUpdate(changes.updated.map { DeviceFolderItem(folder: $0) })
            }
            if store != nil {
                logger.notice("Updated \(changes.updated.count) and removed \(changes.removed.count) device folders in \(self.container.rawValue, privacy: .public)")
            }
            observer.finishEnumeratingChanges(upTo: Self.anchor(for: changes.anchor), moreComing: false)
        } catch {
            observer.finishEnumeratingWithError(error)
        }
    }

    func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
        do {
            let snapshot = try loadState().current
            // The system requests an anchor before a full enumeration. Use the
            // same snapshot for the first page in case the app publishes meanwhile.
            lock.withLock { initialSnapshot = snapshot }
            completionHandler(Self.anchor(for: snapshot.anchor))
        } catch {
            completionHandler(nil)
        }
    }

    private func loadState() throws -> DeviceFolderState {
        try store?.load() ?? DeviceFolderState()
    }

    private static func anchor(for value: String) -> NSFileProviderSyncAnchor {
        NSFileProviderSyncAnchor(Data(value.utf8))
    }
}
