import CryptoKit
import Observation
import SwiftUI
import UIKit
import ViewArcCore

/// 应用内更新：查询本仓库的最新发布，下载 IPA，再交给用户的签名工具。
@MainActor @Observable
final class AppUpdater {
    static let repository = "TheWiseWolfHolo/viewarc-ios"
    static let automaticKey = "update.automatic"
    private static let ignoredKey = "update.ignoredTag"

    enum Check: Equatable { case idle, checking, current, failed(String) }
    enum Download: Equatable { case idle, running(Double), ready(URL), failed(String) }

    private(set) var check = Check.idle
    /// 比当前安装版本新的发布。
    private(set) var available: AppRelease?
    private(set) var download = Download.idle
    /// 显式打开更新详情时使用，自动检查只更新角标。
    var announcement: AppRelease?
    @ObservationIgnored private var downloadTask: Task<Void, Never>?
    /// 取消后马上重下时，丢掉上一次下载迟到的进度。
    @ObservationIgnored private var downloadAttempt = 0

    var installedText: String {
        "\(Self.info("CFBundleShortVersionString"))（\(Self.info("CFBundleVersion"))）"
    }

    func checkOnLaunch() async {
        guard UserDefaults.standard.object(forKey: Self.automaticKey) as? Bool ?? true else { return }
        await refresh()
        if available?.tag == UserDefaults.standard.string(forKey: Self.ignoredKey) { available = nil }
    }

    func refresh() async {
        guard check != .checking else { return }
        check = .checking
        do {
            let latest = try await Self.latestRelease()
            let installed = AppVersion(marketing: Self.info("CFBundleShortVersionString"),
                                       build: Self.info("CFBundleVersion"))
            if let latest, let installed, latest.version > installed {
                if available?.tag != latest.tag || available?.package != latest.package { cancelDownload() }
                available = latest
                check = .idle
            } else {
                available = nil
                check = .current
                // 已经装上新版本，或者没有可装的版本，旧安装包不再留着。
                cancelDownload()
                UpdatePackage.clear()
            }
        } catch is CancellationError {
            check = .idle
        } catch let issue as Issue {
            check = .failed(issue.message)
        } catch {
            check = .failed("无法连接 GitHub，请稍后重试。")
        }
    }

    func ignore(_ release: AppRelease) {
        UserDefaults.standard.set(release.tag, forKey: Self.ignoredKey)
        if available?.tag == release.tag { available = nil }
    }

    func startDownload(_ release: AppRelease) {
        guard downloadTask == nil, let package = release.verifiablePackage else { return }
        download = .running(0)
        downloadAttempt += 1
        let attempt = downloadAttempt
        downloadTask = Task {
            do {
                let file = try await UpdatePackage.fetch(package, tag: release.tag) { [weak self] fraction in
                    guard let self, attempt == self.downloadAttempt, case .running = self.download else { return }
                    self.download = .running(fraction)
                }
                try Task.checkCancellation()
                download = .ready(file)
            } catch {
                if Task.isCancelled { return }
                download = .failed((error as? Issue)?.message ?? "下载中断，请重试。")
            }
            downloadTask = nil
        }
    }

    func cancelDownload() {
        downloadAttempt += 1
        downloadTask?.cancel()
        downloadTask = nil
        download = .idle
    }

    struct Issue: Error { let message: String }

    private static func info(_ key: String) -> String {
        Bundle.main.object(forInfoDictionaryKey: key) as? String ?? ""
    }

    /// 读发布时附带的 `latest.json`（字段与 GitHub 发布接口一致）。
    /// 走下载链接，不占匿名 API 每个出口 IP 每小时 60 次的额度。
    private static func latestRelease() async throws -> AppRelease? {
        guard let url = URL(string: "https://github.com/\(repository)/releases/latest/download/latest.json") else { return nil }
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        let (data, response) = try await URLSession.shared.data(for: request)
        switch (response as? HTTPURLResponse)?.statusCode {
        case 200:
            guard let release = AppRelease(githubJSON: data, repository: repository) else {
                throw Issue(message: "发布信息格式无法识别。")
            }
            return release
        case 404:
            return nil
        default:
            throw Issue(message: "GitHub 返回了异常状态，请稍后重试。")
        }
    }
}

