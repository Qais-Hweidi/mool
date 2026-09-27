import AppKit
import SwiftUI

/// Use an opaque, appearance-aware surface instead of the popover's vibrancy.
struct ControlsSurface: ViewModifier {
    func body(content: Content) -> some View {
        content
            .foregroundStyle(.primary)
            .background(Color(nsColor: .windowBackgroundColor))
    }
}

/// Secondary actions stay recognizable as links without relying on blue contrast.
struct ControlsLinkStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .underline()
            .foregroundStyle(isEnabled ? Color.primary : Color.secondary)
            .opacity(configuration.isPressed ? 0.65 : (isEnabled ? 1 : 0.5))
            .contentShape(Rectangle())
    }
}
