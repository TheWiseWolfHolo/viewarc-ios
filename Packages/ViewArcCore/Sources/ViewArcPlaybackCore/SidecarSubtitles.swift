import CoreFoundation
import Foundation

public enum SidecarSubtitleEncoding: String, Codable, CaseIterable, Identifiable, Sendable {
    case automatic, utf8, utf16, gb18030, big5, shiftJIS, eucKR, windows1252

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .automatic: "自动"
        case .utf8: "UTF-8"
        case .utf16: "UTF-16"
        case .gb18030: "GB18030"
        case .big5: "Big5"
        case .shiftJIS: "Shift-JIS"
        case .eucKR: "EUC-KR"
        case .windows1252: "CP1252"
        }
    }

    private var foundationEncoding: String.Encoding? {
        switch self {
        case .automatic: nil
        case .utf8: .utf8
        case .utf16: .utf16
        case .gb18030: Self.foundationEncoding(0x0632)
        case .big5: Self.foundationEncoding(0x0A03)
        case .shiftJIS: .shiftJIS
        case .eucKR: Self.foundationEncoding(0x0940)
        case .windows1252: .windowsCP1252
        }
    }

    private static func foundationEncoding(_ value: CFStringEncoding) -> String.Encoding {
        String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(value))
    }

    fileprivate func decode(_ data: Data) -> String? {
        if let foundationEncoding { return String(data: data, encoding: foundationEncoding) }
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
            return String(data: data, encoding: .utf16)
        }
        let prefix = data.prefix(64)
        if data.count.isMultiple(of: 2), prefix.count >= 8 {
            var zeros = [0, 0]
            for (index, byte) in prefix.enumerated() where byte == 0 { zeros[index % 2] += 1 }
            if zeros[1] - zeros[0] >= 4 { return String(data: data, encoding: .utf16LittleEndian) }
            if zeros[0] - zeros[1] >= 4 { return String(data: data, encoding: .utf16BigEndian) }
        }
        for candidate: Self in [.utf8, .gb18030, .big5, .shiftJIS, .eucKR, .windows1252] {
            if let text = candidate.decode(data) { return text }
        }
        return nil
    }
}

public enum SidecarSubtitleFormat: Equatable, Sendable {
    case srt, vtt, ass

    public init?(name: String) {
        switch name.lowercased() {
        case "srt", "subrip": self = .srt
        case "vtt", "webvtt": self = .vtt
        case "ass", "ssa": self = .ass
        default: return nil
        }
    }
}

public struct SidecarSubtitleCue: Equatable, Sendable {
    public let start: Double
    public let end: Double
    public let text: String
    public let italic: Bool
}

