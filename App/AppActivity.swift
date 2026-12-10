import Foundation

/// A live session is a single authorization epoch. Only a current automatic
/// request or the deliberate Refresh action can establish a new session.
struct AppActivity {
    enum Blocker: Hashable {
        case systemSleep, displaySleep, inactiveSession
    }

    enum Launch {
        case ordinary, login, unattended
    }

    enum Start {
        case regular, login
    }

    struct AutomaticRefresh: Equatable {
        private let id = UUID()
    }

    struct AutomaticEvidence {
        enum Lid {
            case open, closed, unreadable, absent
        }

        let isDisplayAwake: Bool
        let isLocalSessionActive: Bool
        let lid: Lid

        var allowsRefresh: Bool {
            isDisplayAwake && isLocalSessionActive && (lid == .open || lid == .absent)
        }
    }

    private enum State {
        case launching(interrupted: Bool), paused, operating(UUID), terminated
    }

    private var state = State.launching(interrupted: false)
    private var blockers: Set<Blocker> = []
    private var pendingAutomaticRefresh: AutomaticRefresh?
    private var pendingLoginStart = false

    var sessionID: UUID? {
        if case .operating(let session) = state { return session }
        return nil
    }

    var canRefresh: Bool {
        switch state {
        case .paused, .operating: return blockers.isEmpty
        case .launching, .terminated: return false
        }
    }

    mutating func finishLaunch(_ launch: Launch) -> AutomaticRefresh? {
        guard case .launching(let interrupted) = state else { return nil }
        state = .paused
        // An uninterrupted login owns its configured start even when a screen
        // wake arrived during launch. Both triggers share one evidence check.
        if !interrupted, launch != .unattended {
            pendingLoginStart = launch == .login
            pendingAutomaticRefresh = AutomaticRefresh()
        }
        return blockers.isEmpty ? pendingAutomaticRefresh : nil
    }

    /// Returns true if an operating session just lost its authorization.
    mutating func suspend(for blocker: Blocker) -> Bool {
        blockers.insert(blocker)
        pendingAutomaticRefresh = nil
        pendingLoginStart = false
        switch state {
        case .launching:
            state = .launching(interrupted: true)
            return false
        case .operating:
            state = .paused
            return true
        case .paused, .terminated:
            return false
        }
    }

    /// Screen wake is the only wake trigger. Keep that evidence if its paired
    /// system wake has not arrived yet, and drop it on any new suspension.
    mutating func clear(_ blocker: Blocker) -> AutomaticRefresh? {
        let didClearBlocker = blockers.remove(blocker) != nil
        switch state {
        case .launching, .paused: break
        case .operating, .terminated: return nil
        }
        switch blocker {
        case .inactiveSession:
            return nil
        case .displaySleep:
            guard !blockers.contains(.inactiveSession), pendingAutomaticRefresh == nil else { return nil }
            // A fresh wake after a denied login check cannot replay its start.
            pendingLoginStart = false
            pendingAutomaticRefresh = AutomaticRefresh()
        case .systemSleep:
            guard didClearBlocker else { return nil }
        }
        guard case .paused = state, blockers.isEmpty else { return nil }
        return pendingAutomaticRefresh
    }

    /// Validate the request before reading the current hardware and session state.
    mutating func resumeAutomatically(_ request: AutomaticRefresh, evidence: @autoclosure () -> AutomaticEvidence) -> Start? {
        guard case .paused = state, blockers.isEmpty, pendingAutomaticRefresh == request else { return nil }
        pendingAutomaticRefresh = nil
        guard evidence().allowsRefresh else { return nil }
        return beginSession()
    }

    /// Call only from the explicit Refresh action in the menu.
    mutating func resumeForRefresh() -> Start? {
        guard case .paused = state, canRefresh else { return nil }
        return beginSession()
    }

    private mutating func beginSession() -> Start {
        let start: Start = pendingLoginStart ? .login : .regular
        pendingLoginStart = false
        pendingAutomaticRefresh = nil
        state = .operating(UUID())
        return start
    }

    mutating func terminate() {
        state = .terminated
    }
}
