import Foundation
import ViewArcPlaybackCore

enum SidecarSubtitleStore {
    static func stageNativeFile(_ url: URL) async throws -> URL {
        let format = url.pathExtension.lowercased()
        guard url.isFileURL, ["ass", "ssa", "sup"].contains(format) else {
            throw SidecarSubtitleDocument.InvalidSubtitle.format
        }
        return try await Task.detached(priority: .userInitiated) {
            try Self.stageCoordinated(url, format: format)
        }.value
    }

    static func load(_ url: URL, codec: String?, encoding: SubtitleEncoding) async throws -> SidecarSubtitleDocument {
        guard let format = SidecarSubtitleFormat(name: url.pathExtension) ?? codec.flatMap(SidecarSubtitleFormat.init(name:)) else {
            throw SidecarSubtitleDocument.InvalidSubtitle.format
        }
        let data: Data
        if url.isFileURL {
            data = try await Task.detached(priority: .userInitiated) {
                try Self.readCoordinated(url, limit: SidecarSubtitleDocument.maximumBytes + 1)
            }.value
        } else {
            guard let target = URLComponents(url: url, resolvingAgainstBaseURL: false), target.scheme == "http",
                  target.host == "127.0.0.1", target.port != nil, target.user == nil, target.password == nil else {
                throw URLError(.unsupportedURL)
            }
            let configuration = URLSessionConfiguration.ephemeral
            configuration.urlCache = nil
            configuration.httpCookieStorage = nil
            configuration.httpShouldSetCookies = false
            configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
            configuration.timeoutIntervalForRequest = 20
            do {
                let (received, response) = try await BoundedHTTPReader.read(URLRequest(url: url),
                    configuration: configuration, limit: SidecarSubtitleDocument.maximumBytes) { (200..<300).contains($0.statusCode) }
                guard (200..<300).contains(response.statusCode) else { throw URLError(.badServerResponse) }
                data = received
            } catch BoundedHTTPReader.Failure.tooLarge {
                throw SidecarSubtitleDocument.InvalidSubtitle.sizeLimit
            }
        }
        return try await Task.detached(priority: .userInitiated) {
            try SidecarSubtitleDocument(data: data, format: format, encoding: encoding)
        }.value
    }

    private static func readCoordinated(_ url: URL, limit: Int) throws -> Data {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        var coordinationError: NSError?
        var result: Result<Data, Error>?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [.withoutChanges], error: &coordinationError) { fileURL in
            result = Result {
                let handle = try FileHandle(forReadingFrom: fileURL)
                defer { try? handle.close() }
                return try handle.read(upToCount: limit) ?? Data()
            }
        }
        if let coordinationError { throw coordinationError }
        return try (result ?? .failure(URLError(.cannotOpenFile))).get()
    }

    private static func stageCoordinated(_ url: URL, format: String) throws -> URL {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        var coordinationError: NSError?
        var result: Result<URL, Error>?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [.withoutChanges], error: &coordinationError) { fileURL in
            result = Result {
                guard let size = try fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 64 * 1024 * 1024 else {
                    throw SidecarSubtitleDocument.InvalidSubtitle.sizeLimit
                }
                let local = FileManager.default.temporaryDirectory
                    .appendingPathComponent("ViewArcSubtitle-\(UUID().uuidString)").appendingPathExtension(format)
                try FileManager.default.copyItem(at: fileURL, to: local)
                return local
            }
        }
        if let coordinationError { throw coordinationError }
        return try (result ?? .failure(URLError(.cannotOpenFile))).get()
    }
}
