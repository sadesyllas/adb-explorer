import Darwin

/// Process start time and kernel socket generation disambiguate PID, FD and port reuse.
struct ADBLocalListener: Hashable, Sendable {
    let port: UInt16
    let isADBProcess: Bool
    private let pid: pid_t
    private let fd: Int32
    private let startedSeconds: UInt64
    private let startedMicroseconds: UInt64
    private let socketGeneration: UInt64

    var identity: ADBListenerIdentity? {
        ADBListenerIdentity.currentBoot.map { ADBListenerIdentity(port: port, generation: socketGeneration, boot: $0) }
    }

    var owner: Owner { Owner(pid: pid, seconds: startedSeconds, microseconds: startedMicroseconds) }

    struct Owner: Hashable, Sendable {
        let pid: pid_t
        let seconds: UInt64
        let microseconds: UInt64
    }

    func isCurrent() -> Bool {
        guard let process = Self.processInfo(pid),
              let socket = Self.socketInfo(pid: pid, fd: fd, process: process) else { return false }
        return socket == self
    }

    func requireCurrent() throws {
        guard isCurrent() else { throw ADBHostError.unverifiedServer }
    }

    enum ConnectionConfirmation {
        case confirmed
        case pending
        case unverified
    }

    /// An accepted socket identifies the owning process. Attribute it to the
    /// selected listener only if that process has no other eligible listener.
    func confirmLoopbackConnection(from clientPort: UInt16) -> ConnectionConfirmation {
        guard let process = Self.processInfo(pid), Self.socketInfo(pid: pid, fd: fd, process: process) == self else {
            return .unverified
        }
        guard let descriptors = Self.socketDescriptors(pid: pid, process: process) else { return .pending }

        var observedSelectedListener = false
        var observedAcceptedSocket = false
        var complete = true
        for descriptor in descriptors {
            guard !Task.isCancelled else { return .unverified }
            guard let info = Self.descriptorInfo(pid: pid, fd: descriptor) else {
                // Other accepted sockets can close while the descriptor list
                // is being read. Keep checking for a competing listener.
                complete = false
                continue
            }
            guard info.soi_kind == SOCKINFO_TCP else { continue }
            let tcp = info.soi_proto.pri_tcp
            let socket = tcp.tcpsi_ini
            // Darwin sets INI_IPV4 on dual-stack listeners that can accept
            // this IPv4 destination, even if the socket family is AF_INET6.
            guard socket.insi_vflag & UInt8(INI_IPV4) != 0,
                  Self.tcpPort(socket.insi_lport) == port else { continue }
            let local = UInt32(bigEndian: socket.insi_laddr.ina_46.i46a_addr4.s_addr)
            switch tcp.tcpsi_state {
            case TSI_S_LISTEN where local == INADDR_ANY || local == INADDR_LOOPBACK:
                // Several FDs can refer to the same listening socket.
                guard socket.insi_gencnt == socketGeneration else { return .unverified }
                observedSelectedListener = true
            case TSI_S_ESTABLISHED where local == INADDR_LOOPBACK:
                if Self.tcpPort(socket.insi_fport) == clientPort,
                   UInt32(bigEndian: socket.insi_faddr.ina_46.i46a_addr4.s_addr) == INADDR_LOOPBACK {
                    observedAcceptedSocket = true
                }
            default:
                continue
            }
        }
        guard complete else { return .pending }
        guard observedSelectedListener, isCurrent() else { return .unverified }
        return observedAcceptedSocket ? .confirmed : .pending
    }

    /// Observe loopback and wildcard IPv4 listeners accessible to this GUI user.
    /// The client uses IPv4 loopback, so an IPv6-only listener is unreachable.
    /// An interrupted inventory is discarded because absence cannot be inferred from a partial scan.
    static func inventory() -> [Self] {
        guard !Task.isCancelled else { return [] }
        let user = geteuid()
        let bytes = proc_listpids(UInt32(PROC_UID_ONLY), user, nil, 0)
        guard bytes > 0, !Task.isCancelled else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(bytes) / MemoryLayout<pid_t>.stride + 32)
        let filled = pids.withUnsafeMutableBytes {
            proc_listpids(UInt32(PROC_UID_ONLY), user, $0.baseAddress, Int32($0.count))
        }
        guard filled > 0 else { return [] }
        var listeners: [Self] = []
        for pid in pids.prefix(Int(filled) / MemoryLayout<pid_t>.stride) {
            guard !Task.isCancelled else { return [] }
            guard pid > 0, let process = processInfo(pid),
                  let descriptors = socketDescriptors(pid: pid, process: process) else { continue }
            for descriptor in descriptors {
                guard !Task.isCancelled else { return [] }
                if let socket = socketInfo(pid: pid, fd: descriptor, process: process) { listeners.append(socket) }
            }
        }
        return Task.isCancelled ? [] : listeners
    }

    private static func socketDescriptors(pid: pid_t, process: proc_bsdinfo) -> [Int32]? {
        guard !Task.isCancelled else { return nil }
        let capacity = Int(process.pbi_nfiles) + 32
        var descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: capacity)
        let size = descriptors.withUnsafeMutableBytes {
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count))
        }
        let stride = MemoryLayout<proc_fdinfo>.stride
        guard size > 0, Int(size) % stride == 0, Int(size) / stride < capacity else { return nil }
        var sockets: [Int32] = []
        for descriptor in descriptors.prefix(Int(size) / stride) {
            guard !Task.isCancelled else { return nil }
            if descriptor.proc_fdtype == PROX_FDTYPE_SOCKET { sockets.append(descriptor.proc_fd) }
        }
        return sockets
    }

    private static func processInfo(_ pid: pid_t) -> proc_bsdinfo? {
        guard !Task.isCancelled else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout.size(ofValue: info))
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return info
    }

    private static func descriptorInfo(pid: pid_t, fd: Int32) -> socket_info? {
        guard !Task.isCancelled else { return nil }
        var info = socket_fdinfo()
        let size = Int32(MemoryLayout.size(ofValue: info))
        guard proc_pidfdinfo(pid, fd, PROC_PIDFDSOCKETINFO, &info, size) == size else { return nil }
        return info.psi
    }

    private static func tcpPort(_ value: Int32) -> UInt16 {
        UInt16(bigEndian: UInt16(truncatingIfNeeded: value))
    }

    private static func socketInfo(pid: pid_t, fd: Int32, process: proc_bsdinfo) -> Self? {
        guard let info = descriptorInfo(pid: pid, fd: fd),
              info.soi_kind == SOCKINFO_TCP, info.soi_family == AF_INET else { return nil }
        let tcp = info.soi_proto.pri_tcp
        let address = UInt32(bigEndian: tcp.tcpsi_ini.insi_laddr.ina_46.i46a_addr4.s_addr)
        let port = tcpPort(tcp.tcpsi_ini.insi_lport)
        guard tcp.tcpsi_state == TSI_S_LISTEN, port > 0,
              address == INADDR_ANY || address == INADDR_LOOPBACK else { return nil }
        let isADB = withUnsafeBytes(of: process.pbi_name) {
            $0.prefix { $0 != 0 }.elementsEqual("adb".utf8)
        }
        return Self(port: port, isADBProcess: isADB, pid: pid, fd: fd,
                    startedSeconds: process.pbi_start_tvsec, startedMicroseconds: process.pbi_start_tvusec,
                    socketGeneration: tcp.tcpsi_ini.insi_gencnt)
    }
}
