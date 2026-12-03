import Darwin
import Foundation

/// A TCP PCB generation identifies one bound socket during a kernel boot.
/// The network-client sandbox can inspect this SDK-defined table even when
/// inspecting another process's file descriptors is denied.
struct ADBListenerIdentity: Codable, Hashable, Sendable {
    let port: UInt16
    let generation: UInt64
    let boot: String

    static let currentBoot: String? = {
        var bytes = [CChar](repeating: 0, count: 64)
        var size = bytes.count
        guard sysctlbyname("kern.bootsessionuuid", &bytes, &size, nil, 0) == 0,
              size > 1, size <= bytes.count, bytes[size - 1] == 0 else { return nil }
        return UUID(uuidString: String(cString: bytes))?.uuidString
    }()

    /// Call after connecting and before sending the first service on that socket.
    /// A later rebind cannot redirect an established TCP connection.
    func requireCurrent() throws {
        guard boot == Self.currentBoot else { throw ADBHostError.unverifiedServer }
        let name = "net.inet.tcp.pcblist64"
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size >= MemoryLayout<xinpgen>.size else {
            throw ADBHostError.unverifiedServer
        }
        var records = Data(count: size)
        let result = records.withUnsafeMutableBytes { sysctlbyname(name, $0.baseAddress, &size, nil, 0) }
        guard result == 0, size <= records.count,
              records.withUnsafeBytes({ matches(UnsafeRawBufferPointer(rebasing: $0[..<size])) }) else {
            throw ADBHostError.unverifiedServer
        }
    }

    private func matches(_ bytes: UnsafeRawBufferPointer) -> Bool {
        let headerSize = MemoryLayout<xinpgen>.size
        guard bytes.count >= 2 * headerSize,
              Int(bytes.loadUnaligned(as: UInt32.self)) == headerSize else { return false }
        var offset = headerSize
        var matched = false
        while offset <= bytes.count - MemoryLayout<UInt32>.size {
            let count = Int(bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
            if count == headerSize { return matched && offset + count == bytes.count }
            guard count == MemoryLayout<xtcpcb64>.size, count <= bytes.count - offset else { return false }
            let record = bytes.loadUnaligned(fromByteOffset: offset, as: xtcpcb64.self)
            offset += count
            let pcb = record.xt_inpcb
            guard record.t_state == TSI_S_LISTEN, UInt16(bigEndian: pcb.inp_lport) == port,
                  pcb.inp_vflag & UInt8(INP_IPV4) != 0 else { continue }
            let address = UInt32(bigEndian: pcb.inp_dependladdr.inp46_local.ia46_addr4.s_addr)
            guard address == INADDR_ANY || address == INADDR_LOOPBACK else { continue }
            guard !matched, pcb.inp_gencnt == generation else { return false }
            matched = true
        }
        return false
    }
}
