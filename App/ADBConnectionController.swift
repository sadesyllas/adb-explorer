import ADBKit
import AppKit
import OSLog
import ServiceManagement

@MainActor
final class ADBConnectionController: ObservableObject {
    @Published private(set) var state: ADBDeviceMonitor.State = .connecting
    @Published private(set) var selectedPort: UInt16?
    @Published private(set) var servers: [ADBLocalServer] = []
    @Published private(set) var restartPorts: Set<UInt16> = []
    @Published private(set) var stoppingPorts: Set<UInt16> = []
    @Published private(set) var loginPort: UInt16?
    @Published private(set) var launchAtLoginStatus: SMAppService.Status = .notRegistered
    @Published private(set) var errorMessage: String?
    var missingExecutablePort: UInt16? { executableRetry?.port }
    var onSelection: ((UInt16?) throws -> Void)?
    var onStateChange: ((ADBDeviceMonitor.State) -> Void)?

    private static let selectedPortKey = "SelectedADBPort"
    private static let loginPortKey = "ADBLoginStartupPort"
    private static let executableKey = "ADBExecutablePath"
    private let defaults: UserDefaults
    private let discovery: ADBLocalServerDiscovery
    private let testPorts: Set<UInt16>?
    private let testSelection: UInt16?
    private let loginStatus: @MainActor () -> SMAppService.Status
    private let unregisterLoginItem: @MainActor () throws -> Void
    private let startADB: @MainActor (URL?, UInt16) async throws -> Bool
    private var executableRetry: ExecutableRetry?
    private var startedPorts: Set<UInt16> = []
    private var discoveryTask: Task<Void, Never>?
    private var refreshRequested = false
    private var menuDiscoveryTask: Task<Void, Never>?
    private var selectionTask: Task<Void, Never>?
    private var initialRestartTask: Task<Void, Never>?
    private var stopTasks: [UInt16: Task<Void, Never>] = [:]
    private var liveSession: UUID?
    private var isShuttingDown = false
    private let logger = Logger(subsystem: "org.adbexplorer.ADBExplorer", category: "Connection")

    private lazy var session = ADBServerSession(verifyServer: { [weak self] port in
        guard let self else { throw CancellationError() }
        return try await self.verifiedServer(on: port)
    }) { [weak self] port in
        guard let self else { throw CancellationError() }
        try await self.startServer(on: port)
    }

    var isolatedTrial: Bool { testPorts != nil }
    private var canStartWork: Bool { liveSession != nil && !isShuttingDown }

    func verifiedServer(on port: UInt16) async throws -> ADBLocalServer {
        guard let session = liveSession else { throw CancellationError() }
        try Task.checkCancellation()
        let server = try await discovery.selectedServer(port: port, knownPorts: knownPorts)
        try Task.checkCancellation()
        guard liveSession == session else { throw CancellationError() }
        return server
    }

    func currentServer(on port: UInt16) -> ADBLocalServer? {
        canStartWork ? session.currentServer(on: port) : nil
    }

    init(loginStatus: @escaping @MainActor () -> SMAppService.Status = { SMAppService.mainApp.status },
         unregisterLoginItem: @escaping @MainActor () throws -> Void = { try SMAppService.mainApp.unregister() },
         startADB: @escaping @MainActor (URL?, UInt16) async throws -> Bool = { executable, port in
             try await ADBServerStarter.startIfMissing(executable: executable, port: port)
         }) {
        self.loginStatus = loginStatus
        self.unregisterLoginItem = unregisterLoginItem
        self.startADB = startADB
        #if DEBUG
        let environment = ProcessInfo.processInfo.environment
        testSelection = environment["ADB_EXPLORER_TEST_PORT"].flatMap(UInt16.init)
        if let ports = environment["ADB_EXPLORER_TEST_PORTS"] {
            testPorts = Set(ports.split(separator: ",").compactMap { UInt16($0) }.filter { $0 > 0 })
        } else {
            testPorts = testSelection.map { [$0] }
        }
        defaults = environment["ADB_EXPLORER_TEST_PREFERENCES"].flatMap(UserDefaults.init(suiteName:)) ?? .standard
        #else
        testSelection = nil
        testPorts = nil
        defaults = .standard
        #endif
        discovery = ADBLocalServerDiscovery(allowedPorts: testPorts)
        loginPort = Self.savedPort(Self.loginPortKey, in: defaults)
    }

