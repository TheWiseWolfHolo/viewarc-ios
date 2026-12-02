import Foundation
import Network
import ViewArcCore

// The player sees only local, per-session URLs. The relay owns every authenticated request.
final class MediaRelay: @unchecked Sendable {
    enum RelayError: Error { case unauthorizedTarget, listener, targetLimit }

    private let queue = DispatchQueue(label: "app.viewarc.media-relay")
    private let authorization: PlaybackAuthorization
    private let mode: PlaybackMode
    private let capability = UUID().uuidString.lowercased()
    private var listener: NWListener?
    private var upstream: RelayUpstream?
    private var port: NWEndpoint.Port?
    private var startContinuation: CheckedContinuation<URL, Error>?
    private var transfers: [UUID: RelayTransfer] = [:]
    private var targets: [String: URL] = [:]
    private var paths: [URL: String] = [:]
    private var closed = false

    init(authorization: PlaybackAuthorization, mode: PlaybackMode) {
        self.authorization = authorization
        self.mode = mode
    }

    func start(with url: URL) async throws -> URL {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    guard !self.closed else { continuation.resume(throwing: CancellationError()); return }
                    do {
                        guard self.authorization.permits(url) else { throw RelayError.unauthorizedTarget }
                        let parameters = NWParameters.tcp
                        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
                        let listener = try NWListener(using: parameters)
                        self.listener = listener
                        self.startContinuation = continuation
                        listener.stateUpdateHandler = { [weak self] state in self?.handle(state, initialURL: url) }
                        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
                        listener.start(queue: self.queue)
                    } catch {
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
                continuation.resume(returning: try localURL(for: initialURL))
            } catch {
                continuation.resume(throwing: error)
                teardown()
            }
        case .waiting, .failed, .cancelled:
            startContinuation?.resume(throwing: RelayError.listener)
            startContinuation = nil
            teardown()
        default:
            break
        }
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
        guard !closed, let port, let upstream, transfers.count < 24,
              case let .hostPort(host, _) = connection.endpoint, host == NWEndpoint.Host("127.0.0.1") else {
            connection.cancel()
            return
        }
        let id = UUID()
        let transfer = RelayTransfer(
            connection: connection,
            queue: queue,
            upstream: upstream,
            host: "127.0.0.1:\(port.rawValue)",
            resolvePath: { [weak self] in self?.targets[$0] },
            authorizeURL: { [weak self] in self?.authorizedURL($0) },
            mapHLSURL: { [weak self] url in
                guard let self else { throw RelayError.listener }
                return try self.localURL(for: url)
            },
            allowHLSVariant: { [mode] in mode != .remux || HLSPlaylist.preservesStreamCopy($0) },
            authorizationHeader: authorization.headerValue,
            finished: { [weak self] in self?.transfers.removeValue(forKey: id) }
        )
        transfers[id] = transfer
        transfer.start()
    }
}
