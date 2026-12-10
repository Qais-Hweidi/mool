import Foundation
import Testing
@testable import Mool

private actor YouTubeStub {
    struct Reply: Sendable {
        var code: Int = 200
        var headers: [String: String] = [:]
        var json: String = "{}"
    }
    private var replies: [Reply]
    private(set) var requests: [URLRequest] = []

    init(_ replies: [Reply]) { self.replies = replies }

    func send(_ request: URLRequest) throws -> YouTubeHTTPResponse {
        requests.append(request)
        guard !replies.isEmpty else { throw YouTubeError(message: "Unexpected network request in test") }
        let reply = replies.removeFirst()
        return .init(data: Data(reply.json.utf8), response: HTTPURLResponse(
            url: request.url!, statusCode: reply.code, httpVersion: "HTTP/1.1", headerFields: reply.headers)!)
    }
}

struct YouTubeTests {
    private let session = URL(string: "https://www.googleapis.com/upload/youtube/v3/videos?upload_id=test")!
    private let completeJSON = #"{"id":"abcdefghijk","status":{"privacyStatus":"unlisted","uploadStatus":"uploaded"}}"#

    @Test @MainActor func resumableUploadAndProcessing() async throws {
        let stub = YouTubeStub([
            .init(headers: ["Location": session.absoluteString]),
            .init(code: 308),
            .init(code: 308, headers: ["Range": "bytes=0-3"]),
            .init(code: 201, json: completeJSON),
            .init(json: #"{"items":[{"id":"abcdefghijk","status":{"privacyStatus":"unlisted","uploadStatus":"processed"}}]}"#),
        ])
        let api = YouTubeAPI(transport: { try await stub.send($0) }, token: { _ in "test-token" })
        let location = try await api.begin(title: "My recording", size: 6)
        #expect(location == session)
        guard case .offset(let start) = try await api.probe(session: location, size: 6) else { Issue.record("Expected empty session"); return }
        #expect(start == 0)
        guard case .offset(let next) = try await api.chunk(session: location, body: Data([1, 2, 3, 4]), offset: 0, size: 6) else { Issue.record("Expected partial upload"); return }
        #expect(next == 4)
        guard case .complete(let video) = try await api.chunk(session: location, body: Data([5, 6]), offset: next, size: 6) else { Issue.record("Expected completed upload"); return }
        #expect(try video.readyURL() == nil)
        let processed = try #require(try await api.video(id: video.id))
        #expect(try processed.readyURL()?.absoluteString == "https://youtu.be/abcdefghijk")

        let requests = await stub.requests
        let requestBody = try #require(requests[0].httpBody)
        let body = try #require(try JSONSerialization.jsonObject(with: requestBody) as? [String: Any])
        #expect((body["status"] as? [String: String])?["privacyStatus"] == "unlisted")
        #expect((body["snippet"] as? [String: String])?["title"] == "My recording")
        #expect(requests[0].url?.query?.contains("notifySubscribers=false") == true)
        #expect(requests[1].value(forHTTPHeaderField: "Content-Range") == "bytes */6")
        #expect(requests[3].value(forHTTPHeaderField: "Content-Range") == "bytes 4-5/6")
        #expect(requests[3].httpBody == Data([5, 6]))
    }

    @Test @MainActor func lostFinalResponseRecoversExistingVideo() async throws {
        let stub = YouTubeStub([.init(code: 201, json: completeJSON)])
        let api = YouTubeAPI(transport: { try await stub.send($0) }, token: { _ in "test-token" })
        guard case .complete(let video) = try await api.probe(session: session, size: 100) else {
            Issue.record("Resume must recover completed upload"); return
        }
        #expect(video.id == "abcdefghijk")
        let requests = await stub.requests
        #expect(requests.count == 1)
        #expect(requests.first?.httpMethod == "PUT") // No second videos.insert.
    }

    @Test @MainActor func expiredTokenRetriesOnceWithRefresh() async throws {
        let stub = YouTubeStub([.init(code: 401), .init(code: 308)])
        var refreshes: [Bool] = []
        let api = YouTubeAPI(transport: { try await stub.send($0) }, token: { force in
            refreshes.append(force)
            return force ? "new-token" : "old-token"
        })
        _ = try await api.probe(session: session, size: 100)
        #expect(refreshes == [false, true])
        let requests = await stub.requests
        #expect(requests.map { $0.value(forHTTPHeaderField: "Authorization") } == ["Bearer old-token", "Bearer new-token"])
    }

    @Test @MainActor func repeatedUnauthorizedStops() async throws {
        let stub = YouTubeStub([.init(code: 401), .init(code: 401)])
        let api = YouTubeAPI(transport: { try await stub.send($0) }, token: { _ in "test-token" })
        await #expect(throws: YouTubeError.self) { try await api.probe(session: session, size: 100) }
        #expect(await stub.requests.count == 2)
    }

    @Test(arguments: ["private", "public"])
    func nonUnlistedVideoNeverReturnsReadyLink(privacy: String) throws {
        let video = YouTubeVideo(id: "abcdefghijk", status: .init(uploadStatus: "processed", privacyStatus: privacy))
        #expect(throws: YouTubeError.self) { try video.readyURL() }
    }

    @Test(arguments: ["failed", "rejected", "deleted"])
    func failedVideoNeverReturnsReadyLink(status: String) throws {
        let video = YouTubeVideo(id: "abcdefghijk", status: .init(uploadStatus: status, privacyStatus: "unlisted"))
        #expect(throws: YouTubeError.self) { try video.readyURL() }
    }

    @Test func processingAndMissingStatusAreNotReady() throws {
        #expect(try YouTubeVideo(id: "abcdefghijk").readyURL() == nil)
        let video = YouTubeVideo(id: "abcdefghijk", status: .init(uploadStatus: "uploaded", privacyStatus: "unlisted"),
                                 processingDetails: .init(processingStatus: "processing"))
        #expect(try video.readyURL() == nil)
        #expect(YouTubeVideo(id: "../../wrong").shareURL == nil)
    }

    @Test @MainActor func rejectsUntrustedUploadURLBeforeSendingToken() async throws {
        let stub = YouTubeStub([])
        let api = YouTubeAPI(transport: { try await stub.send($0) }, token: { _ in
            Issue.record("Must not obtain a token for an untrusted endpoint"); return "token"
        })
        await #expect(throws: YouTubeError.self) {
            try await api.probe(session: URL(string: "https://www.googleapis.com.attacker.example/upload")!, size: 100)
        }
        #expect(await stub.requests.isEmpty)
        #expect(!YouTubeAPI.isUploadURL(URL(string: "http://www.googleapis.com/upload/youtube/v3/videos")!))
    }

