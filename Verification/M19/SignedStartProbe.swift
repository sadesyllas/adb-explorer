// Append to ADBExplorerApp.swift in a separately signed source copy.
import FileProvider
import ApplicationServices

@MainActor
extension ADBMenuPanel {
    func runM19Probe(port: UInt16, mode: String, enableTimeout: Int?) async throws {
        guard let controller, controller.connection.isolatedTrial,
              Bundle.main.bundleIdentifier?.hasPrefix("org.adbexplorer.M19Probe.") == true else {
            throw M19ProbeError.condition("requires the isolated signed Finder domain")
        }
        let connection = controller.connection
        let anchor = try fixtureMenuAnchor()
        defer { dismiss(); anchor.orderOut(nil) }
        guard let anchorView = anchor.contentView else { throw M19ProbeError.condition("missing menu anchor") }
        show(relativeTo: anchorView)
        if !controller.isOperating { try await fixtureClickRefresh() }
        try await waitForM19("the isolated domain was registered") { controller.domain != nil }
        guard let domain = controller.domain, domain.identifier.rawValue.hasPrefix("adb-explorer-m19-"),
              let manager = NSFileProviderManager(for: domain) else {
            throw M19ProbeError.condition("missing isolated Finder domain")
        }

        if mode == "start" {
            guard connection.selectedPort == nil, connection.servers.isEmpty else {
                throw M19ProbeError.condition("the trial must start with empty preferences and no listener")
            }
            if !panel.isVisible { show(relativeTo: anchorView) }
            var offeredDefault = false
            let deadline = Date().addingTimeInterval(5)
            let modal = Timer(timeInterval: 0.05, repeats: true) { timer in
                MainActor.assumeIsolated {
                    if Date() > deadline {
                        timer.invalidate()
                        NSApp.abortModal()
                        return
                    }
                    guard let view = NSApp.modalWindow?.contentView,
                          let field = Self.m19Views(view).compactMap({ $0 as? NSTextField })
                          .first(where: { $0.isEditable }),
                          let start = Self.m19Views(view).compactMap({ $0 as? NSButton })
                          .first(where: { $0.title == "Start" }) else { return }
                    offeredDefault = field.stringValue == "5037"
                    field.stringValue = String(port)
                    NSApp.modalWindow?.makeFirstResponder(start)
                    timer.invalidate()
                    start.performClick(nil)
                }
            }
            RunLoop.main.add(modal, forMode: .modalPanel)
            try await Task.sleep(for: .milliseconds(260))
            try m19Click(fromRight: 60, fromTop: ADBMenuLayout.padding + ADBMenuLayout.barHeight / 2)
            try await waitForM19("the prompt offered 5037") { offeredDefault }
            print("Start ADB… suggested 5037 and the fixture entered \(port).")
        }

        try await waitForM19("the started listener became the confirmed Finder endpoint") {
            connection.selectedPort == port && connection.currentServer(on: port) != nil
                && connection.servers.map(\.port) == [port]
        }
        if !panel.isVisible { show(relativeTo: anchorView) }
        try await Task.sleep(for: .milliseconds(260))
        let labels = await m19MenuLabels()
        guard labels.contains("Port \(port) is current for Finder"), labels.contains("Finder port \(port)") else {
            throw M19ProbeError.condition("the selected port and current-row label are missing: \(labels)")
        }
        let store = try AndroidDevicesLocation.deviceFolderStore()
        let model = "M19 \(port) (1)"
        try await waitForM19("the selected phone is published to the App Group store") {
            (try? store.load().current.folders.map(\.filename)) == [model]
        }
        let stateJSON = try String(contentsOf: store.url, encoding: .utf8)
        print("Menu shows Finder port \(port) and marks its row current. Store: \(stateJSON)")
        if ProcessInfo.processInfo.environment["ADB_M19_MENU_ONLY"] == "1" { return }

        let isEnabled = try await Self.m19DomainEnabled(domain.identifier)
        print("Trial \(domain.displayName) is user enabled: \(isEnabled).")
        if let root = try? await manager.getUserVisibleURL(for: .rootContainer) {
            print("Registered trial root is \(root.path).")
        }
        if !isEnabled {
            print("M19 ENABLE \(domain.displayName) under System Settings → General → Login Items & Extensions → File Providers.")
            let deadline = enableTimeout.map { ContinuousClock.now + .seconds($0) }
            while try await Self.m19DomainEnabled(domain.identifier) == false {
                try Task.checkCancellation()
                if let deadline, ContinuousClock.now >= deadline { throw M19ProbeError.condition("the trial provider is disabled") }
                try await Task.sleep(for: .milliseconds(500))
            }
            print("Trial \(domain.displayName) is now user enabled.")
        }
        if !panel.isVisible { show(relativeTo: anchorView) }
        try await Task.sleep(for: .milliseconds(250))
        guard let view = panel.contentViewController?.view else { throw M19ProbeError.condition("missing Finder icon window") }
        try m19Click(fromRight: ADBMenuLayout.padding + 13 + 26 + 5,
                     fromTop: view.bounds.height - ADBMenuLayout.padding - ADBMenuLayout.barHeight * 2.5 - ADBMenuLayout.spacing * 2)
        let root = try await manager.getUserVisibleURL(for: .rootContainer)
        print("Opened Finder location at \(root.path).")
        try await waitForM19Entry(model, in: root)
        let phone = root.appendingPathComponent(model)
        try await waitForM19Entry("Internal Storage", in: phone)
        let storage = phone.appendingPathComponent("Internal Storage")
        let file = "M19-fixture-\(port).txt"
        try await waitForM19Entry(file, in: storage)
        // A mounted read can ask this host's main actor to verify the ADB
        // listener. Keep it available while the provider supplies the bytes.
        let contents = try await Task.detached {
            try String(contentsOf: storage.appendingPathComponent(file), encoding: .utf8)
        }.value
        guard contents == "M8 reads from port \(port)\n" else { throw M19ProbeError.condition("wrong Finder bytes") }
        print("Finder contents: \(model) / Internal Storage / \(file), read back \(contents.trimmingCharacters(in: .newlines)).")
    }

