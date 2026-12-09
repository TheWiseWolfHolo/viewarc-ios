import Foundation

public struct AITranslationCue: Codable, Equatable, Sendable {
    public let startTime: Double
    public let endTime: Double
    public let source: String
    public let translated: String

    public init(startTime: Double, endTime: Double, source: String, translated: String) {
        self.startTime = startTime
        self.endTime = endTime
        self.source = source
        self.translated = translated
    }

    public func displayText(bilingual: Bool) -> String {
        bilingual && !source.isEmpty ? translated + "\n" + source : translated
    }

    public static func active(in sorted: [AITranslationCue], at time: Double) -> AITranslationCue? {
        guard time.isFinite else { return nil }
        var lower = 0
        var upper = sorted.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if sorted[middle].startTime <= time { lower = middle + 1 }
            else { upper = middle }
        }
        guard lower > 0 else { return nil }
        let cue = sorted[lower - 1]
        return time < cue.endTime ? cue : nil
    }

    var hasValidTime: Bool { startTime.isFinite && endTime.isFinite && startTime >= 0 && endTime > startTime }
}

public enum SubtitleCuePolisher {
    private static let minimumDuration: Double = 1.2
    private static let maximumDuration: Double = 6.5
    private static let phraseEndings: Set<Character> = Set("。！？!?；;…")
    private static let phrasePauses: Set<Character> = Set("，、,：:）)」』”")
    private static let boilerplate = [
        "subtitlesbytheamaraorgcommunity",
        "subtitlesprovidedbytheamaraorgcommunity",
        "字幕由amaraorg社区提供",
        "中文字幕由amaraorg社区提供",
    ]

    public static func cues(source: String, translated: String, startTime: Double, endTime: Double) -> [AITranslationCue] {
        guard startTime.isFinite, endTime.isFinite, startTime >= 0, endTime > startTime,
              let translated = clean(translated) else { return [] }
        let source = clean(source) ?? ""
        let lines = wrap(translated)
        guard !lines.isEmpty else { return [] }
        let groups = stride(from: 0, to: lines.count, by: 2).map { index in
            lines[index..<min(index + 2, lines.count)].joined(separator: "\n")
        }
        let durations = groups.map { max(1, width(of: $0)) }
        let totalWidth = durations.reduce(0, +)
        let mediaDuration = endTime - startTime
        let cueMinimum = min(minimumDuration, mediaDuration / Double(groups.count))
        let sourcePieces = source.isEmpty ? [] : splitSource(source, count: groups.count)
        var cursor = startTime
        var output: [AITranslationCue] = []
        for (index, group) in groups.enumerated() {
            let fraction = Double(durations[index]) / Double(totalWidth)
            let remainingGroups = groups.count - index - 1
            let reserved = Double(remainingGroups) * cueMinimum
            let allocation = min(maximumDuration, max(cueMinimum, mediaDuration * fraction))
            let end = min(endTime - reserved, cursor + allocation)
            let piece = index < sourcePieces.count ? sourcePieces[index] : ""
            output.append(AITranslationCue(startTime: cursor, endTime: end, source: piece, translated: group))
            cursor = end
        }
        return output.filter(\.hasValidTime)
    }

    public static func normalize(_ unsorted: [AITranslationCue]) -> [AITranslationCue] {
        let sorted = unsorted.filter { $0.hasValidTime && !$0.translated.isEmpty }.sorted {
            if $0.startTime != $1.startTime { return $0.startTime < $1.startTime }
            return $0.endTime < $1.endTime
        }
        var output: [AITranslationCue] = []
        output.reserveCapacity(sorted.count)
        for candidate in sorted {
            var cue = candidate
            if let previous = output.last, previous.endTime > cue.startTime {
                if previous.translated == cue.translated {
                    output.removeLast()
                    output.append(AITranslationCue(startTime: previous.startTime,
                                                   endTime: min(previous.startTime + maximumDuration,
                                                                max(previous.endTime, cue.endTime)),
                                                   source: previous.source.isEmpty ? cue.source : previous.source,
                                                   translated: cue.translated))
                    continue
                }
                let previousLength = cue.startTime - previous.startTime
                if previousLength >= minimumDuration {
                    output[output.count - 1] = AITranslationCue(startTime: previous.startTime, endTime: cue.startTime,
                                                               source: previous.source, translated: previous.translated)
                } else {
                    // Preserve a short preceding line by letting it reach the minimum before the next line.
                    let boundary = min(previous.endTime, previous.startTime + minimumDuration)
                    let newStart = max(cue.startTime, boundary)
                    if cue.endTime - newStart < minimumDuration {
                        if let merged = combine(previous, cue) {
                            output.removeLast()
                            cue = merged
                        } else {
                            let end = max(previous.endTime, cue.endTime)
                            let preferred = max(cue.startTime, min(previous.endTime, previous.startTime + minimumDuration / 2))
                            let split = preferred < end ? preferred : previous.startTime + (end - previous.startTime) / 2
                            if split <= previous.startTime || split >= end {
                                output[output.count - 1] = AITranslationCue(
                                    startTime: previous.startTime, endTime: end,
                                    source: [previous.source, cue.source].filter { !$0.isEmpty }.joined(separator: " "),
                                    translated: previous.translated + "\n" + cue.translated
                                )
                                continue
                            }
                            output[output.count - 1] = AITranslationCue(startTime: previous.startTime, endTime: split,
                                                                       source: previous.source, translated: previous.translated)
                            cue = AITranslationCue(startTime: split, endTime: end,
                                                   source: cue.source, translated: cue.translated)
                        }
                    } else {
                        output[output.count - 1] = AITranslationCue(startTime: previous.startTime, endTime: boundary,
                                                                   source: previous.source, translated: previous.translated)
                        cue = AITranslationCue(startTime: newStart, endTime: cue.endTime, source: cue.source, translated: cue.translated)
                    }
                }
            }
            output.append(cue)
        }
        return output
    }