private enum UpdatePackage {
    private static func directory() throws -> URL {
        try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("Updates", isDirectory: true)
    }

    static func clear() {
        guard let folder = try? directory() else { return }
        try? FileManager.default.removeItem(at: folder)
    }

    /// 下载到缓存目录，按发布信息核对大小和 SHA-256。
    static func fetch(_ package: AppRelease.Package, tag: String,
                      progress: @escaping @MainActor @Sendable (Double) -> Void) async throws -> URL {
        let files = FileManager.default
        let folder = try directory()
        let destination = folder.appendingPathComponent("ViewArc-\(tag).ipa")
        if files.fileExists(atPath: destination.path), (try? verify(destination, matches: package)) != nil {
            return destination
        }
        try Task.checkCancellation()
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        // 每次下载单独暂存。取消、重下或校验失败只清理本次文件。
        let staging = folder.appendingPathComponent(UUID().uuidString).appendingPathExtension("partial")
        defer { try? files.removeItem(at: staging) }
        let holder = TaskHolder()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let task = URLSession.shared.downloadTask(with: package.url) { location, response, error in
                    holder.observation = nil
                    guard let location, (response as? HTTPURLResponse)?.statusCode == 200 else {
                        continuation.resume(throwing: error ?? AppUpdater.Issue(message: "下载失败，请重试。"))
                        return
                    }
                    // 已取消的下载不能再往目标路径写，否则会撞上紧接着的重新下载。
                    guard !holder.isCancelled else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    continuation.resume(with: Result { try FileManager.default.moveItem(at: location, to: staging) })
                }
                holder.observation = task.progress.observe(\.fractionCompleted) { value, _ in
                    let fraction = value.fractionCompleted
                    Task { @MainActor in progress(fraction) }
                }
                holder.start(task)
            }
        } onCancel: {
            holder.cancel()
        }

        try Task.checkCancellation()
        try verify(staging, matches: package)
        try await MainActor.run {
            try Task.checkCancellation()
            let files = FileManager.default
            if files.fileExists(atPath: destination.path) {
                _ = try files.replaceItemAt(destination, withItemAt: staging)
            } else {
                try files.moveItem(at: staging, to: destination)
            }
        }
        return destination
    }

    private static func verify(_ file: URL, matches package: AppRelease.Package) throws {
        let damaged = AppUpdater.Issue(message: "安装包校验未通过，请重新下载。")
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = SHA256()
        var bytes = 0
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            try Task.checkCancellation()
            hash.update(data: chunk)
            bytes += chunk.count
        }
        guard bytes == package.bytes, let expected = package.sha256,
              hash.finalize().map({ String(format: "%02x", $0) }).joined() == expected else { throw damaged }
    }

    private final class TaskHolder: @unchecked Sendable {
        private let lock = NSLock()
        private var task: URLSessionDownloadTask?
        private var cancelled = false
        var observation: NSKeyValueObservation?

        var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }

        func start(_ task: URLSessionDownloadTask) {
            lock.lock()
            self.task = task
            let cancelled = cancelled
            lock.unlock()
            task.resume()
            if cancelled { task.cancel() }
        }

        func cancel() {
            lock.lock()
            cancelled = true
            let task = task
            lock.unlock()
            task?.cancel()
        }
    }
}

struct UpdateSheet: View {
    let updater: AppUpdater
    let release: AppRelease

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var shared: SharedPackage?

