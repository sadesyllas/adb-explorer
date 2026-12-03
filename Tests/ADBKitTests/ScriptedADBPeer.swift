import Foundation
import Network
import XCTest
@testable import ADBKit

/// Supplies literal protocol exchanges over a loopback socket. Each response
/// fragment is sent separately so headers and payloads can span TCP reads.
final class ScriptedADBPeer: @unchecked Sendable {
    struct Exchange {
        struct Step {
            let request: Data
            let fragments: [Data]
            var didReceive: (() -> Void)?
            var replyAfter: DispatchGroup?
            var inspectHostService: ((Data) -> Void)?
        }

        let steps: () -> [Step]
        var disconnect: Bool
        var expectClientClose: XCTestExpectation?

        init(request: String, fragments: [String], disconnect: Bool = false) {
            steps = { [Step(request: Data(request.utf8), fragments: fragments.map { Data($0.utf8) })] }
            self.disconnect = disconnect
        }

        init(steps: [Step], disconnect: Bool = false, expectClientClose: XCTestExpectation? = nil) {
            self.steps = { steps }
            self.disconnect = disconnect
            self.expectClientClose = expectClientClose
        }

        init(steps: @escaping () -> [Step], disconnect: Bool = false) {
            self.steps = steps
            self.disconnect = disconnect
        }
    }

    private let queue = DispatchQueue(label: "ADBKitTests.ScriptedADBPeer")
    private let listener: NWListener
    private var exchanges: ArraySlice<Exchange>
    private var connections: [NWConnection] = []

    var port: UInt16 { listener.port!.rawValue }

    /// The test constructed this specific loopback peer and controls every reply.
    var server: ADBLocalServer? {
        ADBLocalListener.inventory().first(where: { $0.port == port }).map { ADBLocalServer(port: port, listener: $0) }
    }


    init(_ exchanges: [Exchange], port: UInt16? = nil) throws {
        let parameters = NWParameters.tcp
        let endpointPort = port.flatMap(NWEndpoint.Port.init(rawValue:)) ?? .any
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: endpointPort)
        listener = try NWListener(using: parameters)
        self.exchanges = exchanges[...]
    }

    func start() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    self?.listener.stateUpdateHandler = nil
                    continuation.resume()
                case .failed(let error):
                    self?.listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                self?.handle(connection)
            }
            listener.start(queue: queue)
        }
    }

    func close() async {
        await withCheckedContinuation { continuation in
            queue.async {
                self.connections.forEach { $0.cancel() }
                self.listener.stateUpdateHandler = { state in
                    if case .cancelled = state { continuation.resume() }
                }
                self.listener.cancel()
            }
        }
    }

    private func handle(_ connection: NWConnection) {
        guard let exchange = exchanges.popFirst() else {
            XCTFail("Unexpected ADB connection")
            connection.cancel()
            return
        }
        connections.append(connection)
        connection.start(queue: queue)
        handle(exchange.steps()[...], on: connection, exchange: exchange)
    }

    private func handle(_ steps: ArraySlice<Exchange.Step>, on connection: NWConnection, exchange: Exchange) {
        guard let step = steps.first else {
            if exchange.disconnect {
                connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                    connection.cancel()
                })
            }
            if let expectClientClose = exchange.expectClientClose {
                connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { bytes, _, _, _ in
                    XCTAssertTrue(bytes?.isEmpty ?? true, "The client sent more data before closing")
                    expectClientClose.fulfill()
                }
            }
            return
        }
        let reply = {
            step.didReceive?()
            let send = {
                self.send(step.fragments[...], on: connection) {
                    self.handle(steps.dropFirst(), on: connection, exchange: exchange)
                }
            }
            if let gate = step.replyAfter { gate.notify(queue: self.queue, execute: send) }
            else { send() }
        }
        if let inspect = step.inspectHostService {
            connection.receive(minimumIncompleteLength: 4, maximumLength: 4) { header, _, _, _ in
                guard let header, let length = Int(String(decoding: header, as: UTF8.self), radix: 16), length > 0 else {
                    XCTFail("Missing ADB host service length")
                    connection.cancel()
                    return
                }
                connection.receive(minimumIncompleteLength: length, maximumLength: length) { body, _, _, _ in
                    guard let body, body.count == length else {
                        XCTFail("Incomplete ADB host service")
                        connection.cancel()
                        return
                    }
                    inspect(body)
                    reply()
                }
            }
            return
        }
        let expected = step.request
        connection.receive(minimumIncompleteLength: expected.count, maximumLength: expected.count) { bytes, _, _, _ in
            XCTAssertEqual(bytes, expected)
            guard bytes == expected else { return }
            reply()
        }
    }

    private func send(_ fragments: ArraySlice<Data>, on connection: NWConnection, finished: @escaping () -> Void) {
        guard let fragment = fragments.first else {
            finished()
            return
        }
        connection.send(content: fragment, completion: .contentProcessed { error in
            guard error == nil else { return }
            self.queue.asyncAfter(deadline: .now() + .milliseconds(10)) {
                self.send(fragments.dropFirst(), on: connection, finished: finished)
            }
        })
    }
}
