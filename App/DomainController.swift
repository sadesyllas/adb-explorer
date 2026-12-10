import ADBKit
import AppKit
import Carbon
import FileProvider
import IOKit.pwr_mgt
import OSLog

@MainActor
final class DomainController: NSObject, NSApplicationDelegate, ObservableObject {
    @Published private(set) var domain: NSFileProviderDomain?
    @Published private(set) var status: String?
    @Published private(set) var isQuitting = false
    @Published var stopServersWhenQuitting = false
    @Published private var activity = AppActivity()

    var isOperating: Bool { liveSessionID != nil }
    var liveSessionID: UUID? { activity.sessionID }
    var canRefreshAndroidDevices: Bool { activity.canRefresh && !isQuitting }

    let connection = ADBConnectionController()

    private lazy var menu = ADBMenuPanel(controller: self)
    private var workspaceObservers: [NSObjectProtocol] = []
    private var hasStartedConnection = false
    private var isReadyToTerminate = false
    private var systemIsWaitingForTermination = false
    private var refreshRequested = false
    private var refreshTask: Task<Void, Never>?
    private var registrationTask: Task<Void, Never>?
    private var finderOpenTask: Task<Void, Never>?
    private var shutdownTask: Task<Void, Never>?
    private var selectedPublisherPort: UInt16?
    private let logger = Logger(subsystem: "org.adbexplorer.ADBExplorer", category: "Domain")
    private let listenerVerification = FinderListenerVerification()
    private var deviceFolders: DeviceFolderPublisher?

