import CryptoKit
import Foundation
import ViewArcCore
import ViewArcVRCore
import simd

typealias VRProjection = ViewArcVRCore.VRProjection
typealias VRStereoLayout = ViewArcVRCore.VRStereoLayout
typealias StereoPacking = ViewArcVRCore.StereoPacking
typealias VRFisheyeCurve = ViewArcVRCore.VRFisheyeCurve
typealias VRFisheyeAspectMode = ViewArcVRCore.VRFisheyeAspectMode
typealias VRFisheyeLensProfile = ViewArcVRCore.VRFisheyeLensProfile
typealias VRFisheyeCalibration = ViewArcVRCore.VRFisheyeCalibration

extension VRFisheyeCurve {
    var title: String {
        switch self {
        case .equidistant: "等距"
        case .equisolid: "等立体角"
        case .stereographic: "球极投影"
        case .polynomial: "多项式"
        }
    }
}

extension VRFisheyeAspectMode {
    var title: String { self == .preserveCircle ? "自动保圆" : "铺满单眼" }
}

extension VRFisheyeLensProfile {
    var title: String {
        switch self {
        case .rf52: "Canon RF52"
        case .rf52Raw: "R5 原片"
        case .mkx200: "MKX200"
        case .mkx220: "MKX220"
        case .vrca220: "VRCA220"
        case .equisolid180: "等立体角 180°"
        default: projection.title
        }
    }
}

extension VRFisheyeCalibration {
    var shaderFlags: UInt32 { curve.rawValue | (aspectMode.rawValue << 4) }
    var shaderParams: SIMD4<Float> {
        let lens = constrained
        return SIMD4(Float(lens.fieldOfView * .pi / 360), Float(lens.circleScale), 0.006, 0)
    }
    var shaderOffsets: SIMD4<Float> {
        let lens = constrained
        return SIMD4(Float(lens.offsetX), Float(lens.offsetY), Float(lens.eyeOffsetX), Float(lens.eyeOffsetY))
    }
    var shaderPolynomial: SIMD4<Float> {
        let warp = Float(constrained.radialWarp)
        return SIMD4(1 - warp, 0, warp, 0)
    }
}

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
        case .dualFisheye360: "360° 前后双鱼眼"
        case .cylindrical180: "180° 柱面"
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
        case .dualFisheye360: 10
        case .cylindrical180: 11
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
    var projection: VRProjection = .flat {
        didSet {
            guard projection != oldValue else { return }
            fisheye = .default(for: projection)
            fisheyeLens = nil
            cubePadding = nil
        }
    }
    var stereo: VRStereoLayout = .mono
    var sourceDeclaresMono = false
    var eye: VREye = .left
    var motionEnabled = true
    var fieldOfView: Double = 80
    var sensitivity: Double = 1
    var packing: StereoPacking = .automatic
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
    var fisheye = VRFisheyeCalibration()
    var fisheyeLens: VRFisheyeLensProfile?
    var cubePadding: UInt32?

    init() {}

    private enum CodingKeys: String, CodingKey {
        case projection, stereo, eye, motionEnabled, fieldOfView, sensitivity, packing, sourceDeclaresMono
        case display, eyeSwap, horizontalFlip, verticalFlip, flatFill, horizonLock, tiltOffset, ipdShift, distortionK1, distortionK2
        case fisheye, fisheyeLens, cubePadding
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
        sourceDeclaresMono = try fields.decodeIfPresent(Bool.self, forKey: .sourceDeclaresMono) ?? false
        fisheye = try fields.decodeIfPresent(VRFisheyeCalibration.self, forKey: .fisheye) ?? .default(for: projection)
        fisheyeLens = try fields.decodeIfPresent(VRFisheyeLensProfile.self, forKey: .fisheyeLens)
        cubePadding = try fields.decodeIfPresent(UInt32.self, forKey: .cubePadding)
    }

    var requiresProjection: Bool {
        projection != .flat || stereo != .mono || display == .headset || horizontalFlip || verticalFlip
            || (flatFill != .fit && flatFill != .fill && flatFill != .stretch)
    }

    // mpv 的画幅调整由着色器处理，系统图层可以直接完成普通缩放。
    var usesMetal: Bool { requiresProjection || flatFill != .fit }
    var effectiveEye: VREye { eyeSwap ? (eye == .left ? .right : .left) : eye }
    var renderFlags: UInt32 {
        (display == .headset ? 1 : 0) | (eyeSwap ? 2 : 0) | (horizontalFlip ? 4 : 0) | (verticalFlip ? 8 : 0)
    }
    var constrainedTiltOffset: Double { tiltOffset.isFinite ? min(max(tiltOffset, -45), 45) : 0 }
    var constrainedIPDShift: Double { ipdShift.isFinite ? min(max(ipdShift, -0.2), 0.2) : 0 }
    var constrainedDistortionK1: Double { distortionK1.isFinite ? min(max(distortionK1, 0), 1) : 0.22 }
    var constrainedDistortionK2: Double { distortionK2.isFinite ? min(max(distortionK2, 0), 1) : 0.24 }

    var constrainedFieldOfView: Double { fieldOfView.isFinite ? min(max(fieldOfView, 35), 115) : 80 }
    var constrainedSensitivity: Double { sensitivity.isFinite ? min(max(sensitivity, 0.25), 3) : 1 }
    var projectionYawLimit: Double? {
        if projection.isFisheye { return fisheye.constrainedFieldOfView * .pi / 360 }
        return projection == .vr180 || projection == .cylindrical180 ? .pi / 2 : nil
    }
    var projectionParameters: SIMD4<Float> {
        var values = fisheye.shaderParams
        values.w = Float(cubePadding ?? 0)
        return values
    }
    func suggestsPanorama(width: Int?, height: Int?) -> Bool {
        let canUseFullSideBySide = stereo == .sideBySide && packing != .half
        guard projection == .flat, stereo == .mono || canUseFullSideBySide,
              let width, let height, width >= 4096, height > 0 else { return false }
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
        settings.sourceDeclaresMono = detected.explicitMono
        if let lens = detected.fisheyeLens {
            settings.fisheye = lens.calibration
            settings.fisheyeLens = lens
        }
        return Detection(settings: settings, unsupportedProjection: detected.unsupportedProjection)
    }
}

