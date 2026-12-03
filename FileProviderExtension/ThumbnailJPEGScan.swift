/// Checks the entropy-coded block count in dimensioned sequential Huffman
/// scans. Image I/O still owns pixel decoding and other JPEG coding modes.
struct ThumbnailJPEGScan {
    enum Validation {
        case complete, structuralOnly, invalid
    }

    private struct Component {
        let horizontal: Int
        let vertical: Int
    }

    private struct Frame {
        let width: Int
        let height: Int
        let components: [UInt8: Component]
        let maxHorizontal: Int
        let maxVertical: Int
    }

    private var frame: Frame?
    private var scanned: Set<UInt8> = []
    private var tables: [UInt8: HuffmanTable] = [:]
    private var restartInterval = 0

    var allComponentsScanned: Bool {
        guard let frame else { return true }
        return scanned.count == frame.components.count
    }

    mutating func beginFrame(_ bytes: UnsafeRawBufferPointer, segment: Range<Int>) -> Bool {
        let start = segment.lowerBound
        guard segment.count >= 6 else { return false }
        let height = word(bytes, at: start + 1)
        let width = word(bytes, at: start + 3)
        let count = Int(bytes[start + 5])
        guard width > 0, height <= ThumbnailImageData.maximumPixels / width,
              count > 0, segment.count == 6 + 3 * count else { return false }
        var components: [UInt8: Component] = [:]
        for offset in stride(from: start + 6, to: segment.upperBound, by: 3) {
            let sampling = bytes[offset + 1]
            let horizontal = Int(sampling >> 4)
            let vertical = Int(sampling & 15)
            guard (1...4).contains(horizontal), (1...4).contains(vertical), components[bytes[offset]] == nil else {
                return false
            }
            components[bytes[offset]] = Component(horizontal: horizontal, vertical: vertical)
        }
        frame = Frame(width: width, height: height, components: components,
                      maxHorizontal: components.values.map(\.horizontal).max() ?? 1,
                      maxVertical: components.values.map(\.vertical).max() ?? 1)
        scanned.removeAll()
        return true
    }

    mutating func useOtherCodingMode() {
        frame = nil
        scanned.removeAll()
    }

    mutating func defineTables(_ bytes: UnsafeRawBufferPointer, segment: Range<Int>) -> Bool {
        var offset = segment.lowerBound
        while segment.upperBound - offset >= 17, !Task.isCancelled {
            let id = bytes[offset]
            let counts = bytes[offset + 1..<offset + 17]
            let count = counts.reduce(0) { $0 + Int($1) }
            let start = offset + 17
            guard id >> 4 <= 1, (id & 15) <= 3, (1...256).contains(count),
                  count <= segment.upperBound - start,
                  let table = HuffmanTable(counts: counts, symbols: bytes[start..<start + count]) else { return false }
            tables[id] = table
            offset = start + count
        }
        return offset == segment.upperBound
    }

    mutating func defineRestartInterval(_ bytes: UnsafeRawBufferPointer, segment: Range<Int>) -> Bool {
        guard segment.count == 2 else { return false }
        restartInterval = word(bytes, at: segment.lowerBound)
        return true
    }

    mutating func validate(_ bytes: UnsafeRawBufferPointer, segment: Range<Int>, offset: inout Int) -> Validation {
        guard let frame else { return .structuralOnly }
        let start = segment.lowerBound
        guard segment.count >= 6 else { return .invalid }
        let count = Int(bytes[start])
        guard (1...4).contains(count), segment.count == 4 + 2 * count,
              bytes.suffix(from: segment.upperBound - 3).prefix(3).elementsEqual([0, 63, 0]) else { return .invalid }
        var blockGroups: [(count: Int, dc: HuffmanTable, ac: HuffmanTable)] = []
        var columns = frame.width
        var rows = frame.height
        for position in stride(from: start + 1, to: segment.upperBound - 3, by: 2) {
            let id = bytes[position]
            guard let component = frame.components[id], scanned.insert(id).inserted else { return .invalid }
            if count == 1 {
                columns *= component.horizontal
                rows *= component.vertical
            }
            let selector = bytes[position + 1]
            guard let dc = tables[selector >> 4], let ac = tables[0x10 | (selector & 15)] else { continue }
            let blocks = count == 1 ? 1 : component.horizontal * component.vertical
            blockGroups.append((blocks, dc, ac))
        }

        // A DNL frame declares its height later. Abbreviated streams may also
        // rely on external tables. Keep their existing marker-only validation.
        guard rows > 0, blockGroups.count == count else { return .structuralOnly }
        let widthUnit = 8 * frame.maxHorizontal
        let heightUnit = 8 * frame.maxVertical
        let units = ((columns + widthUnit - 1) / widthUnit) * ((rows + heightUnit - 1) / heightUnit)
        var reader = EntropyReader(bytes: bytes, offset: offset)
        var restart = 0
        for unit in 0..<units {
            if unit & 255 == 0, Task.isCancelled { return .invalid }
            if restartInterval > 0, unit > 0, unit % restartInterval == 0 {
                guard reader.consumeRestart(restart) else { return .invalid }
                restart = (restart + 1) & 7
            }
            for group in blockGroups {
                for _ in 0..<group.count {
                    guard Self.skipBlock(&reader, dc: group.dc, ac: group.ac) else { return .invalid }
                }
            }
        }
        guard reader.isAtMarker else { return .invalid }
        offset = reader.offset
        return .complete
    }

