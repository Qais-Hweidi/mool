import AppKit
import Combine
import QuartzCore

/// Thread-safe box for the values the camera queue needs to render a frame.
private final class RenderParams: @unchecked Sendable {
    private let lock = NSLock()
    private var _config = Segmenter.Config()
    private var _sidePx: CGFloat = 400
    private var _recordingWriter: CameraMovieWriter?

    var recordingWriter: CameraMovieWriter? {
        get { lock.withLock { _recordingWriter } }
        set { lock.withLock { _recordingWriter = newValue } }
    }

    var config: Segmenter.Config {
        get { lock.withLock { _config } }
        set { lock.withLock { _config = newValue } }
    }
    var sidePx: CGFloat {
        get { lock.withLock { _sidePx } }
        set { lock.withLock { _sidePx = newValue } }
    }
}

/// At most one presentation is queued; stalled UI retains only the latest frame.
final class LatestPreviewFrame: @unchecked Sendable {
    private let lock = NSLock()
    private var image: CGImage?

    func offer(_ image: CGImage) -> Bool {
        lock.withLock {
            let needsPresentation = self.image == nil
            self.image = image
            return needsPresentation
        }
    }

    func take() -> CGImage? {
        lock.withLock {
            defer { image = nil }
            return image
        }
    }
}

/// Circular overlay for screen capture; a 16:9 preview for camera-only capture.
/// SCK includes the circle in screen mode; camera-only saves the processed frames directly.
@MainActor
final class BubbleWindow: NSPanel, BurnedIn {

    private let camera = CameraEngine()
    private let segmenter = Segmenter()
    private let params = RenderParams()
    private let imageLayer = CALayer()
    private let previewFrame = LatestPreviewFrame()
    private var cancellables = Set<AnyCancellable>()
    private let settings = Settings.shared
    private var cameraOnly = false
    private var savedBubbleFrame: NSRect?

    /// macOS Video Effects are compositing the background before we see frames
    /// (R4). While true, Mool's own segmentation is forced off.
    @Published private(set) var systemEffectsActive = false

    var windowID: CGWindowID? { CGWindowID(exactly: windowNumber) }

    /// Right-click menu. The menubar item can end up under the notch on a full
    /// menu bar, so the bubble is the reliable way to reach the app.
    var menuProvider: (() -> NSMenu)?
    /// A click that isn't a drag opens the controls.
    var onClick: (() -> Void)?

