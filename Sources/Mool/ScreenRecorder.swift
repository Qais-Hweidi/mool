import AppKit
import AVFoundation
import CoreMedia
import os
@preconcurrency import ScreenCaptureKit

/// Owns the SCStream + SCRecordingOutput. SCK muxes video/mic/system audio and
/// writes the file itself; we only build the filter and the configuration.
@MainActor
final class ScreenRecorder: NSObject {

    struct Request {
        var mode: CaptureMode = .screen
        var outputDirectory = Settings.defaultRecordingDirectory
        /// Screen mode: which display or window. `.activeDisplay` = under the mouse.
        var source: CaptureSource = .activeDisplay
        /// Our own controls — never in the recording.
        var excludedWindowIDs: [CGWindowID] = []
        /// The camera bubble. Deliberately *included*: that is the burn-in.
        var bubbleWindowID: CGWindowID?
        var captureMic = true
        var micDeviceID: String?
        var captureSystemAudio = true
        var fps: Int32 = 60
        var screenResolution: ScreenResolution = .native
        var cameraProfile = CameraProfile()
    }

    enum Failure: LocalizedError {
        case noDisplay
        case windowGone
        case bubbleGone
        case cameraRequiresDirectCapture
        case finalizationTimeout

        var errorDescription: String? {
            switch self {
            case .noDisplay: "No capturable display."
            case .windowGone: "The window to record is gone or not on screen. Choose again."
            case .bubbleGone: "The camera bubble is not on screen."
            case .cameraRequiresDirectCapture: "Camera-only recording requires the camera recorder."
            case .finalizationTimeout: "The recording did not finish saving in time. Its files are kept for recovery."
            }
        }
    }

    nonisolated static let log = Logger(subsystem: "com.hweidiqais.mool", category: "recorder")

    private(set) var outputURL: URL?
    /// The stream ended without us calling `stop()`: the system's own stop
    /// control in the menu bar, a display unplugged, a picked window closed.
    /// The file (if any) is already finalised when this fires.
    var onStreamEnded: ((URL?, Error) -> Void)?
    private var stream: SCStream?
    private var recordingOutput: SCRecordingOutput?
    private var finish: CheckedContinuation<Void, Error>?
    /// Set when the recording finishes before anyone is waiting on it.
    private var finishResult: Result<Void, Error>?
    private var stopTask: Task<URL?, Error>?
    private var sessionDirectory: URL?
    private var sessionDimensions: (width: Int, height: Int)?

    /// Bytes written so far, for the popover readout.
    var recordedFileSize: Int { recordingOutput?.recordedFileSize ?? 0 }
    var recordedDuration: TimeInterval {
        guard let t = recordingOutput?.recordedDuration, t.isNumeric else { return 0 }
        return t.seconds
    }

    // MARK: - Start / stop

