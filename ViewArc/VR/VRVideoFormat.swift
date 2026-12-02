import AVFoundation
import CoreMedia
import Foundation

struct VRVideoFormat: Codable, Equatable, Sendable {
    var projection: VRProjection
    var stereo: VRStereoLayout
    var packing: StereoPacking
    var eyeSwap: Bool

    init(settings: VRSettings) {
        projection = settings.projection
        stereo = settings.stereo
        packing = settings.packing
        eyeSwap = settings.eyeSwap
    }

    private enum CodingKeys: String, CodingKey { case projection, stereo, packing, eyeSwap }

    init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        projection = try fields.decode(VRProjection.self, forKey: .projection)
        stereo = try fields.decode(VRStereoLayout.self, forKey: .stereo)
        packing = try fields.decode(StereoPacking.self, forKey: .packing)
        eyeSwap = try fields.decodeIfPresent(Bool.self, forKey: .eyeSwap) ?? false
    }

    var title: String {
        stereo == .mono ? projection.title : "\(projection.title) · \(stereo.title)"
    }

    func apply(to settings: inout VRSettings) {
        settings.projection = projection
        settings.stereo = stereo
        settings.packing = packing
        settings.eyeSwap = eyeSwap
    }

    func refiningMPVStereo(_ value: String?) -> Self {
        var result = self
        let layout: VRStereoLayout
        switch value?.lowercased() {
        case "sbs2l", "sbs2r": layout = .sideBySide
        case "ab2l", "ab2r": layout = .topBottom
        default: return self
        }
        if result.stereo != layout { result.packing = .automatic }
        result.stereo = layout
        result.eyeSwap = value?.lowercased().hasSuffix("r") == true
        return result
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

struct EmbeddedVRVideoFormat {
    enum Projection: Hashable { case vr180, vr360, unsupported }

    let projection: Projection?
    let stereo: VRStereoLayout?

    static func read(from asset: AVAsset) async throws -> Self? {
        guard let video = try await asset.loadTracks(withMediaType: .video).first else { return nil }
        return Self(descriptions: try await video.load(.formatDescriptions))
    }

    init(descriptions: [CMFormatDescription]) {
        let projections = Set(descriptions.compactMap { description -> Projection? in
            guard let raw = CMFormatDescriptionGetExtension(description, extensionKey: kCMFormatDescriptionExtension_ProjectionKind) as? String else { return nil }
            if raw == (kCMFormatDescriptionProjectionKind_Rectilinear as String) { return nil }
            if raw == (kCMFormatDescriptionProjectionKind_Equirectangular as String) { return .vr360 }
            if raw == (kCMFormatDescriptionProjectionKind_HalfEquirectangular as String) { return .vr180 }
            return .unsupported
        })
        let layouts = Set(descriptions.compactMap { description -> VRStereoLayout? in
            guard let raw = CMFormatDescriptionGetExtension(description, extensionKey: kCMFormatDescriptionExtension_ViewPackingKind) as? String else { return nil }
            if raw == (kCMFormatDescriptionViewPackingKind_SideBySide as String) { return .sideBySide }
            if raw == (kCMFormatDescriptionViewPackingKind_OverUnder as String) { return .topBottom }
            return nil
        })
        projection = projections.count == 1 ? projections.first : nil
        stereo = layouts.count == 1 ? layouts.first : nil
    }

    func refining(_ inferred: VRVideoFormat, nameIndicatesUnsupportedProjection: Bool) -> VRVideoFormat {
        var result = inferred
        switch projection {
        case .vr180: result.projection = .vr180
        case .vr360: result.projection = .vr360
        case .unsupported: return VRVideoFormat(settings: VRSettings())
        case nil:
            if nameIndicatesUnsupportedProjection { return result }
        }
        if let stereo {
            if result.stereo != stereo { result.packing = .automatic }
            result.stereo = stereo
        }
        return result
    }
}
