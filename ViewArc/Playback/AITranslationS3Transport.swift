import CryptoKit
import Foundation
import Security

struct AITranslationS3Location: Codable, Equatable, Sendable {
    let endpoint: URL
    let bucket: String
    let region: String
    let objectKey: String

    init(endpoint: String, bucket: String, region: String, objectKey: String) throws {
        let address = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard address.utf8.count <= 2_048, var parts = URLComponents(string: address),
              parts.scheme?.lowercased() == "https", let host = parts.host?.lowercased(),
              Self.isDNSName(host), parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil,
              parts.percentEncodedPath.isEmpty || parts.percentEncodedPath == "/",
              parts.port.map({ (1...65_535).contains($0) }) ?? true else { throw AITranslationS3Failure.address }
        parts.scheme = "https"
        parts.host = host
        parts.path = ""
        if parts.port == 443 { parts.port = nil }
        guard let endpoint = parts.url else { throw AITranslationS3Failure.address }

        let bucket = bucket.trimmingCharacters(in: .whitespacesAndNewlines)
        let bucketLabels = bucket.split(separator: ".", omittingEmptySubsequences: false)
        let resemblesIPv4 = bucketLabels.count == 4 && bucketLabels.allSatisfy { $0.utf8.allSatisfy { (48...57).contains($0) } }
        guard (3...63).contains(bucket.utf8.count), Self.isDNSName(bucket), !resemblesIPv4 else {
            throw AITranslationS3Failure.bucket
        }

        var region = region.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if region.isEmpty, host.hasSuffix(".r2.cloudflarestorage.com") { region = "auto" }
        guard Self.isDNSLabel(region[...]) else { throw AITranslationS3Failure.region }

        let normalized = objectKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.contains("//") else { throw AITranslationS3Failure.objectKey }
        let relative = normalized.hasPrefix("/") ? String(normalized.dropFirst()) : normalized
        let key = relative.isEmpty ? AITranslationSyncDestination.filename : relative
        guard key.utf8.count <= 1_024, !key.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              key.split(separator: "/").allSatisfy({ $0 != "." && $0 != ".." }) else { throw AITranslationS3Failure.objectKey }

        self.endpoint = endpoint
        self.bucket = bucket
        self.region = region
        self.objectKey = key
    }

    private enum CodingKeys: String, CodingKey { case endpoint, bucket, region, objectKey }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(endpoint: values.decode(URL.self, forKey: .endpoint).absoluteString,
                      bucket: values.decode(String.self, forKey: .bucket),
                      region: values.decode(String.self, forKey: .region),
                      objectKey: values.decode(String.self, forKey: .objectKey))
    }

    var canonicalPath: String { "/\(bucket)/\(Self.encodeObjectKey(objectKey))" }

    private static func isDNSName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 253
            && name.split(separator: ".", omittingEmptySubsequences: false).allSatisfy(isDNSLabel)
    }

    private static func isDNSLabel(_ label: Substring) -> Bool {
        guard (1...63).contains(label.utf8.count), let first = label.utf8.first,
              let last = label.utf8.last, isAlphaNumeric(first), isAlphaNumeric(last) else { return false }
        return label.utf8.allSatisfy { isAlphaNumeric($0) || $0 == 45 }
    }

    private static func isAlphaNumeric(_ byte: UInt8) -> Bool { (97...122).contains(byte) || (48...57).contains(byte) }

    private static func encodeObjectKey(_ key: String) -> String {
        let hex = Array("0123456789ABCDEF".utf8)
        var result: [UInt8] = []
        for byte in key.utf8 {
            if isAlphaNumeric(byte) || (65...90).contains(byte) || [45, 46, 47, 95, 126].contains(byte) {
                result.append(byte)
            } else {
                result.append(37)
                result.append(hex[Int(byte >> 4)])
                result.append(hex[Int(byte & 15)])
            }
        }
        return String(decoding: result, as: UTF8.self)
    }
}

enum AITranslationS3Failure: LocalizedError, Sendable {
    case address, bucket, region, objectKey, credentials, keychain, accessDenied, redirected, unsafeWrite, network, http(Int)

