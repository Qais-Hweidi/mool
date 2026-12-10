import AppKit
import Combine
import Foundation

/// One durable upload at a time. Recording locally remains available during an
/// upload; another automatic upload can start after this job finishes or is dismissed.
@MainActor
final class YouTubeUpload: ObservableObject {
    static let shared = YouTubeUpload()
    let auth = YouTubeAuth()

    enum RecordingPreparationError: Error {
        case uploadPending
    }

    struct Job: Codable {
        let file: URL
        let size: Int64
        let modified: Date
        let channelID: String
        var session: URL?
        var videoID: String?
        var createdAt: Date?
        var options: YouTubeUploadOptions? // nil for jobs saved by older builds
        var effectiveOptions: YouTubeUploadOptions { options ?? .init() }
    }

    @Published private(set) var job: Job?
    @Published private(set) var isWorking = false
    @Published private(set) var canPause = false
    @Published private(set) var progress: Double = 0
    @Published private(set) var message: String?
    @Published private(set) var errorMessage: String?
    @Published private(set) var readyLink: URL?
    @Published private(set) var readyPrivacy: YouTubePrivacy?
    @Published private(set) var readyTitle: String?
    var onUpdate: (() -> Void)?
    private var task: Task<Void, Never>?
    private var storageAvailable = true
    private var maintenanceTask: Task<Void, Never>?
    private lazy var api = YouTubeAPI { [auth] force in try await auth.token(forceRefresh: force) }

