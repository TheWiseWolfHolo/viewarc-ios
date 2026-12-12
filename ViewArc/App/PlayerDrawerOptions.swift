import SwiftUI
import ViewArcCore

@MainActor
struct PlayerProjectionOptions {
    let controller: PlaybackController
    let detectedTitle: String

    private enum Choice: Hashable {
        case automatic
        case projection(VRProjection)
        case lens(VRFisheyeLensProfile)
    }

    private static let primary: [Choice] = [.projection(.flat), .projection(.vr180), .projection(.vr360)]
    private static let more: [Choice] = [.projection(.curvedCinema), .projection(.fisheye180), .projection(.cubemap3x2), .projection(.eac360),
                                         .projection(.dualFisheye360), .projection(.cylindrical180)]
    private static let lenses = VRFisheyeLensProfile.allCases.map(Choice.lens)

    private var selection: Choice {
        guard let format = controller.manualVRFormat else { return .automatic }
        if let profile = format.fisheyeLens { return .lens(profile) }
        switch format.projection {
        case .fisheye190: return .lens(.fisheye190)
        case .fisheye200: return .lens(.fisheye200)
        case .fisheye220: return .lens(.fisheye220)
        default: return .projection(format.projection)
        }
    }

    private func select(_ choice: Choice) {
        guard choice != selection else { return }
        switch choice {
        case .automatic:
            controller.useAutomaticVRFormat()
        case .projection(let projection):
            if projection == .fisheye180, controller.vrSettings.projection == projection,
               controller.vrSettings.fisheyeLens != nil {
                // 相同投影会沿用镜头预设，通用鱼眼 180° 需要先清掉它。
                var settings = controller.vrSettings
                settings.fisheyeLens = nil
                settings.fisheye = .default(for: projection)
                controller.vrSettings = settings
            }
            controller.selectProjection(projection)
        case .lens(let profile):
            controller.selectFisheyeLens(profile)
        }
    }

    private func title(_ choice: Choice) -> String {
        switch choice {
        case .automatic: "自动识别 · \(detectedTitle)"
        case .projection(.flat): "普通"
        case .projection(.vr360): "360°"
        case .projection(.cubemap3x2): "Cubemap 3×2"
        case .projection(.eac360): "EAC"
        case .projection(let projection): projection.title
        case .lens(.fisheye180): "等距 180°"
        case .lens(let profile): profile.title
        }
    }

    @ViewBuilder var menu: some View {
        menuChoices([.automatic] + Self.primary, title: "投影")
        submenu("鱼眼", choices: Self.lenses)
        submenu("更多投影", choices: Self.more)
    }

    private func submenu(_ title: String, choices: [Choice]) -> some View {
        Menu {
            menuChoices(choices, title: title)
        } label: {
            if choices.contains(selection) {
                Label(title, systemImage: "checkmark")
            } else {
                Text(title)
            }
        }
        .menuOrder(.fixed)
    }

    @ViewBuilder private func menuChoices(_ choices: [Choice], title: String) -> some View {
        if choices.contains(selection) {
            Picker(title, selection: Binding(get: { selection }, set: { select($0) })) {
                ForEach(choices, id: \.self) { Text(self.title($0)).tag($0) }
            }
            .pickerStyle(.inline)
        } else {
            ForEach(choices, id: \.self) { choice in
                Button(self.title(choice)) { select(choice) }
            }
        }
    }