public struct SidecarSubtitleDocument: Sendable {
    public enum InvalidSubtitle: Error, Equatable { case encoding, format, empty, sizeLimit }
    public static let maximumBytes = 8 * 1024 * 1024
    public let cues: [SidecarSubtitleCue]
    public let contentID: String
    private static let italicMarker = try! NSRegularExpression(pattern: #"(?i)<i>|\\i1"#)
    private static let markup = try! NSRegularExpression(pattern: #"\{[^}]*\}|<[^>]*>"#)
    private let latestEnds: [Double]

    public init(data: Data, format: SidecarSubtitleFormat, encoding: SidecarSubtitleEncoding = .automatic) throws {
        guard data.count <= Self.maximumBytes else { throw InvalidSubtitle.sizeLimit }
        guard let decoded = encoding.decode(data) else { throw InvalidSubtitle.encoding }
        let text = decoded.trimmingCharacters(in: CharacterSet(charactersIn: "\u{FEFF}"))
            .replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        if format == .vtt, !text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("WEBVTT") { throw InvalidSubtitle.format }
        let cues = (format == .ass ? Self.assCues(text) : Self.timedCues(text)).sorted {
            $0.start == $1.start ? $0.end < $1.end : $0.start < $1.start
        }
        guard !cues.isEmpty else { throw InvalidSubtitle.empty }
        self.cues = cues
        contentID = AITranslationTimelineKey.diskIdentifier(text)
        var maximum: Double = 0
        latestEnds = cues.map { cue in
            maximum = max(maximum, cue.end)
            return maximum
        }
    }

    public func activeCues(at seconds: Double, delay: Double = 0) -> [SidecarSubtitleCue] {
        let time = seconds - delay
        guard time.isFinite, time >= 0 else { return [] }
        var lower = 0
        var upper = cues.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if cues[middle].start <= time { lower = middle + 1 }
            else { upper = middle }
        }
        var index = lower
        var result: [SidecarSubtitleCue] = []
        while index > 0, latestEnds[index - 1] > time {
            index -= 1
            if cues[index].end > time { result.append(cues[index]) }
        }
        return Array(result.reversed())
    }

    private static func timedCues(_ text: String) -> [SidecarSubtitleCue] {
        var blocks: [[String]] = []
        var block: [String] = []
        for line in text.components(separatedBy: "\n") {
            if line.trimmingCharacters(in: .whitespaces).isEmpty {
                if !block.isEmpty { blocks.append(block); block.removeAll(keepingCapacity: true) }
            } else {
                block.append(line)
            }
        }
        if !block.isEmpty { blocks.append(block) }
        return blocks.compactMap { lines in
            guard let first = lines.first, !first.hasPrefix("NOTE"), first != "STYLE", first != "REGION",
                  let timeline = lines.firstIndex(where: { $0.contains("-->") }) else { return nil }
            let times = lines[timeline].components(separatedBy: "-->")
            guard times.count == 2, let endpoint = times[1].split(whereSeparator: \.isWhitespace).first,
                  let start = time(times[0]), let end = time(String(endpoint)), end > start else { return nil }
            return cue(start: start, end: end, text: lines.dropFirst(timeline + 1).joined(separator: "\n"))
        }
    }

    private static func assCues(_ text: String) -> [SidecarSubtitleCue] {
        var events = false
        var fields = ["layer", "start", "end", "style", "name", "marginl", "marginr", "marginv", "effect", "text"]
        var cues: [SidecarSubtitleCue] = []
        for line in text.components(separatedBy: "\n") {
            let line = line.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") { events = line.lowercased() == "[events]"; continue }
            guard events, let colon = line.firstIndex(of: ":") else { continue }
            let prefix = line[..<colon].lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if prefix == "format" {
                fields = value.lowercased().components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                continue
            }
            guard prefix == "dialogue", fields.last == "text", let startColumn = fields.firstIndex(of: "start"),
                  let endColumn = fields.firstIndex(of: "end") else { continue }
            let values = value.split(separator: ",", maxSplits: fields.count - 1, omittingEmptySubsequences: false)
            guard values.count == fields.count, let start = time(String(values[startColumn])),
                  let end = time(String(values[endColumn])), end > start, let caption = values.last else { continue }
            if let subtitle = cue(start: start, end: end, text: String(caption)) { cues.append(subtitle) }
        }
        return cues
    }

    private static func time(_ token: String) -> Double? {
        let parts = token.trimmingCharacters(in: .whitespaces).split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2 || parts.count == 3, let secondsToken = parts.last,
              let seconds = Double(secondsToken.replacingOccurrences(of: ",", with: ".")), (0..<60).contains(seconds),
              let minutes = Int(parts[parts.count - 2]), (0..<60).contains(minutes) else { return nil }
        let hours = parts.count == 3 ? Int(parts[0]) : 0
        guard let hours, (0...999).contains(hours) else { return nil }
        return Double(hours * 3600 + minutes * 60) + seconds
    }

    private static func cue(start: Double, end: Double, text: String) -> SidecarSubtitleCue? {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        let italic = italicMarker.firstMatch(in: text, range: range) != nil
        var caption = markup.stringByReplacingMatches(in: text, range: range, withTemplate: "")
            .replacingOccurrences(of: "\\N", with: "\n").replacingOccurrences(of: "\\n", with: "\n")
            .replacingOccurrences(of: "\\h", with: " ")
        for (encoded, value) in [("&lt;", "<"), ("&gt;", ">"), ("&nbsp;", " "), ("&amp;", "&")] {
            caption = caption.replacingOccurrences(of: encoded, with: value)
        }
        caption = caption.trimmingCharacters(in: .whitespacesAndNewlines)
        return caption.isEmpty ? nil : SidecarSubtitleCue(start: start, end: end, text: caption, italic: italic)
    }
}
