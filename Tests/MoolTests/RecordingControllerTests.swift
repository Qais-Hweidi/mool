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
    var endDuringStart = false
    var emptyNextStop = false
    var stopError: Error?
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
        if endDuringStart {
            onStreamEnded?(url, CocoaError(.fileReadUnknown))
        }
    }

    func stop() async throws -> URL? {
        stopCount += 1
        defer { output = nil }
        if let stopError { throw stopError }
        if emptyNextStop {
            emptyNextStop = false
            if let output { try FileManager.default.removeItem(at: output) }
            return nil
        }
        return output
    }
}

@MainActor
struct RecordingControllerTests {
    @Test(arguments: [false, true])
    func hiddenBubbleFollowsCheckboxWhenScreenRecordingStarts(enabled: Bool) async throws {
        var previewStarts = 0
        try await withController(bubbleEnabled: enabled, preparePreview: {
            previewStarts += 1
            return true
        }) { controller, _, _ in
            controller.hideCameraBubble()
            await controller.start()
            #expect(controller.phase == .recording)
            #expect(previewStarts == (enabled ? 1 : 0))
            await controller.stop()
        }
    }

    @Test(arguments: [false, true])
    func streamEndingDuringStartFinalizesTake(resumed: Bool) async throws {
        try await withController { controller, capture, _ in
            var revealed: [URL] = []
            controller.revealFile = { revealed.append($0) }
            if resumed {
                await controller.start()
                await controller.pauseRecording()
            }
            capture.endDuringStart = true
            if resumed { await controller.resumeRecording() } else { await controller.start() }
            for _ in 0..<500 where controller.phase != .idle {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(controller.phase == .idle)
            #expect(controller.errorMessage != nil)
            #expect(revealed.count == 1)
            #expect(revealed.first?.pathExtension == "mov")
        }
    }

    @Test(arguments: CaptureMode.allCases) func countdownFinishesBeforeCaptureAndDoesNotRepeatOnResume(mode: CaptureMode) async throws {
        try await withController(mode: mode) { controller, capture, _ in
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

    @Test(arguments: CaptureMode.allCases) func pauseFreezesTimeAndStopWhilePausedSavesOnce(mode: CaptureMode) async throws {
        try await withController(mode: mode) { controller, capture, folder in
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

    @Test(arguments: CaptureMode.allCases) func restartDiscardsOldTakeAndResetsElapsed(mode: CaptureMode) async throws {
        try await withController(mode: mode) { controller, capture, folder in
            await controller.start()
            await controller.pauseRecording()
            let oldDirectory = try #require(capture.directories.first)
            #expect(controller.elapsed > 0)
            await controller.restartRecording()
            #expect(controller.phase == .recording)
            #expect(controller.elapsed == 0)
            #expect(capture.directories.count == 2)
            capture.recordedDuration = 7
            try await Task.sleep(for: .milliseconds(650))
            #expect(controller.elapsed == 7)
            #expect(capture.directories[1] != oldDirectory)
            #expect(!FileManager.default.fileExists(atPath: oldDirectory.path))
            await controller.deleteRecording()
            #expect(controller.phase == .idle)
            #expect(controller.elapsed == 0)
            let remaining = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            #expect(remaining.isEmpty)
        }
    }

    @Test(arguments: CaptureMode.allCases) func failedResumeKeepsPausedTakeAvailableToSave(mode: CaptureMode) async throws {
        try await withController(mode: mode) { controller, capture, folder in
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

    @Test(arguments: [CaptureMode.screen, .cameraOnly])
    func failedFirstStartDoesNotClaimOrRevealRecovery(mode: CaptureMode) async throws {
        try await withController(mode: mode) { controller, capture, folder in
            var revealed: [URL] = []
            controller.revealFile = { revealed.append($0) }
            capture.failNextStart = true
            await controller.start()
            #expect(controller.phase == .idle)
            #expect(controller.errorMessage != nil)
            #expect(controller.errorMessage?.contains("sections are kept") == false)
            #expect(revealed.isEmpty)
            let remaining = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            #expect(remaining.isEmpty)
        }
    }

    @Test(arguments: [CaptureMode.screen, .cameraOnly])
    func emptyFinalSectionSavesEarlierTake(mode: CaptureMode) async throws {
        try await withController(mode: mode) { controller, capture, folder in
            await controller.start()
            await controller.pauseRecording()
            await controller.resumeRecording()
            capture.emptyNextStop = true
            await controller.stop()
            #expect(controller.phase == .idle)
            #expect(controller.errorMessage?.contains("Earlier sections were saved") == true)
            let remaining = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            #expect(remaining.count == 1)
            #expect(remaining.first?.hasSuffix(".mov") == true)
        }
    }

    @Test(arguments: [CaptureMode.screen, .cameraOnly])
    func unexpectedStopRevealsSavedFileAndControls(mode: CaptureMode) async throws {
        try await withController(mode: mode) { controller, capture, _ in
            var revealed: [URL] = []
            var shown = 0
            controller.revealFile = { revealed.append($0) }
            controller.showControls = { shown += 1 }
            await controller.start()
            let url = try await capture.stop()
            capture.onStreamEnded?(url, CocoaError(.fileReadUnknown))
            for _ in 0..<200 where controller.phase != .idle {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(controller.phase == .idle)
            #expect(controller.errorMessage != nil)
            #expect(revealed.count == 1)
            #expect(shown == 1)
            #expect(revealed.first.map { FileManager.default.fileExists(atPath: $0.path) } == true)
        }
    }

    @Test func cameraPauseResumeIgnoresPriorSegmentCallback() async throws {
        try await withController(mode: .cameraOnly) { controller, capture, _ in
            await controller.start()
            let oldCallback = capture.onStreamEnded
            await controller.pauseRecording()
            capture.failNextStart = true
            await controller.resumeRecording()
            #expect(controller.phase == .paused)
            await controller.resumeRecording()
            oldCallback?(nil, CocoaError(.fileReadUnknown))
            #expect(controller.phase == .recording)
            await controller.stop()
            #expect(controller.phase == .idle)
            #expect(capture.stopCount == 2)
        }
    }

    @Test(arguments: CaptureMode.allCases) func failedFinalizationPreservesRecoveryFiles(mode: CaptureMode) async throws {
        try await withController(mode: mode) { controller, capture, _ in
            var revealed: [URL] = []
            controller.revealFile = { revealed.append($0) }
            await controller.start()
            let directory = try #require(capture.directories.first)
            capture.stopError = CocoaError(.fileWriteUnknown)
            await controller.stop()
            #expect(controller.phase == .idle)
            #expect(revealed == [directory])
            let data = try Data(contentsOf: directory.appendingPathComponent("test-1.mov"))
            #expect(!data.isEmpty)
        }
    }

    private func withController(mode: CaptureMode = .screen, bubbleEnabled: Bool = false,
                                preparePreview: @escaping () async -> Bool = { true },
                                _ body: (RecordingController, TestCapture, URL) async throws -> Void) async throws {
        let test = try TestDefaults("MoolControllerTests")
        let defaults = test.defaults
        // Recordings get their own folder so the defaults file isn't among them.
        let folder = test.folder.appendingPathComponent("recordings")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { test.remove() }
        let settings = Settings(defaults: defaults)
        settings.recordingDirectory = folder
        settings.mode = mode
        settings.bubbleEnabled = bubbleEnabled
        settings.micEnabled = false
        settings.youtubeUploadEnabled = false
        let capture = TestCapture()
        let unusedCapture = TestCapture()
        let controller = RecordingController(settings: settings,
            recorder: mode == .screen ? capture : unusedCapture,
            cameraRecorder: mode == .cameraOnly ? capture : unusedCapture,
            preparePreview: preparePreview, screenCaptureAccess: { true }, countdownTick: { await Task.yield() })
        controller.revealFile = { _ in }
        try await body(controller, capture, folder)
        #expect(unusedCapture.directories.isEmpty)
    }
}
