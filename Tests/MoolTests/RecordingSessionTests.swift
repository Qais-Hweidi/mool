import AVFoundation
import Foundation
import Testing
@testable import Mool

@MainActor
struct RecordingSessionTests {
    @Test(arguments: [2, 3])
    func resumedSectionsKeepVideoAndAudioWithoutPausedTime(sections: Int) async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = try RecordingSession(destination: folder)
        for index in 0..<sections {
            let segment = session.directory.appendingPathComponent("section-\(index).mov")
            try FileManager.default.copyItem(at: fixture, to: segment)
            try await session.append(segment)
        }
        #expect(abs(session.duration - Double(sections)) < 0.04)
        let url = try await session.finish()
        let movie = AVURLAsset(url: url)
        let videos = try await movie.loadTracks(withMediaType: .video)
        let audios = try await movie.loadTracks(withMediaType: .audio)
        #expect(videos.count == 1)
        #expect(audios.count == 1)
        #expect(abs(try await movie.load(.duration).seconds - Double(sections)) < 0.04)
        #expect(abs(try await audios[0].load(.timeRange).duration.seconds - Double(sections)) < 0.04)
        // Separate AAC edits at resume boundaries break seeking in VLC 3.x.
        // A continuous encoded track has only one nonempty media edit.
        let audioSegments = try await audios[0].load(.segments)
        #expect(audioSegments.filter { !$0.isEmpty }.count == 1)
        for index in 0..<sections {
            try assertAudio(in: movie, track: audios[0], at: Double(index) + 0.25)
        }
        let reader = try AVAssetReader(asset: movie)
        // Decode frames: compressed passthrough samples can include hidden GOP preroll.
        let output = AVAssetReaderTrackOutput(track: videos[0], outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ])
        reader.add(output)
        #expect(reader.startReading())
        var count = 0
        while output.copyNextSampleBuffer() != nil { count += 1 }
        #expect(reader.status == .completed)
        #expect(count == 30 * sections)
        #expect(!FileManager.default.fileExists(atPath: session.directory.path))
    }

    @Test func continuousAudioPreservesDelayedStartAndSilentGaps() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = AVURLAsset(url: fixture)
        let sourceTrack = try #require(try await source.loadTracks(withMediaType: .audio).first)
        let composition = AVMutableComposition()
        let track = try #require(composition.addMutableTrack(withMediaType: .audio,
            preferredTrackID: kCMPersistentTrackID_Invalid))
        let halfSecond = CMTimeRange(start: .zero, duration: CMTime(value: 1, timescale: 2))
        try track.insertTimeRange(halfSecond, of: sourceTrack, at: CMTime(value: 1, timescale: 4))
        try track.insertTimeRange(halfSecond, of: sourceTrack, at: CMTime(value: 5, timescale: 4))
        try await RecordingSession.flattenAudio(in: composition, directory: folder)
        let export = try #require(AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough))
        let url = folder.appendingPathComponent("gaps.mov")
        try await export.export(to: url, as: .mov)
        let result = AVURLAsset(url: url)
        let audio = try #require(try await result.loadTracks(withMediaType: .audio).first)
        #expect(abs(try await result.load(.duration).seconds - 1.75) < 0.02)
        let edits = try await audio.load(.segments)
        #expect(edits.filter { !$0.isEmpty }.count == 1)
        try assertAudio(in: result, track: audio, at: 0.3)
        try assertAudio(in: result, track: audio, at: 0.85, audible: false)
        try assertAudio(in: result, track: audio, at: 1.3)
    }

    @Test func unpausedRecordingIsMovedWithoutReencoding() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = try RecordingSession(destination: folder)
        let segment = session.directory.appendingPathComponent("section.mov")
        try FileManager.default.copyItem(at: fixture, to: segment)
        try await session.append(segment)
        let result = try await session.finish()
        #expect(try Data(contentsOf: result) == Data(contentsOf: fixture))
        #expect(!FileManager.default.fileExists(atPath: session.directory.path))
    }

    @Test func discardRemovesOnlyTheCurrentTake() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let unrelated = folder.appendingPathComponent("existing.mov")
        try Data("keep".utf8).write(to: unrelated)
        let session = try RecordingSession(destination: folder)
        try FileManager.default.copyItem(at: fixture, to: session.directory.appendingPathComponent("section.mov"))
        try session.discard()
        #expect(!FileManager.default.fileExists(atPath: session.directory.path))
        #expect(!FileManager.default.fileExists(atPath: session.outputURL.path))
        #expect(try String(contentsOf: unrelated, encoding: .utf8) == "keep")
    }

    @Test func failedSavePreservesSegmentsAndExistingDestination() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = try RecordingSession(destination: folder)
        let segment = session.directory.appendingPathComponent("section.mov")
        try FileManager.default.copyItem(at: fixture, to: segment)
        try await session.append(segment)
        try Data("keep".utf8).write(to: session.outputURL)
        await #expect(throws: (any Error).self) { try await session.finish() }
        #expect(FileManager.default.fileExists(atPath: segment.path))
        #expect(try String(contentsOf: session.outputURL, encoding: .utf8) == "keep")
    }

    @Test func recoveryCleanupKeepsNonemptyFiles() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let empty = try RecordingSession(destination: folder)
        try Data().write(to: empty.directory.appendingPathComponent("empty.mov"))
        #expect(try empty.discardIfEmpty())
        #expect(!FileManager.default.fileExists(atPath: empty.directory.path))
        let nonempty = try RecordingSession(destination: folder)
        try Data([1]).write(to: nonempty.directory.appendingPathComponent("partial.mov"))
        #expect(try !nonempty.discardIfEmpty())
        #expect(FileManager.default.fileExists(atPath: nonempty.directory.path))
    }

    @Test(arguments: [false, true])
    func unusableLastSectionPreservesEarlierVideoAndRecovery(nilURL: Bool) async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = try RecordingSession(destination: folder)
        let segment = session.directory.appendingPathComponent("good.mov")
        try FileManager.default.copyItem(at: fixture, to: segment)
        try await session.append(segment)
        let corrupt = session.directory.appendingPathComponent("partial.mov")
        try Data("partial writer output".utf8).write(to: corrupt)
        try await session.append(nilURL ? nil : corrupt)
        let output = try await session.finish()
        #expect(try Data(contentsOf: output) == Data(contentsOf: fixture))
        #expect(session.omittedSection)
        #expect(FileManager.default.fileExists(atPath: corrupt.path))
        #expect(session.warning?.contains(session.directory.path) == true)
    }

    @Test func failedResumeKeepsOnlyUnpublishedDataAfterSave() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = try RecordingSession(destination: folder)
        for index in 0..<2 {
            let segment = session.directory.appendingPathComponent("section-\(index).mov")
            try FileManager.default.copyItem(at: fixture, to: segment)
            try await session.append(segment)
        }
        let unfinished = session.directory.appendingPathComponent("unfinished.mov")
        try Data([1, 2, 3]).write(to: unfinished)
        let saved = try await session.finish()
        #expect(FileManager.default.fileExists(atPath: saved.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: session.directory.path) == ["unfinished.mov"])
        #expect(try Data(contentsOf: unfinished) == Data([1, 2, 3]))
        #expect(!session.omittedSection)
        #expect(session.warning?.contains(session.directory.path) == true)
    }

    private var fixture: URL {
        Bundle.module.url(forResource: "one-second", withExtension: "mov", subdirectory: "Fixtures")!
    }

    private func assertAudio(in asset: AVAsset, track: AVAssetTrack, at seconds: Double,
                             audible: Bool = true) throws {
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = CMTimeRange(start: CMTime(seconds: seconds, preferredTimescale: 48_000),
                                      duration: CMTime(seconds: 0.25, preferredTimescale: 48_000))
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsNonInterleaved: false,
        ])
        reader.add(output)
        #expect(reader.startReading())
        var peak: Float = 0
        var sampleCount = 0
        while let sample = output.copyNextSampleBuffer(), let data = sample.dataBuffer {
            let length = CMBlockBufferGetDataLength(data)
            var values = [Float](repeating: 0, count: length / MemoryLayout<Float>.size)
            let status = values.withUnsafeMutableBytes {
                CMBlockBufferCopyDataBytes(data, atOffset: 0, dataLength: length, destination: $0.baseAddress!)
            }
            #expect(status == kCMBlockBufferNoErr)
            sampleCount += values.count
            peak = max(peak, values.map { abs($0) }.max() ?? 0)
        }
        #expect(reader.status == .completed)
        #expect(sampleCount > 0)
        if audible { #expect(peak > 0.01) }
        else { #expect(peak < 0.001) }
    }

    private func temporaryFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("MoolSessionTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
