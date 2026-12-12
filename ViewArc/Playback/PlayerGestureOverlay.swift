import QuartzCore
import SwiftUI
import UIKit

enum PlayerGestureAdjustment {
    case brightness(Float), volume(Float)
}

enum PlayerPanIntent: Equatable {
    case rotate, scrub, brightness, volume

    static func resolve(isVR: Bool, origin: CGFloat, translation: CGPoint, velocity: CGPoint) -> Self? {
        let vertical = isVR ? abs(velocity.y) > abs(velocity.x) * 1.4 && abs(translation.y) >= 4
                            : abs(velocity.y) > abs(velocity.x) * 1.25 && abs(translation.y) >= 4
        let horizontal = abs(velocity.x) > abs(velocity.y) * 1.15 && abs(translation.x) >= 4
        let edge = isVR ? 0.14 : 0.35
        if vertical, origin < edge { return .brightness }
        if vertical, origin > 1 - edge { return .volume }
        if isVR { return .rotate }
        if horizontal { return .scrub }
        return vertical ? nil : .scrub
    }
}

struct PlayerGestureOverlay: UIViewRepresentable {
    struct Actions {
        var tap: () -> Void = {}
        var centerDoubleTap: () -> Void = {}
        var skip: (Double) -> Void = { _ in }
        var pan: (CGSize) -> Void = { _ in }
        var panEnded: (CGSize) -> Void = { _ in }
        var stopInertia: () -> Void = {}
        var pinch: (CGFloat) -> Void = { _ in }
        var temporaryRate: (Float?) -> Void = { _ in }
        var scrub: (Double) -> Void = { _ in }
        var scrubCommit: (Bool) -> Void = { _ in }
        var adjustment: (PlayerGestureAdjustment) -> Void = { _ in }
    }

    let isVR: Bool
    let locked: Bool
    var seekStep: Double = 10
    var volume: Float = 1
    var doubleTapEnabled = true
    let actions: Actions

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UIView {
        let view = Surface()
        view.isMultipleTouchEnabled = true
        view.onTouchDown = { [weak coordinator = context.coordinator] in coordinator?.stopInertia() }
        context.coordinator.install(on: view)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.update(from: self)
    }

    static func dismantleUIView(_ uiView: UIView, coordinator: Coordinator) { coordinator.stop() }

