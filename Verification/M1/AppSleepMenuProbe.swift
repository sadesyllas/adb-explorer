// Appended to ADBExplorerApp.swift in the isolated M1 menu replay.
import FileProvider

@MainActor
enum AppSleepMenuProbe {
    static let domain = NSFileProviderDomain(identifier: .init("adb-explorer-m1-menu-probe"), displayName: "M1 Menu Probe")
    private static var isRegistered = false
    static var refreshCount = 0

    static func registerDomain() throws -> NSFileProviderDomain {
        guard !isRegistered else { throw MenuFixtureError.condition("the app tried to register the domain again") }
        isRegistered = true
        return domain
    }

    static func removeDomain() throws -> URL? {
        guard isRegistered else { throw MenuFixtureError.condition("the app tried to remove an absent domain") }
        isRegistered = false
        print("M1 PAUSED QUIT REMOVED FIXTURE DOMAIN")
        return nil
    }
}

@MainActor
extension ADBMenuPanel {
    func runAppSleepMenuProbe() async throws {
        guard let controller, controller.connection.isolatedTrial,
              Bundle.main.bundleIdentifier?.hasPrefix("org.adbexplorer.M1Menu.") == true,
              let port = ProcessInfo.processInfo.environment["ADB_EXPLORER_TEST_PORT"].flatMap(UInt16.init) else {
            throw MenuFixtureError.condition("requires the disposable M1 menu app and listener")
        }
        let window = try fixtureMenuAnchor()
        defer { window.orderOut(nil) }
        guard let anchor = window.contentView else { throw MenuFixtureError.condition("missing fixture menu anchor") }

        show(relativeTo: anchor)
        try expectM1(!controller.isOperating, "opening the menu granted startup work")
        try await fixtureClickRefresh()
        let isTracking = {
            if case .devices = controller.connection.state { return controller.connection.currentServer(on: port) != nil }
            return false
        }
        try await fixtureWait("Refresh confirmed the listener and domain") {
            isTracking() && controller.domain === AppSleepMenuProbe.domain
        }

        let workspace = NSWorkspace.shared
        for (sleep, wake) in [(NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification),
                              (NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification)] {
            let session = controller.liveSessionID
            workspace.notificationCenter.post(name: sleep, object: workspace)
            try expectM1(!controller.isOperating && controller.connection.currentServer(on: port) == nil,
                         "the workspace sleep notification did not close admission")
            try expectM1(controller.domain === AppSleepMenuProbe.domain && controller.connection.selectedPort == port,
                         "sleep lost the domain or selected port")

            workspace.notificationCenter.post(name: wake, object: workspace)
            controller.applicationDidBecomeActive(Notification(name: NSApplication.didBecomeActiveNotification))
            dismiss()
            show(relativeTo: anchor)
            try expectM1(!controller.isOperating && controller.connection.currentServer(on: port) == nil,
                         "wake or reopening the menu admitted work without Refresh")

            try await fixtureClickRefresh()
            try expectM1(controller.liveSessionID != session, "Refresh reused the session that sleep revoked")
            try await fixtureWait("the refreshed session resumed tracking the selected listener", until: isTracking)
        }

        workspace.notificationCenter.post(name: NSWorkspace.willSleepNotification, object: workspace)
        try expectM1(!controller.isOperating, "the fixture must enter Quit from a paused session")
        guard let commandQ = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                                             timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                                             context: nil, characters: "q", charactersIgnoringModifiers: "q",
                                             isARepeat: false, keyCode: 12),
              NSApp.mainMenu?.performKeyEquivalent(with: commandQ) == true else {
            throw MenuFixtureError.condition("the app did not dispatch its Quit shortcut")
        }
        try expectM1(controller.isQuitting && !controller.canRefreshAndroidDevices, "Quit did not enter paused cleanup")
        print("M1 WORKSPACE AND MENU PASSED")
    }

    private func expectM1(_ condition: Bool, _ failure: String) throws {
        guard condition else { throw MenuFixtureError.condition(failure) }
    }
}
