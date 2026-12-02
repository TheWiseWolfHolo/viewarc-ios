import Foundation
import Observation
import ViewArcPlaybackCore
import ViewArcCore

typealias SubtitleEncoding = SidecarSubtitleEncoding

enum VRSubtitlePresentationMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case hud, world, binocular
    var id: Self { self }
    var title: String {
        switch self {
        case .hud: "头锁字幕"
        case .world: "空间固定"
        case .binocular: "双目立体"
        }
    }
}

enum SubtitleColor: String, Codable, CaseIterable, Identifiable, Sendable {
    case white, yellow, cyan, green
    var id: Self { self }
    var title: String {
        switch self {
        case .white: "白色"
        case .yellow: "黄色"
        case .cyan: "青色"
        case .green: "绿色"
        }
    }
    var mpvHex: String {
        switch self {
        case .white: "#FFFFFFFF"
        case .yellow: "#FFFFFF66"
        case .cyan: "#FF67E8F9"
        case .green: "#FFBBF7A0"
        }
    }
}

struct SubtitlePreferences: Codable, Hashable, Sendable {
    var presentation: VRSubtitlePresentationMode = .hud
    var fontSize: Double = 22
    var bottomFraction: Double = 0.08
    var backgroundOpacity: Double = 0.45
    var color: SubtitleColor = .white
    var outline: Double = 1.5
    var shadow: Double = 1.0
    var delaySeconds: Double = 0
    var encoding: SubtitleEncoding = .automatic
    var forceStyle = false
    var worldPitchDegrees: Double = -12
    var worldDistance: Double = 2.4
    var worldScale: Double = 1
    var stereoDepthParallax: Double = 0.012
    var preferredAudioLanguage: String = ""
    var preferredSubtitleLanguage: String = ""

    private static let key = "viewarc.subtitle.preferences.v1"

    static func load() -> Self {
        guard let data = UserDefaults.standard.data(forKey: key), let value = try? JSONDecoder().decode(Self.self, from: data) else {
            return Self()
        }
        return value
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) { UserDefaults.standard.set(data, forKey: Self.key) }
    }

    static func needsMPV(_ codec: String?) -> Bool {
        ["ass", "ssa", "hdmv_pgs_subtitle", "pgs", "dvd_subtitle", "vobsub", "dvb_subtitle", "sup"].contains(codec?.lowercased() ?? "")
    }

    func usesNativePresentation(codec: String?, headset: Bool) -> Bool {
        !headset && presentation == .hud && Self.needsMPV(codec)
    }

    var mpvOptions: [(String, String)] {
        let alpha = Int((255 * min(max(backgroundOpacity, 0), 0.9)).rounded())
        return [("sub-scale", String(min(max(fontSize, 14), 44) / 22)),
                ("sub-pos", String(Int((100 * (1 - min(max(bottomFraction, 0.04), 0.35))).rounded()))),
                ("sub-color", color.mpvHex), ("sub-back-color", String(format: "#%02X000000", alpha)),
                ("sub-border-size", String(max(0, outline))), ("sub-shadow-offset", String(max(0, shadow))),
                ("sub-delay", String(delaySeconds)), ("sub-codepage", encoding == .automatic ? "auto" : encoding.displayName),
                ("sub-ass-override", forceStyle ? "force" : "yes")]
    }
}

@MainActor
@Observable
final class SubtitleController {
    var preferences = SubtitlePreferences.load() { didSet { preferences.save() } }
    private(set) var hasSidecar = false
    private(set) var currentCueIsItalic = false
    @ObservationIgnored private var document: SidecarSubtitleDocument?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var nativeGeneration = 0
    @ObservationIgnored private var stagedFiles: Set<URL> = []

    func attach(_ url: URL, codec: String? = nil) async throws {
        generation += 1
        let current = generation
        let encoding = preferences.encoding
        let loaded = try await SidecarSubtitleStore.load(url, codec: codec, encoding: encoding)
        try Task.checkCancellation()
        guard current == generation else { throw CancellationError() }
        document = loaded
        hasSidecar = true
    }

    func clearSidecar() {
        generation += 1
        document = nil
        hasSidecar = false
        currentCueIsItalic = false
    }

    func stageNativeFile(_ url: URL) async throws -> URL {
        let current = nativeGeneration
        let file = try await SidecarSubtitleStore.stageNativeFile(url)
        guard current == nativeGeneration, !Task.isCancelled else {
            try? FileManager.default.removeItem(at: file)
            throw CancellationError()
        }
        stagedFiles.insert(file)
        return file
    }

    func clearNativeFiles() {
        nativeGeneration += 1
        for file in stagedFiles { try? FileManager.default.removeItem(at: file) }
        stagedFiles.removeAll()
    }

    func text(at position: Double, engineText: String) -> String {
        guard let document else { return engineText }
        let cues = document.activeCues(at: position, delay: preferences.delaySeconds)
        currentCueIsItalic = cues.contains(where: \.italic)
        return cues.map(\.text).joined(separator: "\n")
    }

    static func label(for stream: MediaStreamInfo) -> String {
        let locale = Locale.current
        let language = stream.language.flatMap { locale.localizedString(forLanguageCode: $0) } ?? "未知语种"
        let codec = stream.codec?.uppercased() ?? "字幕"
        return ([language, codec] + (stream.isForced ? ["强制"] : []) + (stream.isExternal ? ["外挂"] : [])).joined(separator: " · ")
    }

    static func preferredIndex(language: String, streams: [MediaStreamInfo]) -> Int? {
        guard let code = languageCode(language) else { return nil }
        let matches = streams.filter { $0.language.flatMap(languageCode) == code }
        return (matches.first(where: \.isDefault) ?? matches.first)?.index
    }

    private static func languageCode(_ value: String) -> String? {
        guard let code = value.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: { $0 == "-" || $0 == "_" }).first?.lowercased() else { return nil }
        switch code {
        case "eng": return "en"
        case "chi", "zho", "cmn": return "zh"
        case "jpn": return "ja"
        case "kor": return "ko"
        case "spa": return "es"
        case "fra", "fre": return "fr"
        case "deu", "ger": return "de"
        case "por": return "pt"
        case "rus": return "ru"
        default: return code
        }
    }
}
