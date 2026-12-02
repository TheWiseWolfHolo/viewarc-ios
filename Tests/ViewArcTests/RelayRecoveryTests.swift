import Foundation
import Network
import ViewArcPlaybackCore
import XCTest
@testable import ViewArc

final class RelayRecoveryTests: XCTestCase {
    func testASecondRangeReusesTheRedirectAndResignsWhenItExpires() async throws {
        let fixture = try await start(.expireAfterFirstBody)
        defer { fixture.close() }

        let first = try await fixture.fetch(range: "bytes=0-9")
        let second = try await fixture.fetch(range: "bytes=2-9")
        XCTAssertEqual(first, Data([0, 1, 2, 3, 4, 5, 6, 7, 8, 9]))
        XCTAssertEqual(second, Data([2, 3, 4, 5, 6, 7, 8, 9]))

        fixture.queue.sync {
            XCTAssertEqual(fixture.originRequests, 2)
            XCTAssertEqual(fixture.cdnRequests, ["bytes=0-9", "bytes=2-9", "bytes=2-9"])
            XCTAssertEqual(fixture.cacheHits, 1)
            XCTAssertFalse(fixture.forwardedAuthorization)
            XCTAssertTrue(fixture.failures.isEmpty)
        }
    }

    func testTruncationContinuesAtTheFirstMissingByteWithoutChangingTheLocalHeader() async throws {
        let fixture = try await start(.truncateFirstBody)
        defer { fixture.close() }

        let body = try await fixture.fetch(range: "bytes=0-9")
        XCTAssertEqual(body, Data([0, 1, 2, 3, 4, 5, 6, 7, 8, 9]))

        fixture.queue.sync {
            XCTAssertEqual(fixture.originRequests, 2)
            XCTAssertEqual(fixture.cdnRequests, ["bytes=0-9", "bytes=4-9"])
            XCTAssertEqual(fixture.continuations, 1)
            XCTAssertFalse(fixture.forwardedAuthorization)
            XCTAssertTrue(fixture.failures.isEmpty)
        }
    }

    private func start(_ mode: Loopback.Mode) async throws -> Loopback {
        let fixture = try Loopback(mode: mode)
        let ready = expectation(description: "Synthetic origin and relay listen on loopback")
        ready.expectedFulfillmentCount = 2
        fixture.start(ready: ready)
        await fulfillment(of: [ready], timeout: 5)
        return fixture
    }

    private final class Loopback: @unchecked Sendable {
        enum Mode: Equatable { case expireAfterFirstBody, truncateFirstBody }

        let queue = DispatchQueue(label: "app.viewarc.tests.relay-recovery")
        let mode: Mode
        let origin: NWListener
        let relay: NWListener
        private lazy var upstream = RelayUpstream(queue: queue)
        private var transfers: [UUID: RelayTransfer] = [:]
        private var originConnections: [NWConnection] = []
        private var cache = DelegatedRedirectCache()
        private(set) var originRequests = 0
        private(set) var cdnRequests: [String] = []
        private(set) var forwardedAuthorization = false
        private(set) var cacheHits = 0
        private(set) var continuations = 0
        private(set) var failures: [RelayPlaybackFailure] = []

        init(mode: Mode) throws {
            self.mode = mode
            func listener() throws -> NWListener {
                let parameters = NWParameters.tcp
                parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
                return try NWListener(using: parameters)
            }
            origin = try listener()
            relay = try listener()
        }

        func start(ready: XCTestExpectation) {
            origin.newConnectionHandler = { [weak self] connection in
                guard let self else { connection.cancel(); return }
                self.originConnections.append(connection)
                connection.start(queue: self.queue)
                self.readOriginRequest(connection, received: Data())
            }
            relay.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
            for listener in [origin, relay] {
                listener.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
                listener.start(queue: queue)
            }
        }

        func fetch(range: String) async throws -> Data {
            let port = try queue.sync { try XCTUnwrap(relay.port?.rawValue) }
            let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/source.mp4"))
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 5
            let session = URLSession(configuration: configuration)
            defer { session.invalidateAndCancel() }
            var request = URLRequest(url: url)
            request.setValue(range, forHTTPHeaderField: "Range")
            let (data, response) = try await session.data(for: request)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 206)
            return data
        }

        func close() {
            queue.sync {
                origin.cancel()
                relay.cancel()
                for transfer in Array(transfers.values) { transfer.cancel() }
                upstream.close()
                for connection in originConnections { connection.cancel() }
            }
        }

