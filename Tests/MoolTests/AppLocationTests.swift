import Foundation
import Testing
@testable import Mool

struct AppLocationTests {
    @Test @MainActor func offersMoveOnlyFromDiskImagesAndTranslocation() {
        #expect(AppLocation.shouldOfferMove(running: URL(fileURLWithPath: "/Volumes/Mool/Mool.app")))
        #expect(AppLocation.shouldOfferMove(running: URL(fileURLWithPath: "/private/var/folders/x/T/AppTranslocation/ABC/d/Mool.app")))
        #expect(!AppLocation.shouldOfferMove(running: URL(fileURLWithPath: "/Applications/Mool.app")))
        #expect(!AppLocation.shouldOfferMove(running: URL(fileURLWithPath: "/Users/me/mool/build/Mool.app")))
    }

    @Test func installReplacesOldCopyAndDropsQuarantine() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AppLocationTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("image/Mool.app")
        let destination = root.appendingPathComponent("Applications/Mool.app")
        for app in [source, destination] {
            try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        }
        try Data("new".utf8).write(to: source.appendingPathComponent("Contents/marker"))
        try Data("old".utf8).write(to: destination.appendingPathComponent("Contents/marker"))
        let quarantine = Data("0083;00000000;Safari;".utf8)
        _ = quarantine.withUnsafeBytes { setxattr(source.path, "com.apple.quarantine", $0.baseAddress, $0.count, 0, 0) }

        // The old copy goes to the Trash; keep the test from touching the real one.
        try FileManager.default.removeItem(at: destination)
        try AppLocation.install(from: source, to: destination)

        #expect(try String(contentsOf: destination.appendingPathComponent("Contents/marker"), encoding: .utf8) == "new")
        #expect(getxattr(destination.path, "com.apple.quarantine", nil, 0, 0, 0) == -1)
    }
}
