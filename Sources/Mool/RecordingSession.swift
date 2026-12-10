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
    private(set) var warning: String?
    private(set) var omittedSection = false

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
        do {
            guard let url else { throw Failure.noVideo }
            let asset = AVURLAsset(url: url)
            guard let video = try await asset.loadTracks(withMediaType: .video).first else { throw Failure.noVideo }
            let range = try await video.load(.timeRange)
            guard range.duration.isNumeric, range.duration > .zero else { throw Failure.noVideo }
            segments.append(url)
            duration += range.duration.seconds
            fileSize += (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        } catch {
            guard !segments.isEmpty else { throw error }
            omittedSection = true
            warning = "The last section contained no usable video. Earlier sections were saved."
        }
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
            let audioFiles = try await Self.flattenAudio(in: composition, directory: directory)
            guard let export = AVAssetExportSession(asset: composition,
                presetName: AVAssetExportPresetPassthrough) else { throw Failure.exportUnavailable }
            // Export inside our session first; never overwrite an existing user file.
            let assembled = directory.appendingPathComponent("assembled.mov")
            try? FileManager.default.removeItem(at: assembled)
            try await export.export(to: assembled, as: .mov)
            try FileManager.default.moveItem(at: assembled, to: outputURL)
            for url in segments + audioFiles { try? FileManager.default.removeItem(at: url) }
        }
        // A failed resume can leave a partial file without ever calling append.
        if (try? discardIfEmpty()) != true {
            let recovery = "Additional recovery files are kept in \(directory.path)."
            warning = [warning, recovery].compactMap { $0 }.joined(separator: " ")
        }
        return outputURL
    }

    /// Passthrough joins retain an AAC edit for each resumed section. VLC 3.x
    /// miscalculates seeks into later edits, so encode each audio track once as
    /// a continuous timeline. Video still uses lossless passthrough below.
    @discardableResult
    static func flattenAudio(in composition: AVMutableComposition, directory: URL) async throws -> [URL] {
        // Mutable composition tracks are already loaded and stay on this actor.
        let tracks = composition.tracks.filter { $0.mediaType == .audio }
        var audioFiles: [URL] = []
        for (index, track) in tracks.enumerated() {
            let range = track.timeRange
            guard range.duration > .zero else { continue }
            let audio = AVMutableComposition()
            guard let target = audio.addMutableTrack(withMediaType: .audio,
                preferredTrackID: kCMPersistentTrackID_Invalid) else { throw Failure.exportUnavailable }
            try target.insertTimeRange(range, of: track, at: .zero)
            guard let export = AVAssetExportSession(asset: audio,
                presetName: AVAssetExportPresetHighestQuality) else { throw Failure.exportUnavailable }
            // Force audio rendering even when the source already uses AAC.
            let parameters = AVMutableAudioMixInputParameters(track: target)
            parameters.setVolume(1, at: .zero)
            let mix = AVMutableAudioMix()
            mix.inputParameters = [parameters]
            export.audioMix = mix
            let url = directory.appendingPathComponent("continuous-audio-\(index).mov")
            try? FileManager.default.removeItem(at: url)
            try await export.export(to: url, as: .mov)
            audioFiles.append(url)

            let asset = AVURLAsset(url: url)
            guard let source = try await asset.loadTracks(withMediaType: .audio).first else {
                throw Failure.exportUnavailable
            }
            let sourceRange = try await source.load(.timeRange).intersection(
                CMTimeRange(start: .zero, duration: range.duration))
            guard sourceRange.duration > .zero else { throw Failure.exportUnavailable }
            composition.removeTrack(track)
            guard let replacement = composition.addMutableTrack(withMediaType: .audio,
                preferredTrackID: track.trackID) else { throw Failure.exportUnavailable }
            try replacement.insertTimeRange(sourceRange, of: source,
                at: range.start + sourceRange.start)
        }
        return audioFiles
    }

    /// A failed first start may leave directories or zero-byte placeholders only.
    func discardIfEmpty() throws -> Bool {
        guard try !containsData() else { return false }
        try discard()
        return true
    }

    private func containsData() throws -> Bool {
        var enumerationError: Error?
        guard let files = FileManager.default.enumerator(at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey], errorHandler: { _, error in
                enumerationError = error
                return false
            }) else { return true }
        for case let url as URL in files {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            if values.isRegularFile == true, values.fileSize != 0 { return true }
        }
        if let enumerationError { throw enumerationError }
        return false
    }

    /// Called only after an explicit Delete or Restart confirmation.
    func discard() throws {
        try FileManager.default.removeItem(at: directory)
    }
}
