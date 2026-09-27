import AppKit
import AVFoundation
import Combine
import os
@preconcurrency import ScreenCaptureKit

/// State machine. Owns permissions, the recorder, the bubble and floating recording controls.
@MainActor
final class RecordingController: ObservableObject {

    nonisolated static let log = Logger(subsystem: "com.hweidiqais.mool", category: "controller")

    enum Phase: Equatable {
        case idle
        case preparing
        case recording
        case pausing
        case paused
        case stopping
    }

    @Published private(set) var phase: Phase = .idle {
        didSet {
            Self.log.notice("phase \(String(describing: oldValue), privacy: .public) → \(String(describing: self.phase), privacy: .public)")
            onPhaseChange?(phase)
        }
    }
    @Published private(set) var errorMessage: String?
    @Published private(set) var warning: String?
    /// R4: macOS Video Effects own the background; Mool's own picker is hidden.
    @Published private(set) var systemEffectsActive = false
    @Published private(set) var elapsed: TimeInterval = 0
    @Published private(set) var fileSize: Int = 0
    /// Preview of the chosen display/window for the popover. nil = none yet.
    @Published private(set) var sourceThumbnail: CGImage?
    /// e.g. the chosen display is unplugged. Shown under the source title.
    @Published private(set) var sourceIssue: String?
    @Published private(set) var pickerBusy = false

    var isBusy: Bool { phase != .idle }
    var isRecording: Bool { phase == .recording }
    var canStop: Bool { phase == .recording || phase == .paused }

    private let recorder: any RecordingBackend
    private let cameraRecorder: any RecordingBackend
    private var recordingMode: CaptureMode = .screen
    private var session: RecordingSession?
    private var recordingRequest: ScreenRecorder.Request?
    private var uploadThisRecording = false
    private var uploadOptions = YouTubeUploadOptions()
    private let picker = ContentPicker()
    private let settings: Settings
    private(set) var bubble: BubbleWindow?
    /// Stay camera-off until controls or recording are explicitly opened.
    /// Temporary dismissal, separate from the saved camera preference.
    private var previewDismissed = true
    private var ticker: Timer?
    private let countdownTick: () async throws -> Void

    /// Supplied by the app delegate; the bubble's right-click menu.
    var contextMenu: (() -> NSMenu)?
    /// Supplied by the app delegate; a plain click on the bubble.
    var bubbleClicked: (() -> Void)?
    /// Supplied by the app delegate; restore controls after picking or a failed start.
    var showControls: (() -> Void)?
    var hideControls: (() -> Void)?
    var showRecordingToolbar: (() -> Void)?
    var hideRecordingToolbar: (() -> Void)?
    var showCountdown: ((Int) -> Void)?
    var hideCountdown: (() -> Void)?
    var revealFile: (URL) -> Void = { NSWorkspace.shared.activateFileViewerSelecting([$0]) }

    /// Window IDs of our own chrome, kept out of the recording.
    var chromeWindowIDs: () -> [CGWindowID] = { [] }
    var onPhaseChange: ((Phase) -> Void)?

    init(settings: Settings = .shared, recorder: any RecordingBackend = ScreenRecorder(),
         cameraRecorder: any RecordingBackend = CameraRecorder(),
         countdownTick: @escaping () async throws -> Void = { try await Task.sleep(for: .seconds(1)) }) {
        self.settings = settings
        self.recorder = recorder
        self.cameraRecorder = cameraRecorder
        self.countdownTick = countdownTick
        recorder.onStreamEnded = { [weak self] url, error in
            self?.streamEnded(url: url, error: error)
        }
        cameraRecorder.onStreamEnded = { [weak self] url, error in
            self?.streamEnded(url: url, error: error)
        }
    }

    /// YouTube initialization reads Keychain; never trigger it at app startup.
    private func prepareYouTube() {
        YouTubeUpload.shared.onUpdate = { [weak self] in
            // Successful uploads open their video in the browser. Only surface
            // controls automatically when an upload needs attention.
            guard let self, !self.isBusy, YouTubeUpload.shared.errorMessage != nil else { return }
            self.showControls?()
        }
    }

    // MARK: - Public

    func toggle() {
        switch phase {
        case .idle: Task { await start() }
        case .recording, .paused: Task { await stop() }
        default: break
        }
    }

