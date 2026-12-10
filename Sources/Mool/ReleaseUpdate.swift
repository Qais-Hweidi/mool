import Foundation

enum ReleaseUpdate {
    static var installedVersion: String? {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    }

    struct Release: Decodable {
        struct Asset: Decodable { let name: String }
        let tag_name: String
        let assets: [Asset]
    }

    enum Result: Equatable {
        case current, unpublished, download(String, URL)
    }

    enum CheckError: LocalizedError {
        case unavailable, invalidRelease, missingDownload

        var errorDescription: String? {
            switch self {
            case .unavailable: "Couldn’t reach GitHub Releases. Try again later."
            case .invalidRelease: "Couldn’t read the release version."
            case .missingDownload: "The new release has no DMG for this Mac yet."
            }
        }
    }

    static func check() async throws -> Result {
        let url = URL(string: "https://api.github.com/repos/Qais-Hweidi/mool/releases/latest")!
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw CheckError.unavailable }
        if http.statusCode == 404 { return .unpublished }
        guard http.statusCode == 200 else { throw CheckError.unavailable }
        let release = try JSONDecoder().decode(Release.self, from: data)
        #if arch(arm64)
        let architecture = "arm64"
        #else
        let architecture = "x86_64"
        #endif
        guard let installedVersion else { throw CheckError.invalidRelease }
        return try result(for: release, installed: installedVersion, architecture: architecture)
    }

    static func result(for release: Release, installed: String, architecture: String) throws -> Result {
        let tag = release.tag_name
        let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        func components(_ string: String) -> [Int]? {
            let parts = string.split(separator: ".", omittingEmptySubsequences: false)
            let numbers = parts.compactMap { part in
                part.allSatisfy { $0.isASCII && $0.isNumber } ? Int(part) : nil
            }
            return numbers.count == 3 && parts.count == 3 ? numbers : nil
        }
        guard let latest = components(version), let current = components(installed) else {
            throw CheckError.invalidRelease
        }
        guard current.lexicographicallyPrecedes(latest) else { return .current }
        let name = "Mool-\(version)-\(architecture).dmg"
        guard release.assets.contains(where: { $0.name == name }) else { throw CheckError.missingDownload }
        let url = URL(string: "https://github.com/Qais-Hweidi/mool/releases/download/")!
        return .download(version, url.appendingPathComponent(tag).appendingPathComponent(name))
    }
}
