import AVFoundation
import CoreGraphics
import Foundation
import Testing
@testable import Mool

struct RecordingQualityTests {
    @Test func screenPreservesAspectRatioAndDoesNotUpscale() {
        let wide = ScreenResolution.hd1080.dimensions(for: CGSize(width: 3840, height: 2160))
        #expect(wide.width == 1920 && wide.height == 1080)
        let portrait = ScreenResolution.hd1080.dimensions(for: CGSize(width: 2160, height: 3840))
        #expect(portrait.width == 1080 && portrait.height == 1920)
        let small = ScreenResolution.uhd4K.dimensions(for: CGSize(width: 1280, height: 720))
        #expect(small.width == 1280 && small.height == 720)
        let retina = ScreenResolution.hd1080.dimensions(for: CGSize(width: 3456, height: 2234))
        #expect(retina.height == 1080 && retina.width < 1920)
        #expect(abs(Double(retina.width) / Double(retina.height) - 3456.0 / 2234) < 0.002)
        let native = ScreenResolution.native.dimensions(for: CGSize(width: 3456, height: 2234))
        #expect(native.width == 3456 && native.height == 2234)
        let odd = ScreenResolution.native.dimensions(for: CGSize(width: 1001, height: 701))
        #expect(odd.width == 1000 && odd.height == 700)
    }

    @Test func cameraFormatsMustSupportTheResolutionAndFrameRateTogether() {
        let profile = CameraProfile(resolution: .uhd4K, frameRate: .fps60)
        #expect(!profile.matches(width: 3840, height: 2160, minimumFPS: 1, maximumFPS: 30))
        #expect(!profile.matches(width: 1920, height: 1080, minimumFPS: 1, maximumFPS: 60))
        #expect(profile.matches(width: 3840, height: 2160, minimumFPS: 1, maximumFPS: 60))
    }

    @Test @MainActor func qualityDefaultsAndChangesSurviveRelaunch() throws {
        let test = try TestDefaults("MoolQualityTests")
        defer { test.remove() }
        let defaults = test.defaults
        let settings = Settings(defaults: defaults)
        #expect(settings.screenResolution == .native)
        #expect(settings.screenFrameRate == .fps60)
        #expect(settings.cameraProfile == CameraProfile(resolution: .hd1080, frameRate: .fps30))
        settings.screenResolution = .qhd1440
        settings.screenFrameRate = .fps30
        settings.cameraResolution = .uhd4K
        settings.cameraFrameRate = .fps60
        let restored = Settings(defaults: defaults)
        #expect(restored.screenResolution == .qhd1440)
        #expect(restored.screenFrameRate == .fps30)
        #expect(restored.cameraProfile == CameraProfile(resolution: .uhd4K, frameRate: .fps60))
        defaults.set(120, forKey: "cameraFrameRate")
        #expect(Settings(defaults: defaults).cameraFrameRate == .fps30)
    }
}

@Suite(.serialized)
struct CameraQualityEncodingTests {
    @Test(arguments: [CameraProfile(resolution: .hd720, frameRate: .fps60),
                      CameraProfile(), CameraProfile(resolution: .uhd4K, frameRate: .fps30)])
    func cameraMovieUsesSelectedDimensionsAndFrameTiming(profile: CameraProfile) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("MoolQuality-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let output = folder.appendingPathComponent("segment.mov")
        let context = try #require(CGContext(data: nil, width: profile.resolution.width,
            height: profile.resolution.height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.6, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: profile.resolution.width, height: profile.resolution.height))
        let frame = try #require(context.makeImage())
        let writer = try CameraMovieWriter(outputURL: output, captureMic: false, captureSystemAudio: false, profile: profile)
        defer { writer.cancel() }
        let scratch = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        #expect(scratch.count == 1 && scratch[0].hasPrefix("Mool-camera-"))
        try writer.begin(at: .zero)
        for second in 0...1 {
            for _ in 0..<100 {
                writer.appendVideo(frame, at: CMTime(value: Int64(second), timescale: 1))
                if writer.duration > Double(second) { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(writer.duration > Double(second))
        }
        async let first = writer.finish()
        async let second = writer.finish()
        let results = try await (first, second)
        #expect(results.0 == output && results.1 == output)
        #expect(try await writer.finish() == output)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["segment.mov"])
        let asset = AVURLAsset(url: output)
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let size = try await track.load(.naturalSize)
        #expect(size.width == CGFloat(profile.resolution.width))
        #expect(size.height == CGFloat(profile.resolution.height))
        let duration = try await asset.load(.duration).seconds
        #expect(abs(duration - (1 + 1 / Double(profile.frameRate.rawValue))) < 0.005)
    }
}
