import AVFAudio
import Foundation

@MainActor
final class AudioLifecycleController {
    enum Event {
        case interruptionBegan
        case interruptionEnded(shouldResume: Bool)
        case disconnectedOutput
        case servicesReset
    }

    private final class Observers {
        var tokens: [any NSObjectProtocol] = []

        func removeAll() {
            for token in tokens { NotificationCenter.default.removeObserver(token) }
            tokens.removeAll()
        }

        deinit { removeAll() }
    }

    private let observers = Observers()
    private(set) var isActive = false

    func observe(_ handler: @escaping @MainActor @Sendable (Event) -> Void) {
        observers.removeAll()
        let center = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()
        observers.tokens.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: session, queue: .main) { notice in
            let value = notice.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            guard let value, let type = AVAudioSession.InterruptionType(rawValue: value) else { return }
            let options = AVAudioSession.InterruptionOptions(rawValue: notice.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0)
            MainActor.assumeIsolated {
                switch type {
                case .began: handler(.interruptionBegan)
                case .ended: handler(.interruptionEnded(shouldResume: options.contains(.shouldResume)))
                @unknown default: break
                }
            }
        })
        observers.tokens.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: session, queue: .main) { notice in
            guard (notice.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt)
                    == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue else { return }
            MainActor.assumeIsolated { handler(.disconnectedOutput) }
        })
        observers.tokens.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { handler(.servicesReset) }
        })
    }

    func activate() throws {
        guard !isActive else { return }
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .moviePlayback)
        try? session.setPreferredSampleRate(48_000)
        try? session.setPreferredIOBufferDuration(0.02)
        try session.setActive(true)
        isActive = true
    }

    func invalidateActivation() { isActive = false }

    func deactivate() {
        guard isActive else { return }
        isActive = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    func stopObserving() { observers.removeAll() }
}
