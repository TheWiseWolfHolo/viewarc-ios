import Foundation
import ViewArcPlaybackCore
import Network

struct RelayPlaybackFailure: Equatable, Sendable, CustomStringConvertible {
    enum Upstream: String, Equatable, Sendable {
        case jellyfin = "Jellyfin 连接端"
        case delegatedMedia = "外部媒体节点"
    }

    enum Stage: String, Equatable, Sendable {
        case loopback = "本机中继"
        case source = "媒体流"
        case playlist = "播放列表"
        case segment = "媒体分段"
        case subtitle = "字幕"

        init(resourceURL url: URL) {
            if url.pathComponents.contains(where: { $0.caseInsensitiveCompare("subtitles") == .orderedSame }) {
                self = .subtitle
            } else if ["m3u8", "m3u"].contains(url.pathExtension.lowercased()) {
                self = .playlist
            } else if url.pathComponents.contains(where: { ["hls", "hls1", "trickplay"].contains($0.lowercased()) }) ||
                        ["ts", "m4s", "aac", "vtt", "webvtt"].contains(url.pathExtension.lowercased()) {
                self = .segment
            } else {
                self = .source
            }
        }
    }

    enum PlaylistFailure: String, Equatable, Sendable {
        case encoding = "字符编码无效"
        case structure = "结构无效或没有可用的播放版本"
        case unsupportedTag = "含未支持的播放列表指令"
        case invalidReference = "引用格式无效"
        case blockedReference = "引用超出服务器或播放模式允许的范围"
        case sizeLimit = "超过大小或条目上限"
    }

    enum UnexpectedContent: String, Equatable, Sendable {
        case html = "网页"
        case json = "JSON 文档"

        init?(mime: String) {
            if ["text/html", "application/xhtml+xml"].contains(mime) {
                self = .html
            } else if mime == "application/json" || (mime.hasPrefix("application/") && mime.hasSuffix("+json")) {
                self = .json
            } else {
                return nil
            }
        }
    }

    enum NetworkCode: Equatable, Sendable {
        case posix(Int), dns(Int), tls(Int), wifiAware, other

        init(_ error: NWError) {
            switch error {
            case let .posix(code): self = .posix(Int(code.rawValue))
            case let .dns(code): self = .dns(Int(code))
            case let .tls(code): self = .tls(Int(code))
            case .wifiAware: self = .wifiAware
            @unknown default: self = .other
            }
        }

        var label: String {
            switch self {
            case let .posix(code): "POSIX \(code)"
            case let .dns(code): "DNS \(code)"
            case let .tls(code): "TLS \(code)"
            case .wifiAware: "Wi-Fi Aware"
            case .other: "系统未分类"
            }
        }
    }

    enum Reason: Equatable, Sendable, CustomStringConvertible, CustomReflectable {
        case listener(NetworkCode?)
        case localConnection(NetworkCode)
        case localHeaderTimeout
        case localEndpointRejected
        case localConnectionLimit
        case localHTTP(Int)
        case rejectedInitialSource
        case upstreamHTTP(Int)
        case upstreamNetwork(urlErrorCode: Int?, code: Int)
        case invalidUpstreamResponse
        case unexpectedContent(UnexpectedContent)
        case redirectRejected(status: Int)
        case redirectLimit(status: Int)
        case externalRedirectDisabled
        case externalPlaylist
        case progressiveRange(ProgressiveMediaRange.Failure)
        case playlist(PlaylistFailure)
        case bufferLimit

        var customMirror: Mirror { Mirror(self, children: [:]) }

        var description: String {
            switch self {
            case let .listener(code): code.map { "监听失败（\($0.label)）" } ?? "监听失败"
            case let .localConnection(code): "连接失败（\(code.label)）"
            case .localHeaderTimeout: "未按时收到播放器请求"
            case .localEndpointRejected: "接入地址不符合本机中继策略"
            case .localConnectionLimit: "超过本机中继连接数上限"
            case let .localHTTP(status): "拒绝播放器请求（HTTP \(status)）"
            case .rejectedInitialSource: "初始地址被安全策略拒绝"
            case let .upstreamHTTP(status): "服务器返回 HTTP \(status)"
            case let .upstreamNetwork(urlErrorCode, code):
                urlErrorCode.map { "服务器连接失败（URLSession \($0)）" } ?? "服务器读取失败（错误 \(code)）"
            case .invalidUpstreamResponse: "服务器返回无法处理的响应"
            case let .unexpectedContent(content): "服务器返回\(content.rawValue)（HTTP 200）"
            case let .redirectRejected(status): "拒绝不符合播放策略的重定向（HTTP \(status)）"
            case let .redirectLimit(status): "重定向次数超限（HTTP \(status)）"
            case .externalRedirectDisabled: "外部媒体跳转已关闭"
            case .externalPlaylist: "外部地址返回了播放列表"
            case let .progressiveRange(failure): failure.rawValue
            case let .playlist(reason): reason.rawValue
            case .bufferLimit: "媒体转发超过缓冲上限"
            }
        }
    }

    let stage: Stage
    let reason: Reason
    let upstream: Upstream?

    init(stage: Stage, reason: Reason, upstream: Upstream? = nil) {
        self.stage = stage
        self.reason = reason
        self.upstream = upstream
    }

    var description: String { diagnosticLine }

    var diagnosticLine: String {
        if let upstream, case let .upstreamHTTP(status) = reason {
            return "\(stage.rawValue) · \(upstream.rawValue)返回 HTTP \(status)"
        }
        return "\(stage.rawValue) · \(reason.description)"
    }

    var message: String {
        switch reason {
        case .listener, .localConnection, .localHeaderTimeout, .localEndpointRejected, .localConnectionLimit, .localHTTP:
            "播放器无法通过本机连接读取媒体。"
        case .rejectedInitialSource, .redirectRejected, .redirectLimit:
            "播放地址被安全策略拒绝。"
        case .externalRedirectDisabled:
            "此服务器的外部媒体跳转已关闭。可在设置中开启后重试。"
        case .externalPlaylist:
            "外部地址返回了播放列表。外部地址仅用于直接播放媒体文件。"
        case let .progressiveRange(failure):
            "\(failure.rawValue)。"
        case let .upstreamHTTP(status) where status == 401 || status == 403:
            "服务器拒绝了媒体请求。请检查账号的播放权限。"
        case let .upstreamHTTP(status) where status == 404 || status == 410:
            "服务器找不到当前媒体流。"
        case let .upstreamHTTP(status) where status == 429:
            "服务器报告请求过于频繁，请稍后再试。"
        case .upstreamHTTP(502):
            "媒体请求收到 HTTP 502。Jellyfin 或媒体网关未能提供这段视频。"
        case let .upstreamHTTP(status):
            "服务器未返回可播放的媒体（HTTP \(status)）。"
        case let .upstreamNetwork(urlErrorCode, _) where urlErrorCode == URLError.Code.timedOut.rawValue:
            "等待服务器传送媒体超时。"
        case .upstreamNetwork:
            "读取服务器媒体时连接中断。"
        case .invalidUpstreamResponse:
            "服务器返回了无法处理的媒体响应。"
        case let .unexpectedContent(content):
            "媒体请求收到了\(content.rawValue)。请检查服务器或反向代理。"
        case let .playlist(reason):
            "无法读取播放列表。\(reason.rawValue)。"
        case .bufferLimit:
            "播放器未能及时读取媒体缓冲。"
        }
    }
}
