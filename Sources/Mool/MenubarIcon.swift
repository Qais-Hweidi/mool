import AppKit

/// The application's screen-and-camera mark, enlarged for the menu bar.
@MainActor
enum MenubarIcon {

    private static let size = NSSize(width: 22, height: 18)

    static func image(recording: Bool) -> NSImage {
        // Supply standard and Retina representations of the same mark.
        let image = NSImage(size: size)
        for scale in [1, 2] as [CGFloat] {
            image.addRepresentation(render(recording: recording, size: size, scale: scale))
        }
        // macOS supplies the right monochrome colour for the menu bar.
        image.isTemplate = true
        return image
    }

    private static func render(recording: Bool, size: NSSize, scale: CGFloat) -> NSBitmapImageRep {
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        rep.size = size   // in points, so the 2× rep is recognised as @2x
        NSGraphicsContext.saveGraphicsState()
        let gc = NSGraphicsContext(bitmapImageRep: rep)!
        NSGraphicsContext.current = gc
        // The bitmap context already scales pixels to rep.size in points.
        draw(in: gc.cgContext, recording: recording)
        gc.flushGraphics()
        NSGraphicsContext.restoreGraphicsState()
        return rep
    }

    private static func draw(in ctx: CGContext, recording: Bool) {
        // Use the app icon's proportions, without its background or padding.
        let scale: CGFloat = 30
        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.translateBy(x: size.width / 2 - 0.529 * scale,
                        y: size.height / 2 - 0.529 * scale)
        ctx.scaleBy(x: scale, y: scale)

        let screen = CGRect(x: 0.334, y: 0.4065, width: 0.50, height: 0.355)
        ctx.addPath(CGPath(roundedRect: screen, cornerWidth: 0.068, cornerHeight: 0.068,
                           transform: nil))
        ctx.setStrokeColor(NSColor.black.cgColor)
        ctx.setLineWidth(0.050)
        ctx.strokePath()

        let radius: CGFloat = 0.135
        let gap: CGFloat = 0.058
        let bubble = CGRect(x: screen.minX - radius, y: screen.minY - radius,
                            width: radius * 2, height: radius * 2)
        ctx.setBlendMode(.clear)
        ctx.fillEllipse(in: bubble.insetBy(dx: -gap, dy: -gap))
        ctx.setBlendMode(.normal)
        ctx.setFillColor(NSColor.black.cgColor)
        ctx.fillEllipse(in: bubble)

        // The record dot becomes a transparent hole in the monochrome mark.
        let dot = radius * 0.46
        ctx.setBlendMode(.clear)
        ctx.fillEllipse(in: CGRect(x: screen.minX - dot, y: screen.minY - dot,
                                  width: dot * 2, height: dot * 2))
        ctx.setBlendMode(.normal)

        if recording {
            // A stop square inside the screen keeps recording distinct.
            ctx.fill(CGRect(x: 0.565, y: 0.52, width: 0.15, height: 0.15))
        }
    }

    /// Run the bundled executable with `--dump-icons <dir>` to inspect the artwork.
    static func dump(to directory: String) {
        for recording in [false, true] {
            let rep = render(recording: recording, size: size, scale: 8)
            let name = recording ? "menubar-recording.png" : "menubar-idle.png"
            try? rep.representation(using: .png, properties: [:])?
                .write(to: URL(fileURLWithPath: directory).appendingPathComponent(name))
        }
    }
}
