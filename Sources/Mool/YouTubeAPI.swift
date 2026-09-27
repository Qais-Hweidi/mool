import Foundation

enum YouTubePrivacy: String, Codable, CaseIterable, Sendable {
    case unlisted, `private`, `public`
    var label: String { rawValue.capitalized }
    var explanation: String {
        switch self {
        case .unlisted: "Anyone with the link can watch."
        case .private: "Only you and people invited through YouTube can watch."
        case .public: "Anyone can find and watch this video."
        }
    }
}

struct YouTubeUploadOptions: Codable, Sendable {
    var title = ""
    var description = ""
    var privacy: YouTubePrivacy = .unlisted

    func validate() throws {
        guard title.count <= 100, !title.contains("<"), !title.contains(">") else {
            throw YouTubeError(message: "Use a YouTube title of at most 100 characters without < or >.")
        }
        guard description.utf8.count <= 5000, !description.contains("<"), !description.contains(">") else {
            throw YouTubeError(message: "Use a YouTube description of at most 5,000 UTF-8 bytes without < or >.")
        }
    }
}

struct YouTubeError: LocalizedError {
    let message: String
    var status: Int? = nil
    var errorDescription: String? { message }
}

struct YouTubeHTTPResponse: Sendable {
    let data: Data
    let response: HTTPURLResponse
}

/// Never follow a redirect with an OAuth token or mistake a resumable 308 for one.
private final class YouTubeSessionDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

enum YouTubeHTTP {
    private static let session = URLSession(configuration: .ephemeral,
                                            delegate: YouTubeSessionDelegate(), delegateQueue: nil)

    static func send(_ request: URLRequest) async throws -> YouTubeHTTPResponse {
        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse else {
            throw YouTubeError(message: "YouTube returned an invalid response.")
        }
        return .init(data: data, response: response)
    }

    static func check(_ result: YouTubeHTTPResponse, allowing: Set<Int> = [200, 201]) throws {
        let status = result.response.statusCode
        guard !allowing.contains(status) else { return }
        // Do not expose request URLs, tokens, or raw server responses in UI/logs.
        let json = try? JSONSerialization.jsonObject(with: result.data) as? [String: Any]
        let detail = json?["error"] as? [String: Any]
        let reason = (detail?["errors"] as? [[String: Any]])?.first?["reason"] as? String
        let knownReasons = [
            "quotaExceeded": "Mool's shared YouTube API quota has been reached. Try again after the daily reset.",
            "dailyLimitExceeded": "Mool's shared YouTube API quota has been reached. Try again after the daily reset.",
            "uploadLimitExceeded": "Your YouTube channel's upload limit has been reached. Try again later.",
            "accessNotConfigured": "Enable YouTube Data API v3 in this Google Cloud project, then try again.",
            "youtubeSignupRequired": "Create a YouTube channel for this Google account, then connect again.",
        ]
        if let reason, let message = knownReasons[reason] {
            throw YouTubeError(message: message, status: status)
        }
        let message: String
        switch status {
        case 401: message = "YouTube access expired. Disconnect and connect YouTube again."
        case 403: message = "YouTube denied this request. Check API access, your channel, and the project's quota in Google Cloud."
        case 404, 410: message = "This YouTube upload is no longer available. Check YouTube Studio; your local recording is safe."
        case 429: message = "YouTube's request limit was reached. Try again later."
        case 500...599: message = "YouTube is temporarily unavailable. Try again shortly."
        default: message = "YouTube could not complete this request (HTTP \(status)). Check your channel in YouTube Studio."
        }
        throw YouTubeError(message: message, status: status)
    }
}

struct YouTubeVideo: Decodable, Sendable {
    struct Status: Decodable, Sendable {
        var uploadStatus: String?
        var privacyStatus: String?
        var rejectionReason: String?
        var failureReason: String?
    }
    struct Processing: Decodable, Sendable { var processingStatus: String? }
    let id: String
    var status: Status?
    var processingDetails: Processing?

    var shareURL: URL? {
        guard id.count == 11, id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }) else { return nil }
        return URL(string: "https://youtu.be/\(id)")
    }

    /// Only advertise a processed video when it matches the user's explicit visibility choice.
    /// Default unlisted jobs never treat audit-restricted private uploads as shareable.
    func readyURL(privacy: YouTubePrivacy = .unlisted) throws -> URL? {
        if ["failed", "rejected", "deleted"].contains(status?.uploadStatus ?? "")
            || ["failed", "terminated"].contains(processingDetails?.processingStatus ?? "") {
            throw YouTubeError(message: "YouTube could not process this recording. Check YouTube Studio; your local file is safe.")
        }
        guard status?.uploadStatus == "processed"
            || processingDetails?.processingStatus == "succeeded" else { return nil }
        guard status?.privacyStatus == privacy.rawValue else {
            throw YouTubeError(message: "The video is uploaded, but its visibility does not match your selected \(privacy.label) setting. Unaudited Google API projects are restricted to private uploads. Check YouTube Studio and the project's YouTube API audit status.")
        }
        guard let url = shareURL else { throw YouTubeError(message: "YouTube returned an invalid video ID.") }
        return url
    }
}