    private static func m19DomainEnabled(_ identifier: NSFileProviderDomainIdentifier) async throws -> Bool {
        try await NSFileProviderManager.domains().first { $0.identifier == identifier }?.userEnabled == true
    }

    private func waitForM19Entry(_ name: String, in directory: URL) async throws {
        let deadline = ContinuousClock.now + .seconds(18)
        var lastListing = "No listing yet"
        while ContinuousClock.now < deadline {
            do {
                let entries = try await Task.detached {
                    try FileManager.default.contentsOfDirectory(atPath: directory.path)
                }.value
                if entries.contains(name) {
                    print("Finder listed \(entries.sorted()) in \(directory.path).")
                    return
                }
                lastListing = entries.sorted().description
            } catch {
                lastListing = String(describing: error)
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        throw M19ProbeError.condition("Finder did not list \(name) in \(directory.path): \(lastListing)")
    }

    private func m19MenuLabels() async -> Set<String> {
        await Task.detached {
            let app = AXUIElementCreateApplication(getpid())
            func attribute(_ name: String, on element: AXUIElement) -> CFTypeRef? {
                var result: CFTypeRef?
                AXUIElementCopyAttributeValue(element, name as CFString, &result)
                return result
            }
            var pending = attribute(kAXWindowsAttribute, on: app) as? [AXUIElement] ?? []
            var visited: Set<CFHashCode> = []
            var labels: Set<String> = []
            while let element = pending.popLast(), visited.count < 150 {
                guard visited.insert(CFHash(element)).inserted else { continue }
                for key in [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute] {
                    if let label = attribute(key, on: element) as? String { labels.insert(label) }
                }
                pending.append(contentsOf: attribute(kAXChildrenAttribute, on: element) as? [AXUIElement] ?? [])
            }
            return labels
        }.value
    }

    private func m19Click(fromRight: CGFloat, fromTop: CGFloat) throws {
        guard let view = panel.contentViewController?.view, let window = view.window else {
            throw M19ProbeError.condition("the menu panel is not visible")
        }
        let local = NSPoint(x: view.bounds.maxX - fromRight,
                            y: view.isFlipped ? fromTop : view.bounds.maxY - fromTop)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            guard let event = NSEvent.mouseEvent(with: type, location: view.convert(local, to: nil), modifierFlags: [],
                                                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                context: nil, eventNumber: 1, clickCount: 1, pressure: 1) else {
                throw M19ProbeError.condition("could not create a local menu click")
            }
            NSApp.postEvent(event, atStart: false)
        }
    }

    private static func m19Views(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { m19Views($0) }
    }

    private func waitForM19(_ description: String, seconds: Int = 6, condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw M19ProbeError.condition(description)
    }
}

private enum M19ProbeError: Error {
    case condition(String)
}
