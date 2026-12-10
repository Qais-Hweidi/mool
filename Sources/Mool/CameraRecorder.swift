import AppKit
@preconcurrency import AVFoundation
@preconcurrency import ScreenCaptureKit

/// Camera video comes only from CameraEngine. SCK supplies optional mic/system
/// audio; no screen output is attached or written to the movie.
@MainActor
final class CameraRecorder: NSObject {
    private var movie: CameraMovieWriter?
    private var audioStream: SCStream?
    private var audioOutput: CameraAudioOutput?
    private weak var bubble: BubbleWindow?
    private var stopTask: Task<URL?, Error>?
    private var audioStarting = false
    private var audioStartError: Error?
    var onStreamEnded: ((URL?, Error) -> Void)?

    var recordedDuration: TimeInterval { movie?.duration ?? 0 }
    var recordedFileSize: Int { movie?.fileSize ?? 0 }

    func start(_ request: ScreenRecorder.Request, bubble: BubbleWindow) async throws {
        stopTask = nil
        let movie = try CameraMovieWriter(outputURL: ScreenRecorder.newOutputURL(in: request.outputDirectory),
            captureMic: request.captureMic, captureSystemAudio: request.captureSystemAudio, profile: request.cameraProfile)
        self.movie = movie
        self.bubble = bubble
        do {
            if request.captureMic || request.captureSystemAudio {
                let content = try await SCShareableContent.excludingDesktopWindows(
                    false, onScreenWindowsOnly: true)
                guard let window = content.windows.first(where: { $0.windowID == bubble.windowID }) else {
                    throw ScreenRecorder.Failure.bubbleGone
                }
                let configuration = SCStreamConfiguration()
                configuration.width = 2
                configuration.height = 2
                configuration.minimumFrameInterval = CMTime(value: 1, timescale: 1)
                configuration.showsCursor = false
                configuration.capturesAudio = request.captureSystemAudio
                configuration.excludesCurrentProcessAudio = true
                configuration.captureMicrophone = request.captureMic
                configuration.microphoneCaptureDeviceID = request.micDeviceID
                configuration.sampleRate = 48_000
                configuration.channelCount = 2
                let stream = SCStream(filter: SCContentFilter(desktopIndependentWindow: window),
                                      configuration: configuration, delegate: self)
                let output = CameraAudioOutput(movie: movie)
                if request.captureSystemAudio {
                    try stream.addStreamOutput(output, type: .audio, sampleHandlerQueue: output.queue)
                }
                if request.captureMic {
                    try stream.addStreamOutput(output, type: .microphone, sampleHandlerQueue: output.queue)
                }
                audioOutput = output
                audioStream = stream
                audioStarting = true
                audioStartError = nil
                defer { audioStarting = false }
                try await stream.startCapture()
                if let audioStartError { throw audioStartError }
            }
            try movie.begin(at: CMClockGetTime(CMClockGetHostTimeClock()))
            bubble.setRecordingWriter(movie)
        } catch {
            bubble.setRecordingWriter(nil)
            let stream = audioStream
            audioStream = nil
            try? await stream?.stopCapture()
            movie.cancel()
            self.movie = nil
            audioOutput = nil
            throw error
        }
    }

    func stop() async throws -> URL? {
        if let stopTask { return try await stopTask.value }
        bubble?.setRecordingWriter(nil)
        let stream = audioStream
        let movie = movie
        audioStream = nil
        let task = Task<URL?, Error> {
            try? await stream?.stopCapture()
            defer {
                self.movie = nil
                audioOutput = nil
                bubble = nil
            }
            do { return try await movie?.finish() }
            catch CameraMovieWriter.Failure.noFrames { return nil }
        }
        stopTask = task
        return try await task.value
    }
}

extension CameraRecorder: SCStreamDelegate {
    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor in
            guard self.audioStream === stream else { return }
            self.audioStream = nil
            if self.audioStarting {
                self.audioStartError = error
                return
            }
            let onStreamEnded = self.onStreamEnded
            do {
                let url = try await self.stop()
                onStreamEnded?(url, error)
            } catch {
                onStreamEnded?(nil, error)
            }
        }
    }
}

private final class CameraAudioOutput: NSObject, SCStreamOutput, @unchecked Sendable {
    let queue = DispatchQueue(label: "com.hweidiqais.mool.camera-audio", qos: .userInitiated)
    private let movie: CameraMovieWriter
    init(movie: CameraMovieWriter) { self.movie = movie }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer,
                of type: SCStreamOutputType) {
        guard type == .audio || type == .microphone,
              sample.isValid, CMSampleBufferDataIsReady(sample),
              let clock = stream.synchronizationClock else { return }
        var count = 0
        guard CMSampleBufferGetSampleTimingInfoArray(sample, entryCount: 0,
            arrayToFill: nil, entriesNeededOut: &count) == noErr, count > 0 else { return }
        var timings = Array(repeating: CMSampleTimingInfo(), count: count)
        guard CMSampleBufferGetSampleTimingInfoArray(sample, entryCount: count,
            arrayToFill: &timings, entriesNeededOut: &count) == noErr else { return }
        for i in timings.indices {
            timings[i].presentationTimeStamp = CMSyncConvertTime(timings[i].presentationTimeStamp,
                from: clock, to: CMClockGetHostTimeClock())
            if timings[i].decodeTimeStamp.isNumeric {
                timings[i].decodeTimeStamp = CMSyncConvertTime(timings[i].decodeTimeStamp,
                    from: clock, to: CMClockGetHostTimeClock())
            }
        }
        var adjusted: CMSampleBuffer?
        guard CMSampleBufferCreateCopyWithNewTiming(allocator: kCFAllocatorDefault,
            sampleBuffer: sample, sampleTimingEntryCount: count, sampleTimingArray: &timings,
            sampleBufferOut: &adjusted) == noErr, let adjusted else { return }
        movie.appendAudio(adjusted, microphone: type == .microphone)
    }
}
