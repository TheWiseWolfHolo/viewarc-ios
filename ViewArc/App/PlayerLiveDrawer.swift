import SwiftUI

enum PlayerDrawerTab: String, CaseIterable, Identifiable {
    case picture, tracks, playback

    var id: Self { self }
    var title: String {
        switch self {
        case .picture: "VR 画面"
        case .tracks: "音轨与字幕"
        case .playback: "分段与倍速"
        }
    }
}

struct PlayerLiveDrawer<Picture: View, Tracks: View, Playback: View>: View {
    @Binding var selection: PlayerDrawerTab
    let onClose: () -> Void
    let onDiagnostics: () -> Void
    @ViewBuilder let picture: () -> Picture
    @ViewBuilder let tracks: () -> Tracks
    @ViewBuilder let playback: () -> Playback

    var body: some View {
        ArcLiveDrawerContainer {
            VStack(spacing: 4) {
                HStack(alignment: .center) {
                    Text("播放选项").font(.headline).accessibilityAddTraits(.isHeader)
                    Spacer()
                    ArcGlassCircleButton(title: "关闭播放选项", symbol: "xmark", size: 32, action: onClose)
                }
                Picker("播放选项", selection: $selection) {
                    ForEach(PlayerDrawerTab.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        switch selection {
                        case .picture: picture()
                        case .tracks: tracks()
                        case .playback: playback()
                        }
                    }
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollIndicators(.hidden)
                Button(action: onDiagnostics) {
                    Label("技术信息与诊断", systemImage: "waveform.path.ecg")
                        .font(.footnote).foregroundStyle(ArcTheme.textSecondary)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 16).padding(.vertical, 6)
        }
        .foregroundStyle(ArcTheme.textPrimary)
        .environment(\.colorScheme, .dark)
    }
}
