import Foundation
import ViewArcCore

enum PlaybackStatus: Equatable { case idle, loading, ready, buffering, ended, failed }

enum PlaybackEvent: Sendable {
    case started(seconds: Double, isPaused: Bool, tracks: PlaybackTrackSelection)
    case progress(seconds: Double, isPaused: Bool, tracks: PlaybackTrackSelection)
    case stopped(seconds: Double, tracks: PlaybackTrackSelection)
}

struct PlaybackInput: Sendable {
    let route: PlaybackRoute
    let authorization: PlaybackAuthorization
    var resumeSeconds: Double = 0
    var settings: VRSettings = .init()
    var waitForRequestedNativeTracks = false
    var allowsExternalMediaRedirects = true
    var manualVRFormat: VRVideoFormat?
    var nameIndicatesUnsupportedProjection = false
    var externalSubtitleURL: (@Sendable (MediaStreamInfo) throws -> URL)? = nil
    var report: (@Sendable (PlaybackEvent) async -> Void)? = nil
}

struct PlaybackTrack: Identifiable, Equatable {
    let id: String
    let title: String
}

@MainActor
final class PlaybackReportQueue {
    private let report: @Sendable (PlaybackEvent) async -> Void
    private var previous: Task<Void, Never>?

    init(report: @escaping @Sendable (PlaybackEvent) async -> Void) {
        self.report = report
    }

    func send(_ event: PlaybackEvent) {
        let prior = previous
        let report = report
        previous = Task {
            await prior?.value
            await report(event)
        }
    }

    func flush() async { await previous?.value }
}
