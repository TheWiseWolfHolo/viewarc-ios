import Foundation

/// 用户手动保留的对白副本。文件名只使用账号和片源的摘要，检索不访问媒体服务器。
actor DialogueLibrary {
    static let shared = DialogueLibrary()

    struct Line: Codable, Sendable {
        let time: Double
        let text: String
    }

    struct Record: Codable, Sendable {
        let key: String
        let itemID: String?
        let title: String
        let lines: [Line]
    }

    struct Hit: Identifiable, Sendable {
        let key: String
        let itemID: String?
        let title: String
        let index: Int
        let line: Line
        var id: String { key + "/" + String(index) }
    }

    struct Results: Sendable {
        var hits: [Hit] = []
        var limited = false
        var unreadable = false
    }

    private let manager = FileManager.default
    private let maxSize = 8 * 1024 * 1024

    private func directory(_ account: String?) throws -> URL {
        let root = try manager.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        return root.appendingPathComponent("Dialogue", isDirectory: true)
            .appendingPathComponent(ThumbnailCacheKey.digest([account ?? "local"]), isDirectory: true)
    }

    private func file(_ key: String, account: String?) throws -> URL {
        guard ThumbnailCacheKey.isDigest(key) else { throw CocoaError(.fileWriteInvalidFileName) }
        return try directory(account).appendingPathComponent(key).appendingPathExtension("json")
    }

    func save(_ record: Record, account: String?) throws {
        guard !record.lines.isEmpty, (account == nil) == (record.itemID == nil) else { throw CocoaError(.fileWriteUnknown) }
        let url = try file(record.key, account: account)
        var folder = url.deletingLastPathComponent()
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        let data = try JSONEncoder().encode(record)
        guard data.count <= maxSize else { throw CocoaError(.fileReadTooLarge) }
        try Task.checkCancellation()
        try data.write(to: url, options: [.atomic, .completeFileProtection])
    }

    func search(_ term: String, account: String?) throws -> Results {
        let folder = try directory(account)
        var result = Results()
        guard manager.fileExists(atPath: folder.path) else { return result }
        let files = try manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey, .isSymbolicLinkKey])
        for url in files where url.pathExtension == "json" {
            try Task.checkCancellation()
            do {
                let values = try url.resourceValues(forKeys: [.fileSizeKey, .isSymbolicLinkKey])
                guard values.isSymbolicLink == false, let size = values.fileSize, size <= maxSize else {
                    result.unreadable = true
                    continue
                }
                let record = try JSONDecoder().decode(Record.self, from: Data(contentsOf: url))
                guard record.key == url.deletingPathExtension().lastPathComponent, ThumbnailCacheKey.isDigest(record.key),
                      (account == nil) == (record.itemID == nil) else { result.unreadable = true; continue }
                for (index, line) in record.lines.enumerated() {
                    if index.isMultiple(of: 128) { try Task.checkCancellation() }
                    guard term.isEmpty || line.text.localizedCaseInsensitiveContains(term) else { continue }
                    if !term.isEmpty && result.hits.count >= 100 { result.limited = true; return result }
                    result.hits.append(.init(key: record.key, itemID: record.itemID, title: record.title, index: index, line: line))
                    if term.isEmpty { break }
                }
            } catch is CancellationError { throw CancellationError() }
            catch { result.unreadable = true }
        }
        result.hits.sort { a, b in
            if a.key == b.key { return a.index < b.index }
            let order = a.title.localizedStandardCompare(b.title)
            return order == .orderedSame ? a.key < b.key : order == .orderedAscending
        }
        return result
    }

    func remove(_ key: String, account: String?) throws {
        try manager.removeItem(at: file(key, account: account))
    }

    func forget(account: String) throws {
        let folder = try directory(account)
        if manager.fileExists(atPath: folder.path) { try manager.removeItem(at: folder) }
    }
}
