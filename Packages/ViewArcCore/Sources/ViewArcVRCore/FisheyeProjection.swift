import Foundation

public enum VRFisheyeCurve: UInt32, CaseIterable, Codable, Identifiable, Sendable {
    case equidistant, equisolid, stereographic, polynomial
    public var id: Self { self }
}

public enum VRFisheyeAspectMode: UInt32, CaseIterable, Codable, Identifiable, Sendable {
    case preserveCircle, fillEye
    public var id: Self { self }
}

public struct VRFisheyeCalibration: Codable, Hashable, Sendable {
    public var fieldOfView: Double
    public var curve: VRFisheyeCurve
    public var circleScale: Double
    public var offsetX: Double
    public var offsetY: Double
    public var eyeOffsetX: Double
    public var eyeOffsetY: Double
    public var radialWarp: Double
    public var aspectMode: VRFisheyeAspectMode

    public init(fieldOfView: Double = 180, curve: VRFisheyeCurve = .equidistant, circleScale: Double = 1,
                offsetX: Double = 0, offsetY: Double = 0, eyeOffsetX: Double = 0, eyeOffsetY: Double = 0,
                radialWarp: Double = 0, aspectMode: VRFisheyeAspectMode = .preserveCircle) {
        self.fieldOfView = fieldOfView
        self.curve = curve
        self.circleScale = circleScale
        self.offsetX = offsetX
        self.offsetY = offsetY
        self.eyeOffsetX = eyeOffsetX
        self.eyeOffsetY = eyeOffsetY
        self.radialWarp = radialWarp
        self.aspectMode = aspectMode
    }

    private enum CodingKeys: String, CodingKey {
        case fieldOfView, curve, circleScale, offsetX, offsetY, eyeOffsetX, eyeOffsetY, radialWarp, aspectMode
    }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        self.init(fieldOfView: try fields.decodeIfPresent(Double.self, forKey: .fieldOfView) ?? 180,
                  curve: try fields.decodeIfPresent(VRFisheyeCurve.self, forKey: .curve) ?? .equidistant,
                  circleScale: try fields.decodeIfPresent(Double.self, forKey: .circleScale) ?? 1,
                  offsetX: try fields.decodeIfPresent(Double.self, forKey: .offsetX) ?? 0,
                  offsetY: try fields.decodeIfPresent(Double.self, forKey: .offsetY) ?? 0,
                  eyeOffsetX: try fields.decodeIfPresent(Double.self, forKey: .eyeOffsetX) ?? 0,
                  eyeOffsetY: try fields.decodeIfPresent(Double.self, forKey: .eyeOffsetY) ?? 0,
                  radialWarp: try fields.decodeIfPresent(Double.self, forKey: .radialWarp) ?? 0,
                  aspectMode: try fields.decodeIfPresent(VRFisheyeAspectMode.self, forKey: .aspectMode) ?? .preserveCircle)
    }

    public static func `default`(for projection: VRProjection) -> Self {
        Self(fieldOfView: projection.circularFieldOfView ?? 180)
    }

    public var constrainedFieldOfView: Double { Self.bounded(fieldOfView, within: 140...250, fallback: 180) }

    public var constrained: Self {
        Self(fieldOfView: constrainedFieldOfView, curve: curve,
             circleScale: Self.bounded(circleScale, within: 0.5...1.5, fallback: 1),
             offsetX: Self.bounded(offsetX, within: -0.25...0.25),
             offsetY: Self.bounded(offsetY, within: -0.25...0.25),
             eyeOffsetX: Self.bounded(eyeOffsetX, within: -0.15...0.15),
             eyeOffsetY: Self.bounded(eyeOffsetY, within: -0.15...0.15),
             radialWarp: Self.bounded(radialWarp, within: -0.25...0.25), aspectMode: aspectMode)
    }

    private static func bounded(_ value: Double, within range: ClosedRange<Double>, fallback: Double = 0) -> Double {
        value.isFinite ? min(max(value, range.lowerBound), range.upperBound) : fallback
    }
}

public enum VRFisheyeLensProfile: String, CaseIterable, Codable, Identifiable, Sendable {
    case fisheye180, fisheye190, rf52, rf52Raw, fisheye200, mkx200, fisheye220, mkx220, vrca220, equisolid180

    public var id: Self { self }

    public var projection: VRProjection {
        switch self {
        case .fisheye180, .equisolid180: .fisheye180
        case .fisheye190, .rf52, .rf52Raw: .fisheye190
        case .fisheye200, .mkx200: .fisheye200
        case .fisheye220, .mkx220, .vrca220: .fisheye220
        }
    }

    public var calibration: VRFisheyeCalibration {
        VRFisheyeCalibration(fieldOfView: projection.circularFieldOfView ?? 180,
                             curve: self == .equisolid180 ? .equisolid : .equidistant,
                             circleScale: self == .rf52Raw ? 0.96 : 1)
    }

    public var isDualLens: Bool {
        switch self {
        case .rf52, .rf52Raw, .mkx200, .mkx220, .vrca220: true
        case .fisheye180, .fisheye190, .fisheye200, .fisheye220, .equisolid180: false
        }
    }

    public var swapsEyes: Bool { self == .rf52Raw }
}
