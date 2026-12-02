import Foundation
import Network

// Mutable state, Network callbacks, and the URLSession delegate share one serial queue.
final class RelayTransfer: @unchecked Sendable {
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let upstream: RelayUpstream
    private let host: String
    private let resolvePath: (String) -> URL?
    private let authorizeURL: (URL) -> URL?
    private let mapHLSURL: (URL) throws -> URL
    private let allowHLSVariant: (URL) -> Bool
    private let authorizationHeader: String
    private let finished: () -> Void
    private var task: URLSessionDataTask?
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
    private var didStartRequest = false
    private let playlistLimit = 8 * 1024 * 1024

    init(
        connection: NWConnection,
        queue: DispatchQueue,
        upstream: RelayUpstream,
        host: String,
        resolvePath: @escaping (String) -> URL?,
        authorizeURL: @escaping (URL) -> URL?,
        mapHLSURL: @escaping (URL) throws -> URL,
        allowHLSVariant: @escaping (URL) -> Bool,
        authorizationHeader: String,
        finished: @escaping () -> Void
    ) {
        self.connection = connection
        self.queue = queue
        self.upstream = upstream
        self.host = host
        self.resolvePath = resolvePath
        self.authorizeURL = authorizeURL
        self.mapHLSURL = mapHLSURL
        self.allowHLSVariant = allowHLSVariant
        self.authorizationHeader = authorizationHeader
        self.finished = finished
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready: self?.receiveHeader()
            case .failed, .cancelled: self?.cancel()
            default: break
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 8) { [weak self] in
            guard let self, !self.didStartRequest else { return }
            self.cancel()
        }
    }

    func cancel() {
        guard !closed else { return }
        closed = true
        if let task { upstream.cancel(task) }
        task = nil
        connection.stateUpdateHandler = nil
        connection.cancel()
        finished()
    }

    private func receiveHeader() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, complete, error in
            guard let self, !self.closed else { return }
            if error != nil { self.cancel(); return }
            if let data { self.headerBytes.append(data) }
            if self.headerBytes.count > 16 * 1024 { self.fail(431); return }
            if let end = self.headerBytes.range(of: Data([13, 10, 13, 10])) {
                guard end.upperBound == self.headerBytes.endIndex,
                      let text = String(data: self.headerBytes[..<end.lowerBound], encoding: .utf8) else {
                    self.fail(400)
                    return
                }
                self.headerBytes.removeAll()
                self.handleRequest(text)
            } else if complete {
                self.cancel()
            } else {
                self.receiveHeader()
            }
        }
    }

    private func handleRequest(_ raw: String) {
        var lines = raw.components(separatedBy: "\r\n")
        let first = lines.removeFirst().split(separator: " ")
        guard first.count == 3, first[2] == "HTTP/1.1" || first[2] == "HTTP/1.0" else { fail(400); return }
        let requestMethod = String(first[0])
        guard requestMethod == "GET" || requestMethod == "HEAD" else { fail(405); return }
        var hostHeader: String?
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { fail(400); return }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            switch line[..<colon].lowercased() {
            case "host":
                guard hostHeader == nil else { fail(400); return }
                hostHeader = value
            case "range":
                guard byteRange == nil, value.count < 64,
                      value.range(of: #"^bytes=(?:[0-9]+-[0-9]*|-[0-9]+)$"#, options: .regularExpression) != nil else {
                    fail(416)
                    return
                }
                byteRange = value
            case "transfer-encoding":
                fail(400)
                return
            case "content-length" where value != "0":
                fail(400)
                return
            default:
                break
            }
        }
        guard hostHeader == host, let url = resolvePath(String(first[1])), let remote = authorizeURL(url) else {
            fail(404)
            return
        }
        method = requestMethod
        didStartRequest = true
        task = upstream.start(makeRequest(remote), for: self)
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
            request.setValue(byteRange, forHTTPHeaderField: "Range")
        }
        return request
    }

    func redirect(to request: URLRequest) -> URLRequest? {
        guard !closed, redirects < 5, let candidate = request.url, let url = authorizeURL(candidate) else { return nil }
        redirects += 1
        return makeRequest(url)
    }

    func receive(_ response: URLResponse) -> URLSession.ResponseDisposition {
        guard !closed, !closing, let response = response as? HTTPURLResponse,
              let url = response.url, authorizeURL(url) != nil else {
            fail(502)
            return .cancel
        }
        guard response.statusCode == 200 || response.statusCode == 206 else {
            let forwardedStatuses: Set<Int> = [401, 403, 404, 410, 416, 429, 503]
            fail(forwardedStatuses.contains(response.statusCode) ? response.statusCode : 502)
            return .cancel
        }
        responseURL = url
        let mime = response.mimeType?.lowercased() ?? ""
        let isPlaylist = ["m3u8", "m3u"].contains(url.pathExtension.lowercased()) ||
            ["application/vnd.apple.mpegurl", "application/x-mpegurl", "audio/mpegurl", "audio/x-mpegurl"].contains(mime)
        if isPlaylist {
            guard response.statusCode == 200, response.expectedContentLength <= Int64(playlistLimit) else {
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
            for key in ["Content-Type", "Content-Range", "Accept-Ranges"] {
                if let value = response.value(forHTTPHeaderField: key), value.utf8.count <= 512,
                   !value.contains("\r"), !value.contains("\n") {
                    headers[key] = value
                }
            }
            let encoding = response.value(forHTTPHeaderField: "Content-Encoding")?.lowercased()
            if response.expectedContentLength >= 0, encoding == nil || encoding == "identity" {
                headers["Content-Length"] = String(response.expectedContentLength)
            }
            sendHeader(status: response.statusCode, headers: headers)
        }
        return .allow
    }

    func receive(_ data: Data) {
        guard !closed, !closing, method != "HEAD" else { return }
        if let buffered = playlist {
            guard data.count <= playlistLimit - buffered.count else { fail(502); return }
            playlist?.append(data)
        } else {
            guard data.count <= 12 * 1024 * 1024 - pendingBytes else { cancel(); return }
            send(data)
        }
    }

    func completed(_ error: Error?) {
        task = nil
        guard !closed, !closing else { return }
        if error != nil {
            if sentHeader { cancel() } else { fail(502) }
            return
        }
        if let playlist, let responseURL {
            do {
                let body = try HLSPlaylist.rewrite(playlist, relativeTo: responseURL, allowVariant: allowHLSVariant, map: mapHLSURL)
                sendHeader(status: 200, headers: [
                    "Content-Type": "application/vnd.apple.mpegurl", "Content-Length": String(body.count)
                ])
                send(body)
            } catch {
                fail(502)
                return
            }
        }
        finishResponse()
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
        if pendingBytes >= 4 * 1024 * 1024, !suspended, let task, task.state == .running {
            task.suspend()
            suspended = true
        }
        let count = data.count
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            guard let self, !self.closed else { return }
            if error != nil { self.cancel(); return }
            self.pendingBytes -= count
            if self.suspended, !self.closing, self.pendingBytes < 1024 * 1024 {
                self.suspended = false
                self.task?.resume()
            }
        })
    }

    private func fail(_ status: Int) {
        guard !closing, !closed else { return }
        if !sentHeader { sendHeader(status: status, headers: ["Content-Length": "0"]) }
        finishResponse()
        task?.cancel()
    }

    private func finishResponse() {
        closing = true
        connection.send(content: nil, contentContext: .finalMessage, isComplete: true,
                        completion: .contentProcessed { [weak self] error in
            guard let self, !self.closed else { return }
            if error != nil { self.cancel(); return }
            self.connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self] _, _, _, _ in
                self?.cancel()
            }
            self.queue.asyncAfter(deadline: .now() + 2) { [weak self] in self?.cancel() }
        })
    }
}
