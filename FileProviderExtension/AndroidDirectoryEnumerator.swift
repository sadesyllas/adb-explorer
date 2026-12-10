import ADBKit
import FileProvider
import OSLog

final class AndroidDirectoryEnumerator: NSObject, NSFileProviderEnumerator {
    private let id: NSFileProviderItemIdentifier
    private let browser: AndroidStorageBrowser
    private let admission: FinderListenerVerification
    private let followUp: @Sendable (FinderListenerVerification.Grant) async -> Void
    private let logger = Logger(subsystem: "org.adbexplorer.ADBExplorer", category: "FileProvider")

    init(id: NSFileProviderItemIdentifier, browser: AndroidStorageBrowser, admission: FinderListenerVerification,
         followUp: @escaping @Sendable (FinderListenerVerification.Grant) async -> Void) {
        self.id = id
        self.browser = browser
        self.admission = admission
        self.followUp = followUp
    }

    func invalidate() {}

    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        let token = page.rawValue as NSData
        guard token == NSFileProviderPage.initialPageSortedByName || token == NSFileProviderPage.initialPageSortedByDate else {
            observer.finishEnumeratingWithError(NSFileProviderError(.pageExpired))
            return
        }
        admission.begin { [self] _ in
            try await browser.snapshot(for: id.rawValue)
        } completion: { [self] grant, result in
            defer { if let grant { Task { await followUp(grant) } } }
            switch result {
            case .success(let snapshot):
                observer.didEnumerate(snapshot.items.map(AndroidFileProviderItem.init))
                logger.notice("Enumerated \(snapshot.items.count) Android entries")
                observer.finishEnumerating(upTo: nil)
            case .failure(let error):
                observer.finishEnumeratingWithError(browseError(error, for: id))
            }
        }
    }

    func enumerateChanges(for observer: NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor) {
        admission.begin { [self] _ -> (anchor: UUID, updated: [AndroidBrowseItem], removed: [String]) in
            let string = String(data: anchor.rawValue, encoding: .utf8)
            if string == DeviceFolderState.emptyAnchor {
                // Older device roots used the empty enumerator's fixed anchor.
                let snapshot = try await browser.snapshot(for: id.rawValue)
                return (snapshot.anchor, snapshot.items, [])
            }
            guard let string, let key = UUID(uuidString: string),
                  let changes = try await browser.changes(for: id.rawValue, from: key) else {
                throw NSFileProviderError(.syncAnchorExpired)
            }
            return (changes.anchor, changes.updated, changes.removed)
        } completion: { [self] grant, result in
            defer { if let grant { Task { await followUp(grant) } } }
            switch result {
            case .success(let changes):
                if !changes.removed.isEmpty {
                    observer.didDeleteItems(withIdentifiers: changes.removed.map(NSFileProviderItemIdentifier.init(rawValue:)))
                }
                if !changes.updated.isEmpty {
                    observer.didUpdate(changes.updated.map(AndroidFileProviderItem.init))
                }
                logger.notice("Updated \(changes.updated.count) and removed \(changes.removed.count) Android entries")
                observer.finishEnumeratingChanges(upTo: Self.anchor(for: changes.anchor), moreComing: false)
            case .failure(let error):
                let failure = browseError(error, for: id) as NSError
                logger.notice("Android directory refresh failed with code \(failure.code)")
                observer.finishEnumeratingWithError(failure)
            }
        }
    }

    func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
        admission.begin { [self] _ in
            try await browser.snapshot(for: id.rawValue).anchor
        } completion: { [self] grant, result in
            defer { if let grant { Task { await followUp(grant) } } }
            completionHandler((try? result.get()).map(Self.anchor(for:)))
        }
    }

    private static func anchor(for value: UUID) -> NSFileProviderSyncAnchor {
        NSFileProviderSyncAnchor(Data(value.uuidString.utf8))
    }
}
