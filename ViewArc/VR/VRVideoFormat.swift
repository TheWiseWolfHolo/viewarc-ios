import AVFoundation
import CoreMedia
import Foundation
import ViewArcVRCore

struct VRVideoFormat: Codable, Equatable, Sendable {
    var projection: VRProjection
    var stereo: VRStereoLayout
    var packing: StereoPacking
    var eyeSwap: Bool
    var sourceDeclaresMono: Bool
    var fisheye: VRFisheyeCalibration
    var fisheyeLens: VRFisheyeLensProfile?
    var cubePadding: UInt32?

    init(settings: VRSettings) {
        projection = settings.projection
        stereo = settings.stereo
        packing = settings.packing
        eyeSwap = settings.eyeSwap
        sourceDeclaresMono = settings.sourceDeclaresMono
        fisheye = settings.fisheye
        fisheyeLens = settings.fisheyeLens
        cubePadding = settings.cubePadding
    }

    private enum CodingKeys: String, CodingKey {
        case projection, stereo, packing, eyeSwap, sourceDeclaresMono, fisheye, fisheyeLens, cubePadding
    }

    init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        projection = try fields.decode(VRProjection.self, forKey: .projection)
        stereo = try fields.decode(VRStereoLayout.self, forKey: .stereo)
        packing = try fields.decode(StereoPacking.self, forKey: .packing)
        eyeSwap = try fields.decodeIfPresent(Bool.self, forKey: .eyeSwap) ?? false
        sourceDeclaresMono = try fields.decodeIfPresent(Bool.self, forKey: .sourceDeclaresMono) ?? false
        fisheye = try fields.decodeIfPresent(VRFisheyeCalibration.self, forKey: .fisheye) ?? .default(for: projection)
        fisheyeLens = try fields.decodeIfPresent(VRFisheyeLensProfile.self, forKey: .fisheyeLens)
        cubePadding = try fields.decodeIfPresent(UInt32.self, forKey: .cubePadding)
    }

    var title: String {
        let projectionTitle = fisheyeLens?.title ?? projection.title
        return stereo == .mono ? projectionTitle : "\(projectionTitle) · \(stereo.title)"
    }

    func apply(to settings: inout VRSettings) {
        settings.projection = projection
        settings.stereo = stereo
        settings.packing = packing
        settings.eyeSwap = eyeSwap
        settings.sourceDeclaresMono = sourceDeclaresMono
        settings.fisheye = fisheye
        settings.fisheyeLens = fisheyeLens
        settings.cubePadding = cubePadding
    }

    mutating func selectProjection(_ projection: VRProjection) {
        guard self.projection != projection else { return }
        self.projection = projection
        if fisheyeLens?.swapsEyes == true { eyeSwap = false }
        fisheye = .default(for: projection)
        fisheyeLens = nil
        cubePadding = nil
    }
}

enum VRVideoFormatPreferences {
    private static func key(for sourceKey: String) -> String { "vr.explicitFormat.v1.\(sourceKey)" }

    static func load(for sourceKey: String) -> VRVideoFormat? {
        guard let data = UserDefaults.standard.data(forKey: key(for: sourceKey)) else { return nil }
        return try? JSONDecoder().decode(VRVideoFormat.self, from: data)
    }

    static func save(_ format: VRVideoFormat?, for sourceKey: String) {
        if let format, let data = try? JSONEncoder().encode(format) {
            UserDefaults.standard.set(data, forKey: key(for: sourceKey))
        } else {
            UserDefaults.standard.removeObject(forKey: key(for: sourceKey))
        }
    }
}

struct EmbeddedVRVideoFormat: Sendable {
    enum Projection: Hashable, Sendable { case vr180, vr360, fisheye, cubemap3x2, eac360, unsupported }

    let projection: Projection?
    let stereo: VRStereoLayout?
    let eyeSwap: Bool?
    let cubePadding: UInt32?
    let aspect: Double?

    init(projection: Projection?, stereo: VRStereoLayout?, eyeSwap: Bool? = nil, cubePadding: UInt32? = nil,
         aspect: Double? = nil) {
        self.projection = projection
        self.stereo = stereo
        self.eyeSwap = eyeSwap
        self.cubePadding = cubePadding
        self.aspect = aspect
    }

    static func read(from asset: AVAsset) async throws -> Self? {
        guard let video = try await asset.loadTracks(withMediaType: .video).first else { return nil }
        return Self(descriptions: try await video.load(.formatDescriptions))
    }

    init(descriptions: [CMFormatDescription]) {
        let formats = descriptions.map(Self.init(description:))
        let projections = Set(formats.compactMap(\.projection))
        let layouts = Set(formats.compactMap(\.stereo))
        let swaps = Set(formats.compactMap(\.eyeSwap))
        let paddings = Set(formats.filter { $0.projection == .cubemap3x2 }.compactMap(\.cubePadding))
        let aspects = Set(formats.compactMap(\.aspect))
        self.init(projection: projections.count == 1 ? projections.first : nil,
                  stereo: layouts.count == 1 ? layouts.first : nil,
                  eyeSwap: layouts.count == 1 && swaps.count == 1 ? swaps.first : nil,
                  cubePadding: projections.count == 1 && paddings.count == 1 ? paddings.first : nil,
                  aspect: aspects.count == 1 ? aspects.first : nil)
    }

