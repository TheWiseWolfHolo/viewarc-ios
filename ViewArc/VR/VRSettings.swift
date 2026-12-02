import CryptoKit
import Foundation
import ViewArcVRCore
import simd

typealias VRProjection = ViewArcVRCore.VRProjection
typealias VRStereoLayout = ViewArcVRCore.VRStereoLayout
typealias StereoPacking = ViewArcVRCore.StereoPacking

extension VRProjection {
    var title: String {
        switch self {
        case .flat: "普通视频"
        case .vr180: "VR180"
        case .vr360: "360° 全景"
        case .curvedCinema: "曲面影院"
        case .fisheye180: "鱼眼 180°"
        case .fisheye190: "鱼眼 190°"
        case .fisheye200: "鱼眼 200°"
        case .fisheye220: "鱼眼 220°"
        case .cubemap3x2: "立方体 3×2"
        case .eac360: "等角立方体"
        }
    }

    var shaderValue: UInt32 {
        switch self {
        case .flat: 0
        case .vr180: 1
        case .vr360: 2
        case .curvedCinema: 3
        case .fisheye180: 4
        case .fisheye190: 5
        case .fisheye200: 6
        case .fisheye220: 7
        case .cubemap3x2: 8
        case .eac360: 9
        }
    }
}

extension VRStereoLayout {
    var shaderValue: UInt32 { self == .mono ? 0 : self == .sideBySide ? 1 : 2 }
    var title: String {
        switch self {
        case .mono: "单目"
        case .sideBySide: "左右 SBS"
        case .topBottom: "上下 TB / OU"
        }
    }
}

enum VREye: String, CaseIterable, Codable, Identifiable, Sendable {
    case left, right

    var id: Self { self }
    var title: String { self == .left ? "左眼" : "右眼" }
    var shaderValue: UInt32 { self == .left ? 0 : 1 }
}

extension StereoPacking {
    var shaderValue: UInt32 { self == .automatic ? 0 : self == .full ? 1 : 2 }
    var title: String {
        switch self {
        case .automatic: "自动"
        case .full: "Full"
        case .half: "Half"
        }
    }
}

enum VRDisplayMode: String, CaseIterable, Codable, Identifiable, Sendable {
    case handheld, headset
    var id: Self { self }
    var title: String { self == .handheld ? "手持" : "双目分屏" }
}

enum VRFlatFill: String, CaseIterable, Codable, Identifiable, Sendable {
    case fit, fill, stretch, ratio16x9, ratio4x3, cinemaScope
    var id: Self { self }
    var title: String {
        switch self {
        case .fit: "适合画面"
        case .fill: "填满画面"
        case .stretch: "拉伸"
        case .ratio16x9: "16:9"
        case .ratio4x3: "4:3"
        case .cinemaScope: "2.35:1"
        }
    }
    var shaderValue: UInt32 {
        switch self {
        case .fit: 0
        case .fill: 1
        case .stretch: 2
        case .ratio16x9: 3
        case .ratio4x3: 4
        case .cinemaScope: 5
        }
    }
}

struct VRSettings: Codable, Hashable, Sendable {
    var projection: VRProjection = .flat
    var stereo: VRStereoLayout = .mono
    var eye: VREye = .left
    var motionEnabled = false
    var fieldOfView: Double = 80
    var sensitivity: Double = 1
    var packing: StereoPacking = .automatic
    var yaw: Double = 0
    var pitch: Double = 0
    var display: VRDisplayMode = .handheld
    var eyeSwap = false
    var horizontalFlip = false
    var verticalFlip = false
    var flatFill: VRFlatFill = .fit
    var horizonLock = true
    var tiltOffset: Double = 0
    var ipdShift: Double = 0
    var distortionK1: Double = 0.22
    var distortionK2: Double = 0.24

    init() {}

    private enum CodingKeys: String, CodingKey {
        case projection, stereo, eye, motionEnabled, fieldOfView, sensitivity, packing, yaw, pitch
        case display, eyeSwap, horizontalFlip, verticalFlip, flatFill, horizonLock, tiltOffset, ipdShift, distortionK1, distortionK2
    }

