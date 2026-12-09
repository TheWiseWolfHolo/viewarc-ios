import Foundation

public enum HLSPlaylist {
    public enum InvalidPlaylist: Error { case encoding, structure, unsupportedTag, invalidURI }

    public static func rewrite(
        _ data: Data,
        relativeTo responseURL: URL,
        allowVariant: (URL) -> Bool = { _ in true },
        map: (URL) throws -> URL
    ) throws -> Data {
        let utf8BOM: [UInt8] = [0xef, 0xbb, 0xbf]
        let payload = data.starts(with: utf8BOM) ? data.dropFirst(utf8BOM.count) : data
        guard let text = String(data: payload, encoding: .utf8) else { throw InvalidPlaylist.encoding }
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.first?.trimmingCharacters(in: .whitespacesAndNewlines) == "#EXTM3U" else {
            throw InvalidPlaylist.structure
        }
        // Includes EXT-X-KEY, MAP, MEDIA, I-FRAME-STREAM-INF and URI-bearing part tags.
        let attribute = try NSRegularExpression(pattern: #"(?:^|[:,])(?:[A-Z0-9-]+-)?URI="([^"]*)""#)
        let unsafeRedirect = try NSRegularExpression(pattern: #"(?i)\bhttps?://"#)
        var rewritten = Data()
        let rewrittenLimit = 12 * 1024 * 1024
        var pendingVariant: String?
        var variantCount = 0
        var keptVariants = 0
        for rawLine in lines {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix("#EXT-X-DEFINE:") || line.hasPrefix("#EXT-X-CONTENT-STEERING:") {
                throw InvalidPlaylist.unsupportedTag
            }
            let output: String
            if let pending = pendingVariant {
                guard !line.hasPrefix("#") else { throw InvalidPlaylist.structure }
                pendingVariant = nil
                let target = try resolve(line, responseURL)
                guard allowVariant(target) else { continue }
                keptVariants += 1
                output = pending + "\n" + (try map(target).absoluteString)
            } else if line.hasPrefix("#EXT-X-STREAM-INF:") {
                let range = NSRange(line.startIndex..<line.endIndex, in: line)
                guard unsafeRedirect.firstMatch(in: line, range: range) == nil else { throw InvalidPlaylist.unsupportedTag }
                variantCount += 1
                pendingVariant = line
                continue
            } else if line.isEmpty || (line.hasPrefix("#") && !line.hasPrefix("#EXT")) {
                output = line.isEmpty ? "" : "#"
            } else if line.hasPrefix("#") {
                var tag = line
                let range = NSRange(line.startIndex..<line.endIndex, in: line)
                let matches = attribute.matches(in: line, range: range)
                var values: [(range: NSRange, local: String)] = []
                for match in matches {
                    guard let rawRange = Range(match.range(at: 1), in: line) else { throw InvalidPlaylist.invalidURI }
                    let target = try resolve(String(line[rawRange]), responseURL)
                    values.append((match.range(at: 1), try map(target).absoluteString))
                }
                // Reject remote URLs in unsupported attributes before inserting controlled local URLs.
                for value in values.reversed() {
                    guard let rangeInTag = Range(value.range, in: tag) else { throw InvalidPlaylist.invalidURI }
                    tag.replaceSubrange(rangeInTag, with: "")
                }
                let tagRange = NSRange(tag.startIndex..<tag.endIndex, in: tag)
                guard unsafeRedirect.firstMatch(in: tag, range: tagRange) == nil else {
                    throw InvalidPlaylist.unsupportedTag
                }
                tag = line
                for value in values.reversed() {
                    guard let rangeInTag = Range(value.range, in: tag) else { throw InvalidPlaylist.invalidURI }
                    tag.replaceSubrange(rangeInTag, with: value.local)
                }
                output = tag
            } else {
                output = try map(resolve(line, responseURL)).absoluteString
            }
            guard output.utf8.count + 1 <= rewrittenLimit - rewritten.count else {
                throw InvalidPlaylist.structure
            }
            rewritten.append(contentsOf: output.utf8)
            rewritten.append(10)
        }
        guard pendingVariant == nil, variantCount == 0 || keptVariants > 0 else { throw InvalidPlaylist.structure }
        return rewritten
    }

    public static func preservesStreamCopy(_ url: URL) -> Bool {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        return items.allSatisfy { item in
            switch item.name.lowercased() {
            case "videocodec", "audiocodec": item.value?.lowercased() == "copy"
            case "allowvideostreamcopy", "allowaudiostreamcopy": item.value?.lowercased() == "true"
            case "enableautostreamcopy": item.value?.lowercased() != "false"
            case "alwaysburninsubtitlewhentranscoding": item.value?.lowercased() != "true"
            default: true
            }
        }
    }

    private static func resolve(_ reference: String, _ base: URL) throws -> URL {
        guard !reference.isEmpty, !reference.contains("{$"),
              let target = URL(string: reference, relativeTo: base)?.absoluteURL else {
            throw InvalidPlaylist.invalidURI
        }
        return target
    }
}
