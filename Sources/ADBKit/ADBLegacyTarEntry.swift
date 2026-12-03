import Foundation

/// A trusted regular-member header for the verified Android legacy extractor.
/// The staged data is streamed between these records with a length ceiling.
struct ADBLegacyTarEntry {
    private static let blockSize = 512
    // The audited legacy Android tar reader decodes the size into a signed int.
    static let maximumSize = UInt64(Int32.max)
    let emitHeader: String
    let emitContents: String
    let emitFooter: String

    init(name: Data, size: UInt64) throws {
        guard (1...255).contains(name.count), size <= Self.maximumSize else {
            throw ADBFileError.unsupportedImport
        }
        let needsLongName = name.count > 100 || name.contains { $0 >= 128 }
        var commands: [String] = []
        if needsLongName {
            // The legacy extractor consumes the GNU long name before handling
            // the following entry. The legacy checksum also assumes ASCII
            // header bytes, so put non-ASCII names in this data record.
            commands += Self.emit(Self.record(name: Data("././@LongLink".utf8), size: UInt64(name.count + 1), type: 76))
            // Legacy tar reads the long name (including the NUL) in a
            // single read. Emit it in one small buffered write.
            commands.append(#"printf '%s\000' "$payload""#)
            commands.append(Self.emitZeroes(Self.blockSize - name.count - 1))
        }
        let shortName = needsLongName ? Data("entry".utf8) : name
        let record = Self.record(name: shortName, size: size, type: 48)
        if needsLongName {
            commands += Self.emit(record)
        } else {
            commands.append(#"printf '%s' "$payload""#)
            commands += Self.emit(Data(record.dropFirst(shortName.count)))
        }
        emitHeader = commands.joined(separator: " &&\n    ")
        let chunk = 65_536
        let (blocks, tail) = Int(size).quotientAndRemainder(dividingBy: chunk)
        var body: [String] = []
        if blocks > 0 { body.append("dd bs=\(chunk) count=\(blocks) <&3 2>/dev/null") }
        if tail > 0 { body.append("dd bs=\(tail) count=1 <&3 2>/dev/null") }
        emitContents = body.isEmpty ? ":" : body.joined(separator: " &&\n    ")
        emitFooter = Self.emitZeroes(Self.padding(size) + Self.blockSize * 2)
    }

    // Keep the command small enough for old ADB shell services, where even
    // a single block of octal printf escapes would take over two kilobytes.
    private static func emit(_ bytes: Data) -> [String] {
        var commands: [String] = []
        var literal = ""
        var zeroes = 0
        func flushZeroes() {
            if zeroes >= 12 {
                if !literal.isEmpty { commands.append("printf '\(literal)'"); literal = "" }
                commands.append(emitZeroes(zeroes))
            } else {
                literal += String(repeating: "\\000", count: zeroes)
            }
            zeroes = 0
        }
        for byte in bytes {
            if byte == 0 {
                zeroes += 1
            } else {
                flushZeroes()
                literal += String(format: "%c", byte)
            }
        }
        flushZeroes()
        if !literal.isEmpty { commands.append("printf '\(literal)'") }
        return commands
    }

    // The stock Android 6 head applet takes a line count only.
    private static func emitZeroes(_ count: Int) -> String { "dd if=/dev/zero bs=\(count) count=1 2>/dev/null" }

    private static func padding(_ size: UInt64) -> Int {
        let block = UInt64(blockSize)
        return Int((block - size % block) % block)
    }

    private static func record(name: Data, size: UInt64, type: UInt8) -> Data {
        var record = Data(count: blockSize)
        record.replaceSubrange(0..<name.count, with: name)
        record.replaceSubrange(100..<108, with: octal(0o644, width: 8))
        record.replaceSubrange(108..<116, with: octal(0, width: 8))
        record.replaceSubrange(116..<124, with: octal(0, width: 8))
        record.replaceSubrange(124..<136, with: octal(size, width: 12))
        record.replaceSubrange(136..<148, with: octal(0, width: 12))
        record.replaceSubrange(148..<156, with: Data(repeating: 32, count: 8))
        record[156] = type
        record.replaceSubrange(257..<265, with: Data([117, 115, 116, 97, 114, 0, 48, 48])) // ustar and version 00
        let checksum = record.reduce(UInt64(0)) { $0 + UInt64($1) }
        record.replaceSubrange(148..<155, with: octal(checksum, width: 7))
        return record
    }

    private static func octal(_ number: UInt64, width: Int) -> Data {
        let digits = Data(String(number, radix: 8).utf8)
        return Data(repeating: 48, count: width - digits.count - 1) + digits + Data([0])
    }
}
