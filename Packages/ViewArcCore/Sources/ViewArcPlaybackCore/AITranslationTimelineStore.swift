import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif

public struct AITranslationTimelineKey: Codable, Hashable, Sendable {
    public let serverID: String
    public let itemID: String
    public let mediaSourceID: String
    public let audioStreamIndex: Int
    public let targetLanguage: String
    // 音轨编号从零开始，-1 代表未指定音轨。外挂文本沿用字幕原始时间。
    public static let sidecarTrack = -2

    public init(serverID: String, itemID: String, mediaSourceID: String, audioStreamIndex: Int, targetLanguage: String) {
        self.serverID = serverID
        self.itemID = itemID
        self.mediaSourceID = mediaSourceID
        self.audioStreamIndex = audioStreamIndex
        self.targetLanguage = targetLanguage.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    var diskIdentifier: String {
        let values = [serverID, itemID, mediaSourceID, String(audioStreamIndex), targetLanguage]
        let grouped = values.map { "\($0.utf8.count):\($0)" }.joined()
        return Self.diskIdentifier(grouped)
    }

    static func diskIdentifier(_ value: String) -> String {
        let bytes = Data(value.utf8)
        #if canImport(CryptoKit)
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        #else
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in bytes {
            hash ^= UInt64(byte)
            hash = hash &* 1_099_511_628_211
        }
        return String(hash, radix: 16)
        #endif
    }
}

struct AITranslationTimeRange: Codable, Equatable, Sendable {
    let start: Double
    let end: Double

    var isValid: Bool { start.isFinite && end.isFinite && start >= 0 && end > start }

    static func merge(_ ranges: [AITranslationTimeRange]) -> [AITranslationTimeRange] {
        var merged: [AITranslationTimeRange] = []
        for next in ranges.filter(\.isValid).sorted(by: { $0.start < $1.start }) {
            if let previous = merged.last, next.start <= previous.end + 0.00025 {
                merged[merged.count - 1] = AITranslationTimeRange(start: previous.start, end: max(previous.end, next.end))
            } else {
                merged.append(next)
            }
        }
        return merged
    }
}

public struct AITranslationTimelineSnapshot: Codable, Sendable {
    public let cues: [AITranslationCue]
    let coverage: [AITranslationTimeRange]
    var revision: UInt64 = 0

    private enum CodingKeys: String, CodingKey { case cues, coverage }

    static let empty = AITranslationTimelineSnapshot(cues: [], coverage: [])

    // coverage 已按开始时间排序、合并重叠区间。长片查缺口时直接跳到第一个可能相交的区间。
    private func firstEndingAfter(_ time: Double) -> Int {
        var lower = 0, upper = coverage.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if coverage[middle].end <= time { lower = middle + 1 }
            else { upper = middle }
        }
        return lower
    }

    func uncovered(_ requested: AITranslationTimeRange) -> [AITranslationTimeRange] {
        guard requested.isValid else { return [] }
        var output: [AITranslationTimeRange] = []
        var nextStart = requested.start
        for cached in coverage[firstEndingAfter(requested.start)...] {
            if cached.end <= nextStart { continue }
            if cached.start >= requested.end { break }
            if cached.start > nextStart + 0.00025 {
                output.append(AITranslationTimeRange(start: nextStart, end: min(cached.start, requested.end)))
            }
            nextStart = max(nextStart, cached.end)
            if nextStart >= requested.end - 0.00025 { break }
        }
        if requested.end > nextStart + 0.00025 {
            output.append(AITranslationTimeRange(start: nextStart, end: requested.end))
        }
        return output
    }

    func contains(at time: Double) -> Bool {
        let index = firstEndingAfter(time)
        return index < coverage.count && coverage[index].start <= time
    }

