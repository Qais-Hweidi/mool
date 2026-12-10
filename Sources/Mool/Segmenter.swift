import CoreImage
import CoreImage.CIFilterBuiltins
import Metal
import os
@preconcurrency import Vision

/// Vision person mask + CIBlendWithMask compositing, in square or 16:9 framing.
/// Lives on the camera queue; never touch it from anywhere else.
final class Segmenter: @unchecked Sendable {

    struct Config: Sendable, Equatable {
        var background: BackgroundMode = .none
        var imagePath: String?
        var mirror: Bool = false
        var widescreen: Bool = false
    }

    private static let log = OSLog(subsystem: "com.hweidiqais.mool", category: .pointsOfInterest)

    // R6: create the request ONCE and reuse it. It is stateful across a frame
    // sequence, and per-frame construction is the documented cause of the lag.
    // It is `var` only so we can replace a request that gets stuck failing
    // (seen after a cold-start Vision/ANE hiccup: every perform() throws until
    // the process is relaunched).
    private var request = Segmenter.makeRequest(quality: .balanced)

    private static func makeRequest(
        quality: VNGeneratePersonSegmentationRequest.QualityLevel
    ) -> VNGeneratePersonSegmentationRequest {
        let r = VNGeneratePersonSegmentationRequest()
        r.qualityLevel = quality
        r.outputPixelFormat = kCVPixelFormatType_OneComponent8
        return r
    }

    /// Consecutive perform() failures before the request is rebuilt.
    private static let rebuildAfterFailures = 5
    private var consecutiveFailures = 0

    private let context: CIContext = {
        if let device = MTLCreateSystemDefaultDevice() {
            return CIContext(mtlDevice: device, options: [
                .workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
                .cacheIntermediates: false,
            ])
        }
        return CIContext(options: [.cacheIntermediates: false])
    }()

    // Adaptive cost control (R6). Ladder: (.balanced, every frame) →
    // (.fast, every frame) → (.fast, every other frame). Steps down when the
    // median cost of a 30-frame window exceeds `slowMs`; steps back up after
    // `recoverAfterWindows` consecutive windows under `cheapMs`. A step-up that
    // is undone within a few windows doubles that wait, so a borderline machine
    // settles instead of oscillating. Median, not mean: one 400 ms cold-start
    // frame must not demote us for the rest of the session.
    private static let windowFrames = 30
    private static let slowMs = 14.0
    private static let cheapMs = 6.0
    private var recentCost: [Double] = []
    private var segmentEvery = 1
    private var frameIndex = 0
    private var lastMask: CIImage?
    private var cheapWindows = 0
    private var recoverAfterWindows = 4
    private var windowsSinceStepUp = Int.max

    private var cachedBGPath: String?
    private var cachedBGExtent: CGRect?
    private var cachedBG: CIImage?
    private var retryBackgroundAfter = ContinuousClock.now

    /// Returns a `sidePx`-wide image, square for the bubble or 16:9 for camera-only.
    func render(_ frame: PixelFrame, config: Config, sidePx: CGFloat) -> CGImage? {
        var image = CIImage(cvPixelBuffer: frame.buffer)
        if config.mirror {
            image = image
                .transformed(by: CGAffineTransform(scaleX: -1, y: 1))
                .transformed(by: CGAffineTransform(translationX: image.extent.width, y: 0))
        }
        let square = config.widescreen ? centerCrop(image, aspect: 16 / 9) : centerSquare(image)
        // A mask from the other framing cannot be reused after switching modes.
        if let lastMask, lastMask.extent != square.extent { self.lastMask = nil }

        var composited = square
        if config.background != .none {
            if let bg = background(config, source: square), let mask = mask(for: square) {
                let blend = CIFilter.blendWithMask()
                blend.inputImage = square
                blend.backgroundImage = bg
                blend.maskImage = mask
                composited = blend.outputImage ?? blurred(square)
            } else {
                // No mask at all (Vision failing, nothing cached). Never fall
                // through to the raw feed — that leaks the room the user asked
                // us to hide. Show the whole frame blurred instead.
                composited = blurred(square)
            }
        }

        let scale = sidePx / composited.extent.width
        let scaled = composited
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let out = CGRect(x: 0, y: 0, width: sidePx,
                         height: config.widescreen ? sidePx * 9 / 16 : sidePx)
        return context.createCGImage(scaled.transformed(
            by: CGAffineTransform(translationX: -scaled.extent.minX, y: -scaled.extent.minY)),
                                     from: out)
    }

    // MARK: - Mask

