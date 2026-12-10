import ADBKit
import AppKit
import ServiceManagement
import SwiftUI

@main
struct ADBExplorerApp {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        let controller = DomainController()
        app.delegate = controller
        let menu = NSMenu()
        let applicationItem = NSMenuItem()
        let applicationMenu = NSMenu()
        let quit = applicationMenu.addItem(withTitle: "Quit ADB Explorer", action: #selector(DomainController.quit),
                                           keyEquivalent: "q")
        quit.target = controller
        applicationItem.submenu = applicationMenu
        menu.addItem(applicationItem)
        app.mainMenu = menu
        withExtendedLifetime(controller) { app.run() }
    }
}

extension NSScreen {
    var displayID: CGDirectDisplayID {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }
}

/// Hosts the server menu in an arrow-free panel that can receive keyboard
/// input without taking activation away from the frontmost app.
@MainActor
final class ADBMenuPanel: NSObject, NSWindowDelegate {
    private static let screenInset: CGFloat = 6

    private weak var controller: DomainController?
    private let panel = MenuWindow(
        contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false
    )
    private var statusItem: NSStatusItem?
    private weak var anchor: NSView?
    private var localMouseMonitor: Any?
    private var globalMouseMonitor: Any?

    var interactiveDisplayID: CGDirectDisplayID? {
        guard panel.isVisible, panel.isKeyWindow, panel.isOnActiveSpace else { return nil }
        return panel.screen?.displayID
    }

    init(controller: DomainController) {
        self.controller = controller
        super.init()
        panel.delegate = self
        panel.level = .popUpMenu
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.becomesKeyOnlyIfNeeded = false
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.onEscape = { [weak self] in self?.dismiss() }
    }

    func install() {
        guard let controller, statusItem == nil else { return }
        let trial = controller.connection.isolatedTrial
        let statusBar = NSStatusBar.system
        let item = statusBar.statusItem(withLength: trial ? NSStatusItem.squareLength : NSStatusItem.variableLength)
        let title = trial ? "ADB Explorer Trial" : "ADB Explorer"
        if trial {
            item.button?.image = NSImage(systemSymbolName: "wrench.and.screwdriver", accessibilityDescription: title)
        } else {
            let pointSize = min(18, statusBar.thickness)
            // Let the button fit the vector's full outline, including the rounded faceplate.
            item.button?.imageScaling = .scaleProportionallyDown
            item.button?.image = Bundle.main.image(forResource: "BrassScout")?
                .withSymbolConfiguration(.init(pointSize: pointSize, weight: .regular))
        }
        item.button?.setAccessibilityLabel(title)
        item.button?.toolTip = title
        item.button?.target = self
        item.button?.action = #selector(toggle)
        statusItem = item
    }

    @objc private func toggle() {
        if panel.isVisible {
            dismiss()
        } else if let button = statusItem?.button {
            show(relativeTo: button)
        }
    }

    private func show(relativeTo anchor: NSView) {
        guard let controller, let placement = placement(for: anchor) else { return }
        self.anchor = anchor
        controller.connection.refreshLaunchAtLogin()
        let content = MenuContent(
            menu: ADBExplorerMenu(controller: controller, availableHeight: placement.availableHeight)
        )
        panel.contentViewController = content
        panel.initialFirstResponder = content.host.view
        content.onResize = { [weak self] size in self?.position(size) }
        position(content.host.view.fittingSize)
        panel.makeKeyAndOrderFront(nil)
        // Start on the window itself. The hosted view enters the key loop on
        // the first Tab without highlighting a control when the menu opens.
        panel.makeFirstResponder(nil)
        if panel.isVisible {
            monitorClicksOutside()
            controller.connection.beginMenuDiscovery()
        }
    }

    func screenDidChange() {
        guard let controller, let anchor, let placement = placement(for: anchor),
              let content = panel.contentViewController as? MenuContent else { return }
        content.host.rootView = ADBExplorerMenu(controller: controller, availableHeight: placement.availableHeight)
        position(content.host.view.fittingSize)
    }

    func windowDidResignKey(_ notification: Notification) {
        let mouseEvent = NSApp.currentEvent?.type
        let clicking = NSEvent.pressedMouseButtons & 1 != 0 || mouseEvent == .leftMouseUp
        if let anchor, clicking, placement(for: anchor)?.anchor.contains(NSEvent.mouseLocation) == true {
            // The status item's action will close the panel on mouse-up.
            return
        }
        dismiss()
    }

