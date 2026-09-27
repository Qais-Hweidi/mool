import CoreGraphics
import Foundation

enum RecordingFrameRate: Int, CaseIterable, Identifiable, Sendable {
    case fps30 = 30, fps60 = 60
    var id: Int { rawValue }
    var label: String { "\(rawValue) fps" }
}

enum ScreenResolution: String, CaseIterable, Identifiable, Sendable {
    case native, hd1080, qhd1440, uhd4K
    var id: String { rawValue }
    var label: String {
        switch self {
        case .native: "Native"
        case .hd1080: "1080p"
        case .qhd1440: "1440p"
        case .uhd4K: "4K"
        }
    }

    /// Fit inside the selected resolution, preserving orientation and aspect ratio.
    /// Smaller sources are never enlarged. HEVC requires even pixel dimensions.
    func dimensions(for source: CGSize) -> (width: Int, height: Int) {
        let bounds: CGSize
        switch self {
        case .native: bounds = source
        case .hd1080: bounds = CGSize(width: 1920, height: 1080)
        case .qhd1440: bounds = CGSize(width: 2560, height: 1440)
        case .uhd4K: bounds = CGSize(width: 3840, height: 2160)
        }
        let limit = source.height > source.width && self != .native
            ? CGSize(width: bounds.height, height: bounds.width) : bounds
        let scale = min(1, limit.width / max(1, source.width), limit.height / max(1, source.height))
        func even(_ value: CGFloat) -> Int { max(2, Int(value) / 2 * 2) }
        return (even(source.width * scale), even(source.height * scale))
    }
}

enum CameraResolution: String, CaseIterable, Identifiable, Sendable {
    case hd720, hd1080, uhd4K
    var id: String { rawValue }
    var label: String {
        switch self {
        case .hd720: "720p"
        case .hd1080: "1080p"
        case .uhd4K: "4K"
        }
    }
    var width: Int {
        switch self {
        case .hd720: 1280
        case .hd1080: 1920
        case .uhd4K: 3840
        }
    }
    var height: Int { width * 9 / 16 }
}

struct CameraProfile: Hashable, Sendable {
    var resolution: CameraResolution = .hd1080
    var frameRate: RecordingFrameRate = .fps30

    func matches(width: Int32, height: Int32, minimumFPS: Double, maximumFPS: Double) -> Bool {
        Int(width) == resolution.width && Int(height) == resolution.height
            && minimumFPS <= Double(frameRate.rawValue) && maximumFPS >= Double(frameRate.rawValue)
    }
}
