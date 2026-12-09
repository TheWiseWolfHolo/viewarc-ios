import Foundation
import ViewArcPlaybackCore

// One cache per direct-play relay. Readers may wait for validated playback bytes; this type cannot issue HTTP requests.
final class RelayByteCache: @unchecked Sendable {
    enum Failure: LocalizedError {
        case unsupportedTransport, unavailableBytes, awaitingBytes, changedRepresentation

        var errorDescription: String? {
            switch self {
            case .unsupportedTransport: "AI 翻译需要单文件直放，当前串流无法预读音频。"
            case .unavailableBytes: "原片缓冲没有这段音频需要的媒体字节。"
            case .awaitingBytes: "正在等待播放缓冲提供音频数据。"
            case .changedRepresentation: "原片响应不再对应同一文件，已停止读取音频。"
            }
        }
    }

    final class Reader: Sendable {
        private let cache: RelayByteCache
        private let id: UUID

        fileprivate init(cache: RelayByteCache, id: UUID) {
            self.cache = cache
            self.id = id
        }

        var fileLength: Int64? { cache.fileLength(for: id) }

        func readCachedBytes(offset: Int64, length: Int, waitUntilAvailable: Bool) throws -> Data {
            try cache.readCachedBytes(offset: offset, length: length, waitUntilAvailable: waitUntilAvailable, readerID: id)
        }

        func close() { cache.releaseReader(id) }
        func setPlaybackActive(_ active: Bool) { cache.setPlaybackActive(active, readerID: id) }
        deinit { cache.releaseReader(id) }
    }

    private enum Validator: Equatable {
        case eTag(String)
        case modificationTime(Date, URL)

        var isStrongETag: Bool {
            if case .eTag = self { return true }
            return false
        }

        func comparable(to other: Self) -> Bool {
            switch (self, other) {
            case (.eTag, .eTag), (.modificationTime, .modificationTime): true
            default: false
            }
        }
    }

    private struct Representation {
        let endpoint: URL
        let length: Int64
        let validator: Validator?
    }

    private struct WriteRange {
        var position: Int64
        let end: Int64
    }

    private struct ReadPosition {
        var offset: Int64?
        var playbackActive = true
    }

    private final class Page {
        var data: Data
        var valid: [Range<Int>] = []
        var lastWritten: UInt64 = 0

        init(size: Int) { data = Data(count: size) }

        func write(_ source: UnsafeRawPointer, at first: Int, count: Int) -> Bool {
            let updated = first..<(first + count)
            let matches = data.withUnsafeMutableBytes { (target: UnsafeMutableRawBufferPointer) in
                guard let destination = target.baseAddress else { return false }
                for range in valid where range.overlaps(updated) {
                    let common = range.clamped(to: updated)
                    if memcmp(destination.advanced(by: common.lowerBound), source.advanced(by: common.lowerBound - first), common.count) != 0 {
                        return false
                    }
                }
                destination.advanced(by: first).copyMemory(from: source, byteCount: count)
                return true
            }
            guard matches else { return false }
            var lower = updated.lowerBound
            var upper = updated.upperBound
            var merged: [Range<Int>] = []
            var inserted = false
            for range in valid {
                if range.upperBound < lower {
                    merged.append(range)
                } else if range.lowerBound > upper {
                    if !inserted { merged.append(lower..<upper); inserted = true }
                    merged.append(range)
                } else {
                    lower = min(lower, range.lowerBound)
                    upper = max(upper, range.upperBound)
                }
            }
            if !inserted { merged.append(lower..<upper) }
            valid = merged
            return true
        }
    }

    private static let pageSize: Int64 = 64 * 1024
    private static let pinnedSize: Int64 = 8 * 1024 * 1024
    private static let defaultWindow = 80 * 1024 * 1024
    private static let smallerWindow = 32 * 1024 * 1024
    private static let trimMargin = 4 * 1024 * 1024
    private static let dateParserLock = NSLock()
    private static let httpDateParser: DateFormatter = {
        let parser = DateFormatter()
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.calendar = Calendar(identifier: .gregorian)
        parser.timeZone = TimeZone(secondsFromGMT: 0)
        parser.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return parser
    }()

    private let condition = NSCondition()
    private let maintenance = DispatchQueue(label: "app.viewarc.relay-byte-cache")
    private var representation: Representation?
    private var pages: [Int64: Page] = [:]
    private var windowBytes = 0
    private var windowCaptureEnabled: Bool
    private var windowBudget = RelayByteCache.defaultWindow

    init(windowCaptureEnabled: Bool = true) {
        self.windowCaptureEnabled = windowCaptureEnabled
    }
    private var sequence: UInt64 = 0
    private var writers: [UUID: WriteRange] = [:]
    private var readers: [UUID: ReadPosition] = [:]
    private var failure: Failure?
    private var closed = false

