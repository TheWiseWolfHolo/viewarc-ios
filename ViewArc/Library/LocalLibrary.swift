import AVFoundation
import Observation
import UIKit

/// 本机视频清单：应用文件夹里的文件，加上用户从「文件」添加、原地播放的文件和文件夹。
@MainActor @Observable
final class LocalLibrary {
    struct Source: Identifiable, Sendable {
        let id: String
        let title: String
        let isFolder: Bool
        let videos: [LocalVideo]
    }

    private struct Bookmark: Codable, Sendable {
        let id: String
        var data: Data
        var name: String?
    }

    private nonisolated static let key = "local.bookmarks.v1"
    private nonisolated static let extensions: Set<String> = [
        "mp4", "m4v", "mov", "mkv", "webm", "avi", "ts", "m2ts", "mts", "flv", "wmv", "mpg", "mpeg", "3gp",
    ]

    struct MissingSource: Identifiable, Sendable {
        let id: String
        let name: String?
    }

    private(set) var sources: [Source] = []
    private(set) var missing: [MissingSource] = []
    private struct Scan: Sendable {
        var sources: [Source] = []
        var missing: [MissingSource] = []
        var roots: [String: URL] = [:]
    }
    @ObservationIgnored private var scanTask: Task<Scan, Never>?
    @ObservationIgnored private var roots: [String: URL] = [:]
    @ObservationIgnored private var revision = UUID()
    private(set) var loaded = false
    var issue: String?
    @ObservationIgnored private let thumbnails: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.totalCostLimit = 24 * 1024 * 1024
        return cache
    }()

    var isEmpty: Bool { sources.allSatisfy { $0.videos.isEmpty && !$0.isFolder } }

    func reload() async {
        scanTask?.cancel()
        let id = UUID()
        revision = id
        let bookmarks = readBookmarks() ?? []
        let task = Task.detached(priority: .userInitiated) { Self.scan(bookmarks) }
        scanTask = task
        let result = await task.value
        guard id == revision else { return }
        scanTask = nil
        roots = result.roots
        sources = result.sources
        missing = result.missing
        loaded = true
    }

    private func readBookmarks() -> [Bookmark]? {
        guard let data = UserDefaults.standard.data(forKey: Self.key) else { return [] }
        do { return try JSONDecoder().decode([Bookmark].self, from: data) }
        catch {
            issue = "无法读取本机文件授权，原记录已保留。"
            return nil
        }
    }

    func reconnect(_ source: MissingSource, to url: URL) async {
        guard var all = readBookmarks(), let index = all.firstIndex(where: { $0.id == source.id }) else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        if let name = source.name, url.lastPathComponent != name {
            issue = "所选名称与原记录不同，请选择原来的文件或文件夹。"
            return
        }
        do {
            all[index].data = try url.bookmarkData()
            all[index].name = url.lastPathComponent
            try Self.save(all)
            await reload()
        } catch { issue = "无法重新取得访问权限，原记录已保留。" }
    }

    /// 记住选中的文件或文件夹。只存访问书签，不复制内容。
    func add(_ urls: [URL]) async {
        guard var bookmarks = readBookmarks() else { return }
        var known = Set(bookmarks.compactMap { Self.resolve($0)?.resolvingSymlinksInPath().path })
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard known.insert(url.resolvingSymlinksInPath().path).inserted else { continue }
            do {
                bookmarks.append(Bookmark(id: "bookmark/\(UUID().uuidString)", data: try url.bookmarkData(), name: url.lastPathComponent))
            } catch {
                issue = "无法记住所选内容，请重新选择。"
            }
        }
        do { try Self.save(bookmarks) }
        catch { issue = "无法保存文件授权。"; return }
        await reload()
    }

    /// 从「文件」或分享菜单打开的单个视频。
    func video(opening url: URL) async -> LocalVideo? {
        let path = url.resolvingSymlinksInPath().path
        let inside = Self.documents.map { path.hasPrefix($0.resolvingSymlinksInPath().path + "/") } ?? false
        if inside { await reload() } else { await add([url]) }
        return sources.lazy.flatMap(\.videos).first { $0.url.resolvingSymlinksInPath().path == path }
    }

    /// 应用文件夹里的文件可以删除；单独添加的文件只从列表移除。文件夹里的条目随文件夹一起管理。
    func canRemove(_ video: LocalVideo) -> Bool {
        video.id.hasPrefix("file/") || (video.id.hasPrefix("bookmark/") && video.id.split(separator: "/").count == 2)
    }

    func remove(_ video: LocalVideo) async {
        if video.id.hasPrefix("file/") {
            do {
                let current = try video.verified(at: video.url)
                try FileManager.default.removeItem(at: current.url)
                LocalPlaybackLoader.forget(current)
            } catch {
                issue = (error as? LocalPlaybackError)?.errorDescription ?? "无法删除这个文件。"
                return
            }
        } else {
            await removeFolder(video.id)
            return
        }
        await reload()
    }

    func removeFolder(_ id: String) async {
        guard let bookmarks = readBookmarks() else { return }
        do { try Self.save(bookmarks.filter { $0.id != id }) }
        catch { issue = "无法更新文件列表。"; return }
        await reload()
    }

    /// 取得读取权限。播放结束后调用 `release`。
    func access(_ video: LocalVideo) -> (url: URL, release: () -> Void)? {
        let parts = video.id.split(separator: "/")
        guard parts.first == "bookmark", parts.count >= 2 else { return (video.url, {}) }
        let id = "bookmark/\(parts[1])"
        guard let root = roots[id] else { return nil }
        let scoped = root.startAccessingSecurityScopedResource()
        let url = parts.count == 2 ? root : root.appendingPathComponent(parts.dropFirst(2).joined(separator: "/"))
        return (url, { if scoped { root.stopAccessingSecurityScopedResource() } })
    }

    /// 只给系统能直接解码的容器生成缩略图。
    func thumbnail(for video: LocalVideo) async -> UIImage? {
        guard ["mp4", "m4v", "mov"].contains(video.url.pathExtension.lowercased()) else { return nil }
        let key = video.fingerprint as NSString
        if let cached = thumbnails.object(forKey: key) { return cached }
        guard let access = access(video) else { return nil }
        defer { access.release() }
        // 和播放时一样，不跟随文件里指向别处的引用轨道。
        let asset = AVURLAsset(url: access.url, options: [
            AVURLAssetReferenceRestrictionsKey: NSNumber(value: AVAssetReferenceRestrictions.forbidAll.rawValue),
        ])
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 384, height: 384)
        guard let frame = try? await generator.image(at: CMTime(seconds: 8, preferredTimescale: 600)),
              !Task.isCancelled else { return nil }
        let image = UIImage(cgImage: frame.image)
        thumbnails.setObject(image, forKey: key, cost: frame.image.bytesPerRow * frame.image.height)
        return image
    }

    private nonisolated static var documents: URL? {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
    }

    private nonisolated static func save(_ bookmarks: [Bookmark]) throws {
        let data = try JSONEncoder().encode(bookmarks)
        UserDefaults.standard.set(data, forKey: key)
    }

    private nonisolated static func resolve(_ bookmark: Bookmark) -> URL? {
        var stale = false
        return try? URL(resolvingBookmarkData: bookmark.data, bookmarkDataIsStale: &stale)
    }

    private nonisolated static func scan(_ bookmarks: [Bookmark]) -> Scan {
        var scan = Scan()
        if let documents {
            scan.sources.append(Source(id: "documents", title: "ViewArc 文件夹", isFolder: false,
                                 videos: videos(in: documents, prefix: "file") ?? []))
        }
        var files: [LocalVideo] = []
        for bookmark in bookmarks {
            if Task.isCancelled { break }
            let unavailable = MissingSource(id: bookmark.id, name: bookmark.name)
            guard let url = resolve(bookmark) else { scan.missing.append(unavailable); continue }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard let info = try? url.resourceValues(forKeys: [.isDirectoryKey, .isReadableKey]), info.isReadable != false else {
                scan.missing.append(unavailable)
                continue
            }
            scan.roots[bookmark.id] = url
            if info.isDirectory == true {
                guard let children = videos(in: url, prefix: bookmark.id) else { scan.missing.append(unavailable); continue }
                scan.sources.append(Source(id: bookmark.id, title: url.lastPathComponent, isFolder: true, videos: children))
            } else if let video = video(at: url, id: bookmark.id) {
                files.append(video)
            } else { scan.missing.append(unavailable) }
        }
        if !files.isEmpty {
            scan.sources.append(Source(id: "files", title: "添加的文件", isFolder: false, videos: sorted(files)))
        }
        return scan
    }

    private nonisolated static func videos(in folder: URL, prefix: String) -> [LocalVideo]? {
        guard let walker = FileManager.default.enumerator(
            at: folder, includingPropertiesForKeys: Array(LocalVideo.metadata),
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else { return nil }
        let root = folder.resolvingSymlinksInPath().path
        var result: [LocalVideo] = []
        for case let url as URL in walker {
            if Task.isCancelled { break }
            let path = url.resolvingSymlinksInPath().path
            guard path.hasPrefix(root + "/") else { continue }
            if let video = video(at: url, id: "\(prefix)/\(path.dropFirst(root.count + 1))") { result.append(video) }
        }
        return sorted(result)
    }

    private nonisolated static func video(at url: URL, id: String) -> LocalVideo? {
        guard extensions.contains(url.pathExtension.lowercased()) else { return nil }
        return LocalVideo(url: url, id: id)
    }

    private nonisolated static func sorted(_ videos: [LocalVideo]) -> [LocalVideo] {
        videos.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}
