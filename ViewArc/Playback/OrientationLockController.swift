import UIKit

@MainActor
final class OrientationLockController {
    static let shared = OrientationLockController()
    private var ordinaryOrientations: UIInterfaceOrientationMask {
        UIDevice.current.userInterfaceIdiom == .pad ? .all : .allButUpsideDown
    }
    private var lockedOrientations: UIInterfaceOrientationMask?
    var supportedOrientations: UIInterfaceOrientationMask { lockedOrientations ?? ordinaryOrientations }

    func setLocked(_ locked: Bool, scene: UIWindowScene?) {
        if locked, let scene {
            let orientation: UIInterfaceOrientation
            if #available(iOS 26, *) { orientation = scene.effectiveGeometry.interfaceOrientation }
            else { orientation = scene.interfaceOrientation }
            switch orientation {
            case .portrait: lockedOrientations = .portrait
            case .portraitUpsideDown: lockedOrientations = .portraitUpsideDown
            case .landscapeLeft: lockedOrientations = .landscapeLeft
            case .landscapeRight: lockedOrientations = .landscapeRight
            default: break
            }
        } else {
            lockedOrientations = nil
        }
        update(scene, orientations: supportedOrientations)
    }

    func preferLandscape(in scene: UIWindowScene?) {
        guard lockedOrientations == nil else { return }
        update(scene, orientations: .landscape)
    }

    func finishPlayback(in scene: UIWindowScene?, restorePortrait: Bool) {
        lockedOrientations = nil
        update(scene, orientations: restorePortrait && UIDevice.current.userInterfaceIdiom == .phone ? .portrait : ordinaryOrientations)
    }

    private func update(_ scene: UIWindowScene?, orientations: UIInterfaceOrientationMask) {
        guard let scene else { return }
        for window in scene.windows where window.isKeyWindow {
            window.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
        }
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: orientations))
    }
}
