// Appended to the disposable menu app. The launch, workspace, Refresh and
// connection entry points remain production code.
import IOKit.pwr_mgt

@MainActor
enum AutomaticRefreshProbe {
    static let environment = ProcessInfo.processInfo.environment
    static let scenario = environment["ADB_M3_SCENARIO"] ?? ""
    static var launch: AppActivity.Launch?
    static var automaticTask: Task<Void, Never>?
    static var admittedSessions: [UUID] = []
    static var startedPorts: [UInt16] = []
    static var displayAwakeForFirstWake = false

    static var wakesAfterLaunch: Bool { scenario.hasSuffix("-first-wake") }

    static var simulatedEvidence: AppActivity.AutomaticEvidence? {
        if scenario.hasPrefix("hardware-") { return nil }
        if wakesAfterLaunch {
            return .init(isDisplayAwake: displayAwakeForFirstWake, isLocalSessionActive: true, lid: .open)
        }
        switch scenario {
        case "ordinary-asleep", "login-paused":
            return .init(isDisplayAwake: false, isLocalSessionActive: true, lid: .open)
        case "ordinary-inactive":
            return .init(isDisplayAwake: true, isLocalSessionActive: false, lid: .open)
        case "ordinary-closed":
            return .init(isDisplayAwake: true, isLocalSessionActive: true, lid: .closed)
        case "ordinary", "ordinary-background":
            return nil
        default:
            return .init(isDisplayAwake: true, isLocalSessionActive: true, lid: .open)
        }
    }

    static var rawPowerProperties: NSDictionary? {
        switch scenario {
        case "hardware-laptop-missing", "hardware-unknown", "hardware-desktop": return [:]
        case "hardware-laptop-open": return [kAppleClamshellStateKey: false]
        default: return nil
        }
    }

    static var rawHardwareModel: String? {
        switch scenario {
        case "hardware-laptop-missing", "hardware-laptop-open": return "Mac17,9"
        case "hardware-unknown": return "Mac99,99"
        case "hardware-desktop": return "Mac16,11"
        default: return nil
        }
    }

    static func post(_ event: Notification.Name) {
        let workspace = NSWorkspace.shared
        workspace.notificationCenter.post(name: event, object: workspace)
    }
}

@MainActor
extension ADBMenuPanel {
    func runAutomaticRefreshProbe() async throws {
        let probe = AutomaticRefreshProbe.self
        guard let controller, controller.connection.isolatedTrial,
              Bundle.main.bundleIdentifier?.hasPrefix("org.adbexplorer.M3Menu.") == true,
              let port = probe.environment["ADB_EXPLORER_TEST_PORT"].flatMap(UInt16.init),
              let trace = probe.environment["ADB_M3_TRACE"] else {
            throw MenuFixtureError.condition("requires the disposable M3 menu app and listener")
        }
        let isLogin = probe.scenario.hasPrefix("login-")
        try expectM3(probe.launch == (isLogin ? .login : .ordinary), "unexpected cold launch classification")
        await probe.automaticTask?.value

        let ineligibleLaunches = ["ordinary-asleep", "ordinary-inactive", "ordinary-closed", "login-paused", "login-stale",
                                  "hardware-laptop-missing", "hardware-unknown"]
        if probe.wakesAfterLaunch || ineligibleLaunches.contains(probe.scenario) {
            if probe.wakesAfterLaunch || probe.scenario == "login-stale" {
                probe.displayAwakeForFirstWake = true
                probe.post(NSWorkspace.didWakeNotification)
                await probe.automaticTask?.value
            }
            try expectM3(!controller.isOperating && probe.admittedSessions.isEmpty && probe.startedPorts.isEmpty &&
                         AppSleepMenuProbe.refreshCount == 0 && (try Data(contentsOf: URL(fileURLWithPath: trace))).isEmpty,
                         "the ineligible cold launch admitted work, connected to ADB, started ADB or signaled Finder")
            if probe.wakesAfterLaunch || probe.scenario == "login-stale" {
                probe.post(NSWorkspace.screensDidWakeNotification)
                probe.post(NSWorkspace.screensDidWakeNotification)
                await probe.automaticTask?.value
                probe.post(NSWorkspace.screensDidWakeNotification)
                await probe.automaticTask?.value
            } else {
                try await clickM3Refresh()
            }
        }

        try await waitForM3Tracking(controller, port: port)
        try expectM3(probe.admittedSessions.count == 1, "cold launch or fallback did not admit exactly one session")
        if probe.scenario.hasSuffix("-enabled") || probe.scenario == "login-paused" {
            try await fixtureWait("configured login start reached its ADB callback") { probe.startedPorts == [port] }
        } else {
            try expectM3(probe.startedPorts.isEmpty, "unexpected ADB login start")
        }

        switch probe.scenario {
        case "cycles": try await replayM3Wakes(controller, port: port)
        case "login-enabled":
            probe.post(NSWorkspace.willSleepNotification)
            probe.post(NSWorkspace.didWakeNotification)
            probe.post(NSWorkspace.screensDidWakeNotification)
            await probe.automaticTask?.value
            try await waitForM3Tracking(controller, port: port)
            try expectM3(probe.admittedSessions.count == 2 && probe.startedPorts == [port], "screen wake repeated the login start")
        default: break
        }
        print("M3 \(probe.scenario) PASSED")
    }

