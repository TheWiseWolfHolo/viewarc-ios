import CryptoKit
import Foundation
import Security

enum AITranslationSyncDestination: Codable, Equatable, Sendable {
    case files(bookmark: Data)
    case webDAV(URL)
    case s3(AITranslationS3Location)

    static let filename = "ViewArc-AI.json"
}

enum AITranslationSyncFailure: LocalizedError, Sendable {
    case address, credential, keychain, folder, missing, tooLarge, changed, localChanged, fileConflict, unsafeWrite, http(Int), network, profile, remoteProfile

    var errorDescription: String? {
        switch self {
        case .address: "请输入完整的 HTTPS WebDAV JSON 文件地址。"
        case .credential: "请填写有效的 WebDAV 用户名和密码，或同时留空。"
        case .keychain: "无法保存或读取 WebDAV 凭据。"
        case .folder: "无法访问同步文件夹，请在「文件」中重新选择。"
        case .missing: "同步位置还没有配置文件。"
        case .tooLarge: "同步位置的 JSON 配置过大。"
        case .changed: "同步文件已变更，请重新选择要保留的版本。"
        case .localChanged: "本机配置刚刚发生了变化，请重新确认同步。"
        case .fileConflict: "同步文件夹有多个冲突版本，请在文件提供方保留一个版本后重试。"
        case .unsafeWrite: "同步服务未返回强 ETag，无法安全覆盖现有文件。"
        case .http(let status): "同步服务返回 HTTP \(status)。"
        case .network: "无法访问同步位置，请检查地址和连接。"
        case .profile: "本机配置无效，请检查 AI 设置。"
        case .remoteProfile: "无法读取同步配置，请检查文件格式和版本。"
        }
    }
}

