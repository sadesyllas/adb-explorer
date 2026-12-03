import ADBKit
import FileProvider
import OSLog

/// Finder can cache directory contents without keeping their enumerators open.
/// The working set carries updates for those previously visited scopes.
final class AndroidWorkingSetEnumerator: NSObject, NSFileProviderEnumerator {
    private let browser: AndroidStorageBrowser
    private let followUp: @Sendable () async -> Void
    private let logger = Logger(subsystem: "org.adbexplorer.ADBExplorer", category: "FileProvider")

    init(browser: AndroidStorageBrowser, followUp: @escaping @Sendable () async -> Void = {}) {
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
                let view = try await refresh()
                observer.didEnumerate(view.devices.current.folders.map { DeviceFolderItem(folder: $0) })
                observer.didEnumerate(view.android.items.map(AndroidFileProviderItem.init))
                observer.finishEnumerating(upTo: nil)
            } catch {
                observer.finishEnumeratingWithError(browseError(error, for: .workingSet))
            }
        }
    }

    func enumerateChanges(for observer: NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor) {
        Task {
            defer { Task { await followUp() } }
            do {
                guard let baseline = Self.baseline(for: anchor) else {
                    observer.finishEnumeratingWithError(NSFileProviderError(.syncAnchorExpired))
                    return
                }
                let (devices, android, delta) = try await browser.refreshWorkingSet(from: baseline.android)
                let view = View(devices: devices, android: android)
                guard let changes = delta else {
                    observer.finishEnumeratingWithError(NSFileProviderError(.syncAnchorExpired))
                    return
                }
                if let deviceAnchor = baseline.devices {
                    guard let devices = view.devices.changes(since: deviceAnchor) else {
                        observer.finishEnumeratingWithError(NSFileProviderError(.syncAnchorExpired))
                        return
                    }
                    observer.didDeleteItems(withIdentifiers: devices.removed.map(DeviceFolderItem.identifier(for:)))
                    observer.didUpdate(devices.updated.map { DeviceFolderItem(folder: $0) })
                } else {
                    observer.didDeleteItems(withIdentifiers: [DeviceFolderEnumerator.fixtureID])
                    observer.didUpdate(view.devices.current.folders.map { DeviceFolderItem(folder: $0) })
                }
                observer.didDeleteItems(withIdentifiers: changes.removed.map(NSFileProviderItemIdentifier.init(rawValue:)))
                observer.didUpdate(changes.updated.map(AndroidFileProviderItem.init))
                logger.notice("Working set updated \(changes.updated.count) and removed \(changes.removed.count) Android entries")
                observer.finishEnumeratingChanges(upTo: view.anchor, moreComing: false)
            } catch {
                observer.finishEnumeratingWithError(browseError(error, for: .workingSet))
            }
        }
    }

    func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
        Task {
            defer { Task { await followUp() } }
            do {
                let view = try await refresh()
                completionHandler(view.anchor)
            } catch {
                completionHandler(nil)
            }
        }
    }

    private func refresh() async throws -> View {
        let (devices, android, _) = try await browser.refreshWorkingSet()
        return View(devices: devices, android: android)
    }

    private static func baseline(for anchor: NSFileProviderSyncAnchor) -> (devices: String?, android: UUID?)? {
        if anchor == DeviceFolderEnumerator.fixtureAnchor { return (nil, nil) }
        guard let raw = String(data: anchor.rawValue, encoding: .utf8) else { return nil }
        let parts = raw.split(separator: "|")
        // Old builds used the device-root anchor for the working set too.
        if parts.count == 1 { return (raw, nil) }
        guard parts.count == 2, let android = UUID(uuidString: String(parts[1])) else { return nil }
        return (String(parts[0]), android)
    }

    private struct View {
        let devices: DeviceFolderState
        let android: AndroidBrowseState.Snapshot

        var anchor: NSFileProviderSyncAnchor {
            NSFileProviderSyncAnchor(Data("\(devices.current.anchor)|\(android.anchor.uuidString)".utf8))
        }
    }
}
