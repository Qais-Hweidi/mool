import AVFoundation
import Foundation
import Testing
@testable import Mool

@MainActor
struct RecordingSessionTests {
    @Test func resumedSectionsKeepVideoAndAudioWithoutPausedTime() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = try RecordingSession(destination: folder)
        for index in 0..<2 {
            let segment = session.directory.appendingPathComponent("section-\(index).mov")
            try FileManager.default.copyItem(at: fixture, to: segment)
            try await session.append(segment)
        }
        #expect(abs(session.duration - 2) < 0.04)
        let url = try await session.finish()
        let movie = AVURLAsset(url: url)
        let videos = try await movie.loadTracks(withMediaType: .video)
        let audios = try await movie.loadTracks(withMediaType: .audio)
        #expect(videos.count == 1)
        #expect(audios.count == 1)
        #expect(abs(try await movie.load(.duration).seconds - 2) < 0.04)
        #expect(abs(try await audios[0].load(.timeRange).duration.seconds - 2) < 0.04)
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
        #expect(count == 60)
        #expect(!FileManager.default.fileExists(atPath: session.directory.path))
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

    private var fixture: URL {
        Bundle.module.url(forResource: "one-second", withExtension: "mov", subdirectory: "Fixtures")!
    }

    private func temporaryFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("MoolSessionTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
