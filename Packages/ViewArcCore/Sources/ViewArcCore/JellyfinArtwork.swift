import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public extension JellyfinClient {
    func imageRequest(for account: JellyfinAccount, itemID: String, kind: ImageKind, tag: String? = nil,
                      width: Int, index: Int? = nil) throws -> URLRequest {
        var path = ["Items", itemID, "Images", kind.rawValue]
        if let index {
            guard index >= 0 else { throw JellyfinError.invalidMediaRoute }
            path.append(String(index))
        }
        let maximum = kind == .backdrop ? 1_920 : 1_600
        var query: [URLQueryItem] = [
            .init(name: "maxWidth", value: String(min(max(width, 32), maximum))),
            .init(name: "quality", value: "80"),
        ]
        if let tag, !tag.isEmpty, tag.utf8.count <= 256 { query.append(.init(name: "tag", value: tag)) }
        return try request(path, server: account.profile.server, query: query, token: account.accessToken, accept: "image/*")
    }

    func imageRequest(for account: JellyfinAccount, item: MediaItem, width: Int) throws -> URLRequest {
        try imageRequest(for: account, itemID: item.id, kind: .primary, tag: item.primaryImageTag, width: width)
    }

    func thumbnail(for account: JellyfinAccount, item: MediaItem, width: Int) async throws -> Data {
        try await image(for: account, itemID: item.id, kind: .primary, tag: item.primaryImageTag, width: width)
    }

    func image(for account: JellyfinAccount, itemID: String, kind: ImageKind, tag: String? = nil,
               width: Int, index: Int? = nil) async throws -> Data {
        try await thumbnailPermits.withPermit {
            let request = try imageRequest(for: account, itemID: itemID, kind: kind, tag: tag, width: width, index: index)
            return try await data(for: request, within: account.profile.server, token: account.accessToken,
                                  byteLimit: (kind == .backdrop ? 5 : 3) * 1024 * 1024)
        }
    }

    func trickplayTile(for account: JellyfinAccount, itemID: String, width: Int, index: Int,
                      mediaSourceID: String? = nil) async throws -> Data {
        guard (1...1_920).contains(width), index >= 0 else { throw JellyfinError.invalidMediaRoute }
        let query = mediaSourceID.map { [URLQueryItem(name: "mediaSourceId", value: $0)] } ?? []
        return try await thumbnailPermits.withPermit {
            let request = try request(["Videos", itemID, "Trickplay", String(width), "\(index).jpg"],
                                      server: account.profile.server, query: query, token: account.accessToken, accept: "image/jpeg")
            return try await data(for: request, within: account.profile.server,
                                  token: account.accessToken, byteLimit: 5 * 1024 * 1024)
        }
    }

    func externalSubtitleURL(for account: JellyfinAccount, itemID: String, sourceID: String,
                             stream: MediaStreamInfo) throws -> URL {
        guard stream.kind == "Subtitle", stream.index >= 0, stream.isTextSubtitleStream,
              stream.isExternal || stream.supportsExternalStream || stream.delivery == .external,
              let codec = stream.codec?.lowercased() else { throw JellyfinError.invalidMediaRoute }
        let format: String = switch codec {
        case "srt", "subrip": "srt"
        case "vtt", "webvtt", "mov_text", "text": "vtt"
        case "ass", "ssa": codec
        default: ""
        }
        guard !format.isEmpty else { throw JellyfinError.invalidMediaRoute }
        let server = account.profile.server
        let path = ["Videos", itemID, sourceID, "Subtitles", String(stream.index)]
        let expected = try server.apiURL(path + ["Stream.\(format)"])
        guard let supplied = stream.deliveryURL, !supplied.isEmpty else { return expected }
        let candidate = try server.playbackURL(supplied)
        let directory = expected.deletingLastPathComponent().pathComponents
        let components = candidate.pathComponents
        let itemOffset = directory.count - 4
        guard components.count > directory.count,
              directory.indices.allSatisfy({ offset in
                  let actual = components[offset]
                  let intended = directory[offset]
                  if actual.caseInsensitiveCompare(intended) == .orderedSame { return true }
                  // Jellyfin uses a hyphenless item ID in JSON and a hyphenated UUID in its subtitle URL.
                  guard offset == itemOffset, let actualID = Self.subtitleItemUUID(actual),
                        let intendedID = Self.subtitleItemUUID(intended) else { return false }
                  return actualID == intendedID
              }),
              !playbackAuthorization(for: account).containsCredential(in: candidate) else {
            throw JellyfinError.invalidMediaRoute
        }
        let suffix = Array(components.dropFirst(directory.count))
        let validFormats = ["srt", "vtt", "webvtt", "ass", "ssa", "subrip"]
        guard let file = suffix.last,
              validFormats.contains(where: { file.lowercased() == "stream." + $0 }),
              suffix.count == 1 || (suffix.count == 2 && Int64(suffix[0]).map { $0 >= 0 } == true) else {
            throw JellyfinError.invalidMediaRoute
        }
        // Use the full subtitle timeline and keep the caller's IDs and stream index.
        return try server.apiURL(path + [file])
    }

    private static func subtitleItemUUID(_ value: String) -> String? {
        if let uuid = UUID(uuidString: value) {
            return uuid.uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        }
        guard value.utf8.count == 32, value.utf8.allSatisfy({
            (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
        }) else { return nil }
        return value.lowercased()
    }
}
