import ADBKit
import FileProvider
import OSLog

/// Finder can cache directory contents without keeping their enumerators open.
/// The working set carries updates for those previously visited scopes.
final class AndroidWorkingSetEnumerator: NSObject, NSFileProviderEnumerator {
    private let browser: AndroidStorageBrowser
    private let admission: FinderListenerVerification
    private let followUp: @Sendable (FinderListenerVerification.Grant) async -> Void
    private let logger = Logger(subsystem: "org.adbexplorer.ADBExplorer", category: "FileProvider")

    init(browser: AndroidStorageBrowser, admission: FinderListenerVerification,
         followUp: @escaping @Sendable (FinderListenerVerification.Grant) async -> Void) {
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
            try await refresh()
        } completion: { [self] grant, result in
            defer { if let grant { Task { await followUp(grant) } } }
            switch result {
            case .success(let view):
                observer.didEnumerate(view.devices.current.folders.map { DeviceFolderItem(folder: $0) })
                observer.didEnumerate(view.android.items.map(AndroidFileProviderItem.init))
                observer.finishEnumerating(upTo: nil)
            case .failure(let error):
                observer.finishEnumeratingWithError(browseError(error, for: .workingSet))
            }
        }
    }

    func enumerateChanges(for observer: NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor) {
        admission.begin { [self] _ -> Changes in
            guard let baseline = Self.baseline(for: anchor) else { throw NSFileProviderError(.syncAnchorExpired) }
            let (devices, android, delta) = try await browser.refreshWorkingSet(from: baseline.android)
            guard let delta else { throw NSFileProviderError(.syncAnchorExpired) }
            if let deviceAnchor = baseline.devices {
                guard let changes = devices.changes(since: deviceAnchor) else {
                    throw NSFileProviderError(.syncAnchorExpired)
                }
                return Changes(view: View(devices: devices, android: android), android: delta, devices: changes)
            }
            return Changes(view: View(devices: devices, android: android), android: delta, devices: nil)
        } completion: { [self] grant, result in
            defer { if let grant { Task { await followUp(grant) } } }
            switch result {
            case .success(let changes):
                if let devices = changes.devices {
                    observer.didDeleteItems(withIdentifiers: devices.removed.map(DeviceFolderItem.identifier(for:)))
                    observer.didUpdate(devices.updated.map { DeviceFolderItem(folder: $0) })
                } else {
                    observer.didDeleteItems(withIdentifiers: [DeviceFolderEnumerator.fixtureID])
                    observer.didUpdate(changes.view.devices.current.folders.map { DeviceFolderItem(folder: $0) })
                }
                observer.didDeleteItems(withIdentifiers: changes.android.removed.map(NSFileProviderItemIdentifier.init(rawValue:)))
                observer.didUpdate(changes.android.updated.map(AndroidFileProviderItem.init))
                logger.notice("Working set updated \(changes.android.updated.count) and removed \(changes.android.removed.count) Android entries")
                observer.finishEnumeratingChanges(upTo: changes.view.anchor, moreComing: false)
            case .failure(let error):
                observer.finishEnumeratingWithError(browseError(error, for: .workingSet))
            }
        }
    }

    func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
        admission.begin { [self] _ in
            try await refresh()
        } completion: { [self] grant, result in
            defer { if let grant { Task { await followUp(grant) } } }
            completionHandler((try? result.get())?.anchor)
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

    private struct View: Sendable {
        let devices: DeviceFolderState
        let android: AndroidBrowseState.Snapshot

        var anchor: NSFileProviderSyncAnchor {
            NSFileProviderSyncAnchor(Data("\(devices.current.anchor)|\(android.anchor.uuidString)".utf8))
        }
    }

    private struct Changes: Sendable {
        let view: View
        let android: AndroidBrowseState.Changes
        let devices: DeviceFolderChanges?
    }
}
