import Foundation
import Network
import ViewArcPlaybackCore

// Mutable state, Network callbacks, and the URLSession delegate share one serial queue.
final class RelayTransfer: @unchecked Sendable {
    enum Redirect {
        case sameOrigin(URLRequest)
        case anonymous(URLRequest)
        case rejected
    }

    static func allowsResign(after status: Int) -> Bool { [401, 403, 404, 410, 503].contains(status) }

    private let connection: NWConnection
    private let queue: DispatchQueue
    private let upstream: RelayUpstream
    private let host: String
    private let resolvePath: (String) -> (url: URL, allowsExternalRedirect: Bool)?
    private let authorizeURL: (URL) -> URL?
    private let authorizeExternalURL: (URL, String?) -> ExternalMediaRedirect.Decision
    private let cachedRedirect: () -> DelegatedRedirectCache.Entry?
    private let storeRedirect: (URL, String) -> Void
    private let invalidateRedirect: (URL) -> Void
    private let canStartRequest: () -> Bool
    private let mapHLSURL: (URL) throws -> URL
    private let allowHLSVariant: (URL) -> Bool
    private let authorizationHeader: String
    private let byteCaptureCache: () -> RelayByteCache?
    private let onFailure: @Sendable (RelayPlaybackFailure) -> Void
    private let onMilestone: (MediaRelay.Milestone) -> Void
    private let finished: () -> Void
    private(set) var task: RelayUpstream.ActiveRequest?
    private var responseURL: URL?
    private var headerBytes = Data()
    private var playlist: Data?
    private var pendingBytes = 0
    private var suspended = false
    private var closing = false
    private var closed = false
    private var sentHeader = false
    private var method = "GET"
    private var byteRange: String?
    private var redirects = 0
    private var rejectedRedirect = false
    private var didStartRequest = false
    private var stage = RelayPlaybackFailure.Stage.loopback
    private var reportedPayload = false
    private var unexpectedContent = false
    private var allowsExternalRedirect = false
    private var delegatedMediaHost: String?
    private var delegatedURL: URL?
    private var usesAnonymousSession: Bool { delegatedMediaHost != nil }
    private var originURL: URL?
    private var retryCount = 0
    private var resume: ProgressiveMediaRange.Resume?
    private var resumeEndpoint: URL?
    private var remainingProgressiveBytes: Int64?
    private var pendingAnonymousHeader: (status: Int, headers: [String: String])?
    private var anonymousPrefix = Data()
    private var canCaptureAudioBytes = false
    private var pendingCacheResponse: (cache: RelayByteCache, coverage: ProgressiveMediaRange.ByteCoverage,
                                       endpoint: URL, response: HTTPURLResponse)?
    private var cacheWriter: (cache: RelayByteCache, id: UUID)?
    private var captureCache: RelayByteCache? { canCaptureAudioBytes ? byteCaptureCache() : nil }
    private let playlistLimit = 8 * 1024 * 1024
    private let pendingByteLimit = 48 * 1024 * 1024

