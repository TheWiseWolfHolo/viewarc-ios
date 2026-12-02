import Foundation

public enum JellyfinError: LocalizedError, Equatable, Sendable {
    case invalidServerAddress
    case invalidCredentials
    case sessionExpired
    case forbidden
    case notFound
    case unavailable
    case quickConnectUnavailable
    case responseTooLarge
    case invalidResponse
    case redirectRejected
    case invalidMediaRoute
    case transcodingRequired
    case transcodingNotAllowed
    case unsupportedMedia
    case network(URLError.Code)
    case httpStatus(Int)

    public var errorDescription: String? {
        switch self {
        case .invalidServerAddress: "Enter a server address such as https://media.example.com/jellyfin."
        case .invalidCredentials: "Jellyfin did not accept those sign-in details."
        case .sessionExpired: "Your Jellyfin session expired. Sign in again to continue."
        case .forbidden: "This Jellyfin account does not have access to the requested content."
        case .notFound: "Jellyfin could not find the requested resource. Check the server path or refresh the library."
        case .unavailable: "The Jellyfin server is temporarily unavailable."
        case .quickConnectUnavailable: "Quick Connect is unavailable or has expired. Start a new request or sign in with a password."
        case .responseTooLarge: "The server response exceeded this app’s size limit."
        case .invalidResponse: "The server returned an unexpected response. Check that this address points to Jellyfin."
        case .redirectRejected: "Enter the Jellyfin server’s final address. The request encountered an unsafe redirect."
        case .invalidMediaRoute: "Jellyfin returned a playback address outside the configured server or path."
        case .transcodingRequired: "This source cannot use the available direct routes. Allow server transcoding to play it."
        case .transcodingNotAllowed: "This Jellyfin account does not have permission to transcode this source."
        case .unsupportedMedia: "Jellyfin did not offer a compatible playback route for this source."
        case .network(let code):
            switch code {
            case .timedOut: "The server took too long to respond."
            case .notConnectedToInternet, .networkConnectionLost: "The network connection was interrupted."
            case .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateNotYetValid,
                 .serverCertificateHasUnknownRoot, .secureConnectionFailed:
                "A secure connection could not be established. Check the server certificate."
            case .appTransportSecurityRequiresSecureConnection:
                "iOS requires a secure connection to this server. Enter its HTTPS address."
            default: "Could not connect to the Jellyfin server. Check its address and your network."
            }
        case .httpStatus(let status): "Jellyfin returned HTTP \(status)."
        }
    }
}