    func start(_ req: Request) async throws -> URL {
        precondition(stream == nil, "already recording")
        stopTask = nil
        if sessionDirectory != req.outputDirectory {
            sessionDimensions = nil
            sessionDirectory = req.outputDirectory
        }

        let content = try await SCShareableContent.excludingDesktopWindows(
            false, onScreenWindowsOnly: true)

        let filter: SCContentFilter
        var sourceRect: CGRect?

        switch (req.mode, req.source) {
        case (.screen, .activeDisplay), (.screen, .display):
            var preferred: CGDirectDisplayID?
            if case .display(let id) = req.source { preferred = id }
            let display = try pickDisplay(content, preferred: preferred)
            // Exclude future Mool windows too (menus and confirmations), keeping
            // only the camera bubble visible in the captured desktop.
            let applications = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
            let bubble = content.windows.filter { $0.windowID == req.bubbleWindowID }
            if !applications.isEmpty {
                filter = SCContentFilter(display: display, excludingApplications: applications, exceptingWindows: bubble)
            } else {
                let excluded = content.windows.filter { req.excludedWindowIDs.contains($0.windowID) }
                filter = SCContentFilter(display: display, excludingWindows: excluded)
            }

        case (.screen, .window(let id)):
            guard let target = content.windows.first(where: { $0.windowID == id })
            else { throw Failure.windowGone }
            // The display the window actually sits on, not the one under the mouse:
            // sourceRect is relative to it.
            let center = CGPoint(x: target.frame.midX, y: target.frame.midY)
            let display = try content.displays.first { $0.frame.contains(center) }
                ?? pickDisplay(content, preferred: nil)
            var included = [target]
            if let b = req.bubbleWindowID,
               let bubble = content.windows.first(where: { $0.windowID == b }) {
                included.append(bubble)
            }
            filter = SCContentFilter(display: display, including: included)
            // R2: the crop is locked at stream start. Moving the window desyncs it.
            sourceRect = CGRect(
                x: target.frame.minX - display.frame.minX,
                y: target.frame.minY - display.frame.minY,
                width: target.frame.width,
                height: target.frame.height)

        case (.cameraOnly, _):
            throw Failure.cameraRequiresDirectCapture
        }

        let config = SCStreamConfiguration()
        let scale = CGFloat(filter.pointPixelScale)
        let rect = sourceRect ?? filter.contentRect
        if let sourceRect { config.sourceRect = sourceRect }
        let dimensions = sessionDimensions ?? req.screenResolution.dimensions(for: CGSize(width: rect.width * scale, height: rect.height * scale))
        config.width = dimensions.width
        config.height = dimensions.height
        config.captureResolution = .best
        config.scalesToFit = sessionDimensions != nil || req.screenResolution != .native
        config.preservesAspectRatio = true
        config.minimumFrameInterval = CMTime(value: 1, timescale: req.fps)
        config.queueDepth = 6
        config.showsCursor = true
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.colorSpaceName = CGColorSpace.sRGB
        // Audio: both tracks come from SCK, no loopback driver.
        config.capturesAudio = req.captureSystemAudio
        config.excludesCurrentProcessAudio = true
        config.captureMicrophone = req.captureMic
        if req.captureMic { config.microphoneCaptureDeviceID = req.micDeviceID }

        let url = Self.newOutputURL(in: req.outputDirectory)
        let recConfig = SCRecordingOutputConfiguration()
        recConfig.outputURL = url
        if recConfig.availableVideoCodecTypes.contains(.hevc) { recConfig.videoCodecType = .hevc }
        if recConfig.availableOutputFileTypes.contains(.mov) { recConfig.outputFileType = .mov }
        Self.log.notice("""
            starting \(String(describing: req.mode), privacy: .public) \
            \(String(describing: req.source), privacy: .public) \
            \(config.width)x\(config.height) \
            codec=\(recConfig.videoCodecType.rawValue, privacy: .public) \
            file=\(recConfig.outputFileType.rawValue, privacy: .public) \
            mic=\(req.captureMic) sys=\(req.captureSystemAudio) \
            url=\(url.path, privacy: .private)
            """)

        finishResult = nil

        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        let output = SCRecordingOutput(configuration: recConfig, delegate: self)
        // Must be added *before* startCapture to catch the first sample.
        try stream.addRecordingOutput(output)
        self.stream = stream
        self.recordingOutput = output
        self.outputURL = url
        do { try await stream.startCapture() }
        catch {
            self.stream = nil
            self.recordingOutput = nil
            try? await stream.stopCapture()
            throw error
        }
        sessionDimensions = dimensions
        return url
    }

    /// Stops and waits for the file to be finalised before returning.
    /// Throws whatever the recording actually failed with, rather than
    /// pretending a file was written.
    @discardableResult
    func stop() async throws -> URL? {
        if let stopTask { return try await stopTask.value }
        guard recordingOutput != nil else { return nil }
        let stream = stream
        self.stream = nil
        let url = outputURL
        let task = Task<URL?, Error> {
            do { try await stream?.stopCapture() } catch {
                Self.log.error("stopCapture: \(error.localizedDescription, privacy: .private)")
            }
            defer { recordingOutput = nil }
            try await waitForFinish(timeout: 10)
            return url
        }
        stopTask = task
        return try await task.value
    }

