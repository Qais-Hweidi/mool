import AppKit
import AVFoundation
import OSLog

/// State dump + recent log capture, for "why did it do that".
///
/// Logging rules in this app:
///   `.notice`  — persisted by macOS. Lifecycle: launch, phase changes, stream
///                start/stop, and picker results.
///                `make.sh diag` prints these after the fact.
///   `.info`    — memory only, chatty geometry. Visible in `make.sh logs`
///                (live) or in a Copy Diagnostics dump while the app runs.
///   `.error`   — persisted. Anything that failed.
@MainActor
enum Diagnostics {

    nonisolated static let log = Logger(subsystem: subsystem, category: "diag")
    nonisolated static let subsystem = "com.hweidiqais.mool"

    /// "0.1 (20260906.221530)" — make.sh stamps CFBundleVersion with the build time.
    static var buildStamp: String {
        let info = Bundle.main.infoDictionary ?? [:]
        let v = info["CFBundleShortVersionString"] as? String ?? "?"
        let b = info["CFBundleVersion"] as? String ?? "?"
        return "\(v) (\(b))"
    }

    /// Everything that doesn't need the app delegate: build, machine, screens,
    /// permissions, settings. The delegate appends its own lines.
    static func environment() -> [String] {
        var out: [String] = []
        let os = ProcessInfo.processInfo.operatingSystemVersionString
        out.append("Mool \(buildStamp) · \(Bundle.main.bundlePath) · macOS \(os)")
        if let exe = Bundle.main.executableURL,
           let date = try? exe.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate {
            out.append("binary built \(date.formatted(date: .abbreviated, time: .standard))")
        }
        out.append("frontmost: \(NSWorkspace.shared.frontmostApplication?.localizedName ?? "?")")

        for s in NSScreen.screens {
            var line = "screen \"\(s.localizedName)\" id=\(s.displayID.map(String.init) ?? "?") frame=\(NSStringFromRect(s.frame)) visible=\(NSStringFromRect(s.visibleFrame))"
            if let r = s.auxiliaryTopRightArea {
                line += " notch: right-of-notch=\(NSStringFromRect(r))"
            }
            out.append(line)
        }

        out.append("permissions: screen=\(CGPreflightScreenCaptureAccess() ? "granted" : "NOT granted")"
                   + " camera=\(describe(AVCaptureDevice.authorizationStatus(for: .video)))"
                   + " mic=\(describe(AVCaptureDevice.authorizationStatus(for: .audio)))")

        let s = Settings.shared
        out.append("settings: mode=\(s.mode.rawValue) source=\(s.source) label=\"\(s.sourceLabel)\""
                   + " bubble=\(s.bubbleEnabled) bg=\(s.background.rawValue) mic=\(s.micEnabled) sys=\(s.systemAudioEnabled)"
                   + " cursor=\(s.mode == .screen)"
                   + " screen=\(s.screenResolution.label)/\(s.screenFrameRate.label)"
                   + " camera=\(s.cameraResolution.label)/\(s.cameraFrameRate.label)"
                   + " folder=\(s.recordingDirectory.path)")
        return out
    }

    private static func describe(_ a: AVAuthorizationStatus) -> String {
        switch a {
        case .authorized: "granted"
        case .denied: "denied"
        case .restricted: "restricted"
        case .notDetermined: "not asked"
        @unknown default: "?"
        }
    }

    /// This process's log lines (all levels, including the memory-only `.info`
    /// ones) from the last `minutes`.
    static func recentLog(minutes: Int = 120, limit: Int = 600) -> [String] {
        do {
            let store = try OSLogStore(scope: .currentProcessIdentifier)
            let since = store.position(date: Date().addingTimeInterval(-Double(minutes) * 60))
            let predicate = NSPredicate(format: "subsystem == %@", subsystem)
            let entries = try store.getEntries(at: since, matching: predicate)
            let fmt = Date.FormatStyle(date: .omitted, time: .standard)
            var lines: [String] = []
            for case let e as OSLogEntryLog in entries {
                lines.append("\(e.date.formatted(fmt)) \(level(e.level)) [\(e.category)] \(e.composedMessage)")
            }
            return Array(lines.suffix(limit))
        } catch {
            return ["(could not read log store: \(error.localizedDescription))"]
        }
    }

    private static func level(_ l: OSLogEntryLog.Level) -> String {
        switch l {
        case .debug: "D"
        case .info: "I"
        case .notice: "N"
        case .error: "E"
        case .fault: "F"
        default: "?"
        }
    }

    static var logDir: URL {
        FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs/Mool", isDirectory: true)
    }

    /// Writes the report to ~/Library/Logs/Mool/ and, if asked, onto the clipboard.
    @discardableResult
    static func save(_ report: String, toClipboard: Bool) -> URL? {
        if toClipboard {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(report, forType: .string)
        }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd-HHmmss"
        let url = logDir.appendingPathComponent("diag-\(f.string(from: Date())).txt")
        do {
            try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
            try report.write(to: url, atomically: true, encoding: .utf8)
            return url
        } catch {
            log.error("could not write diagnostics: \(error.localizedDescription, privacy: .private)")
            return nil
        }
    }

}