    @Test @MainActor func rejectsMalformedResumeOffsets() throws {
        #expect(try YouTubeAPI.nextOffset(nil, size: 100) == 0)
        #expect(try YouTubeAPI.nextOffset("bytes=0-49", size: 100) == 50)
        for range in ["bytes=1-49", "bytes=0--1", "bytes=0-100", "bytes=0-9223372036854775807", "garbage"] {
            #expect(throws: YouTubeError.self) { try YouTubeAPI.nextOffset(range, size: 100) }
        }
    }

    @Test func oauthUsesPKCEAndRejectsForgedCallbacks() throws {
        // RFC 7636 Appendix B, independent known-answer vector.
        #expect(YouTubeOAuth.challenge("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk") == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
        #expect(YouTubeOAuth.callback("/oauth2callback?code=abc&state=wrong", state: "expected") == nil)
        #expect(YouTubeOAuth.callback("/elsewhere?code=abc&state=expected", state: "expected") == nil)
        #expect(YouTubeOAuth.callback("/oauth2callback?code=abc&state=expected&state=wrong", state: "expected") == nil)
        let callback = try #require(YouTubeOAuth.callback("/oauth2callback?code=a%2Bb&state=expected", state: "expected"))
        #expect(try callback.get() == "a+b")
        let denial = try #require(YouTubeOAuth.callback("/oauth2callback?error=access_denied&state=expected", state: "expected"))
        #expect(throws: YouTubeError.self) { try denial.get() }
        #expect(String(data: YouTubeOAuth.form(["code": "a+b&= value"]), encoding: .utf8) == "code=a%2Bb%26%3D%20value")
    }

    @Test func acceptsOnlyDesktopClientDownloads() throws {
        let desktop = Data(#"{"installed":{"client_id":"123.apps.googleusercontent.com","client_secret":"example"}}"#.utf8)
        #expect(try YouTubeOAuthClient.decode(desktop).client_id == "123.apps.googleusercontent.com")
        let web = Data(#"{"web":{"client_id":"123.apps.googleusercontent.com"}}"#.utf8)
        #expect(throws: YouTubeError.self) { try YouTubeOAuthClient.decode(web) }
    }
    @Test @MainActor func selectedMetadataAndVisibilityReachYouTube() async throws {
        for privacy in YouTubePrivacy.allCases {
            let stub = YouTubeStub([.init(headers: ["Location": session.absoluteString])])
            let api = YouTubeAPI(transport: { try await stub.send($0) }, token: { _ in "test-token" })
            _ = try await api.begin(title: "Demo", size: 12, description: "A user-written description", privacy: privacy)
            let requests = await stub.requests
            let data = try #require(requests.first?.httpBody)
            let body = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect((body["status"] as? [String: String])?["privacyStatus"] == privacy.rawValue)
            #expect((body["snippet"] as? [String: String])?["description"] == "A user-written description")
            let video = YouTubeVideo(id: "abcdefghijk", status: .init(uploadStatus: "processed", privacyStatus: privacy.rawValue))
            #expect(try video.readyURL(privacy: privacy) != nil)
        }
    }

    @Test func metadataValidationUsesUTF8ByteLimit() throws {
        try YouTubeUploadOptions(description: String(repeating: "é", count: 2500)).validate()
        #expect(throws: YouTubeError.self) { try YouTubeUploadOptions(description: String(repeating: "é", count: 2501)).validate() }
        #expect(throws: YouTubeError.self) { try YouTubeUploadOptions(title: String(repeating: "x", count: 101)).validate() }
        #expect(throws: YouTubeError.self) { try YouTubeUploadOptions(title: "<bad>").validate() }
        #expect(throws: YouTubeError.self) { try YouTubeUploadOptions(description: "<bad>").validate() }
    }

    @Test @MainActor func legacyUploadJobDefaultsToUnlisted() throws {
        let data = Data(#"{"file":"file:///tmp/demo.mov","size":12,"modified":0,"channelID":"test"}"#.utf8)
        let job = try JSONDecoder().decode(YouTubeUpload.Job.self, from: data)
        #expect(job.effectiveOptions.privacy == .unlisted)
    }

    @Test func uploadChunkReadsRequestedOffsetAndRejectsShortRead() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data([0, 1, 2, 3, 4]).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        #expect(try await YouTubeUpload.readChunk(file: file, offset: 2, count: 2) == Data([2, 3]))
        await #expect(throws: YouTubeError.self) {
            try await YouTubeUpload.readChunk(file: file, offset: 4, count: 2)
        }
    }

}