        private func accept(_ connection: NWConnection) {
            guard let port = relay.port?.rawValue, let originPort = origin.port?.rawValue,
                  let target = URL(string: "http://127.0.0.1:\(originPort)/jellyfin.mp4") else {
                connection.cancel()
                return
            }
            let id = UUID()
            let transfer = RelayTransfer(
                connection: connection, queue: queue, upstream: upstream, host: "127.0.0.1:\(port)",
                resolvePath: { $0 == "/source.mp4" ? (target, true) : nil },
                authorizeURL: { $0 == target ? $0 : nil },
                authorizeExternalURL: { url, _ in
                    guard url.host == "127.0.0.1", url.port == Int(originPort), url.path == "/signed.mp4" else { return .rejected }
                    return .allowed(url: url, host: "127.0.0.1")
                },
                cachedRedirect: { [weak self] in self?.cache.validEntry() },
                storeRedirect: { [weak self] url, host in self?.cache.store(url: url, host: host) },
                invalidateRedirect: { [weak self] in self?.cache.invalidate($0) },
                mapHLSURL: { $0 }, allowHLSVariant: { _ in false }, authorizationHeader: "synthetic-jellyfin-auth",
                onFailure: { [weak self] in self?.failures.append($0) },
                onMilestone: { [weak self] in
                    if case .cachedRedirect = $0 { self?.cacheHits += 1 }
                    if case .resumed = $0 { self?.continuations += 1 }
                },
                finished: { [weak self] in self?.transfers.removeValue(forKey: id) }
            )
            transfers[id] = transfer
            transfer.start()
        }

        private func readOriginRequest(_ connection: NWConnection, received: Data) {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, complete, error in
                guard let self, error == nil else { connection.cancel(); return }
                let buffer = received + (data ?? Data())
                guard buffer.count <= 8192 else { connection.cancel(); return }
                if let header = String(data: buffer, encoding: .utf8), header.contains("\r\n\r\n") {
                    self.serve(header, on: connection)
                } else if !complete {
                    self.readOriginRequest(connection, received: buffer)
                }
            }
        }

        private func serve(_ header: String, on connection: NWConnection) {
            let lines = header.components(separatedBy: "\r\n")
            guard let request = lines.first, let rawPath = request.split(separator: " ").dropFirst().first,
                  let path = URLComponents(string: String(rawPath)), let port = origin.port?.rawValue else {
                connection.cancel()
                return
            }
            if path.path == "/jellyfin.mp4" {
                originRequests += 1
                send("302 Found", headers: ["Content-Length: 0", "Location: http://127.0.0.1:\(port)/signed.mp4?lease=\(originRequests)"], on: connection)
                return
            }
            if header.lowercased().contains("authorization:") { forwardedAuthorization = true }
            let range = lines.first(where: { $0.lowercased().hasPrefix("range:") })
                .map { String($0.dropFirst("Range:".count)).trimmingCharacters(in: .whitespaces) } ?? ""
            cdnRequests.append(range)
            let firstLease = path.queryItems?.first?.value == "1"
            if mode == .expireAfterFirstBody, firstLease, cdnRequests.count > 1 {
                send("403 Forbidden", headers: ["Content-Length: 0"], on: connection)
                return
            }
            let offset = Int(range.dropFirst("bytes=".count).prefix(while: { $0.isNumber })) ?? 0
            guard (0...9).contains(offset) else {
                send("416 Range Not Satisfiable", headers: ["Content-Length: 0"], on: connection)
                return
            }
            let headers = ["Content-Type: video/mp4", "ETag: \"fixture-media\"", "Content-Length: \(10 - offset)",
                           "Content-Range: bytes \(offset)-9/10"]
            let body = mode == .truncateFirstBody && firstLease ? Data([0, 1, 2, 3]) : Data((offset...9).map { UInt8($0) })
            send("206 Partial Content", headers: headers, body: body, on: connection)
        }

        private func send(_ status: String, headers: [String], body: Data = Data(), on connection: NWConnection) {
            let response = (["HTTP/1.1 \(status)", "Connection: close"] + headers + ["", ""]).joined(separator: "\r\n")
            connection.send(content: Data(response.utf8) + body, contentContext: .finalMessage, isComplete: true,
                            completion: .contentProcessed { _ in connection.cancel() })
        }
    }
}