    private static func markerHost(port: UInt16) -> ADBHostClient? {
        #if DEBUG
        // Physical USB verification can use someone else's live server
        // without writing any forward records.
        if ProcessInfo.processInfo.environment["ADB_EXPLORER_TEST_PRESERVE_FORWARDS"] == "1" { return nil }
        #endif
        return ADBHostClient(port: port)
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        let workspace = NSWorkspace.shared
        let observations: [(Notification.Name, AppActivity.Blocker, Bool)] = [
            (NSWorkspace.willSleepNotification, .systemSleep, true),
            (NSWorkspace.didWakeNotification, .systemSleep, false),
            (NSWorkspace.screensDidSleepNotification, .displaySleep, true),
            (NSWorkspace.screensDidWakeNotification, .displaySleep, false),
            (NSWorkspace.sessionDidResignActiveNotification, .inactiveSession, true),
            (NSWorkspace.sessionDidBecomeActiveNotification, .inactiveSession, false),
        ]
        for (name, blocker, blocked) in observations {
            // Apply the notification before deferring any automatic refresh.
            let observer = workspace.notificationCenter.addObserver(forName: name, object: workspace, queue: .main) {
                [weak self] _ in
                MainActor.assumeIsolated { self?.workspaceActivityChanged(blocker, blocked: blocked) }
            }
            workspaceObservers.append(observer)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        menu.install()
        guard shutdownTask == nil else { return }
        if let cleanupArgument = Bundle.main.object(forInfoDictionaryKey: "ADBExplorerCleanupArgument") as? String,
           CommandLine.arguments.contains(cleanupArgument) {
            quit()
        } else {
            status = Self.pausedStatus
            if let request = activity.finishLaunch(Self.launchType()) { scheduleAutomaticRefresh(request) }
        }
    }

    deinit {
        for observer in workspaceObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
    }

    private static let pausedStatus = "Paused. Refresh Android Devices to resume."

    private func workspaceActivityChanged(_ blocker: AppActivity.Blocker, blocked: Bool) {
        guard blocked else {
            if let request = activity.clear(blocker) { scheduleAutomaticRefresh(request) }
            return
        }
        guard activity.suspend(for: blocker) else { return }
        status = Self.pausedStatus
        registrationTask?.cancel()
        _ = cancelLiveWork()
        connection.pause()
        logger.notice("Paused live Android work")
    }

    private func scheduleAutomaticRefresh(_ request: AppActivity.AutomaticRefresh) {
        Task { [weak self] in
            guard let self, let start = activity.resumeAutomatically(request, evidence: Self.automaticRefreshEvidence())
            else { return }
            logger.notice("Resumed live Android work from automatic refresh")
            startLiveWork(start)
        }
    }

    private func startLiveWork(_ start: AppActivity.Start) {
        status = nil
        if hasStartedConnection {
            connection.resume()
        } else {
            hasStartedConnection = true
            connection.onSelection = { [weak self] port in try self?.selectServer(port) }
            connection.onStateChange = { [weak self] state in self?.deviceFolders?.receive(state) }
            connection.start(atLogin: start == .login)
        }
        if menu.interactiveDisplayID != nil { connection.beginMenuDiscovery() }
        startFinderSession()
    }

    private func startFinderSession() {
        guard let session = liveSessionID else { return }
        if let domain {
            listenerVerification.start(on: domain, session: session, isCurrent: { [weak self] in
                self?.liveSessionID == session
            }, selectedServer: { [weak self] in
                guard let self, self.liveSessionID == session else { return nil }
                return self.selectedADBServer()
            }, didConnect: { [weak self] in
                guard let self, self.liveSessionID == session else { return }
                self.refreshAndroidDevices()
            })
            refreshAndroidDevices()
            return
        }
        guard registrationTask == nil else { return }
        status = "Registering ADB Explorer…"
        registrationTask = Task {
            defer {
                registrationTask = nil
                // A cancelled add can still finish. Serialize registration
                // across sessions and resume with the domain macOS retained.
                if Task.isCancelled { startFinderSession() }
            }
            do {
                try Task.checkCancellation()
                let registered = try await registerDomain()
                try Task.checkCancellation()
                domain = registered
                status = nil
                // Retry a signal that was interrupted by a previous app quit,
                // and allow a pre-M2 domain to retire its cached fixture.
                startFinderSession()
            } catch {
                guard !Task.isCancelled else { return }
                status = "Could not register ADB Explorer: \(error.localizedDescription)"
                logger.error("Domain registration failed: \(String(describing: error), privacy: .public)")
            }
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        guard isOperating else { return }
        connection.refreshLaunchAtLogin()
        connection.refreshServers()
    }

    func applicationDidChangeScreenParameters(_ notification: Notification) {
        menu.screenDidChange()
    }

    private func selectedADBServer() -> ADBLocalServer? {
        connection.selectedPort.flatMap { connection.currentServer(on: $0) }
    }

    @objc func quit() {
        guard !isQuitting else { return }
        isQuitting = true
        let targets = stopServersWhenQuitting ? connection.servers : []
        menu.dismiss()
        status = "Unregistering ADB Explorer…"
        let shutdown = quiesce()
        Task {
            await shutdown.value
            do {
                let preserved = try await unregisterSetup()
                domain = nil
                if let preserved { showRecoveryLocation(preserved) }
            } catch {
                logger.error("Unregistration failed: \(String(describing: error), privacy: .public)")
                status = "Cleanup failed. Choose Quit again to retry."
                let alert = NSAlert(error: error)
                alert.messageText = "Could Not Unregister ADB Explorer"
                alert.informativeText = "\(error.localizedDescription)\n\nChoose Quit again to retry."
                NSApp.activate(ignoringOtherApps: true)
                alert.runModal()
                if systemIsWaitingForTermination {
                    systemIsWaitingForTermination = false
                    NSApp.reply(toApplicationShouldTerminate: false)
                }
                isQuitting = false
                return
            }
            if !targets.isEmpty { await connection.stopVerifiedServers(targets) }
            logger.notice("ADB Explorer is quitting")
            isReadyToTerminate = true
            if systemIsWaitingForTermination {
                NSApp.reply(toApplicationShouldTerminate: true)
            } else {
                // Asking AppKit to terminate first can enter a nested run loop
                // while the main-actor task that must reply is still executing.
                NSApp.terminate(nil)
            }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if isReadyToTerminate { return .terminateNow }
        systemIsWaitingForTermination = true
        quit()
        return .terminateLater
    }

    /// An in-flight File Provider add can finish despite cancellation. Drain it
    /// before listing domains for removal so it cannot recreate the location.
    private func quiesce() -> Task<Void, Never> {
        if let shutdownTask { return shutdownTask }
        activity.terminate()
        let registration = registrationTask
        registration?.cancel()
        let liveTasks = cancelLiveWork()
        let watcher = connection.beginShutdown()
        let shutdown = Task {
            await registration?.value
            for task in liveTasks { await task.value }
            await watcher.value
        }
        shutdownTask = shutdown
        return shutdown
    }

    private func cancelLiveWork() -> [Task<Void, Never>] {
        let tasks = [refreshTask, finderOpenTask].compactMap { $0 }
        tasks.forEach { $0.cancel() }
        refreshTask = nil
        finderOpenTask = nil
        refreshRequested = false
        let listener = listenerVerification.stop()
        let publication = deviceFolders?.stop() ?? []
        deviceFolders = nil
        return tasks + listener + publication
    }

    func refreshAndroidDevices() {
        guard isOperating else { return }
        refreshRequested = true
        guard refreshTask == nil, let domain, let manager = NSFileProviderManager(for: domain) else { return }
        refreshTask = Task {
            defer { if !Task.isCancelled { refreshTask = nil } }
            var retryDelay = Duration.seconds(1)
            while refreshRequested && !Task.isCancelled {
                refreshRequested = false
                do {
                    let devices = Set(try AndroidDevicesLocation.deviceFolderStore().load().current.folders.map(\.id))
                    let visited = try AndroidDevicesLocation.browseStore().load().visitedDirectories
                    let roots = devices.map { AndroidBrowseState.identifier(deviceID: $0) }
                    let activeFolders = visited.filter { devices.contains($0.value) }.keys
                    let folders = Set(roots).union(activeFolders).map(NSFileProviderItemIdentifier.init(rawValue:))
                    logger.info("Signaling \(folders.count) Android folders for refresh")
                    try await withThrowingTaskGroup(of: Void.self) { group in
                        for identifier in folders + [.rootContainer, .workingSet] {
                            guard group.addTaskUnlessCancelled(operation: {
                                try Task.checkCancellation()
                                try await manager.signalEnumerator(for: identifier)
                            }) else { break }
                        }
                        try await group.waitForAll()
                    }
                    retryDelay = .seconds(1)
                } catch {
                    guard !Task.isCancelled else { break }
                    logger.error("Could not signal Android folders: \(error.localizedDescription, privacy: .public)")
                    refreshRequested = true
                    try? await Task.sleep(for: retryDelay)
                    retryDelay = min(retryDelay * 2, .seconds(30))
                }
            }
        }
    }

    func requestAndroidDevicesRefresh() {
        guard canRefreshAndroidDevices, let display = menu.interactiveDisplayID,
              Self.isDisplayAwake(display), Self.isLocalSessionActive else { return }
        if let start = activity.resumeForRefresh() {
            logger.notice("Resumed live Android work from the Refresh action")
            startLiveWork(start)
            return
        }
        guard isOperating else { return }
        deviceFolders?.refreshDeviceIdentities()
        startFinderSession()
    }

    private func selectServer(_ port: UInt16?) throws {
        guard selectedPublisherPort != port || deviceFolders == nil else { return }
        let store = try AndroidDevicesLocation.deviceFolderStore()
        let selection = try store.selectServer(port: port)
        deviceFolders?.stop()
        selectedPublisherPort = port
        deviceFolders = port.map { port in
            DeviceFolderPublisher(
                openStore: AndroidDevicesLocation.deviceFolderStore, port: port, selectionID: selection,
                markerHost: Self.markerHost(port: port),
                devicesAtFormerPort: { [weak self] formerPort in
                    guard let self else { throw CancellationError() }
                    return try await self.connection.verifiedServer(on: formerPort).devices()
                },
                verifiedServer: { [weak self] in self?.connection.currentServer(on: port) },
                didCommit: { [weak self] in self?.refreshAndroidDevices() },
                didFail: { [weak self] error in
                    self?.logger.error("Could not publish device folders: \(error.localizedDescription, privacy: .public)")
                }
            )
        }
        if port == nil { refreshAndroidDevices() }
    }

    private static func launchType() -> AppActivity.Launch {
        guard let event = launchEvent, event.eventClass == kCoreEventClass, event.eventID == kAEOpenApplication
        else { return .unattended }
        switch event.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue {
        case keyAELaunchedAsLogInItem: return .login
        case keyAELaunchedAsServiceItem: return .unattended
        default: return .ordinary
        }
    }

    private static func automaticRefreshEvidence() -> AppActivity.AutomaticEvidence {
        let displayAwake = NSScreen.screens.contains { isDisplayAwake($0.displayID) }
        let isSessionActive = isLocalSessionActive
        let lid = displayAwake && isSessionActive ? lidState() : .unreadable
        return .init(isDisplayAwake: displayAwake, isLocalSessionActive: isSessionActive, lid: lid)
    }

    private static func isDisplayAwake(_ displayID: CGDirectDisplayID) -> Bool {
        displayID != 0 && CGDisplayIsActive(displayID) == 1 && CGDisplayIsAsleep(displayID) == 0
    }

    private static var isLocalSessionActive: Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return session[kCGSessionOnConsoleKey as String] as? Bool == true
    }

    private static func lidState() -> AppActivity.AutomaticEvidence.Lid {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != IO_OBJECT_NULL else { return .unreadable }
        defer { IOObjectRelease(root) }
        var properties: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(root, &properties, kCFAllocatorDefault, 0) == KERN_SUCCESS,
              let registry = properties?.takeRetainedValue() else { return .unreadable }
        let snapshot = registry as NSDictionary
        guard let lid = snapshot[kAppleClamshellStateKey] else {
            guard snapshot[kAppleClamshellCausesSleepKey] == nil,
                  let model = hardwareModel, lidlessModels.contains(model) else { return .unreadable }
            return .absent
        }
        guard CFGetTypeID(lid as CFTypeRef) == CFBooleanGetTypeID(), let closed = lid as? Bool else { return .unreadable }
        return closed ? .closed : .open
    }

    private static var hardwareModel: String? {
        let platform = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        guard platform != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(platform) }
        guard let model = IORegistryEntryCreateCFProperty(platform, "model" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? Data else { return nil }
        return String(bytes: model.prefix(while: { $0 != 0 }), encoding: .utf8)
    }

    // Use exact identifiers from Apple's desktop model documentation because
    // the generic Mac prefix spans desktops and laptops.
    private static let lidlessModels: Set<String> = [
        // https://support.apple.com/108054 (iMac)
        "iMac18,1", "iMac18,2", "iMac18,3", "iMac19,1", "iMac19,2", "iMac20,1", "iMac20,2",
        "iMac21,1", "iMac21,2", "iMacPro1,1", "Mac15,4", "Mac15,5", "Mac16,2", "Mac16,3", "Mac18,2", "Mac18,3",
        // https://support.apple.com/102852 (Mac mini)
        "Macmini8,1", "Macmini9,1", "Mac14,3", "Mac14,12", "Mac16,10", "Mac16,11", "Mac17,16", "Mac18,5",
        // https://support.apple.com/102231 (Mac Studio)
        "Mac13,1", "Mac13,2", "Mac14,13", "Mac14,14", "Mac15,14", "Mac16,9", "Mac17,14", "Mac17,15",
        // https://support.apple.com/102887 (Mac Pro)
        "MacPro7,1", "Mac14,8",
    ]

    private static var launchEvent: NSAppleEventDescriptor? {
        #if DEBUG
        // The signed verification runner can inject the SDK's login event marker
        // without logging out of the user's session.
        if ProcessInfo.processInfo.environment["ADB_EXPLORER_TEST_LOGIN_EVENT"] == "1" {
            let event = NSAppleEventDescriptor(eventClass: kCoreEventClass, eventID: kAEOpenApplication,
                                               targetDescriptor: nil, returnID: -1, transactionID: 0)
            event.setParam(NSAppleEventDescriptor(enumCode: keyAELaunchedAsLogInItem), forKeyword: keyAEPropData)
            return event
        }
        #endif
        return NSAppleEventManager.shared().currentAppleEvent
    }

    func openInFinder() {
        guard isOperating, finderOpenTask == nil, let domain,
              let manager = NSFileProviderManager(for: domain) else { return }

        finderOpenTask = Task {
            defer { if !Task.isCancelled { finderOpenTask = nil } }
            do {
                try Task.checkCancellation()
                let url = try await manager.getUserVisibleURL(for: .rootContainer)
                try Task.checkCancellation()
                if NSWorkspace.shared.open(url) {
                    status = nil
                } else {
                    status = "Finder could not open ADB Explorer"
                }
            } catch {
                guard !Task.isCancelled else { return }
                status = "Could not open ADB Explorer: \(error.localizedDescription)"
                logger.error("Could not resolve Finder location: \(String(describing: error), privacy: .public)")
            }
        }
    }

    private static let domainIdentifier = NSFileProviderDomainIdentifier(AndroidDevicesLocation.identifier)

    private func registerDomain() async throws -> NSFileProviderDomain {
        let domains = try await NSFileProviderManager.domains()
        try Task.checkCancellation()
        let existing = domains.first { $0.identifier == Self.domainIdentifier }
        if let existing, existing.displayName == AndroidDevicesLocation.displayName {
            logger.notice("Reused ADB Explorer domain")
            return existing
        }

        // Adding a registered identifier updates its name and hidden state in place.
        let domain = NSFileProviderDomain(identifier: Self.domainIdentifier, displayName: AndroidDevicesLocation.displayName)
        if let existing { domain.isHidden = existing.isHidden }
        try await NSFileProviderManager.add(domain)
        logger.notice("Registered ADB Explorer domain")
        return domain
    }

    private func removeDomain() async throws -> URL? {
        let domains = try await NSFileProviderManager.domains()
        guard let owned = domains.first(where: { $0.identifier == Self.domainIdentifier }) else { return nil }
        return try await NSFileProviderManager.remove(owned, mode: .preserveDirtyUserData)
    }

    private func unregisterSetup() async throws -> URL? {
        do {
            try connection.unregisterLoginStartup()
        } catch {
            throw CleanupError.login(error)
        }
        do {
            return try await removeDomain()
        } catch {
            throw CleanupError.finder(error)
        }
    }

    private enum CleanupError: LocalizedError {
        case login(any Error)
        case finder(any Error)

        var errorDescription: String? {
            switch self {
            case .login(let error):
                """
                Could not remove the login item. \(error.localizedDescription)

                In System Settings → General → Login Items & Extensions, remove ADB Explorer from Open at Login if it appears there.
                """
            case .finder(let error): "Could not remove the Finder location. \(error.localizedDescription)"
            }
        }
    }

    private enum RecoveryDirectory {
        case available, absent, unverified

        init(at location: URL) {
            do {
                guard try location.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
                    self = .unverified
                    return
                }
                _ = try FileManager.default.contentsOfDirectory(at: location, includingPropertiesForKeys: nil)
                self = .available
            } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
                self = .absent
            } catch {
                self = .unverified
            }
        }
    }

    private func showRecoveryLocation(_ location: URL) {
        let recovery = RecoveryDirectory(at: location)
        if recovery == .absent {
            logger.notice("The reported recovery directory does not exist")
            return
        }
        let alert = NSAlert()
        if recovery == .available {
            alert.messageText = "macOS Recovery Folder"
            alert.informativeText = "Check this folder for unsynced files.\n\n\(location.path)"
            alert.addButton(withTitle: "Show in Finder and Quit")
        } else {
            alert.messageText = "Check This Possible Recovery Location"
            alert.informativeText = "ADB Explorer could not verify the recovery path reported by macOS.\n\n\(location.path)"
        }
        alert.addButton(withTitle: "Quit")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn, recovery == .available {
            NSWorkspace.shared.activateFileViewerSelecting([location])
        }
    }
}
