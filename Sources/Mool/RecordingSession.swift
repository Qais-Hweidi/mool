import AVFoundation
import Foundation

/// Each pause closes a segment. Only the assembled movie is published or uploaded.
@MainActor
final class RecordingSession {
    let directory: URL
    let outputURL: URL
    private(set) var segments: [URL] = []
    private(set) var duration: TimeInterval = 0
    private(set) var fileSize = 0

    enum Failure: LocalizedError {
        case noVideo
        case exportUnavailable

        var errorDescription: String? {
            switch self {
            case .noVideo: "The recording contains no video frames."
            case .exportUnavailable: "The recording could not be assembled. Its recorded sections are kept."
            }
        }
    }

    init(destination: URL) throws {
        outputURL = ScreenRecorder.newOutputURL(in: destination)
        directory = destination.appendingPathComponent(".Mool-recording-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    }

    func append(_ url: URL?) async throws {
        guard let url else { throw Failure.noVideo }
        let asset = AVURLAsset(url: url)
        guard let video = try await asset.loadTracks(withMediaType: .video).first else { throw Failure.noVideo }
        let range = try await video.load(.timeRange)
        guard range.duration.isNumeric, range.duration > .zero else { throw Failure.noVideo }
        segments.append(url)
        duration += range.duration.seconds
        fileSize += (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
    }

    func finish() async throws -> URL {
        guard !segments.isEmpty else { throw Failure.noVideo }
        if segments.count == 1 {
            try FileManager.default.moveItem(at: segments[0], to: outputURL)
        } else {
            let composition = AVMutableComposition()
            guard let videoTarget = composition.addMutableTrack(withMediaType: .video,
                preferredTrackID: kCMPersistentTrackID_Invalid) else { throw Failure.exportUnavailable }
            var audioTargets: [AVMutableCompositionTrack] = []
            var cursor = CMTime.zero
            for url in segments {
                let asset = AVURLAsset(url: url)
                guard let video = try await asset.loadTracks(withMediaType: .video).first else { throw Failure.noVideo }
                let range = try await video.load(.timeRange)
                if cursor == .zero { videoTarget.preferredTransform = try await video.load(.preferredTransform) }
                try videoTarget.insertTimeRange(range, of: video, at: cursor)
                for (index, audio) in try await asset.loadTracks(withMediaType: .audio).enumerated() {
                    if index == audioTargets.count {
                        guard let target = composition.addMutableTrack(withMediaType: .audio,
                            preferredTrackID: kCMPersistentTrackID_Invalid) else { throw Failure.exportUnavailable }
                        audioTargets.append(target)
                    }
                    let audioRange = try await audio.load(.timeRange).intersection(range)
                    if audioRange.duration > .zero {
                        try audioTargets[index].insertTimeRange(audioRange, of: audio,
                            at: cursor + audioRange.start - range.start)
                    }
                }
                cursor = cursor + range.duration
            }
            guard let export = AVAssetExportSession(asset: composition,
                presetName: AVAssetExportPresetPassthrough) else { throw Failure.exportUnavailable }
            // Export inside our session first; never overwrite an existing user file.
            let assembled = directory.appendingPathComponent("assembled.mov")
            try? FileManager.default.removeItem(at: assembled)
            try await export.export(to: assembled, as: .mov)
            try FileManager.default.moveItem(at: assembled, to: outputURL)
        }
        try? FileManager.default.removeItem(at: directory)
        return outputURL
    }

    /// Called only after an explicit Delete or Restart confirmation.
    func discard() throws {
        try FileManager.default.removeItem(at: directory)
    }
}
