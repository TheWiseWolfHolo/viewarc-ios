import Foundation

public enum VRProjection: String, CaseIterable, Codable, Identifiable, Sendable {
    case flat, vr180, vr360, curvedCinema, fisheye180, fisheye190, fisheye200, fisheye220, cubemap3x2, eac360

    public var id: Self { self }
    public var isEquirectangular: Bool { self == .vr180 || self == .vr360 }
    public var isFisheye: Bool { circularFieldOfView != nil }

    public var circularFieldOfView: Double? {
        switch self {
        case .fisheye180: 180
        case .fisheye190: 190
        case .fisheye200: 200
        case .fisheye220: 220
        default: nil
        }
    }
}

public enum VRStereoLayout: String, CaseIterable, Codable, Identifiable, Sendable {
    case mono, sideBySide, topBottom
    public var id: Self { self }
}

public enum StereoPacking: String, CaseIterable, Codable, Identifiable, Sendable {
    case automatic, full, half
    public var id: Self { self }
}

public struct VRFormatDetection: Equatable, Sendable {
    public private(set) var projection: VRProjection = .flat
    public private(set) var stereo: VRStereoLayout = .mono
    public private(set) var packing: StereoPacking = .automatic
    public private(set) var eyeSwap = false
    public private(set) var explicitMono = false
    public private(set) var fisheyeLens: VRFisheyeLensProfile?
    public let unsupportedProjection: Bool

    private init(unsupportedProjection: Bool = false) {
        self.unsupportedProjection = unsupportedProjection
    }

    public static func detected(name: String, sourceName: String? = nil, width: Int? = nil, height: Int? = nil,
                         video3DFormat: String? = nil, tags: [String] = [], sourcePath: String? = nil,
                         contextNames: [String] = []) -> Self {
        let path = sourcePath.map { source -> String in
            guard source.hasPrefix("https://") || source.hasPrefix("http://") else { return source }
            return URLComponents(string: source)?.path ?? ""
        }
        let components = path?.split(whereSeparator: { $0 == "/" || $0 == "\\" }).suffix(4).map(String.init) ?? []
        let names = VRNameHints(names: [name, sourceName, components.last].compactMap { $0 })
        let labels = VRNameHints(names: tags)
        let context = VRNameHints(names: contextNames + Array(components.dropLast()))
        let taggedAngles = labels.explicitAngles
        let explicitMono = names.explicitMono || labels.explicitMono
        let sourceLens = names.fisheyeLens ?? (names.explicitAngles.isEmpty && !names.equirectangular ? context.fisheyeLens : nil)
        let fisheyeLens = labels.fisheyeLens ?? (labels.equirectangular || labels.specialProjection != nil ? nil : sourceLens)
        let special = fisheyeLens?.projection ?? labels.specialProjection
            ?? (taggedAngles.isEmpty && !labels.equirectangular ? names.specialProjection : nil)
        guard special != nil || labels.equirectangular || (!names.unsupportedProjection && !labels.unsupportedProjection) else {
            var settings = Self(unsupportedProjection: true)
            settings.explicitMono = explicitMono
            return settings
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
        if stereo == nil { stereo = labels.compoundStereo ?? names.compoundStereo }
        if stereo == nil, fisheyeLens != nil,
           fisheyeLens?.isDualLens == true || names.hasDualFisheye || labels.hasDualFisheye || context.hasDualFisheye
            || (aspect.map { $0 >= 1.55 } ?? false) {
            stereo = StereoHint(layout: .sideBySide, packing: .full)
        }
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
        settings.explicitMono = explicitMono
        settings.fisheyeLens = fisheyeLens
        if explicitMono { stereo = nil }
        settings.stereo = stereo?.layout ?? .mono
        settings.packing = stereo?.packing ?? .automatic
        settings.eyeSwap = settings.stereo != .mono
            && (stereo?.reversed == true || labels.eyeSwap || names.eyeSwap || fisheyeLens?.swapsEyes == true)
        if let special {
            settings.projection = special
        } else if angles.count == 1 {
            settings.projection = angles[0]
        } else if angles.isEmpty, labels.hasPanoramaHint || names.hasPanoramaHint || context.hasPanoramaHint || !context.explicitAngles.isEmpty,
                  let jellyfinStereo, let aspect, let projection = jellyfinStereo.fullPanoramaProjection(for: aspect) {
            settings.projection = projection
        } else if angles.isEmpty, let width, width >= 5_120, let aspect,
                  jellyfinStereo?.layout == .sideBySide, jellyfinStereo?.packing == .full,
                  abs(aspect / 2 - 1) <= 0.04 {
            settings.projection = .vr180
        } else if angles.isEmpty, equirectangular, let aspect,
                  !layoutConflict || stereo != nil,
                  !hints.hasWeakStereoEvidence || stereo != nil {
            let candidates = spherical.filter { projection in
                StereoPacking.packedAspects(projection: projection, layout: settings.stereo, packing: settings.packing)
                    .contains { StereoPacking.matches(aspect, $0) }
            }
            if candidates.count == 1 { settings.projection = candidates[0] }
        }
        if settings.projection.isEquirectangular, settings.stereo != .mono, settings.packing == .automatic, let aspect {
            let full = StereoPacking.fullAspect(for: settings.projection, layout: settings.stereo)
            let half = StereoPacking.monoAspect(for: settings.projection)
            if StereoPacking.matches(aspect, full) { settings.packing = .full }
            if StereoPacking.matches(aspect, half) { settings.packing = .half }
        }
        return settings
    }
}

private struct StereoHint {
    let layout: VRStereoLayout
    let packing: StereoPacking
    var reversed = false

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
        case "sbs2l", "lefttoright": return Self(layout: .sideBySide, packing: .automatic)
        case "sbs2r", "righttoleft": return Self(layout: .sideBySide, packing: .automatic, reversed: true)
        case "ab2l": return Self(layout: .topBottom, packing: .automatic)
        case "ab2r": return Self(layout: .topBottom, packing: .automatic, reversed: true)
        default: return nil
        }
    }
}

