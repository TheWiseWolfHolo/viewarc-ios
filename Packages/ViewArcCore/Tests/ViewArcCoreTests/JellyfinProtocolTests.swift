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
                                          query: "road trip", sort: .serverDefault)
        XCTAssertEqual(page.items.map(\.id), ["first", "second"])
    }

    @MainActor
    func testSearchWithExplicitOrderAndPagedPersons() async throws {
        let (server, client) = try makeClient { request in
            guard let url = request.url,
                  let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return Fixture(400) }
            let values = Dictionary(uniqueKeysWithValues: items.compactMap { item in item.value.map { (item.name, $0) } })
            switch url.path {
            case "/proxy/Items":
                guard values["searchTerm"] == "road trip", values["sortBy"] == "PremiereDate,SortName",
                      values["sortOrder"] == "Descending" else { return Fixture(400) }
                return Fixture(200, #"{"Items":[{"Id":"movie","Type":"Movie"}],"TotalRecordCount":1}"#)
            case "/proxy/Persons":
                guard values["startIndex"] == "5", values["parentId"] == "nested-folder",
                      values["personTypes"] == "Actor", values["isFavorite"] == "true",
                      values["nameStartsWithOrGreater"] == "A", values["enableTotalRecordCount"] == "true" else {
                    return Fixture(400)
                }
                return Fixture(200, #"{"Items":[{"Id":"person","Type":"Person"}],"TotalRecordCount":32}"#)
            default: return Fixture(400)
            }
        }
        defer { unregister(server) }
        let account = try account(server)
        let movies = try await client.items(for: account, query: "road trip", sort: .releaseDateDescending)
        XCTAssertEqual(movies.items.map(\.id), ["movie"])
        let page = try await client.personPage(for: account, parentID: "nested-folder", favoritesOnly: true,
                                               fromLetter: "A", offset: 5, limit: 10, supportsScopedPaging: true)
        XCTAssertEqual(page.items.map(\.id), ["person"])
        XCTAssertEqual(page.totalCount, 32)
        XCTAssertEqual(page.nextOffset, 6)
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
    func testSessionProbeRecognizesOnlyTheSignedInUserAcrossUUIDSpellings() async throws {
        var random = JellyfinPropertySeed(state: 0x132b5f)
        for index in 0..<120 {
            let id = random.uuid()
            let compact = id.replacingOccurrences(of: "-", with: "")
            let other = random.uuid()
            let fixture: Fixture
            switch index % 4 {
            case 0: fixture = Fixture(200, #"{"Id":"\#(id.uppercased())"}"#)
            case 1: fixture = Fixture(200, #"{"Id":"\#(other)"}"#)
            case 2: fixture = Fixture(200, #"{"Name":"Missing ID"}"#)
            default: fixture = Fixture(401)
            }
            let (server, client) = try makeClient { request in
                request.url?.path == "/proxy/Users/Me" ? fixture : Fixture(401)
            }
            defer { unregister(server) }
            let profile = AccountProfile(server: server, serverName: "Archive", userID: compact, username: "Viewer")
            let signedIn = try JellyfinAccount(profile: profile, keychainCredential: Data("fixture-token".utf8))
            do {
                _ = try await client.items(for: signedIn, parentID: "restricted")
                XCTFail("The original 401 must still fail")
            } catch {
                XCTAssertEqual(error as? JellyfinError, index.isMultiple(of: 4) ? .forbidden : .sessionExpired)
            }
        }
    }

    @MainActor
    func testFallbackPersonPagingReturnsEveryUniqueValidPersonInOrder() async throws {
        var random = JellyfinPropertySeed(state: 0x0f4271)
        for trial in 0..<120 {
            let rowCount = 1 + random.integer(75)
            let poolCount = 1 + random.integer(25)
            let raw: [Int?] = (0..<rowCount).map { _ in
                random.integer(4) == 0 ? nil : random.integer(poolCount)
            }
            let alphabet = ["Ada", "Bela", "Cora", "Dara"]
            let rows = raw.map { id in
                id.map { #"{"Id":"p\#($0)","Name":"\#(alphabet[$0 % 4])"}"# } ?? #"{"Id":""}"#
            }
            let (server, client) = try makeClient { request in
                guard let url = request.url, url.path == "/proxy/Persons",
                      let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
                      !query.contains(where: { $0.name == "startIndex" }),
                      let limit = query.first(where: { $0.name == "limit" })?.value.flatMap(Int.init)
                else { return Fixture(400) }
                let prefix = rows.prefix(limit).joined(separator: ",")
                return Fixture(200, #"{"Items":[\#(prefix)],"TotalRecordCount":\#(rows.count)}"#)
            }
            defer { unregister(server) }
            let signedIn = try account(server)
            let descending = trial.isMultiple(of: 3)
            let fromLetter = trial % 3 == 1 ? "C" : nil
            var seen: Set<Int> = []
            var unique = raw.compactMap { $0 }.filter { seen.insert($0).inserted }
            if fromLetter != nil { unique = unique.filter { alphabet[$0 % 4] >= "C" } }
            if descending {
                unique.sort {
                    let first = alphabet[$0 % 4], second = alphabet[$1 % 4]
                    return first == second ? "p\($0)" < "p\($1)" : first > second
                }
            }
            var actual: [String] = []
            var offset = 0
            for _ in 0...rowCount {
                let limit = 1 + random.integer(8)
                let page = try await client.personPage(for: signedIn, fromLetter: fromLetter,
                                                       sort: descending ? .nameDescending : .nameAscending,
                                                       offset: offset, limit: limit, supportsScopedPaging: false)
                XCTAssertLessThanOrEqual(page.items.count, limit)
                actual += page.items.map(\.id)
                guard let next = page.nextOffset else { break }
                XCTAssertGreaterThan(next, offset)
                XCTAssertEqual(next, actual.count)
                offset = next
            }
            XCTAssertEqual(actual, unique.map { "p\($0)" }, "Trial \(trial)")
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

    @MainActor
    func testBrowseFiltersAndServerDefaultOrderAreSentTogether() async throws {
        let (server, client) = try makeClient { request in
            guard let url = request.url, url.path == "/proxy/Items",
                  let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return Fixture(404) }
            let values = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
            guard values["parentId"] == "library", values["recursive"] == "true", values["filters"] == "IsResumable",
                  values["genres"] == "Comedy|Adventure", values["years"] == "2024,2025", values["personIds"] == "actor",
                  values["sortBy"] == nil, values["sortOrder"] == nil,
                  values["enableImageTypes"] == "Primary,Backdrop,Thumb,Logo" else { return Fixture(400) }
            return Fixture(200, #"{"Items":[{"Id":"show","CollectionType":"tvshows","ChildCount":2,"UserData":{"UnplayedItemCount":1}}]}"#)
        }
        defer { unregister(server) }
        let filter = MediaFilter(playState: .resumable, genres: ["Comedy", "Adventure"], years: [2024, 2025],
                                 personIDs: ["actor"], recursive: true)
        let page = try await client.items(for: account(server), parentID: "library", sort: .serverDefault, filter: filter)
        XCTAssertEqual(page.items.first?.collectionType, "tvshows")
        XCTAssertEqual(page.items.first?.childCount, 2)
        XCTAssertEqual(page.items.first?.unplayedItemCount, 1)
    }

    @MainActor
    func testShelfAndMovieEndpointsUseTheAuthenticatedCatalog() async throws {
        let (server, client) = try makeClient { request in
            guard let url = request.url, let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
                  query.contains(.init(name: "userId", value: "viewer")),
                  request.value(forHTTPHeaderField: "Authorization")?.contains("fixture-token") == true else { return Fixture(400) }
            let collection = #"{"Items":[{"Id":"result"}]}"#
            switch url.path {
            case "/proxy/Shows/NextUp":
                if let seriesID = query.first(where: { $0.name == "seriesId" })?.value {
                    return seriesID == "show" ? Fixture(200, #"{"Items":[{"Id":"series-next"}]}"#) : Fixture(400)
                }
                return Fixture(200, collection)
            case "/proxy/Shows/show/Seasons", "/proxy/Items/movie/Similar",
                 "/proxy/Genres", "/proxy/Studios":
                return Fixture(200, collection)
            case "/proxy/Videos/movie/AdditionalParts":
                let fields = Set((query.first { $0.name == "fields" }?.value ?? "").split(separator: ",").map(String.init))
                return fields.isSuperset(of: ["ParentId", "Tags", "Genres", "Path", "Overview", "PrimaryImageAspectRatio"])
                    && query.contains(.init(name: "enableUserData", value: "true")) ? Fixture(200, collection) : Fixture(400)
            case "/proxy/Shows/show/Episodes":
                return query.contains(.init(name: "seasonId", value: "season")) ? Fixture(200, collection) : Fixture(400)
            case "/proxy/Items/Latest":
                return query.contains(.init(name: "parentId", value: "library")) ? Fixture(200, #"[{"Id":"latest"}]"#) : Fixture(400)
            case "/proxy/Items/movie/SpecialFeatures":
                return Fixture(200, #"[{"Id":"bonus"}]"#)
            case "/proxy/Items":
                let filters = Set(query)
                if filters.contains(.init(name: "isFavorite", value: "true")) ||
                    (filters.contains(.init(name: "sortBy", value: "DatePlayed,SortName"))
                     && filters.contains(.init(name: "filters", value: "IsPlayed"))) {
                    return Fixture(200, collection)
                }
                return Fixture(400)
            default:
                return Fixture(404)
            }
        }
        defer { unregister(server) }
        let signedIn = try account(server)
        let nextUp = try await client.nextUp(for: signedIn, limit: 12)
        let seriesNextUp = try await client.nextUp(for: signedIn, seriesID: "show", limit: 1)
        let favorites = try await client.favorites(for: signedIn)
        let played = try await client.recentlyPlayed(for: signedIn)
        let latest = try await client.recent(for: signedIn, parentID: "library")
        let seasons = try await client.seasons(for: signedIn, seriesID: "show")
        let episodes = try await client.episodes(for: signedIn, seriesID: "show", seasonID: "season")
        let similar = try await client.similar(for: signedIn, itemID: "movie")
        let parts = try await client.additionalParts(for: signedIn, itemID: "movie")
        let special = try await client.specialFeatures(for: signedIn, itemID: "movie")
        let genres = try await client.genres(for: signedIn)
        let studios = try await client.studios(for: signedIn)
        for shelf in [nextUp, favorites, played, seasons, episodes, similar, parts, genres, studios] {
            XCTAssertEqual(shelf.map(\.id), ["result"])
        }
        XCTAssertEqual(seriesNextUp.map(\.id), ["series-next"])
        XCTAssertEqual(latest.map(\.id), ["latest"])
        XCTAssertEqual(special.map(\.id), ["bonus"])
    }

    @MainActor
    func testCatalogActionsAndOptionalFacetsUseTheCorrectWireContracts() async throws {
        let (server, client) = try makeClient { request in
            switch (request.httpMethod, request.url?.path) {
            case ("POST", "/proxy/UserPlayedItems/movie"):
                return Fixture(200, #"{"Played":true,"PlaybackPositionTicks":0}"#)
            case ("DELETE", "/proxy/UserFavoriteItems/movie"):
                return Fixture(200, #"{"IsFavorite":false}"#)
            case ("GET", "/proxy/Items/Filters2"):
                return Fixture(200, #"{"Genres":[{"Id":"genre","Name":"Adventure"}]}"#)
            case ("GET", "/proxy/Items/Filters"):
                return Fixture(200, #"{"Genres":["Adventure"],"Tags":["VR180"],"Years":[2026],"OfficialRatings":["PG"]}"#)
            case ("GET", "/proxy/Search/Hints"):
                return Fixture(200, #"{"SearchHints":[{"Id":"hint","Name":"Movie","Type":"Movie"}]}"#)
            case ("GET", "/proxy/Persons"):
                return Fixture(200, #"{"Items":[{"Id":"actor","Name":"Performer","Type":"Person"}]}"#)
            case ("GET", "/proxy/MediaSegments/legacy"):
                return Fixture(404)
            case ("GET", "/proxy/MediaSegments/movie"):
                return Fixture(200, #"{"Items":[{"Id":"intro","Type":"Intro","StartTicks":10,"EndTicks":30}]}"#)
            case ("GET", "/proxy/Videos/movie/Trickplay/320/2.jpg"):
                return Fixture(200, "image fixture")
            case ("POST", "/proxy/Sessions/Logout"):
                return Fixture(204)
            default:
                return Fixture(400)
            }
        }
        defer { unregister(server) }
        let signedIn = try account(server)
        let played = try await client.setPlayed(for: signedIn, itemID: "movie", isPlayed: true)
        let favorite = try await client.setFavorite(for: signedIn, itemID: "movie", isFavorite: false)
        let filters = try await client.filters(for: signedIn, parentID: "library")
        let hints = try await client.searchHints(for: signedIn, query: "mov")
        let people = try await client.persons(for: signedIn, query: "perf")
        let segments = try await client.mediaSegments(for: signedIn, itemID: "movie")
        let legacy = try await client.mediaSegments(for: signedIn, itemID: "legacy")
        let tile = try await client.trickplayTile(for: signedIn, itemID: "movie", width: 320, index: 2, mediaSourceID: "source")
        try await client.logout(account: signedIn)
        XCTAssertEqual(played.played, true)
        XCTAssertEqual(favorite.isFavorite, false)
        XCTAssertEqual(filters.genres.map(\.id), ["genre"])
        XCTAssertEqual(filters.tags, ["VR180"])
        XCTAssertEqual(filters.years, [2026])
        XCTAssertEqual(filters.officialRatings, ["PG"])
        XCTAssertEqual(hints.map(\.id), ["hint"])
        XCTAssertEqual(people.map(\.id), ["actor"])
        XCTAssertEqual(segments.first?.kind, "Intro")
        XCTAssertEqual(segments.first?.endTicks, 30)
        XCTAssertTrue(legacy.isEmpty)
        XCTAssertEqual(tile, Data("image fixture".utf8))
    }

    func testDetailsDecodeImageAndPlaybackMetadata() throws {
        let item = try JSONDecoder().decode(MediaItem.self, from: Data("""
            {"Id":"show","OriginalTitle":"Original","Tags":["VR180"],"SeriesId":"series","SeasonId":"season",
             "IndexNumber":4,"ParentIndexNumber":2,"PartCount":2,"CommunityRating":6.5,"Genres":["Adventure"],
             "People":[{"Id":"person","Name":"Actor","Role":"Performer","Type":"Actor"}],
             "Chapters":[{"Name":"Opening","StartPositionTicks":100,"ImageTag":"chapter"}],
             "Trickplay":{"source":{"320":{"Width":320,"Height":180,"TileWidth":10,"TileHeight":10,
                                        "ThumbnailCount":120,"Interval":10000}}},
             "ImageTags":{"Primary":"primary","Thumb":"thumb","Logo":"logo"},"BackdropImageTags":["backdrop"],
             "ParentBackdropItemId":"parent","ParentBackdropImageTags":["inherited"],
             "ImageBlurHashes":{"Backdrop":{"backdrop":"blur"}}}
            """.utf8))
        let images = item.images(preferred: [.thumb, .backdrop, .primary])
        XCTAssertEqual(images.map(\.tag), ["thumb", "backdrop", "inherited", "primary"])
        XCTAssertEqual(images[1].blurHash, "blur")
        XCTAssertEqual(item.originalTitle, "Original")
        XCTAssertEqual(item.people.first?.kind, "Actor")
        XCTAssertEqual(item.chapters.first?.startPositionTicks, 100)
        XCTAssertEqual(item.trickplay["source"]?[320]?.thumbnailCount, 120)
    }

    func testArtworkAndSubtitleURLsUseBoundRoutesWithoutCredentials() throws {
        let server = try ServerAddress("https://jellyfin.example.net/proxy")
        let signedIn = try account(server)
        let client = JellyfinClient(transport: JellyfinTransport())
        let image = try client.imageRequest(for: signedIn, itemID: "show", kind: .backdrop, tag: "stamp", width: 3_840, index: 0)
        let imageURL = try XCTUnwrap(image.url)
        XCTAssertEqual(imageURL.path, "/proxy/Items/show/Images/Backdrop/0")
        XCTAssertTrue(imageURL.absoluteString.contains("maxWidth=1920"))
        XCTAssertTrue(imageURL.absoluteString.contains("tag=stamp"))
        XCTAssertFalse(imageURL.absoluteString.contains("fixture-token"))

        func subtitle(_ deliveryURL: String) throws -> MediaStreamInfo {
            let payload = """
                {"Index":4,"Type":"Subtitle","Codec":"ass","IsExternal":true,
                 "SupportsExternalStream":true,"DeliveryUrl":"\(deliveryURL)"}
                """
            return try JSONDecoder().decode(MediaStreamInfo.self, from: Data(payload.utf8))
        }
        let offered = try subtitle("/Videos/show/source/Subtitles/4/Stream.ass?Index=9")
        let local = try client.externalSubtitleURL(for: signedIn, itemID: "show", sourceID: "source", stream: offered)
        XCTAssertEqual(local.absoluteString, "https://jellyfin.example.net/proxy/Videos/show/source/Subtitles/4/Stream.ass")
        let foreign = try subtitle("https://foreign.example.net/Videos/show/source/Subtitles/4/Stream.ass")
        XCTAssertThrowsError(try client.externalSubtitleURL(for: signedIn, itemID: "show", sourceID: "source", stream: foreign)) {
            XCTAssertEqual($0 as? JellyfinError, .invalidMediaRoute)
        }
    }

    func testSubtitleRoutesNormalizeBothUUIDsAndRejectUnsafeAlternatives() throws {
        let server = try ServerAddress("https://media.example.net/proxy")
        let client = JellyfinClient(transport: JellyfinTransport())
        let signedIn = try account(server)
        var random = JellyfinPropertySeed(state: 0xb0f175)
        for trial in 0..<160 {
            let item = random.uuid(), source = random.uuid(), other = random.uuid()
            func render(_ id: String, hyphenated: Bool) -> String {
                hyphenated ? id.uppercased() : id.replacingOccurrences(of: "-", with: "")
            }
            let itemID = render(item, hyphenated: trial.isMultiple(of: 2))
            let sourceID = render(source, hyphenated: trial.isMultiple(of: 3))
            let offeredItem = render(item, hyphenated: !trial.isMultiple(of: 2))
            let offeredSource = render(source, hyphenated: !trial.isMultiple(of: 3))
            let route = "/Videos/\(offeredItem)/\(offeredSource)/Subtitles/4"
            let file = "/Stream.ass"
            func local(_ url: String) throws -> URL {
                let payload = #"{"Index":4,"Type":"Subtitle","Codec":"ass","IsExternal":true,"DeliveryUrl":"\#(url)"}"#
                let stream = try JSONDecoder().decode(MediaStreamInfo.self, from: Data(payload.utf8))
                return try client.externalSubtitleURL(for: signedIn, itemID: itemID, sourceID: sourceID, stream: stream)
            }
            let localURL = try local(route + "/\(random.integer(10_000))" + file)
            XCTAssertEqual(localURL.path, "/proxy/Videos/\(itemID)/\(sourceID)/Subtitles/4" + file)
            let strippedQuery = try local(route + "/0" + file + "?ApiKey=fixture-token")
            XCTAssertEqual(strippedQuery.path, "/proxy/Videos/\(itemID)/\(sourceID)/Subtitles/4" + file)
            XCTAssertNil(strippedQuery.query)
            XCTAssertFalse(strippedQuery.absoluteString.contains("fixture-token"))
            XCTAssertEqual(JellyfinUUID.normalized(item), JellyfinUUID.normalized(offeredItem))
            XCTAssertEqual(JellyfinUUID.normalized(source), JellyfinUUID.normalized(offeredSource))
            for invalid in [
                "/Videos/\(other)/\(offeredSource)/Subtitles/4" + file,
                "/Videos/\(offeredItem)/\(other)/Subtitles/4" + file,
                route + "/%2e%2e" + file,
                route + "/%252e%252e" + file,
                route + file + "?nested=%2566ixture-token",
                "https://viewer:fixture-token@media.example.net/proxy" + route + file,
            ] {
                XCTAssertThrowsError(try local(invalid)) {
                    XCTAssertEqual($0 as? JellyfinError, .invalidMediaRoute)
                }
            }
        }
        for invalid in ["", "xyz", String(repeating: "g", count: 32), "a0000000000-4000-8000-000000000000"] {
            XCTAssertNil(JellyfinUUID.normalized(invalid))
        }
    }

    @MainActor
    func testRepeatableRequestsRecoverFromTemporaryGatewayResponse() async throws {
        let count = RequestCount()
        let (server, _) = try makeClient { request in
            guard request.httpMethod == "GET" else { return Fixture(400) }
            return count.next() == 1 ? Fixture(502) : Fixture(200, "{}")
        }
        defer { unregister(server) }
        let request = URLRequest(url: try server.apiURL(["Items"]))
        let response = try await transport().send(request, within: server, byteLimit: 1_024)
        XCTAssertEqual(response.status, 200)
        XCTAssertEqual(count.value, 2)
    }

    @MainActor
    func testAuthenticationPostAndAdvisedDelayAreNotRepeated() async throws {
        let count = RequestCount()
        let (server, _) = try makeClient { request in
            _ = count.next()
            return request.httpMethod == "POST" ? Fixture(502) : Fixture(503, headers: ["Retry-After": "30"])
        }
        defer { unregister(server) }
        let transport = transport()
        var post = URLRequest(url: try server.apiURL(["Users", "AuthenticateByName"]))
        post.httpMethod = "POST"
        let failure = try await transport.send(post, within: server, byteLimit: 1_024)
        let retryAfter = try await transport.send(URLRequest(url: try server.apiURL(["Items"])), within: server, byteLimit: 1_024)
        XCTAssertEqual(failure.status, 502)
        XCTAssertEqual(retryAfter.status, 503)
        XCTAssertEqual(count.value, 2)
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

struct JellyfinPropertySeed {
    var state: UInt64

    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return state
    }

    mutating func integer(_ upperBound: Int) -> Int { Int((next() >> 32) % UInt64(upperBound)) }

    mutating func uuid() -> String {
        let first = next(), second = next()
        return String(format: "%08llx-%04llx-%04llx-%04llx-%012llx",
                      first >> 32, (first >> 16) & 0xffff, (first & 0x0fff) | 0x4000,
                      (second >> 48) & 0x3fff | 0x8000, second & 0xffffffffffff)
    }
}

private struct Fixture: Sendable {
    let code: Int
    let body: Data
    let headers: [String: String]

    init(_ code: Int, _ body: String = "", headers: [String: String] = [:]) {
        self.code = code
        self.body = Data(body.utf8)
        self.headers = headers
    }
}

private final class RequestCount: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func next() -> Int {
        lock.withLock {
            count += 1
            return count
        }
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
                                              headerFields: ["Content-Type": "application/json"].merging(fixture.headers) { _, provided in provided }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !fixture.body.isEmpty { client?.urlProtocol(self, didLoad: fixture.body) }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
