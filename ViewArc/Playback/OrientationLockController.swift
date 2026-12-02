import UIKit

enum PlaybackScreenOrientation: CaseIterable, Hashable, Identifiable {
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
        let mask: UIInterfaceOrientationMask
        init(mask: UIInterfaceOrientationMask) { self.mask = mask }
    }

    private let requests = NSMapTable<UIWindowScene, Request>.weakToStrongObjects()
    private var ordinaryOrientations: UIInterfaceOrientationMask {
        UIDevice.current.userInterfaceIdiom == .pad ? .all : .allButUpsideDown
    }

    func supportedOrientations(for scene: UIWindowScene?) -> UIInterfaceOrientationMask {
        guard let scene else { return ordinaryOrientations }
        return requests.object(forKey: scene)?.mask ?? ordinaryOrientations
    }

    func setMode(_ mode: PlaybackScreenOrientation, in scene: UIWindowScene,
                 onDenied: @escaping @MainActor () -> Void) {
        guard let mask = mode.mask else {
            requests.removeObject(forKey: scene)
            updateControllers(in: scene)
            return
        }
        let previous = requests.object(forKey: scene)
        let request = Request(mask: mask)
        requests.setObject(request, forKey: scene)
        updateControllers(in: scene)
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { [weak self, weak scene] _ in
            Task { @MainActor in
                guard let self, let scene, self.requests.object(forKey: scene) === request else { return }
                if let previous { self.requests.setObject(previous, forKey: scene) }
                else { self.requests.removeObject(forKey: scene) }
                self.updateControllers(in: scene)
                onDenied()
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
