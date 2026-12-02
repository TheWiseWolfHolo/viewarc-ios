import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct JellyfinHTTPResult: Sendable {
    let status: Int
    let data: Data
    let requestedRetryDelay: Bool
}

final class JellyfinTransport: Sendable {
    private let delegate: TransferDelegate
    private let session: URLSession

    init(configuration: URLSessionConfiguration = .ephemeral) {
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 18
        configuration.timeoutIntervalForResource = 45
        let delegate = TransferDelegate()
        self.delegate = delegate
        self.session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    func send(_ request: URLRequest, within server: ServerAddress, byteLimit: Int) async throws -> JellyfinHTTPResult {
        guard let url = request.url, server.permits(url) else { throw JellyfinError.redirectRejected }
        let method = request.httpMethod
        let isProgress = method == "POST" && url.path.lowercased().hasSuffix("/sessions/playing/progress")
        let repeatable = method == "GET" || method == "HEAD" || isProgress
        for delay in [Duration.milliseconds(250), .milliseconds(650)] where repeatable {
            do {
                let result = try await sendOnce(request, within: server, byteLimit: byteLimit)
                if result.requestedRetryDelay || ![502, 503, 504].contains(result.status) { return result }
            } catch JellyfinError.network(let code) where [.timedOut, .networkConnectionLost, .cannotConnectToHost].contains(code) {
                try Task.checkCancellation()
            }
            try await Task.sleep(for: delay)
        }
        return try await sendOnce(request, within: server, byteLimit: byteLimit)
    }

    private func sendOnce(_ request: URLRequest, within server: ServerAddress, byteLimit: Int) async throws -> JellyfinHTTPResult {
        let cancellation = TransferCancellation()
        do {
            return try await withTaskCancellationHandler {
                try Task.checkCancellation()
                return try await withCheckedThrowingContinuation { continuation in
                    let task = session.dataTask(with: request)
                    delegate.add(task: task, server: server, byteLimit: byteLimit, continuation: continuation)
                    cancellation.start(task)
                }
            } onCancel: {
                cancellation.cancel()
            }
        } catch let error as URLError {
            if error.code == .cancelled, Task.isCancelled { throw CancellationError() }
            throw JellyfinError.network(error.code)
        }
    }
}

private final class TransferCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionTask?
    private var cancelled = false

    func start(_ task: URLSessionTask) {
        let wasCancelled = lock.withLock {
            self.task = task
            return cancelled
        }
        task.resume()
        if wasCancelled { task.cancel() }
    }

    func cancel() {
        let task = lock.withLock {
            cancelled = true
            return self.task
        }
        task?.cancel()
    }
}

private final class TransferDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private struct Transfer {
        let server: ServerAddress
        let byteLimit: Int
        let continuation: CheckedContinuation<JellyfinHTTPResult, any Error>
        var status: Int?
        var requestedRetryDelay = false
        var data = Data()
    }

    private let lock = NSLock()
    private var transfers: [Int: Transfer] = [:]

    func add(task: URLSessionTask, server: ServerAddress, byteLimit: Int,
             continuation: CheckedContinuation<JellyfinHTTPResult, any Error>) {
        lock.withLock {
            transfers[task.taskIdentifier] = Transfer(server: server, byteLimit: byteLimit, continuation: continuation)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        let server = lock.withLock { transfers[task.taskIdentifier]?.server }
        guard let url = request.url, server?.permits(url) == true,
              let method = task.originalRequest?.httpMethod, method == "GET" || method == "HEAD",
              request.httpMethod == method,
              !Self.hasSensitiveQuery(task.originalRequest?.url), !Self.hasSensitiveQuery(url) else {
            finish(task, error: JellyfinError.redirectRejected)
            completionHandler(nil)
            return
        }
        var redirected = URLRequest(url: url)
        redirected.httpMethod = method
        redirected.setValue(task.originalRequest?.value(forHTTPHeaderField: "X-Emby-Authorization"),
                            forHTTPHeaderField: "X-Emby-Authorization")
        redirected.setValue(task.originalRequest?.value(forHTTPHeaderField: "Authorization"),
                            forHTTPHeaderField: "Authorization")
        redirected.setValue(task.originalRequest?.value(forHTTPHeaderField: "Accept"), forHTTPHeaderField: "Accept")
        completionHandler(redirected)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            finish(dataTask, error: JellyfinError.invalidResponse)
            completionHandler(.cancel)
            return
        }
        let identifier = dataTask.taskIdentifier
        let byteLimit = lock.withLock {
            transfers[identifier]?.status = http.statusCode
            transfers[identifier]?.requestedRetryDelay = http.value(forHTTPHeaderField: "Retry-After") != nil
            return transfers[identifier]?.byteLimit
        }
        guard let byteLimit else {
            completionHandler(.cancel)
            return
        }
        guard (200..<300).contains(http.statusCode) else {
            finish(dataTask, error: nil)
            completionHandler(.cancel)
            return
        }
        guard response.expectedContentLength <= Int64(byteLimit) else {
            finish(dataTask, error: JellyfinError.responseTooLarge)
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let exceeded = lock.withLock {
            let identifier = dataTask.taskIdentifier
            guard let byteLimit = transfers[identifier]?.byteLimit,
                  let bytes = transfers[identifier]?.data.count else { return false }
            guard data.count <= byteLimit - bytes else { return true }
            transfers[identifier]?.data.append(data)
            return false
        }
        if exceeded {
            finish(dataTask, error: JellyfinError.responseTooLarge)
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        finish(task, error: error)
    }

    private func finish(_ task: URLSessionTask, error: (any Error)?) {
        guard let transfer = lock.withLock({ transfers.removeValue(forKey: task.taskIdentifier) }) else { return }
        if let error {
            transfer.continuation.resume(throwing: error)
        } else if let status = transfer.status {
            transfer.continuation.resume(returning: JellyfinHTTPResult(status: status, data: transfer.data,
                                                                       requestedRetryDelay: transfer.requestedRetryDelay))
        } else {
            transfer.continuation.resume(throwing: JellyfinError.invalidResponse)
        }
    }

    private static func hasSensitiveQuery(_ url: URL?) -> Bool {
        guard let url else { return false }
        return URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains {
            ServerAddress.isCredentialQuery($0.name)
        } ?? false
    }
}

actor ThumbnailPermits {
    private var available = 8
    private var waiters: [(UUID, CheckedContinuation<Void, any Error>)] = []

    func withPermit<T: Sendable>(_ operation: @Sendable () async throws -> T) async throws -> T {
        try await acquire()
        defer { release() }
        try Task.checkCancellation()
        return try await operation()
    }

    private func acquire() async throws {
        try Task.checkCancellation()
        if available > 0 {
            available -= 1
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waiters.append((id, continuation))
            }
        } onCancel: {
            Task { await self.cancel(id) }
        }
    }

    private func release() {
        if waiters.isEmpty {
            available += 1
        } else {
            waiters.removeFirst().1.resume()
        }
    }

    private func cancel(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.0 == id }) else { return }
        waiters.remove(at: index).1.resume(throwing: CancellationError())
    }
}
