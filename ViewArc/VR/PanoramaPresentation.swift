import Foundation

enum PanoramaRenderIssue: Equatable, Sendable {
    case metalUnavailable, unsupportedFrame, texture, command, noFrame

    var message: String {
        switch self {
        case .metalUnavailable: "此设备当前无法创建全景画面。"
        case .unsupportedFrame: "设备输出了全景渲染无法使用的帧格式。"
        case .texture: "设备未能为全景帧创建纹理。"
        case .command: "设备未能绘制全景帧。"
        case .noFrame: "媒体正在播放，但设备没有输出全景画面。"
        }
    }
}

enum PanoramaSurfaceEvent: Sendable {
    case frameDisplayed
    case issue(PanoramaRenderIssue)
    case displaySupportsEDR(Bool)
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