actor AITranslationSyncTransport {
    private let s3 = AITranslationS3Transport()
    private let fileQueue = DispatchQueue(label: "app.viewarc.ai-profile-files", qos: .utility)

    struct Remote: Sendable {
        let data: Data
        let eTag: String?
    }

    private final class FileCoordination: @unchecked Sendable {
        let coordinator = NSFileCoordinator()
        private let lock = NSLock()
        private var cancelled = false

        func cancel() {
            lock.withLock { cancelled = true }
            coordinator.cancel()
        }

        func checkCancellation() throws {
            if lock.withLock({ cancelled }) { throw CancellationError() }
        }
    }

    private struct Login: Codable, Sendable {
        let username: String
        let password: String
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForResource = 20
        return URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
    }()

    static func fingerprint(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    func bookmark(for directory: URL) throws -> Data {
        guard directory.startAccessingSecurityScopedResource() else { throw AITranslationSyncFailure.folder }
        defer { directory.stopAccessingSecurityScopedResource() }
        do { return try directory.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil) }
        catch { throw AITranslationSyncFailure.folder }
    }

    func connectWebDAV(address: String, username: String, password: String) throws -> URL {
        let address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard address.utf8.count <= 2_048, var components = URLComponents(string: address),
              components.scheme?.lowercased() == "https", components.host?.isEmpty == false,
              components.user == nil, components.password == nil, components.query == nil, components.fragment == nil,
              components.path.lowercased().hasSuffix(".json"),
              components.port.map({ (1...65_535).contains($0) }) ?? true else { throw AITranslationSyncFailure.address }
        components.scheme = "https"
        if components.port == 443 { components.port = nil }
        guard let url = components.url else { throw AITranslationSyncFailure.address }
        let username = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard username.isEmpty == password.isEmpty, !username.contains(":"),
              username.utf8.count + password.utf8.count <= 4_096,
              !username.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !password.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw AITranslationSyncFailure.credential
        }
        let credentials = username.isEmpty ? nil : Login(username: username, password: password)
        try save(credentials, for: url)
        return url
    }

    func removeCredentials(for destination: AITranslationSyncDestination) async throws {
        switch destination {
        case .files: break
        case .webDAV(let url): try save(nil, for: url)
        case .s3(let location): try await s3.removeCredentials(for: location)
        }
    }

    func connectS3(_ location: AITranslationS3Location, accessKeyID: String, secretAccessKey: String, sessionToken: String?) async throws {
        try await s3.saveCredentials(accessKeyID: accessKeyID, secretAccessKey: secretAccessKey, sessionToken: sessionToken, for: location)
    }

    func read(_ destination: AITranslationSyncDestination) async throws -> (remote: Remote?, refreshed: AITranslationSyncDestination?) {
        switch destination {
        case .files(let bookmark):
            return try await withFile(bookmark) { file, request in
                try Self.coordinatedRead(file, request: request).map { Remote(data: $0, eTag: nil) }
            }
        case .webDAV(let url):
            let request = try webDAVRequest("GET", url: url)
            let (bytes, response) = try await response(to: request)
            defer { bytes.task.cancel() }
            if response.statusCode == 404 { return (nil, nil) }
            guard response.statusCode == 200 else { throw AITranslationSyncFailure.http(response.statusCode) }
            guard response.expectedContentLength <= Int64(AITranslationProfile.maximumBytes) else {
                throw AITranslationSyncFailure.tooLarge
            }
            var data = Data()
            do {
                for try await byte in bytes {
                    guard data.count < AITranslationProfile.maximumBytes else { throw AITranslationSyncFailure.tooLarge }
                    data.append(byte)
                }
            } catch let error as AITranslationSyncFailure { throw error }
            catch { try Task.checkCancellation(); throw AITranslationSyncFailure.network }
            let eTag = response.value(forHTTPHeaderField: "ETag").flatMap(Self.strongETag)
            return (Remote(data: data, eTag: eTag), nil)
        case .s3(let location):
            return (try await s3.read(location), nil)
        }
    }

    func write(_ data: Data, to destination: AITranslationSyncDestination, replacing previous: Remote?) async throws -> AITranslationSyncDestination? {
        try Task.checkCancellation()
        switch destination {
        case .files(let bookmark):
            let (_, refreshed) = try await withFile(bookmark) { file, request in
                var fileError: NSError?
                var result: Result<Void, Error>?
                request.coordinator.coordinate(writingItemAt: file, options: .forReplacing, error: &fileError) { coordinated in
                    result = Result {
                        try request.checkCancellation()
                        if let conflicts = NSFileVersion.unresolvedConflictVersionsOfItem(at: coordinated), !conflicts.isEmpty {
                            throw AITranslationSyncFailure.fileConflict
                        }
                        guard try Self.readFile(coordinated) == previous?.data else { throw AITranslationSyncFailure.changed }
                        try request.checkCancellation()
                        try data.write(to: coordinated, options: .atomic)
                    }
                }
                try request.checkCancellation()
                let _: Void = try Self.resultOrThrow(result, fileError: fileError)
            }
            return refreshed
        case .webDAV(let url):
            var request = try webDAVRequest("PUT", url: url)
            request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
            if let previous {
                guard let eTag = previous.eTag else { throw AITranslationSyncFailure.unsafeWrite }
                request.setValue(eTag, forHTTPHeaderField: "If-Match")
            } else {
                request.setValue("*", forHTTPHeaderField: "If-None-Match")
            }
            request.httpBody = data
            let (bytes, response) = try await response(to: request)
            defer { bytes.task.cancel() }
            if response.statusCode == 412 { throw AITranslationSyncFailure.changed }
            guard [200, 201, 204].contains(response.statusCode) else { throw AITranslationSyncFailure.http(response.statusCode) }
            return nil
        case .s3(let location):
            try await s3.write(data, to: location, replacing: previous)
            return nil
        }
    }

    private static func coordinatedRead(_ file: URL, request: FileCoordination) throws -> Data? {
        var fileError: NSError?
        var result: Result<Data?, Error>?
        request.coordinator.coordinate(readingItemAt: file, options: [], error: &fileError) { coordinated in
            result = Result {
                try request.checkCancellation()
                if let conflicts = NSFileVersion.unresolvedConflictVersionsOfItem(at: coordinated), !conflicts.isEmpty {
                    throw AITranslationSyncFailure.fileConflict
                }
                return try Self.readFile(coordinated)
            }
        }
        try request.checkCancellation()
        if result == nil, let fileError, Self.isMissing(fileError) { return nil }
        return try resultOrThrow(result, fileError: fileError)
    }

    private static func resultOrThrow<T>(_ result: Result<T, Error>?, fileError: NSError?) throws -> T {
        guard fileError == nil, let result else { throw AITranslationSyncFailure.folder }
        do { return try result.get() }
        catch let error as AITranslationSyncFailure { throw error }
        catch { throw AITranslationSyncFailure.folder }
    }

    private static func readFile(_ file: URL) throws -> Data? {
        do {
            let attributes = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard attributes.isRegularFile == true, attributes.isSymbolicLink != true else { throw AITranslationSyncFailure.folder }
            return try AITranslationProfile.readContents(at: file)
        } catch AITranslationProfile.Failure.tooLarge {
            throw AITranslationSyncFailure.tooLarge
        } catch let error as NSError where isMissing(error) {
            return nil
        }
    }

    private static func isMissing(_ error: NSError) -> Bool {
        error.domain == NSCocoaErrorDomain &&
            [CocoaError.Code.fileNoSuchFile.rawValue, CocoaError.Code.fileReadNoSuchFile.rawValue].contains(error.code)
    }

    private func withFile<T: Sendable>(_ bookmark: Data, _ operation: @escaping @Sendable (URL, FileCoordination) throws -> T)
        async throws -> (T, AITranslationSyncDestination?) {
        let request = FileCoordination()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                fileQueue.async {
                    continuation.resume(with: Result {
                        try request.checkCancellation()
                        var stale = false
                        guard let directory = try? URL(resolvingBookmarkData: bookmark, options: [], relativeTo: nil,
                                                       bookmarkDataIsStale: &stale),
                              directory.startAccessingSecurityScopedResource() else { throw AITranslationSyncFailure.folder }
                        defer { directory.stopAccessingSecurityScopedResource() }
                        var refreshed: AITranslationSyncDestination?
                        if stale {
                            guard let data = try? directory.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil,
                                                                         relativeTo: nil) else { throw AITranslationSyncFailure.folder }
                            refreshed = .files(bookmark: data)
                        }
                        try request.checkCancellation()
                        return (try operation(directory.appending(path: AITranslationSyncDestination.filename), request), refreshed)
                    })
                }
            }
        } onCancel: {
            request.cancel()
        }
    }

    private func webDAVRequest(_ method: String, url: URL) throws -> URLRequest {
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let login = try login(for: url) {
            let token = Data("\(login.username):\(login.password)".utf8).base64EncodedString()
            request.setValue("Basic \(token)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    private func response(to request: URLRequest) async throws -> (URLSession.AsyncBytes, HTTPURLResponse) {
        do {
            let (bytes, response) = try await Self.session.bytes(for: request)
            guard let response = response as? HTTPURLResponse else {
                bytes.task.cancel()
                throw AITranslationSyncFailure.network
            }
            return (bytes, response)
        } catch {
            try Task.checkCancellation()
            throw AITranslationSyncFailure.network
        }
    }

    static func strongETag(_ value: String) -> String? {
        let value = value.trimmingCharacters(in: .whitespaces)
        guard (2...512).contains(value.utf8.count), value.first == "\"", value.last == "\"",
              value.utf8.dropFirst().dropLast().allSatisfy({ $0 == 0x21 || (0x23...0x7E).contains($0) }) else { return nil }
        return value
    }

    private func keychainAttributes(_ url: URL) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "app.viewarc.ai-profile-webdav",
         kSecAttrAccount as String: url.absoluteString,
         kSecAttrSynchronizable as String: false]
    }

    private func save(_ login: Login?, for url: URL) throws {
        let query = keychainAttributes(url)
        guard let login else {
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw AITranslationSyncFailure.keychain }
            return
        }
        let updates: [String: Any] = [kSecValueData as String: try JSONEncoder().encode(login),
                                      kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        var status = SecItemUpdate(query as CFDictionary, updates as CFDictionary)
        if status == errSecItemNotFound {
            let attributes = query.merging(updates) { _, new in new }
            status = SecItemAdd(attributes as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw AITranslationSyncFailure.keychain }
    }

    private func login(for url: URL) throws -> Login? {
        var query = keychainAttributes(url)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &value)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = value as? Data,
              let login = try? JSONDecoder().decode(Login.self, from: data) else { throw AITranslationSyncFailure.keychain }
        return login
    }
}