    func dismiss() {
        guard anchor != nil else { return }
        anchor = nil
        removeClickMonitors()
        panel.orderOut(nil)
        panel.contentViewController = nil
        controller?.connection.endMenuDiscovery()
    }

    private func monitorClicksOutside() {
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: clicks) { [weak self] event in
            if let self, event.window !== self.panel { self.dismissIfClickedOutside() }
            return event
        }
        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: clicks) { [weak self] _ in
            self?.dismissIfClickedOutside()
        }
    }

    private func dismissIfClickedOutside() {
        let pointer = NSEvent.mouseLocation
        let anchorFrame = anchor.flatMap { placement(for: $0)?.anchor }
        guard !panel.frame.contains(pointer), anchorFrame?.contains(pointer) != true else { return }
        dismiss()
    }

    private func removeClickMonitors() {
        if let localMouseMonitor { NSEvent.removeMonitor(localMouseMonitor) }
        if let globalMouseMonitor { NSEvent.removeMonitor(globalMouseMonitor) }
        localMouseMonitor = nil
        globalMouseMonitor = nil
    }

    private func placement(for anchor: NSView) -> Placement? {
        guard let window = anchor.window else { return nil }
        var frame = window.convertToScreen(anchor.convert(anchor.bounds, to: nil))
        let midpoint = NSPoint(x: frame.midX, y: frame.midY)
        var screen = NSScreen.screens.first { $0.frame.contains(midpoint) }
        if anchor is NSStatusBarButton, screen.map({ frame.midY < $0.visibleFrame.maxY - 32 }) ?? true {
            // A remotely hosted status item can report a placeholder frame.
            // A click near the menu bar supplies the display and position.
            let pointer = NSEvent.mouseLocation
            let clickedScreen = NSScreen.screens.first {
                $0.frame.contains(pointer) && pointer.y >= $0.visibleFrame.maxY - 8
            }
            screen = clickedScreen ?? window.screen ?? NSScreen.main
            guard let screen else { return nil }
            let x = clickedScreen == nil ? screen.frame.maxX - frame.width : pointer.x - frame.width / 2
            frame.origin = NSPoint(x: x, y: screen.visibleFrame.maxY)
        }
        guard let screen = screen ?? window.screen ?? NSScreen.main else { return nil }
        let bounds = screen.visibleFrame.insetBy(dx: Self.screenInset, dy: Self.screenInset)
        return Placement(anchor: frame, bounds: bounds)
    }

    private func position(_ size: NSSize) {
        guard size.width > 0, size.height > 0, let anchor, let placement = placement(for: anchor) else { return }
        let left = min(max(placement.anchor.midX - size.width / 2, placement.bounds.minX), placement.bounds.maxX - size.width)
        let bottom = max(placement.top - size.height, placement.bounds.minY)
        panel.setFrame(NSRect(x: left, y: bottom, width: size.width, height: size.height), display: true)
        panel.invalidateShadow()
    }

    private struct Placement {
        let anchor: NSRect
        let bounds: NSRect

        var top: CGFloat { min(anchor.minY - 5, bounds.maxY) }
        var availableHeight: CGFloat { top - bounds.minY }
    }

    private final class MenuWindow: NSPanel {
        var onEscape: (() -> Void)?

        override var canBecomeKey: Bool { true }
        override var canBecomeMain: Bool { false }

        override func cancelOperation(_ sender: Any?) { onEscape?() }

        override func sendEvent(_ event: NSEvent) {
            if event.type == .keyDown, event.keyCode == 48,
               event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
               focusCompatibilityControl(backwards: event.modifierFlags.contains(.shift)) {
                return
            }
            super.sendEvent(event)
        }

        private func focusCompatibilityControl(backwards: Bool) -> Bool {
            guard let contentView else { return false }
            let rightToLeft = contentView.userInterfaceLayoutDirection == .rightToLeft
            let controls = compatibilityControls(in: contentView)
                .map { ($0, $0.convert($0.bounds, to: nil)) }
                .sorted { first, second in
                    let firstY = first.1.midY.rounded()
                    let secondY = second.1.midY.rounded()
                    if firstY != secondY { return firstY > secondY }
                    return rightToLeft ? first.1.midX > second.1.midX : first.1.midX < second.1.midX
                }
                .map(\.0)
            guard !controls.isEmpty else { return false }
            let next: Int
            if let current = controls.firstIndex(where: { $0 === firstResponder }) {
                let offset = backwards ? -1 : 1
                next = (current + offset + controls.count) % controls.count
            } else {
                next = backwards ? controls.count - 1 : 0
            }
            return makeFirstResponder(controls[next])
        }

        private func compatibilityControls(in view: NSView) -> [CompatibilityMenuButton] {
            guard !view.isHidden else { return [] }
            if let button = view as? CompatibilityMenuButton {
                return button.isEnabled && !button.bounds.isEmpty ? [button] : []
            }
            return view.subviews.flatMap(compatibilityControls)
        }
    }

    private final class MenuContent: NSViewController {
        let host: NSHostingController<ADBExplorerMenu>
        var onResize: ((NSSize) -> Void)?

        init(menu: ADBExplorerMenu) {
            host = NSHostingController(rootView: menu)
            host.sizingOptions = .preferredContentSize
            super.init(nibName: nil, bundle: nil)
        }

        required init?(coder: NSCoder) { nil }

        override func loadView() {
            let material = NSVisualEffectView()
            material.material = .popover
            material.blendingMode = .behindWindow
            material.state = .active
            material.wantsLayer = true
            material.layer?.cornerRadius = 12
            material.layer?.masksToBounds = true

            addChild(host)
            host.view.translatesAutoresizingMaskIntoConstraints = false
            material.addSubview(host.view)
            NSLayoutConstraint.activate([
                host.view.leadingAnchor.constraint(equalTo: material.leadingAnchor),
                host.view.trailingAnchor.constraint(equalTo: material.trailingAnchor),
                host.view.topAnchor.constraint(equalTo: material.topAnchor),
                host.view.bottomAnchor.constraint(equalTo: material.bottomAnchor)
            ])
            view = material
        }

        override func preferredContentSizeDidChange(for container: NSViewController) {
            super.preferredContentSizeDidChange(for: container)
            if container === host { onResize?(host.preferredContentSize) }
        }
    }
}

