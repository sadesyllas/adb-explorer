import ADBKit
import AppKit
import Carbon
import FileProvider
import OSLog

@MainActor
final class DomainController: NSObject, NSApplicationDelegate, ObservableObject {
    @Published private(set) var domain: NSFileProviderDomain?
    @Published private(set) var status: String?
    @Published private(set) var isOperating = false
    @Published private(set) var isUnregistering = false
    @Published var stopServersWhenQuitting = false

    let connection = ADBConnectionController()

    private lazy var menu = ADBMenuPanel(controller: self)
    // The installer sends the URL to a running instance. The launch argument
    // keeps a new instance from starting ADB or registering before delivery.
    private let cleanupOnly = CommandLine.arguments.contains("--unregister-and-quit")
    private var finishedLaunching = false
    private var receivedCleanupRequest = false
    private var launchedAtLogin = false
    private var isConfirmingUnregistration = false
    private var isQuitting = false
    private var isReadyToTerminate = false
    private var systemIsWaitingForTermination = false
    private var refreshRequested = false
    private var refreshTask: Task<Void, Never>?
    private var registrationTask: Task<Void, Never>?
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

    func applicationDidFinishLaunching(_ notification: Notification) {
        menu.install()
        finishedLaunching = true
        launchedAtLogin = Self.isLoginLaunch(Self.launchEvent)
        if receivedCleanupRequest {
            confirmUnregisterAndQuit()
        } else if !cleanupOnly {
            startOrdinarySession()
        }
    }

    private func startOrdinarySession() {
        isOperating = true
        status = "Registering ADB Explorer…"
        connection.onSelection = { [weak self] port in try self?.selectServer(port) }
        connection.onStateChange = { [weak self] state in self?.deviceFolders?.receive(state) }
        connection.start(atLogin: launchedAtLogin)
        let resumeRefresh: @MainActor () -> Void = { [weak self] in self?.refreshAndroidDevices() }
        let currentServer: @MainActor () -> ADBLocalServer? = { [weak self] in self?.selectedADBServer() }
        registrationTask = Task {
            defer { registrationTask = nil }
            do {
                let registered = try await registerDomain()
                guard isOperating else { return }
                domain = registered
                listenerVerification.start(on: registered, selectedServer: currentServer, didConnect: resumeRefresh)
                status = nil
                // Retry a signal that was interrupted by a previous app quit,
                // and allow a pre-M2 domain to retire its cached fixture.
                refreshAndroidDevices()
            } catch {
                guard isOperating else { return }
                status = "Could not register ADB Explorer: \(error.localizedDescription)"
                logger.error("Domain registration failed: \(String(describing: error), privacy: .public)")
            }
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        let scheme = Bundle.main.bundleIdentifier?.lowercased()
        guard urls.contains(where: {
            $0.scheme?.lowercased() == scheme && $0.host == "unregister-and-quit" &&
            $0.path.isEmpty && $0.query == nil && $0.fragment == nil
        }) else { return }
        if finishedLaunching {
            confirmUnregisterAndQuit()
        } else {
            receivedCleanupRequest = true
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
        prepareToQuit()
    }

    func confirmUnregisterAndQuit() {
        guard !isUnregistering, !isQuitting, !isConfirmingUnregistration else { return }
        isConfirmingUnregistration = true
        let targets = quitTargets
        menu.dismiss()
        let alert = NSAlert()
        alert.messageText = "Unregister ADB Explorer and Quit?"
        alert.informativeText = "Finish active transfers before continuing. This removes ADB Explorer from Finder, turns off its login item, and keeps any unsynced local files that macOS can recover. Opening the app again restores the Finder location."
        if !targets.isEmpty {
            let ports = targets.map { String($0.port) }.joined(separator: ", ")
            alert.informativeText += "\n\nThe listed ADB servers on ports \(ports) will also stop. This can interrupt other apps using them."
        }
        alert.addButton(withTitle: "Unregister and Quit").keyEquivalent = ""
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\r"
        NSApp.activate(ignoringOtherApps: true)
        let confirmed = alert.runModal() == .alertFirstButtonReturn
        isConfirmingUnregistration = false
        guard confirmed else {
            if !isOperating && shutdownTask == nil {
                if cleanupOnly { prepareToQuit() }
                else { startOrdinarySession() }
            }
            return
        }
        isUnregistering = true
        status = "Unregistering ADB Explorer…"
        let shutdown = quiesce()
        Task {
            await shutdown.value
            do {
                let preserved = try await unregisterSetup()
                domain = nil
                if let preserved { showRecoveryLocation(preserved) }
                isUnregistering = false
                prepareToQuit(stopping: targets)
            } catch {
                logger.error("Unregistration failed: \(String(describing: error), privacy: .public)")
                status = "Cleanup failed. Choose Unregister and Quit again to retry."
                let errorAlert = NSAlert(error: error)
                errorAlert.messageText = "Could Not Unregister ADB Explorer"
                errorAlert.informativeText = "\(error.localizedDescription)\n\nChoose Unregister and Quit again to retry."
                NSApp.activate(ignoringOtherApps: true)
                errorAlert.runModal()
                isUnregistering = false
            }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if isReadyToTerminate { return .terminateNow }
        guard !isUnregistering, !isConfirmingUnregistration else { return .terminateCancel }
        systemIsWaitingForTermination = true
        prepareToQuit()
        return .terminateLater
    }

    private var quitTargets: [ADBLocalServer] {
        stopServersWhenQuitting ? connection.servers : []
    }

    private func prepareToQuit(stopping approvedTargets: [ADBLocalServer]? = nil) {
        guard !isQuitting, !isUnregistering, !isConfirmingUnregistration else { return }
        isQuitting = true
        let targets = approvedTargets ?? quitTargets
        let shutdown = quiesce()

        Task {
            await shutdown.value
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

    /// An in-flight File Provider add can finish despite cancellation. Drain it
    /// before listing domains for removal so it cannot recreate the location.
    private func quiesce() -> Task<Void, Never> {
        if let shutdownTask { return shutdownTask }
        isOperating = false
        let registration = registrationTask
        registration?.cancel()
        let refresh = refreshTask
        refresh?.cancel()
        let listener = listenerVerification.stop()
        let publication = deviceFolders?.stop() ?? []
        let watcher = connection.beginShutdown()
        let shutdown = Task {
            await registration?.value
            await refresh?.value
            await listener?.value
            for task in publication { await task.value }
            await watcher.value
        }
        shutdownTask = shutdown
        return shutdown
    }

    func refreshAndroidDevices() {
        guard isOperating else { return }
        refreshRequested = true
        guard refreshTask == nil, let domain, let manager = NSFileProviderManager(for: domain) else { return }
        refreshTask = Task {
            defer { refreshTask = nil }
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
                            group.addTask { try await manager.signalEnumerator(for: identifier) }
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
        guard isOperating else { return }
        deviceFolders?.refreshDeviceIdentities()
        refreshAndroidDevices()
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

    private static func isLoginLaunch(_ event: NSAppleEventDescriptor?) -> Bool {
        event?.eventClass == kCoreEventClass && event?.eventID == kAEOpenApplication &&
            event?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
    }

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
        guard isOperating, let domain, let manager = NSFileProviderManager(for: domain) else { return }

        Task {
            do {
                let url = try await manager.getUserVisibleURL(for: .rootContainer)
                guard isOperating else { return }
                if NSWorkspace.shared.open(url) {
                    status = nil
                } else {
                    status = "Finder could not open ADB Explorer"
                }
            } catch {
                guard isOperating else { return }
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
