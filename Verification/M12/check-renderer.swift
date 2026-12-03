import Foundation
import ImageIO

@main
struct CheckRenderer {
    static func main() async throws {
        let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let movie = URL(fileURLWithPath: CommandLine.arguments[2])
        let size = MediaThumbnail.Size(CGSize(width: 128, height: 72))!
        let observing = ProcessInfo.processInfo.environment["ADB_PRINT_MEDIA_SUPPORT"] == "1"
        let cases: [(String, String?)] = [
            ("0001.png", "ImageIO"),
            ("0002.gif", "ImageIO"),
            ("0003.png", "ImageIO"),
            ("0004.mp4", "AVFoundation-video"),
            ("0005.mov", "AVFoundation-video"),
            ("0006.mp3", "AVFoundation-artwork"),
            ("0007.m4a", "CoreAudio-waveform"),
            ("0008.flac", "CoreAudio-waveform"),
            ("0009.wav", "CoreAudio-waveform"),
            ("0010.jpg", nil),
            ("0011.mkv", nil),
            ("0012.ogg", "CoreAudio-waveform"),
            ("0013.unknownmedia", "ImageIO"),
            ("0014.unknownmedia", "AVFoundation-video"),
            ("0015.unknownmedia", "CoreAudio-waveform"),
            ("0016.txt", nil),
            ("0017.mp3", "CoreAudio-waveform"),
            ("IMG_3282.jpg", "ImageIO")
        ]
        for (name, expected) in cases {
            let frame = try await MediaThumbnail.render(directory.appendingPathComponent(name), size: size)
            let data = frame.flatMap { MediaThumbnail.encode($0, size: size) }
            let image = data.flatMap { CGImageSourceCreateWithData($0 as CFData, nil) }
                .flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
            let dimensions = image.map { "\($0.width)x\($0.height)" } ?? "none"
            print("\(name) \(frame?.decoder ?? "fallback") \(dimensions) \(data?.count ?? 0)")
            if observing { continue }
            precondition(frame?.decoder == expected, "Unexpected decoder for \(name)")
            if expected != nil {
                precondition(image.map { $0.width <= 128 && $0.height <= 72 } == true, "Incorrect dimensions for \(name)")
            }
        }
        try await checkRendererRegressions(directory: directory, movie: movie, size: size,
                                           observing: observing)
        for control in CommandLine.arguments.dropFirst(3) {
            let url = URL(fileURLWithPath: control)
            let frame = try await MediaThumbnail.render(url, size: size)
            precondition(frame?.decoder == "ImageIO", "Expected an intact image: \(url.lastPathComponent)")
            print("\(url.lastPathComponent) ImageIO (intact control)")
        }
        let url = directory.appendingPathComponent("0001.png")
        let task = Task {
            try await Task.sleep(for: .seconds(20))
            return try await MediaThumbnail.render(url, size: size)
        }
        task.cancel()
        do {
            _ = try await task.value
            preconditionFailure("Cancelled task returned a thumbnail")
        } catch is CancellationError {}
    }

