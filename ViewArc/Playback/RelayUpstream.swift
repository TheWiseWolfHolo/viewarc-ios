import Foundation

// Concurrent segment requests share an ephemeral session and its connection pool.
final class RelayUpstream: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    struct ActiveRequest {
        fileprivate let session: URLSession
        let task: URLSessionDataTask
    }

    private struct TaskKey: Hashable {
        let session: ObjectIdentifier
        let task: Int

        init(_ session: URLSession, _ task: URLSessionTask) {
            self.session = ObjectIdentifier(session)
            self.task = task.taskIdentifier
        }
    }

    private let operations: OperationQueue
    private var session: URLSession!
    private var anonymousSession: URLSession?
    private var transfers: [TaskKey: RelayTransfer] = [:]

    init(queue: DispatchQueue) {
        let operations = OperationQueue()
        operations.maxConcurrentOperationCount = 1
        operations.underlyingQueue = queue
        self.operations = operations
        super.init()
        session = makeSession()
    }

    private func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 12 * 3600
        configuration.httpMaximumConnectionsPerHost = 12
        return URLSession(configuration: configuration, delegate: self, delegateQueue: operations)
    }

    func start(_ request: URLRequest, for transfer: RelayTransfer, anonymous: Bool = false) -> ActiveRequest {
        let session: URLSession
        if anonymous {
            let separate = anonymousSession ?? makeSession()
            anonymousSession = separate
            session = separate
        } else {
            session = self.session
        }
        let task = session.dataTask(with: request)
        transfers[TaskKey(session, task)] = transfer
        task.resume()
        return ActiveRequest(session: session, task: task)
    }

    func cancel(_ active: ActiveRequest) {
        transfers.removeValue(forKey: TaskKey(active.session, active.task))
        active.task.cancel()
    }

    func close() {
        transfers.removeAll()
        session.invalidateAndCancel()
        anonymousSession?.invalidateAndCancel()
        anonymousSession = nil
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        let key = TaskKey(session, task)
        guard let transfer = transfers[key] else { completionHandler(nil); return }
        switch transfer.redirect(to: request, status: response.statusCode) {
        case let .sameOrigin(next):
            completionHandler(next)
        case let .anonymous(next):
            // Restart each external hop as a fresh request, outside automatic redirect state and the Jellyfin session.
            transfers.removeValue(forKey: key)
            completionHandler(nil)
            task.cancel()
            transfer.setAnonymousTask(start(next, for: transfer, anonymous: true))
        case .rejected:
            completionHandler(nil)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        completionHandler(transfers[TaskKey(session, dataTask)]?.receive(response) ?? .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        transfers[TaskKey(session, dataTask)]?.receive(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        transfers.removeValue(forKey: TaskKey(session, task))?.completed(error)
    }
}