    func start(atLogin: Bool) {
        guard !isShuttingDown, liveSession == nil else { return }
        liveSession = UUID()
        refreshLaunchAtLogin()
        session.onStateChange = { [weak self] state in
            guard let self, self.canStartWork else { return }
            let wasConnected = self.state.hasServer
            self.state = state
            self.onStateChange?(state)
            if wasConnected != state.hasServer { self.refreshServers() }
            if case .devices(let devices) = state {
                self.logger.notice("ADB server connected on port \(self.selectedPort ?? 0), transports: \(devices.count)")
            }
        }
        session.onStartFailure = { [weak self] port, error in self?.report(error, port: port) }
        let port = testSelection ?? Self.savedPort(Self.selectedPortKey, in: defaults)
        applySelection(port.flatMap { permits($0) ? $0 : nil }, save: false)
        refreshServers()
        if atLogin, launchAtLoginStatus == .enabled, let loginPort, permits(loginPort) {
            session.start(loginPort)
        }
    }

    func refreshServers() {
        guard canStartWork else { return }
        refreshRequested = true
        guard discoveryTask == nil else { return }
        discoveryTask = Task { [weak self] in await self?.refreshRequestedInventories() }
    }

    private func refreshRequestedInventories() async {
        defer { if !Task.isCancelled { discoveryTask = nil } }
        while refreshRequested && !Task.isCancelled {
            refreshRequested = false
            logger.debug("Refreshing local ADB listeners")
            let current = await discovery.servers(knownPorts: knownPorts)
            guard !Task.isCancelled else { return }
            if servers != current { servers = current }
            session.revalidateSelection(against: current)
        }
    }

