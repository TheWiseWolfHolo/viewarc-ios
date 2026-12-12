import SwiftUI
import UIKit
import ViewArcCore

// 让三组控件各自构建 SwiftUI 类型，播放器首次布局不需要展开所有菜单和按钮。
@MainActor
struct PlayerHeader: View {
    let title: String
    let subtitle: String?
    let projection: String?
    let videoWidth: Int?
    let pictureInPictureActive: Bool?
    let togglePictureInPicture: () -> Void
    let canRotate: Bool
    let canOfferCompatibility: Bool
    @Binding var screenOrientation: PlaybackScreenOrientation
    @Binding var reading: Bool
    @Binding var showingStats: Bool
    @Binding var showingDiagnostics: Bool
    let lock: () -> Void
    let offerCompatibility: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        HStack(spacing: 12) {
            ArcGlassCircleButton(title: "关闭播放", symbol: "xmark", size: 40) { dismiss() }
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.semibold)).lineLimit(1)
                    .shadow(color: .black.opacity(0.6), radius: 2, y: 1)
                let resolution: String? = videoWidth
                    .flatMap { $0 >= 7_680 ? "8K" : $0 >= 3_840 ? "4K" : nil }
                let badges = [subtitle, projection, resolution].compactMap { $0 }
                if !badges.isEmpty {
                    Text(badges.joined(separator: " · ")).font(.caption.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.76)).lineLimit(1)
                }
            }
            Spacer(minLength: 6)
            ArcGlassGroup(spacing: 0) {
                HStack(spacing: 0) {
                    if let active = pictureInPictureActive {
                        Button {
                            togglePictureInPicture()
                        } label: {
                            headerIcon(active ? "退出画中画" : "画中画", symbol: active ? "pip.exit" : "pip.enter")
                        }
                        .buttonStyle(ArcSpringPressStyle())
                    }
                    screenOrientationMenu
                    Button {
                        lock()
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    } label: {
                        headerIcon("锁定屏幕", symbol: "lock")
                    }.buttonStyle(ArcSpringPressStyle())
                    Menu {
                        Button("对白与书签", systemImage: "text.quote") { reading = true }
                        Button(showingStats ? "隐藏实时统计" : "显示实时统计", systemImage: "waveform.path.ecg") { showingStats.toggle() }
                        Button("播放诊断", systemImage: "doc.text.magnifyingglass") { showingDiagnostics = true }
                        if canOfferCompatibility {
                            Button("兼容播放选项", systemImage: "slider.horizontal.3") {
                                offerCompatibility()
                                dismiss()
                            }
                        }
                    } label: {
                        headerIcon("更多", symbol: "ellipsis")
                    }
                }
                .arcGlass(in: Capsule(), interactive: true)
            }
        }
        .foregroundStyle(.white)
        .buttonStyle(.plain)
        .controlSize(.large)
    }

    private func headerIcon(_ title: String, symbol: String) -> some View {
        Label(title, systemImage: symbol).labelStyle(.iconOnly)
            .font(.system(size: 15, weight: .semibold))
            .frame(width: 44, height: 44).contentShape(Rectangle())
    }

    private var screenOrientationMenu: some View {
        Menu {
            Picker("屏幕方向", selection: $screenOrientation) {
                ForEach(OrientationLockController.shared.availableModes) { option in
                    Text(option.title).tag(option)
                }
            }
        } label: {
            headerIcon("屏幕方向", symbol: "rotate.right")
        }
        .accessibilityValue(screenOrientation.title)
        .disabled(!canRotate)
    }
}

@MainActor
struct PlayerCenterControls: View {
    let controller: PlaybackController
    let queue: PlaybackQueue?
    let seekStep: Int
    let togglePlayback: () -> Void
    let skip: (Double) -> Void
    let openQueueItem: (PlaybackQueueItem) -> Void
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    var body: some View {
        let queued = (queue?.items.count ?? 0) > 1
        ViewThatFits(in: .horizontal) {
            centerButtons(queued: queued, spacing: horizontalSizeClass == .regular ? 52 : 22)
            centerButtons(queued: queued, spacing: 6)
            centerButtons(queued: false, spacing: 8)
        }
    }