    private func mask(for square: CIImage) -> CIImage? {
        frameIndex &+= 1
        if segmentEvery > 1, frameIndex % segmentEvery != 0, let cached = lastMask {
            return cached
        }

        let id = OSSignpostID(log: Self.log)
        os_signpost(.begin, log: Self.log, name: "segment", signpostID: id)
        let t0 = CFAbsoluteTimeGetCurrent()

        let handler = VNImageRequestHandler(ciImage: square, options: [:])
        var failed = false
        do {
            try handler.perform([request])
        } catch {
            failed = true
            consecutiveFailures += 1
            os_log("segmentation perform failed (%d in a row): %{public}@",
                   log: Self.log, type: .error,
                   consecutiveFailures, String(describing: error))
        }

        let cost = (CFAbsoluteTimeGetCurrent() - t0) * 1000
        os_signpost(.end, log: Self.log, name: "segment", signpostID: id, "%.1f ms", cost)

        if failed {
            if consecutiveFailures >= Self.rebuildAfterFailures {
                os_log("rebuilding segmentation request after %d failures",
                       log: Self.log, type: .error, consecutiveFailures)
                request = Self.makeRequest(quality: request.qualityLevel)
                consecutiveFailures = 0
                recentCost.removeAll(keepingCapacity: true)
            }
            return lastMask
        }
        consecutiveFailures = 0
        adapt(cost)

        guard let result = request.results?.first else {
            os_log("segmentation returned no result", log: Self.log, type: .error)
            return lastMask
        }
        let raw = CIImage(cvPixelBuffer: result.pixelBuffer)
        // Pre-scale once, here — not per-composite.
        let scaled = raw
            .transformed(by: CGAffineTransform(scaleX: square.extent.width / raw.extent.width,
                                               y: square.extent.height / raw.extent.height))
            .transformed(by: CGAffineTransform(translationX: square.extent.minX,
                                               y: square.extent.minY))
        lastMask = scaled
        return scaled
    }

    private func adapt(_ ms: Double) {
        recentCost.append(ms)
        guard recentCost.count >= Self.windowFrames else { return }
        let sorted = recentCost.sorted()
        let median = sorted[sorted.count / 2]
        recentCost.removeAll(keepingCapacity: true)
        if windowsSinceStepUp != .max { windowsSinceStepUp += 1 }

        if median > Self.slowMs {
            cheapWindows = 0
            if windowsSinceStepUp < 4 {
                // Stepped up and it didn't hold — wait longer before retrying.
                recoverAfterWindows = min(recoverAfterWindows * 2, 64)
            }
            windowsSinceStepUp = .max
            if request.qualityLevel == .balanced {
                request.qualityLevel = .fast
                os_log("segmentation %.1f ms/frame, dropping to .fast",
                       log: Self.log, type: .info, median)
            } else if segmentEvery == 1 {
                segmentEvery = 2
                os_log("segmentation still %.1f ms/frame, skipping every other frame",
                       log: Self.log, type: .info, median)
            }
            return
        }

        guard median < Self.cheapMs else { cheapWindows = 0; return }
        cheapWindows += 1
        guard cheapWindows >= recoverAfterWindows else { return }
        cheapWindows = 0
        if segmentEvery > 1 {
            segmentEvery = 1
            windowsSinceStepUp = 0
            os_log("segmentation %.1f ms/frame, back to every frame",
                   log: Self.log, type: .info, median)
        } else if request.qualityLevel == .fast {
            request.qualityLevel = .balanced
            windowsSinceStepUp = 0
            os_log("segmentation %.1f ms/frame, back to .balanced",
                   log: Self.log, type: .info, median)
        }
    }

    // MARK: - Background

    private func background(_ config: Config, source: CIImage) -> CIImage? {
        let extent = source.extent
        switch config.background {
        case .none:
            return nil
        case .blur:
            return blurred(source)
        case .image:
            guard let path = config.imagePath else { return nil }
            if cachedBGPath != path || cachedBGExtent != extent ||
                (cachedBG == nil && ContinuousClock.now >= retryBackgroundAfter) {
                cachedBG = Self.loadImage(path, fitting: extent)
                    .flatMap { context.createCGImage($0, from: extent) }
                    .map { CIImage(cgImage: $0).transformed(by:
                        CGAffineTransform(translationX: extent.minX, y: extent.minY)) }
                cachedBGPath = path
                cachedBGExtent = extent
                if cachedBG == nil { retryBackgroundAfter = .now + .seconds(5) }
            }
            return cachedBG
        }
    }

    /// Blur hides mask-edge errors, which is half the reason it exists.
    /// Clamp first, otherwise the blur eats the frame border.
    private func blurred(_ source: CIImage) -> CIImage {
        let extent = source.extent
        let blur = CIFilter.gaussianBlur()
        blur.inputImage = source.clampedToExtent()
        blur.radius = Float(extent.width * 0.05)
        return blur.outputImage?.cropped(to: extent) ?? source
    }

    private static func loadImage(_ path: String, fitting extent: CGRect) -> CIImage? {
        guard let src = CIImage(contentsOf: URL(fileURLWithPath: path)) else { return nil }
        let scale = max(extent.width / src.extent.width, extent.height / src.extent.height)
        let scaled = src.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let dx = (scaled.extent.width - extent.width) / 2
        let dy = (scaled.extent.height - extent.height) / 2
        return scaled
            .transformed(by: CGAffineTransform(translationX: -scaled.extent.minX - dx + extent.minX,
                                               y: -scaled.extent.minY - dy + extent.minY))
            .cropped(to: extent)
    }

    // MARK: - Geometry

    private func centerSquare(_ image: CIImage) -> CIImage {
        centerCrop(image, aspect: 1)
    }

    private func centerCrop(_ image: CIImage, aspect: CGFloat) -> CIImage {
        let e = image.extent
        let width = min(e.width, e.height * aspect)
        let height = width / aspect
        let rect = CGRect(x: e.midX - width / 2, y: e.midY - height / 2,
                          width: width, height: height)
        return image.cropped(to: rect)
    }
}
