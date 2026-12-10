import AppKit
import SwiftUI
import UniformTypeIdentifiers

// Avoid the new SDK's same-named State macro; CLT doesn't ship its plugin.
typealias MoolViewState<Value> = SwiftUI.State<Value>

struct YouTubeView: View {
    @ObservedObject var controller: RecordingController
    @ObservedObject var settings: Settings
    @Binding var showingPolicy: Bool
    var isSettings = false
    var onOpenSettings: () -> Void = {}
    @ObservedObject private var upload = YouTubeUpload.shared
    @ObservedObject private var auth = YouTubeUpload.shared.auth
    @MoolViewState private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if isSettings {
                accountSettings
            } else {
                Toggle("Upload to YouTube", isOn: $settings.youtubeUploadEnabled)
                    .disabled(controller.isBusy)
                if settings.youtubeUploadEnabled {
                    if auth.isConnected {
                        uploadFields
                    } else {
                        // No details until there's an account to upload to.
                        Text(auth.isConnecting ? "Finish signing in to YouTube in your browser."
                             : auth.hasClient ? "Connect YouTube to upload recordings."
                             : "Set up YouTube first to upload recordings.")
                            .font(.caption).foregroundStyle(.secondary)
                        Button(auth.isConnecting ? "Finish YouTube sign-in…"
                               : auth.hasClient ? "Connect YouTube…" : "Set up YouTube…",
                               action: onOpenSettings)
                            .font(.caption)
                    }
                }
                uploadStatus
            }
        }
        .sheet(isPresented: $showingPolicy) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Mool privacy and terms").font(.title2.bold())
                ScrollView { Text(.init(YouTubePolicy.text)).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled) }
                HStack {
                    Spacer()
                    Button("Close") { showingPolicy = false }.keyboardShortcut(.defaultAction)
                }
            }.padding(20).frame(width: 520, height: 540)
                .modifier(ControlsSurface())
                .tint(.primary)
        }
        .buttonStyle(ControlsLinkStyle())
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private var uploadFields: some View {
        TextField("Title (blank uses the recording filename)", text: $settings.youtubeOptions.title)
            .disabled(controller.isBusy)
        TextField("Description (optional)", text: $settings.youtubeOptions.description, axis: .vertical)
            .lineLimit(2...4)
            .disabled(controller.isBusy)
        Picker("Visibility", selection: $settings.youtubeOptions.privacy) {
            ForEach(YouTubePrivacy.allCases, id: \.self) { privacy in
                Text(privacy.label).tag(privacy)
            }
        }
        .disabled(controller.isBusy)
        Text(settings.youtubeOptions.privacy.explanation)
            .font(.caption).foregroundStyle(.secondary)
    }

    /// Two steps, showing only the current one: add a Google project, then
    /// connect an account.
    @ViewBuilder
    private var accountSettings: some View {
        if auth.isConnected {
            HStack {
                Label(auth.channelTitle ?? "YouTube connected", systemImage: "checkmark.circle.fill")
                    .lineLimit(1)
                Spacer()
                Button("Disconnect") { upload.disconnect() }
                    .help("Revoke Mool’s Google access and remove local YouTube account, upload and link data. Keeps your videos.")
                    .disabled(controller.isBusy || upload.isWorking)
            }.font(.caption)
        } else if auth.isConnecting {
            HStack {
                ProgressView().controlSize(.small)
                Text("Finish signing in in your browser").font(.caption)
                Spacer()
                Button("Cancel") { auth.cancelConnection() }
            }
        } else if auth.hasClient {
            Label("Google project added", systemImage: "checkmark.circle.fill")
                .font(.caption).foregroundStyle(.secondary)
            Text("Step 2 of 2 · Connect your YouTube account").font(.caption.bold())
            Button("Connect YouTube") {
                controller.hideControls?()
                auth.connect { controller.showControls?() }
            }
            .buttonStyle(.borderedProminent)
            .tint(.accentColor)
            .disabled(controller.isBusy || upload.isWorking)
            // Only offered when connecting fails, in case the wrong file was imported.
            if auth.errorMessage != nil {
                Button("Import a different OAuth file…", action: importClient)
                    .font(.caption)
                    .disabled(controller.isBusy || upload.isWorking)
            }
        } else {
            Text("Step 1 of 2 · Add your Google project").font(.caption.bold())
            Text("Mool uploads through your own Google Cloud project. Follow the guide, or ask your AI agent to do it with the guide.")
                .font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 12) {
                Button("Import OAuth JSON…", action: importClient)
                    .buttonStyle(.borderedProminent)
                    .tint(.accentColor)
                    .disabled(controller.isBusy || upload.isWorking)
                Link("Setup guide", destination: URL(string: "https://github.com/Qais-Hweidi/mool/blob/main/YOUTUBE_SETUP.md")!)
                    .font(.caption)
            }
        }
        if let message = upload.message, upload.job == nil {
            Text(message).font(.caption).foregroundStyle(.secondary)
        }
        if let error = auth.errorMessage {
            Text(error).font(.caption).foregroundStyle(.red)
        }
        if let error = upload.errorMessage {
            Text(error).font(.caption).foregroundStyle(.red)
        }
    }

    private func importClient() {
        controller.hideControls?()
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        NSApp.activate()
        if panel.runModal() == .OK, let url = panel.url { auth.importClient(from: url) }
        controller.showControls?()
    }

    @ViewBuilder
    private var uploadStatus: some View {
        if let job = upload.job {
            Text(job.file.lastPathComponent).font(.caption).lineLimit(1).truncationMode(.middle)
            if upload.isWorking {
                ProgressView(value: upload.progress)
                if upload.canPause { Button("Pause") { upload.pause() }.font(.caption) }
            }
            HStack {
                Button("Show file") { upload.revealFile() }
                Link("YouTube Studio", destination: upload.studioURL)
            }.font(.caption)
            if !upload.isWorking {
                HStack {
                    Button(job.videoID == nil ? "Resume upload" : "Check again") { upload.resume() }
                        .disabled(!auth.isConnected || auth.isConnecting || controller.isBusy)
                    Button("Dismiss") { upload.dismiss() }
                        .help("Forget this upload. Keeps the local file and any video already on YouTube.")
                        .disabled(controller.isBusy)
                }
                .font(.caption)
            }
        }
        // Messages without a job (like "Disconnected") confirm a Settings action
        // and show there instead of lingering here.
        if let message = upload.message, upload.job != nil {
            Text(message).font(.caption).foregroundStyle(.secondary)
        }
        if let error = upload.errorMessage {
            Text(error).font(.caption).foregroundStyle(.red)
        }
        if let link = upload.readyLink {
            HStack(spacing: 10) {
                Text(upload.readyPrivacy.map { "Last upload · \($0.label)" } ?? "Last upload")
                    .lineLimit(1)
                    .help(upload.readyTitle ?? "Last uploaded recording")
                    .accessibilityLabel("Last upload: \(upload.readyTitle ?? "Recording")")
                Spacer(minLength: 0)
                Link("Open", destination: link)
                    .accessibilityLabel("Open last uploaded video")
                Button(copied ? "Copied" : "Copy") { upload.copyLink(); copied = true }
                    .accessibilityLabel(copied ? "Link copied" : "Copy last upload link")
                Button { upload.dismissReadyLink() } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss last upload")
                .help("Hide this result. Keeps your local recording and YouTube video.")
            }
            .font(.caption)
            .onChange(of: link) { copied = false }
        }
    }
}