    /// Poll only while the popover is visible. Finish each read-only
    /// inventory before waiting for the next one.
    func beginMenuDiscovery() {
        guard canStartWork, menuDiscoveryTask == nil else { return }
        refreshServers()
        menuDiscoveryTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.discoveryTask?.value
                try? await Task.sleep(for: .milliseconds(1500))
                guard !Task.isCancelled, let self else { return }
                self.refreshServers()
            }
        }
    }

    func endMenuDiscovery() {
        menuDiscoveryTask?.cancel()
        menuDiscoveryTask = nil
    }

    func select(_ port: UInt16) {
        applySelection(port, save: true)
    }

    func select(_ target: ADBLocalServer) {
        guard canStartWork else { return }
        selectionTask?.cancel()
        selectionTask = nil
        guard target.port != selectedPort, servers.contains(target), !stoppingPorts.contains(target.port) else { return }
        selectionTask = Task {
            defer { if !Task.isCancelled { selectionTask = nil } }
            do {
                guard try await verifiedServer(on: target.port) == target else { throw ADBHostError.unverifiedServer }
                try Task.checkCancellation()
                guard !stoppingPorts.contains(target.port) else { return }
                select(target.port)
            } catch {
                guard !Task.isCancelled else { return }
                report(error, port: target.port)
                refreshServers()
            }
        }
    }

    func promptForStart() {
        if let session = liveSession,
           let port = promptForPort(title: "Start ADB", action: "Start", suggestion: ADBHostClient.defaultPort),
           liveSession == session {
            startFromMenu(on: port)
        }
    }

    @discardableResult
    func startFromMenu(on port: UInt16) -> Task<Void, Error>? {
        requestStart(on: port, intent: .menu)
    }

    @discardableResult
    private func requestStart(on port: UInt16, intent: StartIntent) -> Task<Void, Error>? {
        guard canStartWork, permits(port) else { return nil }
        startedPorts.insert(port)
        return session.start(port) { [weak self] in
            guard let self else { throw CancellationError() }
            try await self.startServer(on: port, intent: intent)
        }
    }

    func setAutomaticRestart(_ enabled: Bool, for port: UInt16) {
        guard canStartWork else { return }
        session.setAutomaticRestart(enabled, for: port)
        restartPorts = session.restartPorts
    }

    func enableRestartWithoutSelection() {
        guard selectedPort == nil, canStartWork, initialRestartTask == nil else { return }
        initialRestartTask = Task {
            defer { if !Task.isCancelled { initialRestartTask = nil } }
            guard !Task.isCancelled else { return }
            let available = await discovery.servers(knownPorts: knownPorts)
            guard selectedPort == nil, !Task.isCancelled else { return }
            servers = available
            guard let port = session.initialRestartPort(hasAvailableServer: !available.isEmpty), permits(port) else { return }
            select(port)
            if selectedPort == port { setAutomaticRestart(true, for: port) }
        }
    }

    func stop(_ target: ADBLocalServer) {
        let port = target.port
        guard canStartWork, stopTasks[port] == nil else { return }
        let cleanup = session.beginStopping(port)
        restartPorts = session.restartPorts
        stoppingPorts.insert(port)
        stopTasks[port] = Task {
            defer {
                session.finishStopping(port)
                stoppingPorts.remove(port)
                stopTasks[port] = nil
                refreshServers()
            }
            await cleanup.value
            guard !Task.isCancelled else { return }
            await stopVerifiedServers([target])
        }
    }

    /// The caller passes exact listener instances captured from the displayed inventory.
    func stopVerifiedServers(_ targets: [ADBLocalServer]) async {
        guard (canStartWork || isShuttingDown), !Task.isCancelled else { return }
        for target in await discovery.stopTargets(in: targets, knownPorts: knownPorts) {
            guard !Task.isCancelled else { return }
            do {
                if try await target.stopIfPresent() {
                    logger.notice("ADB server stopped on port \(target.port)")
                }
            } catch {
                guard !Task.isCancelled else { return }
                report(error, port: target.port)
            }
        }
    }

    /// Withdraws admission and requests cancellation immediately. Task handles
    /// are cleared so old completions cannot block a subsequent Refresh.
    @discardableResult
    func pause() -> [Task<Void, Never>] {
        liveSession = nil
        endMenuDiscovery()
        session.pause()
        let tasks = [discoveryTask, selectionTask, initialRestartTask].compactMap { $0 } + Array(stopTasks.values)
        tasks.forEach { $0.cancel() }
        discoveryTask = nil
        selectionTask = nil
        initialRestartTask = nil
        refreshRequested = false
        state = .connecting
        return tasks
    }

    func resume() {
        guard liveSession == nil, !isShuttingDown else { return }
        liveSession = UUID()
        applySelection(selectedPort, save: false)
        session.resume()
    }

    func beginShutdown() -> Task<Void, Never> {
        isShuttingDown = true
        let tasks = pause()
        let cleanup = session.beginShutdown()
        return Task {
            await cleanup.value
            for task in tasks { await task.value }
        }
    }

    func refreshLaunchAtLogin() {
        launchAtLoginStatus = loginStatus()
    }

    func configureLoginStartup() {
        guard let session = liveSession,
              let port = promptForPort(title: "Start ADB at Login", action: "Save Port",
                                       suggestion: loginPort ?? ADBHostClient.defaultPort),
              liveSession == session else { return }
        do {
            if launchAtLoginStatus != .enabled && launchAtLoginStatus != .requiresApproval {
                try SMAppService.mainApp.register()
            }
            defaults.set(Int(port), forKey: Self.loginPortKey)
            loginPort = port
            clearFeedback()
        } catch { report(error) }
        refreshLaunchAtLogin()
    }

    func disableLoginStartup() {
        guard canStartWork else { return }
        do {
            try unregisterLoginStartup()
            clearFeedback()
        } catch { report(error) }
    }

    /// Clear the saved startup port once the login item is absent.
    func unregisterLoginStartup() throws {
        defer { refreshLaunchAtLogin() }
        let initialStatus = loginStatus()
        switch initialStatus {
        case .notRegistered, .notFound:
            // A fresh app can have no login record. Asking macOS to remove
            // it anyway can fail with "Operation not permitted."
            break
        case .enabled, .requiresApproval:
            do {
                try unregisterLoginItem()
            } catch {
                let finalStatus = loginStatus()
                let failure = error as NSError
                let jobNotFound: Bool
                if #available(macOS 15.0, *) {
                    jobNotFound = failure.domain == SMAppServiceErrorDomain && failure.code == kSMErrorJobNotFound
                } else {
                    jobNotFound = false
                }
                // System Settings may have removed the job after the first
                // check. A generic denial does not prove a job is gone.
                guard finalStatus == .notRegistered || (finalStatus == .notFound && jobNotFound) else {
                    logger.error("Login item removal failed from status \(initialStatus.rawValue) to \(finalStatus.rawValue): \(failure.domain, privacy: .public) \(failure.code)")
                    throw error
                }
            }
        @unknown default:
            throw LoginItemStatusUnknown()
        }
        defaults.removeObject(forKey: Self.loginPortKey)
        loginPort = nil
    }

    private struct LoginItemStatusUnknown: LocalizedError {
        var errorDescription: String? { "macOS could not determine the login item’s registration status." }
    }

    func chooseExecutable() {
        guard let accept = executablePickerAction() else { return }
        let panel = NSOpenPanel()
        panel.title = "Choose the Android Platform Tools adb executable"
        panel.prompt = "Choose"
        NSApp.activate(ignoringOtherApps: true)
        panel.begin { response in
            guard response == .OK, let file = panel.url else { return }
            _ = accept(file)
        }
    }

    /// Captures the request shown by the picker. Changing Finder's selection
    /// while the picker is open can clear the feedback before the file arrives.
    func executablePickerAction() -> (@MainActor (URL) -> Task<Void, Error>?)? {
        guard let retry = executableRetry, let session = liveSession else { return nil }
        return { [weak self] file in
            guard let self, self.liveSession == session else { return nil }
            guard file.lastPathComponent == "adb", ADBExecutableLocation.isExecutable(file) else {
                self.report(ServerControlError.invalidExecutable(retry.intent), port: retry.port)
                return nil
            }
            self.defaults.set(file.path, forKey: Self.executableKey)
            self.clearFeedback()
            return self.requestStart(on: retry.port, intent: retry.intent)
        }
    }

    private var knownPorts: Set<UInt16> {
        var ports: Set<UInt16> = [ADBHostClient.defaultPort]
        if let selectedPort { ports.insert(selectedPort) }
        if let loginPort { ports.insert(loginPort) }
        return ports.union(startedPorts).union(testPorts ?? [])
    }

    private func permits(_ port: UInt16) -> Bool {
        port > 0 && (testPorts?.contains(port) ?? true)
    }

    private func applySelection(_ port: UInt16?, save: Bool) {
        guard canStartWork, port.map(permits) ?? true else { return }
        do {
            try onSelection?(port)
            if save, let port { defaults.set(Int(port), forKey: Self.selectedPortKey) }
            selectedPort = port
            if save { clearFeedback() }
            session.select(port)
            refreshServers()
        } catch { report(error, port: port) }
    }

    private func promptForPort(title: String, action: String, suggestion: UInt16) -> UInt16? {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = "Enter a local TCP port from 1 to 65535."
        alert.addButton(withTitle: action)
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(string: String(suggestion))
        field.frame.size = NSSize(width: 128, height: 24)
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        NSApp.activate(ignoringOtherApps: true)
        while alert.runModal() == .alertFirstButtonReturn {
            if let port = UInt16(field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)), permits(port) {
                clearFeedback()
                return port
            }
            alert.informativeText = "Enter an allowed local TCP port from 1 to 65535."
        }
        return nil
    }

    private func startServer(on port: UInt16, intent: StartIntent = .background) async throws {
        guard canStartWork else { throw CancellationError() }
        try Task.checkCancellation()
        guard permits(port) else { return }
        let executable = ADBExecutableLocation.find(fallback: defaults.string(forKey: Self.executableKey))
        logger.notice("Checking ADB startup on port \(port)")
        let started: Bool
        do {
            started = try await startADB(executable, port)
        } catch let error as ADBServerStarter.MissingExecutable {
            throw ServerControlError.missingExecutable(error, intent)
        }
        try Task.checkCancellation()
        if missingExecutablePort == port { clearFeedback() }
        refreshServers()
        if started && intent == .menu { try await selectStartedServerIfUnselected(port) }
    }

    private func selectStartedServerIfUnselected(_ port: UInt16) async throws {
        while selectedPort == nil {
            try Task.checkCancellation()
            // A row choice revalidates its listener asynchronously. Let that
            // choice settle before using the startup result as a fallback.
            if let selectionTask {
                await selectionTask.value
                continue
            }
            _ = try await verifiedServer(on: port)
            try Task.checkCancellation()
            if selectionTask != nil { continue }
            if selectedPort == nil { select(port) }
            return
        }
    }

    private static func savedPort(_ key: String, in defaults: UserDefaults) -> UInt16? {
        let value = defaults.integer(forKey: key)
        return value > 0 ? UInt16(exactly: value) : nil
    }

    private func clearFeedback() {
        executableRetry = nil
        errorMessage = nil
    }

    private func report(_ error: Error, port: UInt16? = nil) {
        switch error as? ServerControlError {
        case .missingExecutable(_, let intent), .invalidExecutable(let intent):
            executableRetry = port.map { ExecutableRetry(port: $0, intent: intent) }
        case nil:
            executableRetry = nil
        }
        errorMessage = port.map { "Port \(String($0)) · \(error.localizedDescription)" } ?? error.localizedDescription
        logger.error("\(self.errorMessage ?? "", privacy: .public)")
    }

    private enum StartIntent { case menu, background }

    private struct ExecutableRetry {
        let port: UInt16
        let intent: StartIntent
    }

    private enum ServerControlError: LocalizedError {
        case missingExecutable(ADBServerStarter.MissingExecutable, StartIntent)
        case invalidExecutable(StartIntent)

        var errorDescription: String? {
            switch self {
            case .missingExecutable(let error, _): return error.errorDescription
            case .invalidExecutable: return "Choose the executable named adb from Android Platform Tools."
            }
        }
    }
}

