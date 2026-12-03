import Darwin
import Foundation

/// Platform Tools creates both its smart socket and its TCP forwards in one
/// process. Its server command line identifies which listener accepts host services.
enum ADBServerLaunch {
    case tcp(UInt16)
    case unavailable
    case otherProcess

    static func read(owner: ADBLocalListener.Owner, namedADB: Bool) -> Self {
        var mib = [CTL_KERN, KERN_PROCARGS2, owner.pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else {
            return .unavailable
        }
        var data = Data(count: size)
        let result = data.withUnsafeMutableBytes { sysctl(&mib, 3, $0.baseAddress, &size, nil, 0) }
        guard result == 0, size <= data.count else { return .unavailable }
        let count = data.withUnsafeBytes { Int($0.loadUnaligned(as: Int32.self)) }
        // argc, executable path, padding, argv, then environment. Only the two
        // server socket settings and optional address are examined or retained.
        let fields = data.prefix(size).dropFirst(MemoryLayout<Int32>.size).split(separator: 0)
        guard count > 0, count < fields.count else { return .unavailable }
        let arguments = fields.dropFirst().prefix(count).map { String(decoding: $0, as: UTF8.self) }
        guard arguments.contains("server"), arguments.contains("fork-server") || arguments.contains("nodaemon") else {
            return namedADB ? .unavailable : .otherProcess
        }
        var environment: [String: String] = [:]
        for field in fields.dropFirst(1 + count) {
            for key in ["ADB_SERVER_SOCKET", "ANDROID_ADB_SERVER_PORT", "ANDROID_ADB_SERVER_ADDRESS"] {
                let prefix = (key + "=").utf8
                if field.starts(with: prefix) { environment[key] = String(decoding: field.dropFirst(prefix.count), as: UTF8.self) }
            }
        }
        return selected(arguments: Array(arguments.dropFirst()), environment: environment)
    }

    static func selected(arguments: [String], environment: [String: String]) -> Self {
        var socket: String?
        var port: String?
        var address: String?
        var args = arguments.makeIterator()
        while let argument = args.next() {
            switch argument {
            case "-L": socket = args.next()
            case "-P": port = args.next()
            case "-H": address = args.next()
            case "--one-device", "--reply-fd", "-s", "-t": _ = args.next()
            case let flag where flag.hasPrefix("-P"): port = String(flag.dropFirst(2))
            case let flag where flag.hasPrefix("-H"): address = String(flag.dropFirst(2))
            default: break
            }
        }
        if socket == nil, port == nil, address == nil { socket = environment["ADB_SERVER_SOCKET"] }
        if let socket {
            let parts = socket.split(separator: ":", omittingEmptySubsequences: false)
            guard (parts.count == 2 || parts.count == 3), parts.first == "tcp" else { return .unavailable }
            if parts.count == 3 { address = String(parts[1]) }
            port = parts.last.map(String.init)
        } else {
            address = address ?? environment["ANDROID_ADB_SERVER_ADDRESS"]
            port = port ?? environment["ANDROID_ADB_SERVER_PORT"]
        }
        guard [nil, "", "localhost", "127.0.0.1", "0.0.0.0"].contains(address),
              let number = UInt16(port ?? String(ADBHostClient.defaultPort)), number > 0 else { return .unavailable }
        return .tcp(number)
    }
}