    /// The delegate can fire before or after we start waiting, and on a bad day
    /// not at all — hence the stored result and the timeout.
    private func waitForFinish(timeout: TimeInterval) async throws {
        if let result = finishResult {
            finishResult = nil
            try result.get()
            return
        }
        let watchdog = Task { [weak self] in
            try? await Task.sleep(for: .seconds(timeout))
            guard !Task.isCancelled else { return }
            Self.log.error("timed out waiting for recordingOutputDidFinishRecording")
            self?.resumeFinish(.failure(Failure.finalizationTimeout))
        }
        defer { watchdog.cancel() }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            finish = c
        }
    }

    // MARK: - Helpers

    /// Small still of what `filter` covers, for the popover's source row.
    static func thumbnail(of filter: SCContentFilter, width: Int = 192) async throws -> CGImage {
        let config = SCStreamConfiguration()
        let rect = filter.contentRect
        let aspect = rect.width > 0 ? rect.height / rect.width : 0.625
        config.width = width
        config.height = max(2, Int((CGFloat(width) * aspect).rounded()))
        config.scalesToFit = true
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        config.captureResolution = .nominal
        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    }

    /// `preferred` if it is still connected, else the display under the mouse.
    private func pickDisplay(_ content: SCShareableContent,
                             preferred: CGDirectDisplayID?) throws -> SCDisplay {
        if let preferred, let d = content.displays.first(where: { $0.displayID == preferred }) {
            return d
        }
        if preferred != nil {
            Self.log.error("preferred display \(preferred!) not found; falling back to mouse display")
        }
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
        let id = screen?.displayID
        if let id, let d = content.displays.first(where: { $0.displayID == id }) { return d }
        guard let first = content.displays.first else { throw Failure.noDisplay }
        return first
    }

    static func newOutputURL(in directory: URL) -> URL {
        let f = DateFormatter()
        // Without a fixed locale, a 12-hour system clock rewrites HH → "h a"
        // and you get "Mool-2026-09-06-92440 PM.mov".
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd-HHmmss"
        let name = "Mool-\(f.string(from: Date()))"
        var url = directory.appendingPathComponent("\(name).mov")
        var suffix = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = directory.appendingPathComponent("\(name)-\(suffix).mov")
            suffix += 1
        }
        return url
    }

    private func resumeFinish(_ result: Result<Void, Error>) {
        if let c = finish {
            finish = nil
            c.resume(with: result)
        } else {
            finishResult = result
        }
    }
}

// MARK: - Delegates

extension ScreenRecorder: SCStreamDelegate {
    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        Self.log.error("stream stopped: \(error.localizedDescription, privacy: .private)")
        Task { @MainActor in
            // `stop()` clears `stream` before calling stopCapture, so a non-nil
            // stream here means nobody asked for this.
            // A late callback from a paused segment must not stop its successor.
            guard self.stream === stream else { return }
            self.stream = nil
            let onStreamEnded = self.onStreamEnded
            do {
                let url = try await self.stop()
                onStreamEnded?(url, error)
            } catch {
                onStreamEnded?(nil, error)
            }
        }
    }

    /// The user pressed the system stop control (macOS menu bar), not an error.
    static func isUserStop(_ error: Error) -> Bool {
        let ns = error as NSError
        return ns.domain == SCStreamErrorDomain
            && (ns.code == SCStreamError.userStopped.rawValue
                || ns.code == SCStreamError.systemStoppedStream.rawValue)
    }
}

extension ScreenRecorder: SCRecordingOutputDelegate {
    nonisolated func recordingOutputDidStartRecording(_ recordingOutput: SCRecordingOutput) {
        Self.log.notice("recording started")
    }

    nonisolated func recordingOutputDidFinishRecording(_ recordingOutput: SCRecordingOutput) {
        Self.log.notice("recording finished")
        Task { @MainActor in
            guard self.recordingOutput === recordingOutput else { return }
            self.resumeFinish(.success(()))
        }
    }

    nonisolated func recordingOutput(_ recordingOutput: SCRecordingOutput, didFailWithError error: Error) {
        Self.log.error("recording failed: \(error.localizedDescription, privacy: .private) \((error as NSError).domain, privacy: .public) \((error as NSError).code)")
        Task { @MainActor in
            guard self.recordingOutput === recordingOutput else { return }
            self.resumeFinish(.failure(error))
            guard self.stream != nil else { return }
            let onStreamEnded = self.onStreamEnded
            _ = try? await self.stop()
            onStreamEnded?(nil, error)
        }
    }
}

extension NSScreen {
    var displayID: CGDirectDisplayID? {
        deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    }
}