@MainActor
final class YouTubeAPI {
    typealias Transport = @Sendable (URLRequest) async throws -> YouTubeHTTPResponse
    private let transport: Transport
    private let token: @MainActor (_ forceRefresh: Bool) async throws -> String
    static let chunkSize = 8 * 1024 * 1024  // bounded memory, multiple of 256 KiB

    init(transport: @escaping Transport = YouTubeHTTP.send,
         token: @escaping @MainActor (Bool) async throws -> String) {
        self.transport = transport
        self.token = token
    }

    private func send(_ request: URLRequest) async throws -> YouTubeHTTPResponse {
        var request = request
        request.timeoutInterval = 120
        request.setValue("Bearer \(try await token(false))", forHTTPHeaderField: "Authorization")
        let result = try await transport(request)
        if result.response.statusCode == 401 {
            request.setValue("Bearer \(try await token(true))", forHTTPHeaderField: "Authorization")
            return try await transport(request)
        }
        return result
    }

    func begin(title: String, size: Int64, description: String = "", privacy: YouTubePrivacy = .unlisted) async throws -> URL {
        try YouTubeUploadOptions(title: title, description: description, privacy: privacy).validate()
        var request = URLRequest(url: URL(string: "https://www.googleapis.com/upload/youtube/v3/videos?uploadType=resumable&part=snippet,status&notifySubscribers=false")!)
        request.httpMethod = "POST"
        request.setValue("application/json; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        request.setValue("video/quicktime", forHTTPHeaderField: "X-Upload-Content-Type")
        request.setValue(String(size), forHTTPHeaderField: "X-Upload-Content-Length")
        let cleanTitle = String(title.replacingOccurrences(of: "<", with: "")
            .replacingOccurrences(of: ">", with: "").prefix(100))
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "snippet": ["title": cleanTitle.isEmpty ? "Mool recording" : cleanTitle, "categoryId": "22", "description": description],
            "status": ["privacyStatus": privacy.rawValue],
        ])
        let result = try await send(request)
        try YouTubeHTTP.check(result)
        guard let location = result.response.value(forHTTPHeaderField: "Location"),
              let url = URL(string: location), Self.isUploadURL(url) else {
            throw YouTubeError(message: "YouTube returned an invalid upload location.")
        }
        return url
    }

    static func isUploadURL(_ url: URL) -> Bool {
        url.scheme == "https" && url.host == "www.googleapis.com"
            && (url.port == nil || url.port == 443) && url.user == nil && url.password == nil
            && url.path == "/upload/youtube/v3/videos"
    }

    enum UploadResponse { case offset(Int64), complete(YouTubeVideo) }

    /// Probe before every resume, including after a lost final response. This
    /// recovers the existing video instead of accidentally creating a duplicate.
    func probe(session: URL, size: Int64) async throws -> UploadResponse {
        try await put(session: session, body: Data(), range: "bytes */\(size)", size: size)
    }

    func chunk(session: URL, body: Data, offset: Int64, size: Int64) async throws -> UploadResponse {
        try await put(session: session, body: body,
                      range: "bytes \(offset)-\(offset + Int64(body.count) - 1)/\(size)", size: size)
    }

    private func put(session: URL, body: Data, range: String, size: Int64) async throws -> UploadResponse {
        guard Self.isUploadURL(session) else { throw YouTubeError(message: "Invalid saved upload location.") }
        var request = URLRequest(url: session)
        request.httpMethod = "PUT"
        request.httpBody = body
        request.setValue("video/quicktime", forHTTPHeaderField: "Content-Type")
        request.setValue(String(body.count), forHTTPHeaderField: "Content-Length")
        request.setValue(range, forHTTPHeaderField: "Content-Range")
        let result = try await send(request)
        try YouTubeHTTP.check(result, allowing: [200, 201, 308])
        if result.response.statusCode != 308 {
            return .complete(try JSONDecoder().decode(YouTubeVideo.self, from: result.data))
        }
        if let retry = result.response.value(forHTTPHeaderField: "Retry-After"), let seconds = Double(retry), seconds > 0 {
            guard seconds <= 300 else {
                throw YouTubeError(message: "YouTube asked Mool to wait before continuing. Resume this upload later.", status: 429)
            }
            try await Task.sleep(for: .seconds(seconds))
        }
        return .offset(try Self.nextOffset(result.response.value(forHTTPHeaderField: "Range"), size: size))
    }

    static func nextOffset(_ range: String?, size: Int64) throws -> Int64 {
        guard let range else { return 0 }
        guard range.hasPrefix("bytes=0-"), let last = Int64(range.dropFirst(8)), last >= 0, last < size else {
            throw YouTubeError(message: "YouTube returned an invalid upload offset.")
        }
        return last + 1
    }

    func video(id: String) async throws -> YouTubeVideo? {
        var components = URLComponents(string: "https://www.googleapis.com/youtube/v3/videos")!
        components.queryItems = [.init(name: "part", value: "status,processingDetails"), .init(name: "id", value: id)]
        let result = try await send(URLRequest(url: components.url!))
        try YouTubeHTTP.check(result)
        struct Response: Decodable { let items: [YouTubeVideo] }
        return try JSONDecoder().decode(Response.self, from: result.data).items.first { $0.id == id }
    }
}
