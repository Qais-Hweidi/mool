import Foundation

/// A throwaway defaults suite kept in a temporary folder. A named suite would
/// leave a .plist in ~/Library/Preferences that cfprefsd writes back even
/// after the domain is removed.
struct TestDefaults {
    let folder: URL
    let suite: String
    let defaults: UserDefaults

    init(_ name: String) throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("\(name)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        suite = folder.appendingPathComponent("defaults").path
        guard let defaults = UserDefaults(suiteName: suite) else { throw CocoaError(.fileNoSuchFile) }
        self.defaults = defaults
    }

    func remove() {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
    }
}
