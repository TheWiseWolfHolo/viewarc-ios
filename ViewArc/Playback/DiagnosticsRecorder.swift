import Foundation
import MetricKit
import UIKit

/// 事件随播放器会话保存，手动导出旧报告时也不会拼入另一次播放的记录。
struct PlaybackTrace {
    enum Event: String {
        case preparing = "开始准备片源"
        case opening = "播放输入就绪"
        case relayReady = "本机转发就绪"
        case engineChanged = "切换播放引擎"
        case buffering = "开始缓冲"
        case resumed = "结束缓冲"
        case seekFailed = "跳转未完成"
        case nativeLayerReady = "系统图层就绪"
        case engineOpened = "播放器打开"
        case framePresented = "首帧呈现"
        case seekSubmitted = "请求跳转"
        case seekCompleted = "跳转完成"
        case seekTimedOut = "跳转超时"
        case audioDisconnected = "音频设备断开"
        case audioServicesReset = "系统音频服务重置"
        case background = "进入后台"
        case foreground = "回到前台"
        case memoryWarning = "系统内存提醒"
        case playbackFailed = "播放出错"
    }
    private var timeline: [(TimeInterval, Event)] = []

    init(started: TimeInterval? = nil) {
        if let started { timeline.append((started, .preparing)) }
    }

    mutating func record(_ event: Event) {
        timeline.append((ProcessInfo.processInfo.systemUptime, event))
        if timeline.count > 64 { timeline.remove(at: 6) }
    }

    var summary: String {
        guard let base = timeline.first?.0 else { return "" }
        return timeline.map { time, event in
            String(format: "+%.3f s", time - base) + " · " + event.rawValue
        }.joined(separator: "\n")
    }
}

@MainActor
final class DiagnosticsRecorder: NSObject, MXMetricManagerSubscriber {
    static let shared = DiagnosticsRecorder()
    private let archive = Archive()
    private var crashReports = 0
    private var hangReports = 0

    private override init() {
        super.init()
        MXMetricManager.shared.add(self)
    }

    // This accepts the controller's fixed-label diagnostics, never URLs, raw mpv lines or server text.
    func save(_ playbackDiagnostic: String) async throws -> URL {
        let bundle = Bundle.main
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "未知"
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "未知"
        let revision = bundle.object(forInfoDictionaryKey: "ViewArcGitCommit") as? String ?? "未知"
        let device = UIDevice.current
        let content = "ViewArc \(version) (\(build)) · \(revision)\n\(device.model) · iOS \(device.systemVersion)\n系统报告 · 崩溃 \(crashReports) · 卡顿 \(hangReports)\n\n\(playbackDiagnostic)"
        return try await archive.store(content)
    }

    func savedReports() async throws -> [URL] { try await archive.savedReports() }

    nonisolated func didReceive(_ payloads: [MXDiagnosticPayload]) {
        let crashes = payloads.reduce(0) { $0 + ($1.crashDiagnostics?.count ?? 0) }
        let hangs = payloads.reduce(0) { $0 + ($1.hangDiagnostics?.count ?? 0) }
        Task { @MainActor [weak self] in
            self?.crashReports += crashes
            self?.hangReports += hangs
        }
    }

    private actor Archive {
        private func directory() throws -> URL {
            let directory = URL.documentsDirectory.appending(path: "Diagnostics", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var flaggedDirectory = directory
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try flaggedDirectory.setResourceValues(values)
            return flaggedDirectory
        }

        func store(_ content: String) throws -> URL {
            let url = try directory().appending(path: UUID().uuidString + ".txt")
            try Data(content.utf8).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            let existing = try savedReports()
            for expired in existing.dropFirst(10) { try FileManager.default.removeItem(at: expired) }
            return url
        }

        func savedReports() throws -> [URL] {
            let files = try FileManager.default.contentsOfDirectory(at: directory(),
                                                                    includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
                                                                    options: [.skipsHiddenFiles])
            return try files.compactMap { url -> (URL, Date)? in
                guard url.pathExtension == "txt", UUID(uuidString: url.deletingPathExtension().lastPathComponent) != nil else { return nil }
                let attributes = try url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey])
                guard attributes.isRegularFile == true, let date = attributes.contentModificationDate else { return nil }
                return (url, date)
            }.sorted { $0.1 > $1.1 }.map(\.0)
        }
    }
}
