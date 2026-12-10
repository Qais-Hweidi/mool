import AVFoundation
import Combine
import Foundation

enum CaptureMode: String, CaseIterable, Identifiable, Sendable {
    case screen, cameraOnly
    var id: String { rawValue }
    var label: String {
        switch self {
        case .screen: "Screen"
        case .cameraOnly: "Camera only"
        }
    }
}

/// What "Screen" records. Chosen through the system picker. `.activeDisplay`
/// is the default and the old behaviour: whichever display the mouse is on
/// when recording starts.
enum CaptureSource: Equatable, Sendable {
    case activeDisplay
    case display(CGDirectDisplayID)
    case window(CGWindowID)

    var isWindow: Bool { if case .window = self { true } else { false } }

    fileprivate var stored: [String: Any] {
        switch self {
        case .activeDisplay: ["kind": "active"]
        case .display(let id): ["kind": "display", "id": Int(id)]
        case .window(let id): ["kind": "window", "id": Int(id)]
        }
    }

    fileprivate init(stored: [String: Any]?) {
        let id = (stored?["id"] as? Int).flatMap { UInt32(exactly: $0) }
        switch (stored?["kind"] as? String, id) {
        case ("display", let id?): self = .display(id)
        case ("window", let id?): self = .window(id)
        default: self = .activeDisplay
        }
    }
}

enum BackgroundMode: String, CaseIterable, Identifiable, Sendable {
    case none, blur, image
    var id: String { rawValue }
    var label: String {
        switch self {
        case .none: "None"
        case .blur: "Blur"
        case .image: "Image"
        }
    }
}

enum BubbleSize: String, CaseIterable, Identifiable, Sendable {
    case small, medium, large
    var id: String { rawValue }
    var label: String { String(rawValue.first!).uppercased() }
    /// Points, on-screen diameter of the circular panel.
    var diameter: CGFloat {
        switch self {
        case .small: 140
        case .medium: 200
        case .large: 280
        }
    }
}

/// UserDefaults-backed prefs. Everything the popover can change lives here.
@MainActor
final class Settings: ObservableObject {
    static let shared = Settings()

    private let d: UserDefaults

    nonisolated static var defaultRecordingDirectory: URL {
        FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
    }

    @Published var recordingDirectory: URL {
        didSet { d.set(recordingDirectory.path, forKey: "recordingDirectory") }
    }

    @Published var mode: CaptureMode { didSet { d.set(mode.rawValue, forKey: "mode") } }
    @Published var source: CaptureSource { didSet { d.set(source.stored, forKey: "source") } }
    /// Human label for `source`, so the popover has something to show before
    /// the shareable-content lookup finishes (or if the window is gone).
    @Published var sourceLabel: String { didSet { d.set(sourceLabel, forKey: "sourceLabel") } }
    @Published var background: BackgroundMode { didSet { d.set(background.rawValue, forKey: "background") } }
    @Published var backgroundImagePath: String? { didSet { d.set(backgroundImagePath, forKey: "backgroundImagePath") } }
    @Published var bubbleSize: BubbleSize { didSet { d.set(bubbleSize.rawValue, forKey: "bubbleSize") } }
    @Published var bubbleEnabled: Bool { didSet { d.set(bubbleEnabled, forKey: "bubbleEnabled") } }
    @Published var mirror: Bool { didSet { d.set(mirror, forKey: "mirror") } }
    @Published var micEnabled: Bool { didSet { d.set(micEnabled, forKey: "micEnabled") } }
    @Published var systemAudioEnabled: Bool { didSet { d.set(systemAudioEnabled, forKey: "systemAudioEnabled") } }
    @Published var micDeviceID: String? { didSet { d.set(micDeviceID, forKey: "micDeviceID") } }
    @Published var youtubeUploadEnabled: Bool { didSet { d.set(youtubeUploadEnabled, forKey: "youtubeUploadEnabled") } }
    @Published var screenResolution: ScreenResolution { didSet { d.set(screenResolution.rawValue, forKey: "screenResolution") } }
    @Published var screenFrameRate: RecordingFrameRate { didSet { d.set(screenFrameRate.rawValue, forKey: "screenFrameRate") } }
    @Published var cameraResolution: CameraResolution { didSet { d.set(cameraResolution.rawValue, forKey: "cameraResolution") } }
    @Published var cameraFrameRate: RecordingFrameRate { didSet { d.set(cameraFrameRate.rawValue, forKey: "cameraFrameRate") } }

