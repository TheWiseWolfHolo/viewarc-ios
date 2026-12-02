import Foundation

// Concurrent segment requests share an ephemeral session and its connection pool.
final class RelayUpstream: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private var session: URLSession!
    private var transfers: [Int: RelayTransfer] = [:]

    init(queue: DispatchQueue) {
        super.init()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 12 * 3600
        let operations = OperationQueue()
        operations.maxConcurrentOperationCount = 1
        operations.underlyingQueue = queue
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: operations)
    }

    func start(_ request: URLRequest, for transfer: RelayTransfer) -> URLSessionDataTask {
        let task = session.dataTask(with: request)
        transfers[task.taskIdentifier] = transfer
        task.resume()
        return task
    }

    func cancel(_ task: URLSessionDataTask) {
        transfers.removeValue(forKey: task.taskIdentifier)
        task.cancel()
    }

    func close() {
        transfers.removeAll()
        session.invalidateAndCancel()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(transfers[task.taskIdentifier]?.redirect(to: request))
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        completionHandler(transfers[dataTask.taskIdentifier]?.receive(response) ?? .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        transfers[dataTask.taskIdentifier]?.receive(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        transfers.removeValue(forKey: task.taskIdentifier)?.completed(error)
    }
}
