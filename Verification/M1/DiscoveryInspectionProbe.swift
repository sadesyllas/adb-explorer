import Foundation

/// Added only to the fixture's temporary ADBKit copy, immediately before libproc calls.
final class DiscoveryInspectionProbe: @unchecked Sendable {
    enum Boundary {
        case process, descriptor
    }

    static let shared = DiscoveryInspectionProbe()

    private let lock = NSLock()
    private var onInspection: (@Sendable (Boundary) -> Void)?

    func setObserver(_ observer: (@Sendable (Boundary) -> Void)?) {
        lock.withLock { onInspection = observer }
    }

    func inspect(_ boundary: Boundary) {
        let observer = lock.withLock { onInspection }
        observer?(boundary)
    }
}
