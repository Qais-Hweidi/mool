import AppKit
import Testing
@testable import Mool

@MainActor
struct RecordingToolbarTests {
    @Test func followsAcrossDisplaysKeepingRelativeDraggedPosition() {
        let source = CGRect(x: 0, y: 0, width: 1728, height: 1084)
        let destination = CGRect(x: 1728, y: 37, width: 1920, height: 1050)
        let frame = CGRect(x: (1728 - 310) / 2, y: 28, width: 310, height: 62)
        let origin = RecordingToolbar.relocatedOrigin(frame: frame, from: source, to: destination)
        #expect(abs(origin.x - (destination.midX - 155)) < 0.01)
        let moved = CGRect(origin: origin, size: frame.size)
        #expect(destination.contains(moved))
        let restored = RecordingToolbar.relocatedOrigin(frame: moved, from: destination, to: source)
        #expect(abs(restored.x - frame.minX) < 0.01)
        #expect(abs(restored.y - frame.minY) < 0.01)
    }

    @Test func confirmationStaysVisibleOnSmallerDisplay() {
        let source = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let destination = CGRect(x: -1280, y: 0, width: 1280, height: 720)
        let frame = CGRect(x: 1800, y: 1000, width: 340, height: 220)
        let origin = RecordingToolbar.relocatedOrigin(frame: frame, from: source, to: destination)
        #expect(destination.contains(CGRect(origin: origin, size: frame.size)))
    }
}
