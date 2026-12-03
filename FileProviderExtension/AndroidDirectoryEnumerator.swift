import ADBKit
import FileProvider
import OSLog

final class AndroidDirectoryEnumerator: NSObject, NSFileProviderEnumerator {
    private let id: NSFileProviderItemIdentifier
    private let browser: AndroidStorageBrowser
    private let followUp: @Sendable () async -> Void
    private let logger = Logger(subsystem: "org.adbexplorer.ADBExplorer", category: "FileProvider")

    init(id: NSFileProviderItemIdentifier, browser: AndroidStorageBrowser, followUp: @escaping @Sendable () async -> Void = {}) {
        self.id = id
        self.browser = browser
        self.followUp = followUp
    }

    func invalidate() {}

    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        let token = page.rawValue as NSData
        guard token == NSFileProviderPage.initialPageSortedByName || token == NSFileProviderPage.initialPageSortedByDate else {
            observer.finishEnumeratingWithError(NSFileProviderError(.pageExpired))
            return
        }
        Task {
            defer { Task { await followUp() } }
            do {
                let snapshot = try await browser.snapshot(for: id.rawValue)
                observer.didEnumerate(snapshot.items.map(AndroidFileProviderItem.init))
                logger.notice("Enumerated \(snapshot.items.count) Android entries")
                observer.finishEnumerating(upTo: nil)
            } catch {
                observer.finishEnumeratingWithError(browseError(error, for: id))
            }
        }
    }

    func enumerateChanges(for observer: NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor) {
        Task {
            defer { Task { await followUp() } }
            do {
                let string = String(data: anchor.rawValue, encoding: .utf8)
                if string == DeviceFolderState.emptyAnchor {
                    // Before browsing was enabled, every device root used the
                    // empty device-folder enumerator, including its fixed anchor.
                    let snapshot = try await browser.snapshot(for: id.rawValue)
                    observer.didUpdate(snapshot.items.map(AndroidFileProviderItem.init))
                    observer.finishEnumeratingChanges(upTo: Self.anchor(for: snapshot.anchor), moreComing: false)
                    logger.notice("Migrated an empty device folder to \(snapshot.items.count) Android entries")
                    return
                }
                guard let string, let key = UUID(uuidString: string),
                      let changes = try await browser.changes(for: id.rawValue, from: key) else {
                    observer.finishEnumeratingWithError(NSFileProviderError(.syncAnchorExpired))
                    return
                }
                if !changes.removed.isEmpty {
                    observer.didDeleteItems(withIdentifiers: changes.removed.map(NSFileProviderItemIdentifier.init(rawValue:)))
                }
                if !changes.updated.isEmpty {
                    observer.didUpdate(changes.updated.map(AndroidFileProviderItem.init))
                }
                logger.notice("Updated \(changes.updated.count) and removed \(changes.removed.count) Android entries")
                observer.finishEnumeratingChanges(upTo: Self.anchor(for: changes.anchor), moreComing: false)
            } catch {
                let failure = browseError(error, for: id) as NSError
                logger.notice("Android directory refresh failed with code \(failure.code)")
                observer.finishEnumeratingWithError(failure)
            }
        }
    }

    func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
        Task {
            defer { Task { await followUp() } }
            do {
                let snapshot = try await browser.snapshot(for: id.rawValue)
                completionHandler(Self.anchor(for: snapshot.anchor))
            } catch {
                completionHandler(nil)
            }
        }
    }

    private static func anchor(for value: UUID) -> NSFileProviderSyncAnchor {
        NSFileProviderSyncAnchor(Data(value.uuidString.utf8))
    }
}
