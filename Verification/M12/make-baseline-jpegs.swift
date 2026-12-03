import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let target = Int(CommandLine.arguments[2])!
let width = 2048
let height = 1536
let count = 320
try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
FileManager.default.createFile(atPath: root.appendingPathComponent(".nomedia").path, contents: Data())

func color(_ red: Double, _ green: Double, _ blue: Double) -> CGColor {
    CGColor(red: red, green: green, blue: blue, alpha: 1)
}

func writeScene(_ index: Int) {
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                            bytesPerRow: width * 4, space: space,
                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    var state = UInt32(index + 1) &* 2654435761
    func random() -> Double {
        state = 1664525 &* state &+ 1013904223
        return Double(state >> 8) / 16777216.0
    }
    let shade = random()
    let horizon = 380 + 340 * random()
    let skyStart = color(0.1 + 0.6 * shade, 0.22 + 0.55 * random(), 0.45 + 0.3 * random())
    let skyEnd = color(0.64 + 0.3 * random(), 0.52 + 0.42 * random(), 0.43 + 0.45 * random())
    let sky = CGGradient(colorsSpace: space, colors: [skyEnd, skyStart] as CFArray, locations: nil)!
    context.drawLinearGradient(sky, start: CGPoint(x: 0, y: horizon), end: CGPoint(x: 0, y: height),
                               options: [.drawsBeforeStartLocation])
    context.setFillColor(color(0.95, 0.85, 0.61))
    let sun = 70 + 140 * random()
    context.fillEllipse(in: CGRect(x: 180 + 1500 * random(), y: horizon + 200 + 360 * random(),
                                   width: sun, height: sun))
    for layer in 0..<4 {
        let base = horizon - Double(layer) * 140
        let green = 0.09 + 0.39 * random()
        context.setFillColor(color(0.05 + 0.4 * random(), green, 0.055 + 0.25 * random()))
        context.beginPath()
        context.move(to: CGPoint(x: 0, y: 0))
        for column in 0...32 {
            let x = Double(column * width) / 32.0
            context.addLine(to: CGPoint(x: x, y: base + (35 + Double(layer) * 26) * random()))
        }
        context.addLine(to: CGPoint(x: width, y: 0))
        context.closePath()
        context.fillPath()
    }
    if index == target {
        context.setFillColor(color(0.7, 0.81, 0.93))
        context.fill(CGRect(x: 0, y: 0, width: width, height: 170))
        context.setFillColor(color(0.96, 0.16, 0.12))
        context.fill(CGRect(x: 905, y: 170, width: 235, height: 790))
        context.setFillColor(color(1, 0.97, 0.83))
        for y in [290, 520, 750, 875] {
            context.fill(CGRect(x: 905, y: y, width: 235, height: 110))
        }
        context.setFillColor(color(0.79, 0.12, 0.08))
        context.beginPath()
        context.move(to: CGPoint(x: 835, y: 960))
        context.addLine(to: CGPoint(x: 1210, y: 960))
        context.addLine(to: CGPoint(x: 1020, y: 1120))
        context.closePath()
        context.fillPath()
    }
    let pixels = context.data!.assumingMemoryBound(to: UInt8.self)
    for pixel in 0..<(width * height) {
        state ^= state << 13
        state ^= state >> 17
        state ^= state << 5
        let variation = Int(state & 127) - 64
        let offset = pixel * 4
        for channel in 0..<3 {
            pixels[offset + channel] = UInt8(clamping: Int(pixels[offset + channel]) + variation)
        }
    }
    let filename = String(format: "IMG_%04d.jpg", index + 3001)
    let url = root.appendingPathComponent(filename)
    let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
    let properties = [kCGImageDestinationLossyCompressionQuality: 0.89] as CFDictionary
    CGImageDestinationAddImage(destination, context.makeImage()!, properties)
    precondition(CGImageDestinationFinalize(destination))
}

for index in 0..<count { writeScene(index) }
