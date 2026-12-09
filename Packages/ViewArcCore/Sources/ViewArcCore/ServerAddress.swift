import Foundation

public struct ServerAddress: Hashable, Sendable, Codable {
    public let url: URL

    public init(_ input: String) throws {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let raw = trimmed.contains("://") ? trimmed : Self.suggestedScheme(for: trimmed) + "://" + trimmed
        guard !trimmed.isEmpty, raw.utf8.count <= 2_048,
              !raw.unicodeScalars.contains(where: CharacterSet.whitespacesAndNewlines.contains),
              var components = URLComponents(string: raw) else { throw JellyfinError.invalidServerAddress }
        let path = components.percentEncodedPath.lowercased()
        if let webSuffix = ["/web/index.html", "/web/", "/web"].first(where: { path.hasSuffix($0) }) {
            components.percentEncodedPath.removeLast(webSuffix.count)
            components.query = nil
            components.fragment = nil
        }
        guard let scheme = components.scheme?.lowercased(), ["https", "http"].contains(scheme),
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil,
              components.port.map({ (1...65_535).contains($0) }) ?? true,
              Self.validPath(components.percentEncodedPath) else {
            throw JellyfinError.invalidServerAddress
        }
        components.scheme = scheme
        components.host = host.lowercased()
        if components.port == Self.defaultPort(scheme) { components.port = nil }
        if components.percentEncodedPath.hasSuffix("/") { components.percentEncodedPath.removeLast() }
        guard let normalized = components.url else { throw JellyfinError.invalidServerAddress }
        url = normalized
    }

    public static func suggestedScheme(for address: String) -> String {
        if let explicit = URLComponents(string: address)?.scheme?.lowercased(), address.contains("://") {
            return explicit
        }
        guard let components = URLComponents(string: "https://" + address),
              let hostname = components.host?.lowercased() else { return "https" }
        if components.port == 8_096 || hostname == "localhost" || hostname.hasSuffix(".local") { return "http" }
        let host = hostname.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        let octets = host.split(separator: ".")
        if octets.count == 4, let first = UInt8(octets[0]), let second = UInt8(octets[1]),
           UInt8(octets[2]) != nil, UInt8(octets[3]) != nil,
           first == 10 || first == 127 || (first == 172 && (16...31).contains(second))
            || (first == 192 && second == 168) || (first == 169 && second == 254) {
            return "http"
        }
        if host.contains(":"), host == "::1" || host.hasPrefix("fe80:") || host.hasPrefix("fc") || host.hasPrefix("fd") {
            return "http"
        }
        return "https"
    }
    public init(from decoder: any Decoder) throws {
        try self.init(decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(url.absoluteString)
    }

    public func permits(_ candidate: URL) -> Bool {
        guard let root = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let target = URLComponents(url: candidate.absoluteURL, resolvingAgainstBaseURL: false),
              let scheme = target.scheme?.lowercased(), scheme == root.scheme,
              target.host?.lowercased() == root.host?.lowercased(),
              (target.port ?? Self.defaultPort(scheme)) == (root.port ?? Self.defaultPort(scheme)),
              target.user == nil, target.password == nil, target.fragment == nil,
              Self.validPath(target.percentEncodedPath),
              let targetPath = target.percentEncodedPath.removingPercentEncoding,
              let rootPath = root.percentEncodedPath.removingPercentEncoding else { return false }
        return rootPath.isEmpty || targetPath == rootPath || targetPath.hasPrefix(rootPath + "/")
    }

    public static func isCredentialQuery(_ name: String) -> Bool {
        let cleaned = name.lowercased().filter { $0.isLetter || $0.isNumber }
        return ["apikey", "token", "accesstoken", "xembytoken", "xmediabrowsertoken",
                "authorization", "password", "pw", "secret"].contains(cleaned)
    }

    func apiURL(_ segments: [String], query: [URLQueryItem] = []) throws -> URL {
        guard var endpoint = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw JellyfinError.invalidServerAddress
        }
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        for segment in segments {
            guard !segment.isEmpty, segment != ".", segment != "..",
                  let encoded = segment.addingPercentEncoding(withAllowedCharacters: allowed) else {
                throw JellyfinError.invalidMediaRoute
            }
            endpoint.percentEncodedPath += "/" + encoded
        }
        if !query.isEmpty { endpoint.queryItems = query }
        guard let result = endpoint.url, permits(result) else { throw JellyfinError.invalidMediaRoute }
        return result
    }

    func playbackURL(_ raw: String) throws -> URL {
        guard !raw.hasPrefix("//"), !raw.contains("\\"), raw.utf8.count <= 16_384,
              let supplied = URLComponents(string: raw),
              Self.validPath(supplied.percentEncodedPath),
              var endpoint = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw JellyfinError.invalidMediaRoute
        }
        if supplied.scheme != nil {
            endpoint = supplied
        } else {
            let relativePath = supplied.percentEncodedPath
            let rootPath = endpoint.percentEncodedPath
            if !rootPath.isEmpty, relativePath.hasPrefix(rootPath + "/") {
                endpoint.percentEncodedPath = relativePath
            } else {
                endpoint.percentEncodedPath += relativePath.hasPrefix("/") ? relativePath : "/" + relativePath
            }
            endpoint.percentEncodedQuery = supplied.percentEncodedQuery
            endpoint.percentEncodedFragment = supplied.percentEncodedFragment
        }
        if let queryItems = endpoint.queryItems, queryItems.contains(where: { Self.isCredentialQuery($0.name) }) {
            let remaining = queryItems.filter { !Self.isCredentialQuery($0.name) }
            endpoint.queryItems = remaining.isEmpty ? nil : remaining
        }
        guard let result = endpoint.url, permits(result) else { throw JellyfinError.invalidMediaRoute }
        return result
    }

    private static func validPath(_ path: String) -> Bool {
        guard !path.contains("//") else { return false }
        return path.split(separator: "/").allSatisfy { piece in
            guard let decoded = String(piece).removingPercentEncoding,
                  decoded != ".", decoded != "..", !decoded.contains("%"),
                  decoded.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\?#").union(.controlCharacters)) == nil
            else { return false }
            return true
        }
    }

    private static func defaultPort(_ scheme: String) -> Int { scheme == "https" ? 443 : 80 }
}
