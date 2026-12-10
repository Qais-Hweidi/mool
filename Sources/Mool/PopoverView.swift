import AppKit
import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

struct PopoverView: View {
    static let width: CGFloat = 320

    @ObservedObject var controller: RecordingController
    @ObservedObject var settings: Settings
    @ObservedObject private var launchAtLogin = LaunchAtLogin.shared
    @ObservedObject private var audioDevices = AudioDevices.shared
    @ObservedObject private var permissions = Permissions.shared
    @MoolViewState private var showingSettings = false
    @MoolViewState private var showingYouTubePolicy = false
    @MoolViewState private var contentHeight: CGFloat = 520
    @MoolViewState private var checkingUpdate = false
    @MoolViewState private var updateMessage: String?
    @MoolViewState private var updateDownload: URL?
    var onCopyDiagnostics: () -> Void
    /// Laid-out content height. The app delegate resizes the popover to match.
    var onHeightChange: (CGFloat) -> Void = { _ in }

    var body: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 12) {
                header

                if showingSettings {
                    settingsContent
                } else if !permissions.introDone {
                    PermissionsView(reopenControls: { controller.showControls?() })
                } else {
                    Picker("", selection: $settings.mode) {
                        ForEach(CaptureMode.allCases) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .disabled(controller.isBusy)

                    if settings.mode == .screen { sourceRow }

                    Divider()
                    cameraSection
                    Divider()
                    audioSection
                    Divider()

                    YouTubeView(controller: controller, settings: settings, showingPolicy: $showingYouTubePolicy,
                                onOpenSettings: { showingSettings = true })

                    if let warning = controller.warning { notice(warning, color: .orange) }
                    if let error = controller.errorMessage { notice(error, color: .red) }

                    recordButton
                }
            }
            .padding(14)
            .frame(width: PopoverView.width)
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { ceil($0.size.height) } action: { contentHeight = $0 }
        }
        .scrollIndicators(.hidden)
        .frame(height: min(contentHeight, max(300, (NSScreen.main?.visibleFrame.height ?? 900) - 100)))
        // Width is fixed; height follows the content. We don't let the hosting
        // view resize the popover window itself (that grows it *upward*, over the
        // menu bar) — we report the height and the delegate sets
        // `popover.contentSize`, which NSPopover re-anchors below the arrow.
        .frame(width: PopoverView.width, alignment: .top)
        // Measure the content's ideal height, independent of the height imposed
        // by AppKit. Otherwise resizing the popover changes the measurement and
        // can keep alternating between compressed and expanded layouts.
        .fixedSize(horizontal: false, vertical: true)
        .modifier(ControlsSurface())
        .onGeometryChange(for: CGFloat.self) { ceil($0.size.height) } action: { onHeightChange($0) }
    }

    // MARK: - Sections

    private var header: some View {
        HStack {
            if showingSettings {
                Button { showingSettings = false } label: {
                    Image(systemName: "chevron.left")
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Back to recording")
            }
            Text(showingSettings ? "Settings" : "Mool").font(.headline)
            Spacer()
            if controller.canStop {
                Text(controller.elapsed.clockString)
                    .font(.system(.body, design: .monospaced))
                    .foregroundStyle(.red)
            } else {
                Text(Hotkey.displayName)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            if !showingSettings {
                Button { showingSettings = true } label: {
                    Image(systemName: "gearshape")
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Settings")
                .help("Settings")
            }
            Button {
                controller.dismissPreview()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .semibold))
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .accessibilityLabel("Hide Mool")
            .help("Hide controls and camera bubble. Click Mool in the menu bar to bring them back.")
            .disabled(controller.isBusy)
        }
    }

    /// What "Screen" records: thumbnail + name of the chosen display/window,
    /// "Choose…" opens the system picker (Screens / Windows, live previews).
    private var sourceRow: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 5)
                    .fill(.quaternary)
                if let img = controller.sourceThumbnail {
                    Image(decorative: img, scale: 2)
                        .resizable()
                        .scaledToFill()
                } else {
                    Image(systemName: sourceIcon)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 60, height: 38)
            .clipShape(RoundedRectangle(cornerRadius: 5))

            VStack(alignment: .leading, spacing: 1) {
                Text(controller.sourceTitle)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let issue = controller.sourceIssue {
                    Text(issue).font(.caption).foregroundStyle(.orange).lineLimit(1)
                } else {
                    Text(controller.sourceSubtitle).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 4)

            if settings.source != .activeDisplay {
                Button {
                    controller.resetSource()
                } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.borderless)
                    .help("Back to the default: the screen under the cursor")
            }
            Button("Choose…") { controller.chooseSource() }
                .controlSize(.small)
                .disabled(controller.pickerBusy)
        }
        .disabled(controller.isBusy)
        .task { await controller.refreshSource() }
        .onChange(of: settings.source) { Task { await controller.refreshSource() } }
    }

    private var sourceIcon: String {
        switch settings.source {
        case .activeDisplay: "cursorarrow.and.square.on.square.dashed"
        case .display: "display"
        case .window: "macwindow"
        }
    }

    private var cameraSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                if settings.mode == .cameraOnly {
                    Label("Camera", systemImage: "video.fill")
                    Spacer()
                    Text("\(settings.cameraResolution.label) · 16:9").font(.caption).foregroundStyle(.secondary)
                } else {
                    Toggle("Camera bubble", isOn: $settings.bubbleEnabled)
                        .disabled(controller.isBusy)
                    Spacer()
                    Picker("", selection: $settings.bubbleSize) {
                        ForEach(BubbleSize.allCases) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 110)
                }
            }
            if settings.mode == .cameraOnly {
                Text("Frame yourself in the camera preview. Your screen stays out of the recording.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            if settings.bubbleEnabled || settings.mode == .cameraOnly {
                if controller.systemEffectsActive {
                    // R4: macOS Portrait/Background is compositing before we see
                    // frames. Mool's own segmentation is off; macOS owns the look.
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                        Text("Background by macOS Video Effects")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Change…") { controller.openSystemVideoEffects() }
                            .buttonStyle(ControlsLinkStyle())
                            .font(.caption)
                    }
                } else {
                    HStack(spacing: 8) {
                        Picker("", selection: $settings.background) {
                            ForEach(BackgroundMode.allCases) { Text($0.label).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        Button("System…") { controller.openSystemVideoEffects() }
                            .buttonStyle(ControlsLinkStyle())
                            .font(.caption)
                            .help("Use macOS Video Effects (Portrait / Background) instead. "
                                  + "Better matting, zero CPU; Mool's own background turns off while it's on.")
                    }
                }

                if !controller.systemEffectsActive, settings.background == .image {
                    HStack(spacing: 6) {
                        Button(imageButtonTitle) { chooseImage() }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .lineLimit(1)
                        if settings.backgroundImagePath != nil {
                            Button {
                                settings.backgroundImagePath = nil
                            } label: { Image(systemName: "xmark.circle.fill") }
                                .buttonStyle(.borderless)
                        }
                    }
                }

                // R1: burn-in means the preview *is* the recording, so Mirror
                // flips both. There is no "mirror me, save unmirrored".
                Toggle("Mirror (flips the recording too)", isOn: $settings.mirror)
                    .font(.callout)
            }
        }
        .onChange(of: settings.bubbleEnabled) { _, enabled in
            if enabled { controller.showCameraBubble() }
            else { Task { await controller.refreshBubble() } }
        }
        .onChange(of: settings.mode) { Task { await controller.refreshBubble() } }
    }

    private var imageButtonTitle: String {
        guard let path = settings.backgroundImagePath else { return "Choose image…" }
        return (path as NSString).lastPathComponent
    }

    private var audioSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("System audio", isOn: $settings.systemAudioEnabled)
            Toggle("Microphone", isOn: $settings.micEnabled)
            if settings.micEnabled {
                Picker("", selection: micBinding) {
                    ForEach(audioDevices.inputs, id: \.uniqueID) { device in
                        Text(device.localizedName).tag(device.uniqueID)
                    }
                }
                .labelsHidden()
            }
        }
        .disabled(controller.isBusy)
    }

    private var settingsContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("YouTube").font(.subheadline.bold())
            YouTubeView(controller: controller, settings: settings, showingPolicy: $showingYouTubePolicy, isSettings: true)
            Divider()
            Text("Recording").font(.subheadline.bold())
            HStack {
                Text((settings.recordingDirectory.path as NSString).abbreviatingWithTildeInPath)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(settings.recordingDirectory.path)
                Spacer()
                Button("Choose folder…", action: chooseRecordingFolder)
                    .buttonStyle(ControlsLinkStyle())
                    .disabled(controller.isBusy)
            }
            .font(.caption)
            RecordingQualityView(settings: settings, controller: controller)
            Divider()
            launchAtLoginSection
            Divider()
            footer
        }
    }

    private func chooseRecordingFolder() {
        controller.hideControls?()
        defer { controller.showControls?() }
        let panel = NSOpenPanel()
        panel.title = "Choose recording folder"
        panel.prompt = "Choose"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = settings.recordingDirectory
        NSApp.activate()
        if panel.runModal() == .OK, let folder = panel.url {
            settings.recordingDirectory = folder
        }
    }

    private var launchAtLoginSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle("Launch at login", isOn: Binding(
                get: { launchAtLogin.isEnabled },
                set: { launchAtLogin.setEnabled($0) }))
                .help("Open Mool automatically when you log in to your Mac.")

            if launchAtLogin.requiresApproval {
                HStack {
                    Text("Allow Mool in System Settings.")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Open…") {
                        controller.hideControls?()
                        launchAtLogin.openSystemSettings()
                    }
                    .buttonStyle(ControlsLinkStyle())
                }
                .font(.caption)
            }
            if let error = launchAtLogin.errorMessage {
                notice(error, color: .red)
            }
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Version " + (ReleaseUpdate.installedVersion ?? "unknown"))
                Spacer()
                Button(checkingUpdate ? "Checking…" : "Check for Updates…") {
                    Task { await checkForUpdates() }
                }
                .disabled(checkingUpdate)
                .buttonStyle(ControlsLinkStyle())
            }
            .font(.caption)
            if let updateMessage {
                Text(updateMessage).font(.caption).foregroundStyle(.secondary)
            }
            if let updateDownload {
                Link("Download update (.dmg)", destination: updateDownload).font(.caption)
            }
            HStack {
                Button("Copy Diagnostics", action: onCopyDiagnostics)
                    .help("Copy app state and recent logs, and reveal the saved report in Finder.")
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
            }
            .buttonStyle(ControlsLinkStyle())
            .font(.caption)
            HStack {
                Button("Privacy & terms") { showingYouTubePolicy = true }
                    .buttonStyle(.plain)
                Spacer()
                Link("Built by Qais", destination: URL(string: "https://qaishweidi.com")!)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    @MainActor
    private func checkForUpdates() async {
        guard !checkingUpdate else { return }
        checkingUpdate = true
        defer { checkingUpdate = false }
        updateDownload = nil
        updateMessage = nil
        do {
            switch try await ReleaseUpdate.check() {
            case .current: updateMessage = "You’re up to date."
            case .unpublished: updateMessage = "No public release is available yet."
            case .download(let version, let url):
                updateMessage = "Mool \(version) is available."
                updateDownload = url
            }
        } catch {
            updateMessage = error.localizedDescription
        }
    }

    private func notice(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var micBinding: Binding<String> {
        Binding(
            get: { settings.resolvedMicDeviceID ?? "" },
            set: { settings.micDeviceID = $0 })
    }

    private var recordButton: some View {
        Button {
            controller.toggle()
        } label: {
            HStack {
                Spacer()
                Text(buttonTitle)
                Spacer()
            }
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .tint(controller.canStop ? .red : .accentColor)
        .disabled(controller.isBusy && !controller.canStop)
        .keyboardShortcut(.defaultAction)
    }

    private var buttonTitle: String {
        switch controller.phase {
        case .idle: settings.mode == .cameraOnly ? "Record camera" : "Record"
        case .preparing: "Starting…"
        case .recording, .paused: "Stop"
        case .pausing: "Pausing…"
        case .stopping: "Saving…"
        }
    }

    private func chooseImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK, let url = panel.url {
            settings.backgroundImagePath = url.path
        }
    }
}
