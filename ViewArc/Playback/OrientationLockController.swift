import UIKit

enum PlaybackScreenOrientation: CaseIterable, Hashable, Identifiable, Sendable {
    case automatic, portrait, landscapeLeft, landscapeRight, portraitUpsideDown

    var id: Self { self }

    var title: String {
        switch self {
        case .automatic: "跟随系统"
        case .portrait: "竖屏"
        case .landscapeLeft: "左横屏"
        case .landscapeRight: "右横屏"
        case .portraitUpsideDown: "倒置竖屏"
        }
    }

    var mask: UIInterfaceOrientationMask? {
        switch self {
        case .automatic: nil
        case .portrait: .portrait
        case .landscapeLeft: .landscapeLeft
        case .landscapeRight: .landscapeRight
        case .portraitUpsideDown: .portraitUpsideDown
        }
    }
}

@MainActor
final class OrientationLockController {
    static let shared = OrientationLockController()

    private final class Request: Sendable {
        let mode: PlaybackScreenOrientation
        let mask: UIInterfaceOrientationMask
        init(mode: PlaybackScreenOrientation, mask: UIInterfaceOrientationMask) {
            self.mode = mode
            self.mask = mask
        }
    }

    private let requests = NSMapTable<UIWindowScene, Request>.weakToStrongObjects()
    private var ordinaryOrientations: UIInterfaceOrientationMask {
        UIDevice.current.userInterfaceIdiom == .pad ? .all : .allButUpsideDown
    }

    var availableModes: [PlaybackScreenOrientation] {
        let supported = ordinaryOrientations
        return PlaybackScreenOrientation.allCases.filter { mode in
            guard let mask = mode.mask else { return true }
            return supported.contains(mask)
        }
    }

    func supportedOrientations(for scene: UIWindowScene?) -> UIInterfaceOrientationMask {
        guard let scene else { return ordinaryOrientations }
        return requests.object(forKey: scene)?.mask ?? ordinaryOrientations
    }

    func setMode(_ mode: PlaybackScreenOrientation, in scene: UIWindowScene,
                 onDenied: @escaping @MainActor (PlaybackScreenOrientation) -> Void) {
        guard let mask = mode.mask else {
            requests.removeObject(forKey: scene)
            updateControllers(in: scene)
            return
        }
        let previous = requests.object(forKey: scene)
        let request = Request(mode: mode, mask: mask)
        requests.setObject(request, forKey: scene)
        updateControllers(in: scene)
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { [weak self, weak scene] _ in
            Task { @MainActor in
                guard let self, let scene, self.requests.object(forKey: scene) === request else { return }
                let orientation: UIInterfaceOrientation
                if #available(iOS 26, *) { orientation = scene.effectiveGeometry.interfaceOrientation }
                else { orientation = scene.interfaceOrientation }
                let currentMask = UIInterfaceOrientationMask(rawValue: 1 << orientation.rawValue)
                let restoredMode: PlaybackScreenOrientation
                // The previous choice may also have been denied while this request was pending.
                if let previous, previous.mask == currentMask {
                    self.requests.setObject(Request(mode: previous.mode, mask: previous.mask), forKey: scene)
                    restoredMode = previous.mode
                } else {
                    self.requests.removeObject(forKey: scene)
                    restoredMode = .automatic
                }
                self.updateControllers(in: scene)
                onDenied(restoredMode)
            }
        }
    }

    func preferLandscape(in scene: UIWindowScene?) {
        guard let scene, requests.object(forKey: scene) == nil else { return }
        updateControllers(in: scene)
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscape))
    }

    func finishPlayback(in scene: UIWindowScene?, restorePortrait: Bool) {
        guard let scene else { return }
        requests.removeObject(forKey: scene)
        updateControllers(in: scene)
        if restorePortrait, UIDevice.current.userInterfaceIdiom == .phone {
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait))
        }
    }

    private func updateControllers(in scene: UIWindowScene) {
        for window in scene.windows where window.isKeyWindow {
            var controller = window.rootViewController
            while let current = controller {
                current.setNeedsUpdateOfSupportedInterfaceOrientations()
                controller = current.presentedViewController
            }
        }
    }
}
