import AVFoundation
import ImageIO
import QuickLookThumbnailing
import UniformTypeIdentifiers

/// Renders a self-contained, staged original using macOS media support.
enum MediaThumbnail {
    struct Size: Sendable {
        let pixels: CGSize

        init?(_ requested: CGSize) {
            guard requested.width.isFinite, requested.height.isFinite,
                  requested.width >= 1, requested.height >= 1 else { return nil }
            let scale = min(1, 1_024 / max(requested.width, requested.height))
            pixels = CGSize(width: max(1, floor(requested.width * scale)),
                            height: max(1, floor(requested.height * scale)))
        }

        var longestEdge: Int { Int(max(pixels.width, pixels.height)) }
    }

    struct Frame {
        let image: CGImage
        let decoder: String
    }

    static func render(_ url: URL, size: Size) async throws -> Frame? {
        try Task.checkCancellation()
        if let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions) {
            guard ThumbnailImageData.isComplete(source, data: { try? Data(contentsOf: url, options: .mappedIfSafe) }) else {
                return nil
            }
            if let image = imageThumbnail(source, size: size) {
                return Frame(image: image, decoder: "ImageIO")
            }
        }

        try Task.checkCancellation()
        if let suffix = detectedSuffix(url), url.pathExtension.lowercased() != suffix {
            // Some system importers require a recognized container suffix.
            // The alias is a hard link within the private staging directory.
            let alias = url.appendingPathExtension(suffix)
            if (try? FileManager.default.linkItem(at: url, to: alias)) != nil {
                defer { try? FileManager.default.removeItem(at: alias) }
                return try await audiovisual(alias, previewURLs: [alias, url], size: size)
            }
        }
        return try await audiovisual(url, previewURLs: [url], size: size)
    }

    private static func audiovisual(_ url: URL, previewURLs: [URL], size: Size) async throws -> Frame? {
        try Task.checkCancellation()
        let type = UTType(filenameExtension: url.pathExtension)
        let asset = AVURLAsset(url: url, options: [
            AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue
        ])
        let video = try? await asset.loadTracks(withMediaType: .video)
        try Task.checkCancellation()
        if video?.isEmpty == false || (video == nil && type.map(isMovie) == true) {
            if video?.isEmpty == false, let image = try await videoThumbnail(asset, size: size) {
                return Frame(image: image, decoder: "AVFoundation-video")
            }
            return try await providerPreview(previewURLs, pictureTrack: true, size: size)
        }

        let audio = try? await asset.loadTracks(withMediaType: .audio).first
        try Task.checkCancellation()
        if audio != nil || type?.conforms(to: .audio) == true {
            if let image = try await artwork(asset, size: size) {
                return Frame(image: image, decoder: "AVFoundation-artwork")
            }
        }
        try Task.checkCancellation()
        if let data = AudioThumbnail.artwork(url), let image = artworkThumbnail(data, size: size) {
            return Frame(image: image, decoder: "CoreAudio-artwork")
        }
        if let image = try AudioThumbnail.waveform(url, size: size) {
            return Frame(image: image, decoder: "CoreAudio-waveform")
        }
        if let audio, let image = try await AudioThumbnail.waveform(asset, track: audio, size: size) {
            return Frame(image: image, decoder: "AVFoundation-waveform")
        }

        return try await providerPreview(previewURLs, pictureTrack: false, size: size)
    }

    private static func isMovie(_ type: UTType) -> Bool {
        type.conforms(to: .movie) || type.conforms(to: .video)
    }

    /// Ask compatible media providers only for content thumbnails. A known
    /// picture track keeps the request on the video path even if it cannot decode.
    private static func providerPreview(_ urls: [URL], pictureTrack: Bool, size: Size) async throws -> Frame? {
        for url in urls {
            try Task.checkCancellation()
            guard let type = UTType(filenameExtension: url.pathExtension) else { continue }
            let eligible = pictureTrack ? isMovie(type) : type.conforms(to: .image) || type.conforms(to: .audiovisualContent)
            if eligible, let image = try await quickLookThumbnail(url, type: type, size: size) {
                return Frame(image: image, decoder: "QuickLook")
            }
        }
        return nil
    }

    /// Content hints for importers and preview providers that require a suffix.
    private static func detectedSuffix(_ url: URL) -> String? {
        guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        guard let header = try? file.read(upToCount: 512), header.count >= 12 else { return nil }
        let kind = String(decoding: header[4..<8], as: UTF8.self)
        let brand = String(decoding: header[8..<12], as: UTF8.self)
        switch kind {
        case "ftyp":
            switch brand {
            case "qt  ": return "mov"
            case "M4A ", "M4B ": return "m4a"
            case "isom", "iso2", "iso4", "iso5", "iso6", "mp41", "mp42", "avc1", "M4V ", "MSNV": return "mp4"
            default:
                if brand.hasPrefix("3gp") { return "3gp" }
                if brand.hasPrefix("3g2") { return "3g2" }
            }
        case "moov", "mdat", "wide": return "mov"
        default: break
        }
        if header.starts(with: "RIFF".utf8), brand == "AVI " { return "avi" }
        if header.starts(with: [0x1a, 0x45, 0xdf, 0xa3]) {
            if header.range(of: Data("webm".utf8)) != nil { return "webm" }
            if header.range(of: Data("matroska".utf8)) != nil { return "mkv" }
        }
        if header.starts(with: [0, 0, 1, 0xba]) { return "mpg" }
        if header.count > 376, header[0] == 0x47, header[188] == 0x47, header[376] == 0x47 { return "ts" }
        let text = header.starts(with: [0xef, 0xbb, 0xbf]) ? header.dropFirst(3) : header[...]
        let first = text.first { ![0x09, 0x0a, 0x0d, 0x20].contains($0) }
        if first == nil || first == 0x3c || header.starts(with: [0, 0x3c]) ||
            header.starts(with: [0xff, 0xfe]) || header.starts(with: [0xfe, 0xff]) {
            let prefix = (try? file.read(upToCount: 64 * 1024 - header.count)) ?? Data()
            let parser = XMLParser(data: header + prefix)
            let root = XMLRoot()
            parser.shouldProcessNamespaces = true
            parser.shouldResolveExternalEntities = false
            parser.externalEntityResolvingPolicy = .never
            parser.delegate = root
            _ = parser.parse()
            if root.isSVG { return "svg" }
        }
        return nil
    }

    static func encode(_ frame: Frame, size: Size) -> Data? {
        guard let image = fitted(frame.image, size: size) else { return nil }
        let hasAlpha = hasAlpha(image)
        let type: UTType = hasAlpha ? .png : .jpeg
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else {
            return nil
        }
        let options = hasAlpha ? nil : [kCGImageDestinationLossyCompressionQuality: 0.80] as CFDictionary
        CGImageDestinationAddImage(destination, image, options)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    private static func hasAlpha(_ image: CGImage) -> Bool {
        switch image.alphaInfo {
        case .first, .last, .premultipliedFirst, .premultipliedLast, .alphaOnly: return true
        default: return false
        }
    }

    private static let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary

    private static func imageThumbnail(_ source: CGImageSource, size: Size) -> CGImage? {
        let count = CGImageSourceGetCount(source)
        guard count > 0 else { return nil }
        let primary = CGImageSourceGetPrimaryImageIndex(source)
        let type = CGImageSourceGetType(source).flatMap { UTType($0 as String) }
        let isAnimated = type == .gif || type == .png || type == .webP
        let representative = isAnimated ? min(count / 3, 12) : primary
        if let image = downsample(source, index: representative, size: size) { return image }
        guard representative != primary else { return nil }
        return downsample(source, index: primary, size: size)
    }

    private static func downsample(_ source: CGImageSource, index: Int, size: Size) -> CGImage? {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, sourceOptions) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? NSNumber,
              let height = properties[kCGImagePropertyPixelHeight] as? NSNumber,
              width.doubleValue > 0, height.doubleValue > 0,
              width.doubleValue * height.doubleValue <= Double(ThumbnailImageData.maximumPixels) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: size.longestEdge,
            kCGImageSourceShouldCacheImmediately: true
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary)
    }

    private static func fitted(_ image: CGImage, size: Size) -> CGImage? {
        let scale = min(size.pixels.width / CGFloat(image.width), size.pixels.height / CGFloat(image.height))
        guard scale < 1 else { return image }
        let width = max(1, Int(floor(CGFloat(image.width) * scale)))
        let height = max(1, Int(floor(CGFloat(image.height) * scale)))
        let alpha: CGImageAlphaInfo = hasAlpha(image) ? .premultipliedLast : .noneSkipLast
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: alpha.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    private static func videoThumbnail(_ asset: AVAsset, size: Size) async throws -> CGImage? {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = size.pixels
        generator.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 2)
        generator.requestedTimeToleranceAfter = generator.requestedTimeToleranceBefore
        let duration = (try? await asset.load(.duration))?.seconds ?? 0
        let time = duration.isFinite && duration > 0 ? CMTime(seconds: duration / 3, preferredTimescale: 600) : .zero
        if let image = try await videoFrame(generator, at: time) { return image }
        if time != .zero { return try await videoFrame(generator, at: .zero) }
        return nil
    }

    private static func videoFrame(_ generator: AVAssetImageGenerator, at time: CMTime) async throws -> CGImage? {
        try Task.checkCancellation()
        let image: CGImage? = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                generator.generateCGImageAsynchronously(for: time) { image, _, _ in
                    continuation.resume(returning: image)
                }
                if Task.isCancelled { generator.cancelAllCGImageGeneration() }
            }
        } onCancel: {
            generator.cancelAllCGImageGeneration()
        }
        try Task.checkCancellation()
        return image
    }

    private static func artwork(_ asset: AVAsset, size: Size) async throws -> CGImage? {
        let metadata = (try? await asset.load(.commonMetadata)) ?? []
        for candidate in AVMetadataItem.metadataItems(from: metadata, filteredByIdentifier: .commonIdentifierArtwork) {
            try Task.checkCancellation()
            if let data = try? await candidate.load(.dataValue), let image = artworkThumbnail(data, size: size) {
                return image
            }
        }
        return nil
    }

    private static func artworkThumbnail(_ data: Data, size: Size) -> CGImage? {
        guard data.count <= 16 * 1024 * 1024,
              let source = CGImageSourceCreateWithData(data as CFData, sourceOptions) else { return nil }
        guard ThumbnailImageData.isComplete(source, data: { data }) else { return nil }
        return imageThumbnail(source, size: size)
    }

    private static func quickLookThumbnail(_ url: URL, type: UTType, size: Size) async throws -> CGImage? {
        try Task.checkCancellation()
        let generator = QLThumbnailGenerator.shared
        let request = QLThumbnailGenerator.Request(fileAt: url, size: size.pixels, scale: 1, representationTypes: .thumbnail)
        request.contentType = type
        let image: CGImage? = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                generator.generateBestRepresentation(for: request) { thumbnail, _ in
                    continuation.resume(returning: thumbnail?.type == .thumbnail ? thumbnail?.cgImage : nil)
                }
                if Task.isCancelled { generator.cancel(request) }
            }
        } onCancel: {
            generator.cancel(request)
        }
        try Task.checkCancellation()
        return image
    }
}

private final class XMLRoot: NSObject, XMLParserDelegate {
    private(set) var isSVG = false

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String]) {
        isSVG = name == "svg" && (namespaceURI == "http://www.w3.org/2000/svg" || (namespaceURI ?? "").isEmpty)
        parser.abortParsing()
    }
}
