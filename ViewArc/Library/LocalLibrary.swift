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
    }

    private nonisolated static let key = "local.bookmarks.v1"
    private nonisolated static let extensions: Set<String> = [
        "mp4", "m4v", "mov", "mkv", "webm", "avi", "ts", "m2ts", "mts", "flv", "wmv", "mpg", "mpeg", "3gp",
    ]

    private(set) var sources: [Source] = []
    private(set) var loaded = false
    var issue: String?
    @ObservationIgnored private let thumbnails = NSCache<NSString, UIImage>()

    var isEmpty: Bool { sources.allSatisfy { $0.videos.isEmpty && !$0.isFolder } }

    func reload() async {
        let bookmarks = Self.bookmarks()
        sources = await Task.detached(priority: .userInitiated) { Self.scan(bookmarks) }.value
        loaded = true
    }

    /// 记住选中的文件或文件夹。只存访问书签，不复制内容。
    func add(_ urls: [URL]) async {
        var bookmarks = Self.bookmarks()
        var known = Set(bookmarks.compactMap { Self.resolve($0)?.resolvingSymlinksInPath().path })
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard known.insert(url.resolvingSymlinksInPath().path).inserted else { continue }
            do {
                bookmarks.append(Bookmark(id: "bookmark/\(UUID().uuidString)", data: try url.bookmarkData()))
            } catch {
                issue = "无法记住所选内容，请重新选择。"
            }
        }
        Self.save(bookmarks)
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
            do { try FileManager.default.removeItem(at: video.url) }
            catch { issue = "无法删除这个文件。"; return }
        } else {
            Self.save(Self.bookmarks().filter { $0.id != video.id })
        }
        LocalPlaybackLoader.forget(video.id)
        await reload()
    }

    func removeFolder(_ id: String) async {
        for video in sources.first(where: { $0.id == id })?.videos ?? [] { LocalPlaybackLoader.forget(video.id) }
        Self.save(Self.bookmarks().filter { $0.id != id })
        await reload()
    }

    /// 取得读取权限。播放结束后调用 `release`。
    func access(_ video: LocalVideo) -> (url: URL, release: () -> Void) {
        let parts = video.id.split(separator: "/")
        guard parts.first == "bookmark", parts.count >= 2 else { return (video.url, {}) }
        let id = "bookmark/\(parts[1])"
        guard let bookmark = Self.bookmarks().first(where: { $0.id == id }), let root = Self.resolve(bookmark) else {
            return (video.url, {})
        }
        let scoped = root.startAccessingSecurityScopedResource()
        let url = parts.count == 2 ? root : root.appendingPathComponent(parts.dropFirst(2).joined(separator: "/"))
        return (url, { if scoped { root.stopAccessingSecurityScopedResource() } })
    }

    /// 只给系统能直接解码的容器生成缩略图。
    func thumbnail(for video: LocalVideo) async -> UIImage? {
        guard ["mp4", "m4v", "mov"].contains(video.url.pathExtension.lowercased()) else { return nil }
        let key = "\(video.id)|\(video.bytes)" as NSString
        if let cached = thumbnails.object(forKey: key) { return cached }
        let access = access(video)
        defer { access.release() }
        // 和播放时一样，不跟随文件里指向别处的引用轨道。
        let asset = AVURLAsset(url: access.url, options: [
            AVURLAssetReferenceRestrictionsKey: NSNumber(value: AVAssetReferenceRestrictions.forbidAll.rawValue),
        ])
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 384, height: 384)
        guard let frame = try? await generator.image(at: CMTime(seconds: 8, preferredTimescale: 600)) else { return nil }
        let image = UIImage(cgImage: frame.image)
        thumbnails.setObject(image, forKey: key)
        return image
    }

    private nonisolated static var documents: URL? {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
    }

    private nonisolated static func bookmarks() -> [Bookmark] {
        guard let data = UserDefaults.standard.data(forKey: key) else { return [] }
        return (try? JSONDecoder().decode([Bookmark].self, from: data)) ?? []
    }

    private nonisolated static func save(_ bookmarks: [Bookmark]) {
        guard let data = try? JSONEncoder().encode(bookmarks) else { return }
        UserDefaults.standard.set(data, forKey: key)
    }

    private nonisolated static func resolve(_ bookmark: Bookmark) -> URL? {
        var stale = false
        return try? URL(resolvingBookmarkData: bookmark.data, bookmarkDataIsStale: &stale)
    }

    private nonisolated static func scan(_ bookmarks: [Bookmark]) -> [Source] {
        var result: [Source] = []
        if let documents {
            result.append(Source(id: "documents", title: "ViewArc 文件夹", isFolder: false,
                                 videos: videos(in: documents, prefix: "file")))
        }
        var files: [LocalVideo] = []
        for bookmark in bookmarks {
            guard let url = resolve(bookmark) else { continue }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            if (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
                result.append(Source(id: bookmark.id, title: url.lastPathComponent, isFolder: true,
                                     videos: videos(in: url, prefix: bookmark.id)))
            } else if let video = video(at: url, id: bookmark.id) {
                files.append(video)
            }
        }
        if !files.isEmpty {
            result.append(Source(id: "files", title: "添加的文件", isFolder: false, videos: sorted(files)))
        }
        return result
    }

    private nonisolated static func videos(in folder: URL, prefix: String) -> [LocalVideo] {
        guard let walker = FileManager.default.enumerator(
            at: folder, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else { return [] }
        let root = folder.resolvingSymlinksInPath().path
        var result: [LocalVideo] = []
        for case let url as URL in walker {
            let path = url.resolvingSymlinksInPath().path
            guard path.hasPrefix(root + "/") else { continue }
            if let video = video(at: url, id: "\(prefix)/\(path.dropFirst(root.count + 1))") { result.append(video) }
        }
        return sorted(result)
    }

    private nonisolated static func video(at url: URL, id: String) -> LocalVideo? {
        guard extensions.contains(url.pathExtension.lowercased()),
              let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
              values.isRegularFile == true else { return nil }
        return LocalVideo(id: id, url: url, name: url.deletingPathExtension().lastPathComponent,
                          bytes: Int64(values.fileSize ?? 0), modifiedAt: values.contentModificationDate ?? .distantPast)
    }

    private nonisolated static func sorted(_ videos: [LocalVideo]) -> [LocalVideo] {
        videos.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}
