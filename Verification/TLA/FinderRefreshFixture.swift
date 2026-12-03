import Foundation
import OSLog

private enum FixtureError: Error {
    case lostSignal, lostStore, timedOut
}

private struct NSFileProviderItemIdentifier: Hashable {
    let rawValue: String
    static let rootContainer = Self(rawValue: "root")
    static let workingSet = Self(rawValue: "workingSet")
}

private actor RecordedSignals {
    private let failFirstRoot: Bool
    private var calls: [NSFileProviderItemIdentifier: Int] = [:]
    private var releaseFirstRoot: CheckedContinuation<Void, Never>?

    init(failFirstRoot: Bool = true) { self.failFirstRoot = failFirstRoot }

    func signal(_ identifier: NSFileProviderItemIdentifier) async throws {
        calls[identifier, default: 0] += 1
        if failFirstRoot, identifier == .rootContainer, calls[identifier] == 1 {
            await withCheckedContinuation { releaseFirstRoot = $0 }
            throw FixtureError.lostSignal
        }
    }

    func unblockFailure() {
        releaseFirstRoot?.resume()
        releaseFirstRoot = nil
    }

    func firstRootIsHeld() -> Bool { releaseFirstRoot != nil }

    func roundCounts() -> [String: Int] {
        Dictionary(uniqueKeysWithValues: calls.map { ($0.key.rawValue, $0.value) })
    }
}

private struct FixtureDomain {
    let signals: RecordedSignals
}

private struct NSFileProviderManager {
    let domain: FixtureDomain

    init?(for domain: FixtureDomain) { self.domain = domain }

    func signalEnumerator(for identifier: NSFileProviderItemIdentifier) async throws {
        try await domain.signals.signal(identifier)
    }
}

@MainActor
private enum AndroidDevicesLocation {
    static let active = UUID()
    static let inactive = UUID()
    static var failNextDeviceLoad = false
    static private(set) var failedDeviceLoads = 0

    struct Device { let id: UUID }
    struct DeviceState { let current: DeviceSnapshot }
    struct DeviceSnapshot { let folders: [Device] }
    struct DeviceStore {
        @MainActor
        func load() throws -> DeviceState {
            if failNextDeviceLoad {
                failNextDeviceLoad = false
                failedDeviceLoads += 1
                throw FixtureError.lostStore
            }
            return DeviceState(current: DeviceSnapshot(folders: [Device(id: active)]))
        }
    }

    struct BrowseState { let visitedDirectories: [String: UUID] }
    struct BrowseStore {
        @MainActor
        func load() throws -> BrowseState {
            BrowseState(visitedDirectories: ["visited": active, "inactive": inactive])
        }
    }

    static func deviceFolderStore() throws -> DeviceStore { DeviceStore() }
    static func browseStore() throws -> BrowseStore { BrowseStore() }
}

private enum AndroidBrowseState {
    static func identifier(deviceID: UUID) -> String { "phone" }
}

@MainActor
private final class FixtureController {
    private let logger = Logger(subsystem: "org.adbexplorer.verification", category: "refresh")
    var domain: FixtureDomain?
    var refreshRequested = false
    var refreshTask: Task<Void, Never>?
    var isOperating = true

    // The replay script inserts DomainController.refreshAndroidDevices here.
    // PRODUCTION_REFRESH
}

@main
struct FinderRefreshFixture {
    @MainActor
    static func main() async throws {
        try await checkHeldSignal()
        try await checkStoreFailure()
        await checkQuiescedRefresh()
    }

    @MainActor
    private static func checkHeldSignal() async throws {
        let signals = RecordedSignals()
        let controller = FixtureController()
        controller.domain = FixtureDomain(signals: signals)
        controller.refreshAndroidDevices()
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while await !signals.firstRootIsHeld() {
            guard ContinuousClock.now < deadline else { throw FixtureError.timedOut }
            try await Task.sleep(for: .milliseconds(5))
        }
        controller.refreshAndroidDevices()
        controller.refreshAndroidDevices()
        let held = await signals.roundCounts()
        precondition(held["root"] == 1 && controller.refreshRequested)

        await signals.unblockFailure()
        await controller.refreshTask?.value
        let actual = await signals.roundCounts()
        let expected = ["root": 2, "workingSet": 2, "phone": 2, "visited": 2]
        precondition(actual == expected && !controller.refreshRequested && controller.refreshTask == nil)
        print("One live refresh, one coalesced retry after a held signal failure, and exact active-folder targets.")
    }

    @MainActor
    private static func checkStoreFailure() async throws {
        let signals = RecordedSignals(failFirstRoot: false)
        let controller = FixtureController()
        controller.domain = FixtureDomain(signals: signals)
        AndroidDevicesLocation.failNextDeviceLoad = true
        controller.refreshAndroidDevices()
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while AndroidDevicesLocation.failedDeviceLoads == 0 {
            guard ContinuousClock.now < deadline else { throw FixtureError.timedOut }
            try await Task.sleep(for: .milliseconds(5))
        }
        let failedPass = await signals.roundCounts()
        precondition(failedPass.isEmpty)
        await controller.refreshTask?.value
        let actual = await signals.roundCounts()
        precondition(actual == ["root": 1, "workingSet": 1, "phone": 1, "visited": 1])
        print("A failed device-store load sent no signal; the next pass sent exactly one of each active target.")
    }

    @MainActor
    private static func checkQuiescedRefresh() async {
        let signals = RecordedSignals(failFirstRoot: false)
        let controller = FixtureController()
        controller.domain = FixtureDomain(signals: signals)
        controller.isOperating = false
        controller.refreshAndroidDevices()
        await controller.refreshTask?.value
        let calls = await signals.roundCounts()
        precondition(calls.isEmpty && !controller.refreshRequested && controller.refreshTask == nil)
        print("A refresh requested after quiescing did not queue work or signal any item.")
    }
}