    func setWindowCaptureEnabled(_ enabled: Bool) {
        condition.withLock {
            guard !closed, windowCaptureEnabled != enabled else { return }
            windowCaptureEnabled = enabled
            if !enabled, let representation {
                pages = pages.filter { isPinned($0.key, total: representation.length) }
                windowBytes = 0
            }
            condition.broadcast()
        }
    }

    func makeReader() -> Reader {
        let id = UUID()
        condition.lock()
        readers[id] = ReadPosition()
        condition.unlock()
        return Reader(cache: self, id: id)
    }

    func beginResponse(_ coverage: ProgressiveMediaRange.ByteCoverage, endpoint: URL, responseURL: URL,
                       eTag: String?, lastModified: String?, responseDate: String?, authenticated: Bool) -> UUID? {
        let validator = Self.validator(for: responseURL, eTag: eTag, lastModified: lastModified, responseDate: responseDate,
                                       authenticated: authenticated)
        condition.lock()
        defer { condition.unlock() }
        guard !closed, failure == nil else { return nil }
        if let representation {
            let sameValidator = representation.validator == validator && validator?.isStrongETag == true
            let rotatedHost = sameValidator && Self.matchesExceptForHost(representation.endpoint, endpoint)
            let matchesIdentity = representation.length == coverage.total && (representation.endpoint == endpoint || rotatedHost)
            let validatorMismatch = !matchesIdentity || {
                guard let expected = representation.validator, let validator, expected.comparable(to: validator) else { return false }
                return expected != validator
            }()
            if validatorMismatch {
                if !windowCaptureEnabled && readers.isEmpty {
                    // While translation is off, a re-signed or rotated representation resets cached metadata instead of poisoning future enable.
                    self.representation = Representation(endpoint: endpoint, length: coverage.total, validator: validator)
                    writers.removeAll()
                    pages.removeAll()
                    windowBytes = 0
                } else {
                    invalidate(.changedRepresentation)
                    return nil
                }
            } else {
                // An absent or weak validator cannot identify separately downloaded ranges as one representation.
                guard let expected = representation.validator, let validator, expected.comparable(to: validator) else { return nil }
            }
        } else {
            representation = Representation(endpoint: endpoint, length: coverage.total, validator: validator)
        }
        let id = UUID()
        writers[id] = WriteRange(position: coverage.start, end: coverage.start + coverage.length)
        condition.broadcast()
        return id
    }

