import AppKit
import Combine
import CryptoKit
import Foundation
import Network
import MoolKeychainProtocol
import Security

enum YouTubeKeychain {
    /// Synchronous XPC preserves existing call sites; only the stable helper reads Keychain.
    private static func request(_ operation: String, account: String, data: Data? = nil) throws -> (Data?, OSStatus) {
        let connection = NSXPCConnection(serviceName: MoolKeychainIdentity.service)
        connection.setCodeSigningRequirement(try MoolKeychainIdentity.requirement(for: MoolKeychainIdentity.service))
        connection.remoteObjectInterface = NSXPCInterface(with: MoolKeychainServiceProtocol.self)
        connection.resume()
        defer { connection.invalidate() }
        let response = KeychainResponse()
        let proxy = connection.synchronousRemoteObjectProxyWithErrorHandler { error in
            response.complete(.failure(error))
        }
        guard let service = proxy as? MoolKeychainServiceProtocol else {
            throw YouTubeError(message: "Mool’s YouTube login service is unavailable. Reinstall the app and try again.")
        }
        service.request(operation, account: account, data: data) { result, status in
            response.complete(.success((result, status)))
        }
        return try response.value()
    }

    static func read<T: Decodable>(_ account: String, as type: T.Type) throws -> T? {
        let (data, status) = try request("read", account: account)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data else { throw failure(status) }
        return try JSONDecoder().decode(type, from: data)
    }

    static func save<T: Encodable>(_ value: T, account: String) throws {
        let (_, status) = try request("save", account: account, data: JSONEncoder().encode(value))
        guard status == errSecSuccess else { throw failure(status) }
    }

    static func delete(_ account: String) throws {
        let (_, status) = try request("delete", account: account)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw failure(status) }
    }

    private static func failure(_ status: OSStatus) -> YouTubeError {
        YouTubeError(message: "Mool couldn't access YouTube data in Keychain (\(status)). Unlock your login keychain and try again.")
    }
}

private final class KeychainResponse: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<(Data?, OSStatus), Error>?

    func complete(_ result: Result<(Data?, OSStatus), Error>) {
        lock.withLock { self.result = result }
    }

    func value() throws -> (Data?, OSStatus) {
        try lock.withLock {
            guard let result else {
                throw YouTubeError(message: "Mool’s YouTube login service did not respond. Reopen Mool and try again.")
            }
            return try result.get()
        }
    }
}

struct YouTubeOAuthClient: Codable, Sendable {
    let client_id: String
    let client_secret: String?

    static func decode(_ data: Data) throws -> Self {
        struct Download: Decodable { let installed: YouTubeOAuthClient }
        guard let client = try? JSONDecoder().decode(Download.self, from: data).installed,
              client.client_id.hasSuffix(".apps.googleusercontent.com"),
              !client.client_id.contains(where: { $0.isWhitespace }) else {
            throw YouTubeError(message: "Choose the Desktop app OAuth JSON downloaded from Google Cloud Console.")
        }
        return client
    }
}

enum YouTubeOAuth {
    static let scopes = ["https://www.googleapis.com/auth/youtube.upload", "https://www.googleapis.com/auth/youtube.readonly"]

    static func random() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw YouTubeError(message: "Could not start secure Google sign-in. Try again.")
        }
        return base64URL(Data(bytes))
    }

    static func challenge(_ verifier: String) -> String { base64URL(Data(SHA256.hash(data: Data(verifier.utf8)))) }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    static func form(_ values: [String: String]) -> Data {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        return Data(values.sorted { $0.key < $1.key }.map {
            "\($0.key.addingPercentEncoding(withAllowedCharacters: allowed)!)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed)!)"
        }.joined(separator: "&").utf8)
    }

    /// nil means an unrelated/forged request; keep waiting for the real callback.
    static func callback(_ target: String, state: String) -> Result<String, YouTubeError>? {
        guard target.hasPrefix("/oauth2callback?"),
              let parts = URLComponents(string: "http://127.0.0.1" + target),
              parts.path == "/oauth2callback" else { return nil }
        let items = parts.queryItems ?? []
        guard items.filter({ $0.name == "state" }).count == 1,
              items.first(where: { $0.name == "state" })?.value == state else { return nil }
        if items.contains(where: { $0.name == "error" }) {
            return .failure(YouTubeError(message: "Google sign-in was declined. Connect again when you're ready."))
        }
        guard items.filter({ $0.name == "code" }).count == 1,
              let code = items.first(where: { $0.name == "code" })?.value, !code.isEmpty else { return nil }
        return .success(code)
    }
}

