import AppKit

/// Offers to move Mool into Applications when it's opened straight from the
/// downloaded disk image. macOS runs such a launch from a temporary
/// "translocated" copy, so an Open Anyway approval there doesn't carry over to
/// the copy in Applications, and the user would be blocked a second time.
@MainActor
enum AppLocation {
    static let applications = URL(fileURLWithPath: "/Applications/Mool.app")

    /// The bundle as the user sees it: the disk image path, not the translocated copy.
    static func originalBundleURL(of bundle: URL = Bundle.main.bundleURL) -> URL {
        guard bundle.path.contains("/AppTranslocation/"),
              let security = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_NOW),
              let symbol = dlsym(security, "SecTranslocateCreateOriginalPathForURL") else { return bundle }
        typealias Original = @convention(c) (CFURL, UnsafeMutablePointer<Unmanaged<CFError>?>?) -> Unmanaged<CFURL>?
        let original = unsafeBitCast(symbol, to: Original.self)
        return original(bundle as CFURL, nil)?.takeRetainedValue() as URL? ?? bundle
    }

    static func shouldOfferMove(running bundle: URL) -> Bool {
        bundle.path.contains("/AppTranslocation/") || bundle.path.hasPrefix("/Volumes/")
    }

    /// Returns true when Mool is quitting to relaunch from Applications.
    static func offerMoveIfNeeded() -> Bool {
        guard shouldOfferMove(running: Bundle.main.bundleURL) else { return false }
        let source = originalBundleURL()
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = "Move Mool to Applications?"
        alert.informativeText = "Mool is running from the downloaded disk image. Move it to Applications so it opens normally from now on."
        alert.addButton(withTitle: "Move to Applications")
        alert.addButton(withTitle: "Not Now")
        guard alert.runModal() == .alertFirstButtonReturn else { return false }
        do {
            try install(from: source, to: applications)
        } catch {
            let failed = NSAlert()
            failed.messageText = "Couldn’t move Mool"
            failed.informativeText = "Drag Mool from the disk image into Applications, then open it from there.\n\n\(error.localizedDescription)"
            failed.runModal()
            return false
        }
        relaunch(applications, ejecting: source)
        return true
    }

    /// Copies the app, replacing an older copy. It's the same app the user just
    /// approved with Open Anyway, so the copy drops the download quarantine
    /// instead of being blocked again.
    nonisolated static func install(from source: URL, to destination: URL) throws {
        let files = FileManager.default
        if files.fileExists(atPath: destination.path) {
            try files.trashItem(at: destination, resultingItemURL: nil)
        }
        try files.copyItem(at: source, to: destination)
        let xattr = Process()
        xattr.executableURL = URL(fileURLWithPath: "/usr/bin/xattr")
        xattr.arguments = ["-dr", "com.apple.quarantine", destination.path]
        try xattr.run()
        xattr.waitUntilExit()
    }

    /// Opens the new copy once this process has exited, then ejects the disk image.
    private static func relaunch(_ app: URL, ejecting source: URL) {
        let parts = source.pathComponents
        let volume = parts.count > 2 && parts[1] == "Volumes" ? "/Volumes/\(parts[2])" : ""
        let script = """
            while /bin/kill -0 "$1" 2>/dev/null; do /bin/sleep 0.2; done
            [ -n "$2" ] && /usr/bin/hdiutil detach -quiet "$2"
            /usr/bin/open "$3"
            """
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        shell.arguments = ["-c", script, "sh", String(ProcessInfo.processInfo.processIdentifier), volume, app.path]
        try? shell.run()
        NSApp.terminate(nil)
    }
}