    func append(_ data: Data, to id: UUID) {
        if data.isEmpty { return }
        condition.lock()
        defer { condition.unlock() }
        guard !closed, failure == nil, let representation, let writer = writers[id] else { return }
        guard Int64(data.count) <= writer.end - writer.position else { invalidate(.changedRepresentation); return }
        let end = writer.position + Int64(data.count)
        writers[id]?.position = end
        let accepted = data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            guard let source = bytes.baseAddress else { return true }
            return write(source, startingAt: writer.position, range: writer.position..<end, total: representation.length)
        }
        if !accepted { invalidate(.changedRepresentation); return }
        if windowBytes > windowBudget + Self.trimMargin {
            trimWindow(to: windowBudget, total: representation.length)
        }
        condition.broadcast()
    }

    func endResponse(_ id: UUID) {
        condition.lock()
        writers.removeValue(forKey: id)
        condition.broadcast()
        condition.unlock()
    }

    func markUnsupportedTransport() {
        condition.lock()
        if !closed, failure == nil { invalidate(.unsupportedTransport) }
        condition.unlock()
    }

    func shrink() {
        maintenance.async { [self] in
            condition.lock()
            windowBudget = Self.smallerWindow
            if let representation { trimWindow(to: windowBudget, total: representation.length) }
            condition.unlock()
        }
    }

    func close() {
        condition.lock()
        closed = true
        writers.removeAll()
        pages.removeAll()
        windowBytes = 0
        condition.broadcast()
        condition.unlock()
    }

    private func write(_ source: UnsafeRawPointer, startingAt first: Int64, range: Range<Int64>, total: Int64) -> Bool {
        var position = range.lowerBound
        while position < range.upperBound {
            let start = position / Self.pageSize * Self.pageSize
            let size = Int(min(Self.pageSize, total - start))
            let offset = Int(position - start)
            let count = min(size - offset, Int(range.upperBound - position))
            let pinned = isPinned(start, total: total)
            guard pinned || windowCaptureEnabled else {
                position += Int64(count)
                continue
            }
            let page: Page
            if let stored = pages[start] {
                page = stored
            } else {
                page = Page(size: size)
                pages[start] = page
                if !pinned { windowBytes += size }
            }
            guard page.write(source.advanced(by: Int(position - first)), at: offset, count: count) else { return false }
            sequence &+= 1
            page.lastWritten = sequence
            position += Int64(count)
        }
        return true
    }

    private func readCachedBytes(offset: Int64, length: Int, waitUntilAvailable: Bool, readerID: UUID) throws -> Data {
        guard offset >= 0, length > 0 else { return Data() }
        let length = min(length, 128 * 1024)
        var remaining = 8.0
        condition.lock()
        defer { condition.unlock() }
        while !closed, let reader = readers[readerID] {
            if let failure { throw failure }
            readers[readerID]?.offset = offset
            if let representation {
                if offset >= representation.length { return Data() }
                let result = cachedBytes(from: offset, count: length)
                if !result.isEmpty {
                    readers[readerID]?.offset = offset + Int64(result.count)
                    return result
                }
            }
            guard waitUntilAvailable else { throw Failure.unavailableBytes }
            if reader.playbackActive {
                guard remaining > 0 else { throw Failure.awaitingBytes }
                let start = ProcessInfo.processInfo.systemUptime
                _ = condition.wait(until: Date(timeIntervalSinceNow: remaining))
                remaining -= ProcessInfo.processInfo.systemUptime - start
            } else {
                condition.wait()
            }
        }
        throw CancellationError()
    }

    private func cachedBytes(from first: Int64, count: Int) -> Data {
        var position = first
        var output = Data()
        while output.count < count {
            let start = position / Self.pageSize * Self.pageSize
            let offset = Int(position - start)
            guard let page = pages[start], let range = page.valid.first(where: { $0.contains(offset) }) else { break }
            let length = min(range.upperBound - offset, count - output.count)
            output.append(page.data[offset..<(offset + length)])
            position += Int64(length)
        }
        return output
    }

    private func fileLength(for id: UUID) -> Int64? {
        condition.lock()
        defer { condition.unlock() }
        guard !closed, failure == nil, readers[id] != nil else { return nil }
        return representation?.length
    }

    private func releaseReader(_ id: UUID) {
        maintenance.async { [self] in
            condition.lock()
            if readers.removeValue(forKey: id) != nil { condition.broadcast() }
            condition.unlock()
        }
    }

    private func setPlaybackActive(_ active: Bool, readerID: UUID) {
        condition.lock()
        defer { condition.unlock() }
        guard let reader = readers[readerID], reader.playbackActive != active else { return }
        readers[readerID]?.playbackActive = active
        condition.broadcast()
    }

    private func trimWindow(to bytes: Int, total: Int64) {
        guard windowBytes > bytes, !pages.isEmpty else { return }
        let oldestRead = readers.values.compactMap(\.offset).min()
        let oldest = pages.filter { !isPinned($0.key, total: total) }.sorted { lhs, rhs in
            if let oldestRead {
                let lhsHistory = lhs.key + Int64(lhs.value.data.count) <= oldestRead
                let rhsHistory = rhs.key + Int64(rhs.value.data.count) <= oldestRead
                if lhsHistory != rhsHistory { return lhsHistory }
            }
            return lhs.value.lastWritten < rhs.value.lastWritten
        }
        for entry in oldest {
            windowBytes -= pages.removeValue(forKey: entry.key)?.data.count ?? 0
            if windowBytes <= bytes { break }
        }
    }

    private func isPinned(_ start: Int64, total: Int64) -> Bool {
        start < Self.pinnedSize || start >= Self.tailPinnedOffset(total: total)
    }

    static func tailPinnedOffset(total: Int64) -> Int64 {
        guard total > pinnedSize else { return 0 }
        let offset = total - pinnedSize
        let pages = offset / pageSize
        return (pages + (offset % pageSize == 0 ? 0 : 1)) * pageSize
    }

    static func matchesExceptForHost(_ original: URL, _ endpoint: URL) -> Bool {
        guard let host = original.host, host != endpoint.host,
              var candidate = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else { return false }
        candidate.host = host
        return candidate.url == original
    }

    private func invalidate(_ failure: Failure) {
        self.failure = failure
        writers.removeAll()
        pages.removeAll()
        windowBytes = 0
        condition.broadcast()
    }

    private static func validator(for url: URL, eTag: String?, lastModified: String?, responseDate: String?,
                                  authenticated: Bool) -> Validator? {
        if let value = eTag?.trimmingCharacters(in: .whitespaces), value.utf8.count <= 256, value.count >= 2,
           value.first == "\"", value.last == "\"", !value.dropFirst().dropLast().contains("\""),
           !value.utf8.contains(where: { $0 < 0x20 || $0 == 0x7F }) { return .eTag(value) }
        guard authenticated, eTag == nil, let lastModified, let responseDate,
              lastModified.utf8.count == 29, responseDate.utf8.count == 29 else { return nil }
        // Only accept an aged Last-Modified from the authenticated URL, per RFC 9110 §8.8.2.2.
        return dateParserLock.withLock {
            guard let modified = httpDateParser.date(from: lastModified), let date = httpDateParser.date(from: responseDate),
                  date.timeIntervalSince(modified) >= 60 else { return nil }
            return .modificationTime(modified, url)
        }
    }
}