    func start() async {
        guard phase == .idle else { return }
        errorMessage = nil
        previewDismissed = false
        phase = .preparing
        let outputDirectory = settings.recordingDirectory
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: outputDirectory.path, isDirectory: &isDirectory),
              isDirectory.boolValue, FileManager.default.isWritableFile(atPath: outputDirectory.path) else {
            fail("The recording folder is unavailable or not writable. Choose another folder in Settings.")
            return
        }
        // Snapshot the explicit choice before capture, including hotkey starts.
        uploadThisRecording = settings.youtubeUploadEnabled
        uploadOptions = settings.youtubeOptions
        if uploadThisRecording {
            prepareYouTube()
            do {
                try uploadOptions.validate()
                try await YouTubeUpload.shared.prepareRecording()
            }
            catch YouTubeUpload.RecordingPreparationError.uploadPending {
                fail(nil)
                return
            }
            catch { fail(error.localizedDescription); return }
        }
        hideControls?()

        if settings.micEnabled, await !ensureMicPermission() {
            fail("Microphone access denied. System Settings → Privacy & Security → Microphone.")
            return
        }

        if settings.mode == .screen, settings.source.isWindow {
            await refreshSource()   // resets to .activeDisplay if the window closed
            if !settings.source.isWindow {
                fail("The window you picked is gone. Choose again.")
                return
            }
        }

        await refreshBubble()
        if settings.mode == .cameraOnly, bubble?.isVisible != true {
            fail(warning ?? "Camera is unavailable. Check the camera and try again.")
            return
        }

        var req = ScreenRecorder.Request()
        req.outputDirectory = outputDirectory
        req.mode = settings.mode
        req.source = settings.source
        if let bubble, bubble.isVisible { req.bubbleWindowID = bubble.windowID }
        req.captureMic = settings.micEnabled
        req.micDeviceID = settings.resolvedMicDeviceID
        req.captureSystemAudio = settings.systemAudioEnabled
        req.screenResolution = settings.screenResolution
        req.cameraProfile = settings.cameraProfile
        req.fps = Int32(settings.mode == .cameraOnly ? settings.cameraFrameRate.rawValue : settings.screenFrameRate.rawValue)

