import Foundation
import simd

enum PanoramaRenderIssue: Equatable, Sendable {
    case metalUnavailable, unsupportedFrame, texture, drawable, command, noFrame

    var message: String {
        switch self {
        case .metalUnavailable: "此设备当前无法创建全景画面。"
        case .unsupportedFrame: "设备输出了全景渲染无法使用的帧格式。"
        case .texture: "设备未能为全景帧创建纹理。"
        case .drawable: "全景画面暂时无法显示到屏幕。"
        case .command: "设备未能绘制全景帧。"
        case .noFrame: "媒体正在播放，但设备没有输出全景画面。"
        }
    }
}

enum PanoramaSurfaceEvent: Sendable {
    case frameDisplayed
    case issue(PanoramaRenderIssue)
    case displaySupportsEDR(Bool)
    case diagnostics(PanoramaSurfaceDiagnostics)
}

struct PanoramaSurfaceDiagnostics: Equatable, Sendable {
    var displayTick = false
    var pixelFormat: UInt32?
    var width: Int?
    var height: Int?
    var textureError: Int32?
    var displayed = false

    var diagnosticLine: String {
        var parts = [displayTick ? "全景显示已调度" : "全景显示未调度"]
        if let pixelFormat, let width, let height {
            parts.append("帧格式 \(String(format: "%08X", pixelFormat)) · \(width) × \(height)")
        }
        if let textureError { parts.append("CoreVideo \(textureError)") }
        if displayed { parts.append("画面已呈现") }
        return parts.joined(separator: " · ")
    }
}

struct PanoramaYCbCrConversion: Equatable, Sendable {
    enum Matrix { case bt601, bt709, bt2020 }

    let levels: SIMD4<Float>
    let weights: SIMD4<Float>

    init(isTenBit: Bool, videoRange: Bool, matrix: Matrix) {
        let codeStep: Float = isTenBit ? 4 : 1
        let textureStep: Float = isTenBit ? 64.0 / 65_535 : 1.0 / 255
        let lumaBlack = (videoRange ? 16 : 0) * codeStep * textureStep
        let chromaCenter = 128 * codeStep * textureStep
        let maximum: Float = isTenBit ? 1_023 : 255
        let lumaSpan = (videoRange ? 219 * codeStep : maximum) * textureStep
        let chromaSpan = (videoRange ? 224 * codeStep : maximum) * textureStep
        levels = SIMD4(lumaBlack, 1 / lumaSpan, chromaCenter, 1 / chromaSpan)
        let kr: Float
        let kb: Float
        switch matrix {
        case .bt601: (kr, kb) = (0.299, 0.114)
        case .bt709: (kr, kb) = (0.2126, 0.0722)
        case .bt2020: (kr, kb) = (0.2627, 0.0593)
        }
        let kg = 1 - kr - kb
        let red = 2 * (1 - kr)
        let blue = 2 * (1 - kb)
        weights = SIMD4(red, -kb / kg * blue, -kr / kg * red, blue)
    }
}

enum PanoramaHemisphere {
    static func inFront(_ rotation: simd_quatf) -> simd_quatf {
        let forward = rotation.act(SIMD3<Float>(0, 0, 1))
        if abs(forward.x) + abs(forward.z) < 0.0001 { return rotation }
        let yaw = atan2(forward.x, forward.z)
        // Keep a small visible part of the picture at an edge, even when a saved or gyro pose faces backward.
        let edge = Float.pi / 2 - 0.02
        let constrained = min(max(yaw, -edge), edge)
        if yaw == constrained { return rotation }
        return simd_quatf(angle: constrained - yaw, axis: SIMD3(0, 1, 0)) * rotation
    }
}

enum PanoramaPresentation: Equatable {
    case disabled, waiting, displayed, failed(PanoramaRenderIssue)
}

struct FirstPanoramaFrameDeadline {
    private var baseline: Double?

    mutating func reset() { baseline = nil }

    mutating func reached(playhead: Double, isPlaying: Bool) -> Bool {
        guard isPlaying, playhead.isFinite else { reset(); return false }
        guard let baseline, playhead >= baseline else {
            self.baseline = playhead
            return false
        }
        // Use the media clock so slow downloads and a paused application never count as a renderer failure.
        return playhead - baseline >= 3
    }
}

enum VideoDynamicRange: Equatable, Sendable {
    case unknown, standard, high

    func usesExtendedColor(displaySupportsEDR: Bool, isOriginalHDR: Bool, canUseOriginalMetadata: Bool) -> Bool {
        guard displaySupportsEDR else { return false }
        switch self {
        case .high: return true
        case .standard: return false
        case .unknown: return canUseOriginalMetadata && isOriginalHDR
        }
    }
}
