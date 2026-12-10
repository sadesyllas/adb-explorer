import ADBKit
import CoreFoundation
import FileProvider
import os
import UniformTypeIdentifiers

final class FileProviderExtension: NSObject, NSFileProviderReplicatedExtension, NSFileProviderServicing {
    private static let stagingPrefix = "ADBExplorer-fetch-"
    private static let currentStagingPrefix = stagingPrefix + UUID().uuidString + "-"
    private static let writes = Logger(subsystem: "org.adbexplorer.ADBExplorer", category: "Mutations")
    private let domain: NSFileProviderDomain
    private let store: Result<DeviceFolderStore, Error>
    private let presentSaveConflict: (@Sendable (String) -> Void)?
    private let signalEnumerator: @Sendable (NSFileProviderItemIdentifier) async -> Void
    private let shownSaveConflicts = OSAllocatedUnfairLock(initialState: [(id: String, baseVersion: Data)]())
    let renderThumbnail: @Sendable (URL, MediaThumbnail.Size) async throws -> MediaThumbnail.Frame?
    let listenerVerification: FinderListenerVerification
    let browser: Result<AndroidStorageBrowser, Error>

    required convenience init(domain: NSFileProviderDomain) {
        self.init(domain: domain, presentSaveConflict: nil) { url, size in
            try await MediaThumbnail.render(url, size: size)
        }
    }

    init(domain: NSFileProviderDomain,
         presentSaveConflict: (@Sendable (String) -> Void)? = { _ in },
         signalEnumerator: (@Sendable (NSFileProviderItemIdentifier) async -> Void)? = nil,
         listenerVerification: FinderListenerVerification = FinderListenerVerification(),
         renderThumbnail: @escaping @Sendable (URL, MediaThumbnail.Size) async throws -> MediaThumbnail.Frame?) {
        self.domain = domain
        self.presentSaveConflict = presentSaveConflict
        self.signalEnumerator = signalEnumerator ?? { identifier in
            try? await NSFileProviderManager(for: domain)?.signalEnumerator(for: identifier)
        }
        self.renderThumbnail = renderThumbnail
        self.listenerVerification = listenerVerification
        let folderStore = Result { try AndroidDevicesLocation.deviceFolderStore() }
        store = folderStore
        browser = Result {
            try AndroidStorageBrowser(
                browseStore: AndroidDevicesLocation.browseStore(),
                deviceStore: DeviceFolderStore(url: folderStore.get().url, requiresWorkAuthorization: true) {
                    try await listenerVerification.confirm($0)
                }
            )
        }
        super.init()
    }

    func invalidate() { listenerVerification.stop() }

    func supportedServiceSources(
        for itemIdentifier: NSFileProviderItemIdentifier,
        completionHandler: @escaping ([any NSFileProviderServiceSource]?, Error?) -> Void
    ) -> Progress {
        completionHandler(itemIdentifier == .rootContainer ? [listenerVerification] : [], nil)
        return completedProgress()
    }

    func item(
        for identifier: NSFileProviderItemIdentifier,
        request: NSFileProviderRequest,
        completionHandler: @escaping (NSFileProviderItem?, Error?) -> Void
    ) -> Progress {
        do {
            if identifier == .rootContainer {
                completionHandler(DeviceFolderItem(), nil)
                return completedProgress()
            }
            if let folder = try folder(for: identifier) {
                completionHandler(DeviceFolderItem(folder: folder), nil)
                return completedProgress()
            }
            let browser = try browser.get()
            let progress = Progress(totalUnitCount: 1)
            let lookup = listenerVerification.begin { _ in
                try await browser.item(for: identifier.rawValue)
            } completion: { _, result in
                defer { progress.completedUnitCount = 1 }
                switch result {
                case .success(let item): completionHandler(AndroidFileProviderItem(item), nil)
                case .failure(let error): completionHandler(nil, browseError(error, for: identifier))
                }
            }
            progress.cancellationHandler = { lookup?.cancel() }
            return progress
        } catch {
            completionHandler(nil, error)
        }
        return completedProgress()
    }

    func enumerator(
        for containerItemIdentifier: NSFileProviderItemIdentifier,
        request: NSFileProviderRequest
    ) throws -> NSFileProviderEnumerator {
        switch containerItemIdentifier {
        case .rootContainer:
            return DeviceFolderEnumerator(container: containerItemIdentifier, store: try store.get())
        case .workingSet:
            return AndroidWorkingSetEnumerator(browser: try browser.get(), admission: listenerVerification,
                                               followUp: try followUp(for: nil))
        case .trashContainer:
            return DeviceFolderEnumerator(container: containerItemIdentifier)
        default:
            return AndroidDirectoryEnumerator(id: containerItemIdentifier, browser: try browser.get(),
                                              admission: listenerVerification,
                                              followUp: try followUp(for: containerItemIdentifier.rawValue))
        }
    }

