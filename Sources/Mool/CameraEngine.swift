@preconcurrency import AVFoundation
import CoreMedia

/// A camera frame handed across queues. CVPixelBuffer isn't Sendable; the
/// buffer is read-only downstream, so the box is safe.
struct PixelFrame: @unchecked Sendable {
    let buffer: CVPixelBuffer
    let time: CMTime
}

/// AVCaptureSession → CVPixelBuffer stream on a dedicated serial queue.
final class CameraEngine: NSObject, @unchecked Sendable {


    enum Failure: LocalizedError {
        case denied, noCamera
        case unsupportedProfile(CameraProfile)
        var errorDescription: String? {
            switch self {
            case .denied: "Camera access denied. System Settings → Privacy & Security → Camera."
            case .noCamera: "No camera found."
            case .unsupportedProfile(let profile): "This camera does not support \(profile.resolution.label) at \(profile.frameRate.label). Choose another camera resolution or FPS in Settings."
            }
        }
    }

    private let session = AVCaptureSession()
    private let output = AVCaptureVideoDataOutput()
    private var activeProfile: CameraProfile?
    private let queue = DispatchQueue(label: "com.hweidiqais.mool.camera", qos: .userInitiated)

    /// Called on the camera queue for every frame.
    var onFrame: (@Sendable (PixelFrame) -> Void)?

    private(set) var device: AVCaptureDevice?

    var isRunning: Bool { session.isRunning }

    /// R4: macOS Video Effects (Portrait, Background) composite *before* frames
    /// reach us. While either is on, macOS owns the background and Mool's own
    /// segmentation is switched off rather than stacked on top.
    var systemEffectsActive: Bool {
        guard let device else { return false }
        return device.isPortraitEffectActive || device.isBackgroundReplacementActive
    }

    /// Called on the main queue whenever `systemEffectsActive` may have changed
    /// (Control Center toggles while we're running).
    var onSystemEffectsChange: (@Sendable (Bool) -> Void)?
    private var effectObservations: [NSKeyValueObservation] = []

    static func openSystemVideoEffectsPanel() {
        AVCaptureDevice.showSystemUserInterface(.videoEffects)
    }

    func start(cameraOnly: Bool = true, profile: CameraProfile = .init()) async throws {
        guard await Self.ensurePermission() else { throw Failure.denied }
        // Serialize startup with stop so quickly reopening a dismissed bubble
        // cannot observe the old session running and then let a queued stop win.
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            queue.async { [self] in
                do {
                    let desired = cameraOnly ? profile : CameraProfile(resolution: .hd720, frameRate: .fps30)
                    let device = try Self.pickCamera()
                    if activeProfile != desired || self.device?.uniqueID != device.uniqueID || !session.isRunning {
                        guard let format = Self.format(for: desired, on: device) else {
                            throw Failure.unsupportedProfile(desired)
                        }
                        session.beginConfiguration()
                        do {
                            defer { session.commitConfiguration() }
                            let oldInput = session.inputs.first as? AVCaptureDeviceInput
                            if oldInput?.device.uniqueID != device.uniqueID {
                                for input in session.inputs { session.removeInput(input) }
                                let input = try AVCaptureDeviceInput(device: device)
                                guard session.canAddInput(input) else { throw Failure.noCamera }
                                session.addInput(input)
                            }
                            let preset: AVCaptureSession.Preset = switch desired.resolution {
                            case .hd720: .hd1280x720
                            case .hd1080: .hd1920x1080
                            case .uhd4K: .hd4K3840x2160
                            }
                            guard session.canSetSessionPreset(preset) else { throw Failure.unsupportedProfile(desired) }
                            // Apply the preset before selecting the exact format and frame rate.
                            session.sessionPreset = preset
                            if session.outputs.isEmpty {
                                output.alwaysDiscardsLateVideoFrames = true
                                output.videoSettings = [
                                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
                                ]
                                output.setSampleBufferDelegate(self, queue: queue)
                                guard session.canAddOutput(output) else { throw Failure.noCamera }
                                session.addOutput(output)
                            }
                            try device.lockForConfiguration()
                            defer { device.unlockForConfiguration() }
                            device.activeFormat = format
                            let interval = CMTime(value: 1, timescale: Int32(desired.frameRate.rawValue))
                            device.activeVideoMinFrameDuration = interval
                            device.activeVideoMaxFrameDuration = interval
                        }
                        self.device = device
                        activeProfile = desired
                        observeSystemEffects(on: device)
                    }
                    if !session.isRunning { session.startRunning() }
                    c.resume()
                } catch {
                    c.resume(throwing: error)
                }
            }
        }
    }

    func stop() {
        let session = self.session
        queue.async { if session.isRunning { session.stopRunning() } }
    }

    private func observeSystemEffects(on device: AVCaptureDevice) {
        effectObservations.removeAll()
        let handler: @Sendable (AVCaptureDevice, NSKeyValueObservedChange<Bool>) -> Void = {
            [weak self] _, _ in
            guard let self else { return }
            let active = self.systemEffectsActive
            DispatchQueue.main.async { self.onSystemEffectsChange?(active) }
        }
        effectObservations = [
            device.observe(\.isPortraitEffectActive, options: [.new], changeHandler: handler),
            device.observe(\.isBackgroundReplacementActive, options: [.new], changeHandler: handler),
        ]
    }

    static func supportedProfiles() -> Set<CameraProfile> {
        guard let device = try? pickCamera() else { return [] }
        return Set(CameraResolution.allCases.flatMap { resolution in
            RecordingFrameRate.allCases.compactMap { rate in
                let profile = CameraProfile(resolution: resolution, frameRate: rate)
                return format(for: profile, on: device) == nil ? nil : profile
            }
        })
    }

    private static func format(for profile: CameraProfile, on device: AVCaptureDevice) -> AVCaptureDevice.Format? {
        device.formats.first { format in
            let dimensions = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            return format.videoSupportedFrameRateRanges.contains {
                profile.matches(width: dimensions.width, height: dimensions.height,
                                minimumFPS: $0.minFrameRate, maximumFPS: $0.maxFrameRate)
            }
        }
    }

    private static func pickCamera() throws -> AVCaptureDevice {
        let found = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera],
            mediaType: .video,
            position: .unspecified
        ).devices
        guard let device = found.first(where: { $0.deviceType == .builtInWideAngleCamera })
                ?? found.first
        else { throw Failure.noCamera }
        return device
    }

    private static func ensurePermission() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: true
        case .notDetermined: await AVCaptureDevice.requestAccess(for: .video)
        default: false
        }
    }
}

extension CameraEngine: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput,
                       didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        guard let clock = session.synchronizationClock else { return }
        let time = CMSyncConvertTime(CMSampleBufferGetPresentationTimeStamp(sampleBuffer),
                                    from: clock, to: CMClockGetHostTimeClock())
        onFrame?(PixelFrame(buffer: buffer, time: time))
    }
}
