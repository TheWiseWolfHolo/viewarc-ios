import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

public enum ExternalMediaRedirect {
    public enum Decision: Equatable {
        case rejected
        case disabled
        case allowed(url: URL, host: String)
    }

    public enum BodyKind: Equatable { case needsMore, media, playlist }

    public static func evaluate(_ url: URL, jellyfinHost: String, allowsExternalMediaRedirects: Bool = true,
                         delegatedHost: String? = nil,
                         containsJellyfinCredential: (URL) -> Bool) -> Decision {
        let normalizedJellyfinHost = normalizeHost(jellyfinHost)
        guard url.absoluteString.utf8.count <= 16_384,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "https",
              parts.user == nil, parts.password == nil, parts.fragment == nil,
              let rawHost = parts.percentEncodedHost, let host = publicHost(rawHost),
              host != normalizedJellyfinHost,
              validPort(parts.port, host: host),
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

    public static func request(to url: URL, method: String, byteRange: String?) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpShouldHandleCookies = false
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue(byteRange, forHTTPHeaderField: "Range")
        return request
    }

    public static func probeBody(_ data: Data, isComplete: Bool) -> BodyKind {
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

    private static func normalizeHost(_ value: String) -> String {
        var normalized = value.lowercased()
        if normalized.hasSuffix(".") { normalized.removeLast() }
        if normalized.hasPrefix("["), normalized.hasSuffix("]") {
            normalized.removeFirst()
            normalized.removeLast()
        }
        return normalized
    }

    private static func validPort(_ port: Int?, host: String) -> Bool {
        guard let port, port != 443 else { return true }
        // URLSession cannot pin an independently validated DNS answer to its eventual socket.
        return (1_024...65_535).contains(port) && (ipv4(host) != nil || ipv6(host) != nil)
    }

    private static func publicHost(_ value: String) -> String? {
        guard (1...253).contains(value.utf8.count), !value.contains("%") else { return nil }
        let host = normalizeHost(value)
        if let address = ipv4(host) { return isPublicIPv4(address) ? host : nil }
        if let address = ipv6(host) { return isPublicIPv6(address) ? host : nil }
        guard !value.hasSuffix(".") else { return nil }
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

    private static func ipv4(_ host: String) -> [UInt8]? {
        var address = in_addr()
        guard host.withCString({ inet_pton(AF_INET, $0, &address) }) == 1 else { return nil }
        return withUnsafeBytes(of: address) { Array($0) }
    }

    private static func ipv6(_ host: String) -> [UInt8]? {
        var address = in6_addr()
        guard host.withCString({ inet_pton(AF_INET6, $0, &address) }) == 1 else { return nil }
        return withUnsafeBytes(of: address) { Array($0) }
    }

    private static func isPublicIPv4(_ octets: [UInt8]) -> Bool {
        let a = octets[0], b = octets[1], c = octets[2]
        return switch (a, b, c) {
        case (0, _, _), (10, _, _), (127, _, _), (224...255, _, _),
             (100, 64...127, _), (169, 254, _), (172, 16...31, _),
             (192, 0, 0), (192, 0, 2), (192, 88, 99), (192, 168, _),
             (198, 18...19, _), (198, 51, 100), (203, 0, 113): false
        default: true
        }
    }

    private static func isPublicIPv6(_ octets: [UInt8]) -> Bool {
        guard (0x20...0x3f).contains(octets[0]) else { return false }
        return switch (octets[0], octets[1], octets[2], octets[3]) {
        case (0x20, 0x01, 0x00...0x01, _), (0x20, 0x01, 0x0d, 0xb8), (0x20, 0x02, _, _),
             (0x3f, 0xff, 0x00...0x0f, _): false
        default: true
        }
    }
}
