import ADBKit
import FileProvider
import XCTest

/// Opens the production restricted service endpoint with an ad-hoc test
/// requirement. Both sides exchange the same XPC messages as the signed pair.
final class M2FixtureConnection {
    let connection: NSXPCConnection
    let session: UUID

    init(provider: FileProviderExtension, host: ADBListenerVerificationHost, session: UUID = UUID()) throws {
        self.session = session
        var sources: [any NSFileProviderServiceSource]?
        _ = provider.supportedServiceSources(for: .rootContainer) { result, error in
            XCTAssertNil(error)
            sources = result
        }
        let source = try XCTUnwrap(sources?.first)
        XCTAssertEqual(source.serviceName.rawValue, ADBListenerVerification.serviceName)
        XCTAssertEqual(source.isRestricted, true)
        connection = NSXPCConnection(listenerEndpoint: try source.makeListenerEndpoint())
        connection.remoteObjectInterface = NSXPCInterface(with: ADBListenerVerificationProvider.self)
        connection.exportedInterface = NSXPCInterface(with: ADBListenerVerificationHost.self)
        connection.exportedObject = host
        connection.resume()
    }

    deinit { connection.invalidate() }

    func register(reply: @escaping (Bool) -> Void) {
        let proxy = connection.remoteObjectProxyWithErrorHandler { _ in reply(false) }
        guard let provider = proxy as? ADBListenerVerificationProvider else {
            reply(false)
            return
        }
        provider.registerVerificationHost(in: session as NSUUID, reply: reply)
    }
}

final class M2FixtureHost: NSObject, ADBListenerVerificationHost {
    let authorize: (NSUUID, @escaping (Bool) -> Void) -> Void

    init(authorize: @escaping (NSUUID, @escaping (Bool) -> Void) -> Void = { _, reply in reply(true) }) {
        self.authorize = authorize
    }

    func authorizeLiveWork(in session: NSUUID, reply: @escaping (Bool) -> Void) {
        authorize(session, reply)
    }

    func verifyListener(_ proof: Data, in session: NSUUID, reply: @escaping (Bool) -> Void) {
        XCTFail("The disposable listener should be directly verifiable")
        reply(false)
    }
}

extension M2FixtureConnection {
    static func attachAwakeHost(to provider: FileProviderExtension) -> M2FixtureConnection? {
        do {
            let fixture = try M2FixtureConnection(provider: provider, host: M2FixtureHost())
            let registered = DispatchSemaphore(value: 0)
            fixture.register { accepted in
                XCTAssertTrue(accepted)
                registered.signal()
            }
            XCTAssertEqual(registered.wait(timeout: .now() + 2), .success)
            return fixture
        } catch {
            XCTFail("Could not attach the awake fixture host: \(error)")
            return nil
        }
    }
}

extension FileProviderExtension {
    /// Earlier replays issue some observations directly against the same
    /// browser actor to hold a precise cache interleaving.
    func fixtureLiveWork<T>(_ operation: () async throws -> T) async throws -> T {
        let grant = try listenerVerification.currentGrant()
        return try await ADBWorkAuthorization.$current.withValue(grant.authorization) { try await operation() }
    }
}
