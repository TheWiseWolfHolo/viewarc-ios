import Foundation

enum ExternalMediaRedirect {
    enum Decision: Equatable {
        case rejected
        case disabled
        case allowed(url: URL, host: String)
    }

    enum BodyKind: Equatable { case needsMore, media, playlist }

    static func evaluate(_ url: URL, jellyfinHost: String, allowsExternalMediaRedirects: Bool = true,
                         delegatedHost: String? = nil,
                         containsJellyfinCredential: (URL) -> Bool) -> Decision {
        let normalizedJellyfinHost = jellyfinHost.hasSuffix(".") ? String(jellyfinHost.dropLast()) : jellyfinHost
        guard url.absoluteString.utf8.count <= 16_384,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "https", parts.port == nil || parts.port == 443,
              parts.user == nil, parts.password == nil, parts.fragment == nil,
              let rawHost = parts.percentEncodedHost, let host = publicHost(rawHost),
              host.caseInsensitiveCompare(normalizedJellyfinHost) != .orderedSame,
              delegatedHost == nil || delegatedHost == host,
              !["m3u8", "m3u"].contains(url.pathExtension.lowercased()),
              !containsJellyfinCredential(url) else { return .rejected }

        let jellyfinFields: Set<String> = [
            "xembytoken", "xembyauthorization", "xmediabrowsertoken", "xmediabrowserauthorization",
            "xjellyfintoken", "jellyfintoken", "xjellyfinauthorization"
        ]
        if parts.queryItems?.contains(where: { field in
            jellyfinFields.contains(field.name.lowercased().filter { $0.isLetter || $0.isNumber })
        }) == true {
            return .rejected
        }

        guard allowsExternalMediaRedirects else { return .disabled }
        // Keep the URL unchanged so the signed path and query reach the delegated host intact.
        return .allowed(url: url, host: host)
    }

    static func request(to url: URL, method: String, byteRange: String?) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpShouldHandleCookies = false
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue(byteRange, forHTTPHeaderField: "Range")
        return request
    }

    static func probeBody(_ data: Data, isComplete: Bool) -> BodyKind {
        let limit = 128
        let prefix = data.prefix(limit)
        let bom: [UInt8] = [0xef, 0xbb, 0xbf]
        let whitespace: [UInt8] = [9, 10, 13, 32]
        let marker = "#EXTM3U".utf8
        if prefix.count < bom.count, bom.starts(with: prefix), !isComplete { return .needsMore }
        let afterBOM = prefix.starts(with: bom) ? prefix.dropFirst(bom.count) : prefix[...]
        let text = afterBOM.drop(while: whitespace.contains)
        if text.starts(with: marker) { return .playlist }
        if text.count < marker.count, marker.starts(with: text), !isComplete {
            return prefix.count == limit ? .playlist : .needsMore
        }
        return .media
    }

    private static func publicHost(_ value: String) -> String? {
        guard (1...253).contains(value.utf8.count) else { return nil }
        let host = value.lowercased()
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2, let suffix = labels.last,
              let suffixStart = suffix.utf8.first, (97...122).contains(suffixStart),
              !["localhost", "local", "localdomain", "internal", "lan", "home", "corp", "private", "intranet",
                "test", "invalid", "example", "onion", "alt", "arpa"].contains(String(suffix)),
              labels.allSatisfy({ label in
                  (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-" &&
                      label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
              }) else { return nil }
        return host
    }
}
