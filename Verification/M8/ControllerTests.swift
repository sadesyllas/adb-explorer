import Foundation
import ServiceManagement
import XCTest
@testable import ADBKit

final class M8ControllerTests: XCTestCase {
    @MainActor
    func testRestoredAndManualPortsUseCurrentForwardEvidence() async throws {
        let environment = ProcessInfo.processInfo.environment
        let origin = try XCTUnwrap(environment["M8_ORIGIN_PORT"].flatMap(UInt16.init))
        let forwarded = try XCTUnwrap(environment["ADB_EXPLORER_TEST_PORT"].flatMap(UInt16.init))
        let independent = try XCTUnwrap(environment["M8_INDEPENDENT_PORT"].flatMap(UInt16.init))
        let fixture = URL(fileURLWithPath: try XCTUnwrap(environment["M8_FORWARD_FIXTURE_DIRECTORY"]))
        let suite = try XCTUnwrap(environment["ADB_EXPLORER_TEST_PREFERENCES"])
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let controller = ADBConnectionController()
        controller.start(atLogin: false)
        try await waitFor("restored forward is rejected") {
            Set(controller.servers.map(\.port)) == [origin, independent] && controller.state == .unavailable
        }
        XCTAssertEqual(controller.selectedPort, forwarded)

        controller.select(origin)
        try await waitFor("a genuine alternate remains available") { controller.state == .devices([]) }
        XCTAssertEqual(controller.selectedPort, origin)

        try Data().write(to: fixture.appendingPathComponent("failed-table"), options: .withoutOverwriting)
        controller.refreshServers()
        try await waitFor("missing evidence retains forward exclusion while preserving an independent server") {
            controller.servers.map(\.port) == [independent]
        }

        controller.select(forwarded)
        try await waitFor("manual selection cannot bypass the failed-table result") { controller.state == .unavailable }
        XCTAssertEqual(controller.selectedPort, forwarded)
        controller.select(independent)
        try await waitFor("independently verified endpoint accepts tracking") { controller.state == .devices([]) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.appendingPathComponent("forward-was-tracked").path))
        await controller.beginShutdown().value
    }

    @MainActor
    func testLoginRemovalRequiresAnActiveRecordOrProofItDisappeared() throws {
        let suite = try XCTUnwrap(ProcessInfo.processInfo.environment["ADB_EXPLORER_TEST_PREFERENCES"])
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let key = "ADBLoginStartupPort"
        defer { defaults.removeObject(forKey: key) }
        let denied = NSError(domain: "SMAppServiceErrorDomain", code: Int(EPERM))
        let missingJob = NSError(domain: denied.domain, code: kSMErrorJobNotFound)
        let unrelated = NSError(domain: NSPOSIXErrorDomain, code: kSMErrorJobNotFound)
        let hasTypedErrorDomain: Bool
        if #available(macOS 15.0, *) { hasTypedErrorDomain = true }
        else { hasTypedErrorDomain = false }
        let cases: [(name: String, before: SMAppService.Status, after: SMAppService.Status,
                     error: NSError?, removesItem: Bool, clearsPort: Bool)] = [
            ("fresh app with missing record", .notFound, .notFound, denied, false, true),
            ("already unregistered", .notRegistered, .notRegistered, nil, false, true),
            ("remove enabled item", .enabled, .notRegistered, nil, true, true),
            ("remove item awaiting approval", .requiresApproval, .notRegistered, nil, true, true),
            ("denial from still enabled item", .enabled, .enabled, denied, true, false),
            ("denial from item still awaiting approval", .requiresApproval, .requiresApproval, denied, true, false),
            ("generic denial followed by missing status", .enabled, .notFound, denied, true, false),
            ("Settings removed it concurrently", .enabled, .notRegistered, denied, true, true),
            ("specific missing job with absent record", .enabled, .notFound, missingJob, true, hasTypedErrorDomain),
            ("missing-job reply with still enabled record", .enabled, .enabled, missingJob, true, false),
            ("same error code in an unrelated domain", .enabled, .notFound, unrelated, true, false),
        ]
        for scenario in cases {
            defaults.set(15037, forKey: key)
            var status = scenario.before
            var removed = false
            let controller = ADBConnectionController(loginStatus: { status }, unregisterLoginItem: {
                removed = true
                status = scenario.after
                if let error = scenario.error { throw error }
            })
            if scenario.clearsPort {
                XCTAssertNoThrow(try controller.unregisterLoginStartup(), scenario.name)
                XCTAssertNil(defaults.object(forKey: key), scenario.name)
                XCTAssertNil(controller.loginPort, scenario.name)
            } else {
                XCTAssertThrowsError(try controller.unregisterLoginStartup(), scenario.name) { error in
                    XCTAssertEqual(error as NSError, scenario.error)
                }
                XCTAssertEqual(defaults.integer(forKey: key), 15037, scenario.name)
                XCTAssertEqual(controller.loginPort, 15037, scenario.name)
            }
            XCTAssertEqual(removed, scenario.removesItem, scenario.name)
            XCTAssertEqual(controller.launchAtLoginStatus, status, scenario.name)
        }
    }

    @MainActor
    private func waitFor(_ description: String, _ predicate: () -> Bool) async throws {
        for _ in 0..<160 {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTFail(description)
        throw ADBHostError.timedOut
    }
}