/// Shared dimensions let the pager reserve the same space that the menu lays out.
private struct ADBMenuLayout {
    static let padding: CGFloat = 12
    static let spacing: CGFloat = 6
    static let barHeight: CGFloat = 26
    static let rowHeight: CGFloat = 29
    static let feedbackHeight: CGFloat = 38
    static let dividerHeight: CGFloat = 1

    let rowsPerPage: Int
    let pageCount: Int

    init(height: CGFloat, serverCount: Int, showsFeedback: Bool) {
        // Header, Finder status, divider, tools, quit preference and quit controls.
        let fixedHeight = 2 * Self.padding + 5 * Self.barHeight + Self.dividerHeight + 5 * Self.spacing
        let feedback = showsFeedback ? Self.feedbackHeight + Self.spacing : 0
        let rowSpace = height - fixedHeight - feedback - Self.spacing
        let fitsAll = CGFloat(serverCount) * Self.rowHeight <= rowSpace
        let pageControls = fitsAll ? 0 : Self.barHeight + Self.spacing
        rowsPerPage = max(1, Int((rowSpace - pageControls) / Self.rowHeight))
        pageCount = max(1, (serverCount + rowsPerPage - 1) / rowsPerPage)
    }

    func page(containing requestedPage: Int) -> Int { min(requestedPage, pageCount - 1) }

    func rows(on page: Int, in servers: [ADBLocalServer]) -> ArraySlice<ADBLocalServer> {
        servers.dropFirst(page * rowsPerPage).prefix(rowsPerPage)
    }
}

private struct ADBExplorerMenu: View {
    // At callout size the circles read smaller than the folder and refresh
    // symbols. Set their optical size without growing the button frames.
    private static let portSymbolFont = Font.system(size: 13)

    @ObservedObject var controller: DomainController
    @ObservedObject private var connection: ADBConnectionController
    let availableHeight: CGFloat
    @State private var page = 0

    init(controller: DomainController, availableHeight: CGFloat) {
        self.controller = controller
        self.connection = controller.connection
        self.availableHeight = availableHeight
    }

    var body: some View {
        let feedback = controller.isOperating ? connection.errorMessage ?? controller.status : controller.status
        let layout = ADBMenuLayout(height: availableHeight, serverCount: connection.servers.count, showsFeedback: feedback != nil)
        let displayedPage = layout.page(containing: page)
        VStack(alignment: .leading, spacing: ADBMenuLayout.spacing) {
            HStack {
                Text("ADB Servers").font(.headline)
                Spacer()
                menuButton("Start ADB…", help: "Start ADB on a local port", action: connection.promptForStart) {
                    Label("Start ADB…", systemImage: "plus")
                }
            }
            .frame(height: ADBMenuLayout.barHeight)
            .disabled(!controller.isOperating)

            finderStatus.frame(height: ADBMenuLayout.barHeight)
                .disabled(!controller.isOperating)

            if !connection.servers.isEmpty {
                VStack(spacing: 0) {
                    ForEach(layout.rows(on: displayedPage, in: connection.servers)) { server in
                        serverRow(server)
                    }
                }
                .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 7))
                .disabled(!controller.isOperating)
            }
            if layout.pageCount > 1 {
                pageControls(page: displayedPage, count: layout.pageCount)
                    .frame(height: ADBMenuLayout.barHeight)
            }

