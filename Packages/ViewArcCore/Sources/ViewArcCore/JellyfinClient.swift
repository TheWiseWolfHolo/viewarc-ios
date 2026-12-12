import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct JellyfinClient: Sendable {
    private static let sessionDeviceID: String = {
        let key = "jellyfin.device-id"
        if let value = UserDefaults.standard.string(forKey: key), UUID(uuidString: value) != nil { return value }
        let value = UUID().uuidString
        UserDefaults.standard.set(value, forKey: key)
        return value
    }()

    let deviceID: String
    private let appVersion: String
    private let device: String
    private let transport: JellyfinTransport
    let thumbnailPermits = ThumbnailPermits()

    public init(appVersion: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev",
                device: String = "iPhone or iPad") {
        self.init(transport: JellyfinTransport(), deviceID: Self.sessionDeviceID, appVersion: appVersion, device: device)
    }

    init(transport: JellyfinTransport, deviceID: String = "ViewArcTests", appVersion: String = "dev",
         device: String = "iPhone or iPad") {
        self.transport = transport
        self.deviceID = deviceID
        self.appVersion = Self.authorizationField(appVersion)
        self.device = Self.authorizationField(device)
    }

    public func authenticate(server: ServerAddress, username: String, password: String) async throws -> JellyfinAccount {
        guard !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              username.utf8.count <= 1_024, password.utf8.count <= 4_096 else { throw JellyfinError.invalidCredentials }
        let info = try await serverInfo(on: server)
        let result: LoginResponse = try await call(["Users", "AuthenticateByName"], server: server, method: "POST",
                                                    body: LoginRequest(username: username, password: password),
                                                    unauthorized: .invalidCredentials, byteLimit: 256 * 1024)
        return try makeAccount(result, server: server, serverName: info.serverName)
    }

    public func startQuickConnect(server: ServerAddress) async throws -> QuickConnectChallenge {
        _ = try await serverInfo(on: server)
        let result: QuickConnectResponse = try await call(["QuickConnect", "Initiate"], server: server, method: "POST",
                                                            unauthorized: .quickConnectUnavailable, byteLimit: 64 * 1024)
        guard let code = result.code, !code.isEmpty,
              code.utf8.count <= 32, code.utf8.allSatisfy({ (48...57).contains($0) }),
              let secret = result.secret, !secret.isEmpty, secret.utf8.count <= 1_024 else {
            throw JellyfinError.invalidResponse
        }
        return QuickConnectChallenge(code: code, secret: secret, server: server)
    }

    public func pollQuickConnect(server: ServerAddress, challenge: QuickConnectChallenge) async throws -> JellyfinAccount? {
        guard server == challenge.server else { throw JellyfinError.quickConnectUnavailable }
        let response: QuickConnectResponse
        do {
            response = try await call(["QuickConnect", "Connect"], server: server,
                                      query: [.init(name: "secret", value: challenge.secret)],
                                      unauthorized: .quickConnectUnavailable, byteLimit: 64 * 1024)
        } catch JellyfinError.notFound {
            throw JellyfinError.quickConnectUnavailable
        }
        guard response.authenticated == true else { return nil }
        let info = try await serverInfo(on: server)
        let result: LoginResponse = try await call(["Users", "AuthenticateWithQuickConnect"], server: server,
                                                    method: "POST", body: QuickConnectRequest(secret: challenge.secret),
                                                    unauthorized: .quickConnectUnavailable, byteLimit: 256 * 1024)
        return try makeAccount(result, server: server, serverName: info.serverName)
    }

    public func validateSession(for account: JellyfinAccount) async throws {
        let identity: SessionUser = try await call(["Users", "Me"], server: account.profile.server, token: account.accessToken,
                                                  byteLimit: 256 * 1024, distinguishAuthorization: false)
        guard identity.matches(account.profile.userID) else { throw JellyfinError.sessionExpired }
    }

    public func libraries(for account: JellyfinAccount) async throws -> [MediaItem] {
        let result: ItemList = try await groupedCall(["UserViews"], account: account,
                                                      query: [.init(name: "includeExternalContent", value: "false")])
        return result.items
    }

    public func items(for account: JellyfinAccount, parentID: String? = nil, query: String? = nil,
                      sort: MediaSort? = nil, filter: MediaFilter = .init(),
                      offset: Int = 0, limit: Int = 200, includePeople: Bool = false) async throws -> MediaPage {
        let term = query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard offset >= 0, (1...200).contains(limit), term.utf8.count <= 1_024 else { throw JellyfinError.invalidResponse }
        var parameters: [URLQueryItem] = [
            .init(name: "recursive", value: (filter.recursive ?? !term.isEmpty) ? "true" : "false"),
            .init(name: "startIndex", value: String(offset)),
            .init(name: "limit", value: String(limit)),
            .init(name: "enableTotalRecordCount", value: "true"),
            .init(name: "collapseBoxSetItems", value: "false"),
        ]
        parameters += includePeople ? Self.itemFields.map { field in
            field.name == "fields" ? .init(name: "fields", value: Self.itemFieldNames + ",People") : field
        } : Self.itemFields
        parameters += filter.query
        if let parentID { parameters.append(.init(name: "parentId", value: parentID)) }
        parameters += (sort ?? (term.isEmpty ? .nameAscending : .serverDefault)).query
        if !term.isEmpty { parameters.append(.init(name: "searchTerm", value: term)) }
        let raw: ItemList = try await groupedCall(["Items"], account: account, query: parameters, byteLimit: 8 * 1024 * 1024)
        return try MediaPage(raw, offset: offset, limit: limit, paginating: sort != .random)
    }

    public func ancestorIDs(for account: JellyfinAccount, itemID: String) async throws -> [String] {
        let parents: [ItemEntry] = try await groupedCall(["Items", itemID, "Ancestors"], account: account)
        return parents.compactMap { $0.item?.id }
    }

    public func item(for account: JellyfinAccount, id: String) async throws -> MediaItem {
        try await groupedCall(["Items", id], account: account,
                              query: [.init(name: "fields", value: Self.detailFieldNames), .init(name: "enableUserData", value: "true")],
                              byteLimit: 2 * 1024 * 1024)
    }

    public func recent(for account: JellyfinAccount, parentID: String? = nil, limit: Int = 24) async throws -> [MediaItem] {
        var query = Self.itemFields + [try Self.limitParameter(limit), .init(name: "groupItems", value: "false")]
        if let parentID { query.append(.init(name: "parentId", value: parentID)) }
        let raw: [ItemEntry] = try await groupedCall(["Items", "Latest"], account: account, query: query)
        var seen: Set<String> = []
        return raw.compactMap(\.item).filter { seen.insert($0.id).inserted }
    }

    public func resume(for account: JellyfinAccount) async throws -> [MediaItem] {
        let raw: ItemList = try await groupedCall(["UserItems", "Resume"], account: account, query: Self.itemFields + [
            .init(name: "limit", value: "24"), .init(name: "enableTotalRecordCount", value: "false"),
            .init(name: "mediaTypes", value: "Video"),
        ])
        return raw.items
    }

    public func playbackAuthorization(for account: JellyfinAccount) -> PlaybackAuthorization {
        PlaybackAuthorization(server: account.profile.server, headerValue: authorization(token: account.accessToken),
                              accessToken: account.accessToken)
    }

    public func serverVersion(on server: ServerAddress) async throws -> String {
        guard let version = try await serverInfo(on: server).version else { throw JellyfinError.invalidResponse }
        return version
    }

    private func serverInfo(on server: ServerAddress) async throws -> PublicServerInfo {
        let info: PublicServerInfo = try await call(["System", "Info", "Public"], server: server, byteLimit: 256 * 1024)
        guard let id = info.id, !id.isEmpty, info.version != nil else { throw JellyfinError.invalidResponse }
        return info
    }

    private func makeAccount(_ result: LoginResponse, server: ServerAddress, serverName: String?) throws -> JellyfinAccount {
        guard !result.user.id.isEmpty, result.user.id.utf8.count <= 128 else { throw JellyfinError.invalidResponse }
        let profile = AccountProfile(server: server, serverName: serverName ?? server.url.host() ?? "Jellyfin",
                                     userID: result.user.id, username: result.user.name)
        return try JellyfinAccount(profile: profile, accessToken: result.accessToken)
    }

    // IDs, indexes, image tags and blur hashes are ordinary DTO members, outside the ItemFields enum.
    private static let itemFieldNames = "ParentId,Overview,PrimaryImageAspectRatio,Tags,Genres,Width,Height,DateCreated,ChildCount,RecursiveItemCount"
    private static let detailFieldNames = itemFieldNames
        + ",MediaSources,Chapters,Trickplay,Path,People,Studios,OriginalTitle,Taglines,ProductionLocations"
        + ",ExternalUrls,LocalTrailerCount,SpecialFeatureCount"

    static let itemFields: [URLQueryItem] = [
        .init(name: "fields", value: itemFieldNames),
        .init(name: "imageTypeLimit", value: "1"), .init(name: "enableImageTypes", value: "Primary,Backdrop,Thumb,Logo"),
        .init(name: "enableUserData", value: "true"),
    ]

    func groupedCall<T: Decodable>(_ path: [String], account: JellyfinAccount, query: [URLQueryItem] = [],
                                   method: String = "GET", byteLimit: Int = 2 * 1024 * 1024) async throws -> T {
        try await call(path, server: account.profile.server,
                       query: [.init(name: "userId", value: account.profile.userID)] + query,
                       token: account.accessToken, method: method, expectedUserID: account.profile.userID, byteLimit: byteLimit)
    }

    func call<T: Decodable>(_ path: [String], server: ServerAddress, query: [URLQueryItem] = [], token: String? = nil,
                            method: String = "GET", body: (any Encodable)? = nil, unauthorized: JellyfinError = .sessionExpired,
                            expectedUserID: String? = nil, byteLimit: Int = 2 * 1024 * 1024,
                            distinguishAuthorization: Bool = true) async throws -> T {
        let request = try request(path, server: server, query: query, token: token, method: method, body: body)
        let json = try await data(for: request, within: server, token: token, expectedUserID: expectedUserID, unauthorized: unauthorized,
                                  byteLimit: byteLimit, distinguishAuthorization: distinguishAuthorization)
        do {
            return try JSONDecoder().decode(T.self, from: json)
        } catch {
            throw JellyfinError.invalidResponse
        }
    }

    func perform(_ path: [String], account: JellyfinAccount, query: [URLQueryItem] = [], method: String,
                 body: (any Encodable)? = nil, byteLimit: Int = 64 * 1024) async throws {
        let server = account.profile.server
        let request = try request(path, server: server, query: query, token: account.accessToken, method: method, body: body)
        _ = try await data(for: request, within: server, token: account.accessToken,
                           expectedUserID: account.profile.userID, byteLimit: byteLimit)
    }

    func request(_ path: [String], server: ServerAddress, query: [URLQueryItem] = [], token: String? = nil,
                         method: String = "GET", body: (any Encodable)? = nil, accept: String = "application/json") throws -> URLRequest {
        var request = URLRequest(url: try server.apiURL(path, query: query))
        request.httpMethod = method
        request.setValue(accept, forHTTPHeaderField: "Accept")
        // Jellyfin 12+ no longer parses X-Emby-Authorization; older servers require it.
        let authorizationHeader = authorization(token: token)
        request.setValue(authorizationHeader, forHTTPHeaderField: "Authorization")
        request.setValue(authorizationHeader, forHTTPHeaderField: "X-Emby-Authorization")
        if let body {
            request.httpBody = try JSONEncoder().encode(body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    private func authorization(token: String?) -> String {
        var fields = "MediaBrowser Client=\"ViewArc\", Device=\"\(device)\", DeviceId=\"\(Self.authorizationField(deviceID))\", Version=\"\(appVersion)\""
        if let token {
            fields += ", Token=\"\(Self.authorizationField(token))\""
        }
        return fields
    }

    private static func authorizationField(_ value: String) -> String {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
    }

    func data(for request: URLRequest, within server: ServerAddress, token: String?,
                      expectedUserID: String? = nil, unauthorized: JellyfinError = .sessionExpired, byteLimit: Int,
                      distinguishAuthorization: Bool = true) async throws -> Data {
        let result = try await transport.send(request, within: server, byteLimit: byteLimit)
        switch result.status {
        case 200..<300: return result.data
        case 401:
            if distinguishAuthorization, let token, let expectedUserID {
                // Jellyfin also uses 401 when a valid user cannot view a folder. Probe the same server
                // with the same credential to distinguish that case from actual expiry.
                let probe = try self.request(["Users", "Me"], server: server, token: token)
                let checked = try await transport.send(probe, within: server, byteLimit: 256 * 1024)
                if (200..<300).contains(checked.status),
                   let identity = try? JSONDecoder().decode(SessionUser.self, from: checked.data),
                   identity.matches(expectedUserID) { throw JellyfinError.forbidden }
                if checked.status >= 500 { throw JellyfinError.unavailable }
            }
            throw unauthorized
        case 403: throw JellyfinError.forbidden
        case 404: throw JellyfinError.notFound
        case 500...599: throw JellyfinError.unavailable
        default: throw JellyfinError.httpStatus(result.status)
        }
    }
}

private struct SessionUser: Decodable {
    let id: String
    enum CodingKeys: String, CodingKey { case id = "Id" }

    func matches(_ expected: String) -> Bool {
        guard !id.isEmpty, !expected.isEmpty else { return false }
        if id.caseInsensitiveCompare(expected) == .orderedSame { return true }
        guard let normalized = JellyfinUUID.normalized(id) else { return false }
        return normalized == JellyfinUUID.normalized(expected)
    }
}

private struct LoginRequest: Encodable {
    let username: String
    let password: String
    enum CodingKeys: String, CodingKey { case username = "Username", password = "Pw" }
}

private struct QuickConnectRequest: Encodable {
    let secret: String
    enum CodingKeys: String, CodingKey { case secret = "Secret" }
}

private struct QuickConnectResponse: Decodable {
    let authenticated: Bool?
    let code: String?
    let secret: String?
    enum CodingKeys: String, CodingKey { case authenticated = "Authenticated", code = "Code", secret = "Secret" }
}

private struct LoginUser: Decodable {
    let id: String
    let name: String
    enum CodingKeys: String, CodingKey { case id = "Id", name = "Name" }
}

private struct LoginResponse: Decodable {
    let accessToken: String
    let user: LoginUser
    enum CodingKeys: String, CodingKey { case accessToken = "AccessToken", user = "User" }
}

private struct PublicServerInfo: Decodable {
    let id: String?
    let version: String?
    let serverName: String?
    enum CodingKeys: String, CodingKey { case id = "Id", version = "Version", serverName = "ServerName" }
}
