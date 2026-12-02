import Foundation
import Network
import ViewArcCore

// The player sees only local, per-session URLs. The relay owns every authenticated request.
final class MediaRelay: @unchecked Sendable {
    enum RelayError: Error { case unauthorizedTarget, listener, targetLimit }
    enum Milestone { case requested, responded, payload, rangeIgnored }

    private let queue = DispatchQueue(label: "app.viewarc.media-relay")
    private let authorization: PlaybackAuthorization
    private let mode: PlaybackMode
    private let allowsExternalMediaRedirects: Bool
    private let onFailure: @Sendable (RelayPlaybackFailure) -> Void
    private let capability = UUID().uuidString.lowercased()
    private var listener: NWListener?
    private var upstream: RelayUpstream?
    private var port: NWEndpoint.Port?
    private var entryPath: String?
    private var startContinuation: CheckedContinuation<URL, Error>?
    private var transfers: [UUID: RelayTransfer] = [:]
    private var targets: [String: URL] = [:]
    private var paths: [URL: String] = [:]
    private var closed = false
    private var connectionCount = 0
    private var requestCount = 0
    private var responseCount = 0
    private var payloadCount = 0
    private var ignoredRanges = 0

    init(authorization: PlaybackAuthorization, mode: PlaybackMode, allowsExternalMediaRedirects: Bool = true,
         onFailure: @escaping @Sendable (RelayPlaybackFailure) -> Void) {
        self.authorization = authorization
        self.mode = mode
        self.allowsExternalMediaRedirects = allowsExternalMediaRedirects
        self.onFailure = onFailure
    }

    func start(with url: URL) async throws -> URL {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    guard !self.closed else { continuation.resume(throwing: CancellationError()); return }
                    do {
                        guard self.authorizedURL(url) != nil else { throw RelayError.unauthorizedTarget }
                        let parameters = NWParameters.tcp
                        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
                        let listener = try NWListener(using: parameters)
                        self.listener = listener
                        self.startContinuation = continuation
                        listener.stateUpdateHandler = { [weak self] state in self?.handle(state, initialURL: url) }
                        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
                        listener.start(queue: self.queue)
                    } catch RelayError.unauthorizedTarget {
                        self.onFailure(RelayPlaybackFailure(stage: RelayPlaybackFailure.Stage(resourceURL: url), reason: .rejectedInitialSource))
                        continuation.resume(throwing: RelayError.unauthorizedTarget)
                    } catch {
                        self.reportListenerFailure(error as? NWError)
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            stop()
        }
    }

    func stop() {
        queue.async { self.teardown() }
    }

    func diagnosticEvidence() async -> String {
        await withCheckedContinuation { continuation in
            queue.async {
                let listener = self.port == nil ? "未就绪" : "曾就绪"
                let details = "本机中继 \(listener) · 接入 \(self.connectionCount) · 已向服务器发起 \(self.requestCount) · 响应 \(self.responseCount) · 正文 \(self.payloadCount)"
                continuation.resume(returning: self.ignoredRanges == 0 ? details : "\(details) · 未获分段响应 \(self.ignoredRanges)")
            }
        }
    }

    private func count(_ milestone: Milestone) {
        switch milestone {
        case .requested: requestCount += 1
        case .responded: responseCount += 1
        case .payload: payloadCount += 1
        case .rangeIgnored: ignoredRanges += 1
        }
    }

    private func teardown() {
        guard !closed else { return }
        closed = true
        listener?.cancel()
        listener = nil
        startContinuation?.resume(throwing: CancellationError())
        startContinuation = nil
        let activeTransfers = Array(transfers.values)
        transfers.removeAll()
        for transfer in activeTransfers { transfer.cancel() }
        upstream?.close()
        upstream = nil
        targets.removeAll()
        paths.removeAll()
    }

    private func handle(_ state: NWListener.State, initialURL: URL) {
        guard !closed else { return }
        switch state {
        case .ready:
            guard let continuation = startContinuation else { return }
            startContinuation = nil
            do {
                guard let listeningPort = listener?.port else { throw RelayError.listener }
                port = listeningPort
                upstream = RelayUpstream(queue: queue)
                let local = try localURL(for: initialURL)
                entryPath = local.path
                continuation.resume(returning: local)
            } catch {
                reportListenerFailure(error as? NWError)
                continuation.resume(throwing: error)
                teardown()
            }
        case let .waiting(error), let .failed(error):
            reportListenerFailure(error)
            startContinuation?.resume(throwing: RelayError.listener)
            startContinuation = nil
            teardown()
        case .cancelled:
            reportListenerFailure(nil)
            startContinuation?.resume(throwing: RelayError.listener)
            startContinuation = nil
            teardown()
        default:
            break
        }
    }

