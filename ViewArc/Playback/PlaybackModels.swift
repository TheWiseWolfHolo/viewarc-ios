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
    var preciseStart = false
    var settings: VRSettings = .init()
    var waitForRequestedNativeTracks = false
    var allowsExternalMediaRedirects = true
    var manualVRFormat: VRVideoFormat?
    var nameIndicatesUnsupportedProjection = false
    var externalSubtitleURL: (@Sendable (MediaStreamInfo) throws -> URL)? = nil
    var translationMedia: AITranslationMedia? = nil
    var choices: ViewingChoices? = nil
    var explicitTracks = false
    var preparationStarted: TimeInterval? = nil
    var checkpoint: (@MainActor @Sendable (PlaybackEvent, Bool) -> Void)? = nil
    var reportLane: PlaybackReportLane? = nil
    var report: (@Sendable (PlaybackEvent) async -> Void)? = nil
}

struct PlaybackTrack: Identifiable, Equatable {
    let id: String
    let title: String
}

/// 同一账号的播放器共用发送顺序。关闭旧播放器后，新播放器的 Start 也要等旧 Stop。
@MainActor
final class PlaybackReportLane {
    private(set) var previous: Task<Void, Never>?

    init(after previous: Task<Void, Never>? = nil) { self.previous = previous }

    @discardableResult
    func enqueue(stopping: Bool, _ operation: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let prior = previous
        let background = stopping ? StopReportBackgroundTask() : nil
        let next = Task { @MainActor in
            defer { background?.end() }
            await prior?.value
            await operation()
        }
        previous = next
        return next
    }
}

@MainActor
final class PlaybackReportQueue {
    private let report: @Sendable (PlaybackEvent) async -> Void
    private let lane: PlaybackReportLane
    private var pendingProgress: UUID?
    var previous: Task<Void, Never>? { lane.previous }

    init(after previous: Task<Void, Never>? = nil, lane: PlaybackReportLane? = nil,
         report: @escaping @Sendable (PlaybackEvent) async -> Void) {
        self.report = report
        self.lane = lane ?? PlaybackReportLane(after: previous)
    }

    func send(_ event: PlaybackEvent) {
        let stopping: Bool
        if case .stopped = event { stopping = true } else { stopping = false }
        let revision: UUID?
        if case .progress = event { revision = UUID() } else { revision = nil }
        pendingProgress = revision
        lane.enqueue(stopping: stopping) { [self] in
            if let revision, revision != pendingProgress { return }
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
