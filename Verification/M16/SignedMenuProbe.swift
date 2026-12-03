// Append to ADBExplorerApp.swift in a disposable, separately signed source copy.
import ApplicationServices
import Vision

@MainActor
enum M16Metrics {
    static var scans = 0
    static var starts = 0
    static var restartActions = 0
    static var finderRequests = 0
    static var finderLaunches = 0
    static var probeAnchor: NSView?
}

@MainActor
extension ADBMenuPanel {
    /// Uses the app's own menu panel and local AppKit accessibility objects.
    /// No global Accessibility grant or desktop event injection is needed.
    func runM16Probe(directory: URL, first: UInt16, second: UInt16, extras: Set<UInt16>) async throws {
        setbuf(stdout, nil)
        guard let controller else { throw ProbeError.check("missing controller") }
        let connection = controller.connection
        let now = ContinuousClock()
        try await waitFor("status bar button window") { statusItem?.button?.window != nil }
        guard let statusButton = statusItem?.button else { throw ProbeError.check("missing status button") }
        print("Status item frame \(statusButton.frame) visible \(statusButton.visibleRect) in \(String(describing: statusButton.window))")
        let nativeStatus = await pressNativeStatusItem()
        try await Task.sleep(for: .milliseconds(200))
        print("Signed process status-item press: \(nativeStatus), menu panel shown: \(panel.isVisible)")
        if panel.isVisible { toggle() }
        // A terminal-launched probe can have a remote status-bar placeholder
        // without an onscreen button. Give this signed copy its own anchor.
        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 800, height: 600)
        let testAnchor = NSPanel(contentRect: NSRect(x: screen.maxX - 100, y: screen.maxY - 38, width: 62, height: 28),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        testAnchor.level = .floating
        testAnchor.orderFrontRegardless()
        M16Metrics.probeAnchor = testAnchor.contentView
        defer { M16Metrics.probeAnchor = nil; testAnchor.orderOut(nil) }
        let startsEmpty = ProcessInfo.processInfo.environment["ADB_M16_PROBE_EMPTY"] == "1"
        if startsEmpty {
            toggle()
            try await waitFor("displayed empty menu panel") { panel.isVisible }
            try expect(connection.servers.isEmpty, "empty trial showed a server")
            try capture("zero", at: directory)
            try signal("empty", at: directory)
        }
        try await waitFor("independent startup server") {
            connection.servers.contains { $0.port == first }
        }
        try expect(connection.selectedPort == nil, "discovering the first server changed selection")
        if !startsEmpty { toggle() }
        try await waitFor("displayed first menu panel") { panel.isVisible }
        try await Task.sleep(for: .milliseconds(220))
        let openingLabels = try capture("one", at: directory)
        try expect(panel.canBecomeKey && panel.contentRect(forFrameRect: panel.frame) == panel.frame,
                   "menu should be key-capable without AppKit title or arrow chrome")
        try expect(!openingLabels.contains { $0.contains("Open in Finder") }, "the Finder button should display only its icon")
        try await expectWindowFocusOnly()
        print("Arrow-free panel is visible; key window: \(panel.isKeyWindow); keyboard navigation setting: \(NSApp.isFullKeyboardAccessEnabled)")
        // A self-query requests no permission. Run off the main thread so
        // AppKit can answer the accessibility service if it is available.
        let axResult = await Task.detached {
            let ownApp = AXUIElementCreateApplication(getpid())
            var windows: CFTypeRef?
            let result = AXUIElementCopyAttributeValue(ownApp, kAXWindowsAttribute as CFString, &windows).rawValue
            func attribute(_ name: String, of element: AXUIElement) -> CFTypeRef? {
                var value: CFTypeRef?
                AXUIElementCopyAttributeValue(element, name as CFString, &value)
                return value
            }
            var pending = windows as? [AXUIElement] ?? []
            var names: [String] = []
            var visited: Set<CFHashCode> = []
            for _ in 0..<100 {
                guard let element = pending.popLast() else { break }
                guard visited.insert(CFHash(element)).inserted else { continue }
                let values = [kAXTitleAttribute, kAXDescriptionAttribute, kAXRoleAttribute, kAXHelpAttribute, kAXValueAttribute]
                let attributes = values.compactMap { attribute($0, of: element) as? String }
                names.append(attributes.filter { !$0.isEmpty }.joined(separator: " | "))
                pending.append(contentsOf: attribute(kAXChildrenAttribute, of: element) as? [AXUIElement] ?? [])
            }
            return (result, names)
        }.value
        print("Signed process accessibility self-query: \(axResult)")
        try expect(axResult.1.contains("Open in Finder | AXButton | Open in Finder"),
                   "the Finder icon should keep its accessibility label and tooltip")
        guard let index = connection.servers.firstIndex(where: { $0.port == first }) else {
            throw ProbeError.check("first server missing")
        }
        // The select button is the third icon from the right, ahead of the
        // separate restart and Stop controls.
        let selectionFromRight = ADBMenuLayout.padding + 8 + 13 + 2 * (26 + 6)
        let firstRowTop = ADBMenuLayout.padding + 2 * ADBMenuLayout.barHeight + 2 * ADBMenuLayout.spacing
        let selectionFromTop = firstRowTop + (CGFloat(index) + 0.5) * ADBMenuLayout.rowHeight
        if startsEmpty {
            try await verifyKeyboard(for: first, connection: connection, at: directory)
        } else {
            try click(fromRight: selectionFromRight, fromTop: selectionFromTop)
        }
        try await waitFor("tracking first server") { connection.state == .devices([]) }
        let originalTracker = connection.currentServer(on: first)
        let openScans = M16Metrics.scans
        try await Task.sleep(for: .milliseconds(3300))
        let openDelta = M16Metrics.scans - openScans
        print("Idle open scans in 3.3 s: \(openDelta)")
        try expect((1...3).contains(openDelta), "unexpected scan count while menu is idle")

        try signal("open", at: directory)
        try await waitFor("external start") { FileManager.default.fileExists(atPath: directory.appendingPathComponent("started").path) }
        let up = now.now
        try await waitFor("new server in open menu") { connection.servers.contains { $0.port == second } }
        print("External start to updated open menu: \(up.duration(to: now.now))")
        try expect(connection.selectedPort == first && connection.currentServer(on: first) == originalTracker,
                   "discovery replaced the selected tracker")
        try signal("new-row", at: directory)

        try await waitFor("external exit") { FileManager.default.fileExists(atPath: directory.appendingPathComponent("stopped").path) }
        let down = now.now
        try await waitFor("stale server disappears") { !connection.servers.contains { $0.port == second } }
        print("External exit to updated open menu: \(down.duration(to: now.now))")
        try expect(connection.selectedPort == first && connection.currentServer(on: first) == originalTracker,
                   "removing a different server replaced the tracker")

        if startsEmpty {
            try postKey("\u{1B}", code: 53)
        } else if panel.isVisible {
            toggle()
        }
        try await waitFor("closed menu panel") { !panel.isVisible }
        try await Task.sleep(for: .milliseconds(220))
        let closedScans = M16Metrics.scans
        try signal("closed", at: directory)
        try await Task.sleep(for: .milliseconds(3300))
        let closedDelta = M16Metrics.scans - closedScans
        print("Idle closed scans in 3.3 s: \(closedDelta)")
        try expect(closedDelta == 0, "inventory continued with menu closed")
        try expect(!connection.servers.contains { $0.port == second }, "closed list was repopulated without opening")

        toggle()
        try await waitFor("reopen lists external restart") { connection.servers.contains { $0.port == second } }
        try await expectWindowFocusOnly()
        try capture("reopened-unfocused", at: directory)
        if startsEmpty { try await moveFocus(to: "Start ADB…") }
        try expect(M16Metrics.starts == 0, "discovery invoked adb startup")
        print("Startup calls during passive discovery: \(M16Metrics.starts)")
        try signal("reopened", at: directory)

        try await waitFor("fixture daemons started") {
            FileManager.default.fileExists(atPath: directory.appendingPathComponent("extras-ready").path)
        }
        do {
            try await waitFor("many known fixture daemons") { extras.isSubset(of: Set(connection.servers.map(\.port))) }
        } catch {
            print("Many-row setup: panel visible \(panel.isVisible), scans \(M16Metrics.scans), "
                  + "expected \(extras.sorted()), observed \(connection.servers.map(\.port))")
            throw error
        }
        // Exercise the same layout in the real menu panel at a smaller available
        // height without changing macOS display preferences.
        guard let host = (panel.contentViewController as? MenuContent)?.host else {
            throw ProbeError.check("missing hosting controller")
        }
        host.rootView = ADBExplorerMenu(controller: controller, availableHeight: 265)
        try await Task.sleep(for: .milliseconds(240))
        let visible = connection.servers
        let layout = ADBMenuLayout(height: 265, serverCount: visible.count, showsFeedback: controller.status != nil)
        try expect(layout.pageCount > 1, "fixture did not overflow the constrained height")
        var observed: Set<UInt16> = []
        for page in 0..<layout.pageCount {
            let labels = try capture("page-\(page + 1)", at: directory)
            for server in layout.rows(on: page, in: visible) {
                try expect(labels.contains { $0.contains(String(server.port)) }, "expected row missing on page \(page + 1)")
                observed.insert(server.port)
            }
            if page + 1 < layout.pageCount {
                try clickNextPage(rowCount: layout.rows(on: page, in: visible).count)
                try await Task.sleep(for: .milliseconds(180))
            }
        }
        try expect(observed == Set(visible.map(\.port)), "pagination lost rows")
        if ProcessInfo.processInfo.environment["ADB_M16_PROBE_BULK"] == "1" {
            try await exerciseStopping(first: first, second: second, at: directory)
            return
        }
        guard let view = panel.contentViewController?.view else { throw ProbeError.check("missing Finder icon window") }
        try click(fromRight: ADBMenuLayout.padding + 13 + 26 + 5,
                  fromTop: view.bounds.height - ADBMenuLayout.padding - ADBMenuLayout.barHeight * 2.5 - ADBMenuLayout.spacing * 2)
        try await waitFor("the displayed Finder icon resolves the test domain URL") { M16Metrics.finderRequests == 1 }
        if ProcessInfo.processInfo.environment["ADB_M16_APPROVED_FINDER_FIXTURE"] == "1" {
            try expect(M16Metrics.finderLaunches == 1, "Finder should open the approved test location")
            print("The icon opened the approved disposable Finder location.")
        } else {
            print("The icon resolved the disposable domain's Finder URL.")
        }
        guard let quit = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                                         timestamp: ProcessInfo.processInfo.systemUptime,
                                         windowNumber: panel.contentViewController?.view.window?.windowNumber ?? 0,
                                         context: nil, characters: "q", charactersIgnoringModifiers: "q",
                                         isARepeat: false, keyCode: 12),
              NSApp.mainMenu?.performKeyEquivalent(with: quit) == true else {
            throw ProbeError.check("could not dispatch the local Quit keyboard equivalent")
        }
        print("Command-Q reached the ordinary Quit handler.")
        try signal("done", at: directory)
    }

    private func pressNativeStatusItem() async -> AXError.RawValue {
        await Task.detached {
            let ownApp = AXUIElementCreateApplication(getpid())
            var value: CFTypeRef?
            let query = AXUIElementCopyAttributeValue(ownApp, kAXExtrasMenuBarAttribute as CFString, &value)
            guard query == .success, let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return query.rawValue }
            let bar = value as! AXUIElement
            var children: CFTypeRef?
            let result = AXUIElementCopyAttributeValue(bar, kAXChildrenAttribute as CFString, &children)
            guard result == .success, let item = (children as? [AXUIElement])?.first else { return result.rawValue }
            return AXUIElementPerformAction(item, kAXPressAction as CFString).rawValue
        }.value
    }

    private func exerciseStopping(first: UInt16, second: UInt16, at directory: URL) async throws {
        guard let controller, controller.connection.isolatedTrial,
              let firstServer = controller.connection.servers.first(where: { $0.port == first }),
              let secondServer = controller.connection.servers.first(where: { $0.port == second }) else {
            throw ProbeError.check("stop check requires both disposable trial servers")
        }
        let connection = controller.connection
        connection.setAutomaticRestart(true, for: first)
        connection.select(secondServer)
        try await waitFor("verified second Finder endpoint") { connection.currentServer(on: second) == secondServer }
        try expect(connection.selectedPort == second && connection.restartPorts == [first], "switch changed restart policy")
        connection.stop(firstServer)
        try await waitFor("row stop finished") {
            !connection.servers.contains(where: { $0.port == first }) && connection.stoppingPorts.isEmpty
        }
        try expect(connection.restartPorts.isEmpty && connection.currentServer(on: second) == secondServer,
                   "row stop affected a different tracker or restart policy")
        try signal("first-stopped", at: directory)
        try await waitFor("reused port") { connection.servers.contains { $0.port == first && $0 != firstServer } }
        connection.stop(firstServer)
        try await waitFor("stale stop finished") { connection.stoppingPorts.isEmpty }
        try expect(connection.servers.contains { $0.port == first && $0 != firstServer }, "stale Stop killed the successor")

        connection.setAutomaticRestart(true, for: second)
        try expect(!controller.stopServersWhenQuitting, "quit preference did not start off")
        guard let view = panel.contentViewController?.view else { throw ProbeError.check("missing quit checkbox window") }
        try click(fromRight: view.bounds.width - ADBMenuLayout.padding - 8,
                  fromTop: view.bounds.height - ADBMenuLayout.padding - ADBMenuLayout.barHeight * 1.5 - ADBMenuLayout.spacing)
        try await waitFor("quit checkbox was checked") { controller.stopServersWhenQuitting }
        print("Quit checkbox selected for \(connection.servers.map(\.port)).")
        try signal("done", at: directory)
        controller.quit()
    }

    @discardableResult
    private func capture(_ name: String, at directory: URL) throws -> [String] {
        guard let view = panel.contentViewController?.view else { throw ProbeError.check("missing menu panel view") }
        view.layoutSubtreeIfNeeded()
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            throw ProbeError.check("could not render the displayed view")
        }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        guard let cgImage = bitmap.cgImage,
              let backdrop = CGContext(data: nil, width: cgImage.width * 2, height: cgImage.height * 2,
                                       bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                       bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw ProbeError.check("could not render the displayed view")
        }
        let frame = CGRect(x: 0, y: 0, width: backdrop.width, height: backdrop.height)
        backdrop.setFillColor(NSColor.windowBackgroundColor.cgColor)
        backdrop.fill(frame)
        backdrop.draw(cgImage, in: frame)
        guard let rendered = backdrop.makeImage(),
              let png = NSBitmapImageRep(cgImage: rendered).representation(using: .png, properties: [:]) else {
            throw ProbeError.check("could not save the displayed view")
        }
        try png.write(to: directory.appendingPathComponent("\(name).png"))
        let request = VNRecognizeTextRequest()
        request.recognitionLanguages = ["en-US"]
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: rendered).perform([request])
        let texts = request.results?.compactMap { $0.topCandidates(1).first?.string } ?? []
        print("\(name) menu panel \(view.bounds.size): \(texts)")
        let properties = accessibilityElements(in: view).compactMap { element -> String? in
            guard let label = element.accessibilityLabel(), !label.isEmpty else { return nil }
            return "\(label) [\(element.accessibilityRole()?.rawValue ?? "?")] help=\(element.accessibilityHelp() ?? "") value=\(String(describing: element.accessibilityValue()))"
        }
        print("Accessibility for \(name): \(properties)")
        return texts
    }

    private func expectWindowFocusOnly() async throws {
        try expect(panel.isKeyWindow && panel.firstResponder === panel, "the menu should open with the window as first responder")
        try expect(await focusedControlTitle() == nil, "the menu should open without a focused control")
        print("The menu opened key with no button focused.")
    }

    private func verifyKeyboard(for port: UInt16, connection: ADBConnectionController, at directory: URL) async throws {
        try expect(!NSApp.isFullKeyboardAccessEnabled, "the keyboard replay requires Keyboard navigation off")
        let selection = "Use port \(port) for Finder"
        let restart = "Restart ADB automatically on port \(port)"
        try await moveFocus(to: "Start ADB…")
        let compatibility = ProcessInfo.processInfo.environment["ADB_M16_TEST_COMPATIBILITY"] == "1"
        try expect((panel.firstResponder is CompatibilityMenuButton) == compatibility, "the expected keyboard path handled Tab")
        try capture("first-tab", at: directory)
        try await moveFocus(to: selection)
        try await moveFocus(to: restart)
        try await moveFocus(to: "Stop ADB on port \(port)")
        try await moveFocus(to: restart, backwards: true)
        let originalActions = M16Metrics.restartActions
        try postKey(" ", code: 49)
        try await waitFor("Space enables restart") { connection.restartPorts.contains(port) }
        try expect(M16Metrics.restartActions == originalActions + 1, "one Space enabled restart exactly once")
        try postKey(" ", code: 49)
        try await waitFor("Space disables restart") { !connection.restartPorts.contains(port) }
        try expect(M16Metrics.restartActions == originalActions + 2, "one Space disabled restart exactly once")
        try await moveFocus(to: selection, backwards: true)
        try await moveFocus(to: "Start ADB…", backwards: true)
        try await moveFocus(to: selection)
        try capture("keyboard-focus", at: directory)
        try postKey(" ", code: 49)
        try await waitFor("Space activates the focused first row") { connection.selectedPort == port }
        print("Tab and Shift-Tab traversed the controls, and Space activated selection and restart on the \(compatibility ? "compatibility" : "modern") path.")
    }

    private func moveFocus(to expected: String, backwards: Bool = false) async throws {
        try postKey(backwards ? "\u{19}" : "\t", code: 48, modifiers: backwards ? .shift : [])
        var observed: String?
        for _ in 0..<24 {
            observed = await focusedControlTitle()
            if observed == expected { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw ProbeError.check("expected keyboard focus on \(expected), observed \(observed ?? "none")")
    }

    private func focusedControlTitle() async -> String? {
        await Task.detached {
            let app = AXUIElementCreateApplication(getpid())
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &value) == .success,
                  let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
            let element = value as! AXUIElement
            var role: CFTypeRef?
            AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role)
            guard let role = role as? String, role == "AXButton" || role == "AXCheckBox" else { return nil }
            for key in [kAXTitleAttribute, kAXDescriptionAttribute] {
                var name: CFTypeRef?
                AXUIElementCopyAttributeValue(element, key as CFString, &name)
                if let title = name as? String, !title.isEmpty { return title }
            }
            return nil
        }.value
    }

    private func postKey(_ character: String, code: UInt16, modifiers: NSEvent.ModifierFlags = []) throws {
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            guard let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: modifiers,
                                                timestamp: ProcessInfo.processInfo.systemUptime,
                                                windowNumber: panel.windowNumber, context: nil,
                                                characters: character, charactersIgnoringModifiers: character,
                                                isARepeat: false, keyCode: code) else {
                throw ProbeError.check("could not create a local key event")
            }
            NSApp.postEvent(event, atStart: false)
        }
    }

    private func clickNextPage(rowCount: Int) throws {
        let fromTop = ADBMenuLayout.padding + 2 * ADBMenuLayout.barHeight + 3 * ADBMenuLayout.spacing
            + CGFloat(rowCount) * ADBMenuLayout.rowHeight + ADBMenuLayout.barHeight / 2
        try click(fromRight: ADBMenuLayout.padding + 13, fromTop: fromTop)
    }

    private func click(fromRight: CGFloat, fromTop: CGFloat) throws {
        guard let view = panel.contentViewController?.view, let window = view.window else {
            throw ProbeError.check("cannot reach menu panel window")
        }
        let local = NSPoint(x: view.bounds.maxX - fromRight,
                            y: view.isFlipped ? fromTop : view.bounds.maxY - fromTop)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            guard let event = NSEvent.mouseEvent(with: type, location: view.convert(local, to: nil), modifierFlags: [],
                                                timestamp: ProcessInfo.processInfo.systemUptime,
                                                windowNumber: window.windowNumber,
                                                context: nil, eventNumber: 1, clickCount: 1, pressure: 1) else {
                throw ProbeError.check("cannot create a local pager click")
            }
            NSApp.postEvent(event, atStart: false)
        }
    }

    private func accessibilityElements(in object: Any) -> [NSAccessibilityProtocol] {
        var queue: [Any] = (object as? NSView)?.accessibilityChildren() ?? [object]
        var visited: Set<ObjectIdentifier> = []
        var elements: [NSAccessibilityProtocol] = []
        while let child = queue.popLast(), elements.count < 250 {
            guard let element = child as? NSAccessibilityProtocol,
                  visited.insert(ObjectIdentifier(element as AnyObject)).inserted else { continue }
            elements.append(element)
            queue.append(contentsOf: element.accessibilityChildren() ?? [])
        }
        return elements
    }

    private func signal(_ name: String, at directory: URL) throws {
        try Data().write(to: directory.appendingPathComponent(name), options: .withoutOverwriting)
    }

    private func waitFor(_ description: String, until body: () -> Bool) async throws {
        for _ in 0..<240 {
            if body() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw ProbeError.check("timed out: \(description)")
    }

    private func expect(_ condition: Bool, _ message: String) throws {
        guard condition else { throw ProbeError.check(message) }
    }

    private enum ProbeError: Error {
        case check(String)
    }
}