    var errorDescription: String? {
        switch self {
        case .address: "请输入 HTTPS S3 服务地址，Bucket 和对象键分别填写。"
        case .bucket: "请输入有效的 S3 Bucket 名称。"
        case .region: "请输入 Bucket 所在区域，Cloudflare R2 使用 auto。"
        case .objectKey: "S3 对象键无效。"
        case .credentials: "请填写有效的 S3 Access Key ID 和 Secret Access Key。"
        case .keychain: "无法保存或读取 S3 钥匙串凭据。"
        case .accessDenied: "S3 拒绝访问。请检查凭据、区域和对象权限。首次上传新对象时，AWS S3 还需要 s3:ListBucket 才能确认对象尚不存在。"
        case .redirected: "S3 要求重定向，请填写 Bucket 所在区域的 HTTPS 服务地址。"
        case .unsafeWrite: "S3 未返回强 ETag，无法安全覆盖现有配置。"
        case .network: "无法连接 S3，请检查服务地址和网络。"
        case .http(let code): "S3 返回 HTTP \(code)。"
        }
    }
}

actor AITranslationS3Transport {
    private struct Credentials: Codable, Sendable {
        let accessKeyID: String
        let secretAccessKey: String
        let sessionToken: String?
    }

    func saveCredentials(accessKeyID: String, secretAccessKey: String, sessionToken: String?,
                         for location: AITranslationS3Location) throws {
        let accessKeyID = accessKeyID.trimmingCharacters(in: .whitespacesAndNewlines)
        let secret = secretAccessKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let token = sessionToken?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...256).contains(accessKeyID.utf8.count), accessKeyID.utf8.allSatisfy({
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || [45, 46, 95].contains($0)
        }), (1...4_096).contains(secret.utf8.count), secret.utf8.allSatisfy({ (33...126).contains($0) }),
              token.map({ $0.utf8.count <= 16_384 && $0.utf8.allSatisfy { (33...126).contains($0) } }) ?? true else {
            throw AITranslationS3Failure.credentials
        }
        let credentials = Credentials(accessKeyID: accessKeyID, secretAccessKey: secret, sessionToken: token?.isEmpty == false ? token : nil)
        let data = try JSONEncoder().encode(credentials)
        let query = attributes(for: location)
        let values: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        var status = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(values) { _, next in next } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw AITranslationS3Failure.keychain }
    }

    func removeCredentials(for location: AITranslationS3Location) throws {
        let status = SecItemDelete(attributes(for: location) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw AITranslationS3Failure.keychain }
    }

    func read(_ location: AITranslationS3Location) async throws -> AITranslationSyncTransport.Remote? {
        let request = try signedRequest(method: "GET", location: location)
        let (bytes, response) = try await send(request)
        defer { bytes.task.cancel() }
        if response.statusCode == 404 { return nil }
        guard response.statusCode == 200 else { throw failure(for: response.statusCode) }
        let limit = AITranslationProfile.maximumBytes
        guard response.expectedContentLength <= Int64(limit) else { throw AITranslationSyncFailure.tooLarge }
        var data = Data()
        data.reserveCapacity(max(0, Int(response.expectedContentLength)))
        do {
            for try await byte in bytes {
                guard data.count < limit else { throw AITranslationSyncFailure.tooLarge }
                data.append(byte)
            }
        } catch let error as AITranslationSyncFailure {
            throw error
        } catch {
            try Task.checkCancellation()
            throw AITranslationS3Failure.network
        }
        let eTag = response.value(forHTTPHeaderField: "ETag").flatMap(AITranslationSyncTransport.strongETag)
        return AITranslationSyncTransport.Remote(data: data, eTag: eTag)
    }

    func write(_ data: Data, to location: AITranslationS3Location, replacing previous: AITranslationSyncTransport.Remote?) async throws {
        guard data.count <= AITranslationProfile.maximumBytes else { throw AITranslationSyncFailure.tooLarge }
        var signedHeaders = ["content-type": "application/json; charset=utf-8"]
        if let previous {
            guard let tag = previous.eTag.flatMap(AITranslationSyncTransport.strongETag) else { throw AITranslationS3Failure.unsafeWrite }
            signedHeaders["if-match"] = tag
        } else {
            signedHeaders["if-none-match"] = "*"
        }
        let request = try signedRequest(method: "PUT", location: location, body: data, headers: signedHeaders)
        let (bytes, response) = try await send(request)
        defer { bytes.task.cancel() }
        switch response.statusCode {
        case 200, 201, 204: return
        case 409, 412: throw AITranslationSyncFailure.changed
        case 404 where previous != nil: throw AITranslationSyncFailure.changed
        default: throw failure(for: response.statusCode)
        }
    }

    private func signedRequest(method: String, location: AITranslationS3Location, body: Data? = nil,
                               headers: [String: String] = [:]) throws -> URLRequest {
        let credentials = try storedCredentials(for: location)
        guard var parts = URLComponents(url: location.endpoint, resolvingAgainstBaseURL: false),
              let host = parts.host else { throw AITranslationS3Failure.address }
        let path = location.canonicalPath
        parts.percentEncodedPath = path
        guard let url = parts.url else { throw AITranslationS3Failure.address }

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        let time = formatter.string(from: Date())
        let day = String(time.prefix(8))
        let payloadHash = AITranslationSyncTransport.fingerprint(body ?? Data())

        var headers = headers
        headers["host"] = parts.port.map { "\(host):\($0)" } ?? host
        headers["x-amz-content-sha256"] = payloadHash
        headers["x-amz-date"] = time
        headers["x-amz-security-token"] = credentials.sessionToken
        let sortedHeaders = headers.sorted { $0.key < $1.key }
        let canonicalHeaders = sortedHeaders.map { "\($0.key):\($0.value)\n" }.joined()
        let signedHeaders = sortedHeaders.map { $0.key }.joined(separator: ";")
        let canonicalRequest = [method, path, "", canonicalHeaders, signedHeaders, payloadHash].joined(separator: "\n")
        let algorithm = "AWS4-HMAC-SHA256"
        let scope = "\(day)/\(location.region)/s3/aws4_request"
        let stringToSign = [algorithm, time, scope, AITranslationSyncTransport.fingerprint(Data(canonicalRequest.utf8))].joined(separator: "\n")
        let secret = Data(("AWS4" + credentials.secretAccessKey).utf8)
        let dateKey = Self.hmac(day, key: secret)
        let regionKey = Self.hmac(location.region, key: dateKey)
        let serviceKey = Self.hmac("s3", key: regionKey)
        let signingKey = Self.hmac("aws4_request", key: serviceKey)
        let signature = Self.hmac(stringToSign, key: signingKey).map { String(format: "%02x", $0) }.joined()

        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = method
        request.httpBody = body
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        // Foundation derives Host or :authority from the same URL used to build the canonical request.
        for (name, value) in sortedHeaders where name != "host" { request.setValue(value, forHTTPHeaderField: name) }
        let credential = "\(credentials.accessKeyID)/\(scope)"
        let authorization = "\(algorithm) Credential=\(credential), SignedHeaders=\(signedHeaders), Signature=\(signature)"
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        return request
    }

    private static func hmac(_ text: String, key: Data) -> Data {
        let code = HMAC<SHA256>.authenticationCode(for: Data(text.utf8), using: SymmetricKey(data: key))
        return Data(code)
    }

    private func send(_ request: URLRequest) async throws -> (URLSession.AsyncBytes, HTTPURLResponse) {
        do {
            try Task.checkCancellation()
            let (bytes, response) = try await AITranslationSyncTransport.session.bytes(for: request)
            guard let response = response as? HTTPURLResponse else {
                bytes.task.cancel()
                throw AITranslationS3Failure.network
            }
            return (bytes, response)
        } catch {
            try Task.checkCancellation()
            throw AITranslationS3Failure.network
        }
    }

    private func failure(for status: Int) -> AITranslationS3Failure {
        switch status {
        case 300..<400: .redirected
        case 401, 403: .accessDenied
        default: .http(status)
        }
    }

    private func attributes(for location: AITranslationS3Location) -> [String: Any] {
        let scope = [location.endpoint.absoluteString, location.bucket, location.region, location.objectKey].joined(separator: "\n")
        return [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "app.viewarc.ai-profile-s3",
            kSecAttrAccount as String: AITranslationSyncTransport.fingerprint(Data(scope.utf8)),
            kSecAttrSynchronizable as String: false,
        ]
    }

    private func storedCredentials(for location: AITranslationS3Location) throws -> Credentials {
        var query = attributes(for: location)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &value)
        if status == errSecItemNotFound { throw AITranslationS3Failure.credentials }
        guard status == errSecSuccess, let data = value as? Data,
              let saved = try? JSONDecoder().decode(Credentials.self, from: data) else { throw AITranslationS3Failure.keychain }
        return saved
    }
}