    private final class Surface: UIView {
        var onTouchDown: (() -> Void)?

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
            onTouchDown?()
            super.touchesBegan(touches, with: event)
        }
    }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        private var config: PlayerGestureOverlay
        private var panAction: PlayerPanIntent?
        private var panValue: Float = 0
        private var pressOrigin: CGPoint?
        private var pressRate: Float = 2
        private weak var singleTap: UITapGestureRecognizer?
        private weak var doubleTap: UITapGestureRecognizer?
        private var panVelocity = CGPoint.zero
        private var velocityTimestamp: CFTimeInterval?

        init(_ config: PlayerGestureOverlay) { self.config = config }

        func install(on view: UIView) {
            let single = UITapGestureRecognizer(target: self, action: #selector(didTap(_:)))
            let double = UITapGestureRecognizer(target: self, action: #selector(didDoubleTap(_:)))
            double.numberOfTapsRequired = 2
            double.isEnabled = config.doubleTapEnabled && !config.locked
            singleTap = single
            doubleTap = double
            let pan = UIPanGestureRecognizer(target: self, action: #selector(didPan(_:)))
            pan.maximumNumberOfTouches = 1
            pan.allowedScrollTypesMask = .continuous
            let pinch = UIPinchGestureRecognizer(target: self, action: #selector(didPinch(_:)))
            let hold = UILongPressGestureRecognizer(target: self, action: #selector(didHold(_:)))
            hold.minimumPressDuration = 0.35
            hold.allowableMovement = 12
            let gestures: [UIGestureRecognizer] = [single, double, pan, pinch, hold]
            for gesture in gestures {
                gesture.delegate = self
                view.addGestureRecognizer(gesture)
            }
        }

        func update(from next: PlayerGestureOverlay) {
            if (next.locked && !config.locked) || next.isVR != config.isVR { stop() }
            config = next
            let allowDoubleTap = config.doubleTapEnabled && !config.locked
            if doubleTap?.isEnabled != allowDoubleTap { doubleTap?.isEnabled = allowDoubleTap }
        }

        func stop() {
            stopInertia()
            if panAction == .scrub { config.actions.scrubCommit(false) }
            panAction = nil
            if pressOrigin != nil { config.actions.temporaryRate(nil) }
            pressOrigin = nil
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRequireFailureOf other: UIGestureRecognizer) -> Bool {
            config.doubleTapEnabled && !config.locked && gestureRecognizer === singleTap && other === doubleTap
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            if config.locked { return gestureRecognizer is UITapGestureRecognizer && (gestureRecognizer as? UITapGestureRecognizer)?.numberOfTapsRequired == 1 }
            if let recognizer = gestureRecognizer as? UILongPressGestureRecognizer, let view = recognizer.view {
                let fraction = recognizer.location(in: view).x / max(view.bounds.width, 1)
                return fraction > 0.15 && fraction < 0.85
            }
            return true
        }

        @objc private func didTap(_: UITapGestureRecognizer) { config.actions.tap() }

        @objc private func didDoubleTap(_ gesture: UITapGestureRecognizer) {
            guard let view = gesture.view, config.doubleTapEnabled, !config.locked else { return }
            let fraction = gesture.location(in: view).x / max(view.bounds.width, 1)
            if fraction < 0.32 { config.actions.skip(-config.seekStep) }
            else if fraction > 0.68 { config.actions.skip(config.seekStep) }
            else { config.actions.centerDoubleTap() }
        }

        @objc private func didPinch(_ gesture: UIPinchGestureRecognizer) {
            guard !config.locked else { return }
            if !config.isVR {
                if gesture.state == .ended, gesture.scale > 1.12 || gesture.scale < 0.88 {
                    config.actions.pinch(gesture.scale)
                }
                return
            }
            if gesture.state == .began { stopInertia() }
            if gesture.state == .changed, gesture.scale.isFinite, gesture.scale > 0 {
                config.actions.pinch(gesture.scale)
                gesture.scale = 1
            }
        }

        @objc private func didHold(_ gesture: UILongPressGestureRecognizer) {
            guard let view = gesture.view, !config.locked else { return }
            let location = gesture.location(in: view)
            switch gesture.state {
            case .began:
                stopInertia()
                pressOrigin = location
                pressRate = 2
                config.actions.temporaryRate(2)
            case .changed:
                guard let pressOrigin else { return }
                let rate: Float = pressOrigin.y - location.y > 45 ? 3 : 2
                if rate != pressRate { pressRate = rate; config.actions.temporaryRate(rate) }
            case .ended, .cancelled, .failed:
                if pressOrigin != nil { config.actions.temporaryRate(nil) }
                pressOrigin = nil
            default: break
            }
        }

        @objc private func didPan(_ gesture: UIPanGestureRecognizer) {
            guard let view = gesture.view, !config.locked, pressOrigin == nil else { return }
            switch gesture.state {
            case .began:
                stopInertia()
                let translation = gesture.translation(in: view)
                let origin = (gesture.location(in: view).x - translation.x) / max(view.bounds.width, 1)
                panAction = PlayerPanIntent.resolve(isVR: config.isVR, origin: origin, translation: translation,
                                                    velocity: gesture.velocity(in: view))
                switch panAction {
                case .brightness:
                    if let screen = view.window?.windowScene?.screen { panValue = Float(screen.brightness) }
                    else { panAction = config.isVR ? .rotate : nil }
                case .volume:
                    panValue = config.volume
                default:
                    break
                }
                velocityTimestamp = nil
                consumePan(gesture, in: view)
            case .changed:
                consumePan(gesture, in: view)
            case .ended:
                consumePan(gesture, in: view)
                if panAction == .scrub { config.actions.scrubCommit(true) }
                if panAction == .rotate {
                    config.actions.panEnded(CGSize(width: panVelocity.x, height: panVelocity.y))
                }
                panAction = nil
            case .failed, .cancelled:
                if panAction == .scrub { config.actions.scrubCommit(false) }
                panAction = nil
            default: break
            }
        }

        private func consumePan(_ gesture: UIPanGestureRecognizer, in view: UIView) {
            let translation = gesture.translation(in: view)
            let isRotation = panAction == .rotate
            if isRotation { samplePanVelocity(gesture.velocity(in: view), finishing: gesture.state == .ended) }
            gesture.setTranslation(.zero, in: view)
            if isRotation {
                config.actions.pan(CGSize(width: translation.x, height: translation.y))
                return
            }
            guard translation != .zero else { return }
            switch panAction {
            case .scrub: config.actions.scrub(Double(translation.x / max(view.bounds.width, 1)))
            case .brightness:
                panValue = min(max(panValue - Float(translation.y / max(view.bounds.height, 1)), 0), 1)
                config.actions.adjustment(.brightness(panValue))
            case .volume:
                panValue = min(max(panValue - Float(translation.y / max(view.bounds.height, 1)), 0), 1)
                config.actions.adjustment(.volume(panValue))
            case .rotate, nil: break
            }
        }

        private func samplePanVelocity(_ velocity: CGPoint, finishing: Bool) {
            guard velocity.x.isFinite, velocity.y.isFinite else { return }
            let now = CACurrentMediaTime()
            defer { velocityTimestamp = now }
            guard let previous = velocityTimestamp else { panVelocity = velocity; return }
            let elapsed = now - previous
            if finishing, velocity == .zero {
                if elapsed > 0.12 { panVelocity = .zero }
                return
            }
            let weight = CGFloat(-expm1(-24 * max(elapsed, 1.0 / 240)))
            panVelocity.x += (velocity.x - panVelocity.x) * weight
            panVelocity.y += (velocity.y - panVelocity.y) * weight
        }

        func stopInertia() { config.actions.stopInertia() }
    }
}
