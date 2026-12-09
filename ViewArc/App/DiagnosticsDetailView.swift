import SwiftUI

struct DiagnosticsDetailView: View {
    let diagnostic: String
    var notice: String? = nil
    var canSave = false
    @State private var saved: URL?
    @State private var saveIssue: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let notice { Text(notice).font(.subheadline).foregroundStyle(ArcTheme.warning) }
                if let saveIssue { Text(saveIssue).font(.subheadline).foregroundStyle(ArcTheme.warning) }
                Text(diagnostic.isEmpty ? "暂无播放诊断" : diagnostic)
                    .font(.footnote.monospaced()).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
                    .background(ArcTheme.surfaceCard, in: RoundedRectangle(cornerRadius: ArcRadius.lg, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: ArcRadius.lg, style: .continuous)
                            .strokeBorder(ArcTheme.strokeHairline, lineWidth: 0.5)
                            .allowsHitTesting(false)
                    }
            }
            .padding(16)
        }
        .background(ArcTheme.canvasPrimary.ignoresSafeArea())
        .foregroundStyle(ArcTheme.textPrimary)
        .navigationTitle("播放诊断").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !diagnostic.isEmpty {
                ToolbarItem(placement: .primaryAction) {
                    ShareLink(item: diagnostic) { Label("分享诊断", systemImage: "square.and.arrow.up") }
                }
                if canSave {
                    ToolbarItem(placement: .secondaryAction) {
                        Button("保存诊断", systemImage: "square.and.arrow.down") {
                            Task {
                                do { saved = try await DiagnosticsRecorder.shared.save(diagnostic); saveIssue = nil }
                                catch { saveIssue = "无法保存播放诊断。" }
                            }
                        }
                    }
                }
                if let saved {
                    ToolbarItem(placement: .secondaryAction) {
                        ShareLink(item: saved) { Label("分享已保存文件", systemImage: "doc") }
                    }
                }
            }
        }
    }
}

struct PlayerStatsOverlay: View {
    let lines: [String]

    var body: some View {
        Text(lines.joined(separator: "\n"))
            .font(.system(.caption2, design: .monospaced)).monospacedDigit()
            .lineSpacing(3).foregroundStyle(.white)
            .padding(10)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: ArcRadius.sm, style: .continuous))
            .environment(\.colorScheme, .dark)
            .overlay {
                RoundedRectangle(cornerRadius: ArcRadius.sm, style: .continuous)
                    .strokeBorder(ArcTheme.strokeGlass, lineWidth: 0.5)
                    .allowsHitTesting(false)
            }
            .allowsHitTesting(false)
            .accessibilityLabel("实时播放统计")
    }
}
