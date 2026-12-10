import Foundation
import Testing
@testable import Mool

struct RecordingDirectoryTests {
    @Test @MainActor func recordingFolderPersistsAcrossSettingsInstances() throws {
        let test = try TestDefaults("MoolTests")
        defer { test.remove() }
        let defaults = test.defaults
        let settings = Settings(defaults: defaults)
        #expect(settings.recordingDirectory.standardizedFileURL == FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads", isDirectory: true).standardizedFileURL)

        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("My recordings", isDirectory: true)
        settings.recordingDirectory = folder
        let restored = Settings(defaults: defaults)
        #expect(restored.recordingDirectory == folder)
        let output = ScreenRecorder.newOutputURL(in: restored.recordingDirectory)
        #expect(output.deletingLastPathComponent() == folder)
        #expect(output.pathExtension == "mov")
        #expect(output.lastPathComponent.hasPrefix("Mool-"))
    }
}