    private init() {
        do {
            job = try YouTubeKeychain.read("upload", as: Job.self)
            if job != nil { message = "Upload paused. Resume when you're ready." }
        } catch {
            storageAvailable = false
            errorMessage = error.localizedDescription
        }
        if let date = UserDefaults.standard.object(forKey: "youtubeReadyDate") as? Date,
           Date().timeIntervalSince(date) < 30 * 24 * 60 * 60,
           let link = UserDefaults.standard.string(forKey: "youtubeReadyLink") {
            readyLink = URL(string: link)
            readyTitle = UserDefaults.standard.string(forKey: "youtubeReadyTitle")
            readyPrivacy = UserDefaults.standard.string(forKey: "youtubeReadyPrivacy").flatMap(YouTubePrivacy.init(rawValue:))
                ?? YouTubePrivacy.allCases.first { readyTitle?.hasPrefix("\($0.label) · ") == true }
        } else {
            clearReadyLink()
        }
        auth.onAuthorizationRevoked = { [weak self] in
            guard let self else { return }
            self.task?.cancel()
            do { try self.clearYouTubeData() }
            catch { self.errorMessage = error.localizedDescription }
        }
        maintenanceTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.maintainAccountData()
                do { try await Task.sleep(for: .seconds(6 * 60 * 60)) }
                catch { return }
            }
        }
    }

    private func clearReadyLink() {
        readyLink = nil
        readyTitle = nil
        readyPrivacy = nil
        for key in ["youtubeReadyLink", "youtubeReadyTitle", "youtubeReadyDate", "youtubeReadyPrivacy"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    private func clearYouTubeData() throws {
        try YouTubeKeychain.delete("upload")
        job = nil
        clearReadyLink()
        Settings.shared.youtubeUploadEnabled = false
        Settings.shared.youtubeOptions = .init()
    }

    private func maintainAccountData() async {
        guard !isWorking, !auth.isConnecting else { return }
        do {
            if let job, Date().timeIntervalSince(job.createdAt ?? job.modified) >= 30 * 24 * 60 * 60 {
                try YouTubeKeychain.delete("upload")
                self.job = nil
                message = "Expired upload tracking removed. Your local recording is kept."
            }
            if let date = UserDefaults.standard.object(forKey: "youtubeReadyDate") as? Date,
               Date().timeIntervalSince(date) >= 30 * 24 * 60 * 60 { clearReadyLink() }
            if auth.isConnected { _ = try await auth.token(forceRefresh: true) }
        } catch {
            // Do not erase credentials on a transient network failure. An invalid
            // grant is handled by the revocation callback; retry on the next tick.
        }
    }

    /// Called before capture so a missing account never silently turns an
    /// explicitly requested automatic upload into a local-only recording.
    func prepareRecording() async throws {
        guard storageAvailable else { throw YouTubeError(message: "YouTube upload storage is unavailable. Unlock Keychain and reopen Mool.") }
        guard job == nil, !isWorking else {
            throw RecordingPreparationError.uploadPending
        }
        guard !auth.isConnecting else { throw YouTubeError(message: "Finish connecting YouTube before recording.") }
        _ = try await auth.token()
    }

    func enqueue(_ file: URL, options: YouTubeUploadOptions = .init()) {
        guard job == nil, !isWorking else { return }
        do {
            let values = try file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey])
            guard values.isRegularFile == true, let size = values.fileSize, size > 0,
                  let modified = values.contentModificationDate, let channelID = auth.channelID else {
                throw YouTubeError(message: "The recording couldn't be queued for YouTube. Your local file is safe.")
            }
            job = Job(file: file, size: Int64(size), modified: modified, channelID: channelID, createdAt: Date(), options: options)
            try persist()
            resume()
        } catch { errorMessage = error.localizedDescription; onUpdate?() }
    }

    func resume() {
        guard job != nil, !isWorking, !auth.isConnecting else { return }
        errorMessage = nil
        isWorking = true
        canPause = true
        task = Task {
            defer { isWorking = false; canPause = false; task = nil; onUpdate?() }
            do {
                guard auth.channelID == job?.channelID else {
                    throw YouTubeError(message: "Connect the YouTube channel originally selected for this recording to resume its upload.")
                }
                // Persist again in case the original Keychain write failed.
                try persist()
                var retries = 0
                while true {
                    do { try await run(); break }
                    catch {
                        try Task.checkCancellation()
                        let status = (error as? YouTubeError)?.status ?? 0
                        let networkError = (error as? URLError).map {
                            [.timedOut, .networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost, .cannotFindHost].contains($0.code)
                        } ?? false
                        guard retries < 3, networkError || (500...599).contains(status) else { throw error }
                        retries += 1
                        message = "Connection interrupted. Retrying…"
                        try await Task.sleep(for: .seconds(pow(2, Double(retries))))
                    }
                }
            } catch is CancellationError {
                message = "Upload paused. Your local recording is saved."
            } catch {
                message = nil
                errorMessage = error.localizedDescription
            }
        }
    }

    func pause() { if canPause { task?.cancel() } }

    /// Only forgets tracking; never deletes the local file or a YouTube video.
    func dismiss() {
        guard !isWorking else { return }
        do {
            try YouTubeKeychain.delete("upload")
            job = nil
            errorMessage = nil
            message = nil
            progress = 0
        } catch { errorMessage = error.localizedDescription }
    }

    func disconnect() {
        guard !isWorking else { return }
        isWorking = true
        task = Task {
            defer { isWorking = false; task = nil; onUpdate?() }
            do {
                try await auth.revokeAccess()
                try auth.disconnect()
                try clearYouTubeData()
                message = "Disconnected. Google access and local YouTube data removed. Your recordings are kept."
                errorMessage = nil
                progress = 0
            } catch { errorMessage = error.localizedDescription }
        }
    }

    func revealFile() {
        if let file = job?.file { NSWorkspace.shared.activateFileViewerSelecting([file]) }
    }

    var studioURL: URL {
        if let id = job?.videoID, YouTubeVideo(id: id).shareURL != nil {
            return URL(string: "https://studio.youtube.com/video/\(id)/edit")!
        }
        return URL(string: "https://studio.youtube.com")!
    }

    func copyLink() {
        guard let readyLink else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(readyLink.absoluteString, forType: .string)
    }

    /// Dismiss the completed result from the controls, keeping both video copies.
    func dismissReadyLink() {
        clearReadyLink()
        if job == nil { message = nil }
        onUpdate?()
    }

    private func persist() throws {
        if let job { try YouTubeKeychain.save(job, account: "upload") }
    }

    nonisolated static func readChunk(file: FileHandle, offset: Int64, count: Int) async throws -> Data {
        try await Task.detached(priority: .utility) {
            try file.seek(toOffset: UInt64(offset))
            guard let data = try file.read(upToCount: count), data.count == count else {
                throw YouTubeError(message: "The local recording could not be read. Your original file has not been changed.")
            }
            return data
        }.value
    }

    private func run() async throws {
        guard let initial = job else { return }
        let options = initial.effectiveOptions
        let title = options.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? String(initial.file.deletingPathExtension().lastPathComponent.replacingOccurrences(of: "<", with: "").replacingOccurrences(of: ">", with: "").prefix(100))
            : options.title
        if initial.videoID == nil {
            let values = try initial.file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            guard values.fileSize.map(Int64.init) == initial.size, values.contentModificationDate == initial.modified else {
                throw YouTubeError(message: "The local recording has changed. Mool cannot safely resume this upload.")
            }
            if initial.session == nil {
                message = "Starting YouTube upload…"
                let session = try await api.begin(title: title, size: initial.size, description: options.description, privacy: options.privacy)
                job?.session = session
                try persist() // Save the session before sending any video bytes.
            }
            guard let session = job?.session else { return }
            var response = try await api.probe(session: session, size: initial.size)
            let file = try FileHandle(forReadingFrom: initial.file)
            defer { try? file.close() }
            upload: while true {
                try Task.checkCancellation()
                switch response {
                case .complete(let video):
                    guard video.shareURL != nil else { throw YouTubeError(message: "YouTube returned an invalid video ID.") }
                    job?.videoID = video.id
                    try persist() // Persist before polling; retry never inserts again.
                    break upload
                case .offset(let offset):
                    progress = Double(offset) / Double(initial.size)
                    message = "Uploading to YouTube · \(Int(progress * 100))%"
                    guard offset < initial.size else {
                        throw YouTubeError(message: "YouTube received the file but hasn't confirmed the upload. Resume to check again.")
                    }
                    let count = Int(min(Int64(YouTubeAPI.chunkSize), initial.size - offset))
                    let data = try await Self.readChunk(file: file, offset: offset, count: count)
                    try Task.checkCancellation()
                    response = try await api.chunk(session: session, body: data, offset: offset, size: initial.size)
                    if case .offset(let next) = response, next <= offset {
                        throw YouTubeError(message: "YouTube did not accept the video chunk. Resume to retry.")
                    }
                }
            }
        }

        guard let id = job?.videoID else { return }
        progress = 1
        message = "YouTube is processing the video…"
        // Up to 30 minutes; long videos can be checked again without reuploading.
        for _ in 0..<120 {
            try Task.checkCancellation()
            if let video = try await api.video(id: id), let link = try video.readyURL(privacy: options.privacy) {
                readyTitle = "\(options.privacy.label) · \(title)"
                readyLink = link
                readyPrivacy = options.privacy
                UserDefaults.standard.set(options.privacy.rawValue, forKey: "youtubeReadyPrivacy")
                UserDefaults.standard.set(link.absoluteString, forKey: "youtubeReadyLink")
                UserDefaults.standard.set(readyTitle, forKey: "youtubeReadyTitle")
                UserDefaults.standard.set(Date(), forKey: "youtubeReadyDate")
                try YouTubeKeychain.delete("upload")
                job = nil
                message = options.privacy == .private ? "Private video ready. Access is limited on YouTube." : "\(options.privacy.label) link ready to share"
                NSWorkspace.shared.open(link)
                return
            }
            try await Task.sleep(for: .seconds(15))
        }
        throw YouTubeError(message: "YouTube is still processing. Resume later to check again; the video won't be uploaded twice.")
    }
}
