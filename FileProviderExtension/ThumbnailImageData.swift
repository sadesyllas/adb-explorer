import Foundation
import ImageIO
import UniformTypeIdentifiers
import zlib

/// Image I/O can fill missing scanlines and still report a complete image.
/// Check the original bytes before accepting a decoded image or trying another renderer.
enum ThumbnailImageData {
    static let maximumPixels = 120_000_000
    private static let blockSize = 32 * 1_024

    static func isComplete(_ source: CGImageSource, data: () -> Data?) -> Bool {
        let type = CGImageSourceGetType(source) as String?
        guard type == UTType.png.identifier || type == UTType.jpeg.identifier else { return true }
        guard !Task.isCancelled, let data = data() else { return false }
        return data.withUnsafeBytes { bytes in
            type == UTType.png.identifier ? completePNG(bytes) : completeJPEG(bytes)
        }
    }

    /// Validate the primary image, skipping length-delimited metadata that can
    /// contain its own JPEG. Sequential scans must reach their last block.
    private static func completeJPEG(_ bytes: UnsafeRawBufferPointer) -> Bool {
        guard bytes.count >= 4, bytes[0] == 0xff, bytes[1] == 0xd8 else { return false }
        var offset = 2
        var inScan = false
        var sawScan = false
        var sequential = ThumbnailJPEGScan()
        while offset < bytes.count, !Task.isCancelled {
            if inScan {
                let count = min(blockSize, bytes.count - offset)
                let start = bytes.baseAddress! + offset
                guard let marker = memchr(start, 0xff, count) else {
                    offset += count
                    continue
                }
                offset += start.distance(to: marker)
            }
            guard bytes[offset] == 0xff else { return false }
            offset += 1
            guard offset < bytes.count else { return false }
            let marker = bytes[offset]
            if marker == 0xff { continue }
            offset += 1
            if inScan && (marker == 0 || (0xd0...0xd7).contains(marker)) { continue }
            if marker == 0xd9 { return sawScan && sequential.allComponentsScanned }
            if marker == 0x01 { continue }
            guard marker != 0, marker != 0xd8, bytes.count - offset >= 2 else { return false }
            let length = Int(bytes[offset]) << 8 | Int(bytes[offset + 1])
            guard (2...(bytes.count - offset)).contains(length) else { return false }
            let segment = offset + 2..<offset + length
            offset += length
            switch marker {
            case 0xc0, 0xc1:
                guard sequential.beginFrame(bytes, segment: segment) else { return false }
            case 0xc2, 0xc3, 0xc5...0xc7, 0xc9...0xcb, 0xcd...0xcf:
                sequential.useOtherCodingMode()
            case 0xc4:
                guard sequential.defineTables(bytes, segment: segment) else { return false }
            case 0xdd:
                guard sequential.defineRestartInterval(bytes, segment: segment) else { return false }
            case 0xda:
                sawScan = true
                switch sequential.validate(bytes, segment: segment, offset: &offset) {
                case .complete: inScan = false
                case .structuralOnly: inScan = true
                case .invalid: return false
                }
                continue
            default:
                break
            }
            // DNL may occur within a scan. Other segments precede a later SOS.
            inScan = inScan && marker == 0xdc
        }
        return false
    }