    var pills: some View {
        VStack(alignment: .leading, spacing: 4) {
            ArcFilterPill(title: "自动 · \(detectedTitle)", selected: selection == .automatic, compact: true) {
                select(.automatic)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    primaryPills
                    fisheyePill
                    moreMenu
                }
                .fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) { primaryPills }
                    HStack(spacing: 6) {
                        fisheyePill
                        moreMenu
                    }
                }
            }
        }
    }

    private var primaryPills: some View {
        ForEach(Self.primary, id: \.self) { choice in
            ArcFilterPill(title: title(choice), selected: selection == choice, compact: true) { select(choice) }
        }
    }

    private var fisheyePill: some View {
        ArcFilterPill(title: "鱼眼", selected: Self.lenses.contains(selection), compact: true) {
            guard !Self.lenses.contains(selection) else { return }
            let settings = controller.vrSettings
            if !settings.projection.isFisheye {
                select(.lens(.fisheye190))
            } else if settings.projection == .fisheye180, settings.fisheyeLens == nil {
                select(.lens(.fisheye180))
            } else {
                controller.selectProjection(settings.projection)
            }
        }
    }

    private var moreMenu: some View {
        Menu {
            menuChoices(Self.more, title: "更多投影")
        } label: {
            let selected = Self.more.contains(selection)
            Label(selected ? title(selection) : "更多", systemImage: "chevron.down")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(selected ? ArcTheme.accent : ArcTheme.textPrimary)
                .padding(.horizontal, 12).frame(height: 32)
                .background(selected ? ArcTheme.surfacePillSelected : ArcTheme.surfacePill, in: Capsule())
                .frame(minHeight: 36).contentShape(Rectangle())
                .accessibilityAddTraits(selected ? [.isSelected] : [])
        }
        .menuOrder(.fixed)
    }

    var lensPills: some View {
        let selectedLens = controller.vrSettings.fisheyeLens.map(Choice.lens) ?? selection
        return ScrollView(.horizontal) {
            HStack(spacing: 6) {
                ForEach(Self.lenses, id: \.self) { choice in
                    ArcFilterPill(title: title(choice), selected: choice == selectedLens, compact: true) {
                        select(choice)
                    }
                }
            }
        }
        .scrollIndicators(.hidden)
    }
}

@MainActor
struct PlayerPictureOptions: View {
    let projection: PlayerProjectionOptions

    private var controller: PlaybackController { projection.controller }
    private var isVR: Bool { controller.vrSettings.projection != .flat }

