import Foundation

/// 应用版本。发布标签固定写成 `v<营销版本>-b<构建号>`，例如 `v0.2.0-b12`。
public struct AppVersion: Comparable, Hashable, Sendable {
    public let marketing: [Int]
    public let build: Int

    public init?(marketing: String, build: String) {
        let parts = marketing.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        var numbers = parts.compactMap { $0 }
        guard numbers.count == parts.count, numbers.allSatisfy({ $0 >= 0 }),
              let build = Int(build), build >= 0 else { return nil }
        while numbers.count > 1, numbers.last == 0 { numbers.removeLast() }
        self.marketing = numbers
        self.build = build
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        if lhs.marketing != rhs.marketing { return lhs.marketing.lexicographicallyPrecedes(rhs.marketing) }
        return lhs.build < rhs.build
    }
}

/// GitHub 上的一个正式发布。只接受本仓库的 HTTPS 链接和合规的版本标签。
public struct AppRelease: Identifiable, Equatable, Sendable {
    public struct Package: Equatable, Sendable {
        public let url: URL
        public let bytes: Int
        public let sha256: String?
    }

    public let tag: String
    public let version: AppVersion
    public let versionText: String
    public let notes: String
    public let page: URL
    public let package: Package?

    public var verifiablePackage: Package? {
        guard let package, let digest = package.sha256, digest.utf8.count == 64,
              digest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        return package
    }

    public var id: String { tag }

    private struct Payload: Decodable {
        struct Asset: Decodable {
            let name: String
            let url: URL
            let size: Int
            let digest: String?

            enum CodingKeys: String, CodingKey {
                case name, size, digest
                case url = "browser_download_url"
            }
        }

        let tag: String
        let notes: String?
        let page: URL
        let assets: [Asset]

        enum CodingKeys: String, CodingKey {
            case assets
            case tag = "tag_name"
            case notes = "body"
            case page = "html_url"
        }
    }

    public init?(githubJSON data: Data, repository: String) {
        guard let payload = try? JSONDecoder().decode(Payload.self, from: data),
              payload.tag.hasPrefix("v"), let separator = payload.tag.range(of: "-b") else { return nil }
        let marketing = String(payload.tag[payload.tag.index(after: payload.tag.startIndex)..<separator.lowerBound])
        let build = String(payload.tag[separator.upperBound...])

        func belongs(_ url: URL) -> Bool {
            url.scheme == "https" && url.host?.lowercased() == "github.com"
                && url.user == nil && url.password == nil && url.port == nil
                && !url.pathComponents.contains("..")
                && url.path.lowercased().hasPrefix("/\(repository.lowercased())/releases/")
        }

        guard let version = AppVersion(marketing: marketing, build: build), belongs(payload.page) else { return nil }
        tag = payload.tag
        self.version = version
        versionText = "\(marketing)（\(build)）"
        notes = (payload.notes ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        page = payload.page
        package = payload.assets
            .first { $0.name.lowercased().hasSuffix(".ipa") && $0.size > 0 && belongs($0.url) }
            .map { asset in
                let digest = asset.digest.flatMap { value in
                    value.hasPrefix("sha256:") ? String(value.dropFirst(7)).lowercased() : nil
                }
                return Package(url: asset.url, bytes: asset.size, sha256: digest)
            }
    }
}