enum VRPreferences {
    private static func storageKey(for mediaKey: String) -> String {
        let digest = SHA256.hash(data: Data(mediaKey.utf8)).map { String(format: "%02x", $0) }.joined()
        return "vr.media.\(digest)"
    }

    static func load(for formatKey: String, legacyKey: String? = nil) -> VRSettings? {
        let data = UserDefaults.standard.data(forKey: storageKey(for: formatKey))
            ?? legacyKey.flatMap { UserDefaults.standard.data(forKey: storageKey(for: $0)) }
        guard let data else { return nil }
        let decoder = JSONDecoder()
        let local = (try? decoder.decode(PerMediaVROverride.self, from: data))
            ?? (try? decoder.decode(VRSettings.self, from: data)).map(PerMediaVROverride.init)
        return local?.applying(to: GlobalVRPreferences.load().applying(to: VRSettings()))
    }

    static func save(_ settings: VRSettings, for formatKey: String) {
        guard let data = try? JSONEncoder().encode(PerMediaVROverride(settings)) else { return }
        UserDefaults.standard.set(data, forKey: storageKey(for: formatKey))
    }
}

struct GlobalVRPreferences: Codable, Hashable, Sendable {
    var motionEnabled = true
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

    static func libraryKey(_ profile: AccountProfile, library: String) -> String {
        ThumbnailCacheKey.digest(["library", profile.id, library])
    }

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

    func applying(to source: VRSettings, libraryKey: String? = nil, width: Int? = nil, height: Int? = nil) -> VRSettings {
        var settings = source
        if let libraryKey, let projection = libraryProjection[libraryKey] {
            if source.projection == .flat { settings.projection = projection }
            if settings.projection == projection,
               settings.stereo == .mono, !source.sourceDeclaresMono,
               let width, let height, width > 0, height > 0 {
                let aspect = Double(width) / Double(height)
                if projection.isFisheye, abs(aspect - 2) <= 0.08 {
                    settings.stereo = .sideBySide
                    settings.packing = .full
                } else {
                    (settings.stereo, settings.packing) = VRFormatDetection.stereoGeometry(
                        projection: projection, aspect: aspect, layout: nil)
                }
            }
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
        return settings
    }
}

struct PerMediaVROverride: Codable, Hashable, Sendable {
    let projection: VRProjection
    let stereo: VRStereoLayout
    let packing: StereoPacking
    let eye: VREye?
    let motionEnabled: Bool?
    let horizonLock: Bool?
    let eyeSwap: Bool
    let horizontalFlip: Bool
    let verticalFlip: Bool
    let tiltOffset: Double?
    let flatFill: VRFlatFill
    let fisheye: VRFisheyeCalibration?
    let fisheyeLens: VRFisheyeLensProfile?
    let cubePadding: UInt32?

    init(_ settings: VRSettings) {
        let global = GlobalVRPreferences.load()
        projection = settings.projection
        stereo = settings.stereo
        packing = settings.packing
        eye = settings.eye == global.eye ? nil : settings.eye
        motionEnabled = settings.motionEnabled == global.motionEnabled ? nil : settings.motionEnabled
        horizonLock = settings.horizonLock == global.horizonLock ? nil : settings.horizonLock
        eyeSwap = settings.eyeSwap
        horizontalFlip = settings.horizontalFlip
        verticalFlip = settings.verticalFlip
        tiltOffset = settings.tiltOffset == global.tiltOffset ? nil : settings.tiltOffset
        flatFill = settings.flatFill
        fisheye = settings.projection.isFisheye ? settings.fisheye : nil
        fisheyeLens = settings.fisheyeLens
        cubePadding = settings.cubePadding
    }

    func applying(to source: VRSettings) -> VRSettings {
        var settings = source
        settings.projection = projection
        settings.stereo = stereo
        settings.packing = packing
        if let eye { settings.eye = eye }
        if let motionEnabled { settings.motionEnabled = motionEnabled }
        if let horizonLock { settings.horizonLock = horizonLock }
        settings.eyeSwap = eyeSwap
        settings.horizontalFlip = horizontalFlip
        settings.verticalFlip = verticalFlip
        if let tiltOffset { settings.tiltOffset = tiltOffset }
        settings.flatFill = flatFill
        settings.fisheye = fisheye ?? .default(for: projection)
        settings.fisheyeLens = fisheyeLens
        settings.cubePadding = cubePadding
        return settings
    }
}

enum ProjectionMath {
    static func orientation(yaw: Double, pitch: Double) -> simd_quatf {
        simd_quatf(angle: Float(yaw), axis: SIMD3(0, 1, 0)) *
            simd_quatf(angle: Float(pitch), axis: SIMD3(-1, 0, 0))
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
