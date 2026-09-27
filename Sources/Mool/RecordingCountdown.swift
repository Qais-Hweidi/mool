import AppKit
import SwiftUI

@MainActor
final class RecordingCountdown: NSPanel {
    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 160, height: 160),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        title = "Mool Recording Countdown"
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = .floating
        hidesOnDeactivate = false
        ignoresMouseEvents = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
    }

    func show(_ number: Int) {
        if number == 3, let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main {
            setFrameOrigin(NSPoint(x: screen.visibleFrame.midX - frame.width / 2,
                                   y: screen.visibleFrame.midY - frame.height / 2))
        }
        contentView = NSHostingView(rootView:
            Text("\(number)")
                .font(.system(size: 88, weight: .semibold, design: .rounded))
                .foregroundStyle(.white)
                .frame(width: 160, height: 160)
                .background(.black.opacity(0.78), in: Circle())
                .accessibilityLabel("Recording starts in \(number)")
        )
        orderFrontRegardless()
    }
}