    init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        projection = try fields.decodeIfPresent(VRProjection.self, forKey: .projection) ?? projection
        stereo = try fields.decodeIfPresent(VRStereoLayout.self, forKey: .stereo) ?? stereo
        eye = try fields.decodeIfPresent(VREye.self, forKey: .eye) ?? eye
        motionEnabled = try fields.decodeIfPresent(Bool.self, forKey: .motionEnabled) ?? motionEnabled
        fieldOfView = try fields.decodeIfPresent(Double.self, forKey: .fieldOfView) ?? fieldOfView
        sensitivity = try fields.decodeIfPresent(Double.self, forKey: .sensitivity) ?? sensitivity
        packing = try fields.decodeIfPresent(StereoPacking.self, forKey: .packing) ?? packing
        yaw = try fields.decodeIfPresent(Double.self, forKey: .yaw) ?? yaw
        pitch = try fields.decodeIfPresent(Double.self, forKey: .pitch) ?? pitch
        display = try fields.decodeIfPresent(VRDisplayMode.self, forKey: .display) ?? display
        eyeSwap = try fields.decodeIfPresent(Bool.self, forKey: .eyeSwap) ?? eyeSwap
        horizontalFlip = try fields.decodeIfPresent(Bool.self, forKey: .horizontalFlip) ?? horizontalFlip
        verticalFlip = try fields.decodeIfPresent(Bool.self, forKey: .verticalFlip) ?? verticalFlip
        flatFill = try fields.decodeIfPresent(VRFlatFill.self, forKey: .flatFill) ?? flatFill
        horizonLock = try fields.decodeIfPresent(Bool.self, forKey: .horizonLock) ?? horizonLock
        tiltOffset = try fields.decodeIfPresent(Double.self, forKey: .tiltOffset) ?? tiltOffset
        ipdShift = try fields.decodeIfPresent(Double.self, forKey: .ipdShift) ?? ipdShift
        distortionK1 = try fields.decodeIfPresent(Double.self, forKey: .distortionK1) ?? distortionK1
        distortionK2 = try fields.decodeIfPresent(Double.self, forKey: .distortionK2) ?? distortionK2
    }

    var usesMetal: Bool {
        projection != .flat || stereo != .mono || display == .headset || horizontalFlip || verticalFlip || flatFill != .fit
    }
    var effectiveEye: VREye { eyeSwap ? (eye == .left ? .right : .left) : eye }
    var renderFlags: UInt32 {
        (display == .headset ? 1 : 0) | (eyeSwap ? 2 : 0) | (horizontalFlip ? 4 : 0) | (verticalFlip ? 8 : 0)
    }
    var constrainedTiltOffset: Double { tiltOffset.isFinite ? min(max(tiltOffset, -45), 45) : 0 }
    var constrainedIPDShift: Double { ipdShift.isFinite ? min(max(ipdShift, -0.2), 0.2) : 0 }
    var constrainedDistortionK1: Double { distortionK1.isFinite ? min(max(distortionK1, 0), 1) : 0.22 }
    var constrainedDistortionK2: Double { distortionK2.isFinite ? min(max(distortionK2, 0), 1) : 0.24 }

    var gpuOptions: [String] {
        ["viewarc_projection=\(projection.shaderValue)", "viewarc_stereo=\(stereo.shaderValue)",
         "viewarc_packing=\(packing.shaderValue)", "viewarc_eye=\(eye.shaderValue)",
         "viewarc_display=\(display == .headset ? 1 : 0)", "viewarc_eye_swap=\(eyeSwap ? 1 : 0)",
         "viewarc_flip_x=\(horizontalFlip ? 1 : 0)", "viewarc_flip_y=\(verticalFlip ? 1 : 0)",
         "viewarc_flat_fill=\(flatFill.shaderValue)", "viewarc_ipd=\(constrainedIPDShift)",
         "viewarc_k1=\(constrainedDistortionK1)", "viewarc_k2=\(constrainedDistortionK2)"]
    }

    var constrainedFieldOfView: Double { fieldOfView.isFinite ? min(max(fieldOfView, 35), 115) : 80 }
    var constrainedSensitivity: Double { sensitivity.isFinite ? min(max(sensitivity, 0.25), 3) : 1 }
    var constrainedPitch: Double { pitch.isFinite ? min(max(pitch, -.pi / 2), .pi / 2) : 0 }
    var constrainedYaw: Double { yaw.isFinite ? yaw.remainder(dividingBy: 2 * .pi) : 0 }

    mutating func pan(horizontal: Double, vertical: Double, viewportHeight: Double, viewportAspect: Double) {
        guard viewportHeight > 0, horizontal.isFinite, vertical.isFinite else { return }
        let anglePerPoint = constrainedFieldOfView * .pi / 180 / viewportHeight * constrainedSensitivity
        let requestedYaw = constrainedYaw - horizontal * anglePerPoint
        if projection == .vr180 {
            let nativeAspect = display == .headset ? viewportAspect * 0.5 : viewportAspect
            let edge = ProjectionMath.yawLimit(verticalFOV: constrainedFieldOfView, viewportAspect: nativeAspect)
            yaw = min(max(requestedYaw, -edge), edge)
        } else {
            yaw = requestedYaw.remainder(dividingBy: 2 * .pi)
        }
        pitch = min(max(constrainedPitch + vertical * anglePerPoint, -85 * .pi / 180), 85 * .pi / 180)
    }

    func suggestsPanorama(width: Int?, height: Int?) -> Bool {
        guard projection == .flat, stereo == .mono, let width, let height, width >= 4096, height > 0 else { return false }
        return abs(Double(width) / Double(height) - 2) <= 0.04
    }

    func flatAspect(for packedAspect: Float) -> Float {
        switch stereo {
        case .mono: packedAspect
        case .sideBySide: packing == .half || (packing == .automatic && packedAspect < 2.65) ? packedAspect : packedAspect / 2
        case .topBottom: packing == .half || (packing == .automatic && packedAspect > 1.2) ? packedAspect : packedAspect * 2
        }
    }
}

