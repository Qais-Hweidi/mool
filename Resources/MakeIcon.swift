#!/usr/bin/env swift
// Renders Mool's app icon at every size and writes AppIcon.icns.
// Run:  swift Resources/MakeIcon.swift
import AppKit

// MARK: - The mark
//
// A screen (rounded rect outline) with the camera bubble punched through its
// bottom-left corner, and a record dot inside the bubble. Says "screen
// recording with a camera bubble" without a single word.

func drawIcon(in ctx: CGContext, size S: CGFloat) {
    ctx.saveGState()

    // Squircle plate.
    let plate = CGPath(roundedRect: CGRect(x: 0, y: 0, width: S, height: S),
                       cornerWidth: S * 0.2237, cornerHeight: S * 0.2237,
                       transform: nil)
    ctx.addPath(plate)
    ctx.clip()

    func paintPlate() {
        let space = CGColorSpaceCreateDeviceRGB()
        let gradient = CGGradient(colorsSpace: space, colors: [
            NSColor(srgbRed: 0.42, green: 0.33, blue: 1.00, alpha: 1).cgColor,
            NSColor(srgbRed: 0.20, green: 0.10, blue: 0.55, alpha: 1).cgColor,
        ] as CFArray, locations: [0, 1])!
        ctx.drawLinearGradient(gradient, start: CGPoint(x: 0, y: S),
                               end: CGPoint(x: S, y: 0), options: [])
        let sheen = CGGradient(colorsSpace: space, colors: [
            NSColor(white: 1, alpha: 0.16).cgColor,
            NSColor(white: 1, alpha: 0.0).cgColor,
        ] as CFArray, locations: [0, 1])!
        ctx.drawRadialGradient(sheen,
                               startCenter: CGPoint(x: S * 0.30, y: S * 0.88), startRadius: 0,
                               endCenter: CGPoint(x: S * 0.30, y: S * 0.88), endRadius: S * 0.78,
                               options: [])
    }
    paintPlate()

    // Screen, centred on the plate: it's the shape the eye reads first. The
    // bubble sits tucked into its bottom-left corner, the way Mool's camera
    // bubble sits on the recorded screen.
    let stroke = S * 0.046
    let screenSize = CGSize(width: S * 0.46, height: S * 0.327)
    let r = S * 0.124
    let gap = S * 0.048
    let screen = CGRect(x: (S - screenSize.width) / 2, y: (S - screenSize.height) / 2,
                        width: screenSize.width, height: screenSize.height)
    let screenPath = CGPath(roundedRect: screen,
                            cornerWidth: S * 0.068, cornerHeight: S * 0.068, transform: nil)
    let bubbleCenter = CGPoint(x: screen.minX + S * 0.035, y: screen.minY + S * 0.035)
    let hole = CGRect(x: bubbleCenter.x - r - gap, y: bubbleCenter.y - r - gap,
                      width: (r + gap) * 2, height: (r + gap) * 2)
    let bubble = CGRect(x: bubbleCenter.x - r, y: bubbleCenter.y - r, width: r * 2, height: r * 2)

    // Draw the cut screen and the bubble inside one transparency layer so the
    // shadow follows their final shapes instead of being sliced off by the
    // punched-out ring.
    ctx.setShadow(offset: CGSize(width: 0, height: -S * 0.012), blur: S * 0.05,
                  color: NSColor(white: 0, alpha: 0.28).cgColor)
    ctx.beginTransparencyLayer(auxiliaryInfo: nil)
    ctx.setStrokeColor(NSColor.white.cgColor)
    ctx.setLineWidth(stroke)
    ctx.addPath(screenPath)
    ctx.strokePath()
    ctx.setBlendMode(.clear)
    ctx.fillEllipse(in: hole)
    ctx.setBlendMode(.normal)
    ctx.setFillColor(NSColor.white.cgColor)
    ctx.fillEllipse(in: bubble)
    ctx.endTransparencyLayer()
    ctx.setShadow(offset: .zero, blur: 0, color: nil)

    // Record dot.
    let dot = r * 0.46
    ctx.setFillColor(NSColor(srgbRed: 1.0, green: 0.27, blue: 0.31, alpha: 1).cgColor)
    ctx.fillEllipse(in: CGRect(x: bubbleCenter.x - dot, y: bubbleCenter.y - dot,
                               width: dot * 2, height: dot * 2))

    ctx.restoreGState()
}

// MARK: - Rendering

func render(size: Int) -> Data {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    let gc = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current = gc
    drawIcon(in: gc.cgContext, size: CGFloat(size))
    gc.flushGraphics()
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let root = URL(fileURLWithPath: CommandLine.arguments.count > 1
               ? CommandLine.arguments[1]
               : FileManager.default.currentDirectoryPath)
let iconset = root.appendingPathComponent("build/AppIcon.iconset")
try? FileManager.default.removeItem(at: iconset)
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)

for (pt, scale) in [(16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2),
                    (256, 1), (256, 2), (512, 1), (512, 2)] {
    let px = pt * scale
    let name = scale == 1 ? "icon_\(pt)x\(pt).png" : "icon_\(pt)x\(pt)@2x.png"
    try render(size: px).write(to: iconset.appendingPathComponent(name))
}
try render(size: 1024).write(to: root.appendingPathComponent("build/icon-preview.png"))
print("wrote \(iconset.path)")
