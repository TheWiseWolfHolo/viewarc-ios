import SwiftUI

enum PlayerDrawerTab: String, CaseIterable, Identifiable {
    case picture, tracks, playback

    var id: Self { self }
    var title: String {
        switch self {
        case .picture: "画面"
        case .tracks: "音轨与字幕"
        case .playback: "播放与队列"
        }
    }
}

enum PlayerDrawerSection: Hashable {
    case translation
}

struct PlayerLiveDrawer<Picture: View, Tracks: View, Playback: View>: View {
    @Binding var selection: PlayerDrawerTab
    let horizontal: Bool
    let focusedSection: PlayerDrawerSection?
    let onClose: () -> Void
    let onDiagnostics: () -> Void
    @ViewBuilder let picture: () -> Picture
    @ViewBuilder let tracks: () -> Tracks
    @ViewBuilder let playback: () -> Playback
    @GestureState private var dragOffset: CGFloat = 0

    var body: some View {
        ArcLiveDrawerContainer(horizontal: horizontal) {
            VStack(spacing: 4) {
                if !horizontal {
                    Capsule().fill(.white.opacity(0.40))
                        .frame(width: 36, height: 4)
                        .frame(maxWidth: .infinity, minHeight: 30)
                        .contentShape(Rectangle())
                        .gesture(DragGesture().updating($dragOffset) { value, offset, _ in
                            offset = max(0, value.translation.height)
                        }.onEnded { value in
                            if value.translation.height > 60 { onClose() }
                        })
                        .accessibilityHidden(true)
                }
                HStack(spacing: 8) {
                    Picker("播放选项", selection: $selection) {
                        ForEach(PlayerDrawerTab.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    ArcGlassCircleButton(title: "关闭播放选项", symbol: "xmark", size: 30, action: onClose)
                }
                ScrollViewReader { proxy in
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
                    .task(id: focusedSection) {
                        guard let focusedSection, selection == .tracks else { return }
                        await Task.yield()
                        guard !Task.isCancelled, selection == .tracks else { return }
                        proxy.scrollTo(focusedSection, anchor: .top)
                    }
                }
                Button(action: onDiagnostics) {
                    Label("技术信息与诊断", systemImage: "waveform.path.ecg")
                        .font(.footnote).foregroundStyle(ArcTheme.textSecondary)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 16).padding(.vertical, 6)
        }
        .offset(y: dragOffset * 0.65)
        .animation(ArcTheme.drawerAnimation, value: dragOffset == 0)
        .foregroundStyle(ArcTheme.textPrimary)
        .environment(\.colorScheme, .dark)
    }
}
