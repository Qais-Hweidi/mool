import AppKit
import os
@preconcurrency import ScreenCaptureKit

/// The system "share your screen" panel (`SCContentSharingPicker`): Screens /
/// Windows tabs with live thumbnails, the same one Meet, FaceTime and Zoom show.
/// We only take the *choice* out of it (display or window ID) and keep building
/// the `SCContentFilter` ourselves, so the bubble burn-in and the window crop
/// stay under our control.
@MainActor
final class ContentPicker: NSObject {

    struct Pick: Sendable {
        let source: CaptureSource
        let label: String
    }

    enum Failure: LocalizedError {
        case unsupported
        var errorDescription: String? { "The picker returned something Mool can't record." }
    }

    nonisolated static let log = Logger(subsystem: "com.hweidiqais.mool", category: "picker")

    private var continuation: CheckedContinuation<Pick?, Error>?

    /// Shows the picker. Resolves to `nil` when the user cancels.
    /// `excludingWindowIDs` keeps our own chrome out of the Windows tab.
    func pick(excludingWindowIDs: [CGWindowID]) async throws -> Pick? {
        guard continuation == nil else { return nil }   // already up

        let picker = SCContentSharingPicker.shared
        var config = SCContentSharingPickerConfiguration()
        config.allowedPickerModes = [.singleDisplay, .singleWindow]
        config.excludedWindowIDs = excludingWindowIDs.map { Int($0) }
        // The crop is locked at stream start (R2); no mid-recording swaps.
        config.allowsChangingSelectedContent = false
        picker.defaultConfiguration = config
        picker.maximumStreamCount = 1
        picker.add(self)
        picker.isActive = true

        // Accessory app: the panel only comes forward if we are the active app.
        NSApp.activate(ignoringOtherApps: true)

        defer {
            picker.remove(self)
            picker.isActive = false
        }
        return try await withCheckedThrowingContinuation { c in
            continuation = c
            picker.present()
        }
    }

    private func finish(_ result: Result<Pick?, Error>) {
        guard let c = continuation else { return }
        continuation = nil
        c.resume(with: result)
    }

    // MARK: - Filter → choice

    /// Raw, Sendable facts pulled off the filter on the picker's queue.
    private struct RawPick: Sendable {
        enum Kind: Sendable { case display(CGDirectDisplayID), window(CGWindowID, app: String, title: String) }
        let kind: Kind
    }

    private nonisolated static func raw(from filter: SCContentFilter) -> RawPick? {
        switch filter.style {
        case .display:
            guard let d = filter.includedDisplays.first else { return nil }
            return RawPick(kind: .display(d.displayID))
        case .window:
            guard let w = filter.includedWindows.first else { return nil }
            return RawPick(kind: .window(w.windowID,
                                         app: w.owningApplication?.applicationName ?? "",
                                         title: w.title ?? ""))
        default:
            return nil
        }
    }

    private func pick(from raw: RawPick) -> Pick {
        switch raw.kind {
        case .display(let id):
            return Pick(source: .display(id), label: Self.displayName(id))
        case .window(let id, let app, let title):
            return Pick(source: .window(id), label: Self.windowLabel(app: app, title: title))
        }
    }

    static func displayName(_ id: CGDirectDisplayID) -> String {
        NSScreen.screens.first { $0.displayID == id }?.localizedName ?? "Display"
    }

    static func windowLabel(app: String, title: String) -> String {
        if title.isEmpty { return app }
        if app.isEmpty { return title }
        return "\(app) — \(title)"
    }
}

extension ContentPicker: SCContentSharingPickerObserver {
    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        Task { @MainActor in self.finish(.success(nil)) }
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker,
                                          didUpdateWith filter: SCContentFilter,
                                          for stream: SCStream?) {
        let raw = Self.raw(from: filter)
        Task { @MainActor in
            guard let raw else {
                self.finish(.failure(Failure.unsupported))
                return
            }
            self.finish(.success(self.pick(from: raw)))
        }
    }

    nonisolated func contentSharingPickerStartDidFailWithError(_ error: Error) {
        Self.log.error("picker failed: \(error.localizedDescription, privacy: .private)")
        Task { @MainActor in self.finish(.failure(error)) }
    }
}
