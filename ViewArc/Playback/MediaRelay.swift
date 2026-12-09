import Foundation
import Network
import ViewArcCore
import ViewArcPlaybackCore

// The player sees only local, per-session URLs. The relay owns every authenticated request.
final class MediaRelay: @unchecked Sendable {
    enum RelayError: Error { case unauthorizedTarget, listener, targetLimit }
    enum Milestone {
        case requested, responded, payload, rangeIgnored, cachedRedirect, resigned, resumed
        case directRequest(method: String, summary: String)
    }
    struct Binding: Sendable { let url: URL; let reconnected: Bool }

    private let queue = DispatchQueue(label: "app.viewarc.media-relay", qos: .userInitiated)
    private let authorization: PlaybackAuthorization
    private let mode: PlaybackMode
    private var captureCache: RelayByteCache?
    var audioLookaheadCache: RelayByteCache? { queue.sync { captureCache } }

    func setByteCaptureEnabled(_ enabled: Bool) {
        queue.sync {
            guard mode == .directPlay, !closed else { return }
            if enabled {
                if captureCache == nil { captureCache = RelayByteCache() }
            } else if let cache = captureCache {
                captureCache = nil
                cache.close()
            }
        }
    }
    private let allowsExternalMediaRedirects: Bool
    private let onFailure: @Sendable (RelayPlaybackFailure) -> Void
    private let capability = UUID().uuidString.lowercased()
    private var listener: NWListener?
    private var listenerID: UUID?
    private var listenerReady = false
    private var upstream: RelayUpstream?
    private var port: NWEndpoint.Port?
    private var entryPath: String?
    private var listenContinuations: [CheckedContinuation<Binding, Error>] = []
    private var initialURL: URL?
    private var alternatePortAllowed = false
    private var transfers: [UUID: RelayTransfer] = [:]
    private var targets: [String: URL] = [:]
    private var paths: [URL: String] = [:]
    private var delegatedRedirects = DelegatedRedirectCache()
    private var closed = false
    private var connectionCount = 0
    private var requestCount = 0
    private var firstDirectRequest: String?
    private var firstDirectGET: String?
    private var responseCount = 0
    private var payloadCount = 0
    private var ignoredRanges = 0
    private var cacheHits = 0
    private var resignCount = 0
    private var resumeCount = 0
    private var rateLimited = false

    init(authorization: PlaybackAuthorization, mode: PlaybackMode, allowsExternalMediaRedirects: Bool = true,
         onFailure: @escaping @Sendable (RelayPlaybackFailure) -> Void) {
        self.authorization = authorization
        self.mode = mode
        self.allowsExternalMediaRedirects = allowsExternalMediaRedirects
        self.onFailure = onFailure
    }

    deinit {
        let listener = listener
        let upstream = upstream
        let transfers = Array(transfers.values)
        let cache = captureCache
        queue.async {
            cache?.close()
            listener?.cancel()
            for transfer in transfers { transfer.cancel() }
            upstream?.close()
        }
    }

