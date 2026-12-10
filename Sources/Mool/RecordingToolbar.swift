import AppKit
import SwiftUI

/// One persistent window ID, including confirmations, excluded by the capture filter.
@MainActor
final class RecordingToolbar: NSPanel {
    private var displayTracker: Timer?

    init(controller: RecordingController) {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 310, height: 62),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        title = "Mool Recording Controls"
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = .floating
        isFloatingPanel = true
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        isMovableByWindowBackground = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        let host = NSHostingView(rootView: RecordingToolbarView(controller: controller) { [weak self] expanded in
            guard let self else { return }
            let size = NSSize(width: expanded ? 340 : 310, height: expanded ? 220 : 62)
            var origin = frame.origin // Expand upwards from the toolbar, keeping it on-screen.
            if let visible = (screen ?? NSScreen.main)?.visibleFrame {
                origin.x = max(visible.minX, min(origin.x, visible.maxX - size.width))
                origin.y = max(visible.minY, min(origin.y, visible.maxY - size.height))
            }
            setFrame(NSRect(origin: origin, size: size), display: true)
        })
        host.sizingOptions = []
        contentView = host
        if !setFrameUsingName("RecordingToolbar"), let screen = NSScreen.main {
            setFrameOrigin(NSPoint(x: screen.visibleFrame.midX - frame.width / 2,
                                   y: screen.visibleFrame.minY + 28))
        }
    }

    override var canBecomeKey: Bool { true }

    func show() {
        followCursorDisplay()
        orderFrontRegardless()
        displayTracker?.invalidate()
        let timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.followCursorDisplay() }
        }
        timer.tolerance = 0.04
        RunLoop.main.add(timer, forMode: .common)
        displayTracker = timer
    }

    func hide() {
        displayTracker?.invalidate()
        displayTracker = nil
        saveFrame(usingName: "RecordingToolbar")
        orderOut(nil)
    }

    private func followCursorDisplay() {
        // Let manual dragging finish before following to another display.
        guard NSEvent.pressedMouseButtons == 0,
              let destination = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }),
              screen?.displayID != destination.displayID else { return }
        setFrameOrigin(Self.relocatedOrigin(frame: frame, from: screen?.visibleFrame,
                                            to: destination.visibleFrame))
    }

    /// Preserve the dragged position proportionally across different display sizes.
    static func relocatedOrigin(frame: CGRect, from source: CGRect?, to destination: CGRect) -> CGPoint {
        guard let source else {
            return CGPoint(x: destination.midX - frame.width / 2, y: destination.minY + 28)
        }
        let x = min(1, max(0, (frame.minX - source.minX) / max(1, source.width - frame.width)))
        let y = min(1, max(0, (frame.minY - source.minY) / max(1, source.height - frame.height)))
        return CGPoint(x: destination.minX + x * max(0, destination.width - frame.width),
                       y: destination.minY + y * max(0, destination.height - frame.height))
    }
}

private struct RecordingToolbarView: View {
    @ObservedObject var controller: RecordingController
    var resize: (Bool) -> Void
    @MoolViewState private var confirmation: Confirmation?

    private enum Confirmation: Equatable {
        case restart, delete
        var title: String { self == .restart ? "Restart recording?" : "Delete recording?" }
        var action: String { self == .restart ? "Restart" : "Delete" }
        var message: String {
            self == .restart
                ? "The current recording will be discarded and a new recording will start."
                : "The current recording will be permanently deleted."
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            confirmationView
            controls
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 24))
        .overlay(RoundedRectangle(cornerRadius: 24).stroke(.white.opacity(0.18), lineWidth: 1))
        .padding(1)
        .preferredColorScheme(.dark)
        .onChange(of: confirmation) { _, value in resize(value != nil) }
        .onChange(of: controller.phase) { _, phase in
            if phase == .idle { confirmation = nil }
        }
    }

    @ViewBuilder
    private var confirmationView: some View {
        if let confirmation {
            Text(confirmation.title).font(.headline)
            Text(confirmation.message).font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Cancel") { self.confirmation = nil }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button(confirmation.action, role: .destructive) {
                    self.confirmation = nil
                    Task {
                        if confirmation == .restart { await controller.restartRecording() }
                        else { await controller.deleteRecording() }
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .disabled(!controller.canStop)
            }
            .buttonStyle(.bordered)
        }
    }

    private var controls: some View {
        HStack(spacing: 16) {
            ToolbarDragHandle().frame(width: 12, height: 28)
                .help("Drag to move recording controls")
            action("Stop recording", icon: "stop.circle", color: .red) {
                Task { await controller.stop() }
            }
            Text(controller.elapsed.clockString)
                .font(.system(.body, design: .monospaced).weight(.medium))
                .foregroundStyle(controller.phase == .paused ? Color.secondary : Color.red)
                .frame(minWidth: 52, alignment: .leading)
                .accessibilityLabel("Elapsed recording time")
                .help(controller.phase == .paused ? "Recording paused" : "Recording time")
            Spacer(minLength: 0)
            action(controller.phase == .paused ? "Resume recording" : "Pause recording",
                   icon: controller.phase == .paused ? "play.circle" : "pause.circle") {
                Task {
                    if controller.phase == .paused { await controller.resumeRecording() }
                    else { await controller.pauseRecording() }
                }
            }
            action("Restart recording", icon: "arrow.counterclockwise") { confirmation = .restart }
            action("Delete recording", icon: "trash") { confirmation = .delete }
        }
        .disabled(!controller.canStop || confirmation != nil)
    }

    private func action(_ title: String, icon: String, color: Color = .secondary,
                        perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Image(systemName: icon).font(.system(size: 22)).frame(width: 24, height: 28)
                .foregroundStyle(color)
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityLabel(title)
    }
}

private struct ToolbarDragHandle: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { DragView() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class DragView: NSView {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
        override func draw(_ dirtyRect: NSRect) {
            NSColor.secondaryLabelColor.setFill()
            for x in [3.0, 9.0] {
                for y in [8.0, 14.0, 20.0] {
                    NSBezierPath(ovalIn: NSRect(x: x - 1, y: y - 1, width: 2, height: 2)).fill()
                }
            }
        }
    }
}
