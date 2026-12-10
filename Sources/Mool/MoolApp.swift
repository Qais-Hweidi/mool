@preconcurrency import AppKit
import Carbon
import os
import SwiftUI

/// Marker for windows that are burned into the recording on purpose (the
/// camera bubble). Everything else we own is excluded from the content filter.
protocol BurnedIn: AnyObject {}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {

    nonisolated static let log = Logger(subsystem: "com.hweidiqais.mool", category: "ui")

    private var statusItem: NSStatusItem!
    private let popover = NSPopover()
    private var hotkey: Hotkey?
    private var outsideClickMonitor: Any?
    private var recordingToolbar: RecordingToolbar?
    private var recordingCountdown: RecordingCountdown?
    let controller = RecordingController()

    func applicationDidFinishLaunching(_ notification: Notification) {
        if AppLocation.offerMoveIfNeeded() { return }
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.autosaveName = "MoolStatusItem"
        statusItem.button?.image = MenubarIcon.image(recording: false)
        statusItem.button?.toolTip = "Mool"
        statusItem.button?.setAccessibilityLabel("Mool")
        statusItem.button?.target = self
        statusItem.button?.action = #selector(statusItemClicked)
        statusItem.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])

        popover.behavior = .transient
        popover.animates = false
        // Last known height so the first open doesn't visibly jump.
        let saved = UserDefaults.standard.double(forKey: "popoverHeight")
        popover.contentSize = CGSize(width: PopoverView.width, height: saved > 0 ? saved : 460)

        controller.chromeWindowIDs = { [weak self] in self?.ownWindowIDs() ?? [] }
        controller.showRecordingToolbar = { [weak self] in
            guard let self else { return }
            if recordingToolbar == nil { recordingToolbar = RecordingToolbar(controller: controller) }
            recordingToolbar?.show()
        }
        controller.hideRecordingToolbar = { [weak self] in self?.recordingToolbar?.hide() }
        controller.showCountdown = { [weak self] number in
            guard let self else { return }
            if recordingCountdown == nil { recordingCountdown = RecordingCountdown() }
            recordingCountdown?.show(number)
        }
        controller.hideCountdown = { [weak self] in self?.recordingCountdown?.orderOut(nil) }
        controller.onPhaseChange = { [weak self] phase in
            guard let self else { return }
            statusItem.button?.image = MenubarIcon.image(recording: phase == .recording || phase == .paused)
            if phase == .recording { closeControls() }
        }

        controller.contextMenu = { [weak self] in
            self?.makeMenu() ?? NSMenu()
        }
        controller.bubbleClicked = { [weak self] in self?.togglePopover() }
        controller.showControls = { [weak self] in
            guard let self else { return }
            if reopenControlsInWindow { showControlsWindow() } else { showPopover() }
        }
        controller.hideControls = { [weak self] in
            guard let self else { return }
            reopenControlsInWindow = controlsWindow?.isVisible == true
            closeControls()
        }

        hotkey = Hotkey { [weak self] in
            MainActor.assumeIsolated {
                self?.closeControls()
                self?.controller.toggle()
            }
        }

        // Transient popovers can stay open for clicks on other apps' menus
        // and nonactivating panels. The fallback controls window needs the
        // same outside-click dismissal. Observe mouse clicks only.
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self,
                      self.popover.isShown || self.controlsWindow?.isVisible == true else { return }
                self.closeControls()
            }
        }

        // Finder/Spotlight launches should open controls on the first launch,
        // just as reopening an already-running app does. Login items stay quiet.
        let launchReason = NSAppleEventManager.shared().currentAppleEvent?
            .paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue
        if launchReason != keyAELaunchedAsLogInItem {
            Task { @MainActor [weak self] in
                self?.showControlsWindow()
            }
        }

        Self.log.notice("launch\n\(self.diagnosticsLines().joined(separator: "\n"), privacy: .private)")
        installDiagnosticsSignal()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        LaunchAtLogin.shared.refresh()
    }

    func applicationDidResignActive(_ notification: Notification) {
        closeControls()
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let outsideClickMonitor {
            NSEvent.removeMonitor(outsideClickMonitor)
            self.outsideClickMonitor = nil
        }
    }

    // Opening an already-running menu bar app must still provide controls when
    // macOS hides its icon. This window does not depend on status item placement.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        Self.log.notice("reopen requested, visible=\(flag)")
        showControlsWindow()
        return false
    }

    // MARK: - Diagnostics

    /// App-side state for a diagnostics report.
    func diagnosticsLines() -> [String] {
        var lines = Diagnostics.environment()
        let window = statusItem.button?.window
        // Control Center can block an item even when its proxy window exists
        // and isVisible is true. Report raw state without declaring it visible.
        lines.append("menubar: isVisible=\(statusItem.isVisible)"
                     + " window=\(window.map { NSStringFromRect($0.frame) } ?? "nil")"
                     + " screen=\(window?.screen?.localizedName ?? "none")")
        lines.append("popover: shown=\(popover.isShown) size=\(NSStringFromSize(popover.contentSize))")
        lines.append("controls window: shown=\(controlsWindow?.isVisible == true)")
        lines.append("launch at login: enabled=\(LaunchAtLogin.shared.isEnabled)"
                     + " requiresApproval=\(LaunchAtLogin.shared.requiresApproval)")
        lines.append("phase: \(String(describing: controller.phase))"
                     + " bubble=\(controller.bubble?.isVisible ?? false)"
                     + " systemEffects=\(controller.systemEffectsActive)")
        if let e = controller.errorMessage { lines.append("error: \(e)") }
        if let w = controller.warning { lines.append("warning: \(w)") }
        return lines
    }

    @objc private func copyDiagnostics() {
        writeDiagnostics(userTriggered: true)
    }

    /// Report → ~/Library/Logs/Mool/. User-triggered: also
    /// clipboard + reveal. `make.sh snap` triggers it with SIGUSR1.
    private func writeDiagnostics(userTriggered: Bool) {
        var report = ["# Mool diagnostics — \(Date().formatted(date: .abbreviated, time: .standard))", ""]
        report += diagnosticsLines()
        report += ["", "# log (this process)"]
        report += Diagnostics.recentLog()
        let text = report.joined(separator: "\n")
        guard let url = Diagnostics.save(text, toClipboard: userTriggered) else { return }
        Self.log.notice("diagnostics written to \(url.lastPathComponent, privacy: .public)")
        if userTriggered { NSWorkspace.shared.activateFileViewerSelecting([url]) }
    }

    private var signalSource: DispatchSourceSignal?

    /// `kill -USR1 <pid>` (make.sh snap) → diagnostics without touching the UI.
    private func installDiagnosticsSignal() {
        signal(SIGUSR1, SIG_IGN)
        let src = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
        src.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.writeDiagnostics(userTriggered: false)
            }
        }
        src.resume()
        signalSource = src
    }

    /// Every window we own that must not appear in the recording.
    private func ownWindowIDs() -> [CGWindowID] {
        NSApp.windows.compactMap { win in
            guard win.isVisible, !(win is BurnedIn) else { return nil }
            // windowNumber is an Int and is not always a valid CGWindowID:
            // it can be negative, or wider than UInt32 on macOS 26.
            return CGWindowID(exactly: win.windowNumber)
        }
    }

    @objc private func statusItemClicked() {
        // Right-click opens the same menu as the camera bubble.
        if NSApp.currentEvent?.type == .rightMouseUp {
            statusItem.menu = makeMenu()
            statusItem.button?.performClick(nil)
            statusItem.menu = nil   // left-click keeps opening the popover
            return
        }
        // While recording, any left click on the menubar item stops — no popover hunt.
        if controller.canStop {
            controller.toggle()
            return
        }
        togglePopover()
    }

    func showPopover() {
        if !popover.isShown { togglePopover() }
    }

    /// Building the controls initializes YouTube state and can request Keychain
    /// access. Wait for an explicit open instead of doing this at login.
    private func preparePopoverContent() {
        guard popover.contentViewController == nil else { return }
        let host = NSHostingController(
            rootView: PopoverView(controller: controller, settings: .shared,
                                  onCopyDiagnostics: { [weak self] in self?.copyDiagnostics() }) { [weak self] h in
                // Resize after SwiftUI finishes its current layout pass.
                Task { @MainActor in self?.resizePopover(to: h) }
            })
        host.sizingOptions = []
        popover.contentViewController = host
    }

    /// Content height changed (a row appeared or went away). Resize in place;
    /// NSPopover keeps the arrow where it is, so the box grows downward.
    private func resizePopover(to height: CGFloat) {
        let h = ceil(height)
        guard h.isFinite, h > 0, abs(popover.contentSize.height - h) > 0.5 else { return }
        popover.contentSize = CGSize(width: PopoverView.width, height: h)
        UserDefaults.standard.set(h, forKey: "popoverHeight")
        Self.log.info("""
            resized popover to \(h) \
            window=\(NSStringFromRect(self.popover.contentViewController?.view.window?.frame ?? .zero), privacy: .public)
            """)
    }

    func togglePopover() {
        if popover.isShown {
            popover.performClose(nil)
            return
        }
        guard let button = statusItem.button else { return }
        controller.restorePreview()
        preparePopoverContent()
        LaunchAtLogin.shared.refresh()
        controlsWindow?.orderOut(nil)
        NSApp.activate()
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
    }

    private var controlsWindow: NSPanel?
    private var reopenControlsInWindow = false

    /// A normal controls window is the fallback for Finder/Spotlight;
    /// unlike an invisible popover anchor, it remains usable
    /// when Control Center suppresses the status item.
    private func showControlsWindow() {
        controller.restorePreview()
        LaunchAtLogin.shared.refresh()
        popover.performClose(nil)
        if controlsWindow == nil {
            let window = NSPanel(
                contentRect: NSRect(origin: .zero, size: popover.contentSize),
                styleMask: [.titled, .closable, .utilityWindow], backing: .buffered, defer: false)
            window.title = "Mool"
            window.delegate = self
            window.isReleasedWhenClosed = false
            window.level = .floating
            window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
            let host = NSHostingController(
                rootView: PopoverView(controller: controller, settings: .shared,
                                      onCopyDiagnostics: { [weak self] in self?.copyDiagnostics() }) { [weak window] height in
                    Task { @MainActor in
                        let h = ceil(height)
                        guard let window, h.isFinite, h > 0,
                              abs(window.contentRect(forFrameRect: window.frame).height - h) > 0.5
                        else { return }
                        let top = window.frame.maxY
                        window.setContentSize(NSSize(width: PopoverView.width, height: h))
                        window.setFrameTopLeftPoint(NSPoint(x: window.frame.minX, y: top))
                    }
                })
            host.sizingOptions = []
            window.contentViewController = host
            window.center()
            controlsWindow = window
        }
        NSApp.activate()
        controlsWindow?.makeKeyAndOrderFront(nil)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        Self.log.notice("window close requested: controls=\(sender === self.controlsWindow) busy=\(self.controller.isBusy)")
        guard sender === controlsWindow else { return true }
        // Match the in-app ×: hide controls and stop the preview together.
        // dismissPreview also refuses dismissal while recording or saving.
        controller.dismissPreview()
        Self.log.notice("after dismissal: controls=\(sender.isVisible) bubble=\(self.controller.bubble?.isVisible ?? false)")
        return false // The reusable panel is hidden by dismissPreview.
    }

    /// Right-click menu for the bubble — the escape hatch when the menubar item
    /// is invisible.
    private func makeMenu() -> NSMenu {
        let menu = NSMenu()
        let record = NSMenuItem(
            title: controller.canStop ? "Stop Recording" : "Record",
            action: #selector(menuToggleRecord), keyEquivalent: "")
        record.target = self
        menu.addItem(record)

        let controls = NSMenuItem(title: "Controls…", action: #selector(menuShowControls),
                                  keyEquivalent: "")
        controls.target = self
        menu.addItem(controls)

        if !controller.isBusy {
            let visible = controller.bubble?.isVisible == true
            let bubble = NSMenuItem(title: visible ? "Hide Camera Bubble" : "Show Camera Bubble",
                                    action: visible ? #selector(menuHideBubble) : #selector(menuShowBubble),
                                    keyEquivalent: "")
            bubble.target = self
            menu.addItem(bubble)
        }

        menu.addItem(.separator())
        let diag = NSMenuItem(title: "Copy Diagnostics", action: #selector(copyDiagnostics),
                              keyEquivalent: "")
        diag.target = self
        diag.toolTip = "State + recent log → clipboard and ~/Library/Logs/Mool/"
        menu.addItem(diag)

        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit Mool", action: #selector(NSApplication.terminate(_:)),
                              keyEquivalent: "q")
        menu.addItem(quit)
        return menu
    }

    @objc private func menuToggleRecord() { controller.toggle() }
    @objc private func menuHideBubble() { controller.hideCameraBubble() }
    @objc private func menuShowBubble() { controller.showCameraBubble() }
    @objc private func menuShowControls() { showPopover() }

    private func closeControls() {
        popover.performClose(nil)
        controlsWindow?.orderOut(nil)
    }
}