    private static func skipBlock(_ reader: inout EntropyReader, dc: HuffmanTable, ac: HuffmanTable) -> Bool {
        guard let dcBits = dc.read(&reader), dcBits <= 15, reader.consume(dcBits) else { return false }
        var coefficient = 1
        while coefficient < 64 {
            guard let symbol = ac.read(&reader) else { return false }
            if symbol == 0 { return true }
            if symbol == 0xf0 {
                coefficient += 16
                continue
            }
            let bits = symbol & 15
            coefficient += symbol >> 4
            guard coefficient < 64, bits > 0, reader.consume(bits) else { return false }
            coefficient += 1
        }
        return coefficient == 64
    }

    private func word(_ bytes: UnsafeRawBufferPointer, at offset: Int) -> Int {
        (Int(bytes[offset]) << 8) | Int(bytes[offset + 1])
    }

    private struct HuffmanTable {
        private let symbols: [UInt8]
        private let lookup: [UInt16]
        private let startCodes: [Int]
        private let endCodes: [Int]
        private let firstValues: [Int]

        init?(counts: UnsafeRawBufferPointer.SubSequence, symbols: UnsafeRawBufferPointer.SubSequence) {
            self.symbols = Array(symbols)
            var lookup = [UInt16](repeating: 0, count: 256)
            var startCodes: [Int] = []
            var endCodes: [Int] = []
            var firstValues: [Int] = []
            var code = 0
            var value = 0
            for (index, count) in counts.enumerated() {
                let length = index + 1
                let end = code + Int(count)
                // JPEG leaves the all-ones word available for padding.
                guard end < 1 << length else { return nil }
                startCodes.append(code)
                endCodes.append(end)
                firstValues.append(value)
                if length <= 8 {
                    for word in code..<end {
                        let shift = 8 - length
                        let entry = UInt16(length << 8) | UInt16(self.symbols[value + word - code])
                        for prefix in (word << shift)..<((word + 1) << shift) { lookup[prefix] = entry }
                    }
                }
                code = end << 1
                value += Int(count)
            }
            self.lookup = lookup
            self.startCodes = startCodes
            self.endCodes = endCodes
            self.firstValues = firstValues
        }

        func read(_ reader: inout EntropyReader) -> Int? {
            if let prefix = reader.peek(8) {
                let entry = Int(lookup[prefix])
                if entry != 0, reader.consume(entry >> 8) { return entry & 255 }
            }
            var code = 0
            for index in startCodes.indices {
                guard let bit = reader.peek(1), reader.consume(1) else { return nil }
                code = (code << 1) | bit
                if code >= startCodes[index], code < endCodes[index] {
                    return Int(symbols[firstValues[index] + code - startCodes[index]])
                }
            }
            return nil
        }
    }

    private struct EntropyReader {
        let bytes: UnsafeRawBufferPointer
        var offset: Int
        private var value: UInt32 = 0
        private var bits = 0

        init(bytes: UnsafeRawBufferPointer, offset: Int) {
            self.bytes = bytes
            self.offset = offset
        }

        private mutating func fill(_ count: Int) -> Bool {
            while bits < count, offset < bytes.count {
                let byte = bytes[offset]
                if byte == 0xff {
                    guard offset + 1 < bytes.count, bytes[offset + 1] == 0 else { break }
                    offset += 1
                }
                offset += 1
                value = (value << 8) | UInt32(byte)
                bits += 8
            }
            return bits >= count
        }

        mutating func peek(_ count: Int) -> Int? {
            guard fill(count) else { return nil }
            return Int((value >> (bits - count)) & ((1 << count) - 1))
        }

        mutating func consume(_ count: Int) -> Bool {
            guard fill(count) else { return false }
            bits -= count
            return true
        }

        var isAtMarker: Bool {
            guard bits < 8, offset + 1 < bytes.count, bytes[offset] == 0xff, bytes[offset + 1] != 0 else { return false }
            let mask = (UInt32(1) << bits) - 1
            return value & mask == mask
        }

        mutating func consumeRestart(_ restart: Int) -> Bool {
            guard isAtMarker else { return false }
            while offset < bytes.count, bytes[offset] == 0xff { offset += 1 }
            guard offset < bytes.count, bytes[offset] == 0xd0 + UInt8(restart) else { return false }
            offset += 1
            bits = 0
            return true
        }
    }
}