    private init(description: CMFormatDescription) {
        let atoms = CMFormatDescriptionGetExtension(description,
            extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any]
        let sv3d = (atoms?["sv3d"] as? Data).map(Self.sphericalProjection)
        let projection = sv3d?.0 ?? { () -> Projection? in
            guard let raw = CMFormatDescriptionGetExtension(description,
                extensionKey: kCMFormatDescriptionExtension_ProjectionKind) as? String else { return nil }
            if raw == (kCMFormatDescriptionProjectionKind_Rectilinear as String) { return nil }
            if raw == (kCMFormatDescriptionProjectionKind_Equirectangular as String) { return .vr360 }
            if raw == (kCMFormatDescriptionProjectionKind_HalfEquirectangular as String) { return .vr180 }
            if raw == "Fisheye" || raw == "ParametricImmersive" { return .fisheye }
            return .unsupported
        }()
        let packing = (atoms?["st3d"] as? Data).flatMap(Self.stereoPacking)
        let stereo = packing?.0 ?? { () -> VRStereoLayout? in
            guard let raw = CMFormatDescriptionGetExtension(description,
                extensionKey: kCMFormatDescriptionExtension_ViewPackingKind) as? String else { return nil }
            if raw == (kCMFormatDescriptionViewPackingKind_SideBySide as String) { return .sideBySide }
            if raw == (kCMFormatDescriptionViewPackingKind_OverUnder as String) { return .topBottom }
            return nil
        }()
        let size = CMVideoFormatDescriptionGetDimensions(description)
        self.init(projection: projection, stereo: stereo, eyeSwap: packing?.1, cubePadding: sv3d?.1,
                  aspect: size.width > 0 && size.height > 0 ? Double(size.width) / Double(size.height) : nil)
    }

    private static func stereoPacking(_ payload: Data) -> (VRStereoLayout, Bool)? {
        guard payload.count >= 5, payload[payload.startIndex] == 0 else { return nil }
        switch payload[payload.startIndex + 4] {
        case 0: return (.mono, false)
        case 1: return (.topBottom, false)
        case 2: return (.sideBySide, false)
        case 4: return (.sideBySide, true)
        default: return nil
        }
    }

    private static func sphericalProjection(_ payload: Data) -> (Projection?, UInt32?) {
        guard let projection = atom("proj", in: payload) else { return (nil, nil) }
        if let cube = atom("cbmp", in: projection), cube.count >= 12, uint32(cube, at: 0) >> 24 == 0 {
            return uint32(cube, at: 4) == 0 ? (.cubemap3x2, uint32(cube, at: 8)) : (.unsupported, nil)
        }
        if let equi = atom("equi", in: projection), equi.count >= 20, uint32(equi, at: 0) >> 24 == 0 {
            let bounds = [4, 8, 12, 16].map { uint32(equi, at: $0) }
            if bounds.allSatisfy({ $0 == 0 }) { return (.vr360, nil) }
            if bounds[0] == 0, bounds[1] == 0,
               bounds.suffix(2).allSatisfy({ abs(Int64($0) - 0x4000_0000) <= 1 }) { return (.vr180, nil) }
            return (.unsupported, nil)
        }
        return atom("mshp", in: projection) == nil ? (nil, nil) : (.unsupported, nil)
    }

    private static func atom(_ name: String, in data: Data) -> Data? {
        let type = Array(name.utf8)
        var offset = 0
        while offset <= data.count - 8 {
            let header = data.startIndex + offset
            let declaredSize = Int(uint32(data, at: offset))
            let size = declaredSize == 0 ? data.count - offset : declaredSize
            guard size >= 8, size <= data.count - offset else { return nil }
            if data[(header + 4)..<(header + 8)].elementsEqual(type) {
                return data[(header + 8)..<(header + size)]
            }
            offset += size
        }
        return nil
    }

    private static func uint32(_ data: Data, at offset: Int) -> UInt32 {
        let start = data.startIndex + offset
        return data[start..<(start + 4)].reduce(0) { ($0 << 8) | UInt32($1) }
    }

    func refining(_ inferred: VRVideoFormat, nameIndicatesUnsupportedProjection: Bool) -> VRVideoFormat {
        var result = inferred
        switch projection {
        case .vr180: result.selectProjection(.vr180)
        case .vr360: result.selectProjection(.vr360)
        case .eac360: result.selectProjection(.eac360)
        case .cubemap3x2:
            result.selectProjection(.cubemap3x2)
            if let cubePadding { result.cubePadding = cubePadding }
        case .fisheye:
            if !result.projection.isFisheye { result.selectProjection(.fisheye180) }
        case .unsupported:
            if !result.projection.isFisheye, result.projection != .eac360,
               result.projection != .dualFisheye360, result.projection != .cylindrical180 {
                result.selectProjection(.flat)
            }
        case nil:
            if nameIndicatesUnsupportedProjection { return result }
        }
        if let stereo, !result.sourceDeclaresMono {
            if result.stereo != stereo {
                result.packing = .automatic
                result.eyeSwap = false
            }
            result.stereo = stereo
            result.sourceDeclaresMono = stereo == .mono
            if let eyeSwap { result.eyeSwap = stereo != .mono && eyeSwap }
        }
        if let aspect, !result.sourceDeclaresMono, result.packing == .automatic {
            let layout = result.stereo == .mono && projection != nil ? nil : result.stereo
            (result.stereo, result.packing) = VRFormatDetection.stereoGeometry(projection: result.projection,
                                                                             aspect: aspect, layout: layout)
        }
        return result
    }
}
