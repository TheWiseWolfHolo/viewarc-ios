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

extension VRSettings {
    struct Detection: Sendable {
        let settings: VRSettings
        let unsupportedProjection: Bool
    }

    static func inferred(name: String, sourceName: String? = nil, width: Int? = nil, height: Int? = nil,
                         video3DFormat: String? = nil, tags: [String] = []) -> Self {
        detected(name: name, sourceName: sourceName, width: width, height: height,
                 video3DFormat: video3DFormat, tags: tags).settings
    }

    static func detected(name: String, sourceName: String? = nil, width: Int? = nil, height: Int? = nil,
                         video3DFormat: String? = nil, tags: [String] = []) -> Detection {
        let names = VRNameHints(names: [name, sourceName].compactMap { $0 })
        let labels = VRNameHints(names: tags)
        let taggedAngles = labels.explicitAngles
        guard taggedAngles.contains(.vr180) || (!names.unsupportedProjection && !labels.unsupportedProjection) else {
            return Detection(settings: Self(), unsupportedProjection: true)
        }
        let aspect: Double? = if let width, let height, width > 0, height > 0 {
            Double(width) / Double(height)
        } else { nil }
        let angles = taggedAngles.contains(.vr180) ? [.vr180] : (taggedAngles.isEmpty ? names.explicitAngles : taggedAngles)
        let equirectangular = labels.equirectangular || names.equirectangular
        let layoutConflict = labels.conflictingLayouts || names.conflictingLayouts
        let spherical: [VRProjection] = if !angles.isEmpty { angles }
            else if equirectangular { [.vr180, .vr360] }
            else { [] }
        let jellyfinStereo = StereoHint.jellyfin(video3DFormat)
        var stereo = jellyfinStereo ?? labels.explicitStereo ?? names.explicitStereo
        let hints = labels.hasWeakStereoEvidence ? labels : names
        if stereo == nil, !layoutConflict, let aspect, !spherical.isEmpty {
            let layoutCandidates = hints.weakStereoLayouts
            let matching = layoutCandidates.filter { layout in
                spherical.contains { projection in
                    if hints.hasDirectionalAlias {
                        return StereoPacking.packedAspects(projection: projection, layout: layout, packing: .automatic)
                            .contains { StereoPacking.matches(aspect, $0) }
                    }
                    return StereoPacking.matches(aspect, StereoPacking.fullAspect(for: projection, layout: layout))
                }
            }
            if matching.count == 1 {
                stereo = StereoHint(layout: matching[0], packing: hints.hasDirectionalAlias ? .automatic : .full)
            }
        }
        var settings = Self()
        settings.stereo = stereo?.layout ?? .mono
        settings.packing = stereo?.packing ?? .automatic
        if angles.count == 1 {
            settings.projection = angles[0]
        } else if angles.isEmpty, labels.hasPanoramaHint || names.hasPanoramaHint,
                  let jellyfinStereo, let aspect, let projection = jellyfinStereo.fullPanoramaProjection(for: aspect) {
            settings.projection = projection
        } else if angles.isEmpty, equirectangular, let aspect,
                  !layoutConflict || stereo != nil,
                  !hints.hasWeakStereoEvidence || stereo != nil {
            let candidates = spherical.filter { projection in
                StereoPacking.packedAspects(projection: projection, layout: settings.stereo, packing: settings.packing)
                    .contains { StereoPacking.matches(aspect, $0) }
            }
            if candidates.count == 1 { settings.projection = candidates[0] }
        }
        if settings.projection != .flat, settings.stereo != .mono, settings.packing == .automatic, let aspect {
            let full = StereoPacking.fullAspect(for: settings.projection, layout: settings.stereo)
            let half = StereoPacking.monoAspect(for: settings.projection)
            if StereoPacking.matches(aspect, full) { settings.packing = .full }
            if StereoPacking.matches(aspect, half) { settings.packing = .half }
        }
        return Detection(settings: settings, unsupportedProjection: false)
    }
}

private struct StereoHint {
    let layout: VRStereoLayout
    let packing: StereoPacking

    func fullPanoramaProjection(for aspect: Double) -> VRProjection? {
        guard packing == .full, layout != .mono else { return nil }
        let projection: VRProjection = layout == .sideBySide ? .vr180 : .vr360
        return StereoPacking.matches(aspect, StereoPacking.fullAspect(for: projection, layout: layout)) ? projection : nil
    }

    static func jellyfin(_ value: String?) -> Self? {
        let key = value?.lowercased().filter { $0.isLetter || $0.isNumber }
        switch key {
        case "fullsidebyside": return Self(layout: .sideBySide, packing: .full)
        case "halfsidebyside": return Self(layout: .sideBySide, packing: .half)
        case "fulltopandbottom": return Self(layout: .topBottom, packing: .full)
        case "halftopandbottom": return Self(layout: .topBottom, packing: .half)
        default: return nil
        }
    }
}

private struct VRNameHints {
    private static let equirect = ["equirect", "equirectangular", "equirecticular", "equi"]
    private static let panorama = ["vr", "pano", "panorama", "spherical"] + equirect
    private static let angles = ["180", "360"]
    private static let side = ["sbs", "sidebyside"]
    private static let vertical = ["tb", "tab", "ou", "topbottom", "topandbottom", "overunder", "overandunder"]
    private static let shortHalf: Set<String> = ["hsbs", "htb", "htab", "hou"]
    private static let shortFull: Set<String> = ["fsbs", "ftb", "ftab", "fou"]
    private static let unsupported = ["fisheye", "dualfisheye", "cubemap", "eac", "equiangularcubemap"]
    private let terms: Set<String>
    private let hasChinesePanorama: Bool

