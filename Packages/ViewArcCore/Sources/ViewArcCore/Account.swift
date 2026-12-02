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

    public func permits(_ url: URL) -> Bool { server.permits(url) }
    public var description: String { "PlaybackAuthorization" }
    public var customMirror: Mirror { Mirror(self, children: [:]) }
}
