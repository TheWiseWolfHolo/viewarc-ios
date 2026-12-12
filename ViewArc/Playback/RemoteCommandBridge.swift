import AVFoundation
import AVKit
import MediaPlayer
import SwiftUI

@MainActor
final class RemoteCommandBridge {
    struct Actions {
        let setPlaying: (Bool) -> Void
        let toggle: () -> Void
        let seek: (Double) -> Void
        let skip: (Double) -> Void
        var previous: (() -> Void)?
        var next: (() -> Void)?
    }

    private var registrations: [(MPRemoteCommand, Any)] = []
    private var actions: Actions?

    func activate(_ actions: Actions, skipInterval: Double = 10, canSeek: Bool) {
        deactivate()
        self.actions = actions
        let center = MPRemoteCommandCenter.shared()
        center.skipForwardCommand.preferredIntervals = [NSNumber(value: skipInterval)]
        center.skipBackwardCommand.preferredIntervals = [NSNumber(value: skipInterval)]
        bind(center.playCommand) { $0.setPlaying(true) }
        bind(center.pauseCommand) { $0.setPlaying(false) }
        bind(center.togglePlayPauseCommand) { $0.toggle() }
        center.skipForwardCommand.isEnabled = canSeek
        center.skipBackwardCommand.isEnabled = canSeek
        if canSeek {
            bind(center.skipForwardCommand) { $0.skip(skipInterval) }
            bind(center.skipBackwardCommand) { $0.skip(-skipInterval) }
        }
        if actions.previous != nil { bind(center.previousTrackCommand) { $0.previous?() } }
        if actions.next != nil { bind(center.nextTrackCommand) { $0.next?() } }
        let seek = center.changePlaybackPositionCommand
        seek.isEnabled = canSeek
        guard canSeek else { return }
        let target = seek.addTarget { [weak self] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let position = event.positionTime
            Task { @MainActor [weak self] in self?.actions?.seek(position) }
            return .success
        }
        registrations.append((seek, target))
    }

    func publish(title: String, subtitle: String?, duration: Double, position: Double, rate: Float) {
        var info: [String: Any] = [MPMediaItemPropertyTitle: title,
                                   MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.video.rawValue,
                                   MPNowPlayingInfoPropertyPlaybackRate: rate]
        if let subtitle { info[MPMediaItemPropertyAlbumTitle] = subtitle }
        if duration.isFinite, duration > 0 { info[MPMediaItemPropertyPlaybackDuration] = duration }
        if position.isFinite { info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = max(0, position) }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    func deactivate() {
        for (command, registration) in registrations {
            command.removeTarget(registration)
            command.isEnabled = false
        }
        if actions != nil { MPNowPlayingInfoCenter.default().nowPlayingInfo = nil }
        registrations.removeAll()
        actions = nil
    }

    private func bind(_ command: MPRemoteCommand, action: @escaping @MainActor (Actions) -> Void) {
        command.isEnabled = true
        let target = command.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in
                if let actions = self?.actions { action(actions) }
            }
            return .success
        }
        registrations.append((command, target))
    }
}

struct PlayerAirPlayPicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.prioritizesVideoDevices = true
        view.tintColor = .white
        return view
    }

    func updateUIView(_ view: AVRoutePickerView, context: Context) {}
}

@MainActor
final class PlayerPictureInPicture: NSObject, AVPictureInPictureControllerDelegate {
    private weak var layer: AVPlayerLayer?
    private var controller: AVPictureInPictureController?
    private var possibilityObservation: NSKeyValueObservation?
    var isPossible: Bool { controller?.isPictureInPicturePossible == true }
    var isActive: Bool { controller?.isPictureInPictureActive == true }
    var onFailure: (() -> Void)?
    var onActiveChanged: ((Bool) -> Void)?
    var onPossibleChanged: ((Bool) -> Void)?

    func attach(_ layer: AVPlayerLayer?) {
        guard layer !== self.layer else { return }
        let wasActive = isActive
        possibilityObservation = nil
        controller?.delegate = nil
        if wasActive { controller?.stopPictureInPicture() }
        self.layer = layer
        controller = layer.flatMap { AVPictureInPictureController(playerLayer: $0) }
        controller?.delegate = self
        possibilityObservation = controller?.observe(\.isPictureInPicturePossible, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in
                guard let self else { return }
                self.onPossibleChanged?(self.isPossible)
            }
        }
        // 这里会在 SwiftUI 更新或拆除视图的过程中被调用，同步改状态会触发独占访问崩溃。
        let possibleChanged = onPossibleChanged
        let activeChanged = onActiveChanged
        let possible = isPossible
        Task { @MainActor in
            possibleChanged?(possible)
            if wasActive { activeChanged?(false) }
        }
    }

    func toggle() {
        if isActive { controller?.stopPictureInPicture() }
        else if isPossible { controller?.startPictureInPicture() }
    }

    nonisolated func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
        notify(ObjectIdentifier(controller), active: true)
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        notify(ObjectIdentifier(controller), active: false)
    }

    nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController,
                                                failedToStartPictureInPictureWithError error: any Error) {
        notify(ObjectIdentifier(controller), active: false, failed: true)
    }

    private nonisolated func notify(_ id: ObjectIdentifier, active: Bool, failed: Bool = false) {
        Task { @MainActor [weak self] in
            guard let self, let controller = self.controller, ObjectIdentifier(controller) == id else { return }
            self.onActiveChanged?(active)
            if failed { self.onFailure?() }
        }
    }
}
