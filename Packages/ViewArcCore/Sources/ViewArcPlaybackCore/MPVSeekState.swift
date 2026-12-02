public struct MPVSeekState {
    public init() {}
    public enum Outcome: Equatable { case completed, rejected(Int32) }

    private var requestID: UInt64?
    private var acknowledged = false
    private var observedSeek = false
    private var restarted = false
    private var rejection: Int32?

    public var pending: Bool { requestID != nil }

    public static func usesKeyframes(width: Int64?, height: Int64?) -> Bool {
        (width ?? 0) >= 3_840 || (height ?? 0) >= 2_160
    }

    public static func flags(width: Int64?, height: Int64?) -> String {
        usesKeyframes(width: width, height: height) ? "absolute+keyframes" : "absolute+exact"
    }

    public mutating func begin(_ id: UInt64) {
        self = Self()
        requestID = id
    }

    public mutating func reply(id: UInt64, code: Int32) {
        guard requestID == id else { return }
        if code < 0 { rejection = code }
        else { acknowledged = true }
    }

    public mutating func seekStarted() {
        // mpv queues an absolute seek, replies, then emits SEEK from the playloop.
        // Events before this request's reply can still belong to the previous seek.
        guard acknowledged else { return }
        observedSeek = true
        restarted = false
    }

    public mutating func playbackRestarted() {
        if observedSeek { restarted = true }
    }

    public mutating func expire(id: UInt64) -> Bool {
        guard requestID == id else { return false }
        self = Self()
        return true
    }

    public mutating func takeOutcome(engineSeeking: Bool) -> Outcome? {
        if let rejection {
            self = Self()
            return .rejected(rejection)
        }
        guard acknowledged, restarted, !engineSeeking else { return nil }
        self = Self()
        return .completed
    }
}
