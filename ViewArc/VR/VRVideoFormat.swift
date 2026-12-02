import CoreMedia
import Foundation

struct VRVideoFormat: Codable, Equatable, Sendable {
    var projection: VRProjection
    var stereo: VRStereoLayout
    var packing: StereoPacking

    init(settings: VRSettings) {
        projection = settings.projection
        stereo = settings.stereo
        packing = settings.packing
    }

    var title: String {
        stereo == .mono ? projection.title : "\(projection.title) · \(stereo.title)"
    }

    func apply(to settings: inout VRSettings) {
        settings.projection = projection
        settings.stereo = stereo
        settings.packing = packing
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
