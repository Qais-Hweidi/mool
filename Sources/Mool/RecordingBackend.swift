import Foundation

@MainActor
protocol RecordingBackend: AnyObject {
    var recordedDuration: TimeInterval { get }
    var recordedFileSize: Int { get }
    var onStreamEnded: ((URL?, Error) -> Void)? { get set }
    func startSegment(_ request: ScreenRecorder.Request, bubble: BubbleWindow?) async throws
    func stop() async throws -> URL?
}

extension ScreenRecorder: RecordingBackend {
    func startSegment(_ request: Request, bubble: BubbleWindow?) async throws {
        _ = try await start(request)
    }
}

extension CameraRecorder: RecordingBackend {
    func startSegment(_ request: ScreenRecorder.Request, bubble: BubbleWindow?) async throws {
        guard let bubble else { throw ScreenRecorder.Failure.bubbleGone }
        try await start(request, bubble: bubble)
    }
}