    var body: some View {
        @Bindable var controller = controller
        VStack(alignment: .leading, spacing: 12) {
            ArcDrawerGroup(title: "投影") {
                projection.pills
                if controller.vrSettings.projection.isFisheye {
                    projection.lensPills
                    DisclosureGroup("校准") { calibration }
                }
            }
            ArcDrawerGroup(title: "观看姿态") {
                LabeledContent("显示方式") {
                    Picker("显示方式", selection: $controller.vrSettings.display) {
                        ForEach(VRDisplayMode.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented).labelsHidden()
                }
                LabeledContent("立体布局") {
                    Picker("立体布局", selection: Binding(get: { controller.vrSettings.stereo }, set: { controller.selectStereo($0) })) {
                        Text("单眼").tag(VRStereoLayout.mono)
                        Text("左右").tag(VRStereoLayout.sideBySide)
                        Text("上下").tag(VRStereoLayout.topBottom)
                    }
                    .pickerStyle(.segmented).labelsHidden()
                }
                if isVR {
                    vrPose
                } else {
                    ArcLabeledPicker("画面比例", selection: $controller.vrSettings.flatFill) {
                        ForEach(VRFlatFill.allCases) { Text($0.title).tag($0) }
                    }
                }
                DisclosureGroup("高级") { advanced }
            }
        }
    }

    private var vrPose: some View {
        @Bindable var controller = controller
        return VStack(alignment: .leading, spacing: 8) {
            Toggle("陀螺仪", isOn: $controller.vrSettings.motionEnabled)
            Toggle("地平线锁定", isOn: $controller.vrSettings.horizonLock)
            HStack(spacing: 6) {
                tiltPreset("标准", offset: 0)
                tiltPreset("半躺", offset: 20)
                tiltPreset("仰卧", offset: 40)
            }
            HStack(spacing: 8) {
                Button(action: controller.resetView) {
                    Label("回正", systemImage: "scope").frame(maxWidth: .infinity, minHeight: 32)
                }
                Button {
                    VRStateController.shared.levelKeepingView()
                } label: {
                    Label("校平", systemImage: "level").frame(maxWidth: .infinity, minHeight: 44)
                }
            }
            .buttonStyle(.bordered)
            Button("字幕移到当前方向") { VRStateController.shared.moveSubtitle() }
                .frame(minHeight: 44)
            Button("恢复默认方向") {
                controller.vrSettings.tiltOffset = 0
                controller.resetView()
            }.frame(minHeight: 44)
        }
    }

    private func tiltPreset(_ title: String, offset: Double) -> some View {
        ArcFilterPill(title: title, selected: controller.vrSettings.tiltOffset == offset, compact: true) {
            controller.vrSettings.tiltOffset = offset
        }
    }

    private var calibration: some View {
        VStack(alignment: .leading, spacing: 10) {
            ArcLabeledSlider("镜头视野", value: lensValue(\.fieldOfView), in: 140...250, step: 1) { "\(Int($0))°" }
            ArcLabeledSlider("像圆缩放", value: lensValue(\.circleScale), in: 0.5...1.5) { $0.formatted(.percent.precision(.fractionLength(0))) }
            ArcLabeledPicker("曲线模型", selection: lensValue(\.curve)) {
                ForEach(VRFisheyeCurve.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            if controller.vrSettings.fisheye.curve == .polynomial {
                ArcLabeledSlider("径向弯度", value: lensValue(\.radialWarp), in: -0.25...0.25)
            }
            DisclosureGroup("中心与双目校准") {
                ArcLabeledSlider("中心 X", value: lensValue(\.offsetX), in: -0.25...0.25)
                ArcLabeledSlider("中心 Y", value: lensValue(\.offsetY), in: -0.25...0.25)
                ArcLabeledSlider("汇聚 ΔX", value: lensValue(\.eyeOffsetX), in: -0.15...0.15)
                ArcLabeledSlider("汇聚 ΔY", value: lensValue(\.eyeOffsetY), in: -0.15...0.15)
                ArcLabeledPicker("像圆比例", selection: lensValue(\.aspectMode)) {
                    ForEach(VRFisheyeAspectMode.allCases, id: \.self) { Text($0.title).tag($0) }
                }
            }
            Button("恢复镜头默认", action: controller.resetFisheyeCalibration).frame(minHeight: 44)
        }
        .padding(.top, 8)
    }

    private func lensValue<Value>(_ keyPath: WritableKeyPath<VRFisheyeCalibration, Value>) -> Binding<Value> {
        Binding(get: { controller.vrSettings.fisheye[keyPath: keyPath] }, set: { value in
            var calibration = controller.vrSettings.fisheye
            calibration[keyPath: keyPath] = value
            controller.updateFisheyeCalibration(calibration)
        })
    }

    private var advanced: some View {
        @Bindable var controller = controller
        return VStack(alignment: .leading, spacing: 10) {
            if isVR {
                ArcLabeledSlider("躺看仰角", value: $controller.vrSettings.tiltOffset, in: -45...45, step: 1) { "\(Int($0))°" }
                ArcLabeledSlider("视野", value: $controller.vrSettings.fieldOfView, in: 35...115, step: 1) { "\(Int($0))°" }
                ArcLabeledSlider("拖动灵敏度", value: $controller.vrSettings.sensitivity, in: 0.25...3)
            }
            if controller.vrSettings.display == .headset {
                ArcLabeledSlider("瞳距偏移", value: $controller.vrSettings.ipdShift, in: -0.15...0.15)
                ArcLabeledSlider("镜片畸变", value: $controller.vrSettings.distortionK1, in: 0...0.5)
                ArcLabeledSlider("边缘校正", value: $controller.vrSettings.distortionK2, in: 0...0.5)
            }
            Toggle("水平翻转", isOn: $controller.vrSettings.horizontalFlip)
            Toggle("垂直翻转", isOn: $controller.vrSettings.verticalFlip)
            if controller.vrSettings.stereo != .mono {
                ArcLabeledPicker("编码布局", selection: Binding(get: { controller.vrSettings.packing }, set: { controller.selectPacking($0) })) {
                    ForEach(StereoPacking.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                ArcLabeledPicker("眼位", selection: $controller.vrSettings.eye) {
                    ForEach(VREye.allCases) { Text($0.title).tag($0) }
                }
                Toggle("互换左右眼", isOn: Binding(get: { controller.vrSettings.eyeSwap }, set: { controller.selectEyeSwap($0) }))
            }
        }
        .padding(.top, 8)
    }
}

@MainActor
struct PlayerTrackOptions {
    let controller: PlaybackController

    var subtitles: some View {
        Picker("字幕", selection: Binding(get: { controller.selectedSubtitleID }, set: { controller.selectSubtitle($0) })) {
            Text("关闭").tag(nil as String?)
                .disabled(controller.selectedSubtitleID != nil && !controller.canDisableSubtitle)
            ForEach(controller.subtitleOptions) { Text($0.title).tag(Optional($0.id)) }
        }
    }

    var audio: some View {
        Picker("音轨", selection: Binding(
            get: { controller.selectedAudioID },
            set: { if let id = $0 { controller.selectAudio(id) } }
        )) {
            if controller.selectedAudioID == nil { Text("当前音轨").tag(nil as String?) }
            ForEach(controller.audioOptions) { Text($0.title).tag(Optional($0.id)) }
        }
    }
}

@MainActor
struct PlayerSubtitleOptions: View {
    let controller: PlaybackController
    let importSubtitle: () -> Void

    var body: some View {
        let headset = controller.vrSettings.display == .headset
        VStack(alignment: .leading, spacing: 12) {
            ArcDrawerGroup(title: "字幕轨道") {
                LabeledContent("字幕") {
                    PlayerTrackOptions(controller: controller).subtitles.pickerStyle(.menu).labelsHidden()
                }
                if let notice = controller.trackSelectionNotice {
                    Text(notice).font(.footnote).foregroundStyle(ArcTheme.textSecondary)
                }
                if controller.bitmapSubtitleInHeadset {
                    Text("双目分屏暂不支持图形字幕，请切换文本字幕或手持模式。")
                        .font(.footnote).foregroundStyle(ArcTheme.textSecondary)
                }
                Menu("记住音轨和字幕", systemImage: "checkmark.circle") {
                    Button("记住此版本") { controller.rememberTracks(forSeries: false) }
                    Button("清除此版本的选择") { controller.forgetTracks(forSeries: false) }
                    if controller.canRememberSeries {
                        Button("应用到整部剧") { controller.rememberTracks(forSeries: true) }
                        Button("清除整部剧的选择") { controller.forgetTracks(forSeries: true) }
                    }
                }.frame(minHeight: 44)
                Button("导入本机字幕…", systemImage: "doc.badge.plus", action: importSubtitle)
                    .frame(minHeight: 44)
            }
            ArcDrawerGroup(title: "字幕样式") {
                SubtitleOptionsView(
                    preferences: Binding(get: { controller.subtitles.preferences }, set: { controller.subtitles.preferences = $0 }),
                    isVR: controller.vrSettings.projection != .flat || headset,
                    showsPreview: false, compactDrawer: true, headset: headset
                )
            }
        }
    }
}

@MainActor
struct PlayerPlaybackOptions: View {
    let controller: PlaybackController
    let presentation: PlayerPresentation
    let model: AppModel
    let account: JellyfinAccount?
    let queue: PlaybackQueue?
    let switchingPresentation: Bool
    let allowsAirPlay: Bool
    let showingStats: Binding<Bool>
    let switchVersion: (String) -> Void
    let openQueueItem: (PlaybackQueueItem) -> Void
    let seek: (Double) -> Void
    let showDiagnostics: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if controller.audioOptions.count > 1 || controller.supportsAudioAdjustments { audio }
            if presentation.mediaSources.count > 1 {
                ArcDrawerGroup(title: "片源") {
                    ArcLabeledPicker("片源版本", selection: Binding(get: { presentation.input.route.source.id }, set: { switchVersion($0) })) {
                        ForEach(presentation.mediaSources) { source in
                            Text(PlaybackLaunchCoordinator.versionTitle(source, for: presentation.item)).tag(source.id)
                        }
                    }
                    .disabled(switchingPresentation)
                }
            }
            if let queue, !queue.items.isEmpty { queueOptions(queue) }
            if !presentation.item.chapters.isEmpty { chapters }
            engine
        }
    }

    private var audio: some View {
        @Bindable var controller = controller
        return ArcDrawerGroup(title: "音频") {
            if controller.audioOptions.count > 1 {
                LabeledContent("音轨") {
                    PlayerTrackOptions(controller: controller).audio.pickerStyle(.menu).labelsHidden()
                }
            }
            if controller.supportsAudioAdjustments {
                ArcDelayControl(title: "音频延迟", value: $controller.audioDelay, range: -5...5, step: 0.1)
                Toggle("增强人声", isOn: $controller.speechEnhancement)
            }
        }
    }

    private func queueOptions(_ queue: PlaybackQueue) -> some View {
        ArcDrawerGroup(title: "分段与剧集") {
            ForEach(queue.items) { entry in
                Button { openQueueItem(entry) } label: {
                    HStack(spacing: 8) {
                        Capsule().fill(queue.current?.id == entry.id ? ArcTheme.accent : .clear)
                            .frame(width: 3, height: 36)
                            .accessibilityHidden(true)
                        if let account {
                            MediaArtwork(model: model, account: account, item: entry.item, width: 240, ratio: 16 / 9,
                                         preferred: [.thumb, .backdrop, .primary]).frame(width: 72)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            if case .part = entry.kind {
                                Text(entry.subtitle ?? entry.title).lineLimit(1)
                            } else {
                                Text(entry.title).lineLimit(1)
                                if let subtitle = entry.subtitle { Text(subtitle).font(.caption).monospacedDigit() }
                            }
                        }
                        Spacer(minLength: 0)
                        if queue.current?.id == entry.id { Image(systemName: "checkmark") }
                    }
                    .frame(minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain).disabled(queue.isSwitching)
            }
        }
    }

    private var chapters: some View {
        ArcDrawerGroup(title: "章节") {
            ForEach(Array(presentation.item.chapters.enumerated()), id: \.offset) { index, chapter in
                let time = Double(chapter.startPositionTicks) / 1e7
                Button { seek(time) } label: {
                    HStack {
                        if let account {
                            ChapterArtwork(model: model, account: account, itemID: presentation.item.id, index: index,
                                           tag: chapter.imageTag, pointWidth: 72)
                        }
                        Text(chapter.name ?? "第 \(index + 1) 章")
                        Spacer()
                        Text(arcTime(time)).font(ArcTheme.timecode)
                    }
                    .frame(minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var engine: some View {
        ArcDrawerGroup(title: "引擎与诊断") {
            LabeledContent("播放引擎", value: engineName)
            if allowsAirPlay {
                LabeledContent("AirPlay") {
                    PlayerAirPlayPicker().frame(width: 44, height: 44).accessibilityLabel("AirPlay")
                }
            }
            Toggle("显示实时统计", isOn: showingStats)
            Button("播放诊断", systemImage: "doc.text.magnifyingglass", action: showDiagnostics).frame(minHeight: 44)
        }
    }

    private var engineName: String {
        if controller.isExternalPlayback { return "mpv" }
        if controller.hasDirectMetalPlayback { return "VideoToolbox / Metal" }
        return "AVPlayer"
    }
}