    init(names: [String]) {
        let hints = names.map { String($0.prefix(600)).lowercased() }
        hasChinesePanorama = hints.contains { $0.contains("全景") }
        var terms = Set<String>()
        for hint in hints {
            for angle in Self.angles where hint.range(of: #"(?<![a-z0-9])"# + angle + #"\s*°(?![cf]\b)"#,
                                                      options: .regularExpression) != nil {
                terms.insert(angle + "deg")
            }
            var words = hint.split { $0.asciiValue == nil || (!$0.isLetter && !$0.isNumber) }.map(String.init)
            let units: Set<String> = ["p", "fps", "hz"]
            for index in words.indices where Self.angles.contains(words[index]) {
                let precedingIsUnit = index > 0 && units.contains(words[index - 1])
                let followingIsUnit = index + 1 < words.count && units.contains(words[index + 1])
                if precedingIsUnit || followingIsUnit { words[index] += "rate" }
            }
            for start in words.indices {
                for end in (start + 1)...min(start + 4, words.count) {
                    terms.insert(words[start..<end].joined())
                }
            }
        }
        let stereoMarkers = Set(Self.side + Self.vertical + ["mono", "stereo", "3d", "3dh", "3dv"])
            .union(Self.shortHalf).union(Self.shortFull)
            .union((Self.side + Self.vertical).flatMap { ["half" + $0, "full" + $0] })
        let suffixes = stereoMarkers.union(Self.unsupported)
        for angle in Self.angles {
            for marker in Self.panorama.flatMap({ [$0 + angle, angle + $0] }) {
                for suffix in suffixes where terms.contains(marker + suffix) || terms.contains(suffix + marker) {
                    terms.formUnion([marker, suffix])
                }
            }
        }
        if hints.contains(where: { $0.contains("鱼眼") || $0.contains("魚眼") || $0.contains("立方体贴图") }) {
            terms.insert("fisheye")
        }
        self.terms = terms
    }

    var unsupportedProjection: Bool {
        !terms.isDisjoint(with: Self.unsupported) ||
            terms.contains { $0.contains("fisheye") || $0.contains("cubemap") }
    }

    var equirectangular: Bool { !terms.isDisjoint(with: Self.equirect) }

    var hasPanoramaHint: Bool { hasChinesePanorama || !terms.isDisjoint(with: Self.panorama) }

    var explicitAngles: [VRProjection] {
        Self.angles.compactMap { angle in
            let marked = Self.panorama.contains { terms.contains($0 + angle) || terms.contains(angle + $0) }
            let separate = terms.contains(angle) && hasPanoramaHint
            let degrees = ["deg", "degree", "degrees"].contains { terms.contains(angle + $0) }
            guard marked || separate || degrees else { return nil }
            return angle == "180" ? .vr180 : .vr360
        }
    }

    var conflictingLayouts: Bool { hasSideBySide && hasTopBottom }

    var explicitStereo: StereoHint? {
        guard !conflictingLayouts else { return nil }
        let layout: VRStereoLayout = hasSideBySide ? .sideBySide : (hasTopBottom ? .topBottom : .mono)
        guard layout != .mono else { return nil }
        let markers = layout == .sideBySide ? Self.side : Self.vertical
        let half = matchesPacking("half", markers) || !terms.isDisjoint(with: Self.shortHalf)
        let full = matchesPacking("full", markers) || !terms.isDisjoint(with: Self.shortFull)
        return StereoHint(layout: layout, packing: half == full ? .automatic : (half ? .half : .full))
    }

    var hasDirectionalAlias: Bool { terms.contains("3dh") || terms.contains("3dv") }
    var hasWeakStereoEvidence: Bool { hasDirectionalAlias || !terms.isDisjoint(with: ["stereo", "3d"]) }

    var weakStereoLayouts: [VRStereoLayout] {
        if hasDirectionalAlias {
            if terms.contains("3dh") == terms.contains("3dv") { return [] }
            return [terms.contains("3dh") ? .sideBySide : .topBottom]
        }
        return hasWeakStereoEvidence ? [.sideBySide, .topBottom] : []
    }

    private var hasSideBySide: Bool {
        !terms.isDisjoint(with: Self.side + ["hsbs", "fsbs"]) ||
            matchesPacking("half", Self.side) || matchesPacking("full", Self.side)
    }

    private var hasTopBottom: Bool {
        !terms.isDisjoint(with: Self.vertical + ["htb", "ftb", "htab", "ftab", "hou", "fou"]) ||
            matchesPacking("half", Self.vertical) || matchesPacking("full", Self.vertical)
    }

    private func matchesPacking(_ packing: String, _ layouts: [String]) -> Bool {
        layouts.contains { terms.contains(packing + $0) || terms.contains($0 + packing) }
    }
}

private extension StereoPacking {
    static func monoAspect(for projection: VRProjection) -> Double { projection == .vr180 ? 1 : 2 }

    static func fullAspect(for projection: VRProjection, layout: VRStereoLayout) -> Double {
        let mono = monoAspect(for: projection)
        switch layout {
        case .mono: return mono
        case .sideBySide: return mono * 2
        case .topBottom: return mono / 2
        }
    }

    static func packedAspects(projection: VRProjection, layout: VRStereoLayout, packing: Self) -> [Double] {
        if layout == .mono || packing == .half { return [monoAspect(for: projection)] }
        let full = fullAspect(for: projection, layout: layout)
        return packing == .full ? [full] : [full, monoAspect(for: projection)]
    }

    static func matches(_ observed: Double, _ expected: Double) -> Bool { abs(observed / expected - 1) <= 0.08 }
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