    func start(with url: URL) async throws -> URL {
        let binding: Binding = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    guard !self.closed, self.initialURL == nil else { continuation.resume(throwing: CancellationError()); return }
                    do {
                        guard self.authorizedURL(url) != nil else { throw RelayError.unauthorizedTarget }
                        self.initialURL = url
                        try self.bind(to: .any)
                        self.listenContinuations.append(continuation)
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
        return binding.url
    }

    func stop() {
        queue.async { self.teardown() }
    }

    func resumeListening() async throws -> Binding {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                guard !self.closed, let initialURL = self.initialURL else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if self.listenerReady {
                    do { continuation.resume(returning: Binding(url: try self.localURL(for: initialURL), reconnected: false)) }
                    catch { continuation.resume(throwing: error) }
                    return
                }
                self.listenContinuations.append(continuation)
                guard self.listener == nil else { return }
                self.alternatePortAllowed = self.port != nil
                do { try self.bind(to: self.port ?? .any) }
                catch { self.handleBindFailure(error as? NWError) }
            }
        }
    }

    private func bind(to port: NWEndpoint.Port) throws {
        let parameters = NWParameters.tcp
        (parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options)?.version = .v4
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: port)
        let listener = try NWListener(using: parameters)
        let id = UUID()
        listenerID = id
        self.listener = listener
        listener.stateUpdateHandler = { [weak self] state in self?.handle(state, listenerID: id) }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self, id == self.listenerID else { connection.cancel(); return }
            self.accept(connection)
        }
        listener.start(queue: queue)
    }

    func registerExternalResource(_ remoteURL: URL, allowsExternalRedirect: Bool = false) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    guard !self.closed, !allowsExternalRedirect,
                          RelayPlaybackFailure.Stage(resourceURL: remoteURL) == .subtitle else {
                        throw RelayError.unauthorizedTarget
                    }
                    continuation.resume(returning: try self.localURL(for: remoteURL))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func hasCachedRedirect() async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: self.delegatedRedirects.validEntry() != nil) }
        }
    }

    func diagnosticEvidence() async -> String {
        await withCheckedContinuation { continuation in
            queue.async {
                let listener = self.port == nil ? "未就绪" : "曾就绪"
                var details = "本机中继 \(listener) · 接入 \(self.connectionCount) · 已向服务器发起 \(self.requestCount) · 响应 \(self.responseCount) · 正文 \(self.payloadCount)"
                if self.cacheHits + self.resignCount + self.resumeCount > 0 {
                    details += " · 直链缓存 \(self.cacheHits) · 重签 \(self.resignCount) · 续传 \(self.resumeCount)"
                }
                if self.ignoredRanges > 0 { details += " · 未获分段响应 \(self.ignoredRanges)" }
                if let first = self.firstDirectRequest {
                    details += "\n原片请求 \(first)"
                    if let get = self.firstDirectGET, get != first { details += " · 首次 \(get)" }
                }
                continuation.resume(returning: details)
            }
        }
    }

    private func count(_ milestone: Milestone) {
        switch milestone {
        case .requested: requestCount += 1
        case let .directRequest(method, summary):
            if firstDirectRequest == nil { firstDirectRequest = summary }
            if method == "GET", firstDirectGET == nil { firstDirectGET = summary }
        case .responded: responseCount += 1
        case .payload: payloadCount += 1
        case .rangeIgnored: ignoredRanges += 1
        case .cachedRedirect: cacheHits += 1
        case .resigned: resignCount += 1
        case .resumed: resumeCount += 1
        }
    }

    private func teardown() {
        guard !closed else { return }
        closed = true
        captureCache?.close()
        captureCache = nil
        unbind()
        completeBind(.failure(CancellationError()))
        upstream?.close()
        upstream = nil
        targets.removeAll()
        paths.removeAll()
        delegatedRedirects = DelegatedRedirectCache()
    }

    private func unbind() {
        listenerID = nil
        listenerReady = false
        listener?.cancel()
        listener = nil
        let activeTransfers = Array(transfers.values)
        transfers.removeAll()
        for transfer in activeTransfers { transfer.cancel() }
    }

    private func handle(_ state: NWListener.State, listenerID: UUID) {
        guard !closed, listenerID == self.listenerID else { return }
        switch state {
        case .ready:
            do {
                guard let listeningPort = listener?.port, let initialURL else { throw RelayError.listener }
                let reconnected = port != nil
                port = listeningPort
                if upstream == nil { upstream = RelayUpstream(queue: queue) }
                let local = try localURL(for: initialURL)
                entryPath = local.path
                listenerReady = true
                alternatePortAllowed = false
                completeBind(.success(Binding(url: local, reconnected: reconnected)))
            } catch {
                handleBindFailure(error as? NWError)
            }
        case let .waiting(error), let .failed(error):
            handleBindFailure(error)
        case .cancelled:
            handleBindFailure(nil)
        default:
            break
        }
    }

    private func handleBindFailure(_ error: NWError?) {
        unbind()
        guard !listenContinuations.isEmpty else { return }
        if alternatePortAllowed {
            alternatePortAllowed = false
            do { try bind(to: .any); return }
            catch { reportListenerFailure(error as? NWError) }
        } else {
            reportListenerFailure(error)
        }
        completeBind(.failure(RelayError.listener))
    }

    private func completeBind(_ result: Result<Binding, any Error>) {
        let waiting = listenContinuations
        listenContinuations.removeAll()
        for continuation in waiting { continuation.resume(with: result) }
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
        let allowedExtensions = ["m3u8", "m3u", "mp4", "mov", "m4v", "mkv", "webm", "ts", "m4s", "aac", "mp3",
                                 "vtt", "webvtt", "srt", "subrip", "ass", "ssa", "sub", "sup", "pgssub", "smi", "lrc"]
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
        guard !closed, !rateLimited, listenerReady, let port, let upstream else {
            connection.cancel()
            return
        }
        connectionCount += 1
        guard case let .hostPort(host, _) = connection.endpoint, host == NWEndpoint.Host("127.0.0.1") else {
            onFailure(RelayPlaybackFailure(stage: .loopback, reason: .localEndpointRejected))
            connection.cancel()
            return
        }
        guard transfers.count < 64 else {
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
            cachedRedirect: { [weak self] in self?.delegatedRedirects.validEntry() },
            storeRedirect: { [weak self] url, host in self?.delegatedRedirects.store(url: url, host: host) },
            invalidateRedirect: { [weak self] url in self?.delegatedRedirects.invalidate(url) },
            canStartRequest: { [weak self] in self?.rateLimited == false },
            mapHLSURL: { [weak self] url in
                guard let self else { throw RelayError.listener }
                return try self.localURL(for: url)
            },
            allowHLSVariant: { [mode] in mode != .remux || HLSPlaylist.preservesStreamCopy($0) },
            authorizationHeader: authorization.headerValue,
            byteCaptureCache: { [weak self] in self?.captureCache },
            onFailure: { [weak self, onFailure] failure in
                if failure.reason == .upstreamHTTP(429), failure.stage != .subtitle { self?.rateLimited = true }
                onFailure(failure)
            },
            onMilestone: { [weak self] in self?.count($0) },
            finished: { [weak self] in self?.transfers.removeValue(forKey: id) }
        )
        transfers[id] = transfer
        transfer.start()
    }
}
