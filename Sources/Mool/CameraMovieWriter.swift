@preconcurrency import AVFoundation
import CoreImage

/// Encodes processed camera frames at the selected resolution and FPS, independently of AppKit.
/// All append/state operations are serialized by the lock. Finalization starts
/// only after append operations have been disabled under the same lock.
final class CameraMovieWriter: @unchecked Sendable {
    enum Failure: LocalizedError {
        case setup, noFrames, write, invalidFrame
        var errorDescription: String? {
            switch self {
            case .setup: "Could not set up the camera recording with the selected resolution and FPS."
            case .noFrames: "The camera did not deliver any frames. Please try again."
            case .write: "Could not save the camera recording."
            case .invalidFrame: "The camera recording received a frame with the wrong resolution."
            }
        }
    }

    let outputURL: URL
    private let profile: CameraProfile
    private let workingURL: URL
    private let scratch: URL
    private let writer: AVAssetWriter
    private let video: AVAssetWriterInput
    private let pixels: AVAssetWriterInputPixelBufferAdaptor
    private let microphone: AVAssetWriterInput?
    private let systemAudio: AVAssetWriterInput?
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let lock = NSLock()
    private var finishTask: Task<URL, Error>?
    private var origin: CMTime?
    private var lastVideo: CMTime?
    private var accepting = false
    private var failure: Error?
    private var audioKinds = Set<Bool>()

