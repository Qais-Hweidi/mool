import Foundation
import Testing
@testable import Mool

struct ReleaseUpdateTests {
    private let release = ReleaseUpdate.Release(tag_name: "v0.10.0", assets: [
        .init(name: "Mool-0.10.0-arm64.dmg"), .init(name: "Mool-0.10.0-x86_64.dmg")
    ])

    @Test(arguments: ["arm64", "x86_64"])
    func selectsNewerVersionAndMatchingDMG(arch: String) throws {
        let result = try ReleaseUpdate.result(for: release, installed: "0.9.0", architecture: arch)
        let expected = URL(string: "https://github.com/Qais-Hweidi/mool/releases/download/v0.10.0/Mool-0.10.0-\(arch).dmg")!
        #expect(result == .download("0.10.0", expected))
    }

    @Test(arguments: ["0.10.0", "1.0.0"])
    func currentOrNewerBuildSkipsDownload(installed: String) throws {
        #expect(try ReleaseUpdate.result(for: release, installed: installed, architecture: "arm64") == .current)
    }

    @Test func rejectsInvalidVersionOrMissingDMG() {
        #expect(throws: ReleaseUpdate.CheckError.self) {
            try ReleaseUpdate.result(for: release, installed: "unknown", architecture: "arm64")
        }
        #expect(throws: ReleaseUpdate.CheckError.self) {
            try ReleaseUpdate.result(for: .init(tag_name: "v1.0.0", assets: []), installed: "0.1.0", architecture: "arm64")
        }
    }
}