    private static func combine(_ previous: AITranslationCue, _ next: AITranslationCue) -> AITranslationCue? {
        let merged = wrap(previous.translated.replacingOccurrences(of: "\n", with: " ") + " " +
                          next.translated.replacingOccurrences(of: "\n", with: " "))
        guard merged.count <= 2 else { return nil }
        return AITranslationCue(startTime: previous.startTime, endTime: min(previous.startTime + maximumDuration, max(previous.endTime, next.endTime)),
                                source: [previous.source, next.source].filter { !$0.isEmpty }.joined(separator: " "),
                                translated: merged.joined(separator: "\n"))
    }

    private static func clean(_ original: String) -> String? {
        let characters = original.prefix(1_024)
        let text = characters.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let meaningful = text.lowercased().filter { $0.isLetter || $0.isNumber }
        guard !meaningful.isEmpty, !boilerplate.contains(where: { meaningful.hasPrefix($0) }) else { return nil }
        if meaningful.count >= 7, Set(meaningful).count == 1 { return nil }
        if meaningful.count >= 12 {
            let units = Array(meaningful)
            if (2...4).contains(where: { size in
                units.count >= size * 5 && units.indices.allSatisfy { units[$0] == units[$0 % size] }
            }) { return nil }
        }
        return text
    }

    private static func wrap(_ text: String) -> [String] {
        let characters = Array(text)
        var lines: [String] = []
        var start = 0
        while start < characters.count {
            var budget = 0
            var end = start
            while end < characters.count {
                let next = width(of: characters[end])
                if budget + next > 44 { break }
                budget += next
                end += 1
            }
            if end < characters.count {
                end = preferredBreak(in: characters, start: start, limit: end)
            }
            let line = String(characters[start..<end]).trimmingCharacters(in: .whitespaces)
            if !line.isEmpty { lines.append(line) }
            start = end
            while start < characters.count, characters[start].isWhitespace { start += 1 }
        }
        return lines
    }

    private static func preferredBreak(in text: [Character], start: Int, limit: Int) -> Int {
        let earliest = start + max(1, Int(Double(limit - start) * 0.63))
        guard earliest < limit else { return limit }
        if let end = (earliest..<limit).last(where: { phraseEndings.contains(text[$0]) }) { return end + 1 }
        if let pause = (earliest..<limit).last(where: { phrasePauses.contains(text[$0]) || text[$0].isWhitespace }) { return pause + 1 }
        return limit
    }

    private static func splitSource(_ text: String, count: Int) -> [String] {
        guard count > 1 else { return [text] }
        let characters = Array(text)
        let perPiece = max(1, (characters.count + count - 1) / count)
        var fragments: [String] = []
        var start = 0
        while start < characters.count, fragments.count < count {
            let limit = fragments.count == count - 1 ? characters.count : min(start + perPiece, characters.count)
            let end = limit == characters.count ? limit : preferredBreak(in: characters, start: start, limit: limit)
            fragments.append(String(characters[start..<end]).trimmingCharacters(in: .whitespaces))
            start = end
        }
        return fragments
    }

    private static func width(of text: String) -> Int { text.reduce(0) { $0 + width(of: $1) } }

    private static func width(of character: Character) -> Int {
        guard let scalar = character.unicodeScalars.first else { return 1 }
        return switch scalar.value {
        case 0x1100...0x11ff, 0x2e80...0xa4cf, 0xac00...0xd7a3, 0xf900...0xfaff,
             0xff00...0xffef, 0x1f000...0x1ffff, 0x20000...0x3ffff: 2
        default: 1
        }
    }
}
