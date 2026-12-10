import AppKit
import AVFoundation
import SwiftUI

/// The three macOS permissions Mool records with, asked for together on first
/// launch so the screen recording "Quit & Reopen" happens during setup rather
/// than at the first recording.
@MainActor
final class Permissions: ObservableObject {
    static let shared = Permissions()

    enum Kind: CaseIterable, Identifiable {
        case screen, camera, microphone
        var id: Self { self }

        var title: String {
            switch self {
            case .screen: "Screen & System Audio Recording"
            case .camera: "Camera"
            case .microphone: "Microphone"
            }
        }

        var reason: String {
            switch self {
            case .screen: "To record your screen and computer audio."
            case .camera: "For the camera bubble."
            case .microphone: "To record your voice."
            }
        }

        var settingsURL: URL {
            let pane = switch self {
            case .screen: "Privacy_ScreenCapture"
            case .camera: "Privacy_Camera"
            case .microphone: "Privacy_Microphone"
            }
            return URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!
        }
    }

    enum Status { case allowed, notAsked, denied }

    @Published private(set) var statuses: [Kind: Status] = [:]
    @Published var introDone: Bool {
        didSet { UserDefaults.standard.set(introDone, forKey: "permissionsIntroDone") }
    }

    private init() {
        introDone = UserDefaults.standard.bool(forKey: "permissionsIntroDone")
        refresh()
        if allAllowed { introDone = true }
    }

    var allAllowed: Bool { Kind.allCases.allSatisfy { statuses[$0] == .allowed } }

    func refresh() {
        statuses = Dictionary(uniqueKeysWithValues: Kind.allCases.map { ($0, Self.status($0)) })
    }

    /// Shows the system prompt the first time; after that macOS won't prompt
    /// again, so this opens the matching System Settings pane instead.
    func request(_ kind: Kind, reopenControls: @escaping () -> Void) {
        switch kind {
        case .screen:
            let asked = UserDefaults.standard.bool(forKey: "screenCaptureRequested")
            UserDefaults.standard.set(true, forKey: "screenCaptureRequested")
            // macOS asks to Quit & Reopen Mool once it's turned on in Settings.
            if asked { NSWorkspace.shared.open(kind.settingsURL) } else { _ = CGRequestScreenCaptureAccess() }
            refresh()
        case .camera, .microphone:
            let media: AVMediaType = kind == .camera ? .video : .audio
            guard AVCaptureDevice.authorizationStatus(for: media) == .notDetermined else {
                NSWorkspace.shared.open(kind.settingsURL)
                return
            }
            Task {
                _ = await AVCaptureDevice.requestAccess(for: media)
                refresh()
                // The system prompt takes focus, which closes the controls.
                reopenControls()
            }
        }
    }

    private static func status(_ kind: Kind) -> Status {
        switch kind {
        case .screen:
            if CGPreflightScreenCaptureAccess() { return .allowed }
            return UserDefaults.standard.bool(forKey: "screenCaptureRequested") ? .denied : .notAsked
        case .camera, .microphone:
            switch AVCaptureDevice.authorizationStatus(for: kind == .camera ? .video : .audio) {
            case .authorized: return .allowed
            case .notDetermined: return .notAsked
            default: return .denied
            }
        }
    }
}

/// First-launch screen in the controls.
struct PermissionsView: View {
    @ObservedObject var permissions = Permissions.shared
    var reopenControls: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Mool needs a few permissions to record.")
                .font(.callout)
            ForEach(Permissions.Kind.allCases) { kind in
                row(kind)
            }
            if permissions.statuses[.screen] != .allowed {
                Text("After you turn on Screen & System Audio Recording, macOS asks you to quit and reopen Mool.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Button {
                permissions.introDone = true
            } label: {
                HStack { Spacer(); Text(permissions.allAllowed ? "Continue" : "Skip for now"); Spacer() }
            }
            .buttonStyle(.borderedProminent)
            .tint(permissions.allAllowed ? .accentColor : .gray)
            .controlSize(.large)
        }
        .onAppear { permissions.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            permissions.refresh()
        }
    }

    private func row(_ kind: Permissions.Kind) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: permissions.statuses[kind] == .allowed ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(permissions.statuses[kind] == .allowed ? Color.green : Color.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(kind.title)
                Text(kind.reason).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            if permissions.statuses[kind] != .allowed {
                Button(permissions.statuses[kind] == .denied ? "Open Settings" : "Allow") {
                    permissions.request(kind, reopenControls: reopenControls)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
    }
}
