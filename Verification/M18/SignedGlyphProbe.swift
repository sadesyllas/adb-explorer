// Append after the M16 fixture helpers in a disposable signed source copy.
@MainActor
extension ADBMenuPanel {
    func runM18Probe(directory: URL) async throws {
        guard let controller, controller.connection.isolatedTrial, let screen = NSScreen.main else {
            throw ProbeError.check("requires a display and isolated trial ports")
        }
        let connection = controller.connection
        try await waitFor("two verified disposable servers") { connection.servers.count == 2 }
        let first = connection.servers[0]
        let second = connection.servers[1]
        try await waitFor("first server is the selected tracker") {
            connection.selectedPort == first.port && connection.currentServer(on: first.port) == first
        }

        // A terminal-launched status item can report a placeholder frame.
        // Open the app's panel using a host window in the active display.
        let visible = screen.visibleFrame
        let fixtureAnchor = NSPanel(contentRect: NSRect(x: visible.maxX - 100, y: visible.maxY - 38, width: 62, height: 28),
                                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        fixtureAnchor.level = .floating
        fixtureAnchor.orderFrontRegardless()
        defer { dismiss(); fixtureAnchor.orderOut(nil) }
        guard let anchor = fixtureAnchor.contentView else { throw ProbeError.check("missing fixture anchor") }
        show(relativeTo: anchor)
        try await waitFor("native menu window is visible") { panel.isVisible }

        connection.setAutomaticRestart(true, for: first.port)
        try expect(connection.restartPorts == [first.port], "restart changed the wrong port")
        try await Task.sleep(for: .milliseconds(250))
        try captureGlyphMenu("glyphs", at: directory)

        connection.select(second)
        try await waitFor("Finder selection moves to second port, retaining first port restart") {
            connection.selectedPort == second.port && connection.currentServer(on: second.port) == second
                && connection.restartPorts == [first.port]
        }
        connection.setAutomaticRestart(false, for: first.port)
        connection.setAutomaticRestart(true, for: second.port)
        try expect(connection.restartPorts == [second.port], "restart followed the selection instead of the requested port")
        try await Task.sleep(for: .milliseconds(250))
        try captureGlyphMenu("switched", at: directory)

        connection.stop(first)
        try await waitFor("Stop retires first server and preserves second tracker and restart policy") {
            connection.servers == [second] && connection.currentServer(on: second.port) == second
                && connection.restartPorts == [second.port]
        }
        print("Controller actions switched Finder to \(second.port), toggled each port independently, and stopped only \(first.port).")
        try signal("passed", at: directory)
    }

    private func captureGlyphMenu(_ name: String, at directory: URL) throws {
        guard let host = (panel.contentViewController as? MenuContent)?.host else {
            throw ProbeError.check("missing signed menu")
        }
        let view = host.view
        view.layoutSubtreeIfNeeded()
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            throw ProbeError.check("could not capture the signed menu")
        }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        // The SwiftUI backing contains transparency where the AppKit panel
        // supplies material. Composite it at its native pixel dimensions.
        guard let image = bitmap.cgImage,
              let backdrop = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                       bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                       bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw ProbeError.check("could not composite the capture")
        }
        let frame = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        backdrop.setFillColor(NSColor.windowBackgroundColor.cgColor)
        backdrop.fill(frame)
        backdrop.draw(image, in: frame)
        guard let rendered = backdrop.makeImage(),
              let png = NSBitmapImageRep(cgImage: rendered).representation(using: .png, properties: [:]) else {
            throw ProbeError.check("could not encode the capture")
        }
        try png.write(to: directory.appendingPathComponent("\(name).png"))
        print("\(name): \(view.bounds.size) points, \(bitmap.pixelsWide) × \(bitmap.pixelsHigh) pixels, "
              + "\(panel.backingScaleFactor)× display backing.")
    }
}