    private struct SharedPackage: Identifiable {
        let id: URL
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("ViewArc \(release.versionText)").font(.title2.bold())
                        Text("当前版本 \(updater.installedText)")
                            .font(.footnote).foregroundStyle(ArcTheme.textSecondary)
                    }
                    if !release.notes.isEmpty {
                        Text(notes).font(.callout).textSelection(.enabled)
                    }
                }
                .monospacedDigit()
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 22)
                .padding(.vertical, 12)
            }
            .safeAreaInset(edge: .bottom, spacing: 0) { actions }
            .background(ArcPalette.background.ignoresSafeArea())
            .navigationTitle("发现新版本")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("稍后") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button("在浏览器打开发布页", systemImage: "safari") { openURL(release.page) }
                        Button("忽略这个版本", systemImage: "bell.slash") {
                            updater.ignore(release)
                            dismiss()
                        }
                    } label: {
                        Label("更多", systemImage: "ellipsis")
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .sheet(item: $shared) { package in ActivityView(items: [package.id]) }
        .onChange(of: updater.download) { _, state in
            if case .ready(let file) = state { shared = SharedPackage(id: file) }
        }
    }

    /// 只渲染行内语法，所以列表符号先换成圆点。
    private var notes: AttributedString {
        let text = release.notes.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.hasPrefix("- ") ? "• " + $0.dropFirst(2) : String($0) }
            .joined(separator: "\n")
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
    }

    @ViewBuilder private var actions: some View {
        VStack(spacing: 10) {
            if let package = release.verifiablePackage {
                switch updater.download {
                case .idle:
                    Button("下载更新（\(ByteCountFormatter.string(fromByteCount: Int64(package.bytes), countStyle: .file))）") {
                        updater.startDownload(release)
                    }
                    .buttonStyle(ArcPrimaryButtonStyle())
                case .running(let fraction):
                    ProgressView(value: fraction) {
                        Text("正在下载").font(.subheadline)
                    } currentValueLabel: {
                        Text(fraction.formatted(.percent.precision(.fractionLength(0)))).monospacedDigit()
                    }
                    Button("取消下载") { updater.cancelDownload() }.frame(minHeight: 44)
                case .ready(let file):
                    Button("发给签名工具") { shared = SharedPackage(id: file) }
                        .buttonStyle(ArcPrimaryButtonStyle())
                    Text("在分享菜单里选择签名工具，也可以先存到「文件」。")
                        .font(.footnote).foregroundStyle(ArcTheme.textSecondary)
                case .failed(let message):
                    Text(message).font(.footnote).foregroundStyle(ArcTheme.error)
                    Button("重新下载") { updater.startDownload(release) }
                        .buttonStyle(ArcPrimaryButtonStyle())
                }
            } else {
                Text("没有可校验的安装包，请查看发布页。").font(.footnote)
                Button("打开发布页") { openURL(release.page) }
                    .buttonStyle(ArcPrimaryButtonStyle())
            }
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 12)
        .background(ArcPalette.background)
    }
}

/// 设置页里的更新入口。
struct UpdateSettingsRows: View {
    let updater: AppUpdater

    @AppStorage(AppUpdater.automaticKey) private var automatic = true
    @State private var showing: AppRelease?

    var body: some View {
        Button {
            Task {
                await updater.refresh()
                showing = updater.available
            }
        } label: {
            HStack(spacing: 10) {
                ArcSettingRowIcon(symbol: "arrow.down.circle", tint: ArcTheme.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text("检查更新").foregroundStyle(ArcTheme.textPrimary)
                    if updater.available == nil, case .failed(let message) = updater.check {
                        Text(message).font(.footnote).foregroundStyle(ArcTheme.warning)
                            .multilineTextAlignment(.leading)
                    }
                }
                Spacer(minLength: 6)
                status
            }
        }
        .disabled(updater.check == .checking)
        .sheet(item: $showing) { UpdateSheet(updater: updater, release: $0) }
        Toggle("启动时检查更新", isOn: $automatic)
    }

    @ViewBuilder private var status: some View {
        if updater.check == .checking {
            ProgressView()
        } else if let release = updater.available {
            Text("可更新到 \(release.versionText)")
                .font(.subheadline.weight(.semibold)).foregroundStyle(ArcTheme.accent).monospacedDigit()
        } else if updater.check == .current {
            Text("已是最新").font(.subheadline).foregroundStyle(ArcTheme.textSecondary)
        }
    }
}

private struct ActivityView: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