    var cameraProfile: CameraProfile { CameraProfile(resolution: cameraResolution, frameRate: cameraFrameRate) }

    // Per-recording metadata stays in memory until queued; visibility defaults to unlisted.
    @Published var youtubeOptions = YouTubeUploadOptions()

    init(defaults: UserDefaults = .standard) {
        d = defaults
        recordingDirectory = d.string(forKey: "recordingDirectory")
            .map { URL(fileURLWithPath: $0, isDirectory: true) } ?? Self.defaultRecordingDirectory
        d.register(defaults: [
            "mode": CaptureMode.screen.rawValue,
            "sourceLabel": "",
            "background": BackgroundMode.none.rawValue,
            "bubbleSize": BubbleSize.medium.rawValue,
            "bubbleEnabled": true,
            "mirror": true,
            "micEnabled": true,
            "systemAudioEnabled": true,
        ])
        // Old builds stored "fullScreen" / "window"; both are "screen" now.
        mode = CaptureMode(rawValue: d.string(forKey: "mode") ?? "") ?? .screen
        source = CaptureSource(stored: d.dictionary(forKey: "source"))
        sourceLabel = d.string(forKey: "sourceLabel") ?? ""
        background = BackgroundMode(rawValue: d.string(forKey: "background") ?? "") ?? .none
        backgroundImagePath = d.string(forKey: "backgroundImagePath")
        bubbleSize = BubbleSize(rawValue: d.string(forKey: "bubbleSize") ?? "") ?? .medium
        bubbleEnabled = d.bool(forKey: "bubbleEnabled")
        mirror = d.bool(forKey: "mirror")
        micEnabled = d.bool(forKey: "micEnabled")
        systemAudioEnabled = d.bool(forKey: "systemAudioEnabled")
        micDeviceID = d.string(forKey: "micDeviceID")
        youtubeUploadEnabled = d.bool(forKey: "youtubeUploadEnabled")
        screenResolution = ScreenResolution(rawValue: d.string(forKey: "screenResolution") ?? "") ?? .native
        screenFrameRate = RecordingFrameRate(rawValue: d.integer(forKey: "screenFrameRate")) ?? .fps60
        cameraResolution = CameraResolution(rawValue: d.string(forKey: "cameraResolution") ?? "") ?? .hd1080
        cameraFrameRate = RecordingFrameRate(rawValue: d.integer(forKey: "cameraFrameRate")) ?? .fps30
    }

    /// Resolved mic UID. Falls back to the *built-in* mic rather than the system
    /// default — a Bluetooth headset default is 16 kHz HFP, telephone quality.
    var resolvedMicDeviceID: String? {
        if let id = micDeviceID, AudioDevices.shared.inputs.contains(where: { $0.uniqueID == id }) {
            return id
        }
        return AudioDevices.shared.builtIn?.uniqueID
    }
}

@MainActor
final class AudioDevices: ObservableObject {
    static let shared = AudioDevices()
    private let discovery: AVCaptureDevice.DiscoverySession
    private var observation: NSKeyValueObservation?
    @Published private(set) var inputs: [AVCaptureDevice]

    private init() {
        discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .external],
            mediaType: .audio,
            position: .unspecified
        )
        inputs = discovery.devices
        observation = discovery.observe(\.devices) { [weak self] _, _ in
            Task { @MainActor in
                guard let self else { return }
                self.inputs = self.discovery.devices
            }
        }
    }

    var builtIn: AVCaptureDevice? {
        let all = inputs
        return all.first { $0.uniqueID == "BuiltInMicrophoneDevice" }
            ?? all.first { $0.localizedName.localizedCaseInsensitiveContains("MacBook") }
            ?? all.first
    }
}
