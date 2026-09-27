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
    @MoolViewState private var showingSetup = false
    @MoolViewState private var copied = false
    @MoolViewState private var hasConsent = YouTubePolicy.hasConsent

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle("Upload to YouTube · \(settings.youtubeOptions.privacy.label)", isOn: $settings.youtubeUploadEnabled)
                .disabled(controller.isBusy)
            if isSettings {
                if !hasConsent {
                    Text("Review and agree before connecting or uploading.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Picker("Visibility", selection: $settings.youtubeOptions.privacy) {
                    ForEach(YouTubePrivacy.allCases, id: \.self) { privacy in
                        Text(privacy.label).tag(privacy)
                    }
                }
                .disabled(controller.isBusy)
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
                        Text("Finish sign-in in your browser").font(.caption)
                        Spacer()
                        Button("Cancel") { auth.cancelConnection() }
                    }
                } else if auth.hasClient {
                    Button("Connect YouTube") {
                        controller.hideControls?()
                        auth.connect { controller.showControls?() }
                    }.disabled(controller.isBusy || upload.isWorking || !hasConsent)
                } else {
                    Button("Set up YouTube…") { showingSetup.toggle() }
                        .disabled(controller.isBusy)
                }
            }
            if isSettings {
                if showingSetup {
                    setup
                }
            }
            if !isSettings, settings.youtubeUploadEnabled, !auth.isConnected {
                Button(auth.isConnecting ? "Finish YouTube sign-in…" : "Finish YouTube setup…", action: onOpenSettings)
                    .font(.caption)
            }
            if let error = auth.errorMessage {
                Text(error).font(.caption).foregroundStyle(.red)
            }
            if let job = upload.job {
                Text(job.file.lastPathComponent).font(.caption).lineLimit(1).truncationMode(.middle)
                if upload.isWorking { ProgressView(value: upload.progress) }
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
            if let message = upload.message, upload.job != nil || upload.readyLink == nil {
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
        .onChange(of: settings.youtubeUploadEnabled) { _, enabled in
            guard enabled, !auth.isConnected, !auth.isConnecting else { return }
            if YouTubePolicy.hasConsent, auth.hasClient {
                connectIfReady()
            } else if !isSettings {
                onOpenSettings()
            } else if !hasConsent {
                showingPolicy = true
            }
        }
        .onAppear {
            hasConsent = YouTubePolicy.hasConsent
            if isSettings, settings.youtubeUploadEnabled, !hasConsent { showingPolicy = true }
        }
        .sheet(isPresented: $showingPolicy) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Mool privacy and terms").font(.title2.bold())
                ScrollView { Text(.init(YouTubePolicy.text)).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled) }
                HStack {
                    Button("Close") { showingPolicy = false }
                    Spacer()
                    if !hasConsent {
                        Button("Agree") {
                            YouTubePolicy.accept()
                            hasConsent = true
                            showingPolicy = false
                            connectIfReady()
                        }.keyboardShortcut(.defaultAction)
                    }
                }
            }.padding(20).frame(width: 520, height: 540)
                .modifier(ControlsSurface())
                .tint(.primary)
        }
        .buttonStyle(ControlsLinkStyle())
        .fixedSize(horizontal: false, vertical: true)
    }

    private func connectIfReady() {
        guard settings.youtubeUploadEnabled, YouTubePolicy.hasConsent,
              auth.hasClient, !auth.isConnected, !auth.isConnecting,
              !controller.isBusy, !upload.isWorking else { return }
        controller.hideControls?()
        auth.connect { controller.showControls?() }
    }

    private var setup: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("One-time app setup") .font(.caption.bold())
            Text("Enable YouTube Data API v3 in Google Cloud. Configure Google Auth Platform, then create a Desktop app OAuth client and download its JSON.")
            HStack {
                Link("Google Cloud", destination: URL(string: "https://console.cloud.google.com/auth/clients")!)
                Button("Import OAuth JSON…") {
                    controller.hideControls?()
                    let panel = NSOpenPanel()
                    panel.allowedContentTypes = [.json]
                    panel.allowsMultipleSelection = false
                    panel.canChooseDirectories = false
                    NSApp.activate()
                    if panel.runModal() == .OK, let url = panel.url { auth.importClient(from: url) }
                    controller.showControls?()
                }.disabled(controller.isBusy || upload.isWorking || auth.isConnected || auth.isConnecting)
            }
            Text("Unlisted uploads require a YouTube API audit. Unaudited projects upload as private.")
                .foregroundStyle(.orange)
            Link("Audit requirements", destination: URL(string: "https://developers.google.com/youtube/v3/guides/quota_and_compliance_audits")!)
            Link("Manage Google access", destination: URL(string: "https://myaccount.google.com/connections")!)
            Button("Done") { showingSetup = false }
        }
        .font(.caption)
    }
}
