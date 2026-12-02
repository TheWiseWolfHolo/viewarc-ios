import Foundation
import ViewArcPlaybackCore

enum SidecarSubtitleStore {
    static func stageNativeFile(_ url: URL) async throws -> URL {
        let format = url.pathExtension.lowercased()
        guard url.isFileURL, ["ass", "ssa", "sup"].contains(format) else {
            throw SidecarSubtitleDocument.InvalidSubtitle.format
        }
        return try await Task.detached(priority: .userInitiated) {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 64 * 1024 * 1024 else {
                throw SidecarSubtitleDocument.InvalidSubtitle.sizeLimit
            }
            let local = FileManager.default.temporaryDirectory
                .appendingPathComponent("ViewArcSubtitle-\(UUID().uuidString)").appendingPathExtension(format)
            try FileManager.default.copyItem(at: url, to: local)
            return local
        }.value
    }

    static func load(_ url: URL, codec: String?, encoding: SubtitleEncoding) async throws -> SidecarSubtitleDocument {
        guard let format = codec.flatMap(SidecarSubtitleFormat.init(name:)) ?? SidecarSubtitleFormat(name: url.pathExtension) else {
            throw SidecarSubtitleDocument.InvalidSubtitle.format
        }
        let data: Data
        if url.isFileURL {
            data = try await Task.detached(priority: .userInitiated) { () throws -> Data in
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                return try handle.read(upToCount: SidecarSubtitleDocument.maximumBytes + 1) ?? Data()
            }.value
        } else {
            guard let target = URLComponents(url: url, resolvingAgainstBaseURL: false), target.scheme == "http",
                  target.host == "127.0.0.1", target.port != nil, target.user == nil, target.password == nil else {
                throw URLError(.unsupportedURL)
            }
            let (bytes, response) = try await URLSession.shared.bytes(from: url)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { throw URLError(.badServerResponse) }
            guard http.expectedContentLength <= Int64(SidecarSubtitleDocument.maximumBytes) else {
                throw SidecarSubtitleDocument.InvalidSubtitle.sizeLimit
            }
            var received = Data()
            for try await byte in bytes {
                guard received.count < SidecarSubtitleDocument.maximumBytes else { throw SidecarSubtitleDocument.InvalidSubtitle.sizeLimit }
                received.append(byte)
            }
            data = received
        }
        return try await Task.detached(priority: .userInitiated) {
            try SidecarSubtitleDocument(data: data, format: format, encoding: encoding)
        }.value
    }
}
