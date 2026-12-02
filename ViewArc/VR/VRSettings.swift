import CryptoKit
import Foundation
import simd

enum VRProjection: String, CaseIterable, Codable, Identifiable, Sendable {
    case flat, vr180, vr360

    var id: Self { self }
    var title: String {
        switch self {
        case .flat: "普通视频"
        case .vr180: "VR180"
        case .vr360: "360° 全景"
        }
    }
}

enum VRStereoLayout: String, CaseIterable, Codable, Identifiable, Sendable {
    case mono, sideBySide, topBottom

    var id: Self { self }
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
}

enum StereoPacking: String, CaseIterable, Codable, Identifiable, Sendable {
    case automatic, full, half

    var id: Self { self }
    var title: String {
        switch self {
        case .automatic: "自动"
        case .full: "Full"
        case .half: "Half"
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

    var usesMetal: Bool { projection != .flat || stereo != .mono }

    static func inferred(name: String, width: Int? = nil, height: Int? = nil) -> Self {
        let tokens = Set(name.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init))
        var settings = Self()
        if tokens.contains("360") || tokens.contains("vr360") || tokens.contains("360vr") {
            settings.projection = .vr360
        } else if tokens.contains("180") || tokens.contains("vr180") || tokens.contains("180vr") {
            settings.projection = .vr180
        }
        if !tokens.isDisjoint(with: ["sbs", "hsbs", "fsbs", "halfsbs", "fullsbs"]) {
            settings.stereo = .sideBySide
        } else if !tokens.isDisjoint(with: ["tb", "ou", "htab", "ftab", "hou", "fou", "overunder", "topbottom"]) {
            settings.stereo = .topBottom
        } else if tokens.contains("stereo"), settings.projection != .flat,
                  let width, let height, width > 0, height > 0 {
            let monoAspect = settings.projection == .vr180 ? 1.0 : 2.0
            let aspect = Double(width) / Double(height)
            if aspect >= monoAspect * 1.6 { settings.stereo = .sideBySide }
            if aspect <= monoAspect * 0.6 { settings.stereo = .topBottom }
        }
        if !tokens.isDisjoint(with: ["half", "hsbs", "halfsbs", "htab", "hou"]) {
            settings.packing = .half
        } else if !tokens.isDisjoint(with: ["full", "fsbs", "fullsbs", "ftab", "fou"]) {
            settings.packing = .full
        }
        return settings
    }

    var constrainedFieldOfView: Double { fieldOfView.isFinite ? min(max(fieldOfView, 35), 115) : 80 }
    var constrainedSensitivity: Double { sensitivity.isFinite ? min(max(sensitivity, 0.25), 3) : 1 }
    var constrainedPitch: Double { pitch.isFinite ? min(max(pitch, -.pi / 2), .pi / 2) : 0 }
    var constrainedYaw: Double { yaw.isFinite ? yaw.remainder(dividingBy: 2 * .pi) : 0 }

    func flatAspect(for packedAspect: Float) -> Float {
        switch stereo {
        case .mono: packedAspect
        case .sideBySide: packing == .half || (packing == .automatic && packedAspect < 2.65) ? packedAspect : packedAspect / 2
        case .topBottom: packing == .half || (packing == .automatic && packedAspect > 1.2) ? packedAspect : packedAspect * 2
        }
    }
}

enum VRPreferences {
    private static func storageKey(for mediaKey: String) -> String {
        let digest = SHA256.hash(data: Data(mediaKey.utf8)).map { String(format: "%02x", $0) }.joined()
        return "vr.media.\(digest)"
    }

    static func load(for mediaKey: String) -> VRSettings? {
        guard let data = UserDefaults.standard.data(forKey: storageKey(for: mediaKey)) else { return nil }
        return try? JSONDecoder().decode(VRSettings.self, from: data)
    }

    static func save(_ settings: VRSettings, for mediaKey: String) {
        guard let data = try? JSONEncoder().encode(settings) else { return }
        UserDefaults.standard.set(data, forKey: storageKey(for: mediaKey))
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

    // This maps direction vectors in the same coordinate system as Panorama.metal.
    static func textureCoordinate(direction: SIMD3<Float>, projection: VRProjection) -> SIMD2<Float>? {
        guard projection != .flat, simd_length_squared(direction) > 0 else { return nil }
        let ray = simd_normalize(direction)
        // Hemisphere membership uses the z sign: atan2 at exactly ±90° can round one ulp past π/2.
        if projection == .vr180 && ray.z < 0 { return nil }
        let longitude = atan2(ray.x, ray.z)
        let span: Float = projection == .vr180 ? .pi : 2 * .pi
        let longitudeUV = 0.5 + longitude / span
        let u = projection == .vr360 ? longitudeUV - floor(longitudeUV) : longitudeUV
        return SIMD2(u, 0.5 - asin(min(max(ray.y, -1), 1)) / .pi)
    }

    static func eyeTransform(layout: VRStereoLayout, eye: VREye) -> (scale: SIMD2<Float>, offset: SIMD2<Float>) {
        switch layout {
        case .mono: (SIMD2(1, 1), SIMD2(0, 0))
        case .sideBySide: (SIMD2(0.5, 1), SIMD2(eye == .left ? 0 : 0.5, 0))
        case .topBottom: (SIMD2(1, 0.5), SIMD2(0, eye == .left ? 0 : 0.5))
        }
    }
}
