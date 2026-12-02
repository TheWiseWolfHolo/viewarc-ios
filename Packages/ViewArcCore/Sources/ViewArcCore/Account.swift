import Foundation

public struct AccountProfile: Hashable, Identifiable, Codable, Sendable {
    public let server: ServerAddress
    public let serverName: String
    public let userID: String
    public let username: String

    public var id: String { server.url.absoluteString + "\u{1F}" + userID }

    public init(server: ServerAddress, serverName: String, userID: String, username: String) {
        self.server = server
        self.serverName = serverName
        self.userID = userID
        self.username = username
    }
}

public struct JellyfinAccount: Sendable, CustomStringConvertible, CustomReflectable {
    public let profile: AccountProfile
    let accessToken: String

    init(profile: AccountProfile, accessToken: String) throws {
        guard !accessToken.isEmpty, accessToken.utf8.count <= 1_024,
              !accessToken.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw JellyfinError.invalidResponse
        }
        self.profile = profile
        self.accessToken = accessToken
    }

    public init(profile: AccountProfile, keychainCredential: Data) throws {
        guard let token = String(data: keychainCredential, encoding: .utf8) else { throw JellyfinError.invalidResponse }
        try self.init(profile: profile, accessToken: token)
    }

    public var keychainCredential: Data { Data(accessToken.utf8) }
    public var description: String { "JellyfinAccount" }
    public var customMirror: Mirror { Mirror(self, children: [:]) }
}

public struct QuickConnectChallenge: Sendable, CustomStringConvertible, CustomReflectable {
    public let code: String
    let secret: String
    let server: ServerAddress

    public var description: String { "QuickConnectChallenge" }
    public var customMirror: Mirror { Mirror(self, children: [:]) }
}

public struct PlaybackAuthorization: Sendable, CustomStringConvertible, CustomReflectable {
    public let server: ServerAddress
    public let headerValue: String
    private let accessToken: String

    init(server: ServerAddress, headerValue: String, accessToken: String) {
        self.server = server
        self.headerValue = headerValue
        self.accessToken = accessToken
    }

    public func permits(_ url: URL) -> Bool { server.permits(url) }

    /// Checks URL text for this account's token, including percent-encoded redirect parameters.
    public func containsCredential(in url: URL) -> Bool {
        let credential = Data(accessToken.utf8)
        var value = Data(url.absoluteString.utf8)
        while true {
            if value.range(of: credential) != nil { return true }
            guard let decoded = Self.unescapeURLBytes(value) else { return false }
            value = decoded
        }
    }

    public var description: String { "PlaybackAuthorization" }
    public var customMirror: Mirror { Mirror(self, children: [:]) }

    private static func unescapeURLBytes(_ bytes: Data) -> Data? {
        // Keep checking valid escapes when unrelated signed values contain opaque bytes.
        var decoded = Data()
        decoded.reserveCapacity(bytes.count)
        var index = bytes.startIndex
        while index < bytes.endIndex {
            let byte = bytes[index]
            if byte == 37, index + 2 < bytes.endIndex,
               let high = hexValue(bytes[index + 1]), let low = hexValue(bytes[index + 2]) {
                decoded.append((high << 4) | low)
                index += 3
            } else {
                decoded.append(byte)
                index += 1
            }
        }
        return decoded.count < bytes.count ? decoded : nil
    }

    private static func hexValue(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 48...57: byte - 48
        case 65...70: byte - 55
        case 97...102: byte - 87
        default: nil
        }
    }
}
