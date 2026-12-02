import Foundation

enum ProgressiveMediaRange {
    enum Failure: String, Error, Equatable, Sendable {
        case ignored = "服务器忽略了媒体分段请求"
        case invalidContentRange = "服务器返回的媒体分段范围无效"
        case mismatchedOffset = "服务器返回的媒体分段与请求不符"
        case encodedContent = "服务器对媒体分段应用了内容编码"
        case mismatchedLength = "媒体分段长度与返回范围不符"
    }

    private struct Bounds {
        let start: Int64
        let end: Int64
        let total: Int64?

        init?(_ value: String) {
            let fields = value.split(separator: " ", maxSplits: 1)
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

    static func contentLength(status: Int, requestedRange: String?, contentRange: String?,
                              contentLength: String?, contentEncoding: String?) -> Result<Int64?, Failure> {
        guard let requestedRange else {
            return status == 206 ? .failure(.mismatchedOffset) : .success(nil)
        }
        guard requestedRange.hasPrefix("bytes=") else { return .failure(.mismatchedOffset) }
        let parts = requestedRange.dropFirst("bytes=".count).split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return .failure(.mismatchedOffset) }
        if status == 200 {
            return number(parts[0]) == 0 ? .success(nil) : .failure(.ignored)
        }

        if let contentEncoding, contentEncoding.trimmingCharacters(in: .whitespaces).lowercased() != "identity" {
            return .failure(.encodedContent)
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
        if let contentLength, number(contentLength[...]) != length { return .failure(.mismatchedLength) }
        return .success(length)
    }

    private static func number(_ value: Substring) -> Int64? {
        guard !value.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return Int64(value)
    }
}
