import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import ViewArcCore

final class JellyfinProtocolTests: XCTestCase {
    @MainActor
    func testPasswordLoginUsesBasePathAndSeparatesInvalidCredentials() async throws {
        let (server, client) = try makeClient { request in
            switch request.url?.path {
            case "/proxy/System/Info/Public":
                return Fixture(200, #"{"Id":"fixture","Version":"12.4","ServerName":"Archive"}"#)
            case "/proxy/Users/AuthenticateByName":
                guard request.httpMethod == "POST",
                      request.value(forHTTPHeaderField: "X-Emby-Authorization")?.hasPrefix("MediaBrowser ") == true,
                      request.url?.query() == nil else { return Fixture(400) }
                return Fixture(200, #"{"AccessToken":"fixture-token","User":{"Id":"viewer","Name":"Viewer"}}"#)
            default: return Fixture(404)
            }
        }
        defer { unregister(server) }
        let account = try await client.authenticate(server: server, username: "Viewer", password: "fixture-password")
        XCTAssertEqual(account.profile.serverName, "Archive")
        XCTAssertEqual(account.profile.userID, "viewer")

        let (deniedServer, deniedClient) = try makeClient { request in
            if request.url?.path == "/proxy/System/Info/Public" {
                return Fixture(200, #"{"Id":"fixture","Version":"12.4"}"#)
            }
            return Fixture(401)
        }
        defer { unregister(deniedServer) }
        do {
            _ = try await deniedClient.authenticate(server: deniedServer, username: "Viewer", password: "fixture-password")
            XCTFail("An authentication failure must be surfaced")
        } catch {
            XCTAssertEqual(error as? JellyfinError, .invalidCredentials)
        }
    }

    @MainActor
    func testQuickConnectChallengeAndExchange() async throws {
        let (server, client) = try makeClient { request in
            switch request.url?.path {
            case "/proxy/System/Info/Public":
                return Fixture(200, #"{"Id":"fixture","Version":"12.4","ServerName":"Archive"}"#)
            case "/proxy/QuickConnect/Initiate":
                return Fixture(200, #"{"Code":"283409","Secret":"fixture-challenge","Authenticated":false}"#)
            case "/proxy/QuickConnect/Connect":
                guard let url = request.url,
                      URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ==
                        [URLQueryItem(name: "secret", value: "fixture-challenge")] else { return Fixture(400) }
                return Fixture(200, #"{"Authenticated":true}"#)
            case "/proxy/Users/AuthenticateWithQuickConnect":
                return Fixture(200, #"{"AccessToken":"fixture-token","User":{"Id":"viewer","Name":"Viewer"}}"#)
            default: return Fixture(404)
            }
        }
        defer { unregister(server) }
        let challenge = try await client.startQuickConnect(server: server)
        XCTAssertEqual(challenge.code, "283409")
        XCTAssertFalse(String(reflecting: challenge).contains("fixture-challenge"))
        let account = try await client.pollQuickConnect(server: server, challenge: challenge)
        XCTAssertEqual(account?.profile.userID, "viewer")
    }

    @MainActor
    func testFolderQueryUsesParentOffsetAndNoMediaTypeFilters() async throws {
        let (server, client) = try makeClient { request in
            guard let url = request.url, url.path == "/proxy/Items",
                  request.value(forHTTPHeaderField: "X-Emby-Authorization")?.contains("fixture-token") == true,
                  let arguments = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else {
                return Fixture(400)
            }
            let values = Dictionary(uniqueKeysWithValues: arguments.compactMap { argument in
                argument.value.map { (argument.name, $0) }
            })
            guard values["parentId"] == "nested-folder", values["recursive"] == "false",
                  values["startIndex"] == "200", values["limit"] == "200",
                  values["includeItemTypes"] == nil, values["mediaTypes"] == nil,
                  values["fields"]?.contains("MediaSources") == false,
                  values["fields"]?.split(separator: ",").contains("Tags") == true else { return Fixture(400) }
            return Fixture(200, #"{"Items":[{"Id":"private-video","Name":"Trip","ParentId":"nested-folder","Tags":["VR180"]}],"TotalRecordCount":201}"#)
        }
        defer { unregister(server) }
        let page = try await client.items(for: account(server), parentID: "nested-folder", offset: 200)
        XCTAssertEqual(page.items.map(\.id), ["private-video"])
        XCTAssertEqual(page.items.first?.tags, ["VR180"])
        XCTAssertNil(page.nextOffset)
    }

    @MainActor
    func testSingleItemRequestsSourcesAndSeparatesAbsentFromEmpty() async throws {
        let (server, client) = try makeClient { request in
            guard let url = request.url,
                  let requestedFields = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                    .queryItems?.first(where: { $0.name == "fields" })?.value,
                  requestedFields.split(separator: ",").contains("MediaSources"),
                  requestedFields.split(separator: ",").contains("Tags") else { return Fixture(400) }
            switch url.path {
            case "/proxy/Items/video":
                return Fixture(200, """
                    {"Id":"video","Overview":"Details","Tags":["VR180","VR全景","真8K"],
                     "MediaSources":[{"Id":"source-a","DefaultAudioStreamIndex":3,
                     "MediaStreams":[{"Index":3,"Type":"Audio","Codec":"aac","Language":"eng"}]},
                     {"Id":"source-b"}]}
                    """)
            case "/proxy/Items/empty":
                return Fixture(200, #"{"Id":"empty","MediaSources":[]}"#)
            case "/proxy/Items/partial":
                return Fixture(200, #"{"Id":"partial"}"#)
            default:
                return Fixture(404)
            }
        }
        defer { unregister(server) }
        let signedIn = try account(server)
        let playable = try await client.item(for: signedIn, id: "video")
        let empty = try await client.item(for: signedIn, id: "empty")
        let partial = try await client.item(for: signedIn, id: "partial")
        XCTAssertEqual(playable.mediaSources?.map(\.id), ["source-a", "source-b"])
        XCTAssertEqual(playable.overview, "Details")
        XCTAssertEqual(playable.tags, ["VR180", "VR全景", "真8K"])
        XCTAssertEqual(playable.mediaSources?.first?.defaultAudioStreamIndex, 3)
        XCTAssertEqual(playable.mediaSources?.first?.audioStreams.first?.language, "eng")
        XCTAssertEqual(empty.mediaSources, [])
        XCTAssertNil(partial.mediaSources)
        XCTAssertNil(partial.tags)
    }

    @MainActor
    func testSearchUsesServerRankingWithinTheSelectedFolder() async throws {
        let (server, client) = try makeClient { request in
            guard let url = request.url, url.path == "/proxy/Items",
                  let arguments = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else {
                return Fixture(400)
            }
            let values = Dictionary(uniqueKeysWithValues: arguments.compactMap { argument in
                argument.value.map { (argument.name, $0) }
            })
            guard values["parentId"] == "nested-folder", values["recursive"] == "true",
                  values["searchTerm"] == "road trip", values["sortBy"] == nil,
                  values["sortOrder"] == nil else { return Fixture(400) }
            return Fixture(200, #"{"Items":[{"Id":"first"},{"Id":"second"}],"TotalRecordCount":2}"#)
        }
        defer { unregister(server) }
        let page = try await client.items(for: account(server), parentID: "nested-folder",
                                          query: "road trip", sort: .nameDescending)
        XCTAssertEqual(page.items.map(\.id), ["first", "second"])
    }

    @MainActor
    func testCompatibilityIsRefusedWhenServerDisallowsVideoTranscoding() async throws {
        let (server, client) = try makeClient { request in
            guard request.url?.path == "/proxy/Users/Me" else { return Fixture(400) }
            return Fixture(200, #"{"Policy":{"EnableVideoPlaybackTranscoding":false,"EnableAudioPlaybackTranscoding":true}}"#)
        }
        defer { unregister(server) }
        do {
            _ = try await client.playbackInfo(for: account(server), itemID: "show", forceCompatibility: true)
            XCTFail("A remux-only profile cannot promise an H.264 compatibility encode")
        } catch {
            XCTAssertEqual(error as? JellyfinError, .transcodingNotAllowed)
        }
    }

    @MainActor
    func testServerUnauthorizedCanMeanFolderDeniedOrSessionExpired() async throws {
        for validSession in [true, false] {
            let (server, client) = try makeClient { request in
                if request.url?.path == "/proxy/Users/Me", validSession {
                    return Fixture(200, #"{"Id":"viewer","Name":"Viewer"}"#)
                }
                return Fixture(401)
            }
            defer { unregister(server) }
            do {
                _ = try await client.items(for: account(server), parentID: "restricted")
                XCTFail("Access to the requested directory should be refused")
            } catch {
                XCTAssertEqual(error as? JellyfinError, validSession ? .forbidden : .sessionExpired)
            }
        }
    }

    @MainActor
    func testEnforcesMaximumReceivedBytes() async throws {
        let (server, _) = try makeClient { _ in Fixture(200, String(repeating: "x", count: 9_000)) }
        defer { unregister(server) }
        let request = URLRequest(url: try server.apiURL(["Items"]))
        do {
            _ = try await transport().send(request, within: server, byteLimit: 1_024)
            XCTFail("Responses that exceed the byte budget must be rejected")
        } catch {
            XCTAssertEqual(error as? JellyfinError, .responseTooLarge)
        }
    }

    private func makeClient(_ responder: @escaping @Sendable (URLRequest) -> Fixture) throws
        -> (ServerAddress, JellyfinClient) {
        let host = UUID().uuidString.lowercased() + ".viewarc.test"
        let server = try ServerAddress("https://\(host)/proxy")
        FixtureURLProtocol.registry.set(handler: responder, host: host)
        return (server, JellyfinClient(transport: transport()))
    }

    private func unregister(_ server: ServerAddress) {
        if let host = server.url.host() { FixtureURLProtocol.registry.set(handler: nil, host: host) }
    }

    private func transport() -> JellyfinTransport {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FixtureURLProtocol.self]
        return JellyfinTransport(configuration: configuration)
    }

    private func account(_ server: ServerAddress) throws -> JellyfinAccount {
        let profile = AccountProfile(server: server, serverName: "Archive", userID: "viewer", username: "Viewer")
        return try JellyfinAccount(profile: profile, keychainCredential: Data("fixture-token".utf8))
    }
}

private struct Fixture: Sendable {
    let code: Int
    let body: Data

    init(_ code: Int, _ body: String = "") {
        self.code = code
        self.body = Data(body.utf8)
    }
}

private final class FixtureRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var handlers: [String: @Sendable (URLRequest) -> Fixture] = [:]

    func set(handler: (@Sendable (URLRequest) -> Fixture)?, host: String) {
        lock.withLock { handlers[host] = handler }
    }

    func get(host: String) -> (@Sendable (URLRequest) -> Fixture)? {
        lock.withLock { handlers[host] }
    }
}

private final class FixtureURLProtocol: URLProtocol, @unchecked Sendable {
    static let registry = FixtureRegistry()

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host()?.hasSuffix(".viewarc.test") == true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url,
              let host = url.host(), let handler = Self.registry.get(host: host) else {
            client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable))
            return
        }
        let fixture = handler(request)
        guard let response = HTTPURLResponse(url: url, statusCode: fixture.code, httpVersion: "HTTP/1.1",
                                             headerFields: ["Content-Type": "application/json"]) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !fixture.body.isEmpty { client?.urlProtocol(self, didLoad: fixture.body) }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
