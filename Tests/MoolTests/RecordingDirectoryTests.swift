import Foundation
import Testing
@testable import Mool

struct RecordingDirectoryTests {
    @Test @MainActor func recordingFolderPersistsAcrossSettingsInstances() throws {
        let suite = "MoolTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = Settings(defaults: defaults)
        #expect(settings.recordingDirectory == Settings.defaultRecordingDirectory)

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
