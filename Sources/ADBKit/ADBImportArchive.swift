import Foundation
import zlib

/// A one-member, stored ZIP archive for Android's stock exclusive extractor.
/// A trailing data descriptor supplies the checksum without reading the local
/// file twice or allocating a local copy. The staged archive is seekable.
struct ADBImportArchive: Sendable {
    private static let flags: UInt16 = (1 << 11) | (1 << 3) // UTF-8 name and trailing data descriptor
    private static let zip64SizesLength: UInt16 = 20
    private static let zip64SizesAndOffsetLength: UInt16 = 28
    // ZIP date 1980-01-01. Android ziptool leaves the creation mtime in place.
    private static let zipDate: UInt16 = 33

    private let name: Data
    private let size: UInt64
    private let zip64: Bool
    private var version: UInt16 { zip64 ? 45 : 20 }
    // Android interprets the descriptor by the entry's actual size even if
    // its local header and central directory carry ZIP64 fields.
    private var usesLargeDescriptor: Bool { size >= UInt64(UInt32.max) }
    private var descriptorLength: UInt64 { usesLargeDescriptor ? 24 : 16 }
    private var checksum: uLong = crc32(0, nil, 0)
    let header: Data
    let stagedSize: UInt64

    /// ZIP32 must contain both copies of the member name, its two headers,
    /// the trailing descriptor and the end record within its 32-bit limit.
    static func requiresZIP64(name: Data, size: UInt64) -> Bool {
        let overhead = UInt64(30 + 16 + 46 + 22 + 2 * name.count)
        return overhead > UInt32.max || size > UInt64(UInt32.max) - overhead
    }

    init(name: Data, size: UInt64) throws {
        guard (1...255).contains(name.count), String(data: name, encoding: .utf8) != nil,
              size <= UInt64(Int64.max) - 1024 else {
            throw ADBFileError.unsupportedImport
        }
        self.name = name
        self.size = size
        let largeContainer = Self.requiresZIP64(name: name, size: size)
        zip64 = largeContainer

        var local = Data()
        local.appendZIP(UInt32(0x04034b50))
        local.appendZIP(UInt16(largeContainer ? 45 : 20))
        local.appendZIP(Self.flags)
        local.appendZIP(UInt16(0)) // stored
        local.appendZIP(UInt16(0)) // time
        local.appendZIP(Self.zipDate)
        local.appendZIP(UInt32(0)) // checksum follows the data
        local.appendZIP(largeContainer ? UInt32.max : UInt32(0))
        local.appendZIP(largeContainer ? UInt32.max : UInt32(0))
        local.appendZIP(UInt16(name.count))
        local.appendZIP(largeContainer ? Self.zip64SizesLength : 0)
        local.append(name)
        if largeContainer {
            local.appendZIP(UInt16(1)) // ZIP64 extra field
            local.appendZIP(UInt16(16))
            local.appendZIP(size)
            local.appendZIP(size)
        }
        header = local

        let directoryLength = 46 + name.count + (largeContainer ? Int(Self.zip64SizesAndOffsetLength) : 0)
        let endRecordsLength = largeContainer ? 56 + 20 + 22 : 22
        let descriptorLength = size >= UInt64(UInt32.max) ? 24 : 16
        stagedSize = size + UInt64(local.count + directoryLength + endRecordsLength + descriptorLength)
    }

    mutating func record(_ bytes: Data) {
        checksum = bytes.withUnsafeBytes { buffer in
            crc32(checksum, buffer.bindMemory(to: UInt8.self).baseAddress, uInt(buffer.count))
        }
    }

    var footer: Data {
        var tail = Data()
        tail.appendZIP(UInt32(0x08074b50))
        tail.appendZIP(UInt32(checksum))
        if usesLargeDescriptor {
            tail.appendZIP(size)
            tail.appendZIP(size)
        } else {
            tail.appendZIP(UInt32(size))
            tail.appendZIP(UInt32(size))
        }

        let directoryOffset = UInt64(header.count) + size + descriptorLength
        let directoryStart = tail.count
        tail.appendZIP(UInt32(0x02014b50))
        tail.appendZIP(UInt16(3 << 8) | version) // UNIX file mode in the external attributes
        tail.appendZIP(version)
        tail.appendZIP(Self.flags)
        tail.appendZIP(UInt16(0)) // stored
        tail.appendZIP(UInt16(0)) // time
        tail.appendZIP(Self.zipDate)
        tail.appendZIP(UInt32(checksum))
        tail.appendZIP(zip64 ? UInt32.max : UInt32(size))
        tail.appendZIP(zip64 ? UInt32.max : UInt32(size))
        tail.appendZIP(UInt16(name.count))
        tail.appendZIP(zip64 ? Self.zip64SizesAndOffsetLength : 0)
        tail.appendZIP(UInt16(0)) // comment length
        tail.appendZIP(UInt16(0)) // disk
        tail.appendZIP(UInt16(0)) // internal attributes
        tail.appendZIP(UInt32(0o100644 << 16))
        tail.appendZIP(zip64 ? UInt32.max : UInt32(0))
        tail.append(name)
        if zip64 {
            tail.appendZIP(UInt16(1))
            tail.appendZIP(UInt16(24))
            tail.appendZIP(size)
            tail.appendZIP(size)
            tail.appendZIP(UInt64(0))
        }
        let directorySize = UInt64(tail.count - directoryStart)

        if zip64 {
            tail.appendZIP(UInt32(0x06064b50))
            tail.appendZIP(UInt64(44)) // length following this field
            tail.appendZIP(version)
            tail.appendZIP(version)
            tail.appendZIP(UInt32(0)) // current disk
            tail.appendZIP(UInt32(0)) // directory disk
            tail.appendZIP(UInt64(1))
            tail.appendZIP(UInt64(1))
            tail.appendZIP(directorySize)
            tail.appendZIP(directoryOffset)

            tail.appendZIP(UInt32(0x07064b50))
            tail.appendZIP(UInt32(0))
            tail.appendZIP(directoryOffset + directorySize)
            tail.appendZIP(UInt32(1))
        }

        tail.appendZIP(UInt32(0x06054b50))
        tail.appendZIP(UInt16(0))
        tail.appendZIP(UInt16(0))
        tail.appendZIP(zip64 ? UInt16.max : UInt16(1))
        tail.appendZIP(zip64 ? UInt16.max : UInt16(1))
        tail.appendZIP(zip64 ? UInt32.max : UInt32(directorySize))
        tail.appendZIP(zip64 ? UInt32.max : UInt32(directoryOffset))
        tail.appendZIP(UInt16(0))
        return tail
    }
}

private extension Data {
    mutating func appendZIP<Integer: FixedWidthInteger>(_ value: Integer) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }
}