extension VRSettings {
    struct Detection: Sendable {
        let settings: VRSettings
        let unsupportedProjection: Bool
    }

    static func inferred(name: String, sourceName: String? = nil, width: Int? = nil, height: Int? = nil,
                         video3DFormat: String? = nil, tags: [String] = [], sourcePath: String? = nil,
                         contextNames: [String] = []) -> Self {
        detected(name: name, sourceName: sourceName, width: width, height: height,
                 video3DFormat: video3DFormat, tags: tags, sourcePath: sourcePath, contextNames: contextNames).settings
    }

    static func detected(name: String, sourceName: String? = nil, width: Int? = nil, height: Int? = nil,
                         video3DFormat: String? = nil, tags: [String] = [], sourcePath: String? = nil,
                         contextNames: [String] = []) -> Detection {
        let detected = VRFormatDetection.detected(name: name, sourceName: sourceName, width: width, height: height,
                                                  video3DFormat: video3DFormat, tags: tags, sourcePath: sourcePath,
                                                  contextNames: contextNames)
        var settings = Self()
        settings.projection = detected.projection
        settings.stereo = detected.stereo
        settings.packing = detected.packing
        settings.eyeSwap = detected.eyeSwap
        return Detection(settings: settings, unsupportedProjection: detected.unsupportedProjection)
    }
}

enum VRPreferences {
    private static func storageKey(for mediaKey: String) -> String {
        let digest = SHA256.hash(data: Data(mediaKey.utf8)).map { String(format: "%02x", $0) }.joined()
        return "vr.media.\(digest)"
    }

    static func load(for mediaKey: String) -> VRSettings? {
        guard let data = UserDefaults.standard.data(forKey: storageKey(for: mediaKey)) else { return nil }
        let decoder = JSONDecoder()
        let local = (try? decoder.decode(PerMediaVROverride.self, from: data))
            ?? (try? decoder.decode(VRSettings.self, from: data)).map(PerMediaVROverride.init)
        return local?.applying(to: GlobalVRPreferences.load().applying(to: VRSettings()))
    }

    static func save(_ settings: VRSettings, for mediaKey: String) {
        guard let data = try? JSONEncoder().encode(PerMediaVROverride(settings)) else { return }
        UserDefaults.standard.set(data, forKey: storageKey(for: mediaKey))
    }
}

struct GlobalVRPreferences: Codable, Hashable, Sendable {
    var motionEnabled = false
    var horizonLock = true
    var fieldOfView: Double = 80
    var sensitivity: Double = 1
    var eye: VREye = .left
    var tiltOffset: Double = 0
    var display: VRDisplayMode = .handheld
    var ipdShift: Double = 0
    var distortionK1: Double = 0.22
    var distortionK2: Double = 0.24
    var libraryProjection: [String: VRProjection] = [:]

    private static let key = "vr.global.v1"