    private func followUp(for folder: String?) throws -> @Sendable (FinderListenerVerification.Grant) async -> Void {
        let browser = try browser.get()
        return { [weak self] grant in
            guard (try? grant.check()) != nil else { return }
            let refresh = await browser.takeFollowUpRefreshes(for: folder)
            await self?.signalChanges(in: refresh.folders, workingSet: refresh.workingSet, on: grant)
        }
    }

    private func folder(for identifier: NSFileProviderItemIdentifier) throws -> DeviceFolder? {
        let snapshot = try store.get().load().current
        return snapshot.folders.first(where: { DeviceFolderItem.identifier(for: $0.id) == identifier })
    }

    func fetchContents(
        for itemIdentifier: NSFileProviderItemIdentifier,
        version requestedVersion: NSFileProviderItemVersion?,
        request: NSFileProviderRequest,
        completionHandler: @escaping (URL?, NSFileProviderItem?, Error?) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: -1)
        let version = requestedVersion?.contentVersion
        let download = listenerVerification.begin(discard: { result in
            try? FileManager.default.removeItem(at: result.0)
        }) { [self] _ in
            try await stageDownload(itemIdentifier, version: version, progress: progress)
        } completion: { _, result in
            switch result {
            case .success(let (url, item)):
                guard !progress.isCancelled else {
                    try? FileManager.default.removeItem(at: url)
                    completionHandler(nil, nil, CocoaError(.userCancelled))
                    return
                }
                // File Provider owns the file after the completion handler.
                if progress.totalUnitCount < 1 { progress.totalUnitCount = 1 }
                progress.completedUnitCount = progress.totalUnitCount
                completionHandler(url, AndroidFileProviderItem(item), nil)
            case .failure(let error):
                let failure = progress.isCancelled ? CocoaError(.userCancelled) : browseError(error, for: itemIdentifier)
                completionHandler(nil, nil, failure)
            }
        }
        progress.cancellationHandler = { download?.cancel() }
        return progress
    }

    private func stageDownload(
        _ id: NSFileProviderItemIdentifier, version: Data?, progress: Progress
    ) async throws -> (URL, AndroidBrowseItem) {
        try Task.checkCancellation()
        let url = try stagingURL()
        let item = try await browser.get().stageDownload(id.rawValue, version: version, at: url) { received, size in
            if received == 0, let size, size < Int64.max {
                // The last unit represents version verification and closing the file.
                progress.totalUnitCount = Int64(size) + 1
            }
            progress.completedUnitCount = Int64(clamping: received)
        }
        return (url, item)
    }

    func stagingURL(withExtension pathExtension: String = "") throws -> URL {
        guard let manager = NSFileProviderManager(for: domain) else { throw CocoaError(.fileReadUnknown) }
        let directory = try manager.temporaryDirectoryURL()
        // A crash can leave the previous extension process's staging files.
        // Concurrent fetches in this process share its prefix and are excluded.
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        for file in files where file.lastPathComponent.hasPrefix(Self.stagingPrefix)
            && !file.lastPathComponent.hasPrefix(Self.currentStagingPrefix) {
            try? FileManager.default.removeItem(at: file)
        }
        let url = directory.appendingPathComponent(Self.currentStagingPrefix + UUID().uuidString)
        if !pathExtension.isEmpty, pathExtension.utf8.count <= 64 {
            return url.appendingPathExtension(pathExtension)
        }
        return url
    }

    func createItem(
        basedOn itemTemplate: NSFileProviderItem,
        fields: NSFileProviderItemFields,
        contents url: URL?,
        options: NSFileProviderCreateItemOptions,
        request: NSFileProviderRequest,
        completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void
    ) -> Progress {
        let parent = itemTemplate.parentItemIdentifier
        let name = itemTemplate.filename
        let type = itemTemplate.contentType ?? .data
        let isDirectory = type == .folder || type == .directory || type == .package || type.conforms(to: .directory)
        let kind: ADBFileMetadata.Kind = isDirectory ? .directory : .regularFile
        guard type != .symbolicLink, !type.conforms(to: .symbolicLink) else {
            completionHandler(nil, [], false, CocoaError(.fileWriteNoPermission))
            return completedProgress()
        }
        return writeItem(for: parent, action: "create", completionHandler: completionHandler) { _, browser, progress in
            try await browser.create(named: name, in: parent.rawValue, kind: kind, contents: url,
                                     mayAlreadyExist: options.contains(.mayAlreadyExist), progress: progress)
        }
    }

    func modifyItem(
        _ item: NSFileProviderItem,
        baseVersion version: NSFileProviderItemVersion,
        changedFields: NSFileProviderItemFields,
        contents newContents: URL?,
        options: NSFileProviderModifyItemOptions,
        request: NSFileProviderRequest,
        completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void
    ) -> Progress {
        let id = item.itemIdentifier
        let name = changedFields.contains(.filename) ? item.filename : nil
        let parent = changedFields.contains(.parentItemIdentifier) ? item.parentItemIdentifier.rawValue : nil
        let base = version.contentVersion
        if !changedFields.contains(.contents), name != nil || parent != nil {
            return writeItem(for: id, action: "move", completionHandler: completionHandler) { grant, browser, _ in
                let result = try await browser.move(id.rawValue, baseVersion: base, proposedName: name, proposedParent: parent)
                self.signalMutation(in: result.folders, on: grant)
                return result.item
            }
        }
        guard changedFields.contains(.contents), let newContents else {
            let structural: NSFileProviderItemFields = [.filename, .parentItemIdentifier, .contents]
            if changedFields.intersection(structural).isEmpty {
                completionHandler(item, changedFields, false, nil)
            } else {
                completionHandler(nil, [], false, CocoaError(.fileWriteNoPermission))
            }
            return completedProgress()
        }
        let action = name != nil || parent != nil ? "edit and move" : "save"
        return writeItem(for: id, action: action, baseVersion: base, completionHandler: completionHandler) { grant, browser, progress in
            if name != nil || parent != nil {
                let moved: (item: AndroidBrowseItem, folders: [String])
                do {
                    moved = try await browser.move(id.rawValue, baseVersion: base, proposedName: name,
                                                   proposedParent: parent, requiringRegularFile: true)
                } catch ADBFileError.contentsChanged {
                    throw ADBFileError.saveConflict
                }
                defer { self.signalMutation(in: moved.folders, on: grant) }
                do {
                    return try await browser.save(id.rawValue, baseVersion: base, contents: newContents,
                                                  proposedName: moved.item.filename, proposedParent: moved.item.parentID,
                                                  progress: progress)
                } catch {
                    // The move is visible and the Mac keeps the pending edit.
                    // A replay of either callback shape rechecks the same item.
                    let pending = changedFields.subtracting([.filename, .parentItemIdentifier])
                    throw PartialModification(item: moved.item, pending: pending, failure: error)
                }
            }
            return try await browser.save(id.rawValue, baseVersion: base, contents: newContents, progress: progress)
        }
    }

    private struct PartialModification: Error {
        let item: AndroidBrowseItem
        let pending: NSFileProviderItemFields
        let failure: Error
    }

    private func writeItem(
        for id: NSFileProviderItemIdentifier, action: String, baseVersion: Data? = nil,
        mapError: @escaping (Error, NSFileProviderItemIdentifier) -> Error = writeError,
        completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void,
        operation: @escaping @Sendable (
            FinderListenerVerification.Grant, AndroidStorageBrowser, @escaping @Sendable (UInt64, UInt64) -> Void
        ) async throws -> AndroidBrowseItem?
    ) -> Progress {
        let progress = Progress(totalUnitCount: -1)
        let write = listenerVerification.begin { [self] grant in
            Self.writes.info("Finder \(action, privacy: .public) requested")
            let browser = try browser.get()
            return try await browser.withBoundServer {
                try await operation(grant, browser) { sent, size in
                    if sent == 0, size < Int64.max { progress.totalUnitCount = Int64(size) + 1 }
                    progress.completedUnitCount = Int64(clamping: sent)
                }
            }
        } completion: { [self] grant, result in
            switch result {
            case .success(let item):
                guard !progress.isCancelled else {
                    completionHandler(nil, [], false, CocoaError(.userCancelled))
                    return
                }
                if progress.totalUnitCount < 1 { progress.totalUnitCount = 1 }
                progress.completedUnitCount = progress.totalUnitCount
                if baseVersion != nil {
                    shownSaveConflicts.withLock { $0.removeAll { $0.id == id.rawValue } }
                }
                Self.writes.info("Finder \(action, privacy: .public) confirmed")
                completionHandler(item.map(AndroidFileProviderItem.init), [], false, nil)
            case .failure(let error):
                let partial = error as? PartialModification
                let underlying = partial?.failure ?? error
                let failure = mapError(underlying, id)
                let failureCode = (failure as NSError).code
                Self.writes.info("Finder \(action, privacy: .public) failed with code \(failureCode, privacy: .public)")
                if underlying as? ADBFileError == .saveConflict, let baseVersion, let grant, (try? grant.check()) != nil {
                    showSaveConflict(for: id.rawValue, baseVersion: baseVersion, message: underlying.localizedDescription, on: grant)
                }
                completionHandler(partial.map { AndroidFileProviderItem($0.item) }, partial?.pending ?? [], false, failure)
            }
        }
        progress.cancellationHandler = { write?.cancel() }
        return progress
    }

    private func showSaveConflict(for id: String, baseVersion: Data, message: String,
                                  on grant: FinderListenerVerification.Grant? = nil) {
        let isFirstNotice = shownSaveConflicts.withLock { notices in
            // Finder can redeliver the same stale edit after the notice closes.
            if let index = notices.firstIndex(where: { $0.id == id }) {
                guard notices[index].baseVersion != baseVersion else { return false }
                notices.remove(at: index)
            }
            if notices.count == 64 { notices.removeFirst() }
            notices.append((id, baseVersion))
            return true
        }
        guard isFirstNotice else { return }
        if let presentSaveConflict {
            presentSaveConflict(message)
        } else if let grant {
            Self.presentConflictNotice(message, on: grant)
        }
    }

    private static let conflictNoticeQueue = DispatchQueue(label: "org.adbexplorer.ADBExplorer.SaveConflictNotice")

    private static func presentConflictNotice(_ message: String, on grant: FinderListenerVerification.Grant) {
        // A queued alert can outlive its request. It must still belong to an
        // awake session when Cocoa is ready to display it.
        conflictNoticeQueue.async {
            guard (try? grant.check()) != nil else { return }
            let description = [
                kCFUserNotificationAlertHeaderKey as String: AndroidDevicesLocation.displayName,
                kCFUserNotificationAlertMessageKey as String: message,
                kCFUserNotificationDefaultButtonTitleKey as String: "OK"
            ] as CFDictionary
            var status: Int32 = 0
            guard let alert = CFUserNotificationCreate(nil, 45, kCFUserNotificationCautionAlertLevel, &status, description) else {
                writes.error("Could not present save conflict notice (\(status, privacy: .public))")
                return
            }
            writes.info("Save conflict notice submitted")
            var response: CFOptionFlags = 0
            CFUserNotificationReceiveResponse(alert, 45, &response)
        }
    }

    func deleteItem(
        identifier: NSFileProviderItemIdentifier,
        baseVersion version: NSFileProviderItemVersion,
        options: NSFileProviderDeleteItemOptions,
        request: NSFileProviderRequest,
        completionHandler: @escaping (Error?) -> Void
    ) -> Progress {
        let base = version.contentVersion
        guard identifier != .rootContainer, identifier != .trashContainer, identifier != .workingSet,
              (try? folder(for: identifier)) == nil else {
            completionHandler(CocoaError(.fileWriteNoPermission))
            return completedProgress()
        }
        let recursive = options.contains(.recursive)
        return writeItem(for: identifier, action: "delete", mapError: deleteError, completionHandler: { _, _, _, error in
            completionHandler(error)
        }) { grant, browser, _ in
            if let parent = try await browser.delete(identifier.rawValue, baseVersion: base, recursive: recursive) {
                self.signalMutation(in: [parent], on: grant)
            }
            return nil
        }
    }

    private func signalMutation(in folders: [String], on grant: FinderListenerVerification.Grant) {
        guard !folders.isEmpty, (try? grant.check()) != nil else { return }
        Task { await signalChanges(in: folders, workingSet: true, on: grant) }
    }

    private func signalChanges(in folders: [String], workingSet: Bool, on grant: FinderListenerVerification.Grant) async {
        let identifiers = folders.map(NSFileProviderItemIdentifier.init(rawValue:)) + (workingSet ? [.workingSet] : [])
        for id in identifiers {
            guard (try? grant.check()) != nil else { return }
            await signalEnumerator(id)
        }
    }

    private func completedProgress() -> Progress {
        let progress = Progress(totalUnitCount: 1)
        progress.completedUnitCount = 1
        return progress
    }
}