    init(
        connection: NWConnection,
        queue: DispatchQueue,
        upstream: RelayUpstream,
        host: String,
        resolvePath: @escaping (String) -> (url: URL, allowsExternalRedirect: Bool)?,
        authorizeURL: @escaping (URL) -> URL?,
        authorizeExternalURL: @escaping (URL, String?) -> ExternalMediaRedirect.Decision,
        cachedRedirect: @escaping () -> DelegatedRedirectCache.Entry? = { nil },
        storeRedirect: @escaping (URL, String) -> Void = { _, _ in },
        invalidateRedirect: @escaping (URL) -> Void = { _ in },
        canStartRequest: @escaping () -> Bool = { true },
        mapHLSURL: @escaping (URL) throws -> URL,
        allowHLSVariant: @escaping (URL) -> Bool,
        authorizationHeader: String,
        byteCaptureCache: @escaping () -> RelayByteCache? = { nil },
        onFailure: @escaping @Sendable (RelayPlaybackFailure) -> Void,
        onMilestone: @escaping (MediaRelay.Milestone) -> Void,
        finished: @escaping () -> Void
    ) {
        self.connection = connection
        self.queue = queue
        self.upstream = upstream
        self.host = host
        self.resolvePath = resolvePath
        self.authorizeURL = authorizeURL
        self.authorizeExternalURL = authorizeExternalURL
        self.cachedRedirect = cachedRedirect
        self.storeRedirect = storeRedirect
        self.invalidateRedirect = invalidateRedirect
        self.canStartRequest = canStartRequest
        self.mapHLSURL = mapHLSURL
        self.allowHLSVariant = allowHLSVariant
        self.authorizationHeader = authorizationHeader
        self.byteCaptureCache = byteCaptureCache
        self.onFailure = onFailure
        self.onMilestone = onMilestone
        self.finished = finished
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready: self?.receiveHeader()
            case let .failed(error):
                self?.recordLocalFailureBeforeRequest(error)
                self?.cancel()
            case .cancelled: self?.cancel()
            default: break
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 8) { [weak self] in
            guard let self, !self.didStartRequest else { return }
            if !self.closing, !self.closed { self.record(.localHeaderTimeout, stage: .loopback) }
            self.cancel()
        }
    }

    func cancel() {
        guard !closed else { return }
        closed = true
        if let cacheWriter, captureCache === cacheWriter.cache { cacheWriter.cache.endResponse(cacheWriter.id) }
        cancelUpstream()
        connection.stateUpdateHandler = nil
        connection.cancel()
        finished()
    }

    private func cancelUpstream() {
        guard let task else { return }
        self.task = nil
        suspended = false
        upstream.cancel(task)
    }

    private func receiveHeader() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, complete, error in
            guard let self, !self.closed else { return }
            if let error {
                self.recordLocalFailureBeforeRequest(error)
                self.cancel()
                return
            }
            if let data { self.headerBytes.append(data) }
            if self.headerBytes.count > 16 * 1024 { self.rejectLocal(431); return }
            if let end = self.headerBytes.range(of: Data([13, 10, 13, 10])) {
                guard end.upperBound == self.headerBytes.endIndex,
                      let text = String(data: self.headerBytes[..<end.lowerBound], encoding: .utf8) else {
                    self.rejectLocal(400)
                    return
                }
                self.headerBytes.removeAll()
                self.handleRequest(text, inputComplete: complete)
            } else if complete {
                self.cancel()
            } else {
                self.receiveHeader()
            }
        }
    }

    private func watchClientInput() {
        // The loopback protocol accepts one request with no body per connection.
        // Read EOF independently of upstream progress or back-pressure on local writes.
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self] data, _, complete, error in
            guard let self, !self.closed else { return }
            if complete || error != nil || data?.isEmpty == false {
                self.cancel()
            } else {
                self.watchClientInput()
            }
        }
    }

    private func handleRequest(_ raw: String, inputComplete: Bool) {
        guard canStartRequest() else { cancel(); return }
        var lines = raw.components(separatedBy: "\r\n")
        let first = lines.removeFirst().split(separator: " ")
        guard first.count == 3, first[2] == "HTTP/1.1" || first[2] == "HTTP/1.0" else { rejectLocal(400); return }
        let requestMethod = String(first[0])
        guard requestMethod == "GET" || requestMethod == "HEAD" else { rejectLocal(405); return }
        var hostHeader: String?
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { rejectLocal(400); return }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            switch line[..<colon].lowercased() {
            case "host":
                guard hostHeader == nil else { rejectLocal(400); return }
                hostHeader = value
            case "range":
                guard byteRange == nil, value.count < 64,
                      value.range(of: #"^bytes=(?:[0-9]+-[0-9]*|-[0-9]+)$"#, options: .regularExpression) != nil else {
                    rejectLocal(416)
                    return
                }
                byteRange = value
            case "transfer-encoding":
                rejectLocal(400)
                return
            case "content-length" where value != "0":
                rejectLocal(400)
                return
            default:
                break
            }
        }
        guard hostHeader == host, let target = resolvePath(String(first[1])), let remote = authorizeURL(target.url) else {
            rejectLocal(404)
            return
        }
        method = requestMethod
        stage = .init(resourceURL: remote)
        allowsExternalRedirect = target.allowsExternalRedirect && stage == .source
        canCaptureAudioBytes = target.allowsExternalRedirect && method == "GET"
        originURL = remote
        didStartRequest = true
        onMilestone(.requested)
        if allowsExternalRedirect, let entry = cachedRedirect(),
           case let .allowed(url, host) = authorizeExternalURL(entry.url, entry.host) {
            delegatedMediaHost = host
            delegatedURL = url
            onMilestone(.cachedRedirect)
            task = upstream.start(makeAnonymousRequest(url), for: self, anonymous: true)
        } else {
            let request = makeRequest(remote)
            if allowsExternalRedirect { recordDirectRequest(request) }
            task = upstream.start(request, for: self)
        }
        if !inputComplete { watchClientInput() }
    }

    private var requestedRange: String? { sentHeader ? resume?.range : byteRange }

    private func recordDirectRequest(_ request: URLRequest) {
        guard let method = request.httpMethod, method == "GET" || method == "HEAD",
              let url = request.url else { return }
        let parts = url.pathComponents.suffix(3)
        let endpoint = url.lastPathComponent.lowercased()
        guard parts.count == 3, parts.first?.lowercased() == "videos",
              ["stream", "stream.mp4", "stream.m4v", "stream.mov"].contains(endpoint) else { return }
        let itemID = parts[parts.index(after: parts.startIndex)]
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let mediaSourceID = query.first { $0.name.caseInsensitiveCompare("MediaSourceId") == .orderedSame }?.value
        let source = mediaSourceID.map {
            $0.caseInsensitiveCompare(itemID) == .orderedSame ? "片源 ID 与条目 ID 相同" : "片源 ID 与条目 ID 不同"
        } ?? "未指定片源 ID"
        let range = request.value(forHTTPHeaderField: "Range") ?? "无"
        onMilestone(.directRequest(method: method, summary: "\(method) /\(endpoint) · Range \(range) · \(source)"))
    }

    private func makeAnonymousRequest(_ url: URL) -> URLRequest {
        ExternalMediaRedirect.request(to: url, method: method, byteRange: requestedRange)
    }

    private func makeRequest(_ url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        let playlistExtension = ["m3u8", "m3u"].contains(url.pathExtension.lowercased())
        // Jellyfin exposes HEAD on master playlists but some variant routes only accept GET.
        request.httpMethod = playlistExtension ? "GET" : method
        request.setValue(authorizationHeader, forHTTPHeaderField: "X-Emby-Authorization")
        request.setValue(authorizationHeader, forHTTPHeaderField: "Authorization")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if !playlistExtension {
            request.setValue(requestedRange, forHTTPHeaderField: "Range")
        }
        return request
    }

    func redirect(to request: URLRequest, status: Int) -> Redirect {
        guard !closed, !closing, canStartRequest() else { return .rejected }
        guard redirects < 5 else {
            rejectedRedirect = true
            record(.redirectLimit(status: status))
            return .rejected
        }
        guard let candidate = request.url else { return rejectRedirect(.redirectRejected(status: status)) }
        if !usesAnonymousSession, let url = authorizeURL(candidate) {
            let destinationStage = RelayPlaybackFailure.Stage(resourceURL: url)
            if destinationStage != .source { allowsExternalRedirect = false }
            if stage == .source { stage = destinationStage }
            redirects += 1
            return .sameOrigin(makeRequest(url))
        }
        guard allowsExternalRedirect else { return rejectRedirect(.redirectRejected(status: status)) }
        switch authorizeExternalURL(candidate, delegatedMediaHost) {
        case .rejected:
            return rejectRedirect(.redirectRejected(status: status))
        case .disabled:
            return rejectRedirect(.externalRedirectDisabled)
        case let .allowed(url, host):
            redirects += 1
            delegatedMediaHost = host
            delegatedURL = url
            return .anonymous(makeAnonymousRequest(url))
        }
    }

    private func rejectRedirect(_ reason: RelayPlaybackFailure.Reason) -> Redirect {
        rejectedRedirect = true
        record(reason)
        return .rejected
    }

    func setAnonymousTask(_ task: RelayUpstream.ActiveRequest) {
        self.task = task
        onMilestone(.requested)
    }

    func receive(_ response: URLResponse) -> URLSession.ResponseDisposition {
        guard !closed, !closing else { return .cancel }
        guard let response = response as? HTTPURLResponse,
              let url = response.url, permitsResponse(from: url) else {
            record(.invalidUpstreamResponse)
            fail(502)
            return .cancel
        }
        onMilestone(.responded)
        guard response.statusCode == 200 || response.statusCode == 206 else {
            let serverRequestedDelay = response.value(forHTTPHeaderField: "Retry-After") != nil
            if !serverRequestedDelay, Self.allowsResign(after: response.statusCode),
               usesAnonymousSession, retryOrigin() { return .cancel }
            if !serverRequestedDelay, [502, 503, 504].contains(response.statusCode), retryBeforeHeaders() { return .cancel }
            if !rejectedRedirect { record(.upstreamHTTP(response.statusCode)) }
            let forwardedStatuses: Set<Int> = [401, 403, 404, 410, 416, 429, 503]
            fail(forwardedStatuses.contains(response.statusCode) ? response.statusCode : 502)
            return .cancel
        }
        responseURL = url
        let mime = response.mimeType?.lowercased() ?? ""
        let isPlaylist = ["m3u8", "m3u"].contains(url.pathExtension.lowercased()) ||
            ["application/vnd.apple.mpegurl", "application/x-mpegurl", "audio/mpegurl", "audio/x-mpegurl"].contains(mime)
        if isPlaylist { captureCache?.markUnsupportedTransport() }
        if isPlaylist, usesAnonymousSession {
            record(.externalPlaylist)
            fail(502)
            return .cancel
        }
        if isPlaylist, stage != .subtitle { stage = .playlist }
        if sentHeader, let resume {
            guard let endpoint = endpoint(for: url), let resumeEndpoint,
                  endpoint == resumeEndpoint || (usesAnonymousSession && RelayByteCache.matchesExceptForHost(resumeEndpoint, endpoint)),
                  !isPlaylist, RelayPlaybackFailure.UnexpectedContent(mime: mime) == nil,
                  resume.accepts(status: response.statusCode, contentRange: response.value(forHTTPHeaderField: "Content-Range"),
                                 contentLength: response.value(forHTTPHeaderField: "Content-Length"),
                                 eTag: response.value(forHTTPHeaderField: "ETag"),
                                 contentEncoding: response.value(forHTTPHeaderField: "Content-Encoding")) else {
                record(.progressiveRange(.mismatchedOffset))
                fail(502)
                return .cancel
            }
            if let delegatedURL, let delegatedMediaHost { storeRedirect(delegatedURL, delegatedMediaHost) }
            onMilestone(.resumed)
            return .allow
        }
        if response.statusCode == 200, stage != .subtitle,
           let content = RelayPlaybackFailure.UnexpectedContent(mime: mime) {
            unexpectedContent = true
            record(.unexpectedContent(content))
            if !isPlaylist {
                fail(502)
                return .cancel
            }
        } else if response.statusCode == 200, !isPlaylist, method == "GET", byteRange != nil {
            onMilestone(.rangeIgnored)
        }
        if isPlaylist {
            guard response.statusCode == 200 else {
                record(.upstreamHTTP(response.statusCode))
                fail(502)
                return .cancel
            }
            guard response.expectedContentLength <= Int64(playlistLimit) else {
                record(.playlist(.sizeLimit))
                fail(502)
                return .cancel
            }
            if method == "HEAD" {
                sendHeader(status: 200, headers: ["Content-Type": "application/vnd.apple.mpegurl"])
                finishResponse()
                return .cancel
            } else {
                playlist = Data()
            }
        } else {
            var headers: [String: String] = [:]
            // Only the main DirectPlay file is eligible for external delegation or progressive range validation.
            if allowsExternalRedirect, method == "GET" {
                let result = ProgressiveMediaRange.contentLength(
                    status: response.statusCode, requestedRange: byteRange,
                    contentRange: response.value(forHTTPHeaderField: "Content-Range"),
                    contentLength: response.value(forHTTPHeaderField: "Content-Length"),
                    contentEncoding: response.value(forHTTPHeaderField: "Content-Encoding")
                )
                switch result {
                case let .success(length): remainingProgressiveBytes = length
                case let .failure(failure):
                    record(.progressiveRange(failure))
                    fail(502)
                    return .cancel
                }
            }
            for key in ["Content-Type", "Content-Range", "Accept-Ranges"] {
                if let value = response.value(forHTTPHeaderField: key), value.utf8.count <= 512,
                   !value.contains("\r"), !value.contains("\n") {
                    headers[key] = value
                }
            }
            let encoding = response.value(forHTTPHeaderField: "Content-Encoding")?.lowercased()
            if let cache = captureCache, stage == .source, RelayPlaybackFailure.UnexpectedContent(mime: mime) == nil,
               let coverage = ProgressiveMediaRange.cacheCoverage(status: response.statusCode, requestedRange: byteRange,
                                                                    contentRange: headers["Content-Range"],
                                                                    contentLength: response.value(forHTTPHeaderField: "Content-Length"),
                                                                    expectedLength: response.expectedContentLength, contentEncoding: encoding),
               let endpoint = endpoint(for: url) {
                pendingCacheResponse = (cache, coverage, endpoint, response)
            }
            if allowsExternalRedirect, method == "GET", !unexpectedContent {
                let responseLength = remainingProgressiveBytes ?? response.expectedContentLength
                resume = ProgressiveMediaRange.Resume(status: response.statusCode, contentRange: headers["Content-Range"],
                                                     length: responseLength, eTag: response.value(forHTTPHeaderField: "ETag"),
                                                     contentEncoding: encoding)
                if let resume {
                    remainingProgressiveBytes = resume.remaining
                    resumeEndpoint = endpoint(for: url)
                }
            }
            if let remainingProgressiveBytes {
                headers["Content-Length"] = String(remainingProgressiveBytes)
            } else if response.expectedContentLength >= 0, encoding == nil || encoding == "identity" {
                headers["Content-Length"] = String(response.expectedContentLength)
            }
            if usesAnonymousSession, method == "GET" {
                pendingAnonymousHeader = (response.statusCode, headers)
            } else {
                sendHeader(status: response.statusCode, headers: headers)
            }
        }
        return .allow
    }

    private func permitsResponse(from url: URL) -> Bool {
        if let delegatedMediaHost {
            if case .allowed = authorizeExternalURL(url, delegatedMediaHost) { return true }
            return false
        }
        return authorizeURL(url) != nil
    }

    private func endpoint(for url: URL) -> URL? {
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.query = nil
        return components?.url
    }

    func receive(_ data: Data) {
        guard !closed, !closing, method != "HEAD" else { return }
        if let remainingProgressiveBytes {
            guard Int64(data.count) <= remainingProgressiveBytes else {
                record(.progressiveRange(.mismatchedLength))
                fail(502)
                return
            }
            self.remainingProgressiveBytes = remainingProgressiveBytes - Int64(data.count)
        }
        if pendingAnonymousHeader != nil {
            guard data.count <= pendingByteLimit - anonymousPrefix.count else {
                record(.bufferLimit)
                fail(502)
                return
            }
            anonymousPrefix.append(data)
            transferAnonymousPrefix(isComplete: false)
            return
        }
        if let buffered = playlist {
            guard data.count <= playlistLimit - buffered.count else {
                record(.playlist(.sizeLimit))
                fail(502)
                return
            }
            playlist?.append(data)
        } else {
            guard data.count <= pendingByteLimit - pendingBytes else {
                record(.bufferLimit)
                cancel()
                return
            }
            sendMediaBytes(data)
        }
    }

    func completed(_ error: Error?) {
        task = nil
        suspended = false
        guard !closed, !closing else { return }
        if let error {
            if let code = (error as? URLError)?.code,
               [.networkConnectionLost, .timedOut, .cannotConnectToHost].contains(code),
               retryOrigin() || retryBeforeHeaders() { return }
            if !rejectedRedirect {
                let code = (error as NSError).code
                record(.upstreamNetwork(urlErrorCode: (error as? URLError)?.code.rawValue, code: code))
            }
            if sentHeader { cancel() } else { fail(502) }
            return
        }
        if let remainingProgressiveBytes, remainingProgressiveBytes != 0 {
            if retryOrigin() { return }
            record(.progressiveRange(.mismatchedLength))
            fail(502)
            return
        }
        if pendingAnonymousHeader != nil {
            transferAnonymousPrefix(isComplete: true)
            if closing { return }
        }
        if let playlist, let responseURL {
            do {
                let body = try HLSPlaylist.rewrite(playlist, relativeTo: responseURL, allowVariant: allowHLSVariant, map: mapHLSURL)
                sendHeader(status: 200, headers: [
                    "Content-Type": "application/vnd.apple.mpegurl", "Content-Length": String(body.count)
                ])
                notePayload(body)
                send(body)
            } catch {
                if !unexpectedContent { record(.playlist(playlistFailure(for: error))) }
                fail(502)
                return
            }
        }
        finishResponse()
    }

    private func retryOrigin() -> Bool {
        guard let originURL, allowsExternalRedirect, !rejectedRedirect, canStartRequest(), retryCount < 2,
              sentHeader ? (resume?.remaining ?? 0) > 0 : usesAnonymousSession else { return false }
        if let delegatedURL { invalidateRedirect(delegatedURL) }
        scheduleRetry(originURL, refreshingSignedURL: true)
        return true
    }

    private func retryBeforeHeaders() -> Bool {
        guard let originURL, !sentHeader, !usesAnonymousSession, !rejectedRedirect, canStartRequest(), retryCount < 2,
              stage == .source || stage == .playlist || stage == .segment else { return false }
        scheduleRetry(originURL, refreshingSignedURL: false)
        return true
    }

    private func scheduleRetry(_ originURL: URL, refreshingSignedURL: Bool) {
        cancelUpstream()
        retryCount += 1
        delegatedMediaHost = nil
        delegatedURL = nil
        redirects = 0
        pendingAnonymousHeader = nil
        anonymousPrefix.removeAll()
        if !sentHeader {
            pendingCacheResponse = nil
            playlist = nil
            responseURL = nil
            unexpectedContent = false
            remainingProgressiveBytes = nil
            resume = nil
            resumeEndpoint = nil
        }
        queue.asyncAfter(deadline: .now() + .milliseconds(retryCount == 1 ? 300 : 800)) { [weak self] in
            guard let self, !self.closed, !self.closing else { return }
            guard self.canStartRequest() else { self.cancel(); return }
            if refreshingSignedURL { self.onMilestone(.resigned) }
            self.onMilestone(.requested)
            self.task = self.upstream.start(self.makeRequest(originURL), for: self)
        }
    }

    private func transferAnonymousPrefix(isComplete: Bool) {
        guard let header = pendingAnonymousHeader else { return }
        switch ExternalMediaRedirect.probeBody(anonymousPrefix, isComplete: isComplete) {
        case .needsMore:
            return
        case .playlist:
            pendingAnonymousHeader = nil
            captureCache?.markUnsupportedTransport()
            anonymousPrefix.removeAll()
            record(.externalPlaylist)
            fail(502)
        case .media:
            pendingAnonymousHeader = nil
            if let delegatedURL, let delegatedMediaHost, !unexpectedContent {
                storeRedirect(delegatedURL, delegatedMediaHost)
            }
            sendHeader(status: header.status, headers: header.headers)
            if !anonymousPrefix.isEmpty {
                sendMediaBytes(anonymousPrefix)
                anonymousPrefix.removeAll()
            }
        }
    }

    private func sendMediaBytes(_ data: Data) {
        notePayload(data)
        resume?.bytesSent += Int64(data.count)
        send(data)
        guard let cache = captureCache else { return }
        if let pending = pendingCacheResponse {
            pendingCacheResponse = nil
            if pending.cache === cache, let responseURL = pending.response.url,
               let id = cache.beginResponse(pending.coverage, endpoint: pending.endpoint, responseURL: responseURL,
                    eTag: pending.response.value(forHTTPHeaderField: "ETag"), lastModified: pending.response.value(forHTTPHeaderField: "Last-Modified"),
                    responseDate: pending.response.value(forHTTPHeaderField: "Date"), authenticated: !usesAnonymousSession) {
                cacheWriter = (cache, id)
            }
        }
        if let cacheWriter, cacheWriter.cache === cache { cache.append(data, to: cacheWriter.id) }
    }

    private func notePayload(_ data: Data) {
        guard !reportedPayload, !data.isEmpty else { return }
        reportedPayload = true
        onMilestone(.payload)
    }

    private func playlistFailure(for error: Error) -> RelayPlaybackFailure.PlaylistFailure {
        switch error {
        case HLSPlaylist.InvalidPlaylist.encoding: .encoding
        case HLSPlaylist.InvalidPlaylist.unsupportedTag: .unsupportedTag
        case HLSPlaylist.InvalidPlaylist.invalidURI: .invalidReference
        case MediaRelay.RelayError.unauthorizedTarget: .blockedReference
        case MediaRelay.RelayError.targetLimit: .sizeLimit
        default: .structure
        }
    }

    private func record(_ reason: RelayPlaybackFailure.Reason, stage: RelayPlaybackFailure.Stage? = nil) {
        let origin: RelayPlaybackFailure.Upstream? = if case .upstreamHTTP = reason {
            usesAnonymousSession ? .delegatedMedia : .jellyfin
        } else { nil }
        onFailure(RelayPlaybackFailure(stage: stage ?? self.stage, reason: reason, upstream: origin))
    }

    private func rejectLocal(_ status: Int) {
        record(.localHTTP(status), stage: .loopback)
        fail(status)
    }

    private func recordLocalFailureBeforeRequest(_ error: NWError) {
        guard !closed, !closing, !didStartRequest else { return }
        record(.localConnection(.init(error)), stage: .loopback)
    }

    private func sendHeader(status: Int, headers: [String: String]) {
        let reasons = [200: "OK", 206: "Partial Content", 400: "Bad Request", 401: "Unauthorized",
                       403: "Forbidden", 404: "Not Found", 405: "Method Not Allowed", 410: "Gone",
                       416: "Range Not Satisfiable", 429: "Too Many Requests", 431: "Request Header Fields Too Large",
                       502: "Bad Gateway", 503: "Service Unavailable"]
        let fields = headers.map { "\($0.key): \($0.value)\r\n" }.joined()
        let header = "HTTP/1.1 \(status) \(reasons[status] ?? "Error")\r\nConnection: close\r\nCache-Control: no-store\r\n\(fields)\r\n"
        sentHeader = true
        send(Data(header.utf8))
    }

    private func send(_ data: Data) {
        pendingBytes += data.count
        if pendingBytes >= 2 * 1024 * 1024, !suspended, let task, task.task.state == .running {
            task.task.suspend()
            suspended = true
        }
        let count = data.count
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            guard let self, !self.closed else { return }
            if error != nil { self.cancel(); return }
            self.pendingBytes -= count
            if self.suspended, !self.closing, self.pendingBytes < 512 * 1024 {
                self.suspended = false
                self.task?.task.resume()
            }
        })
    }

    private func fail(_ status: Int) {
        guard !closing, !closed else { return }
        if !sentHeader { sendHeader(status: status, headers: ["Content-Length": "0"]) }
        finishResponse()
        cancelUpstream()
    }

    private func finishResponse() {
        closing = true
        connection.send(content: nil, contentContext: .finalMessage, isComplete: true,
                        completion: .contentProcessed { [weak self] error in
            guard let self, !self.closed else { return }
            if error != nil { self.cancel(); return }
            self.cancel()
        })
    }
}
