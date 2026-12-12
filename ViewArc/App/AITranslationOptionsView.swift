import CoreTransferable
import SwiftUI
import UniformTypeIdentifiers
import ViewArcPlaybackCore

struct TranslationSRT: Transferable {
    let key: AITranslationTimelineKey
    let bilingual: Bool
    var timeScale: Double = 1
    var delay: Double = 0

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: UTType(filenameExtension: "srt") ?? .plainText) { item in
            let url = try await AITranslationStorage.store.exportSRT(
                for: item.key, bilingual: item.bilingual, timeScale: item.timeScale, delay: item.delay
            )
            return SentTransferredFile(url)
        }
    }
}

struct PlayerTranslationConfiguration: Sendable {
    let preferredMode: AITranslationPreferences.Mode
    let availableModes: Set<AITranslationPreferences.Mode>

    var canEnable: Bool { availableModes.contains(preferredMode) }

    static func load() async -> Self {
        let preferences = AITranslationPreferences.load()
        var availableModes: Set<AITranslationPreferences.Mode> = []
        if (try? preferences.languageCode()) != nil {
            for mode in AITranslationPreferences.Mode.allCases {
                var candidate = preferences
                candidate.mode = mode
                if (try? await candidate.makeEngine()) != nil {
                    availableModes.insert(mode)
                }
            }
        }
        return Self(preferredMode: preferences.mode, availableModes: availableModes)
    }
}

@MainActor
struct AITranslationOptionsView: View {
    let playback: AITranslationPlayback
    let configuration: PlayerTranslationConfiguration?
    let setEnabled: (Bool) -> Void

    private var status: String? {
        if playback.status == .unconfigured { return "未配置接口" }
        if playback.enabled { return playback.status.title }
        guard let configuration else { return "正在读取接口配置" }
        return configuration.canEnable ? nil : "未配置接口"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle(isOn: Binding(get: { playback.enabled }, set: { setEnabled($0) })) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("启用翻译")
                    if let status {
                        Text(status)
                            .font(.caption)
                            .foregroundStyle(ArcTheme.textSecondary)
                    }
                }
            }
            .disabled(!playback.enabled && configuration?.canEnable != true)
            if playback.enabled {
                Text(playback.networkDescription).font(.footnote).foregroundStyle(.secondary)
                ArcLabeledPicker("模式", selection: Binding(get: { playback.mode }, set: { playback.selectMode($0) })) {
                    ForEach(AITranslationPreferences.Mode.allCases.filter {
                        $0 == playback.mode || configuration?.availableModes.contains($0) == true
                    }) { Text($0.title).tag($0) }
                }
                Picker("显示", selection: Binding(get: { playback.bilingual }, set: { playback.setBilingual($0) })) {
                    Text("仅译文").tag(false)
                    Text("双语").tag(true)
                }.pickerStyle(.segmented)
                if playback.mode == .live {
                    Toggle("同传配音", isOn: Binding(get: { playback.dubbing }, set: { playback.setDubbing($0) }))
                    if playback.dubbing, playback.rate != 1 {
                        Text("恢复 1× 播放后继续配音。")
                            .font(.footnote).foregroundStyle(ArcTheme.textSecondary)
                    }
                }
                if let issue = playback.issue, playback.status != .unconfigured {
                    Text(issue).font(.footnote).foregroundStyle(ArcTheme.warning)
                }
                if let item = playback.exportItem {
                    ShareLink(item: item, preview: SharePreview("翻译字幕.srt")) {
                        Label("导出 .srt", systemImage: "square.and.arrow.up")
                    }.frame(minHeight: 44)
                }
            }
        }
    }
}