/// System browser + PKCE + a random port bound ONLY to 127.0.0.1.
@MainActor
private final class YouTubeOAuthCallback {
    private var listener: NWListener?
    private var continuation: CheckedContinuation<(String, String), any Error>?
    private var timeout: Task<Void, Never>?
    private var connections: [UUID: NWConnection] = [:]
    private var connectionTimeouts: [UUID: Task<Void, Never>] = [:]
    private var redirect = ""

    func authorize(clientID: String, verifier: String, state: String) async throws -> (String, String) {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                do {
                    let parameters = NWParameters.tcp
                    parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
                    let listener = try NWListener(using: parameters)
                    self.listener = listener
                    listener.stateUpdateHandler = { [weak self] update in
                        Task { @MainActor in
                            guard let self, self.continuation != nil else { return }
                            switch update {
                            case .ready:
                                guard self.redirect.isEmpty, let port = self.listener?.port else { return }
                                self.redirect = "http://127.0.0.1:\(port.rawValue)/oauth2callback"
                                var url = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
                                url.queryItems = [
                                    .init(name: "client_id", value: clientID),
                                    .init(name: "redirect_uri", value: self.redirect),
                                    .init(name: "response_type", value: "code"),
                                    .init(name: "scope", value: YouTubeOAuth.scopes.joined(separator: " ")),
                                    .init(name: "code_challenge", value: YouTubeOAuth.challenge(verifier)),
                                    .init(name: "code_challenge_method", value: "S256"),
                                    .init(name: "state", value: state),
                                    .init(name: "access_type", value: "offline"),
                                    .init(name: "prompt", value: "consent select_account"),
                                ]
                                if !NSWorkspace.shared.open(url.url!) {
                                    self.finish(.failure(YouTubeError(message: "Couldn't open your browser for Google sign-in.")))
                                }
                            case .failed:
                                self.finish(.failure(YouTubeError(message: "Couldn't start the local Google sign-in callback. Try again.")))
                            default: break
                            }
                        }
                    }
                    listener.newConnectionHandler = { [weak self] connection in
                        Task { @MainActor in
                            guard let self, self.continuation != nil, self.connections.count < 8 else { connection.cancel(); return }
                            let id = UUID()
                            self.connections[id] = connection
                            self.connectionTimeouts[id] = Task { [weak self] in
                                do { try await Task.sleep(for: .seconds(10)) } catch { return }
                                self?.close(id)
                            }
                            connection.start(queue: .main)
                            self.receive(connection, id: id, state: state, buffer: Data())
                        }
                    }
                    listener.start(queue: .main)
                    timeout = Task { [weak self] in
                        do { try await Task.sleep(for: .seconds(180)) } catch { return }
                        self?.finish(.failure(YouTubeError(message: "Google sign-in timed out. Connect again to retry.")))
                    }
                } catch { finish(.failure(error)) }
            }
        } onCancel: {
            Task { @MainActor in self.finish(.failure(CancellationError())) }
        }
    }

    private func receive(_ connection: NWConnection, id: UUID, state: String, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, complete, error in
            Task { @MainActor in
                guard let self, self.continuation != nil, self.connections[id] != nil else { connection.cancel(); return }
                var buffer = buffer
                buffer.append(data ?? Data())
                guard buffer.count <= 16384, error == nil else { self.close(id); return }
                guard let request = String(data: buffer, encoding: .utf8), request.contains("\r\n\r\n") else {
                    if complete { self.close(id) } else { self.receive(connection, id: id, state: state, buffer: buffer) }
                    return
                }
                let line = request.components(separatedBy: "\r\n").first?.split(separator: " ") ?? []
                let result = line.count == 3 && line[0] == "GET"
                    ? YouTubeOAuth.callback(String(line[1]), state: state) : nil
                let body = result == nil ? "Invalid sign-in callback." : "Return to Mool to finish connecting YouTube. You can close this tab."
                let response = "HTTP/1.1 \(result == nil ? "400 Bad Request" : "200 OK")\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: \(body.utf8.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n\(body)"
                connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
                // Leave this connection alive just long enough to deliver the page.
                self.connections.removeValue(forKey: id)
                self.connectionTimeouts.removeValue(forKey: id)?.cancel()
                if let result { self.finish(result.map { ($0, self.redirect) }.mapError { $0 as any Error }) }
            }
        }
    }

    private func close(_ id: UUID) {
        connections.removeValue(forKey: id)?.cancel()
        connectionTimeouts.removeValue(forKey: id)?.cancel()
    }

    private func finish(_ result: Result<(String, String), any Error>) {
        guard let continuation else { return }
        self.continuation = nil
        timeout?.cancel()
        listener?.cancel()
        listener = nil
        for connection in connections.values { connection.cancel() }
        connections.removeAll()
        for task in connectionTimeouts.values { task.cancel() }
        connectionTimeouts.removeAll()
        continuation.resume(with: result)
    }
}

