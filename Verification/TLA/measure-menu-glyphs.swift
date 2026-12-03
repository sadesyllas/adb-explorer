import AppKit

// The signed M18 fixture captures the same light 350 × 217 pixel menu twice.
// SwiftUI places the six row controls and two reference glyphs in these cells.
private let columns = [253, 285, 317]
private let rows = [91, 120]

private struct Ink {
    var mask: [Bool]
    var x: ClosedRange<Int>
    var y: ClosedRange<Int>

    var width: Int { x.count }
    var height: Int { y.count }
}

private func measure(_ image: NSBitmapImageRep, aroundX centerX: Int, y centerY: Int) -> Ink {
    var xs: [Int] = []
    var ys: [Int] = []
    var mask: [Bool] = []
    var channels = [Int](repeating: 0, count: image.samplesPerPixel)
    for y in (centerY - 8)...(centerY + 8) {
        for x in (centerX - 8)...(centerX + 8) {
            image.getPixel(&channels, atX: x, y: y)
            let isInk = channels.prefix(3).contains { $0 < 160 }
            mask.append(isInk)
            if isInk {
                xs.append(x)
                ys.append(y)
            }
        }
    }
    guard let minX = xs.min(), let maxX = xs.max(), let minY = ys.min(), let maxY = ys.max() else {
        preconditionFailure("Missing glyph at \(centerX), \(centerY)")
    }
    return Ink(mask: mask, x: minX...maxX, y: minY...maxY)
}

private func readCapture(_ path: String, expectedRowSpan: Int) throws -> [[Ink]] {
    let data = try Data(contentsOf: URL(fileURLWithPath: path))
    guard let image = NSBitmapImageRep(data: data), image.pixelsWide == 350, image.pixelsHigh == 217,
          image.bitsPerSample == 8, image.samplesPerPixel >= 3 else {
        preconditionFailure("Expected a 350 × 217 RGB M18 capture")
    }
    let rowGlyphs = rows.map { y in columns.map { measure(image, aroundX: $0, y: y) } }
    precondition(rowGlyphs.joined().allSatisfy { $0.width == expectedRowSpan && $0.height == expectedRowSpan })
    let gaps = rowGlyphs.flatMap { row in zip(row, row.dropFirst()).map { $1.x.lowerBound - $0.x.upperBound - 1 } }
    precondition(gaps.allSatisfy { $0 >= 19 })
    let folder = measure(image, aroundX: 293, y: 161)
    let refresh = measure(image, aroundX: 325, y: 161)
    precondition(folder.width == 13 && folder.height == 10)
    precondition(refresh.width == 10 && refresh.height == 12)
    print("\(URL(fileURLWithPath: path).lastPathComponent): rows \(expectedRowSpan)×\(expectedRowSpan), "
        + "folder 13×10, refresh 10×12, minimum row gap \(gaps.min()!) px")
    return rowGlyphs
}

let arguments = Array(CommandLine.arguments.dropFirst())
precondition(arguments.count == 2 || arguments.count == 3, "Usage: swift measure-menu-glyphs.swift AFTER SWITCHED [BEFORE]")
if arguments.count == 3 { _ = try readCapture(arguments[2], expectedRowSpan: 12) }
private let after = try readCapture(arguments[0], expectedRowSpan: 13)
private let switched = try readCapture(arguments[1], expectedRowSpan: 13)
for control in 0..<2 {
    precondition(after[0][control].mask != after[1][control].mask)
    precondition(after[0][control].mask == switched[1][control].mask)
    precondition(after[1][control].mask == switched[0][control].mask)
}
print("Selection and restart raster states swapped between the two rows.")