            if let feedback {
                feedbackRow(feedback).frame(height: ADBMenuLayout.feedbackHeight)
            }

            Divider().frame(height: ADBMenuLayout.dividerHeight)
            tools.frame(height: ADBMenuLayout.barHeight)

            stopServersWhenQuitting.frame(height: ADBMenuLayout.barHeight)

            menuButton("Quit", action: controller.quit)
                .frame(height: ADBMenuLayout.barHeight)
                .disabled(controller.isQuitting)
        }
        .font(.callout)
        .padding(ADBMenuLayout.padding)
        .frame(width: 350)
        .fixedSize(horizontal: false, vertical: true)
        .onChange(of: displayedPage) { page = $0 }
    }

    private var stopServersWhenQuitting: some View {
        let label = "Stop ADB servers when quitting"
        let help = "Stop the listed local ADB servers when quitting ADB Explorer"
        return Toggle(label, isOn: $controller.stopServersWhenQuitting)
            .toggleStyle(.checkbox)
            .modifier(MenuKeyboardFocus(
                description: .init(label: label, help: help, toggleValue: controller.stopServersWhenQuitting)
            ) { controller.stopServersWhenQuitting.toggle() })
            .disabled(controller.isQuitting)
    }

    private var finderStatus: some View {
        HStack(spacing: 8) {
            if let port = connection.selectedPort {
                Text("Finder · \(String(port))")
                    .fontWeight(.medium)
                    .accessibilityLabel("Finder port \(String(port))")
                    .fixedSize()
                Spacer()
                if connection.servers.contains(where: { $0.port == port }) {
                    Text(connectionStatus)
                        .lineLimit(1)
                        .foregroundStyle(.secondary)
                        .help(connectionStatus)
                } else {
                    Text("Unavailable")
                        .foregroundStyle(.secondary)
                    restartToggle(for: port)
                }
            } else if connection.servers.isEmpty {
                Text("No ADB servers running")
                    .foregroundStyle(.secondary)
                Spacer()
                restartToggle(for: ADBHostClient.defaultPort, establishesSelection: true)
            } else {
                Text("Choose a server for Finder")
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func serverRow(_ server: ADBLocalServer) -> some View {
        let port = String(server.port)
        let isCurrent = server.port == connection.selectedPort
        let selectLabel = isCurrent ? "Port \(port) is current for Finder" : "Use port \(port) for Finder"
        return HStack(spacing: 6) {
            Text(port)
                .monospacedDigit()
                .fontWeight(isCurrent ? .semibold : .regular)
                .accessibilityLabel("Port \(port)")
            Spacer()
            iconButton(isCurrent ? "checkmark.circle.fill" : "circle", label: selectLabel, isSelected: isCurrent) {
                connection.select(server)
            }
            .font(Self.portSymbolFont)
            .foregroundStyle(isCurrent ? Color.accentColor : Color.primary)
            restartToggle(for: server.port)
            iconButton("stop.circle", label: "Stop ADB on port \(port)") { connection.stop(server) }
                .font(Self.portSymbolFont)
        }
        .padding(.horizontal, 8)
        .frame(height: ADBMenuLayout.rowHeight)
        .disabled(connection.stoppingPorts.contains(server.port))
    }

    private func restartToggle(for port: UInt16, establishesSelection: Bool = false) -> some View {
        let enabled = connection.restartPorts.contains(port)
        let label = "Restart ADB automatically on port \(String(port))"
        let isOn = Binding(
            get: { connection.restartPorts.contains(port) },
            set: { enabled in
                if establishesSelection {
                    if enabled { connection.enableRestartWithoutSelection() }
                } else {
                    connection.setAutomaticRestart(enabled, for: port)
                }
            }
        )
        return Toggle(isOn: isOn) {
            iconGlyph(enabled ? "repeat.circle.fill" : "repeat.circle")
                .font(Self.portSymbolFont)
        }
        .toggleStyle(.button)
        .buttonStyle(.borderless)
        .foregroundStyle(enabled ? Color.accentColor : Color.primary)
        .modifier(MenuKeyboardFocus(
            description: .init(label: label,
                               help: establishesSelection ? "Start ADB on port \(String(port)) and restart it if it stops" : label,
                               toggleValue: enabled)
        ) { isOn.wrappedValue.toggle() })
    }

    private func pageControls(page: Int, count: Int) -> some View {
        HStack(spacing: 6) {
            Spacer()
            iconButton("chevron.left", label: "Previous page of ADB servers") { self.page = page - 1 }
                .disabled(page == 0)
            Text("\(page + 1) of \(count)")
                .monospacedDigit()
                .accessibilityLabel("ADB servers page \(page + 1) of \(count)")
            iconButton("chevron.right", label: "Next page of ADB servers") { self.page = page + 1 }
                .disabled(page + 1 == count)
        }
    }

    private var tools: some View {
        HStack(spacing: 5) {
            Group {
                if let port = connection.loginPort {
                    menuButton("Login · \(String(port))…", accessibilityLabel: "Change ADB startup port \(String(port))",
                               help: "Start ADB on port \(String(port)) with the first refresh after login",
                               action: connection.configureLoginStartup)
                    iconButton("power", label: "Turn off ADB startup at login on port \(String(port))",
                               action: connection.disableLoginStartup)
                    if connection.launchAtLoginStatus == .requiresApproval {
                        iconButton("exclamationmark.triangle", label: "Open Login Items Settings") {
                            SMAppService.openSystemSettingsLoginItems()
                        }
                    }
                } else {
                    menuButton("Start at Login…", help: "Choose the port where ADB starts after the first refresh following login",
                               action: connection.configureLoginStartup)
                }
            }
            .disabled(!controller.isOperating)
            Spacer(minLength: 4)
            iconButton("folder", label: "Open in Finder", action: controller.openInFinder)
                .disabled(!controller.isOperating || controller.domain == nil)
            iconButton("arrow.clockwise", label: "Refresh Android Devices", action: controller.requestAndroidDevicesRefresh)
                .disabled(!controller.canRefreshAndroidDevices)
        }
    }

    private func feedbackRow(_ feedback: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: connection.errorMessage == nil ? "info.circle" : "exclamationmark.triangle")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(feedback)
                .font(.caption)
                .lineLimit(2)
                .help(feedback)
                .frame(maxWidth: .infinity, alignment: .leading)
            if controller.isOperating, let port = connection.missingExecutablePort {
                menuButton("Choose adb…", help: "Choose the adb executable to start port \(String(port))",
                           action: connection.chooseExecutable)
            }
        }
    }

    private func iconButton(_ symbol: String, label: String, isSelected: Bool = false, action: @escaping () -> Void) -> some View {
        menuButton(label, help: label, isSelected: isSelected, action: action) {
            iconGlyph(symbol)
        }
        .buttonStyle(.borderless)
    }

    private func iconGlyph(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .frame(width: 26, height: 24)
            .contentShape(Rectangle())
    }

    private func menuButton(_ title: String, accessibilityLabel: String? = nil, help: String? = nil,
                            action: @escaping () -> Void) -> some View {
        menuButton(accessibilityLabel ?? title, help: help, action: action) { Text(LocalizedStringKey(title)) }
    }

    private func menuButton<Label: View>(_ accessibilityLabel: String, help: String? = nil,
                                         isSelected: Bool = false, action: @escaping () -> Void,
                                         @ViewBuilder label: () -> Label) -> some View {
        Button(action: action, label: label)
            .modifier(MenuKeyboardFocus(description: .init(label: accessibilityLabel, help: help, isSelected: isSelected),
                                        action: action))
    }

    private var connectionStatus: String {
        switch connection.state {
        case .connecting:
            "Connecting…"
        case .unavailable:
            "Unavailable"
        case .devices(let devices):
            devices.isEmpty ? "No phones connected" : statusText(for: devices)
        }
    }

    private func statusText(for devices: [ADBDevice]) -> String {
        let ready = devices.filter { $0.state == .device }.count
        let unauthorized = devices.filter { $0.state == .unauthorized }.count
        let unavailable = devices.count - ready - unauthorized
        var parts: [String] = []
        if ready > 0 { parts.append(ready == 1 ? "1 device ready" : "\(ready) devices ready") }
        if unauthorized > 0 { parts.append(unauthorized == 1 ? "1 unauthorized device" : "\(unauthorized) unauthorized devices") }
        if unavailable > 0 { parts.append(unavailable == 1 ? "1 device unavailable" : "\(unavailable) devices unavailable") }
        return parts.joined(separator: " · ")
    }
}