    private func centerButtons(queued: Bool, spacing: CGFloat) -> some View {
        HStack(spacing: spacing) {
            if queued { queueButton(queue?.previous, forward: false) }
            jumpButton("后退 \(seekStep) 秒", symbol: jumpSymbol("gobackward"), delta: -Double(seekStep))
            ArcGlassCircleButton(title: controller.isPlaying ? "暂停" : "播放",
                                 symbol: controller.isPlaying ? "pause.fill" : "play.fill", size: 60) { togglePlayback() }
                .contentTransition(.symbolEffect(.replace))
            jumpButton("前进 \(seekStep) 秒", symbol: jumpSymbol("goforward"), delta: Double(seekStep))
            if queued { queueButton(queue?.next, forward: true) }
        }
        .foregroundStyle(.white)
    }

    private func queueButton(_ entry: PlaybackQueueItem?, forward: Bool) -> some View {
        let unit = if case .episode? = queue?.current?.kind { "集" } else { "段" }
        return Button {
            guard let entry else { return }
            openQueueItem(entry)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        } label: {
            Label((forward ? "下一" : "上一") + unit, systemImage: forward ? "forward.end.fill" : "backward.end.fill")
                .labelStyle(.iconOnly)
                .font(.system(size: 19, weight: .semibold))
                .frame(width: 48, height: 48).contentShape(Rectangle())
        }
        .buttonStyle(PlayerJumpPressStyle())
        .disabled(entry == nil || queue?.isSwitching == true)
        .opacity(entry == nil ? 0.35 : 1)
    }

    private func jumpSymbol(_ base: String) -> String {
        switch seekStep {
        case 10, 15: "\(base).\(seekStep)"
        default: base
        }
    }

    private func jumpButton(_ title: String, symbol: String, delta: Double) -> some View {
        Button {
            skip(delta)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        } label: {
            Label(title, systemImage: symbol).labelStyle(.iconOnly)
                .font(.system(size: 19, weight: .semibold))
                .frame(width: 48, height: 48).contentShape(Rectangle())
        }.buttonStyle(PlayerJumpPressStyle())
        .disabled(!controller.canSeek)
        .opacity(controller.canSeek ? 1 : 0.4)
    }
}

private struct PlayerJumpPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.background(.white.opacity(configuration.isPressed ? 0.16 : 0), in: Circle())
    }
}

@MainActor
struct PlayerControlMenus: View {
    let controller: PlaybackController
    let projectionOptions: PlayerProjectionOptions
    let drawerTab: PlayerDrawerTab
    let allowsTranslation: Bool
    let translationConfiguration: PlayerTranslationConfiguration?
    @Binding var reading: Bool
    @Binding var showingSubtitlePicker: Bool
    @Binding var controlsRevision: Int
    @Binding var holdingView: Bool
    let openDrawer: (PlayerDrawerTab) -> Void
    let setTranslationEnabled: (Bool) -> Void