@MainActor
final class YouTubeAuth: ObservableObject {
    struct Credentials: Codable {
        let client: YouTubeOAuthClient
        var refreshToken: String
        let channelID: String
        let channelTitle: String
        var verifiedAt: Date?
    }
    @Published private(set) var isConnected = false
    @Published private(set) var isConnecting = false
    @Published private(set) var hasClient = false
    @Published private(set) var channelTitle: String?
    @Published private(set) var errorMessage: String?
    private var client: YouTubeOAuthClient?
    private var credentials: Credentials?
    private var accessToken: String?
    private var expires = Date.distantPast
    private var credentialGeneration = 0
    private var connectionTask: Task<Void, Never>?
    var onAuthorizationRevoked: (() -> Void)?
    var channelID: String? { credentials?.channelID }

    init() {
        do {
            credentials = try YouTubeKeychain.read("credentials", as: Credentials.self)
            client = try credentials?.client ?? YouTubeKeychain.read("client", as: YouTubeOAuthClient.self)
            if client == nil, let url = Bundle.main.url(forResource: "YouTubeOAuth", withExtension: "json") {
                client = try YouTubeOAuthClient.decode(Data(contentsOf: url))
            }
            hasClient = client != nil
            isConnected = credentials != nil
            channelTitle = credentials?.channelTitle
        } catch { errorMessage = error.localizedDescription }
    }

    func importClient(from url: URL) {
        guard !isConnecting, !isConnected else { return }
        do {
            let client = try YouTubeOAuthClient.decode(Data(contentsOf: url))
            try YouTubeKeychain.save(client, account: "client")
            self.client = client
            hasClient = true
            errorMessage = nil
        } catch { errorMessage = error.localizedDescription }
    }

    func connect(onCompletion: @escaping @MainActor () -> Void) {
        guard !isConnecting, let client else { return }
        errorMessage = nil
        isConnecting = true
        connectionTask = Task {
            defer { isConnecting = false; connectionTask = nil; onCompletion() }
            do {
                let verifier = try YouTubeOAuth.random()
                let state = try YouTubeOAuth.random()
                let (code, redirect) = try await YouTubeOAuthCallback().authorize(clientID: client.client_id, verifier: verifier, state: state)
                let result = try await exchange(client: client, values: ["grant_type": "authorization_code",
                    "code": code, "redirect_uri": redirect, "code_verifier": verifier])
                try Task.checkCancellation()
                guard let refresh = result.refresh_token else {
                    throw YouTubeError(message: "Google didn't grant offline access. Connect again and approve both YouTube permissions.")
                }
                let channel = try await channel(accessToken: result.access_token)
                try Task.checkCancellation()
                let credentials = Credentials(client: client, refreshToken: refresh,
                                              channelID: channel.id, channelTitle: channel.snippet.title, verifiedAt: Date())
                try YouTubeKeychain.save(credentials, account: "credentials")
                self.credentials = credentials
                accept(result)
                isConnected = true
                channelTitle = channel.snippet.title
            } catch is CancellationError {
                errorMessage = nil
            } catch { errorMessage = error.localizedDescription }
        }
    }

    func cancelConnection() { connectionTask?.cancel() }

