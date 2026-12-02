import QuartzCore
import SwiftUI
import UIKit

enum PlayerGestureAdjustment {
    case brightness(Float), volume(Float)
}

struct PlayerGestureOverlay: UIViewRepresentable {
    struct Actions {
        var tap: () -> Void = {}
        var centerDoubleTap: () -> Void = {}
        var skip: (Double) -> Void = { _ in }
        var pan: (CGSize) -> Void = { _ in }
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
    let actions: Actions

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        context.coordinator.install(on: view)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.update(from: self)
    }

    static func dismantleUIView(_ uiView: UIView, coordinator: Coordinator) { coordinator.stop() }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        enum PanAction: Equatable { case rotate, scrub, brightness, volume }

        private var config: PlayerGestureOverlay
        private var panAction: PanAction?
        private var panValue: Float = 0
        private var pressOrigin: CGPoint?
        private var pressRate: Float = 2
        private var link: CADisplayLink?
        private var velocity: CGPoint = .zero
        private var previousFrame: CFTimeInterval?

        init(_ config: PlayerGestureOverlay) { self.config = config }

        func install(on view: UIView) {
            let single = UITapGestureRecognizer(target: self, action: #selector(didTap(_:)))
            let double = UITapGestureRecognizer(target: self, action: #selector(didDoubleTap(_:)))
            double.numberOfTapsRequired = 2
            single.require(toFail: double)
            let pan = UIPanGestureRecognizer(target: self, action: #selector(didPan(_:)))
            pan.maximumNumberOfTouches = 1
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
        }

        func stop() {
            stopInertia()
            if panAction == .scrub { config.actions.scrubCommit(false) }
            panAction = nil
            if pressOrigin != nil { config.actions.temporaryRate(nil) }
            pressOrigin = nil
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            if config.locked { return gestureRecognizer is UITapGestureRecognizer && (gestureRecognizer as? UITapGestureRecognizer)?.numberOfTapsRequired == 1 }
            if gestureRecognizer is UIPinchGestureRecognizer { return config.isVR }
            if let recognizer = gestureRecognizer as? UILongPressGestureRecognizer, let view = recognizer.view {
                let fraction = recognizer.location(in: view).x / max(view.bounds.width, 1)
                return fraction > 0.15 && fraction < 0.85
            }
            return true
        }

        @objc private func didTap(_: UITapGestureRecognizer) { config.actions.tap() }

        @objc private func didDoubleTap(_ gesture: UITapGestureRecognizer) {
            guard let view = gesture.view, !config.locked else { return }
            let fraction = gesture.location(in: view).x / max(view.bounds.width, 1)
            if fraction < 0.32 { config.actions.skip(-config.seekStep) }
            else if fraction > 0.68 { config.actions.skip(config.seekStep) }
            else { config.actions.centerDoubleTap() }
        }

        @objc private func didPinch(_ gesture: UIPinchGestureRecognizer) {
            guard !config.locked, config.isVR else { return }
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
                let fraction = gesture.location(in: view).x / max(view.bounds.width, 1)
                let drag = gesture.velocity(in: view)
                let vertical = abs(drag.y) > abs(drag.x)
                let edge = config.isVR ? 0.15 : 0.4
                if vertical, fraction < edge, let screen = view.window?.windowScene?.screen {
                    panAction = .brightness
                    panValue = Float(screen.brightness)
                } else if vertical, fraction > 1 - edge {
                    panAction = .volume
                    panValue = config.volume
                } else if config.isVR, (edge...(1 - edge)).contains(fraction) {
                    panAction = .rotate
                } else if !config.isVR, !vertical {
                    panAction = .scrub
                } else {
                    panAction = nil
                }
            case .changed:
                let translation = gesture.translation(in: view)
                gesture.setTranslation(.zero, in: view)
                switch panAction {
                case .rotate: config.actions.pan(CGSize(width: translation.x, height: translation.y))
                case .scrub: config.actions.scrub(Double(translation.x / max(view.bounds.width, 1)))
                case .brightness:
                    panValue = min(max(panValue - Float(translation.y / max(view.bounds.height, 1)), 0), 1)
                    view.window?.windowScene?.screen.brightness = CGFloat(panValue)
                    config.actions.adjustment(.brightness(panValue))
                case .volume:
                    panValue = min(max(panValue - Float(translation.y / max(view.bounds.height, 1)), 0), 1)
                    config.actions.adjustment(.volume(panValue))
                case nil: break
                }
            case .ended:
                if panAction == .scrub { config.actions.scrubCommit(true) }
                if panAction == .rotate { startInertia(gesture.velocity(in: view)) }
                panAction = nil
            case .failed, .cancelled:
                if panAction == .scrub { config.actions.scrubCommit(false) }
                panAction = nil
            default: break
            }
        }

        private func startInertia(_ initial: CGPoint) {
            if abs(initial.x) + abs(initial.y) < 50 { return }
            velocity = CGPoint(x: min(max(initial.x, -2200), 2200), y: min(max(initial.y, -2200), 2200))
            let link = CADisplayLink(target: self, selector: #selector(inertia(_:)))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
            link.add(to: .main, forMode: .common)
            self.link = link
        }

        private func stopInertia() {
            link?.invalidate()
            link = nil
            previousFrame = nil
        }

        @objc private func inertia(_ link: CADisplayLink) {
            let dt = min(0.05, link.timestamp - (previousFrame ?? link.timestamp))
            previousFrame = link.timestamp
            let decay = exp(-dt * 7.5)
            config.actions.pan(CGSize(width: velocity.x * CGFloat(dt), height: velocity.y * CGFloat(dt)))
            velocity = CGPoint(x: velocity.x * CGFloat(decay), y: velocity.y * CGFloat(decay))
            if abs(velocity.x) + abs(velocity.y) < 10 { stopInertia() }
        }
    }
}
