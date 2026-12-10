// Appended to ADBExplorerApp.swift in disposable menu replays.

@MainActor
extension ADBMenuPanel {
    func fixtureMenuAnchor() throws -> NSPanel {
        guard let frame = NSScreen.main?.visibleFrame else { throw MenuFixtureError.condition("requires a local display") }
        let window = NSPanel(contentRect: NSRect(x: frame.maxX - 100, y: frame.maxY - 38, width: 62, height: 28),
                             styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.level = .floating
        window.orderFrontRegardless()
        return window
    }

    func fixtureClickRefresh() async throws {
        try await fixtureWait("the menu can receive Refresh input") { interactiveDisplayID != nil }
        guard let view = panel.contentViewController?.view, let window = view.window else {
            throw MenuFixtureError.condition("missing fixture menu window")
        }
        let fromBottom = ADBMenuLayout.padding + 2.5 * ADBMenuLayout.barHeight + 2 * ADBMenuLayout.spacing
        let point = NSPoint(x: view.bounds.maxX - ADBMenuLayout.padding - 13,
                            y: view.isFlipped ? view.bounds.maxY - fromBottom : fromBottom)
        for type: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
            guard let event = NSEvent.mouseEvent(with: type, location: view.convert(point, to: nil), modifierFlags: [],
                                                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                context: nil, eventNumber: 1, clickCount: 1, pressure: 1) else {
                throw MenuFixtureError.condition("could not create a local Refresh click")
            }
            NSApp.postEvent(event, atStart: false)
        }
        try await fixtureWait("a single click on Refresh admitted app work") { controller?.isOperating == true }
    }

    func fixtureWait(_ description: String, until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw MenuFixtureError.condition(description) }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}

private enum MenuFixtureError: LocalizedError {
    case condition(String)

    var errorDescription: String? {
        switch self {
        case .condition(let description): return description
        }
    }
}
