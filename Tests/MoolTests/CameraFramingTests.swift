import Testing
import CoreImage
import CoreMedia
@testable import Mool

struct CameraFramingTests {
    /// Colored outer bands must survive camera-only framing and disappear in
    /// the square bubble crop. This catches a widescreen container displaying
    /// the old square feed stretched to fit.
    @Test func testCameraKeepsFullWidthWhileBubbleCrops() throws {
        let frame = try makeFrame()
        let segmenter = Segmenter()
        let wide = try #require(segmenter.render(frame,
            config: .init(widescreen: true), sidePx: 1280))
        #expect(wide.width == 1280)
        #expect(wide.height == 720)
        #expect(try rgb(wide, x: 20) == [255, 0, 0])
        #expect(try rgb(wide, x: 640) == [0, 255, 0])
        #expect(try rgb(wide, x: 1260) == [0, 0, 255])

        let bubble = try #require(segmenter.render(frame, config: .init(), sidePx: 400))
        #expect(bubble.width == 400)
        #expect(bubble.height == 400)
        #expect(try rgb(bubble, x: 5) == [0, 255, 0])
        #expect(try rgb(bubble, x: 395) == [0, 255, 0])
    }

    @Test func testWideMirrorFlipsEdgesWithoutChangingFraming() throws {
        let image = try #require(Segmenter().render(try makeFrame(),
            config: .init(mirror: true, widescreen: true), sidePx: 1280))
        #expect(image.height == 720)
        #expect(try rgb(image, x: 20) == [0, 0, 255])
        #expect(try rgb(image, x: 1260) == [255, 0, 0])
    }

    @Test(arguments: [Optional<String>.none, "/missing-mool-background.png"])
    func missingBackgroundBlursInsteadOfShowingRawFrame(path: String?) throws {
        let frame = try makeFrame()
        let segmenter = Segmenter()
        let raw = try #require(segmenter.render(frame, config: .init(widescreen: true), sidePx: 1280))
        let hidden = try #require(segmenter.render(frame,
            config: .init(background: .image, imagePath: path, widescreen: true), sidePx: 1280))
        #expect(try rgb(raw, x: 200) == [0, 255, 0])
        let edge = try rgb(hidden, x: 200)
        #expect(edge[0] > 30 && edge[1] < 240)
    }

    @Test func previewKeepsOnlyLatestFrameDuringUIStall() throws {
        let frame = try makeFrame()
        let first = try #require(Segmenter().render(frame, config: .init(), sidePx: 100))
        let last = try #require(Segmenter().render(frame, config: .init(), sidePx: 200))
        let slot = LatestPreviewFrame()
        #expect(slot.offer(first))
        for _ in 0..<100 { #expect(!slot.offer(last)) }
        #expect(slot.take()?.width == 200)
        #expect(slot.take() == nil)
        #expect(slot.offer(first))
    }

    private func makeFrame() throws -> PixelFrame {
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(kCFAllocatorDefault, 1280, 720,
            kCVPixelFormatType_32BGRA,
            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
        #expect(status == kCVReturnSuccess)
        let pixels = try #require(buffer)
        CVPixelBufferLockBaseAddress(pixels, [])
        defer { CVPixelBufferUnlockBaseAddress(pixels, []) }
        let base = try #require(CVPixelBufferGetBaseAddress(pixels))
            .assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(pixels)
        for y in 0..<720 {
            for x in 0..<1280 {
                let offset = y * stride + x * 4
                base[offset] = x >= 1080 ? 255 : 0
                base[offset + 1] = (200..<1080).contains(x) ? 255 : 0
                base[offset + 2] = x < 200 ? 255 : 0
                base[offset + 3] = 255
            }
        }
        return PixelFrame(buffer: pixels, time: .zero)
    }

    private func rgb(_ image: CGImage, x: Int) throws -> [UInt8] {
        let context = try #require(CGContext(data: nil, width: image.width,
            height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let bytes = try #require(context.data).assumingMemoryBound(to: UInt8.self)
        let offset = (image.height / 2 * image.width + x) * 4
        return Array(UnsafeBufferPointer(start: bytes + offset, count: 3))
    }
}
