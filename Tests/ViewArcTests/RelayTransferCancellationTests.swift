import Foundation
import Network
import XCTest
@testable import ViewArc

final class RelayTransferCancellationTests: XCTestCase {
    func testDisabledDiagnosticDoesNotCarryATargetAddress() {
        let failure = RelayPlaybackFailure(stage: .source, reason: .externalRedirectDisabled)
        XCTAssertEqual(failure.diagnosticLine, "媒体流 · 外部媒体跳转已关闭")
        XCTAssertTrue(failure.message.contains("已关闭"))
        XCTAssertEqual(Mirror(reflecting: failure.reason).children.count, 0)
    }

    func testRateLimitingNeverTriggersAResign() {
        XCTAssertFalse(RelayTransfer.allowsResign(after: 429))
        XCTAssertFalse(RelayTransfer.allowsResign(after: 416))
        for status in [401, 403, 404, 410, 503] { XCTAssertTrue(RelayTransfer.allowsResign(after: status)) }
    }

    func testClientEOFStopsSuspendedUpstreamAndLeavesOtherClientAlone() throws {
        let relay = try startRelay()
        defer { relay.close() }
        let discarded = try openClient(relay)
        _ = try openClient(relay)

        let tasks = try relay.queue.sync {
            let first = try XCTUnwrap(relay.transfers.first?.task?.task)
            let second = try XCTUnwrap(relay.transfers.last?.task?.task)
            XCTAssertFalse(first === second)
            first.suspend()
            XCTAssertEqual(first.state, .suspended)
            discarded.connection.send(content: nil, contentContext: .finalMessage, isComplete: true,
                                      completion: .contentProcessed { _ in })
            return (first, second)
        }

        wait(for: [discarded.finished], timeout: 5)
        relay.queue.sync {
            XCTAssertTrue(tasks.0.state == .canceling || tasks.0.state == .completed)
            XCTAssertNil(relay.transfers.first?.task)
            XCTAssertEqual(tasks.1.state, .running)
            XCTAssertTrue(relay.transfers.last?.task?.task === tasks.1)
            XCTAssertTrue(relay.failures.isEmpty)
        }
    }

    func testInputAfterAcceptedHeaderStopsWaitingUpstreamWithoutReportingNetworkFailure() throws {
        let relay = try startRelay()
        defer { relay.close() }
        let client = try openClient(relay)
        let task = try relay.queue.sync { try XCTUnwrap(relay.transfers.first?.task?.task) }

        client.connection.send(content: Data([0x41]), completion: .contentProcessed { _ in })
        wait(for: [client.finished], timeout: 5)

        relay.queue.sync {
            XCTAssertTrue(task.state == .canceling || task.state == .completed)
            XCTAssertNil(relay.transfers.first?.task)
            XCTAssertTrue(relay.failures.isEmpty)
        }
    }

    private func startRelay() throws -> LoopbackRelay {
        let relay = try LoopbackRelay()
        let ready = expectation(description: "Both loopback listeners are ready")
        ready.expectedFulfillmentCount = 2
        relay.start(ready: ready)
        wait(for: [ready], timeout: 5)
        return relay
    }

    private func openClient(_ relay: LoopbackRelay) throws -> (connection: NWConnection, finished: XCTestExpectation) {
        let requested = expectation(description: "Relay has an active upstream task")
        // Either test can leave an unrelated request open until cleanup.
        let finished = XCTestExpectation(description: "Relay removed the closed client")
        let connection = try relay.open(requested: requested, finished: finished)
        wait(for: [requested], timeout: 5)
        return (connection, finished)
    }

    private final class LoopbackRelay: @unchecked Sendable {
        let queue = DispatchQueue(label: "app.viewarc.tests.relay-cancellation")
        private let local: NWListener
        private let origin: NWListener
        private lazy var upstream = RelayUpstream(queue: queue)
        private var clients: [NWConnection] = []
        private var stalledResponses: [NWConnection] = []
        private var callbacks: [(requested: XCTestExpectation, finished: XCTestExpectation)] = []
        private(set) var transfers: [RelayTransfer] = []
        private(set) var failures: [RelayPlaybackFailure] = []

        init() throws {
            func listener() throws -> NWListener {
                let parameters = NWParameters.tcp
                parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
                return try NWListener(using: parameters)
            }
            local = try listener()
            origin = try listener()
        }

        func start(ready: XCTestExpectation) {
            origin.newConnectionHandler = { [weak self] connection in
                guard let self else { connection.cancel(); return }
                // Keep the origin socket open with no headers or body until the client abandons it.
                self.stalledResponses.append(connection)
                connection.start(queue: self.queue)
            }
            local.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
            for listener in [origin, local] {
                listener.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
                listener.start(queue: queue)
            }
        }

        func open(requested: XCTestExpectation, finished: XCTestExpectation) throws -> NWConnection {
            try queue.sync {
                let port = try XCTUnwrap(local.port)
                callbacks.append((requested, finished))
                let connection = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
                connection.stateUpdateHandler = { [weak connection] state in
                    guard case .ready = state else { return }
                    let header = "GET /source.mp4 HTTP/1.1\r\nHost: 127.0.0.1:\(port.rawValue)\r\n\r\n"
                    connection?.send(content: Data(header.utf8), completion: .contentProcessed { _ in })
                }
                clients.append(connection)
                connection.start(queue: queue)
                return connection
            }
        }

        func close() {
            queue.sync {
                local.cancel()
                origin.cancel()
                for transfer in transfers { transfer.cancel() }
                upstream.close()
                for connection in clients + stalledResponses { connection.cancel() }
            }
        }

        private func accept(_ connection: NWConnection) {
            guard let port = origin.port, let localPort = local.port, !callbacks.isEmpty,
                  let target = URL(string: "http://127.0.0.1:\(port.rawValue)/source.mp4") else {
                connection.cancel()
                return
            }
            let callback = callbacks.removeFirst()
            let transfer = RelayTransfer(
                connection: connection, queue: queue, upstream: upstream, host: "127.0.0.1:\(localPort.rawValue)",
                resolvePath: { $0 == "/source.mp4" ? (target, false) : nil },
                authorizeURL: { $0 == target ? $0 : nil }, authorizeExternalURL: { _, _ in .rejected },
                mapHLSURL: { $0 }, allowHLSVariant: { _ in false }, authorizationHeader: "test",
                onFailure: { [weak self] in self?.failures.append($0) },
                onMilestone: { [queue] in
                    if case .requested = $0 { queue.async { callback.requested.fulfill() } }
                },
                finished: { callback.finished.fulfill() }
            )
            transfers.append(transfer)
            transfer.start()
        }
    }
}
