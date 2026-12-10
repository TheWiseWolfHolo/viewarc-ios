import Foundation
import ViewArcCore

/// 本机上的一个视频文件。
struct LocalVideo: Identifiable, Hashable, Sendable {
    /// 稳定键：续播进度、投影偏好都按它保存，移动沙盒路径后保持不变。
    let id: String
    /// 应用文件夹内的文件，或已取得安全作用域访问权的外部文件。
    let url: URL
    /// 显示名，不含扩展名。
    let name: String
    let bytes: Int64
    let modifiedAt: Date
}

/// 交给播放界面的全部内容。
struct LocalPlayback: Sendable {
    let input: PlaybackInput
    let item: MediaItem
    let source: MediaSourceInfo
}

struct LocalPlaybackError: LocalizedError {
    let errorDescription: String?
}

enum LocalPlaybackLoader {
    /// 探测文件并组装播放输入。全程不访问网络。
    static func load(_ video: LocalVideo) async throws -> LocalPlayback {
        throw LocalPlaybackError(errorDescription: "本地播放尚未接入。")
    }

    /// 上次看到的位置（秒）；没看过返回 nil。
    static func resumeSeconds(for id: String) -> Double? { nil }

    /// 删除文件时清掉它的进度。
    static func forget(_ id: String) {}
}