private struct VRNameHints {
    private static let equirect = ["equirect", "equirectangular", "equirecticular", "equi"]
    private static let panorama = ["vr", "pano", "panorama", "spherical"] + equirect
    private static let angles = ["180", "360"]
    private static let side = ["sbs", "sidebyside", "lr", "rl", "sbs2l", "sbs2r", "lrf", "rlf"]
    private static let vertical = ["tb", "tab", "ou", "topbottom", "topandbottom", "overunder", "overandunder", "ab2l", "ab2r",
                                   "bt", "bottomtop", "bottomtotop", "tbf", "btf"]
    private static let shortHalf: Set<String> = ["hsbs", "htb", "htab", "hou"]
    private static let shortFull: Set<String> = ["fsbs", "ftb", "ftab", "fou", "lrf", "rlf", "tbf", "btf"]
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
            for angle in ["180", "190", "200", "220"] {
                let degrees = #"(?<![a-z0-9])"# + angle + #"\s*[°度]"#
                let fish = #"(?:双|雙)?[鱼魚]眼"#
                let gap = #"[\s_\-\(\)\[\]]*"#
                if hint.range(of: degrees + gap + fish + "|" + fish + gap + degrees, options: .regularExpression) != nil {
                    terms.insert("fisheye" + angle)
                }
            }
            var words = hint.split { $0.asciiValue == nil || (!$0.isLetter && !$0.isNumber) }.map(String.init)
            let units: Set<String> = ["p", "fps", "hz"]
            for index in words.indices where Self.angles.contains(words[index]) {
                let precedingIsUnit = index > 0 && units.contains(words[index - 1])
                let followingIsUnit = index + 1 < words.count && units.contains(words[index + 1])
                let temperature = index + 1 < words.count && ["c", "f"].contains(words[index + 1]) && hint.contains("°")
                if precedingIsUnit || followingIsUnit || temperature { words[index] += "rate" }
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
        if hints.contains(where: { $0.contains("鱼眼") || $0.contains("魚眼") }) {
            terms.insert("fisheye")
        }
        if hints.contains(where: { $0.contains("双鱼眼") || $0.contains("雙魚眼") }) { terms.insert("dualfisheye") }
        if hints.contains(where: { $0.contains("立方体贴图") }) { terms.insert("cubemap") }
        self.terms = terms
    }

    var unsupportedProjection: Bool {
        specialProjection == nil && !terms.isDisjoint(with: Self.unsupported)
    }

    var specialProjection: VRProjection? {
        if !terms.isDisjoint(with: ["eac", "equiangularcubemap"]) { return .eac360 }
        if terms.contains("cubemap") { return .cubemap3x2 }
        return fisheyeLens?.projection
    }

    var fisheyeLens: VRFisheyeLensProfile? {
        if terms.contains("rf52raw") { return .rf52Raw }
        if terms.contains("rf52") { return .rf52 }
        if terms.contains("mkx200") { return .mkx200 }
        if !terms.isDisjoint(with: ["mkx220", "mkx22"]) { return .mkx220 }
        if terms.contains("vrca220") { return .vrca220 }
        if !terms.isDisjoint(with: ["fisheye220", "220fisheye"]) { return .fisheye220 }
        if !terms.isDisjoint(with: ["fisheye200", "200fisheye"]) { return .fisheye200 }
        if !terms.isDisjoint(with: ["fisheye190", "190fisheye"]) { return .fisheye190 }
        if !terms.isDisjoint(with: ["f180", "180f", "fisheye180", "180fisheye", "vr180fisheyesbs", "vr180fisheyetb"]) {
            return .fisheye180
        }
        if hasDualFisheye || (terms.contains("fisheye") && (explicitAngles.contains(.vr180) || explicitStereo != nil)) {
            return .fisheye180
        }
        return nil
    }

    var hasDualFisheye: Bool { terms.contains("dualfisheye") }
    var explicitMono: Bool { !terms.isDisjoint(with: ["2d", "mono"]) }
    var eyeSwap: Bool { !terms.isDisjoint(with: ["rl", "rlf", "sbs2r", "ab2r", "righttoleft", "bt", "btf", "bottomtop", "bottomtotop"]) }

    var equirectangular: Bool { !terms.isDisjoint(with: Self.equirect) }

    var hasPanoramaHint: Bool { hasChinesePanorama || !terms.isDisjoint(with: Self.panorama) }

    var explicitAngles: [VRProjection] {
        Self.angles.compactMap { angle in
            let marked = Self.panorama.contains { terms.contains($0 + angle) || terms.contains(angle + $0) }
            let separate = terms.contains(angle) && (hasPanoramaHint || explicitStereo != nil || hasWeakStereoEvidence)
            let degrees = ["deg", "degree", "degrees"].contains { terms.contains(angle + $0) }
            guard marked || separate || degrees || terms.contains(angle + "x" + angle) else { return nil }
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

    var compoundStereo: StereoHint? {
        guard terms.contains("180x180"), weakStereoLayouts.count == 1, let layout = weakStereoLayouts.first else { return nil }
        return StereoHint(layout: layout, packing: .automatic)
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