    private func reportListenerFailure(_ error: NWError?) {
        onFailure(RelayPlaybackFailure(stage: .loopback, reason: .listener(error.map(RelayPlaybackFailure.NetworkCode.init))))
    }

    private func localURL(for target: URL) throws -> URL {
        guard let port, let remote = authorizedURL(target) else { throw RelayError.unauthorizedTarget }
        if let path = paths[remote], let local = URL(string: "http://127.0.0.1:\(port.rawValue)\(path)") {
            return local
        }
        guard targets.count < 60_000 else { throw RelayError.targetLimit }
        let extensionName = remote.pathExtension.lowercased()
        let allowedExtensions = ["m3u8", "m3u", "mp4", "mov", "m4v", "ts", "m4s", "aac", "vtt", "mp3", "webvtt"]
        let suffix = allowedExtensions.contains(extensionName) ? ".\(extensionName)" : ""
        let path = "/\(capability)/\(UUID().uuidString.lowercased())\(suffix)"
        guard let local = URL(string: "http://127.0.0.1:\(port.rawValue)\(path)") else {
            throw RelayError.listener
        }
        targets[path] = remote
        paths[remote] = path
        return local
    }

    private func authorizedURL(_ target: URL) -> URL? {
        guard authorization.permits(target), mode != .remux || HLSPlaylist.preservesStreamCopy(target),
              var parts = URLComponents(url: target, resolvingAgainstBaseURL: false),
              parts.user == nil, parts.password == nil, parts.fragment == nil else { return nil }
        if let original = parts.queryItems {
            let safeItems = original.filter { !ServerAddress.isCredentialQuery($0.name) }
            if safeItems.count != original.count { parts.queryItems = safeItems.isEmpty ? nil : safeItems }
        }
        return parts.url
    }

    private func accept(_ connection: NWConnection) {
        guard !closed, let port, let upstream else {
            connection.cancel()
            return
        }
        connectionCount += 1
        guard case let .hostPort(host, _) = connection.endpoint, host == NWEndpoint.Host("127.0.0.1") else {
            onFailure(RelayPlaybackFailure(stage: .loopback, reason: .localEndpointRejected))
            connection.cancel()
            return
        }
        guard transfers.count < 24 else {
            onFailure(RelayPlaybackFailure(stage: .loopback, reason: .localConnectionLimit))
            connection.cancel()
            return
        }
        let id = UUID()
        let transfer = RelayTransfer(
            connection: connection,
            queue: queue,
            upstream: upstream,
            host: "127.0.0.1:\(port.rawValue)",
            resolvePath: { [weak self] path in
                guard let self, let url = self.targets[path] else { return nil }
                return (url, self.mode == .directPlay && path == self.entryPath)
            },
            authorizeURL: { [weak self] in self?.authorizedURL($0) },
            authorizeExternalURL: { [authorization, allowsExternalMediaRedirects] url, delegatedHost in
                guard let host = URLComponents(url: authorization.server.url, resolvingAgainstBaseURL: false)?.percentEncodedHost else {
                    return .rejected
                }
                return ExternalMediaRedirect.evaluate(url, jellyfinHost: host,
                                                      allowsExternalMediaRedirects: allowsExternalMediaRedirects,
                                                      delegatedHost: delegatedHost,
                                                      containsJellyfinCredential: authorization.containsCredential(in:))
            },
            mapHLSURL: { [weak self] url in
                guard let self else { throw RelayError.listener }
                return try self.localURL(for: url)
            },
            allowHLSVariant: { [mode] in mode != .remux || HLSPlaylist.preservesStreamCopy($0) },
            authorizationHeader: authorization.headerValue,
            onFailure: onFailure,
            onMilestone: { [weak self] in self?.count($0) },
            finished: { [weak self] in self?.transfers.removeValue(forKey: id) }
        )
        transfers[id] = transfer
        transfer.start()
    }
}
