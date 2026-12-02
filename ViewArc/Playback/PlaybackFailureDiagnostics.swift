import Foundation

enum PlaybackFailurePhase: String {
    case relayStartup = "启动本机中继"
    case opening = "打开媒体"
    case externalOpening = "mpv 打开媒体"
    case reading = "播放期间读取媒体"
    case playerState = "读取系统播放器状态"
    case audioSession = "启动音频会话"

    var message: String {
        switch self {
        case .relayStartup: "无法建立本机媒体连接。"
        case .opening: "系统播放器未能打开媒体流。请查看诊断。"
        case .externalOpening: "mpv 未能打开原片。请查看播放诊断。"
        case .reading: "播放期间读取媒体失败。请查看诊断。"
        case .playerState: "系统返回了无法识别的播放状态。"
        case .audioSession: "音频设备暂时无法用于播放。"
        }
    }
}

struct PlaybackSystemErrorCode: Equatable {
    let category: String
    let code: Int

    init(domain: String, code: Int) {
        switch domain {
        case "AVFoundationErrorDomain": category = "AVFoundation"
        case "CoreMediaErrorDomain": category = "Core Media"
        case NSURLErrorDomain: category = "URLSession"
        case NSOSStatusErrorDomain: category = "OSStatus"
        case NSPOSIXErrorDomain: category = "POSIX"
        case NSCocoaErrorDomain: category = "Cocoa"
        default: category = "其他"
        }
        self.code = code
    }

    var label: String { "\(category) \(code)" }

    static func chain(for error: (any Error)?) -> [Self] {
        var current = error.map { $0 as NSError }
        var codes: [Self] = []
        for _ in 0..<4 {
            guard let entry = current else { break }
            let code = Self(domain: entry.domain, code: entry.code)
            if !codes.contains(code) { codes.append(code) }
            current = entry.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return codes
    }
}
