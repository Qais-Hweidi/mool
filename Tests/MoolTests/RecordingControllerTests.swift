import Foundation
import Testing
@testable import Mool

@MainActor
private final class TestCapture: RecordingBackend {
    var recordedDuration: TimeInterval = 0
    var recordedFileSize = 0
    var onStreamEnded: ((URL?, Error) -> Void)?
    var directories: [URL] = []
    var stopCount = 0
    var failNextStart = false
    private var output: URL?

    func startSegment(_ request: ScreenRecorder.Request, bubble: BubbleWindow?) async throws {
        if failNextStart {
            failNextStart = false
            throw CocoaError(.fileWriteUnknown)
        }
        directories.append(request.outputDirectory)
        let url = request.outputDirectory.appendingPathComponent("test-\(directories.count).mov")
        let fixture = Bundle.module.url(forResource: "one-second", withExtension: "mov", subdirectory: "Fixtures")!
        try FileManager.default.copyItem(at: fixture, to: url)
        output = url
        recordedDuration = 0
    }

    func stop() async throws -> URL? {
        stopCount += 1
        defer { output = nil }
        return output
    }
}

@MainActor
struct RecordingControllerTests {
    @Test func countdownFinishesBeforeCaptureAndDoesNotRepeatOnResume() async throws {
        try await withController { controller, capture, _ in
            var numbers: [Int] = []
            var hidden = 0
            controller.showCountdown = { number in
                #expect(controller.phase == .preparing)
                #expect(capture.directories.isEmpty)
                #expect(controller.elapsed == 0)
                numbers.append(number)
            }
            controller.hideCountdown = {
                #expect(capture.directories.isEmpty)
                hidden += 1
            }
            await controller.start()
            #expect(numbers == [3, 2, 1])
            #expect(hidden == 1)
            #expect(capture.directories.count == 1)
            await controller.pauseRecording()
            await controller.resumeRecording()
            #expect(numbers == [3, 2, 1])
            #expect(hidden == 1)
            await controller.deleteRecording()
        }
    }

    @Test func pauseFreezesTimeAndStopWhilePausedSavesOnce() async throws {
        try await withController { controller, capture, folder in
            await controller.start()
            #expect(controller.phase == .recording)
            #expect(controller.elapsed == 0)
            await controller.pauseRecording()
            #expect(controller.phase == .paused)
            #expect(abs(controller.elapsed - 1) < 0.04)
            let frozen = controller.elapsed
            capture.recordedDuration = 50
            try await Task.sleep(for: .milliseconds(600))
            #expect(controller.elapsed == frozen)
            await controller.pauseRecording() // Repeated clicks cannot finalize twice.
            #expect(capture.stopCount == 1)
            await controller.stop()
            #expect(controller.phase == .idle)
            #expect(capture.stopCount == 1)
            let savedFiles = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            #expect(savedFiles.filter { $0.hasSuffix(".mov") }.count == 1)
        }
    }

    @Test func restartDiscardsOldTakeAndResetsElapsed() async throws {
        try await withController { controller, capture, folder in
            await controller.start()
            await controller.pauseRecording()
            let oldDirectory = try #require(capture.directories.first)
            await controller.restartRecording()
            #expect(controller.phase == .recording)
            #expect(controller.elapsed == 0)
            #expect(capture.directories.count == 2)
            #expect(capture.directories[1] != oldDirectory)
            #expect(!FileManager.default.fileExists(atPath: oldDirectory.path))
            await controller.deleteRecording()
            #expect(controller.phase == .idle)
            #expect(controller.elapsed == 0)
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
        }
    }

    @Test func failedResumeKeepsPausedTakeAvailableToSave() async throws {
        try await withController { controller, capture, folder in
            await controller.start()
            await controller.pauseRecording()
            capture.failNextStart = true
            await controller.resumeRecording()
            #expect(controller.phase == .paused)
            #expect(controller.errorMessage != nil)
            await controller.resumeRecording()
            #expect(controller.phase == .recording)
            #expect(capture.directories.count == 2)
            #expect(capture.directories[0] == capture.directories[1])
            await controller.stop()
            #expect(controller.phase == .idle)
            #expect(capture.stopCount == 2)
            let savedFiles = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            #expect(savedFiles.filter { $0.hasSuffix(".mov") }.count == 1)
        }
    }

    private func withController(_ body: (RecordingController, TestCapture, URL) async throws -> Void) async throws {
        let suite = "MoolControllerTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }
        let settings = Settings(defaults: defaults)
        settings.recordingDirectory = folder
        settings.bubbleEnabled = false
        settings.micEnabled = false
        settings.youtubeUploadEnabled = false
        let capture = TestCapture()
        let controller = RecordingController(settings: settings, recorder: capture, countdownTick: { await Task.yield() })
        controller.revealFile = { _ in }
        try await body(controller, capture, folder)
    }
}
