import Foundation

public struct LocalSubtitleFile: Equatable, Sendable {
    public let url: URL
    public let codec: String
    public let language: String?

    /// Recognizes the video's full stem followed by an optional language tag.
    public init?(url: URL, videoURL: URL) {
        guard url.isFileURL, videoURL.isFileURL,
              url.standardizedFileURL.deletingLastPathComponent() == videoURL.standardizedFileURL.deletingLastPathComponent() else {
            return nil
        }
        let format = url.pathExtension.lowercased()
        guard ["srt", "ass", "ssa", "vtt", "sup"].contains(format) else { return nil }
        let videoStem = videoURL.deletingPathExtension().lastPathComponent
        let subtitleStem = url.deletingPathExtension().lastPathComponent
        guard let range = subtitleStem.range(of: videoStem, options: [.anchored, .caseInsensitive]) else { return nil }
        let suffix = subtitleStem[range.upperBound...]
        if suffix.isEmpty {
            language = nil
        } else {
            guard suffix.first == "." else { return nil }
            let tag = suffix.dropFirst()
            guard tag.range(of: #"^[A-Za-z]{2,3}(?:[-_][A-Za-z0-9]{2,8})*$"#, options: .regularExpression) != nil else {
                return nil
            }
            language = tag.replacingOccurrences(of: "_", with: "-")
        }
        self.url = url
        codec = format
    }

    public var isText: Bool { codec != "sup" }
}

public enum LocalMediaProgress {
    public static func resumePosition(_ position: Double, duration: Double?) -> Double? {
        guard position.isFinite, position > 0 else { return nil }
        if let duration, duration.isFinite, duration > 0, position / duration > 0.95 { return nil }
        return position
    }

    public static func ticks(for seconds: Double) -> Int64? {
        guard seconds.isFinite, seconds > 0 else { return nil }
        return Int64(exactly: (seconds * 10_000_000).rounded())
    }
}