    private static func completePNG(_ bytes: UnsafeRawBufferPointer) -> Bool {
        guard bytes.starts(with: [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]) else { return false }
        var inflater = z_stream()
        return withUnsafeMutablePointer(to: &inflater) { stream in
            guard inflateInit_(stream, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return false }
            defer { inflateEnd(stream) }
            return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: blockSize) { buffer in
                var layout: PNGLayout?
                var expectedBytes = 0
                var streamComplete = false
                var hasDefaultData = false
                var animationFrame = false
                var offset = 8
                while bytes.count - offset >= 12, !Task.isCancelled {
                    let length = number(in: bytes, at: offset)
                    guard length <= bytes.count - offset - 12 else { return false }
                    let start = offset + 8
                    let end = start + length
                    let name = String(decoding: bytes[offset + 4..<start], as: UTF8.self)
                    guard validCRC(bytes, range: offset + 4..<end) else { return false }
                    if offset == 8 && name != "IHDR" { return false }
                    switch name {
                    case "IHDR":
                        guard offset == 8, length == 13, let header = PNGLayout(bytes, at: start),
                              let count = header.scanlineBytes(width: header.width, height: header.height) else { return false }
                        layout = header
                        expectedBytes = count
                    case "fcTL":
                        guard length == 26, let layout else { return false }
                        let width = number(in: bytes, at: start + 4)
                        let height = number(in: bytes, at: start + 8)
                        if !hasDefaultData {
                            guard width == layout.width, height == layout.height else { return false }
                        } else {
                            guard streamComplete, let count = layout.scanlineBytes(width: width, height: height),
                                  inflateReset(stream) == Z_OK else { return false }
                            animationFrame = true
                            expectedBytes = count
                            streamComplete = false
                        }
                    case "IDAT", "fdAT":
                        let isDefault = name == "IDAT"
                        guard expectedBytes > 0, isDefault != animationFrame, isDefault || length >= 4 else { return false }
                        if isDefault { hasDefaultData = true }
                        let input = isDefault ? start : start + 4
                        if !streamComplete {
                            guard inflatePixels(bytes, range: input..<end, stream: stream, buffer: buffer,
                                                expectedBytes: expectedBytes, complete: &streamComplete) else { return false }
                        }
                    case "IEND":
                        return length == 0 && end + 4 == bytes.count && hasDefaultData && streamComplete
                    default:
                        break
                    }
                    offset = end + 4
                }
                return false
            }
        }
    }

    /// zlib verifies the compressed stream and its Adler checksum. Consume
    /// fixed-sized output blocks, dropping decoded bytes after counting them.
    private static func inflatePixels(_ bytes: UnsafeRawBufferPointer, range: Range<Int>,
                                      stream: UnsafeMutablePointer<z_stream>, buffer: UnsafeMutableBufferPointer<UInt8>,
                                      expectedBytes: Int, complete: inout Bool) -> Bool {
        guard !range.isEmpty else { return true }
        let start = bytes.bindMemory(to: UInt8.self).baseAddress! + range.lowerBound
        stream.pointee.next_in = UnsafeMutablePointer(mutating: start)
        stream.pointee.avail_in = uInt(range.count)
        repeat {
            guard !Task.isCancelled else { return false }
            stream.pointee.next_out = buffer.baseAddress
            stream.pointee.avail_out = uInt(buffer.count)
            let result = inflate(stream, Z_NO_FLUSH)
            guard stream.pointee.total_out <= expectedBytes else { return false }
            if result == Z_STREAM_END {
                complete = stream.pointee.total_out == expectedBytes
                return complete
            }
            if result == Z_BUF_ERROR && stream.pointee.avail_in == 0 { return true }
            guard result == Z_OK else { return false }
        } while stream.pointee.avail_in > 0 || stream.pointee.avail_out == 0
        return true
    }

    private static func validCRC(_ bytes: UnsafeRawBufferPointer, range: Range<Int>) -> Bool {
        var offset = range.lowerBound
        var checksum: uLong = 0
        while offset < range.upperBound {
            guard !Task.isCancelled else { return false }
            let count = min(blockSize, range.upperBound - offset)
            checksum = crc32(checksum, bytes.bindMemory(to: UInt8.self).baseAddress! + offset, uInt(count))
            offset += count
        }
        return checksum == number(in: bytes, at: range.upperBound)
    }

    private static func number(in bytes: UnsafeRawBufferPointer, at offset: Int) -> Int {
        Int(UInt32(bigEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self)))
    }

    private struct PNGLayout {
        let width: Int
        let height: Int
        let bitsPerPixel: Int
        let interlaced: Bool

        init?(_ bytes: UnsafeRawBufferPointer, at header: Int) {
            width = number(in: bytes, at: header)
            height = number(in: bytes, at: header + 4)
            let depth = Int(bytes[header + 8])
            let channels: Int
            switch bytes[header + 9] {
            case 0 where [1, 2, 4, 8, 16].contains(depth): channels = 1
            case 3 where [1, 2, 4, 8].contains(depth): channels = 1
            case 2 where depth == 8 || depth == 16: channels = 3
            case 4 where depth == 8 || depth == 16: channels = 2
            case 6 where depth == 8 || depth == 16: channels = 4
            default: return nil
            }
            guard width > 0, height > 0, height <= maximumPixels / width,
                  bytes[header + 10] == 0, bytes[header + 11] == 0, bytes[header + 12] <= 1 else { return nil }
            bitsPerPixel = depth * channels
            interlaced = bytes[header + 12] == 1
        }

        // Each nonempty pass has a leading filter byte on each padded row.
        private static let adam7 = [
            (0, 0, 8, 8), (4, 0, 8, 8), (0, 4, 4, 8), (2, 0, 4, 4),
            (0, 2, 2, 4), (1, 0, 2, 2), (0, 1, 1, 2)
        ]

        func scanlineBytes(width: Int, height: Int) -> Int? {
            guard (1...self.width).contains(width), (1...self.height).contains(height) else { return nil }
            var count = 0
            let passes = interlaced ? Self.adam7 : [(0, 0, 1, 1)]
            for (x, y, dx, dy) in passes where width > x && height > y {
                let columns = (width - x + dx - 1) / dx
                let rows = (height - y + dy - 1) / dy
                count += rows * (1 + (columns * bitsPerPixel + 7) / 8)
            }
            return count
        }
    }
}