    func adding(_ cues: [AITranslationCue], coverage newRanges: [AITranslationTimeRange]) -> Self {
        let output: [AITranslationCue]
        if cues.isEmpty { output = self.cues }
        else if let last = self.cues.last, cues.allSatisfy({ $0.startTime >= last.endTime }) {
            output = self.cues + SubtitleCuePolisher.normalize(cues)
        } else { output = SubtitleCuePolisher.normalize(self.cues + cues) }
        var ranges = coverage
        if newRanges.count == 1, let next = newRanges.first, next.isValid,
           let last = ranges.last, next.start >= last.start {
            if next.start <= last.end + 0.00025 {
                ranges[ranges.count - 1] = AITranslationTimeRange(start: last.start, end: max(last.end, next.end))
            } else { ranges.append(next) }
        } else { ranges = AITranslationTimeRange.merge(coverage + newRanges) }
        return Self(cues: output, coverage: ranges, revision: revision)
    }
}

public actor AITranslationTimelineStore {
    private struct FileRecord: Codable {
        let key: AITranslationTimelineKey
        let snapshot: AITranslationTimelineSnapshot
    }

    private struct PendingWrite {
        var appendCount = 0
        var timer: Task<Void, any Error>?
    }

    public enum Failure: LocalizedError, Sendable {
        case noSubtitles
        case invalidTimeline

        public var errorDescription: String? {
            switch self {
            case .noSubtitles: "当前音轨还没有可导出的翻译字幕。"
            case .invalidTimeline: "本地翻译字幕无法读取。"
            }
        }
    }

    private let directory: URL
    private let fileManager = FileManager.default
    private let maxFileSize = 16 * 1024 * 1024
    private var snapshots: [AITranslationTimelineKey: AITranslationTimelineSnapshot] = [:]
    private var recency: [AITranslationTimelineKey] = []
    private var pendingWrites: [AITranslationTimelineKey: PendingWrite] = [:]
    private var revision: UInt64 = 0

    public init(directory: URL) { self.directory = directory }

    public func load(for key: AITranslationTimelineKey) throws -> AITranslationTimelineSnapshot {
        if let cached = snapshots[key] {
            touch(key)
            return cached
        }
        let file = subtitleFile(for: key)
        let data: Data
        do {
            let attributes = try file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
            guard attributes.isRegularFile == true, attributes.isSymbolicLink != true,
                  let size = attributes.fileSize, size <= maxFileSize else { throw Failure.invalidTimeline }
            data = try Data(contentsOf: file)
        } catch where Self.isMissing(error) {
            var snapshot = AITranslationTimelineSnapshot.empty
            snapshot.revision = revision
            remember(snapshot, for: key)
            return snapshot
        }
        guard data.count <= maxFileSize else { throw Failure.invalidTimeline }
        let record = try JSONDecoder().decode(FileRecord.self, from: data)
        guard record.key == key else {
            throw Failure.invalidTimeline
        }
        let cues: [AITranslationCue]
        if key.audioStreamIndex == AITranslationTimelineKey.sidecarTrack {
            cues = record.snapshot.cues.filter { $0.hasValidTime && !$0.translated.isEmpty }.sorted { $0.startTime < $1.startTime }
        } else { cues = SubtitleCuePolisher.normalize(record.snapshot.cues) }
        let snapshot = AITranslationTimelineSnapshot(cues: cues, coverage: AITranslationTimeRange.merge(record.snapshot.coverage),
                                                     revision: revision)
        remember(snapshot, for: key)
        return snapshot
    }

    public func appendSubtitle(_ cue: AITranslationCue, for key: AITranslationTimelineKey) throws -> AITranslationTimelineSnapshot {
        guard key.audioStreamIndex == AITranslationTimelineKey.sidecarTrack, cue.hasValidTime,
              !cue.translated.isEmpty else { throw Failure.invalidTimeline }
        let current = try load(for: key)
        var lines = current.cues
        if let last = lines.last, last.startTime >= cue.startTime {
            guard let index = lines.firstIndex(where: { $0.startTime >= cue.startTime }),
                  lines[index].startTime != cue.startTime else { return current }
            lines.insert(cue, at: index)
        } else { lines.append(cue) }
        return try stage(.init(cues: lines, coverage: []), count: 1, for: key)
    }

    public func correct(_ cue: AITranslationCue, translation: String, for key: AITranslationTimelineKey) throws -> AITranslationTimelineSnapshot {
        let previous = try load(for: key)
        var cues = previous.cues
        guard !translation.isEmpty, translation.utf8.count <= 8192, let index = cues.firstIndex(of: cue) else {
            throw Failure.invalidTimeline
        }
        cues[index] = AITranslationCue(startTime: cue.startTime, endTime: cue.endTime, source: cue.source, translated: translation)
        try replace(.init(cues: cues, coverage: previous.coverage), for: key)
        return try load(for: key)
    }

    func append(_ cues: [AITranslationCue], coverage: [AITranslationTimeRange],
                for key: AITranslationTimelineKey) throws -> AITranslationTimelineSnapshot {
        let current = try load(for: key)
        return try stage(current.adding(cues, coverage: coverage), count: max(1, cues.count), for: key)
    }

    private func stage(_ snapshot: AITranslationTimelineSnapshot, count: Int,
                       for key: AITranslationTimelineKey) throws -> AITranslationTimelineSnapshot {
        var next = snapshot
        next.revision = revision &+ 1
        let appendCount = (pendingWrites[key]?.appendCount ?? 0) + count
        pendingWrites[key, default: PendingWrite()].appendCount = appendCount
        revision = next.revision
        remember(next, for: key)
        if appendCount >= 25 {
            try flushPending(for: key)
        } else if pendingWrites[key]?.timer == nil {
            pendingWrites[key]?.timer = Task<Void, any Error> { [weak self] in
                try await Task.sleep(for: .seconds(15))
                guard let self else { return }
                try await self.flushAfterDelay(for: key)
            }
        }
        return next
    }

    public func flush(for key: AITranslationTimelineKey? = nil) async throws {
        if let key {
            try flushPending(for: key)
        } else {
            var firstFailure: (any Error)?
            for key in Array(pendingWrites.keys) {
                do { try flushPending(for: key) }
                catch { if firstFailure == nil { firstFailure = error } }
            }
            if let firstFailure { throw firstFailure }
        }
    }

    public func replace(_ snapshot: AITranslationTimelineSnapshot, for key: AITranslationTimelineKey) throws {
        var next = snapshot.adding([], coverage: [])
        next.revision = revision &+ 1
        try save(next, for: key)
        revision = next.revision
        remember(next, for: key)
    }

    public func delete(for key: AITranslationTimelineKey) throws {
        let file = subtitleFile(for: key)
        do {
            let attributes = try file.resourceValues(forKeys: [.isRegularFileKey])
            guard attributes.isRegularFile == true else { throw Failure.invalidTimeline }
            try fileManager.removeItem(at: file)
        } catch where Self.isMissing(error) || (error as? CocoaError)?.code == .fileNoSuchFile {}
        pendingWrites.removeValue(forKey: key)?.timer?.cancel()
        snapshots.removeValue(forKey: key)
        recency.removeAll { $0 == key }
        revision &+= 1
    }

    public func cacheSize() throws -> Int64 {
        guard fileManager.fileExists(atPath: directory.path) else { return 0 }
        let values: Set<URLResourceKey> = [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]
        let files = try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(values),
                                                       options: .skipsHiddenFiles)
        var bytes: Int64 = 0
        for file in files where Self.isManaged(file) {
            let attributes = try file.resourceValues(forKeys: values)
            if attributes.isRegularFile == true, attributes.isSymbolicLink != true {
                bytes += Int64(attributes.fileSize ?? 0)
            }
        }
        return bytes
    }

    public func clear() throws {
        for pending in pendingWrites.values { pending.timer?.cancel() }
        pendingWrites.removeAll()
        snapshots.removeAll()
        recency.removeAll()
        revision &+= 1
        if fileManager.fileExists(atPath: exportDirectory.path) { try fileManager.removeItem(at: exportDirectory) }
        guard fileManager.fileExists(atPath: directory.path) else { return }
        let files = try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        for file in files where Self.isManaged(file) { try fileManager.removeItem(at: file) }
    }

    public func exportSRT(for key: AITranslationTimelineKey, bilingual: Bool = false,
                          timeScale: Double = 1, delay: Double = 0) throws -> URL {
        guard (0.9...1.1).contains(timeScale), (-10...10).contains(delay) else { throw Failure.invalidTimeline }
        let snapshot = try load(for: key)
        guard !snapshot.cues.isEmpty else { throw Failure.noSubtitles }
        try flushPending(for: key)
        var number = 0
        let text = snapshot.cues.compactMap { cue -> String? in
            let start = max(0, cue.startTime * timeScale + delay)
            let end = cue.endTime * timeScale + delay
            guard end > start else { return nil }
            number += 1
            return "\(number)\n\(Self.srtTime(start)) --> \(Self.srtTime(end))\n\(cue.displayText(bilingual: bilingual))\n"
        }.joined(separator: "\n")
        guard !text.isEmpty else { throw Failure.noSubtitles }
        let filename = "ViewArc-\(key.diskIdentifier)-\(bilingual ? "bilingual" : "translation").srt"
        let file = exportDirectory.appendingPathComponent(filename)
        try write(Data(text.utf8), to: file)
        return file
    }

    private func remember(_ snapshot: AITranslationTimelineSnapshot, for key: AITranslationTimelineKey) {
        touch(key)
        snapshots[key] = snapshot
        trimCache()
    }

    private func trimCache() {
        while snapshots.count - pendingWrites.count > 8,
              let index = recency.firstIndex(where: { pendingWrites[$0] == nil }) {
            snapshots.removeValue(forKey: recency.remove(at: index))
        }
    }

    private func touch(_ key: AITranslationTimelineKey) {
        recency.removeAll(where: { $0 == key })
        recency.append(key)
    }

    private var exportDirectory: URL {
        let id = AITranslationTimelineKey.diskIdentifier(directory.standardizedFileURL.path)
        return fileManager.temporaryDirectory.appendingPathComponent("ViewArc-TranslatedSubtitles-\(id)", isDirectory: true)
    }

    private func subtitleFile(for key: AITranslationTimelineKey) -> URL {
        directory.appendingPathComponent("timeline-\(key.diskIdentifier).json")
    }

    private static func isMissing(_ error: any Error) -> Bool {
        let fileError = error as NSError
        return (fileError.domain == NSCocoaErrorDomain && fileError.code == CocoaError.fileReadNoSuchFile.rawValue)
            || (fileError.domain == NSPOSIXErrorDomain && fileError.code == Int(POSIXErrorCode.ENOENT.rawValue))
    }

    private func flushPending(for key: AITranslationTimelineKey) throws {
        guard pendingWrites[key] != nil, let snapshot = snapshots[key] else { return }
        try save(snapshot, for: key)
        trimCache()
    }

    private func flushAfterDelay(for key: AITranslationTimelineKey) async throws {
        try Task.checkCancellation()
        pendingWrites[key]?.timer = nil
        try flushPending(for: key)
    }

    private func save(_ snapshot: AITranslationTimelineSnapshot, for key: AITranslationTimelineKey) throws {
        let encoded = try JSONEncoder().encode(FileRecord(key: key, snapshot: snapshot))
        guard encoded.count <= maxFileSize else { throw Failure.invalidTimeline }
        try write(encoded, to: subtitleFile(for: key))
        pendingWrites.removeValue(forKey: key)?.timer?.cancel()
    }

    private static func isManaged(_ file: URL) -> Bool {
        let filename = file.lastPathComponent
        return (filename.hasPrefix("timeline-") && file.pathExtension == "json")
            || (filename.hasPrefix("ViewArc-") && file.pathExtension == "srt")
    }

    private func write(_ data: Data, to file: URL) throws {
        try fileManager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        #if os(iOS)
        try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: file, options: .atomic)
        #endif
    }

    private static func srtTime(_ seconds: Double) -> String {
        let milliseconds = Int64(min(Double(Int64.max / 2), (max(0, seconds) * 1_000).rounded()))
        return String(format: "%02lld:%02lld:%02lld,%03lld",
                      milliseconds / 3_600_000, milliseconds / 60_000 % 60,
                      milliseconds / 1_000 % 60, milliseconds % 1_000)
    }
}