    private var isVR: Bool { controller.vrSettings.projection != .flat }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            transportActions(compact: false)
            transportActions(compact: true)
        }
    }

    private func transportActions(compact: Bool) -> some View {
        ArcGlassGroup(spacing: 0) {
            HStack(spacing: 0) {
                HStack(spacing: 0) {
                    projectionMenu(includesGyroscope: compact && isVR)
                    if isVR {
                        if !compact { gyroscopeControl }
                        RecenterControl(holding: $holdingView, recenter: controller.resetView)
                    }
                }
                .padding(.horizontal, compact ? 1 : 4)
                .fixedSize(horizontal: true, vertical: false)
                .arcGlass(in: Capsule(), interactive: true)
                Spacer(minLength: compact ? 8 : 12)
                HStack(spacing: 0) {
                    trackMenu
                    if allowsTranslation { translationQuickControl }
                    speedMenu
                    quickButton("播放选项", symbol: "slider.horizontal.3") { openDrawer(drawerTab) }
                }
                .padding(.horizontal, compact ? 1 : 4)
                .fixedSize(horizontal: true, vertical: false)
                .arcGlass(in: Capsule(), interactive: true)
            }
        }
    }

    private func projectionMenu(includesGyroscope: Bool) -> some View {
        @Bindable var controller = controller
        return Menu {
            projectionOptions.menu
            if includesGyroscope {
                Toggle("陀螺仪", isOn: $controller.vrSettings.motionEnabled)
            }
            Divider()
            Button("画面设置…", systemImage: "slider.horizontal.3") { openDrawer(.picture) }
        } label: {
            quickIcon("投影", symbol: "viewfinder", active: isVR)
        }
        .menuOrder(.fixed)
        .accessibilityValue(VRVideoFormat(settings: controller.vrSettings).title)
    }

    private var trackMenu: some View {
        let tracks = PlayerTrackOptions(controller: controller)
        return Menu {
            Section("字幕") { tracks.subtitles.pickerStyle(.inline) }
            if controller.audioOptions.count > 1 {
                Section("音轨") { tracks.audio.pickerStyle(.inline) }
            }
            Divider()
            Button("导入本机字幕…", systemImage: "doc.badge.plus") { showingSubtitlePicker = true }
            Button("对白与书签", systemImage: "text.quote") { reading = true }
            SavedSubtitleMenu(controller: controller)
            Button("字幕设置…", systemImage: "slider.horizontal.3") { openDrawer(.subtitles) }
        } label: {
            quickIcon("字幕与音轨", symbol: "captions.bubble", active: controller.selectedSubtitleID != nil)
        }
        .menuOrder(.fixed)
    }

    private var speedMenu: some View {
        let presets: [Float] = [0.5, 0.75, 1, 1.25, 1.5, 2, 2.5, 3]
        let rates = presets.contains(controller.rate) ? presets : (presets + [controller.rate]).sorted()
        return Menu {
            Picker("倍速", selection: Binding(get: { controller.rate }, set: { rate in
                controller.setRate(rate)
                controlsRevision += 1
            })) {
                ForEach(rates, id: \.self) { rate in Text("\(rate.formatted())×").tag(rate) }
            }
            .pickerStyle(.inline)
        } label: {
            Text("\(controller.rate.formatted())×")
                .font(.subheadline.weight(.semibold)).monospacedDigit()
                .contentTransition(.numericText())
                .minimumScaleFactor(0.75).lineLimit(1)
                .frame(width: 54, height: 44).contentShape(Rectangle())
        }
        .menuOrder(.fixed)
        .accessibilityLabel("倍速").accessibilityValue("\(controller.rate.formatted()) 倍")
    }

    private var gyroscopeControl: some View {
        let enabled = controller.vrSettings.motionEnabled
        return quickButton("陀螺仪", symbol: "gyroscope", active: enabled) {
            controller.vrSettings.motionEnabled.toggle()
        }
        .accessibilityValue(enabled ? "开启" : "关闭")
    }

    private func quickIcon(_ title: String, symbol: String, active: Bool = false) -> some View {
        Label(title, systemImage: symbol).labelStyle(.iconOnly)
            .font(.system(size: 15, weight: .semibold))
            .frame(width: 40, height: 36)
            .background(active ? ArcTheme.accent.opacity(0.22) : .clear, in: Capsule())
            .overlay { Capsule().strokeBorder(active ? ArcTheme.accent.opacity(0.48) : .clear, lineWidth: 0.5) }
            .frame(width: 44, height: 44).contentShape(Rectangle())
    }

    private func quickButton(_ title: String, symbol: String, active: Bool = false, action: @escaping () -> Void) -> some View {
        Button {
            controlsRevision += 1
            action()
        } label: { quickIcon(title, symbol: symbol, active: active) }
        .buttonStyle(ArcSpringPressStyle())
    }

    private var translationQuickControl: some View {
        let playback = controller.aiTranslation
        let enabled = playback.enabled
        return Menu {
            if !enabled, translationConfiguration?.canEnable != true {
                Text(translationConfiguration == nil ? "正在读取接口配置" : "未配置接口")
            }
            Picker("AI 翻译", selection: Binding(get: { playback.enabled }, set: { setTranslationEnabled($0) })) {
                Text("关闭翻译").tag(false)
                Text("启用翻译").tag(true)
            }
            .pickerStyle(.inline)
            .disabled(!enabled && translationConfiguration?.canEnable != true)
            if enabled {
                Picker("字幕显示", selection: Binding(get: { playback.bilingual }, set: { bilingual in
                    playback.setBilingual(bilingual)
                    controlsRevision += 1
                })) {
                    Text("仅译文").tag(false)
                    Text("双语").tag(true)
                }
                .pickerStyle(.inline)
            }
            Divider()
            SavedSubtitleMenu(controller: controller)
            Button("对白与字幕翻译", systemImage: "text.quote") { reading = true }
            Button("翻译设置…", systemImage: "slider.horizontal.3") { openDrawer(.translation) }
        } label: {
            quickIcon("AI 翻译", symbol: "waveform.badge.mic", active: enabled)
                .overlay(alignment: .topTrailing) {
                    if playback.status == .ready {
                        Circle().fill(ArcTheme.accent).frame(width: 5, height: 5)
                            .padding(8)
                            .accessibilityHidden(true)
                    }
                }
        }
        .menuOrder(.fixed)
        .accessibilityValue(enabled ? playback.status.title : "关闭")
    }
}