    private static func checkRendererRegressions(directory fixture: URL, movie: URL, size: MediaThumbnail.Size,
                                                 observing: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("sample.svg")
        let unknown = directory.appendingPathComponent("same.unknownmedia")
        let text = directory.appendingPathComponent("text.unknownmedia")
        let svg = """
            <svg xmlns="http://www.w3.org/2000/svg" width="160" height="120" viewBox="0 0 160 120">
              <rect width="160" height="120" fill="#21314d"/>
              <circle cx="80" cy="60" r="44" fill="#f3bf4b"/>
            </svg>
            """
        let svgBytes = Data(svg.utf8)
        try svgBytes.write(to: url, options: .withoutOverwriting)
        try svgBytes.write(to: unknown, options: .withoutOverwriting)
        try Data("<other>plain XML</other>".utf8).write(to: text, options: .withoutOverwriting)
        let frame = try await MediaThumbnail.render(url, size: size)
        let equivalent = try await MediaThumbnail.render(unknown, size: size)
        let nonMedia = try await MediaThumbnail.render(text, size: size)
        print("sample.svg \(frame?.decoder ?? "fallback")")
        print("same.unknownmedia \(equivalent?.decoder ?? "fallback")")
        print("text.unknownmedia \(nonMedia?.decoder ?? "fallback")")
        if !observing {
            precondition(frame?.decoder == "QuickLook", "Expected a Quick Look content thumbnail for the SVG")
            precondition(equivalent?.decoder == "QuickLook", "Identical SVG bytes need the same content thumbnail")
            precondition(frame.flatMap { MediaThumbnail.encode($0, size: size) } ==
                         equivalent.flatMap { MediaThumbnail.encode($0, size: size) }, "SVG preview changed with its suffix")
            precondition(nonMedia == nil, "Non-media XML produced a thumbnail")
        }
        precondition(!FileManager.default.fileExists(atPath: unknown.appendingPathExtension("svg").path))

        let picture = try await MediaThumbnail.render(movie, size: size)
        print("FFV1 plus PCM MOV \(picture?.decoder ?? "fallback")")
        if !observing {
            precondition(picture == nil || picture?.decoder == "AVFoundation-video" || picture?.decoder == "QuickLook",
                         "The movie's soundtrack supplied a thumbnail")
        }

        let source = fixture.appendingPathComponent("0001.png")
        let original = try Data(contentsOf: source)
        let partial = directory.appendingPathComponent("incomplete.png")
        let unrelatedSuffix = directory.appendingPathComponent("incomplete.unknownmedia")
        try original.prefix(original.count / 2).write(to: partial, options: .withoutOverwriting)
        try FileManager.default.copyItem(at: partial, to: unrelatedSuffix)
        let black = directory.appendingPathComponent("black.png")
        try M12ImageFixtures.solidImage(red: 0, green: 0, blue: 0).write(to: black, options: .withoutOverwriting)
        let blackJPEG = directory.appendingPathComponent("black.jpg")
        try M12ImageFixtures.solidImage(red: 0, green: 0, blue: 0, type: .jpeg)
            .write(to: blackJPEG, options: .withoutOverwriting)
        let shortStream = directory.appendingPathComponent("partial-pixels.png")
        try M12ImageFixtures.incompletePixelStream(original).write(to: shortStream, options: .withoutOverwriting)
        let lighthouse = try Data(contentsOf: fixture.appendingPathComponent("IMG_3282.jpg"))
        let shortScan = directory.appendingPathComponent("partial-scan.unknownmedia")
        try lighthouse.prefix(lighthouse.count / 2).write(to: shortScan, options: .withoutOverwriting)
        for sample in [source, partial, unrelatedSuffix, shortStream, shortScan, black, blackJPEG] {
            let image = try await MediaThumbnail.render(sample, size: size)
            print("\(sample.lastPathComponent) \(image?.decoder ?? "fallback")")
            if [source, black, blackJPEG].contains(sample) {
                precondition(image?.decoder == "ImageIO", "An intact image did not render")
                precondition(image.flatMap { MediaThumbnail.encode($0, size: size) } != nil)
            } else {
                precondition(image == nil, "Incomplete image produced a thumbnail")
            }
        }
        let missingScan = try M12ImageFixtures.missingJPEGScan(lighthouse)
        let damaged: URL
        if let retainedPath = ProcessInfo.processInfo.environment["ADB_M12_DAMAGED_JPEG"] {
            damaged = URL(fileURLWithPath: retainedPath)
            let retained = try Data(contentsOf: damaged)
            precondition(retained == missingScan, "Retained acceptance fixture differs from the reviewed cut")
        } else {
            damaged = directory.appendingPathComponent("damaged-lighthouse.jpg")
            try missingScan.write(to: damaged, options: .withoutOverwriting)
        }
        let jpegSize = MediaThumbnail.Size(CGSize(width: 128, height: 96))!
        let frameFromDamaged = try await MediaThumbnail.render(damaged, size: jpegSize)
        precondition(frameFromDamaged == nil, "Incomplete sequential scan with an EOI returned pixels")
        print("\(damaged.lastPathComponent) fallback (missing scan with intact EOI)")
    }
}
