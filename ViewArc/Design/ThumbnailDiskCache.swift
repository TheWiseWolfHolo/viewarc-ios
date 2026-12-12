import CryptoKit
import Foundation

struct ThumbnailCacheKey: Hashable, Sendable {
    let accountDigest: String
    let digest: String

    init(accountDigest: String, digest: String) {
        self.accountDigest = accountDigest
        self.digest = digest
    }

    init(accountID: String, itemID: String, width: Int, artworkIdentity: String? = nil) {
        accountDigest = Self.digest([accountID])
        digest = Self.digest([itemID, String(width), artworkIdentity ?? ""])
    }

    static func digest(_ parts: [String]) -> String {
        let bytes = Data(parts.map { "\($0.utf8.count):\($0)" }.joined().utf8)
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    static func isDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

actor ThumbnailDiskCache {
    private struct Entry {
        let bytes: Int
        let written: Date
        var accessed: Date
        var persistedAccess: Date
    }

    static let defaultByteLimit = 256 * 1_024 * 1_024
    private static let entryByteLimit = 5 * 1_024 * 1_024
    private static let entryLimit = 8_192
    private static let maxAge: TimeInterval = 14 * 24 * 60 * 60
    private static let touchInterval: TimeInterval = 5 * 60
    private static let infoKeys: Set<URLResourceKey> = [
        .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .creationDateKey, .contentModificationDateKey,
    ]

    private let directory: URL?
    private let fileManager = FileManager.default
    private var byteLimit: Int
    private var entries: [ThumbnailCacheKey: Entry]?
    /// Records of files read before the full index exists, so a later read still notices an altered file.
    private var coldEntries: [ThumbnailCacheKey: Entry] = [:]
    private var bytes = 0
    private var clearedThrough = 0
    private var accountClearedThrough: [String: Int] = [:]
    private var disabledAccounts: Set<String> = []
    private var createdDirectories: Set<String> = []
    private var enabled = true

    init(directory: URL? = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
        .appendingPathComponent("ViewArc-Thumbnails", isDirectory: true),
         byteLimit: Int = ThumbnailDiskCache.defaultByteLimit) {
        self.directory = directory
        self.byteLimit = byteLimit
    }

    func data(for key: ThumbnailCacheKey, generation: Int) -> Data? {
        guard permits(key, generation: generation), let file = fileURL(key) else { return nil }
        // A cold hit needs only this file. Build the full index when counting or making room for writes.
        let record: Entry?
        if let entries {
            record = entries[key]
        } else if let known = coldEntries[key] {
            record = known
        } else {
            guard let folder = accountURL(key.accountDigest),
                  let values = try? folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  values.isDirectory == true, values.isSymbolicLink != true else { return nil }
            record = entryInfo(at: file)
        }
        guard var entry = record else { return nil }
        let now = Date()
        guard now.timeIntervalSince(entry.written) < Self.maxAge,
              let data = try? Data(contentsOf: file), data.count == entry.bytes else {
            _ = discard(key)
            return nil
        }
        entry.accessed = now
        if now.timeIntervalSince(entry.persistedAccess) >= Self.touchInterval,
           (try? fileManager.setAttributes([.modificationDate: now], ofItemAtPath: file.path)) != nil {
            entry.persistedAccess = now
        }
        if entries == nil { coldEntries[key] = entry } else { entries?[key] = entry }
        return data
    }

    func store(_ data: Data, for key: ThumbnailCacheKey, generation: Int) {
        guard !Task.isCancelled, permits(key, generation: generation), !data.isEmpty,
              data.count <= min(Self.entryByteLimit, byteLimit),
              prepare(), let folder = accountURL(key.accountDigest), let file = fileURL(key) else { return }
        prune(reserving: data.count, replacing: key)
        let oldBytes = entries?[key]?.bytes ?? 0
        let addsEntry = oldBytes == 0
        guard bytes - oldBytes + data.count <= byteLimit,
              !addsEntry || (entries?.count ?? 0) < Self.entryLimit else { return }
        do {
            if !createdDirectories.contains(key.accountDigest) {
                try fileManager.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
                createdDirectories.insert(key.accountDigest)
            }
            try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            let now = Date()
            entries?[key] = Entry(bytes: data.count, written: now, accessed: now, persistedAccess: now)
            bytes += data.count - oldBytes
        } catch {
            // The caller can still use the decoded network image.
        }
    }

    func remove(_ key: ThumbnailCacheKey, generation: Int) {
        if permits(key, generation: generation) { _ = discard(key) }
    }

    func totalBytes() -> Int {
        _ = prepare()
        return bytes
    }

    func setByteLimit(_ limit: Int) {
        byteLimit = limit
        if prepare() { prune() }
    }

    func clear(for accountDigest: String?, through generation: Int) -> Bool {
        if let accountDigest {
            guard generation >= max(clearedThrough, accountClearedThrough[accountDigest] ?? 0) else { return true }
            accountClearedThrough[accountDigest] = generation
        } else {
            guard generation >= clearedThrough else { return true }
            clearedThrough = generation
            accountClearedThrough.removeAll()
        }
        let target = accountDigest.flatMap(accountURL) ?? directory
        guard let target else { return true }
        do {
            if fileManager.fileExists(atPath: target.path) { try fileManager.removeItem(at: target) }
            if let accountDigest {
                disabledAccounts.remove(accountDigest)
                createdDirectories.remove(accountDigest)
                coldEntries = coldEntries.filter { $0.key.accountDigest != accountDigest }
                if let keys = entries?.keys.filter({ $0.accountDigest == accountDigest }) {
                    for key in keys { bytes -= entries?.removeValue(forKey: key)?.bytes ?? 0 }
                }
            } else {
                entries = nil
                coldEntries.removeAll()
                bytes = 0
                disabledAccounts.removeAll()
                createdDirectories.removeAll()
                enabled = true
            }
            return true
        } catch {
            if let accountDigest { disabledAccounts.insert(accountDigest) } else { enabled = false }
            return false
        }
    }

    private func permits(_ key: ThumbnailCacheKey, generation: Int) -> Bool {
        enabled && !disabledAccounts.contains(key.accountDigest)
            && generation >= max(clearedThrough, accountClearedThrough[key.accountDigest] ?? 0)
    }

    private func prepare() -> Bool {
        guard enabled, let directory else { return false }
        if entries != nil { return true }
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true,
                                            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
            var cacheDirectory = directory
            var resources = URLResourceValues()
            resources.isExcludedFromBackup = true
            try cacheDirectory.setResourceValues(resources)
            let folders = try fileManager.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: .skipsHiddenFiles
            )
            var index: [ThumbnailCacheKey: Entry] = [:]
            for folder in folders {
                let account = folder.lastPathComponent
                if folder.pathExtension == "thumb" && ThumbnailCacheKey.isDigest(folder.deletingPathExtension().lastPathComponent) {
                    // V1 file names have no account scope. They cannot participate in per-account cleanup.
                    try? fileManager.removeItem(at: folder)
                    continue
                }
                guard ThumbnailCacheKey.isDigest(account),
                      let values = try? folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                      values.isDirectory == true, values.isSymbolicLink != true else { continue }
                let files = try fileManager.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(Self.infoKeys),
                                                                 options: .skipsHiddenFiles)
                for file in files where file.pathExtension == "thumb" {
                    let digest = file.deletingPathExtension().lastPathComponent
                    guard ThumbnailCacheKey.isDigest(digest), let entry = entryInfo(at: file) else { continue }
                    index[ThumbnailCacheKey(accountDigest: account, digest: digest)] = entry
                }
            }
            entries = index
            coldEntries.removeAll()
            bytes = index.values.reduce(0) { $0 + $1.bytes }
            let now = Date()
            for (key, entry) in index where now.timeIntervalSince(entry.written) >= Self.maxAge {
                _ = discard(key)
            }
            prune()
            return true
        } catch {
            return false
        }
    }

    private func entryInfo(at url: URL) -> Entry? {
        guard let values = try? url.resourceValues(forKeys: Self.infoKeys), values.isRegularFile == true,
              values.isSymbolicLink != true, let size = values.fileSize, (1...Self.entryByteLimit).contains(size),
              let accessed = values.contentModificationDate else { return nil }
        return Entry(bytes: size, written: values.creationDate ?? accessed, accessed: accessed, persistedAccess: accessed)
    }

    private func accountURL(_ accountDigest: String) -> URL? {
        directory?.appendingPathComponent(accountDigest, isDirectory: true)
    }

    private func fileURL(_ key: ThumbnailCacheKey) -> URL? {
        accountURL(key.accountDigest)?.appendingPathComponent(key.digest + ".thumb", isDirectory: false)
    }

    private func prune(reserving size: Int = 0, replacing key: ThumbnailCacheKey? = nil) {
        guard let entries else { return }
        let previous = key.flatMap { entries[$0]?.bytes }
        var futureBytes = bytes - (previous ?? 0) + size
        var futureCount = entries.count + (key != nil && previous == nil ? 1 : 0)
        guard futureBytes > byteLimit || futureCount > Self.entryLimit else { return }
        // 接近上限时一次多留少量空间，避免每写一张图都对完整目录排序。
        let batch = key != nil && entries.count >= 512
        let targetBytes = batch && futureBytes > byteLimit ? max(size, byteLimit - byteLimit / 32) : byteLimit
        let targetCount = batch && futureCount > Self.entryLimit ? Self.entryLimit - 128 : Self.entryLimit
        for (candidate, entry) in entries.sorted(by: { $0.value.accessed < $1.value.accessed }) where candidate != key {
            if discard(candidate) {
                futureBytes -= entry.bytes
                futureCount -= 1
            }
            if futureBytes <= targetBytes && futureCount <= targetCount { break }
        }
    }

    @discardableResult
    private func discard(_ key: ThumbnailCacheKey) -> Bool {
        guard let file = fileURL(key) else { return false }
        do {
            if fileManager.fileExists(atPath: file.path) { try fileManager.removeItem(at: file) }
            bytes -= entries?.removeValue(forKey: key)?.bytes ?? 0
            coldEntries.removeValue(forKey: key)
            return true
        } catch {
            return false
        }
    }
}
