import AVFoundation

enum AudioThumbnail {
    // Limit sample decoding independently of the size and duration of the original.
    private static let sampleSeconds = 12.0

    static func artwork(_ url: URL) -> Data? {
        var file: AudioFileID?
        guard AudioFileOpenURL(url as CFURL, .readPermission, 0, &file) == noErr, let file else { return nil }
        defer { AudioFileClose(file) }
        var value: Unmanaged<CFData>?
        var size = UInt32(MemoryLayout.size(ofValue: value))
        let status = AudioFileGetProperty(file, kAudioFilePropertyAlbumArtwork, &size, &value)
        let data = value?.takeRetainedValue()
        return status == noErr ? data as Data? : nil
    }

    static func waveform(_ url: URL, size: MediaThumbnail.Size) throws -> CGImage? {
        guard let file = try? AVAudioFile(forReading: url), file.length > 0 else { return nil }
        let format = file.processingFormat
        guard format.sampleRate.isFinite, (1...384_000).contains(format.sampleRate), format.channelCount <= 32,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_096),
              let channels = buffer.floatChannelData else { return nil }
        let frameLimit = Int(min(file.length, AVAudioFramePosition(format.sampleRate * sampleSeconds)))
        var waveform = Waveform(size: size, frames: frameLimit)
        while waveform.remainingFrames > 0 {
            try Task.checkCancellation()
            do {
                try file.read(into: buffer, frameCount: min(buffer.frameCapacity, AVAudioFrameCount(waveform.remainingFrames)))
            } catch {
                return nil
            }
            guard buffer.frameLength > 0 else { break }
            for frame in 0..<Int(buffer.frameLength) {
                let peak = (0..<Int(format.channelCount)).reduce(Float(0)) { max($0, abs(channels[$1][frame])) }
                waveform.append(peak)
            }
        }
        return waveform.image()
    }

    static func waveform(_ asset: AVAsset, track: AVAssetTrack, size: MediaThumbnail.Size) async throws -> CGImage? {
        guard let range = try? await track.load(.timeRange), range.duration.seconds.isFinite,
              range.duration.seconds > 0, let reader = try? AVAssetReader(asset: asset) else { return nil }
        let seconds = min(sampleSeconds, range.duration.seconds)
        let rate = 11_025
        reader.timeRange = CMTimeRange(start: range.start, duration: CMTime(seconds: seconds, preferredTimescale: 600))
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false,
            AVSampleRateKey: rate,
            AVNumberOfChannelsKey: 1
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        var waveform = Waveform(size: size, frames: max(1, Int(seconds * Double(rate))))
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            guard reader.startReading() else { return nil }
            defer { reader.cancelReading() }
            while waveform.remainingFrames > 0, let sample = output.copyNextSampleBuffer() {
                try Task.checkCancellation()
                guard let block = CMSampleBufferGetDataBuffer(sample) else { return nil }
                let count = min(waveform.remainingFrames, CMSampleBufferGetNumSamples(sample))
                var samples = [Float](repeating: 0, count: count)
                let status = samples.withUnsafeMutableBytes { bytes in
                    guard let base = bytes.baseAddress else { return noErr }
                    return CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: bytes.count, destination: base)
                }
                guard status == noErr else { return nil }
                for sample in samples { waveform.append(sample) }
            }
            try Task.checkCancellation()
            return reader.status == .failed ? nil : waveform.image()
        } onCancel: {
            reader.cancelReading()
        }
    }

    private struct Waveform {
        let size: MediaThumbnail.Size
        let frameLimit: Int
        private var position = 0
        private var peaks: [Float]

        init(size: MediaThumbnail.Size, frames: Int) {
            self.size = size
            frameLimit = frames
            peaks = [Float](repeating: 0, count: max(1, min(Int(size.pixels.width) / 3, frames)))
        }

        var remainingFrames: Int { frameLimit - position }

        mutating func append(_ value: Float) {
            let bin = position * peaks.count / frameLimit
            if value.isFinite { peaks[bin] = max(peaks[bin], min(1, abs(value))) }
            position += 1
        }

        func image() -> CGImage? {
            guard position > 0 else { return nil }
            let width = Int(size.pixels.width)
            let height = max(1, min(Int(size.pixels.height), width / 2))
            guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
            context.setFillColor(red: 0.05, green: 0.10, blue: 0.18, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.setFillColor(red: 0.29, green: 0.85, blue: 0.84, alpha: 1)
            let middle = CGFloat(height) / 2
            let step = CGFloat(width) / CGFloat(peaks.count)
            for (index, peak) in peaks.enumerated() {
                let amplitude = max(0.5, CGFloat(peak) * middle * 0.9)
                context.fill(CGRect(x: CGFloat(index) * step + step * 0.12, y: middle - amplitude,
                                    width: step * 0.76, height: 2 * amplitude))
            }
            return context.makeImage()
        }
    }
}
