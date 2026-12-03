import Darwin
import Foundation
import XCTest
@testable import ADBKit

final class ADBListenerVerificationTests: XCTestCase {
    func testHostAttributesConnectionOnlyToUniqueEligibleListener() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DeviceFolderStore(url: directory.appendingPathComponent("devices.json"))
        let original = try listeningSocket(.ipv4Loopback)
        defer { close(original) }
        let port = try localIPv4Port(original)
        let listener = try XCTUnwrap(ADBLocalListener.inventory().first { $0.port == port })
        let identity = try XCTUnwrap(listener.identity)
        let selected = ADBLocalServer(port: port, listener: listener)
        var state = DeviceFolderState()
        _ = state.selectServer(port)
        state.listenerIdentity = identity
        state.completeHandoff()
        try store.save(state)

        try await ADBHostClient(port: port).withConnection { client in
            try await client.connect()
            let accepted = try acceptConnection(on: [original])
            defer { close(accepted) }
            let request = try JSONEncoder().encode(ADBListenerVerificationRequest(
                listener: identity, clientPort: try XCTUnwrap(client.loopbackClientPort)
            ))

            let duplicate = dup(original)
            guard duplicate >= 0 else { throw socketError() }
            defer { close(duplicate) }
            do {
                let ipv6Only = try listeningSocket(.ipv6Only, port: port)
                defer { close(ipv6Only) }
                let unique = await store.confirmsCurrentListener(request, on: selected)
                XCTAssertTrue(unique, "A duplicated FD and an IPv6-only socket leave one eligible listener")
            }

            for binding in [Binding.ipv4Loopback, .ipv4Wildcard, .dualStack] {
                let competing = try listeningSocket(binding, port: port)
                defer { close(competing) }
                XCTAssertTrue(listener.isCurrent(), "The selected listener remains open")
                let ambiguous = await store.confirmsCurrentListener(request, on: selected)
                XCTAssertFalse(ambiguous, "An independent \(binding) listener makes attribution ambiguous")
            }
        }

        let competing = try listeningSocket(.ipv4Loopback, port: port)
        defer { close(competing) }
        let reachedHost = expectation(description: "The provider requested host confirmation")
        let client = ADBHostClient(listener: identity) { request in
            reachedHost.fulfill()
            guard await store.confirmsCurrentListener(request, on: selected) else {
                throw ADBHostError.unverifiedServer
            }
        }
        let lookup = Task { try await client.devices() }
        defer { lookup.cancel() }
        let accepted = try acceptConnection(on: [original, competing])
        defer { close(accepted) }
        do {
            _ = try await lookup.value
            XCTFail("An ambiguous listener passed verification")
        } catch {
            XCTAssertEqual(error as? ADBHostError, .unverifiedServer)
        }
        await fulfillment(of: [reachedHost], timeout: 1)

        var readable = pollfd(fd: accepted, events: Int16(POLLIN), revents: 0)
        XCTAssertEqual(poll(&readable, 1, 1000), 1)
        var byte: UInt8 = 0
        XCTAssertEqual(recv(accepted, &byte, 1, MSG_DONTWAIT), 0, "The connection closed without a protocol byte")
    }

    private enum Binding {
        case ipv4Loopback
        case ipv4Wildcard
        case ipv6Only
        case dualStack
    }

    private func listeningSocket(_ binding: Binding, port: UInt16 = 0) throws -> Int32 {
        let usesIPv6 = binding == .ipv6Only || binding == .dualStack
        let fd = socket(usesIPv6 ? AF_INET6 : AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { throw socketError() }
        do {
            var reuse: Int32 = 1
            guard setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &reuse, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
                throw socketError()
            }
            let result: Int32
            if usesIPv6 {
                var ipv6Only: Int32 = binding == .ipv6Only ? 1 : 0
                guard setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &ipv6Only, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
                    throw socketError()
                }
                var address = sockaddr_in6()
                let length = socklen_t(MemoryLayout<sockaddr_in6>.size)
                address.sin6_len = UInt8(length)
                address.sin6_family = sa_family_t(AF_INET6)
                address.sin6_port = port.bigEndian
                result = withUnsafePointer(to: &address) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, length) }
                }
            } else {
                var address = sockaddr_in()
                let length = socklen_t(MemoryLayout<sockaddr_in>.size)
                address.sin_len = UInt8(length)
                address.sin_family = sa_family_t(AF_INET)
                address.sin_port = port.bigEndian
                address.sin_addr.s_addr = UInt32(binding == .ipv4Loopback ? INADDR_LOOPBACK : INADDR_ANY).bigEndian
                result = withUnsafePointer(to: &address) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, length) }
                }
            }
            guard result == 0, listen(fd, 4) == 0 else { throw socketError() }
            return fd
        } catch {
            close(fd)
            throw error
        }
    }

    private func localIPv4Port(_ fd: Int32) throws -> UInt16 {
        var address = sockaddr_in()
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let result = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &size) }
        }
        guard result == 0 else { throw socketError() }
        return UInt16(bigEndian: address.sin_port)
    }

    private func acceptConnection(on sockets: [Int32]) throws -> Int32 {
        var candidates = sockets.map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
        let count = nfds_t(candidates.count)
        let readyCount = poll(&candidates, count, 3000)
        if readyCount == 0 { throw POSIXError(.ETIMEDOUT) }
        guard readyCount > 0 else { throw socketError() }
        let ready = try XCTUnwrap(candidates.first { $0.revents & Int16(POLLIN) != 0 })
        let accepted = accept(ready.fd, nil, nil)
        guard accepted >= 0 else { throw socketError() }
        return accepted
    }

    private func socketError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
