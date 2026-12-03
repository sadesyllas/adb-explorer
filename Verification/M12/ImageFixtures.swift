import Foundation
import ImageIO
import UniformTypeIdentifiers
import zlib

enum M12ImageFixtures {
    static func solidImage(red: CGFloat, green: CGFloat, blue: CGFloat, type: UTType = .png,
                           width: Int = 64, height: Int = 32) throws -> Data {
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw CocoaError(.fileWriteUnknown)
        }
        context.setFillColor(red: red, green: green, blue: blue, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let data = NSMutableData()
        guard let image = context.makeImage(),
              let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
        return data as Data
    }

    /// Keep the reviewed half-file cut and the original end-of-image marker.
    static func missingJPEGScan(_ original: Data) throws -> Data {
        let marker = original.suffix(2)
        guard marker.elementsEqual([0xff, 0xd9]) else { throw CocoaError(.fileReadCorruptFile) }
        return original.prefix(original.count / 2) + marker
    }

    /// Shorten the fixture’s IDAT, update its length and CRC, and keep the following chunks.
    static func incompletePixelStream(_ original: Data) throws -> Data {
        var offset = 8
        while original.count - offset >= 12 {
            let count = original[offset..<offset + 4].reduce(0) { ($0 << 8) | Int($1) }
            guard count <= original.count - offset - 12 else { break }
            let name = offset + 4
            if original[name..<name + 4].elementsEqual("IDAT".utf8), count >= 4 {
                let half = count / 2
                let payload = original[name..<name + 4 + half]
                var length = UInt32(half).bigEndian
                var checksum = payload.withUnsafeBytes {
                    UInt32(crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, uInt($0.count))).bigEndian
                }
                var changed = Data(original.prefix(offset))
                withUnsafeBytes(of: &length) { changed.append(contentsOf: $0) }
                changed.append(payload)
                withUnsafeBytes(of: &checksum) { changed.append(contentsOf: $0) }
                changed.append(original.suffix(from: offset + 12 + count))
                return changed
            }
            offset += 12 + count
        }
        throw CocoaError(.fileReadCorruptFile)
    }
}
