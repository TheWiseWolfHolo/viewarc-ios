import Foundation

// URLSession supplies Data chunks to a serial delegate queue.
final class BoundedHTTPReader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    enum Failure: Error { case tooLarge }

    private let limit: Int
    private let readsBody: @Sendable (HTTPURLResponse) -> Bool
    private let cancellationLock = NSLock()
    private var task: URLSessionDataTask?
    private var cancelled = false
    private var continuation: CheckedContinuation<(Data, HTTPURLResponse), Error>?
    private var response: HTTPURLResponse?
    private var data = Data()
    private var ignoredBody = false
    private var failure: (any Error)?

    private init(limit: Int, readsBody: @escaping @Sendable (HTTPURLResponse) -> Bool) {
        self.limit = limit
        self.readsBody = readsBody
    }

    static func read(_ request: URLRequest, configuration: URLSessionConfiguration, limit: Int,
                     readsBody: @escaping @Sendable (HTTPURLResponse) -> Bool)
        async throws -> (Data, HTTPURLResponse) {
        let reader = BoundedHTTPReader(limit: limit, readsBody: readsBody)
        let result: (Data, HTTPURLResponse) = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                reader.start(request, configuration: configuration, continuation: continuation)
            }
        } onCancel: {
            reader.cancel()
        }
        try Task.checkCancellation()
        return result
    }

    private func start(_ request: URLRequest, configuration: URLSessionConfiguration,
                       continuation: CheckedContinuation<(Data, HTTPURLResponse), Error>) {
        cancellationLock.withLock {
            guard !cancelled else {
                continuation.resume(throwing: CancellationError())
                return
            }
            let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
            let task = session.dataTask(with: request)
            self.continuation = continuation
            self.task = task
            task.resume()
        }
    }

    private func cancel() {
        let task = cancellationLock.withLock {
            cancelled = true
            return self.task
        }
        task?.cancel()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        guard let response = response as? HTTPURLResponse else {
            failure = URLError(.badServerResponse)
            completionHandler(.cancel)
            return
        }
        self.response = response
        guard readsBody(response) else {
            ignoredBody = true
            completionHandler(.cancel)
            return
        }
        guard response.expectedContentLength <= Int64(limit) else {
            failure = Failure.tooLarge
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard failure == nil else { return }
        guard data.count <= limit - self.data.count else {
            failure = Failure.tooLarge
            dataTask.cancel()
            return
        }
        self.data.append(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let wasCancelled = cancellationLock.withLock {
            self.task = nil
            return cancelled
        }
        defer {
            continuation = nil
            session.finishTasksAndInvalidate()
        }
        if wasCancelled, (error as? URLError)?.code == .cancelled {
            continuation?.resume(throwing: CancellationError())
        } else if let failure {
            continuation?.resume(throwing: failure)
        } else if let error, !ignoredBody {
            continuation?.resume(throwing: error)
        } else if let response {
            continuation?.resume(returning: (data, response))
        } else {
            continuation?.resume(throwing: URLError(.badServerResponse))
        }
    }
}
