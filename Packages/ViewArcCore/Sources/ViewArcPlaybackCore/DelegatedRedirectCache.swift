import Foundation

// Kept only for the lifetime of one relay. Delegated URLs can contain CDN signatures.
public struct DelegatedRedirectCache {
    public struct Entry {
        public let url: URL
        public let host: String
        public let expiry: Date
    }

    private(set) var entry: Entry?

    public init() {}

    public mutating func validEntry(at now: Date = Date()) -> Entry? {
        if let entry, entry.expiry <= now { self.entry = nil }
        return entry
    }

    public mutating func store(url: URL, host: String, now: Date = Date()) {
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        var expiry = now.addingTimeInterval(300)
        let fields = components?.queryItems ?? []
        for field in fields where ["exp", "expires"].contains(field.name.lowercased()) {
            if let value = field.value, let timestamp = TimeInterval(value), timestamp.isFinite, timestamp > 0 {
                expiry = min(expiry, Date(timeIntervalSince1970: timestamp))
            }
        }
        if let date = fields.first(where: { $0.name.caseInsensitiveCompare("X-Amz-Date") == .orderedSame })?.value,
           let expires = fields.first(where: { $0.name.caseInsensitiveCompare("X-Amz-Expires") == .orderedSame })?.value,
           let seconds = TimeInterval(expires), seconds.isFinite, seconds >= 0 {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
            if let issued = formatter.date(from: date) { expiry = min(expiry, issued.addingTimeInterval(seconds)) }
        }
        expiry = expiry.addingTimeInterval(-15)
        guard expiry > now else { return }
        entry = Entry(url: url, host: host, expiry: expiry)
    }

    public mutating func invalidate(_ failedURL: URL) {
        if entry?.url == failedURL { entry = nil }
    }
}
