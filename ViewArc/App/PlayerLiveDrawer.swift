import SwiftUI

enum PlayerDrawerTab: String, CaseIterable, Identifiable {
    case picture, tracks, playback

    var id: Self { self }
    var title: String {
        switch self {
        case .picture: "画面"
        case .tracks: "字幕"
        case .playback: "播放"
        }
    }
}

enum PlayerDrawerSection: Hashable {
    case translation
}

struct PlayerLiveDrawer<Picture: View, Tracks: View, Playback: View>: View {
    @Binding var selection: PlayerDrawerTab
    let horizontal: Bool
    let bottomInset: CGFloat
    let focusedSection: PlayerDrawerSection?
    let onClose: () -> Void
    @ViewBuilder let picture: () -> Picture
    @ViewBuilder let tracks: () -> Tracks
    @ViewBuilder let playback: () -> Playback
    @GestureState(resetTransaction: Transaction(animation: ArcTheme.drawerAnimation))
    private var dragOffset: CGFloat = 0
    @Namespace private var tabHighlight
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ArcLiveDrawerContainer(horizontal: horizontal) {
            VStack(spacing: 8) {
                VStack(spacing: 6) {
                    if !horizontal {
                        Capsule().fill(.white.opacity(0.36))
                            .frame(width: 36, height: 4)
                            .padding(.top, 8)
                            .accessibilityHidden(true)
                    }
                    HStack(spacing: 10) {
                        HStack(spacing: 2) {
                            ForEach(PlayerDrawerTab.allCases) { tab in
                                let selected = selection == tab
                                Button {
                                    if reduceMotion { selection = tab }
                                    else { withAnimation(.spring(response: 0.26, dampingFraction: 0.82)) { selection = tab } }
                                } label: {
                                    Text(tab.title)
                                        .font(.subheadline.weight(selected ? .semibold : .medium))
                                        .foregroundStyle(selected ? .white : .white.opacity(0.68))
                                        .frame(maxWidth: .infinity)
                                        .frame(height: 32)
                                        .background {
                                            if selected {
                                                Capsule()
                                                    .fill(.white.opacity(0.18))
                                                    .overlay { Capsule().strokeBorder(ArcTheme.glassSpecularBorder, lineWidth: 0.5) }
                                                    .matchedGeometryEffect(id: "drawerTab", in: tabHighlight)
                                            }
                                        }
                                        .contentShape(Capsule())
                                }
                                .buttonStyle(.plain)
                                .accessibilityAddTraits(selected ? [.isSelected] : [])
                            }
                        }
                        .padding(3)
                        .background(.white.opacity(0.08), in: Capsule())
                        .overlay { Capsule().strokeBorder(.white.opacity(0.10), lineWidth: 0.5).allowsHitTesting(false) }
                        ArcGlassCircleButton(title: "关闭播放选项", symbol: "xmark", size: 30, hitSize: 36, action: onClose)
                    }
                    .padding(.top, horizontal ? 12 : 2)
                }
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 8).updating($dragOffset) { value, offset, _ in
                    guard !horizontal else { return }
                    offset = max(0, value.translation.height)
                }.onEnded { value in
                    guard !horizontal else { return }
                    if value.translation.height > 72 || value.predictedEndTranslation.height > 140 {
                        onClose()
                    }
                })
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            switch selection {
                            case .picture: picture()
                            case .tracks: tracks()
                            case .playback: playback()
                            }
                        }
                        .padding(.top, 4)
                        .padding(.bottom, horizontal ? 14 : 20)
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
            }
            .padding(.horizontal, 16)
        }
        .background(alignment: .bottom) {
            if !horizontal, bottomInset > 0 {
                Rectangle().fill(.regularMaterial)
                    .frame(height: bottomInset)
                    .offset(y: bottomInset)
                    .allowsHitTesting(false)
            }
        }
        .offset(y: dragOffset * 0.72)
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
    }
}
