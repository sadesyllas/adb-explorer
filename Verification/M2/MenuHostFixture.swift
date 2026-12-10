
// Appended to the production menu service in the temporary package. The
// File Provider daemon's connection lookup is replaced by the test endpoint.
import XCTest

extension M2MenuVerification {
    static func fixtureHost(store: DeviceFolderStore, session: UUID, activity: M2HostActivity) -> ADBListenerVerificationHost {
        Host(store: store, session: session, isCurrent: { activity.state.sessionID == session }, selectedServer: { nil })
    }
}

@MainActor
final class M2HostActivity {
    var state = AppActivity()
    private let evidence = AppActivity.AutomaticEvidence(isDisplayAwake: true, isLocalSessionActive: true, lid: .open)

    init() throws {
        let launch = try XCTUnwrap(state.finishLaunch(.ordinary))
        XCTAssertEqual(state.resumeAutomatically(launch, evidence: evidence), .regular)
    }

    func pauseAndWake() {
        XCTAssertTrue(state.suspend(for: .systemSleep))
        XCTAssertNil(state.clear(.systemSleep))
        XCTAssertNil(state.sessionID)
    }

    func screenWake() throws {
        let wake = try XCTUnwrap(state.clear(.displaySleep))
        XCTAssertEqual(state.resumeAutomatically(wake, evidence: evidence), .regular)
    }
}
