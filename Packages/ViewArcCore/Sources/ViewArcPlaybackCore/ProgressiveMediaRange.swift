import Foundation

public enum ProgressiveMediaRange {
    public struct ByteCoverage: Sendable {
        public let start: Int64
        public let length: Int64
        public let total: Int64
    }

    public static func cacheCoverage(status: Int, requestedRange: String?, contentRange: String?,
                                     contentLength: String?, expectedLength: Int64, contentEncoding: String?) -> ByteCoverage? {
        guard contentEncoding.map({ $0.trimmingCharacters(in: .whitespaces).lowercased() == "identity" }) ?? true else { return nil }
        switch status {
        case 200:
            guard requestedRange == nil || requestedRange == "bytes=0-", contentRange == nil, expectedLength > 0,
                  contentLength.map({ number($0.trimmingCharacters(in: .whitespaces)[...]) == expectedLength }) ?? true else { return nil }
            return ByteCoverage(start: 0, length: expectedLength, total: expectedLength)
        case 206:
            guard case let .success(length?) = Self.contentLength(status: status, requestedRange: requestedRange,
                                                                  contentRange: contentRange, contentLength: contentLength,
                                                                  contentEncoding: contentEncoding),
                  let contentRange, let bounds = Bounds(contentRange), let total = bounds.total else { return nil }
            return ByteCoverage(start: bounds.start, length: length, total: total)
        default: return nil
        }
    }

    public enum Failure: String, Error, Equatable, Sendable {
        case ignored = "服务器忽略了媒体分段请求"
        case invalidContentRange = "服务器返回的媒体分段范围无效"
        case mismatchedOffset = "服务器返回的媒体分段与请求不符"
        case encodedContent = "服务器对媒体分段应用了内容编码"
        case mismatchedLength = "媒体分段长度与返回范围不符"
    }

    struct Bounds {
        let start: Int64
        let end: Int64
        let total: Int64?

        init?(_ value: String) {
            let fields = value.trimmingCharacters(in: .whitespaces).split(separator: " ", maxSplits: 1)
            guard fields.count == 2, fields[0].lowercased() == "bytes" else { return nil }
            let offsetsAndTotal = fields[1].split(separator: "/", omittingEmptySubsequences: false)
            guard offsetsAndTotal.count == 2 else { return nil }
            let offsets = offsetsAndTotal[0].split(separator: "-", omittingEmptySubsequences: false)
            guard offsets.count == 2,
                  let first = ProgressiveMediaRange.number(offsets[0]),
                  let last = ProgressiveMediaRange.number(offsets[1]), first <= last else { return nil }
            if offsetsAndTotal[1] == "*" {
                total = nil
            } else {
                guard let length = ProgressiveMediaRange.number(offsetsAndTotal[1]), last < length else { return nil }
                total = length
            }
            start = first
            end = last
        }
    }

    public struct Resume {
        let start: Int64
        let end: Int64
        let total: Int64
        public let validator: String
        public var bytesSent: Int64 = 0

        public var remaining: Int64 { end - start + 1 - bytesSent }
        public var range: String { "bytes=\(start + bytesSent)-\(end)" }

        public init?(status: Int, contentRange: String?, length: Int64?, eTag: String?, contentEncoding: String?) {
            guard status == 200 || status == 206,
                  contentEncoding.map({ $0.trimmingCharacters(in: .whitespaces).lowercased() == "identity" }) ?? true,
                  let length, length > 0, let eTag = eTag?.trimmingCharacters(in: .whitespaces),
                  eTag.utf8.count <= 256, eTag.first == "\"", eTag.last == "\"", eTag.count >= 2,
                  !eTag.dropFirst().dropLast().contains("\""), !eTag.contains("\r"), !eTag.contains("\n") else { return nil }
            if status == 206 {
                guard let contentRange, let bounds = Bounds(contentRange), let total = bounds.total,
                      bounds.end - bounds.start == length - 1 else { return nil }
                self.start = bounds.start
                self.end = bounds.end
                self.total = total
            } else {
                self.start = 0
                self.end = length - 1
                self.total = length
            }
            self.validator = eTag
        }

        public func accepts(status: Int, contentRange: String?, contentLength: String?, eTag: String?, contentEncoding: String?) -> Bool {
            guard status == 206, eTag?.trimmingCharacters(in: .whitespaces) == validator,
                  let contentRange, let bounds = Bounds(contentRange), bounds.total == total, bounds.end == end else { return false }
            if case .success(let length) = ProgressiveMediaRange.contentLength(
                status: status, requestedRange: range, contentRange: contentRange,
                contentLength: contentLength, contentEncoding: contentEncoding
            ) { return length == remaining }
            return false
        }
    }

    public static func contentLength(status: Int, requestedRange: String?, contentRange: String?,
                              contentLength: String?, contentEncoding: String?) -> Result<Int64?, Failure> {
        guard status == 200 || status == 206 else { return .failure(.invalidContentRange) }
        if let contentEncoding, contentEncoding.trimmingCharacters(in: .whitespaces).lowercased() != "identity" {
            return .failure(.encodedContent)
        }
        guard let requestedRange else {
            return status == 206 ? .failure(.mismatchedOffset) : .success(nil)
        }
        guard requestedRange.hasPrefix("bytes=") else { return .failure(.mismatchedOffset) }
        let parts = requestedRange.dropFirst("bytes=".count).split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return .failure(.mismatchedOffset) }
        if status == 200 {
            return number(parts[0]) == 0 && parts[1].isEmpty ? .success(nil) : .failure(.ignored)
        }

        guard let contentRange, contentRange.utf8.count <= 512, let bounds = Bounds(contentRange),
              bounds.end - bounds.start < Int64.max else {
            return .failure(.invalidContentRange)
        }
        if parts[0].isEmpty {
            guard let suffixLength = number(parts[1]), suffixLength > 0, let total = bounds.total,
                  bounds.start == max(0, total - suffixLength) else { return .failure(.mismatchedOffset) }
        } else {
            guard let start = number(parts[0]), bounds.start == start else { return .failure(.mismatchedOffset) }
            if !parts[1].isEmpty {
                guard let requestedEnd = number(parts[1]), bounds.end <= requestedEnd else { return .failure(.mismatchedOffset) }
            }
        }
        let length = bounds.end - bounds.start + 1
        if let contentLength, number(contentLength.trimmingCharacters(in: .whitespaces)[...]) != length {
            return .failure(.mismatchedLength)
        }
        return .success(length)
    }

    private static func number(_ value: Substring) -> Int64? {
        guard !value.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return Int64(value)
    }
}