    /// Revoke the Google grant before forgetting the token, allowing retry on network failure.
    func revokeAccess() async throws {
        guard let credentials else { return }
        var request = URLRequest(url: URL(string: "https://oauth2.googleapis.com/revoke")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = YouTubeOAuth.form(["token": credentials.refreshToken])
        let result = try await YouTubeHTTP.send(request)
        let error = (try? JSONSerialization.jsonObject(with: result.data) as? [String: Any])?["error"] as? String
        guard result.response.statusCode == 200 || (result.response.statusCode == 400 && error == "invalid_token") else {
            throw YouTubeError(message: "Couldn't revoke Google access. Retry Disconnect when online, or use Manage access to revoke it in your Google account.")
        }
    }

    func disconnect() throws {
        guard !isConnecting else { return }
        try YouTubeKeychain.delete("credentials")
        credentialGeneration += 1
        credentials = nil
        accessToken = nil
        expires = .distantPast
        isConnected = false
        channelTitle = nil
        errorMessage = nil
    }

    func token(forceRefresh: Bool = false) async throws -> String {
        if !forceRefresh, let accessToken, expires > Date().addingTimeInterval(60) { return accessToken }
        guard let credentials else { throw YouTubeError(message: "Connect YouTube before recording with automatic upload.") }
        let generation = credentialGeneration
        let response = try await exchange(client: credentials.client,
            values: ["grant_type": "refresh_token", "refresh_token": credentials.refreshToken])
        guard generation == credentialGeneration else { throw CancellationError() }
        if let refresh = response.refresh_token {
            var updated = credentials
            updated.refreshToken = refresh
            try YouTubeKeychain.save(updated, account: "credentials")
            self.credentials = updated
        }
        if Date().timeIntervalSince(self.credentials?.verifiedAt ?? .distantPast) >= 24 * 60 * 60 {
            let currentChannel = try await channel(accessToken: response.access_token)
            guard generation == credentialGeneration else { throw CancellationError() }
            guard currentChannel.id == credentials.channelID else {
                try disconnect()
                onAuthorizationRevoked?()
                throw YouTubeError(message: "Your YouTube channel changed. Connect again before uploading.")
            }
            let updated = Credentials(client: credentials.client,
                refreshToken: self.credentials?.refreshToken ?? credentials.refreshToken,
                channelID: currentChannel.id, channelTitle: currentChannel.snippet.title, verifiedAt: Date())
            try YouTubeKeychain.save(updated, account: "credentials")
            self.credentials = updated
            channelTitle = updated.channelTitle
        }
        accept(response)
        return response.access_token
    }

    private struct TokenResponse: Decodable {
        let access_token: String
        let expires_in: Double
        let refresh_token: String?
        let scope: String?
    }

    private struct Channel: Decodable {
        struct Snippet: Decodable { let title: String }
        let id: String
        let snippet: Snippet
    }

    private func channel(accessToken: String) async throws -> Channel {
        var request = URLRequest(url: URL(string: "https://www.googleapis.com/youtube/v3/channels?part=snippet&mine=true")!)
        request.timeoutInterval = 30
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        let result = try await YouTubeHTTP.send(request)
        try YouTubeHTTP.check(result)
        struct Response: Decodable { let items: [Channel] }
        guard let channel = try JSONDecoder().decode(Response.self, from: result.data).items.first else {
            throw YouTubeError(message: "This Google account has no YouTube channel. Create one in YouTube, then connect again.")
        }
        return channel
    }

    private func accept(_ response: TokenResponse) {
        accessToken = response.access_token
        expires = Date().addingTimeInterval(response.expires_in)
    }

    private func exchange(client: YouTubeOAuthClient, values: [String: String]) async throws -> TokenResponse {
        var values = values
        values["client_id"] = client.client_id
        values["client_secret"] = client.client_secret
        var request = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = YouTubeOAuth.form(values)
        let result = try await YouTubeHTTP.send(request)
        guard result.response.statusCode == 200 else {
            let detail = (try? JSONSerialization.jsonObject(with: result.data) as? [String: Any])?["error"] as? String
            if values["grant_type"] == "refresh_token", detail == "invalid_grant" {
                try disconnect()
                onAuthorizationRevoked?()
            }
            throw YouTubeError(message: "Google couldn't authorize Mool. Check your Desktop OAuth setup, then disconnect and connect YouTube again.", status: result.response.statusCode)
        }
        let response = try JSONDecoder().decode(TokenResponse.self, from: result.data)
        if let scope = response.scope, !Set(YouTubeOAuth.scopes).isSubset(of: Set(scope.split(separator: " ").map(String.init))) {
            throw YouTubeError(message: "Approve both YouTube upload and read access so Mool can verify the sharing link is ready.")
        }
        return response
    }
}