    init() {
        let d = Settings.shared.bubbleSize.diameter
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: d, height: d),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false)

        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = .floating
        isFloatingPanel = true
        becomesKeyOnlyIfNeeded = true
        hidesOnDeactivate = false
        isMovableByWindowBackground = false      // we drag by hand, to snap on release
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]

        let view = BubbleView()
        view.wantsLayer = true
        contentView = view
        if let host = view.layer {
            host.masksToBounds = true
            host.cornerRadius = d / 2
            host.borderWidth = 2
            host.borderColor = NSColor.white.withAlphaComponent(0.35).cgColor
            host.backgroundColor = NSColor.black.withAlphaComponent(0.6).cgColor
            imageLayer.frame = host.bounds
            imageLayer.contentsGravity = .resizeAspectFill
            imageLayer.magnificationFilter = .trilinear
            host.addSublayer(imageLayer)
        }

        camera.onFrame = { [weak self] frame in
            guard let self else { return }
            let p = self.params
            guard let cg = self.segmenter.render(frame, config: p.config, sidePx: p.sidePx)
            else { return }
            p.recordingWriter?.appendVideo(cg, at: frame.time)
            guard self.previewFrame.offer(cg) else { return }
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, let image = self.previewFrame.take() else { return }
                    self.present(image)
                }
            }
        }
        camera.onSystemEffectsChange = { [weak self] active in
            // CameraEngine already hops to main for us.
            MainActor.assumeIsolated {
                guard let self else { return }
                self.systemEffectsActive = active
                self.syncParams()
            }
        }

        syncParams()
        observeSettings()
        placeInDefaultCorner()
    }

    // MARK: - Lifecycle

    func start() async throws {
        updateLayout()
        syncParams()
        orderFrontRegardless()
        do {
            try await camera.start(cameraOnly: cameraOnly, profile: settings.cameraProfile)
        } catch {
            hide()
            throw error
        }
        systemEffectsActive = camera.systemEffectsActive
        syncParams()
    }

    func hide() {
        camera.stop()
        orderOut(nil)
        imageLayer.contents = nil
    }

    func setRecordingWriter(_ writer: CameraMovieWriter?) {
        params.recordingWriter = writer
    }

    private func present(_ image: CGImage) {
        guard isVisible else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.contents = image
        CATransaction.commit()
    }

    // MARK: - Settings

    private func observeSettings() {
        settings.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.updateLayout()
                        self.syncParams()
                    }
                }
            }
            .store(in: &cancellables)
    }

    private func syncParams() {
        params.config = Segmenter.Config(
            // R4: when macOS composites the background itself, don't stack ours on top.
            background: systemEffectsActive ? .none : settings.background,
            imagePath: settings.backgroundImagePath,
            mirror: settings.mirror,
            widescreen: cameraOnly)
        let scale = screen?.backingScaleFactor ?? 2
        params.sidePx = cameraOnly ? CGFloat(settings.cameraResolution.width) : frame.width * scale
    }

    private func updateLayout() {
        let wantsCameraOnly = settings.mode == .cameraOnly
        if wantsCameraOnly != cameraOnly {
            cameraOnly = wantsCameraOnly
            imageLayer.contents = nil
            if cameraOnly {
                savedBubbleFrame = frame
                let visible = (screen ?? NSScreen.main)?.visibleFrame ?? frame
                let width = min(640, visible.width - 48, (visible.height - 48) * 16 / 9)
                let size = NSSize(width: width, height: width * 9 / 16)
                setFrame(NSRect(x: visible.midX - size.width / 2,
                                y: visible.midY - size.height / 2,
                                width: size.width, height: size.height), display: true)
            } else if let savedBubbleFrame {
                setFrame(savedBubbleFrame, display: true)
                self.savedBubbleFrame = nil
            }
        }
        title = cameraOnly ? "Mool Camera Preview" : "Mool Camera Bubble"
        contentView?.setAccessibilityLabel(cameraOnly ? "Camera preview. Drag to move; click for controls."
                                                    : "Camera bubble. Drag to move; click for controls.")
        if !cameraOnly { resize(to: settings.bubbleSize) }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        contentView?.layer?.cornerRadius = cameraOnly ? 20 : frame.width / 2
        contentView?.layer?.cornerCurve = cameraOnly ? .continuous : .circular
        contentView?.layer?.borderWidth = cameraOnly ? 0 : 2
        imageLayer.frame = contentView?.bounds ?? .zero
        CATransaction.commit()
    }

    func resize(to size: BubbleSize) {
        guard !cameraOnly else { return }
        let d = size.diameter
        guard abs(frame.width - d) > 0.5 else { return }
        let center = CGPoint(x: frame.midX, y: frame.midY)
        setFrame(NSRect(x: center.x - d / 2, y: center.y - d / 2, width: d, height: d),
                 display: true)
        contentView?.layer?.cornerRadius = d / 2
        imageLayer.frame = contentView?.bounds ?? .zero
        syncParams()
        snapToNearestCorner(animated: false)
    }

    // MARK: - Placement

    private static let margin: CGFloat = 24
    /// How close to a corner you must release before it snaps.
    private static let snapDistance: CGFloat = 160

    private func placeInDefaultCorner() {
        guard let visible = (screen ?? NSScreen.main)?.visibleFrame else { return }
        setFrameOrigin(CGPoint(x: visible.minX + Self.margin, y: visible.minY + Self.margin))
    }

    func snapToNearestCorner(animated: Bool = true) {
        guard let visible = (screen ?? NSScreen.main)?.visibleFrame else { return }
        let m = Self.margin
        let corners = [
            CGPoint(x: visible.minX + m, y: visible.minY + m),
            CGPoint(x: visible.maxX - frame.width - m, y: visible.minY + m),
            CGPoint(x: visible.minX + m, y: visible.maxY - frame.height - m),
            CGPoint(x: visible.maxX - frame.width - m, y: visible.maxY - frame.height - m),
        ]
        let origin = frame.origin
        guard let best = corners.min(by: { hypot($0.x - origin.x, $0.y - origin.y)
                                         < hypot($1.x - origin.x, $1.y - origin.y) })
        else { return }
        guard hypot(best.x - origin.x, best.y - origin.y) < Self.snapDistance else { return }
        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.14
                animator().setFrameOrigin(best)
            }
        } else {
            setFrameOrigin(best)
        }
    }
}

/// Hand-rolled dragging so we know when the drag *ends* and can snap.
private final class BubbleView: NSView {
    private var grabOffset: CGPoint?
    private var pressOrigin: CGPoint?
    private var dragged = false

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        grabOffset = event.locationInWindow
        pressOrigin = NSEvent.mouseLocation
        dragged = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard let window, let grab = grabOffset else { return }
        let p = NSEvent.mouseLocation
        if let start = pressOrigin, hypot(p.x - start.x, p.y - start.y) > 3 { dragged = true }
        window.setFrameOrigin(CGPoint(x: p.x - grab.x, y: p.y - grab.y))
    }

    override func mouseUp(with event: NSEvent) {
        grabOffset = nil
        let bubble = window as? BubbleWindow
        if dragged {
            bubble?.snapToNearestCorner()
        } else {
            bubble?.onClick?()
        }
        dragged = false
    }

    override func rightMouseDown(with event: NSEvent) {
        guard let menu = (window as? BubbleWindow)?.menuProvider?() else { return }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }
}
