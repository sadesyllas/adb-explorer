import ADBKit
import FileProvider
import Network
import OSLog

private let listenerLog = Logger(subsystem: "org.adbexplorer.ADBExplorer", category: "ListenerVerification")

func browseError(_ error: Error, for id: NSFileProviderItemIdentifier) -> Error {
    let details = [NSLocalizedDescriptionKey: error.localizedDescription]
    if error as? ADBHostError == .listenerVerificationRequiresApp {
        listenerLog.notice("Live Finder access requires reopening ADB Explorer")
    }
    switch error {
    case ADBFileError.notFound, ADBFileError.notDirectory:
        return NSError.fileProviderErrorForNonExistentItem(withIdentifier: id)
    case ADBFileError.noPermission, ADBFileError.notRegularFile:
        return NSError(domain: NSCocoaErrorDomain, code: CocoaError.fileReadNoPermission.rawValue, userInfo: details)
    case ADBFileError.contentsChanged:
        return NSError(domain: NSFileProviderErrorDomain, code: NSFileProviderError.versionNoLongerAvailable.rawValue, userInfo: details)
    case ADBFileError.deviceUnavailable, ADBFileError.deviceIdentityUnconfirmed, ADBFileError.storageInventoryUnavailable,
         is ADBHostError, is CancellationError:
        return NSError(domain: NSFileProviderErrorDomain, code: NSFileProviderError.serverUnreachable.rawValue, userInfo: details)
    default:
        let domain = (error as NSError).domain
        if domain == NSCocoaErrorDomain || domain == NSFileProviderErrorDomain { return error }
        return NSError(domain: NSCocoaErrorDomain, code: CocoaError.fileReadUnknown.rawValue, userInfo: details)
    }
}

func writeError(_ error: Error, for id: NSFileProviderItemIdentifier) -> Error {
    let details = [NSLocalizedDescriptionKey: error.localizedDescription]
    switch error {
    case let collision as AndroidWriteCollision:
        return NSError.fileProviderErrorForCollision(with: AndroidFileProviderItem(collision.item))
    case ADBFileError.saveConflict:
        return NSError(domain: NSFileProviderErrorDomain, code: NSFileProviderError.cannotSynchronize.rawValue,
                       userInfo: details)
    case ADBFileError.insufficientSpace:
        return NSError(domain: NSFileProviderErrorDomain, code: NSFileProviderError.insufficientQuota.rawValue,
                       userInfo: details)
    case ADBFileError.writePermissionDenied, ADBFileError.noPermission, ADBFileError.notRegularFile:
        return NSError(domain: NSCocoaErrorDomain, code: CocoaError.fileWriteNoPermission.rawValue, userInfo: details)
    case ADBFileError.destinationExists:
        return NSError(domain: NSCocoaErrorDomain, code: CocoaError.fileWriteFileExists.rawValue, userInfo: details)
    case ADBFileError.invalidPath, ADBFileError.pathTooLong:
        return NSError(domain: NSCocoaErrorDomain, code: CocoaError.fileWriteInvalidFileName.rawValue, userInfo: details)
    case ADBFileError.unsupportedImport, ADBFileError.crossFilesystem, ADBFileError.unsupportedMove:
        return NSError(domain: NSFileProviderErrorDomain, code: NSFileProviderError.cannotSynchronize.rawValue,
                       userInfo: details)
    case ADBFileError.writeUnconfirmed, ADBFileError.importUnconfirmed, ADBFileError.importCopyFailed, ADBFileError.remoteFailure:
        return NSError(domain: NSCocoaErrorDomain, code: CocoaError.fileWriteUnknown.rawValue, userInfo: details)
    case is CancellationError:
        return CocoaError(.userCancelled)
    case is NWError:
        return NSError(domain: NSFileProviderErrorDomain, code: NSFileProviderError.serverUnreachable.rawValue, userInfo: details)
    default:
        return browseError(error, for: id)
    }
}

func deleteError(_ error: Error, for id: NSFileProviderItemIdentifier) -> Error {
    let details = [NSLocalizedDescriptionKey: error.localizedDescription]
    switch error {
    case let rejection as AndroidDeleteRejected:
        return NSError.fileProviderErrorForRejectedDeletion(of: AndroidFileProviderItem(rejection.item))
    case ADBFileError.directoryNotEmpty:
        return NSError(domain: NSFileProviderErrorDomain, code: NSFileProviderError.directoryNotEmpty.rawValue, userInfo: details)
    case ADBFileError.writeUnconfirmed, ADBFileError.notFound, ADBFileError.notDirectory, ADBFileError.noPermission:
        return NSError(domain: NSFileProviderErrorDomain, code: NSFileProviderError.cannotSynchronize.rawValue, userInfo: details)
    default:
        return writeError(error, for: id)
    }
}
