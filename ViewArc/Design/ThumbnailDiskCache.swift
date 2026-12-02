import CryptoKit
import Foundation
import ImageIO

struct ThumbnailCacheKey: Hashable, Sendable {
    let digest: String

    init(accountID: String, itemID: String, width: Int, artworkIdentity: String? = nil) {
        let fields = [accountID, itemID, String(width), artworkIdentity ?? ""]
        let bytes = Data(fields.map { "\($0.utf8.count):\($0)" }.joined().utf8)
        digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }
}

actor ThumbnailDiskCache {
    private struct Entry {
        let bytes: Int
        let written: Date
        var accessed: Date
    }

    private let directory: URL?
    private let byteLimit: Int
    private let maxAge: TimeInterval
    private let fileManager = FileManager.default
    private let entryByteLimit = 3 * 1024 * 1024
    private let entryLimit = 1_024
    private var entries: [String: Entry]?
    private var generation = 0
    private var diskEnabled = true

    init(directory: URL? = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
        .appendingPathComponent("ViewArc-Thumbnails", isDirectory: true),
         byteLimit: Int = 64 * 1024 * 1024, maxAge: TimeInterval = 14 * 24 * 60 * 60) {
        self.directory = directory
        self.byteLimit = byteLimit
        self.maxAge = maxAge
    }

    func image(for key: ThumbnailCacheKey, width: Int, generation: Int) -> CGImage? {
        guard self.generation == generation, prepare(), let entry = entries?[key.digest],
              let url = fileURL(key.digest) else { return nil }
        let now = Date()
        guard now.timeIntervalSince(entry.written) < maxAge,
              let file = entryInfo(at: url), file.bytes <= entryByteLimit,
              let data = try? Data(contentsOf: url), data.count == file.bytes,
              let image = downsample(data, width: width) else {
            discard(key.digest)
            return nil
        }
        entries?[key.digest]?.accessed = now
        return image
    }

    func decodeAndStore(_ data: Data, for key: ThumbnailCacheKey, width: Int, generation: Int) -> CGImage? {
        guard self.generation == generation, !Task.isCancelled, let image = downsample(data, width: width) else { return nil }
        guard data.count <= entryByteLimit, data.count <= byteLimit, prepare(), let url = fileURL(key.digest) else { return image }
        let now = Date()
        prune(now: now, reservedBytes: data.count, for: key.digest)
        let used = entries?.values.reduce(0) { $0 + $1.bytes } ?? 0
        let replacing = entries?[key.digest]?.bytes ?? 0
        let count = entries?.count ?? 0
        guard used - replacing <= byteLimit - data.count, replacing > 0 || count < entryLimit else { return image }
        do {
            try data.write(to: url, options: [.atomic, .completeFileProtection])
            entries?[key.digest] = Entry(bytes: data.count, written: now, accessed: now)
        } catch {
            // Disk caching is optional. A decoded network result is still usable.
        }
        return image
    }

    func clear(through generation: Int) -> Bool {
        guard generation >= self.generation else { return true }
        self.generation = generation
        entries = nil
        guard let directory else { return true }
        do {
            if fileManager.fileExists(atPath: directory.path) { try fileManager.removeItem(at: directory) }
            diskEnabled = true
            return true
        } catch {
            diskEnabled = false
            return false
        }
    }

    private func prepare() -> Bool {
        guard diskEnabled, let directory else { return false }
        if entries != nil, fileManager.fileExists(atPath: directory.path) { return true }
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true,
                                            attributes: [.protectionKey: FileProtectionType.complete])
            var cacheDirectory = directory
            var resourceValues = URLResourceValues()
            resourceValues.isExcludedFromBackup = true
            try cacheDirectory.setResourceValues(resourceValues)
            let candidates = try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(Self.entryInfoKeys),
                                                                 options: .skipsHiddenFiles)
            entries = [:]
            for url in candidates where url.pathExtension == "thumb" {
                let name = url.deletingPathExtension().lastPathComponent
                guard let entry = entryInfo(at: url) else { continue }
                entries?[name] = entry
            }
            prune(now: Date(), reservedBytes: 0, for: nil)
            return true
        } catch {
            entries = nil
            return false
        }
    }

    private static let entryInfoKeys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]

    private func entryInfo(at url: URL) -> Entry? {
        guard let values = try? url.resourceValues(forKeys: Self.entryInfoKeys), values.isRegularFile == true,
              values.isSymbolicLink != true, let size = values.fileSize, size > 0,
              let written = values.contentModificationDate else { return nil }
        return Entry(bytes: size, written: written, accessed: written)
    }

    private func fileURL(_ digest: String) -> URL? {
        directory?.appendingPathComponent(digest + ".thumb", isDirectory: false)
    }

    private func prune(now: Date, reservedBytes: Int, for target: String?) {
        guard let snapshot = entries else { return }
        for (name, entry) in snapshot where entry.bytes > entryByteLimit || now.timeIntervalSince(entry.written) >= maxAge {
            discard(name)
        }
        guard let current = entries else { return }
        var bytes = current.values.reduce(0) { $0 + $1.bytes } - (target.flatMap { current[$0]?.bytes } ?? 0)
        var count = current.count + (target.flatMap { current[$0] } == nil && target != nil ? 1 : 0)
        let budget = byteLimit - reservedBytes
        if bytes <= budget && count <= entryLimit { return }
        for (name, entry) in current.sorted(by: { $0.value.accessed < $1.value.accessed }) where name != target {
            if discard(name) {
                bytes -= entry.bytes
                count -= 1
            }
            if bytes <= budget && count <= entryLimit { break }
        }
    }

    @discardableResult
    private func discard(_ digest: String) -> Bool {
        guard let url = fileURL(digest) else { return false }
        do {
            if fileManager.fileExists(atPath: url.path) { try fileManager.removeItem(at: url) }
            entries?.removeValue(forKey: digest)
            return true
        } catch {
            return false
        }
    }

    private func downsample(_ data: Data, width: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: width,
        ] as CFDictionary)
    }
}