    static func load() -> Self {
        guard let data = UserDefaults.standard.data(forKey: key), let value = try? JSONDecoder().decode(Self.self, from: data) else {
            return Self()
        }
        return value
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) { UserDefaults.standard.set(data, forKey: Self.key) }
    }

    func applying(to source: VRSettings, libraryKey: String? = nil) -> VRSettings {
        var settings = source
        if source.projection == .flat, let libraryKey, let projection = libraryProjection[libraryKey] {
            settings.projection = projection
        }
        settings.motionEnabled = motionEnabled
        settings.horizonLock = horizonLock
        settings.fieldOfView = fieldOfView
        settings.sensitivity = sensitivity
        settings.eye = eye
        settings.tiltOffset = tiltOffset
        settings.display = display
        settings.ipdShift = ipdShift
        settings.distortionK1 = distortionK1
        settings.distortionK2 = distortionK2
        settings.yaw = 0
        settings.pitch = 0
        return settings
    }
}

struct PerMediaVROverride: Codable, Hashable, Sendable {
    let projection: VRProjection
    let stereo: VRStereoLayout
    let packing: StereoPacking
    let eye: VREye?
    let eyeSwap: Bool
    let horizontalFlip: Bool
    let verticalFlip: Bool
    let tiltOffset: Double?
    let flatFill: VRFlatFill

    init(_ settings: VRSettings) {
        let global = GlobalVRPreferences.load()
        projection = settings.projection
        stereo = settings.stereo
        packing = settings.packing
        eye = settings.eye == global.eye ? nil : settings.eye
        eyeSwap = settings.eyeSwap
        horizontalFlip = settings.horizontalFlip
        verticalFlip = settings.verticalFlip
        tiltOffset = settings.tiltOffset == global.tiltOffset ? nil : settings.tiltOffset
        flatFill = settings.flatFill
    }

    func applying(to source: VRSettings) -> VRSettings {
        var settings = source
        settings.projection = projection
        settings.stereo = stereo
        settings.packing = packing
        if let eye { settings.eye = eye }
        settings.eyeSwap = eyeSwap
        settings.horizontalFlip = horizontalFlip
        settings.verticalFlip = verticalFlip
        if let tiltOffset { settings.tiltOffset = tiltOffset }
        settings.flatFill = flatFill
        settings.yaw = 0
        settings.pitch = 0
        return settings
    }
}

enum ProjectionMath {
    static func orientation(yaw: Double, pitch: Double) -> simd_quatf {
        simd_quatf(angle: Float(yaw), axis: SIMD3(0, 1, 0)) *
            simd_quatf(angle: Float(pitch), axis: SIMD3(-1, 0, 0))
    }

    static func relativeDeviceOrientation(reference: simd_quatf, current: simd_quatf) -> simd_quatf {
        let relative = reference.inverse * current
        // Device cameras face toward -Z. The panorama world uses +Z as forward.
        return simd_normalize(simd_quatf(ix: -relative.imag.x, iy: -relative.imag.y,
                                        iz: relative.imag.z, r: relative.real))
    }

    static func yawPitchRoll(_ rotation: simd_quatf) -> SIMD3<Float> {
        let forward = rotation.act(SIMD3<Float>(0, 0, 1))
        let yaw = abs(forward.x) + abs(forward.z) > 0.00001 ? atan2(forward.x, forward.z) : 0
        let pitch = asin(min(max(forward.y, -1), 1))
        let leveled = orientation(yaw: Double(yaw), pitch: Double(pitch))
        let right = (leveled.inverse * rotation).act(SIMD3<Float>(1, 0, 0))
        return SIMD3(yaw, pitch, atan2(right.y, right.x))
    }

    static func yawLimit(verticalFOV: Double, viewportAspect: Double) -> Double {
        EquirectangularProjection.yawLimit(verticalFOV: verticalFOV, viewportAspect: viewportAspect)
    }

    // This maps direction vectors in the same coordinate system as Panorama.metal.
    static func textureCoordinate(direction: SIMD3<Float>, projection: VRProjection) -> SIMD2<Float>? {
        guard projection.isEquirectangular else { return nil }
        return EquirectangularProjection.textureCoordinate(direction: direction, hemispherical: projection == .vr180)
    }

    static func eyeTransform(layout: VRStereoLayout, eye: VREye) -> (scale: SIMD2<Float>, offset: SIMD2<Float>) {
        switch layout {
        case .mono: (SIMD2(1, 1), SIMD2(0, 0))
        case .sideBySide: (SIMD2(0.5, 1), SIMD2(eye == .left ? 0 : 0.5, 0))
        case .topBottom: (SIMD2(1, 0.5), SIMD2(0, eye == .left ? 0 : 0.5))
        }
    }
}