    init(outputURL: URL, captureMic: Bool, captureSystemAudio: Bool, profile: CameraProfile = .init()) throws {
        self.outputURL = outputURL
        self.profile = profile
        let scratch = outputURL.deletingLastPathComponent()
            .appendingPathComponent("Mool-camera-\(UUID().uuidString)", isDirectory: true)
        self.scratch = scratch
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        var configured = false
        defer { if !configured { try? FileManager.default.removeItem(at: scratch) } }
        workingURL = scratch.appendingPathComponent("capture.mov")
        writer = try AVAssetWriter(outputURL: workingURL, fileType: .mov)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: profile.resolution.width,
            AVVideoHeightKey: profile.resolution.height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: Int(10_000_000 * (Double(profile.resolution.width * profile.resolution.height) / (1920 * 1080)) * (Double(profile.frameRate.rawValue) / 30)),
                AVVideoExpectedSourceFrameRateKey: profile.frameRate.rawValue,
                AVVideoMaxKeyFrameIntervalKey: profile.frameRate.rawValue * 2,
            ],
        ]
        guard writer.canApply(outputSettings: settings, forMediaType: .video) else {
            throw Failure.setup
        }
        video = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        video.expectsMediaDataInRealTime = true
        pixels = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: profile.resolution.width,
                kCVPixelBufferHeightKey as String: profile.resolution.height,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            ])
        microphone = captureMic ? Self.audioInput() : nil
        systemAudio = captureSystemAudio ? Self.audioInput() : nil
        for input in [video, microphone, systemAudio].compactMap({ $0 }) {
            guard writer.canAdd(input) else { throw Failure.setup }
            writer.add(input)
        }
        configured = true
    }

    private static func audioInput() -> AVAssetWriterInput {
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 192_000,
        ])
        input.expectsMediaDataInRealTime = true
        return input
    }

    func begin(at time: CMTime) throws {
        try lock.withLock {
            guard writer.startWriting() else { throw writer.error ?? Failure.setup }
            writer.startSession(atSourceTime: time)
            origin = time
            accepting = true
        }
    }

    func appendVideo(_ image: CGImage, at time: CMTime) {
        lock.withLock {
            guard accepting, let origin, time.isNumeric, time >= origin,
                  lastVideo == nil || time > lastVideo! else { return }
            guard image.width == profile.resolution.width, image.height == profile.resolution.height else {
                failure = Failure.invalidFrame
                return
            }
            guard video.isReadyForMoreMediaData else {
                if writer.status == .failed { failure = writer.error ?? Failure.write }
                return
            }
            guard let pool = pixels.pixelBufferPool else {
                failure = Failure.write
                return
            }
            var buffer: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer) == kCVReturnSuccess,
                  let buffer else {
                failure = Failure.write
                return
            }
            context.render(CIImage(cgImage: image), to: buffer,
                           bounds: CGRect(x: 0, y: 0, width: image.width, height: image.height),
                           colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
            if pixels.append(buffer, withPresentationTime: time) {
                lastVideo = time
            } else {
                failure = writer.error ?? Failure.write
            }
        }
    }

    /// The caller has converted each sample's timestamps onto the host clock.
    func appendAudio(_ sample: CMSampleBuffer, microphone isMicrophone: Bool) {
        lock.withLock {
            guard accepting, let origin, sample.isValid,
                  sample.presentationTimeStamp >= origin,
                  let input = isMicrophone ? microphone : systemAudio else { return }
            guard input.isReadyForMoreMediaData else {
                if writer.status == .failed { failure = writer.error ?? Failure.write }
                return
            }
            if input.append(sample) {
                audioKinds.insert(isMicrophone)
            } else {
                failure = writer.error ?? Failure.write
            }
        }
    }

    var duration: TimeInterval {
        lock.withLock {
            guard let origin, let lastVideo else { return 0 }
            return max(0, (lastVideo - origin).seconds + 1 / Double(profile.frameRate.rawValue))
        }
    }

    var fileSize: Int {
        (try? workingURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
    }

    func cancel() {
        lock.withLock {
            accepting = false
            if writer.status == .writing { writer.cancelWriting() }
        }
        try? FileManager.default.removeItem(at: scratch)
    }

    func finish() async throws -> URL {
        let task = lock.withLock {
            if let finishTask { return finishTask }
            let task = Task { try await self.finishOnce() }
            finishTask = task
            return task
        }
        return try await task.value
    }

    private func finishOnce() async throws -> URL {
        do {
            let shouldMix = try lock.withLock {
                accepting = false
                if let failure { throw failure }
                guard let lastVideo else { throw Failure.noFrames }
                writer.endSession(atSourceTime: lastVideo + CMTime(value: 1, timescale: Int32(profile.frameRate.rawValue)))
                video.markAsFinished()
                microphone?.markAsFinished()
                systemAudio?.markAsFinished()
                return audioKinds.count > 1
            }
            await writer.finishWriting()
            guard writer.status == .completed else { throw writer.error ?? Failure.write }
            if shouldMix {
                try await mixAudioAndCopyVideo()
            } else {
                try FileManager.default.moveItem(at: workingURL, to: outputURL)
            }
            try? FileManager.default.removeItem(at: scratch)
            return outputURL
        } catch {
            // Preserve a finalized source file if audio export fails, so a long
            // take is recoverable. Incomplete writer output is not a usable movie.
            if writer.status != .completed { cancel() }
            throw error
        }
    }

    /// A single mixed audio track plays consistently in QuickTime and browsers.
    /// Only audio is re-encoded; passthrough preserves the original HEVC frames.
    private func mixAudioAndCopyVideo() async throws {
        let source = AVURLAsset(url: workingURL)
        let duration = try await source.load(.duration)
        let range = CMTimeRange(start: .zero, duration: duration)
        let audioComposition = AVMutableComposition()
        for track in try await source.loadTracks(withMediaType: .audio) {
            guard let target = audioComposition.addMutableTrack(
                withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
                throw Failure.write
            }
            try target.insertTimeRange(range, of: track, at: .zero)
        }
        let mixedURL = scratch.appendingPathComponent("mixed.m4a")
        guard let audioExport = AVAssetExportSession(asset: audioComposition,
                                                     presetName: AVAssetExportPresetAppleM4A) else {
            throw Failure.write
        }
        try await audioExport.export(to: mixedURL, as: .m4a)

        let composition = AVMutableComposition()
        let mixed = AVURLAsset(url: mixedURL)
        guard let videoSource = try await source.loadTracks(withMediaType: .video).first,
              let audioSource = try await mixed.loadTracks(withMediaType: .audio).first,
              let videoTrack = composition.addMutableTrack(withMediaType: .video,
                  preferredTrackID: kCMPersistentTrackID_Invalid),
              let audioTrack = composition.addMutableTrack(withMediaType: .audio,
                  preferredTrackID: kCMPersistentTrackID_Invalid) else { throw Failure.write }
        try videoTrack.insertTimeRange(range, of: videoSource, at: .zero)
        try audioTrack.insertTimeRange(range, of: audioSource, at: .zero)
        guard let export = AVAssetExportSession(asset: composition,
                                                presetName: AVAssetExportPresetPassthrough) else {
            throw Failure.write
        }
        try await export.export(to: outputURL, as: .mov)
    }
}