enum ADBExecutableLocation {
    /// Find a conventional Platform Tools installation without depending on
    /// an interactive shell. Reuse an explicitly picked path as a fallback.
    static func find(fallback: String?, environment: [String: String] = ProcessInfo.processInfo.environment,
                     home: URL = FileManager.default.homeDirectoryForCurrentUser,
                     brewBins: [String] = ["/opt/homebrew/bin", "/usr/local/bin"]) -> URL? {
        var candidates: [URL] = []
        for key in ["ANDROID_HOME", "ANDROID_SDK_ROOT"] {
            if let directory = environment[key], directory.hasPrefix("/") {
                candidates.append(URL(fileURLWithPath: directory).appendingPathComponent("platform-tools/adb"))
            }
        }
        candidates.append(home.appendingPathComponent("Library/Android/sdk/platform-tools/adb"))
        for directory in brewBins {
            candidates.append(URL(fileURLWithPath: directory).appendingPathComponent("adb"))
        }
        for directory in (environment["PATH"] ?? "").split(separator: ":") where directory.hasPrefix("/") {
            candidates.append(URL(fileURLWithPath: String(directory)).appendingPathComponent("adb"))
        }
        if let fallback { candidates.append(URL(fileURLWithPath: fallback)) }
        return candidates.first(where: isExecutable)
    }

    static func isExecutable(_ url: URL) -> Bool {
        let values = try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey])
        return values?.isRegularFile == true && FileManager.default.isExecutableFile(atPath: url.path)
    }
}

private extension ADBDeviceMonitor.State {
    var hasServer: Bool {
        if case .devices = self { return true }
        return false
    }
}
