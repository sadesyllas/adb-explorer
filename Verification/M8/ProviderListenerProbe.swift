import Foundation
@testable import ADBKit

/// The host process writes a proof to stdout and exits before the sandboxed
/// consumer opens a socket. The driver owns both listeners used in the replay.
@main
struct ProviderListenerProbe {
    static func main() async throws {
        let arguments = CommandLine.arguments
        guard arguments.count == 3 else { throw ADBHostError.invalidReply }
        if arguments[1] == "publish", let port = UInt16(arguments[2]) {
            let discovery = ADBLocalServerDiscovery(allowedPorts: [port])
            let server = try await discovery.selectedServer(port: port, knownPorts: [port])
            guard let identity = server.listener.identity else { throw ADBHostError.unverifiedServer }
            print(try JSONEncoder().encode(identity).base64EncodedString())
            return
        }

        guard let data = Data(base64Encoded: arguments[2]) else { throw ADBHostError.invalidReply }
        let identity = try JSONDecoder().decode(ADBListenerIdentity.self, from: data)
        do {
            let devices = try await ADBHostClient(listener: identity).devices()
            guard arguments[1] == "original", devices.isEmpty else { throw ADBHostError.invalidReply }
            print("Original listener remains available after the host exits")
        } catch ADBHostError.unverifiedServer where arguments[1] == "replacement" {
            print("Replacement listener refused")
        }
    }
}