    private func replayM3Wakes(_ controller: DomainController, port: UInt16) async throws {
        let probe = AutomaticRefreshProbe.self
        for systemFirst in [true, false] {
            let expectedSessions = probe.admittedSessions.count + 1
            let priorSignals = AppSleepMenuProbe.refreshCount
            probe.post(NSWorkspace.willSleepNotification)
            try expectM3(!controller.isOperating && controller.connection.currentServer(on: port) == nil,
                         "system Sleep with the lid open did not close live admission")
            probe.post(NSWorkspace.screensDidSleepNotification)
            let system = NSWorkspace.didWakeNotification
            let screen = NSWorkspace.screensDidWakeNotification
            probe.post(systemFirst ? system : screen)
            await probe.automaticTask?.value
            controller.applicationDidBecomeActive(Notification(name: NSApplication.didBecomeActiveNotification))
            controller.refreshAndroidDevices()
            try expectM3(!controller.isOperating && AppSleepMenuProbe.refreshCount == priorSignals,
                         "a wake with an outstanding blocker allowed a refresh")
            probe.post(systemFirst ? screen : system)
            probe.post(screen)
            await probe.automaticTask?.value
            try await waitForM3Tracking(controller, port: port)
            try expectM3(probe.admittedSessions.count == expectedSessions && AppSleepMenuProbe.refreshCount > priorSignals,
                         "the qualified screen wake failed to refresh exactly once")
        }

        probe.post(NSWorkspace.screensDidSleepNotification)
        probe.post(NSWorkspace.screensDidWakeNotification)
        let staleWake = probe.automaticTask
        probe.post(NSWorkspace.willSleepNotification)
        await staleWake?.value
        probe.post(NSWorkspace.didWakeNotification)
        await probe.automaticTask?.value
        try expectM3(!controller.isOperating && probe.admittedSessions.count == 3, "a stale screen wake overrode later system Sleep")

        probe.post(NSWorkspace.sessionDidResignActiveNotification)
        probe.post(NSWorkspace.screensDidWakeNotification)
        probe.post(NSWorkspace.sessionDidBecomeActiveNotification)
        await probe.automaticTask?.value
        try expectM3(!controller.isOperating, "session activation resumed ADB without a qualifying screen wake")
        try await clickM3Refresh()
        try await waitForM3Tracking(controller, port: port)
        try expectM3(probe.admittedSessions.count == 4 && Set(probe.admittedSessions).count == 4,
                     "resume did not create exactly one fresh epoch per cycle or deliberate Refresh")
    }

    private func waitForM3Tracking(_ controller: DomainController, port: UInt16) async throws {
        try await fixtureWait("ADB tracking and Finder refresh reached the disposable fixtures") {
            if case .devices = controller.connection.state {
                return controller.connection.currentServer(on: port) != nil &&
                    controller.domain === AppSleepMenuProbe.domain && AppSleepMenuProbe.refreshCount > 0
            }
            return false
        }
    }

    private func clickM3Refresh() async throws {
        let window = try fixtureMenuAnchor()
        defer { dismiss(); window.orderOut(nil) }
        guard let anchor = window.contentView else { throw MenuFixtureError.condition("missing fixture menu anchor") }
        show(relativeTo: anchor)
        try expectM3(controller?.isOperating == false, "opening the menu granted work before Refresh")
        try await fixtureClickRefresh()
    }

    private func expectM3(_ condition: Bool, _ failure: String) throws {
        guard condition else { throw MenuFixtureError.condition(failure) }
    }
}