        // Keep the source fixed when the user moves the toolbar to another display.
        if req.source == .activeDisplay,
           let display = (NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main)?.displayID {
            req.source = .display(display)
        }
        elapsed = 0
        fileSize = 0
        do {
            // Finish setup first so the countdown ends immediately before capture.
            // No recording backend runs while these numbers are on screen.
            do {
                defer { hideCountdown?() }
                for number in [3, 2, 1] {
                    showCountdown?(number)
                    try await countdownTick()
                }
            }
            let session = try RecordingSession(destination: outputDirectory)
            self.session = session
            req.outputDirectory = session.directory
            recordingMode = settings.mode
            showRecordingToolbar?() // Must exist before ScreenCaptureKit enumerates excluded windows.
            req.excludedWindowIDs = chromeWindowIDs()
            recordingRequest = req
            try await startSegment()
        } catch {
            recoverSession(error)
        }
    }

    private func startSegment() async throws {
        guard var req = recordingRequest else { return }
        req.excludedWindowIDs = chromeWindowIDs()
        if recordingMode == .cameraOnly {
            try await cameraRecorder.startSegment(req, bubble: bubble)
        } else {
            try await recorder.startSegment(req, bubble: bubble)
        }
        phase = .recording
        startTicker()
    }

    private func stopSegment() async throws -> URL? {
        if recordingMode == .cameraOnly { return try await cameraRecorder.stop() }
        return try await recorder.stop()
    }

    func pauseRecording() async {
        guard phase == .recording, let session else { return }
        phase = .pausing
        stopTicker()
        do {
            try await session.append(stopSegment())
            elapsed = session.duration
            fileSize = session.fileSize
            phase = .paused
        } catch {
            recoverSession(error)
        }
    }

    func resumeRecording() async {
        guard phase == .paused else { return }
        errorMessage = nil
        phase = .preparing
        do { try await startSegment() }
        catch {
            // A failed resume must not lose the sections already recorded.
            phase = .paused
            errorMessage = Self.describe(error)
            showControls?()
        }
    }

    func stop() async {
        guard canStop, let session else { return }
        let wasRecording = isRecording
        phase = .stopping
        stopTicker()
        do {
            if wasRecording { try await session.append(stopSegment()) }
            let url = try await session.finish()
            self.session = nil
            finished(url: url, error: nil)
        } catch {
            recoverSession(error)
        }
    }

    func restartRecording() async {
        guard await discardRecording() else { return }
        await start()
    }

    func deleteRecording() async {
        guard await discardRecording() else { return }
        showControls?()
    }

    private func discardRecording() async -> Bool {
        guard canStop, let session else { return false }
        let wasRecording = isRecording
        phase = .stopping
        stopTicker()
        // Even a failed finalization can be discarded after explicit confirmation.
        if wasRecording { _ = try? await stopSegment() }
        do { try session.discard() }
        catch { recoverSession(error); return false }
        self.session = nil
        recordingRequest = nil
        uploadThisRecording = false
        elapsed = 0
        fileSize = 0
        phase = .idle
        hideRecordingToolbar?()
        if !wantsBubble { bubble?.hide() }
        return true
    }

    /// Preserve all captured sections if capture or final assembly fails.
    private func recoverSession(_ error: Error) {
        let recoveryDirectory = session?.directory
        session = nil
        recordingRequest = nil
        uploadThisRecording = false
        let recovery = recoveryDirectory.map { " Recorded sections are kept in \($0.path)." } ?? ""
        fail(Self.describe(error) + recovery)
        if let recoveryDirectory { revealFile(recoveryDirectory) }
    }

    /// A system stop still assembles earlier sections of a paused/resumed recording.
    private func streamEnded(url: URL?, error: Error) {
        guard isRecording, let session else { return }
        phase = .stopping
        stopTicker()
        Task {
            do {
                try await session.append(url)
                let result = try await session.finish()
                self.session = nil
                finished(url: result, error: ScreenRecorder.isUserStop(error) ? nil : error)
            } catch { recoverSession(error) }
        }
    }

    private func finished(url: URL?, error: Error?) {
        hideRecordingToolbar?()
        recordingRequest = nil
        phase = .idle
        if let error {
            errorMessage = Self.describe(error)
        } else if let url, FileManager.default.fileExists(atPath: url.path) {
            if uploadThisRecording {
                YouTubeUpload.shared.enqueue(url, options: uploadOptions)
            } else {
                revealFile(url)
            }
        } else {
            errorMessage = "The recording produced no file. If macOS asked for "
                + "access to your recording folder and it was declined, allow it in "
                + "System Settings → Privacy & Security → Files and Folders."
        }
        if !wantsBubble { bubble?.hide() }
        uploadThisRecording = false
    }

    // MARK: - Bubble

    func dismissPreview() {
        guard !isBusy else { return }
        previewDismissed = true
        hideControls?()
        bubble?.hide()
    }

    func restorePreview() {
        prepareYouTube()
        previewDismissed = false
        Task { await refreshBubble() }
    }

    private var wantsBubble: Bool {
        !previewDismissed && (settings.bubbleEnabled || settings.mode == .cameraOnly)
    }

    /// The bubble is live outside recording too, so you can frame yourself.
    func refreshBubble() async {
        guard wantsBubble else {
            bubble?.hide()
            return
        }
        let b: BubbleWindow
        if let existing = bubble {
            b = existing
        } else {
            b = BubbleWindow()
            bubble = b
            b.$systemEffectsActive
                .receive(on: RunLoop.main)
                .assign(to: &$systemEffectsActive)
        }
        b.menuProvider = contextMenu
        b.onClick = bubbleClicked
        do {
            try await b.start()
        } catch {
            guard wantsBubble else {
                b.hide()
                return
            }
            warning = error.localizedDescription
            return
        }
        // A permission prompt or camera startup may finish after × was pressed.
        guard wantsBubble else {
            b.hide()
            return
        }
        warning = nil
    }

    func openSystemVideoEffects() {
        hideControls?()
        CameraEngine.openSystemVideoEffectsPanel()
    }

    // MARK: - Source (display / window)

    /// System picker. Hides the popover while the panel is up, brings it back after.
    func chooseSource() {
        guard !pickerBusy, !isBusy else { return }
        pickerBusy = true
        hideControls?()
        Task {
            defer { pickerBusy = false }
            do {
                if let pick = try await picker.pick(excludingWindowIDs: chromeWindowIDs()) {
                    Self.log.notice("picked \(String(describing: pick.source), privacy: .public) \"\(pick.label, privacy: .public)\"")
                    settings.source = pick.source
                    settings.sourceLabel = pick.label
                    sourceThumbnail = nil
                    errorMessage = nil
                } else {
                    Self.log.notice("picker cancelled")
                }
            } catch {
                errorMessage = Self.describe(error)
            }
            showControls?()
            await refreshSource()
        }
    }

    /// Back to the default: whichever display is under the mouse at record time.
    func resetSource() {
        settings.source = .activeDisplay
        settings.sourceLabel = ""
        sourceThumbnail = nil
        sourceIssue = nil
    }

    var sourceTitle: String {
        switch settings.source {
        case .activeDisplay: "Screen under cursor"
        case .display, .window: settings.sourceLabel.isEmpty ? "Chosen source" : settings.sourceLabel
        }
    }

    var sourceSubtitle: String {
        switch settings.source {
        case .activeDisplay: NSScreen.screens.count > 1 ? "Default · \(NSScreen.screens.count) displays" : "Default"
        case .display: "Display"
        case .window: "Window"
        }
    }

    /// Re-validates the pick against what is actually on screen, refreshes the
    /// label and the thumbnail. A closed window resets the pick to the default.
    func refreshSource() async {
        guard settings.mode == .screen else { return }
        sourceIssue = nil
        switch settings.source {
        case .activeDisplay:
            sourceThumbnail = nil

        case .display(let id):
            settings.sourceLabel = ContentPicker.displayName(id)
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(
                    false, onScreenWindowsOnly: true)
                guard let d = content.displays.first(where: { $0.displayID == id }) else {
                    sourceIssue = "Not connected — will record the screen under the cursor"
                    sourceThumbnail = nil
                    return
                }
                let mine = chromeWindowIDs()
                let excluded = content.windows.filter { mine.contains($0.windowID) }
                let filter = SCContentFilter(display: d, excludingWindows: excluded)
                sourceThumbnail = try await ScreenRecorder.thumbnail(of: filter)
            } catch {
                Self.log.error("thumbnail: \(error.localizedDescription, privacy: .public)")
            }

        case .window(let id):
            do {
                // Off-screen too, so a window on another Space isn't mistaken for closed.
                let content = try await SCShareableContent.excludingDesktopWindows(
                    false, onScreenWindowsOnly: false)
                guard let w = content.windows.first(where: { $0.windowID == id }) else {
                    resetSource()
                    return
                }
                settings.sourceLabel = ContentPicker.windowLabel(
                    app: w.owningApplication?.applicationName ?? "", title: w.title ?? "")
                let filter = SCContentFilter(desktopIndependentWindow: w)
                sourceThumbnail = try await ScreenRecorder.thumbnail(of: filter)
            } catch {
                Self.log.error("thumbnail: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    // MARK: - Internals

    private func fail(_ message: String?) {
        stopTicker()
        hideRecordingToolbar?()
        errorMessage = message
        phase = .idle
        showControls?()
    }

    private func startTicker() {
        stopTicker()
        let t = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                guard self.phase == .recording else { return }
                self.elapsed = (self.session?.duration ?? 0) + (self.recordingMode == .cameraOnly
                    ? self.cameraRecorder.recordedDuration : self.recorder.recordedDuration)
                self.fileSize = (self.session?.fileSize ?? 0) + (self.recordingMode == .cameraOnly
                    ? self.cameraRecorder.recordedFileSize : self.recorder.recordedFileSize)
            }
        }
        RunLoop.main.add(t, forMode: .common)
        ticker = t
    }

    private func stopTicker() {
        ticker?.invalidate()
        ticker = nil
    }

    private func ensureMicPermission() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: true
        case .notDetermined: await AVCaptureDevice.requestAccess(for: .audio)
        default: false
        }
    }

    static func describe(_ error: Error) -> String {
        let ns = error as NSError
        if ns.domain == SCStreamErrorDomain {
            switch ns.code {
            case -3801:
                return "Screen Recording permission denied. System Settings → Privacy & Security → Screen & System Audio Recording."
            default:
                return "ScreenCaptureKit error \(ns.code): \(ns.localizedDescription)"
            }
        }
        return error.localizedDescription
    }
}

extension TimeInterval {
    var clockString: String {
        let s = Int(self)
        return String(format: "%02d:%02d", s / 60, s % 60)
    }
}
