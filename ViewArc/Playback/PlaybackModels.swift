import Foundation
import UIKit
import ViewArcCore

enum PlaybackStatus: Equatable { case idle, loading, ready, buffering, ended, failed }

enum PlaybackEvent: Sendable {
    case started(seconds: Double, isPaused: Bool, tracks: PlaybackTrackSelection)
    case progress(seconds: Double, isPaused: Bool, tracks: PlaybackTrackSelection, duration: Double? = nil)
    case stopped(seconds: Double, tracks: PlaybackTrackSelection, duration: Double? = nil, completed: Bool = false)
}

struct PlaybackInput: Sendable {
    let route: PlaybackRoute
    let authorization: PlaybackAuthorization?
    var resumeSeconds: Double = 0
    var settings: VRSettings = .init()
    var waitForRequestedNativeTracks = false
    var allowsExternalMediaRedirects = true
    var manualVRFormat: VRVideoFormat?
    var nameIndicatesUnsupportedProjection = false
    var externalSubtitleURL: (@Sendable (MediaStreamInfo) throws -> URL)? = nil
    var translationMedia: AITranslationMedia? = nil
    var report: (@Sendable (PlaybackEvent) async -> Void)? = nil
}

struct PlaybackTrack: Identifiable, Equatable {
    let id: String
    let title: String
}

@MainActor
final class PlaybackReportQueue {
    private let report: @Sendable (PlaybackEvent) async -> Void
    private(set) var previous: Task<Void, Never>?

    init(after previous: Task<Void, Never>? = nil, report: @escaping @Sendable (PlaybackEvent) async -> Void) {
        self.report = report
        self.previous = previous
    }

    func send(_ event: PlaybackEvent) {
        let prior = previous
        let report = report
        let background: StopReportBackgroundTask?
        if case .stopped = event { background = StopReportBackgroundTask() }
        else { background = nil }
        previous = Task {
            defer { background?.end() }
            await prior?.value
            await report(event)
        }
    }

    func flush() async { await previous?.value }
}

@MainActor
private final class StopReportBackgroundTask {
    private var identifier: UIBackgroundTaskIdentifier = .invalid

    init() {
        identifier = UIApplication.shared.beginBackgroundTask(withName: "ViewArc.PlaybackStopped") { [weak self] in
            Task { @MainActor [weak self] in self?.end() }
        }
    }

    func end() {
        guard identifier != .invalid else { return }
        let finished = identifier
        identifier = .invalid
        UIApplication.shared.endBackgroundTask(finished)
    }
}
