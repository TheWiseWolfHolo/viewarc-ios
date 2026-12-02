import CoreTransferable
import SwiftUI
import UniformTypeIdentifiers
import ViewArcPlaybackCore

struct TranslationSRT: Transferable {
    let key: AITranslationTimelineKey
    let bilingual: Bool

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: UTType(filenameExtension: "srt") ?? .plainText) { item in
            let url = try await AITranslationStorage.store.exportSRT(for: item.key, bilingual: item.bilingual)
            return SentTransferredFile(url)
        }
    }
}

struct AITranslationOptionsView: View {
    let playback: AITranslationPlayback
    let setEnabled: (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle(isOn: Binding(get: { playback.enabled }, set: setEnabled)) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("AI 实时翻译")
                    if playback.enabled {
                        Text(playback.status.title)
                            .font(.caption)
                            .foregroundStyle(ArcTheme.textSecondary)
                    }
                }
            }
            if playback.enabled {
                ArcLabeledPicker("翻译引擎", selection: Binding(get: { playback.mode }, set: playback.selectMode)) {
                    ForEach(AITranslationPreferences.Mode.allCases) { Text($0.title).tag($0) }
                }
                Picker("显示", selection: Binding(get: { playback.bilingual }, set: playback.setBilingual)) {
                    Text("仅译文").tag(false)
                    Text("双语").tag(true)
                }.pickerStyle(.segmented)
                if playback.mode == .live {
                    Toggle("同传配音", isOn: Binding(get: { playback.dubbing }, set: playback.setDubbing))
                    if playback.dubbing, playback.rate != 1 {
                        Text("恢复 1× 播放后继续配音。")
                            .font(.footnote).foregroundStyle(ArcTheme.textSecondary)
                    }
                }
                if let issue = playback.issue { Text(issue).font(.footnote).foregroundStyle(ArcTheme.warning) }
                if let item = playback.exportItem {
                    ShareLink(item: item, preview: SharePreview("翻译字幕.srt")) {
                        Label("导出 .srt", systemImage: "square.and.arrow.up")
                    }.frame(minHeight: 44)
                }
            }
        }
    }
}