private struct MenuControlDescription {
    let label: String
    let help: String?
    var isSelected = false
    var toggleValue: Bool?
}

private struct MenuKeyboardFocus: ViewModifier {
    let description: MenuControlDescription
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled
    @FocusState private var isFocused: Bool
    @State private var compatibilityFocused = false

    func body(content: Content) -> some View {
        if #available(macOS 14, *) {
            // Opt this menu's controls into focus without asking the user
            // to change the system-wide keyboard navigation preference.
            describe(content)
                .focusable(isEnabled)
                .focused($isFocused)
                .focusEffectDisabled()
                .onKeyPress(keys: [.space], phases: .down) { _ in
                    guard isEnabled else { return .ignored }
                    action()
                    return .handled
                }
                .overlay { focusRing(visible: isFocused) }
        } else {
            // On macOS 13 SwiftUI's activation focus follows Keyboard
            // navigation. An AppKit button supplies the real responder and
            // accessibility action while SwiftUI keeps the visual control.
            content
                .accessibilityHidden(true)
                .allowsHitTesting(false)
                .overlay {
                    CompatibilityMenuControl(description: description, isEnabled: isEnabled,
                                             isFocused: $compatibilityFocused, action: action)
                }
                .overlay { focusRing(visible: compatibilityFocused) }
        }
    }

    @ViewBuilder
    private func describe(_ content: Content) -> some View {
        let named = content.accessibilityLabel(description.label)
            .accessibilityAddTraits(description.isSelected ? .isSelected : [])
        if let value = description.toggleValue {
            named.accessibilityValue(value ? "On" : "Off")
                .help(description.help ?? description.label)
        } else if let help = description.help {
            named.help(help)
        } else {
            named
        }
    }

    private func focusRing(visible: Bool) -> some View {
        RoundedRectangle(cornerRadius: 5)
            .strokeBorder(Color.accentColor, lineWidth: 2)
            .padding(-2)
            .opacity(visible ? 1 : 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

private struct CompatibilityMenuControl: NSViewRepresentable {
    let description: MenuControlDescription
    let isEnabled: Bool
    @Binding var isFocused: Bool
    let action: () -> Void

    func makeNSView(context: Context) -> CompatibilityMenuButton {
        let button = CompatibilityMenuButton(frame: .zero)
        button.isTransparent = true
        button.focusRingType = .none
        button.title = ""
        button.setButtonType(description.toggleValue == nil ? .momentaryPushIn : .switch)
        button.target = button
        button.action = #selector(CompatibilityMenuButton.activate)
        return button
    }

    func updateNSView(_ button: CompatibilityMenuButton, context: Context) {
        button.isEnabled = isEnabled
        button.onActivate = action
        button.onFocus = { focused in isFocused = focused }
        button.toolTip = description.help
        button.setAccessibilityLabel(description.label)
        button.setAccessibilityHelp(description.help)
        button.setAccessibilitySelected(description.isSelected)
        if let value = description.toggleValue {
            button.state = value ? .on : .off
            button.setAccessibilityValueDescription(value ? "On" : "Off")
        }
    }
}

private final class CompatibilityMenuButton: NSButton {
    var onActivate: (() -> Void)?
    var onFocus: ((Bool) -> Void)?

    override var acceptsFirstResponder: Bool { isEnabled }

    override func becomeFirstResponder() -> Bool {
        notifyFocus(true)
        return true
    }

    override func resignFirstResponder() -> Bool {
        notifyFocus(false)
        return true
    }

    override func keyDown(with event: NSEvent) {
        if isSpace(event) {
            if !event.isARepeat { performClick(nil) }
        } else {
            super.keyDown(with: event)
        }
    }

    override func keyUp(with event: NSEvent) {
        if !isSpace(event) { super.keyUp(with: event) }
    }

    @objc func activate() { onActivate?() }

    private func isSpace(_ event: NSEvent) -> Bool {
        event.charactersIgnoringModifiers == " " && event.modifierFlags.intersection([.command, .control, .option]).isEmpty
    }

    private func notifyFocus(_ focused: Bool) {
        // AppKit can resign a view while SwiftUI is applying an update.
        // Report the change after that update has finished.
        Task { @MainActor [weak self] in self?.onFocus?(focused) }
    }
}
