// Append this fixture to DomainController.swift in a disposable source copy.
// Run it only with the distinct domain, App Group and restricted ports in the M8 record.

private extension DomainController {
    struct ProbeFailure: Error { let message: String }

    func runProbe(_ phase: String) async {
        let path = "/private/tmp/adb-explorer-m8-probe-\(phase).log"
        FileManager.default.createFile(atPath: path, contents: nil)
        guard let log = FileHandle(forWritingAtPath: path) else { return }
        defer { try? log.close() }
        func note(_ text: String) { log.write(Data((text + "\n").utf8)) }
        func check(_ condition: Bool, _ message: String) throws {
            if !condition { throw ProbeFailure(message: message) }
            note(message)
        }
        let first: UInt16 = 15437
        let second: UInt16 = 15441
        let manual: UInt16 = 15449
        let login: UInt16 = 15453

        do {
            try await waitFor { self.domain != nil }
            note("phase \(phase); trial domain \(domain!.identifier.rawValue)")
            if phase == "prepare" {
                try await waitFor { Set(self.connection.servers.map(\.port)) == [first, second] }
                try check(connection.selectedPort == nil, "initial Finder selection is empty")
                connection.select(first)
                try await waitFor { self.connection.state == .devices([]) }
                try check(connection.selectedPort == first, "first port selected")

                let startDialog = queueDialog(action: "Start", port: manual, expectText: "5037")
                connection.promptForStart()
                try check(startDialog.matched, "Start ADB showed 5037 and accepted the explicit port")
                try await waitFor { self.connection.servers.map(\.port).contains(manual) }
                try check(connection.selectedPort == first, "manual startup preserved Finder selection")

                let portDialog = queueDialog(action: "Use Port", port: login, expectText: String(first))
                connection.chooseServer()
                try check(portDialog.matched && connection.selectedPort == login, "manual port selection used an absent alternate port")
                try await waitFor { self.connection.state == .unavailable }
                connection.setAutomaticRestart(true, for: login)
                try await waitFor { self.connection.state == .devices([]) && self.connection.servers.map(\.port).contains(login) }
                try check(connection.restartPorts == [login], "restart started the selected absent port")

                connection.select(first)
                try check(connection.restartPorts == [login], "switching to first exposes its independent unchecked state")
                connection.setAutomaticRestart(true, for: first)
                connection.select(second)
                try check(connection.restartPorts == [first, login], "switching to second exposes its independent unchecked state")
                connection.select(first)
                try check(connection.restartPorts.contains(first), "switching back restores the earlier checked state")
                for port in [first, login] {
                    guard let target = connection.servers.first(where: { $0.port == port }) else {
                        throw ProbeFailure(message: "missing stop target \(port)")
                    }
                    connection.stop(target)
                    try await waitFor { !self.connection.servers.map(\.port).contains(port) &&
                                        !self.connection.stoppingPorts.contains(port) }
                    try check(!connection.restartPorts.contains(port) && connection.servers.map(\.port).contains(second),
                              "row Stop cleared restart on \(port), left the app and second listener alive")
                }

                connection.select(second)
                connection.setAutomaticRestart(true, for: second)
                let loginDialog = queueDialog(action: "Save Port", port: login, expectText: "5037")
                connection.configureLoginStartup()
                try check(loginDialog.matched && connection.loginPort == login && connection.selectedPort == second,
                          "login startup persists its own explicit port and preserves Finder selection")
                note("login registration: \(connection.launchAtLoginStatus)")
                note("ordinary Quit")
                quit()
            } else if phase == "ordinary" {
                try await waitFor { Set(self.connection.servers.map(\.port)) == [second, manual] }
                try check(connection.selectedPort == second && connection.loginPort == login &&
                          connection.restartPorts.isEmpty, "ordinary launch restored saved ports and reset restart checkboxes")
                try await Task.sleep(for: .milliseconds(500))
                try check(!connection.servers.map(\.port).contains(login), "ordinary launch did not start the configured login port")
                quit()
            } else if phase == "login" {
                try await waitFor { self.connection.servers.map(\.port).contains(login) }
                try check(connection.selectedPort == second && connection.loginPort == login &&
                          connection.restartPorts.isEmpty, "SDK-marked login launched the login server and preserved Finder selection")
                connection.disableLoginStartup()
                try check(connection.loginPort == nil, "turning off startup cleared the trial login port")
                guard let target = connection.servers.first(where: { $0.port == login }) else {
                    throw ProbeFailure(message: "missing login listener")
                }
                connection.stop(target)
                try await waitFor { Set(self.connection.servers.map(\.port)) == [second, manual] }
                connection.setAutomaticRestart(true, for: second)
                let bulkDialog = queueDialog(action: "Stop Servers and Quit", port: nil,
                                             expectText: "Ports: 15441, 15449")
                confirmStopListedAndQuit()
                try check(bulkDialog.matched, "bulk Quit displayed exactly ports 15441 and 15449 before confirmation")
            } else if phase == "locale" {
                let labels = try await renderM8GreekPortLabels(controller: self).joined(separator: "\n")
                note(labels)
                for expected in ["Finder ADB port: 15441", "Port 15437", "Port 15441", "ADB at Login: Port 15453"] {
                    try check(labels.contains(expected), "Greek menu shows \(expected) with no digit grouping")
                }
                quit()
            }
        } catch {
            note("FAIL \(error)")
            quit()
        }
    }

    func waitFor(_ predicate: () -> Bool) async throws {
        for _ in 0..<155 {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw ProbeFailure(message: "timed out waiting for isolated app state")
    }

    final class DialogObservation: @unchecked Sendable { var matched = false }

    func queueDialog(action: String, port: UInt16?, expectText: String) -> DialogObservation {
        let observation = DialogObservation()
        let deadline = Date().addingTimeInterval(4)
        let timer = Timer(timeInterval: 0.05, repeats: true) { timer in
            MainActor.assumeIsolated {
                if Date() > deadline {
                    timer.invalidate()
                    NSApp.abortModal()
                    return
                }
                guard let content = NSApp.modalWindow?.contentView else { return }
                func children(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(children) }
                let views = children(content)
                guard let button = views.compactMap({ $0 as? NSButton }).first(where: { $0.title == action }) else { return }
                let fields = views.compactMap { $0 as? NSTextField }
                observation.matched = fields.contains { $0.stringValue.contains(expectText) }
                if let port { fields.first(where: \.isEditable)?.stringValue = String(port) }
                timer.invalidate()
                button.performClick(nil)
            }
        }
        RunLoop.main.add(timer, forMode: .modalPanel)
        return observation
    }
}
