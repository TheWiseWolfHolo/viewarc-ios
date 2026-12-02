import SwiftUI
import UniformTypeIdentifiers
import UIKit
import ViewArcCore

@MainActor
struct PlayerScreen: View {
    let model: AppModel
    let account: JellyfinAccount
    let initialPresentation: PlayerPresentation
    let queueItems: [PlaybackQueueItem]
    let onRetry: (PlayerPresentation, Double, PlaybackTrackSelection) -> Void
    let onCompatibility: (PlayerPresentation, Double, PlaybackTrackSelection) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.scenePhase) private var scenePhase
    @State private var controller = PlaybackController()
    @State private var controls = true
    @State private var controlsRevision = 0
    @State private var options = false
    @State private var drawerTab: PlayerDrawerTab = .picture
    @State private var showingDiagnostics = false
    @State private var showingStats = false
    @State private var screenLocked = false
    @State private var showUnlock = false
    @State private var remainingTime = false
    @State private var showBuffering = false
    @State private var draggedPosition: Double?
    @State private var currentPresentation: PlayerPresentation?
    @State private var queue: PlaybackQueue?
    @State private var queueIssue: String?
    @State private var queueRetry: QueueAction?
    @State private var switchingPresentation = false
    @State private var transitionTask: Task<Bool, Never>?
    @State private var autoAdvanceCancelled = false
    @State private var preserveViewport = false
    @State private var transportHeight: CGFloat = 0
    @State private var viewportHeight: CGFloat = 0
    @State private var segments: [MediaSegment] = []
    @State private var skippedSegments: Set<String> = []
    @State private var showingSubtitlePicker = false
    @State private var screenOrientation: PlaybackScreenOrientation = .automatic
    @State private var showOrientationIssue = false
    @State private var temporaryRate: Float?
    @State private var previousRate: Float?
    @State private var adjustment: PlayerGestureAdjustment?
    @State private var adjustmentRevision = 0
    @State private var preview: UIImage?
    @State private var previewTile: UIImage?
    @State private var previewTileIndex: Int?
    @State private var windowScene: UIWindowScene?
    @State private var unmutedVolume: Float = 1
    @State private var jumpFeedback: Int?
    @State private var showPanoramaSuggestion = false
    @State private var lastPanoramaSuggestion: UUID?
    @State private var remoteBridge = RemoteCommandBridge()
    @State private var pictureInPicture = PlayerPictureInPicture()
    @AppStorage("playback.autoAdvance") private var autoAdvance = true
    @AppStorage("playback.partDelay") private var partDelay = 1
    @AppStorage("playback.skipSegments") private var autoSkipSegments = false
    @AppStorage("playback.autoLandscape") private var autoLandscape = false
    @AppStorage("playback.doubleTapEnabled") private var doubleTapEnabled = true
    @AppStorage("playback.doubleTapAction") private var doubleTapReset = true
    @AppStorage("playback.doubleTapSeconds") private var doubleTapSeconds = 10
    @AppStorage("playback.backgroundAudio") private var backgroundAudio = false
    @FocusState private var keyboardControls: Bool

    private var presentation: PlayerPresentation { currentPresentation ?? initialPresentation }
    private var chapters: [Double] { presentation.item.chapters.map { Double($0.startPositionTicks) / 1e7 } }
    private var flatNative: Bool { !controller.isExternalPlayback && !controller.vrSettings.usesMetal }
    private var nativeWorldSubtitle: Bool {
        !controller.isExternalPlayback && controller.showsPanoramaSurface && controller.vrSettings.projection != .flat
            && controller.vrSettings.display != .headset && controller.subtitles.preferences.presentation == .world
    }
    private var showsControls: Bool { !screenLocked && (controls || controller.status == .failed || voiceOver) }
    private var visibleControlsHeight: CGFloat { showsControls ? transportHeight : 0 }

    private struct SubtitleLayout: Equatable {
        let height: CGFloat
        let obstruction: CGFloat
    }

    private var subtitleLayout: SubtitleLayout {
        SubtitleLayout(height: viewportHeight, obstruction: visibleControlsHeight > 0 ? visibleControlsHeight + 24 : 0)
    }

    private var stage: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            PlaybackSurface(controller: controller, nativeLayer: { layer in
                pictureInPicture.attach(controller.vrSettings.usesMetal ? nil : layer)
            })
                .ignoresSafeArea()
                .accessibilityHidden(true)
            if !nativeWorldSubtitle {
                VRSubtitleOverlay(text: controller.displayedSubtitleText, preferences: controller.subtitles.preferences,
                                  settings: controller.vrSettings, controlsVisible: showsControls,
                                  controlsHeight: transportHeight,
                                  italic: controller.displayedSubtitleIsItalic)
                    .allowsHitTesting(false)
            }
            GeometryReader { proxy in
                gestures(size: proxy.size)
            }
            .ignoresSafeArea().accessibilityHidden(true)

            if controller.isSeekingMPV {
                ProgressView().tint(.white).accessibilityLabel("正在跳转")
            } else if controller.status == .loading || showBuffering {
                ProgressView().tint(.white).accessibilityLabel("正在缓冲")
            } else if controller.isPlaying, controller.awaitingFirstVideoFrame {
                ProgressView().tint(.white).accessibilityLabel("正在准备视频画面")
            }
            if controller.status != .failed, let error = controller.renderingError ?? controller.nativePictureIssue {
                VStack(spacing: 10) {
                    Label(error, systemImage: "exclamationmark.circle")
                    if let issue = controller.nativePictureIssue, controller.renderingError != nil {
                        Text(issue).font(.footnote)
                    }
                    if controller.renderingError != nil, !controller.isExternalPlayback, controller.status != .ended {
                        Button("重试画面", action: controller.retryPanorama)
                    }
                    ShareLink(item: diagnosticText) { Label("分享诊断", systemImage: "square.and.arrow.up") }
                }
                .padding(16).frame(maxWidth: 340)
                .background(ArcTheme.surfaceGlassTint, in: .rect(cornerRadius: 14))
            }

            if showsControls {
                VStack {
                    ArcTheme.playerTopScrim.frame(height: 112)
                    Spacer(minLength: 0)
                    ArcTheme.playerBottomScrim.frame(height: 172)
                }
                .ignoresSafeArea().allowsHitTesting(false).accessibilityHidden(true)
                if !options, controller.status == .ready || controller.status == .buffering || controller.status == .ended {
                    centerControls
                }
                VStack(spacing: 0) {
                    header
                    if let notice = controller.trackSelectionNotice, controller.status != .failed {
                        Text(notice).font(.footnote)
                            .padding(10).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                            .padding(.top, 8)
                    }
                    Spacer(minLength: 8)
                    if controller.status == .failed { playerError }
                    Spacer(minLength: 8)
                    transport
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .transition(.opacity)
            }
            if showingStats, !screenLocked, !options {
                VStack {
                    HStack { PlayerStatsOverlay(lines: controller.playbackStats); Spacer() }
                    Spacer()
                }
                .padding(.leading, 16).padding(.top, 62).allowsHitTesting(false)
            }
            if options, !screenLocked { liveDrawer }
            if let adjustment, !screenLocked { adjustmentOverlay(adjustment) }
            if let temporaryRate, !screenLocked {
                VStack { Text("\(temporaryRate.formatted())×").font(ArcTheme.timecode).padding(9)
                    .background(.regularMaterial, in: Capsule()).padding(.top, 56); Spacer() }
                    .allowsHitTesting(false)
            }
            if let jumpFeedback, !screenLocked {
                HStack {
                    if jumpFeedback > 0 { Spacer() }
                    Label("\(jumpFeedback > 0 ? "+" : "")\(jumpFeedback) 秒", systemImage: jumpFeedback > 0 ? "forward.fill" : "backward.fill")
                        .font(.headline.monospacedDigit()).padding(22)
                        .background(.regularMaterial, in: Circle())
                    if jumpFeedback < 0 { Spacer() }
                }.padding(48).allowsHitTesting(false)
            }
            if let segment = activeSegment, !screenLocked, !options, !autoSkipSegments {
                VStack { Spacer(); HStack { Spacer(); ArcFilterPill(title: segment.kind.lowercased() == "intro" ? "跳过片头" : "跳过片尾") {
                    skipSegment(segment)
                } } }.padding(.trailing, 18).padding(.bottom, showsControls ? max(24, transportHeight + 20) : 24)
            }
            if showPanoramaSuggestion, !screenLocked, !options, controller.vrSettings.projection == .flat {
                VStack {
                    HStack(spacing: 8) {
                        ArcFilterPill(title: "2∶1 超高分画面 · 切换 VR180 左右") {
                            showPanoramaSuggestion = false
                            controller.selectVR180SideBySide()
                        }
                        ArcGlassCircleButton(title: "关闭投影建议", symbol: "xmark", size: 32) { showPanoramaSuggestion = false }
                    }
                    .padding(.horizontal, 8).background(.regularMaterial, in: Capsule())
                    Spacer()
                }.padding(.top, showsControls ? 66 : 16)
            }
            if let seconds = queue?.secondsRemaining, let next = queue?.next {
                VStack(spacing: 8) {
                    Text("即将播放 \(next.subtitle ?? next.title)").font(.headline)
                    Text(String(seconds)).font(.title2.monospacedDigit())
                    HStack {
                        ArcFilterPill(title: "取消") { autoAdvanceCancelled = true; queue?.cancelAutoAdvance() }
                        ArcFilterPill(title: "现在播放", selected: true) { openQueueItem(next, automatic: true) }
                    }
                }.padding(14).background(ArcTheme.surfaceGlassTint, in: .rect(cornerRadius: 14))
            }
            if let queueIssue { queueIssueOverlay(queueIssue) }
            if screenLocked, showUnlock || voiceOver {
                VStack {
                    Spacer()
                    ArcFilterPill(title: "屏幕已锁定 · 点按解锁", symbol: "lock.fill") {
                        screenLocked = false
                        showUnlock = false
                        setControls(true)
                    }
                }
                .padding(.bottom, 12)
                .transition(.opacity)
            }
        }
        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { viewportHeight = $0 }
    }

    private var keyboardStage: some View {
        stage
            .background(PlayerWindowReader { scene in
                if let scene { windowScene = scene }
            }.allowsHitTesting(false))
            .focusable(!voiceOver)
            .focused($keyboardControls)
            .focusEffectDisabled()
            .onKeyPress(.space, phases: .down) { _ in
                guard !options, !voiceOver, !screenLocked else { return .ignored }
                togglePlayback()
                return .handled
            }
            .onKeyPress(.escape, phases: .down) { _ in
                guard !screenLocked else { return .ignored }
                if options { closeDrawer(); return .handled }
                dismiss()
                return .handled
            }
            .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow], phases: [.down, .repeat]) { press in
                handleArrow(press.key, fast: press.modifiers.contains(.shift))
            }
            .onKeyPress(keys: ["j", "l", "r", "c", "[", "]", "m"], phases: [.down]) { press in
                handleShortcut(press.key)
            }
    }

    private var sessionStage: some View {
        keyboardStage
            .statusBarHidden((!controls || screenLocked) && !voiceOver)
            .preferredColorScheme(.dark)
            .persistentSystemOverlays(showsControls ? .automatic : .hidden)
            .task(id: presentation.id) { await openCurrentPresentation() }
            .onChange(of: scenePhase, initial: true) { _, phase in
                controller.setScenePhase(phase)
                if phase != .active { draggedPosition = nil }
                if phase == .background { queue?.cancelAutoAdvance() }
                else { scheduleAutoAdvance() }
            }
            .onChange(of: flatNative, initial: true) { _, flat in
                controller.player.allowsExternalPlayback = flat
                if !flat { pictureInPicture.attach(nil) }
            }
            .onChange(of: windowScene) { previous, scene in
                OrientationLockController.shared.finishPlayback(in: previous, restorePortrait: false)
                if let scene, screenOrientation != .automatic {
                    applyScreenOrientation(screenOrientation, in: scene)
                } else if autoLandscape {
                    OrientationLockController.shared.preferLandscape(in: scene)
                }
            }
    }

    private var playbackUpdates: some View {
        sessionStage
            .onChange(of: PlaybackAttempt.ticks(controller.position) / 10_000_000) { _, _ in
                publishNowPlaying()
                if autoSkipSegments, let segment = activeSegment { skipSegment(segment) }
            }
            .onChange(of: controller.isPlaying) { _, _ in publishNowPlaying() }
            .onChange(of: controller.rate) { _, _ in publishNowPlaying() }
            .onChange(of: queueItems) { _, items in upgradeQueue(with: items) }
            .onChange(of: controller.status) { _, _ in scheduleAutoAdvance() }
            .onChange(of: controller.canSeek) { _, canSeek in
                if !canSeek { draggedPosition = nil }
            }
            .onChange(of: controller.subtitles.preferences) { _, _ in controller.refreshSubtitleAppearance() }
            .onChange(of: controller.aiTranslation.caption != nil) { _, _ in controller.refreshSubtitleAppearance() }
            .onChange(of: subtitleLayout, initial: true) { _, layout in
                controller.setSubtitleLayout(height: Double(layout.height), bottomInset: Double(layout.obstruction))
            }
            .task(id: presentation.item.id) { await loadSegments() }
            .task(id: previewRequest) { await loadPreview(previewRequest) }
            .task(id: controller.subtitles.preferences.encoding) { await controller.reloadSubtitleEncoding() }
    }

    private var timedOverlays: some View {
        playbackUpdates
            .task(id: adjustmentRevision) { await hideAdjustment() }
            .task(id: jumpFeedback) { await hideJumpFeedback() }
            .onChange(of: voiceOver) { _, enabled in keyboardControls = !enabled }
            .task(id: ControlsTimer(revision: controlsRevision, playing: controller.isPlaying)) { await hideControlsIfPlaying() }
            .task(id: controller.status == .ready ? presentation.id : nil) { await suggestPanorama() }
            .task(id: controller.status) { await updateBufferingOverlay() }
            .task(id: showUnlock) { await hideUnlock() }
            .task(id: queueIssue) { await hideQueueIssue() }
    }

    var body: some View {
        timedOverlays
            .onChange(of: controller.manualVRFormat) { _, format in
                VRVideoFormatPreferences.save(format, for: presentation.formatKey)
            }
            .task(id: controller.vrSettings) { await saveViewSettings() }
            .onDisappear(perform: closePlayback)
            .sheet(isPresented: $showingDiagnostics, onDismiss: {
                keyboardControls = !voiceOver
                setControls(true)
            }) {
                NavigationStack { DiagnosticsDetailView(diagnostic: diagnosticText, notice: model.playbackReportIssue, canSave: true) }
            }
            .fileImporter(isPresented: $showingSubtitlePicker, allowedContentTypes: Self.subtitleTypes) { result in
                Task { await importSubtitle(result) }
            }
            .alert("当前窗口无法旋转", isPresented: $showOrientationIssue) {
                Button("好", role: .cancel) {}
            }
    }

    private func openCurrentPresentation() async {
        keyboardControls = !voiceOver
        if queue == nil { upgradeQueue(with: presentation.queueItems.isEmpty ? queueItems : presentation.queueItems) }
        autoAdvanceCancelled = false
        controller.backgroundAudioEnabled = backgroundAudio
        pictureInPicture.onActiveChanged = { [weak controller] in controller?.isPictureInPictureActive = $0 }
        configureRemoteControls()
        await controller.open(presentation.input, preserveViewport: preserveViewport)
    }

    private func hideAdjustment() async {
        guard adjustment != nil else { return }
        do { try await Task.sleep(for: .seconds(1.2)) } catch { return }
        adjustment = nil
    }

    private func hideJumpFeedback() async {
        guard jumpFeedback != nil else { return }
        do { try await Task.sleep(for: .milliseconds(900)) } catch { return }
        jumpFeedback = nil
    }

    private func suggestPanorama() async {
        let id = presentation.id
        guard controller.status == .ready, lastPanoramaSuggestion != id, controller.manualVRFormat == nil,
              let video = presentation.input.route.source.videoStream,
              controller.vrSettings.suggestsPanorama(width: video.width, height: video.height) else { return }
        lastPanoramaSuggestion = id
        showPanoramaSuggestion = true
        do { try await Task.sleep(for: .seconds(5)) } catch {
            if presentation.id == id { showPanoramaSuggestion = false }
            return
        }
        if presentation.id == id { showPanoramaSuggestion = false }
    }

    private func updateBufferingOverlay() async {
        showBuffering = false
        guard controller.status == .buffering else { return }
        do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
        showBuffering = controller.status == .buffering
    }

    private func hideUnlock() async {
        guard showUnlock, screenLocked, !voiceOver else { return }
        do { try await Task.sleep(for: .milliseconds(2500)) } catch { return }
        showUnlock = false
    }

    private func saveViewSettings() async {
        let settings = controller.vrSettings
        let mediaKey = presentation.mediaKey
        do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
        if controller.status != .idle, presentation.mediaKey == mediaKey { VRPreferences.save(settings, for: mediaKey) }
    }

    private func closePlayback() {
        if controller.status != .idle {
            VRPreferences.save(controller.vrSettings, for: presentation.mediaKey)
            VRVideoFormatPreferences.save(controller.manualVRFormat, for: presentation.formatKey)
        }
        model.latestPlaybackDiagnostic = diagnosticText
        transitionTask?.cancel()
        remoteBridge.deactivate()
        queue?.cancelAutoAdvance()
        OrientationLockController.shared.finishPlayback(in: windowScene, restorePortrait: autoLandscape)
        controller.close()
    }

    private func importSubtitle(_ result: Result<URL, any Error>) async {
        do { try await controller.attachSubtitleFile(result.get()) }
        catch is CancellationError { return }
        catch { queueIssue = arcMessage(error) }
    }

    private var header: some View {
        HStack(spacing: 12) {
            ArcGlassCircleButton(title: "关闭播放", symbol: "xmark", size: 40) { dismiss() }
            VStack(alignment: .leading, spacing: 2) {
                Text(presentation.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                if let subtitle = queue?.current?.subtitle {
                    Text(subtitle).font(.caption.monospacedDigit()).foregroundStyle(.white.opacity(0.72)).lineLimit(1)
                }
            }
            Spacer(minLength: 6)
            if controller.vrSettings.projection != .flat {
                ArcGlassCircleButton(title: "重置视角", symbol: "scope") {
                    controller.resetView()
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                }
            }
            screenOrientationMenu
            Menu {
                Button(showingStats ? "隐藏实时统计" : "显示实时统计", systemImage: "waveform.path.ecg") { showingStats.toggle() }
                Button("播放诊断", systemImage: "doc.text.magnifyingglass") { showingDiagnostics = true }
                Button("锁定屏幕", systemImage: "lock") {
                    closeDrawer()
                    screenLocked = true
                    showUnlock = true
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                }
                if flatNative {
                    Button("画中画", systemImage: "pip.enter") { pictureInPicture.toggle() }
                }
                if presentation.input.route.mode != .transcode {
                    Button("兼容播放选项", systemImage: "slider.horizontal.3") {
                        onCompatibility(presentation, controller.position, controller.currentTrackSelection())
                        dismiss()
                    }
                }
            } label: {
                Label("更多", systemImage: "ellipsis").labelStyle(.iconOnly)
                    .frame(width: 44, height: 44).background(.ultraThinMaterial, in: Circle()).contentShape(Rectangle())
            }
        }
        .foregroundStyle(.white)
        .buttonStyle(.plain)
        .controlSize(.large)
    }

    private var screenOrientationMenu: some View {
        Menu {
            Picker("屏幕方向", selection: Binding(get: { screenOrientation }, set: selectScreenOrientation)) {
                ForEach(PlaybackScreenOrientation.allCases) { option in
                    if option != .portraitUpsideDown || UIDevice.current.userInterfaceIdiom == .pad {
                        Text(option.title).tag(option)
                    }
                }
            }
        } label: {
            Label("屏幕方向", systemImage: "rotate.right").labelStyle(.iconOnly)
                .frame(width: 44, height: 44).background(.ultraThinMaterial, in: Circle()).contentShape(Rectangle())
        }
        .accessibilityValue(screenOrientation.title)
        .disabled(windowScene == nil)
    }

    private func selectScreenOrientation(_ next: PlaybackScreenOrientation) {
        guard let windowScene, screenOrientation != next else { return }
        applyScreenOrientation(next, in: windowScene)
    }

    private func applyScreenOrientation(_ next: PlaybackScreenOrientation, in scene: UIWindowScene) {
        screenOrientation = next
        OrientationLockController.shared.setMode(next, in: scene) { restored in
            screenOrientation = restored
            showOrientationIssue = true
        }
    }

    private var transport: some View {
        VStack(spacing: 2) {
            if let issue = controller.seekIssue, controller.status != .failed {
                Text(issue).font(.footnote).foregroundStyle(.secondary)
            }
            if controller.duration > 0 {
                let position = draggedPosition ?? controller.sliderPosition
                let durationText = remainingTime ? "−" + arcTime(controller.duration - position) : arcTime(controller.duration)
                HStack(spacing: 10) {
                    Text(arcTime(position)).frame(minWidth: 42, alignment: .leading)
                    ArcScrubber(position: position, duration: controller.duration, buffered: controller.bufferedPosition,
                                chapters: chapters, editing: draggedPosition != nil, enabled: controller.canSeek,
                                onChange: { draggedPosition = $0 }, onCommit: { target in
                        seek(to: target)
                        draggedPosition = nil
                        setControls(true)
                    }, onAdjust: skip)
                    .overlay(alignment: .top) {
                        if let draggedPosition {
                            VStack(spacing: 4) {
                                if let preview {
                                    Image(uiImage: preview).resizable().scaledToFit().frame(width: 156, height: 88)
                                        .clipShape(.rect(cornerRadius: 8))
                                }
                                Text(arcTime(draggedPosition)).font(ArcTheme.timecode)
                                    .padding(.horizontal, 15).padding(.vertical, 7)
                                    .background(.regularMaterial, in: Capsule())
                            }.offset(y: preview == nil ? -30 : -123).allowsHitTesting(false).accessibilityHidden(true)
                        }
                    }
                    Button {
                        remainingTime.toggle()
                    } label: {
                        Text(durationText)
                            .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(remainingTime ? "剩余时间" : "总时长")
                    .accessibilityValue(durationText)
                }
                .font(ArcTheme.timecode).monospacedDigit().foregroundStyle(.white)
            }
            ScrollView(.horizontal) {
                HStack(spacing: 8) {
                    if controller.vrSettings.projection != .flat { gyroscopeControl }
                    ArcFilterPill(title: "\(controller.rate.formatted())×") { openDrawer(.playback) }
                    ArcFilterPill(title: "音轨与字幕", symbol: "captions.bubble") { openDrawer(.tracks) }
                    ArcFilterPill(title: controller.vrSettings.projection.title, symbol: "viewfinder") { openDrawer(.picture) }
                    if queue?.items.isEmpty == false {
                        ArcFilterPill(title: "分段与章节", symbol: "list.bullet") { openDrawer(.playback) }
                    }
                    if let next = queue?.next {
                        ArcFilterPill(title: next.partContext == nil ? "下一集" : "下一段", symbol: "forward.end.fill") { openQueueItem(next) }
                    }
                    if flatNative { PlayerAirPlayPicker().frame(width: 44, height: 44).accessibilityLabel("AirPlay") }
                }
            }
            .scrollIndicators(.hidden)
        }
        .frame(maxWidth: 1_080)
        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { transportHeight = $0 }
    }

    private var gyroscopeControl: some View {
        let enabled = controller.vrSettings.motionEnabled
        return ArcFilterPill(title: "陀螺仪", symbol: "gyroscope", selected: enabled) {
            controller.vrSettings.motionEnabled.toggle()
        }
        .accessibilityValue(enabled ? "开启" : "关闭")
    }

    private var centerControls: some View {
        HStack(spacing: UIDevice.current.userInterfaceIdiom == .pad ? 64 : 36) {
            ArcGlassCircleButton(title: "后退 10 秒", symbol: "gobackward.10", size: 48) { skip(-10); setControls(true) }
            ArcGlassCircleButton(title: controller.isPlaying ? "暂停" : "播放",
                                 symbol: controller.isPlaying ? "pause.fill" : "play.fill", size: 64) { togglePlayback() }
            ArcGlassCircleButton(title: "前进 10 秒", symbol: "goforward.10", size: 48) { skip(10); setControls(true) }
        }
        .foregroundStyle(.white)
    }

    private var playerError: some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.circle").font(.title)
            Text("播放失败").font(.headline)
            if let error = controller.errorMessage {
                Text(error).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            Button("重试此片源") { retry(from: controller.position) }.buttonStyle(.borderedProminent)
            ShareLink(item: diagnosticText) { Label("分享诊断", systemImage: "square.and.arrow.up") }
            if presentation.input.route.mode != .transcode {
                Button("返回查看兼容选项") {
                    onCompatibility(presentation, controller.position, controller.currentTrackSelection())
                    dismiss()
                }
            }
        }
        .padding(22)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    private var liveDrawer: some View {
        GeometryReader { proxy in
            let horizontal = proxy.size.width > proxy.size.height
            let wide = UIDevice.current.userInterfaceIdiom == .pad
            PlayerLiveDrawer(selection: $drawerTab, onClose: closeDrawer, onDiagnostics: {
                closeDrawer()
                showingDiagnostics = true
            }) {
                pictureOptions
            } tracks: {
                trackOptions
            } playback: {
                timelineOptions
            }
            .frame(width: horizontal ? min(wide ? 340 : 304, proxy.size.width * 0.46) : max(0, proxy.size.width - 24),
                   height: horizontal ? max(0, proxy.size.height - 24) : max(0, proxy.size.height * 0.44))
            .padding(12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: horizontal ? .trailing : .bottom)
            .transition(.move(edge: horizontal ? .trailing : .bottom).combined(with: .opacity))
        }
    }

    @ViewBuilder private var pictureOptions: some View {
        @Bindable var controller = controller
        ArcLabeledPicker("投影", selection: Binding(
            get: { controller.manualVRFormat?.projection },
            set: { value in
                if let value { controller.selectProjection(value) }
                else { controller.useAutomaticVRFormat() }
            }
        )) {
            Text("自动识别").tag(nil as VRProjection?)
            ForEach(VRProjection.allCases) { Text($0.title).tag(Optional($0)) }
        }
        ArcLabeledPicker("立体布局", selection: Binding(get: { controller.vrSettings.stereo }, set: controller.selectStereo)) {
            ForEach(VRStereoLayout.allCases) { Text($0.title).tag($0) }
        }
        ArcLabeledPicker("显示方式", selection: $controller.vrSettings.display) {
            ForEach(VRDisplayMode.allCases) { Text($0.title).tag($0) }
        }
        if controller.vrSettings.display == .headset {
            ArcLabeledSlider("瞳距偏移", value: $controller.vrSettings.ipdShift, in: -0.15...0.15)
            ArcLabeledSlider("镜片畸变", value: $controller.vrSettings.distortionK1, in: 0...0.5)
            ArcLabeledSlider("边缘校正", value: $controller.vrSettings.distortionK2, in: 0...0.5)
        }
        Toggle("水平翻转", isOn: $controller.vrSettings.horizontalFlip)
        Toggle("垂直翻转", isOn: $controller.vrSettings.verticalFlip)
        if controller.vrSettings.stereo != .mono {
            ArcLabeledPicker("编码布局", selection: Binding(get: { controller.vrSettings.packing }, set: controller.selectPacking)) {
                ForEach(StereoPacking.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            ArcLabeledPicker("眼位", selection: $controller.vrSettings.eye) {
                ForEach(VREye.allCases) { Text($0.title).tag($0) }
            }
            Toggle("互换左右眼", isOn: Binding(get: { controller.vrSettings.eyeSwap }, set: controller.selectEyeSwap))
        }
        if controller.vrSettings.projection != .flat {
            Toggle("陀螺仪", isOn: $controller.vrSettings.motionEnabled)
            Toggle("地平线锁定", isOn: $controller.vrSettings.horizonLock)
            ArcLabeledSlider("躺看仰角", value: $controller.vrSettings.tiltOffset, in: -45...45, step: 1) { "\(Int($0))°" }
            HStack {
                ArcFilterPill(title: "标准", selected: controller.vrSettings.tiltOffset == 0) { controller.vrSettings.tiltOffset = 0 }
                ArcFilterPill(title: "半躺", selected: controller.vrSettings.tiltOffset == 20) { controller.vrSettings.tiltOffset = 20 }
                ArcFilterPill(title: "仰卧", selected: controller.vrSettings.tiltOffset == 40) { controller.vrSettings.tiltOffset = 40 }
            }
            Button("以当前姿势设为水平", systemImage: "level") {
                controller.resetView()
                controller.vrSettings.tiltOffset = 0
                VRStateController.shared.calibrateLevel()
            }.frame(minHeight: 44)
            ArcLabeledSlider("视野", value: $controller.vrSettings.fieldOfView, in: 35...115, step: 1) { "\(Int($0))°" }
            ArcLabeledSlider("拖动灵敏度", value: $controller.vrSettings.sensitivity, in: 0.25...3)
            Button("重置视角", systemImage: "scope") { controller.resetView() }.frame(minHeight: 44)
        } else {
            ArcLabeledPicker("画面比例", selection: $controller.vrSettings.flatFill) {
                ForEach(VRFlatFill.allCases) { Text($0.title).tag($0) }
            }
        }
    }

    @ViewBuilder private var trackOptions: some View {
        @Bindable var controller = controller
        if let notice = controller.trackSelectionNotice {
            Text(notice).font(.footnote).foregroundStyle(ArcTheme.textSecondary)
        }
        if !controller.audioOptions.isEmpty {
            ArcLabeledPicker("音轨", selection: Binding(
                get: { controller.selectedAudioID },
                set: { if let id = $0 { controller.selectAudio(id) } }
            )) {
                if controller.selectedAudioID == nil { Text("当前音轨").tag(nil as String?) }
                ForEach(controller.audioOptions) { Text($0.title).tag(Optional($0.id)) }
            }
        }
        if !controller.subtitleOptions.isEmpty {
            ArcLabeledPicker("字幕", selection: Binding(get: { controller.selectedSubtitleID }, set: controller.selectSubtitle)) {
                if controller.canDisableSubtitle || controller.selectedSubtitleID == nil {
                    Text("关闭").tag(nil as String?)
                }
                ForEach(controller.subtitleOptions) { Text($0.title).tag(Optional($0.id)) }
            }
        }
        if controller.bitmapSubtitleInHeadset {
            Text("双目分屏暂不支持图形字幕，请切换文本字幕或手持模式。")
                .font(.footnote).foregroundStyle(ArcTheme.textSecondary)
        }
        if controller.audioOptions.isEmpty, controller.subtitleOptions.isEmpty {
            Text("当前片源暂无可切换轨道").foregroundStyle(ArcTheme.textSecondary)
        }
        if controller.isExternalPlayback {
            Stepper("音频延迟 \(controller.audioDelay, specifier: "%.1f") 秒", value: $controller.audioDelay, in: -5...5, step: 0.1)
                .monospacedDigit()
            Toggle("增强人声", isOn: $controller.speechEnhancement)
        }
        Button("导入本机字幕", systemImage: "doc.badge.plus") { showingSubtitlePicker = true }.frame(minHeight: 44)
        Divider()
        AITranslationOptionsView(playback: controller.aiTranslation, setEnabled: controller.setAITranslationEnabled)
        Divider()
        SubtitleOptionsView(preferences: Binding(get: { controller.subtitles.preferences }, set: { controller.subtitles.preferences = $0 }),
                            headset: controller.vrSettings.display == .headset)
    }

    @ViewBuilder private var timelineOptions: some View {
        ArcLabeledPicker("倍速", selection: Binding(get: { controller.rate }, set: controller.setRate)) {
            ForEach([Float(0.5), 0.75, 1, 1.25, 1.5, 2, 2.5, 3], id: \.self) { rate in
                Text("\(rate.formatted())×").monospacedDigit().tag(rate)
            }
        }
        if presentation.mediaSources.count > 1 {
            ArcLabeledPicker("片源版本", selection: Binding(get: { presentation.input.route.source.id }, set: switchVersion)) {
                ForEach(presentation.mediaSources) { source in
                    Text(PlaybackLaunchCoordinator.versionTitle(source, for: presentation.item)).tag(source.id)
                }
            }.disabled(switchingPresentation)
        }
        if let queue, !queue.items.isEmpty {
            ArcSectionHeader(title: "分段与剧集")
            ForEach(queue.items) { entry in
                Button { openQueueItem(entry) } label: {
                    HStack(spacing: 8) {
                        MediaArtwork(model: model, account: account, item: entry.item, width: 240, ratio: 16 / 9,
                                     preferred: [.thumb, .backdrop, .primary]).frame(width: 78)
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
                    }.frame(minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain).disabled(queue.isSwitching)
            }
        }
        if !chapters.isEmpty {
            ArcSectionHeader(title: "章节")
            ForEach(Array(presentation.item.chapters.enumerated()), id: \.offset) { index, chapter in
                Button { seek(to: Double(chapter.startPositionTicks) / 1e7) } label: {
                    HStack {
                        Text(chapter.name ?? "第 \(index + 1) 章")
                        Spacer()
                        Text(arcTime(Double(chapter.startPositionTicks) / 1e7)).font(ArcTheme.timecode)
                    }.frame(minHeight: 44).contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
        }
    }

    private func openDrawer(_ tab: PlayerDrawerTab) {
        drawerTab = tab
        withAnimation(ArcTheme.drawerAnimation) { options = true }
    }

    private func closeDrawer() {
        withAnimation(ArcTheme.drawerAnimation) { options = false }
        keyboardControls = !voiceOver
        setControls(true)
    }

    private var diagnosticText: String {
        let diagnostic = controller.diagnostics
        guard let entry = queue?.current, entry.id == presentation.item.id,
              case .part = entry.kind, let part = entry.subtitle else { return diagnostic }
        return diagnostic + "\n分段 · " + part
    }

    private func togglePlayback() {
        if controller.status == .ended {
            requestTransition(.replay(0))
        } else {
            controller.togglePlayback()
            setControls(true)
        }
    }

    private func skip(_ delta: Double) {
        seek(to: max(0, controller.sliderPosition + delta))
    }

    private func seek(to position: Double) {
        if controller.status == .ended {
            guard position < controller.duration else { return }
            requestTransition(.replay(position))
        } else {
            controller.seek(to: position)
        }
    }

    private func retry(from position: Double) {
        onRetry(presentation, position, controller.currentTrackSelection())
        dismiss()
    }

    private static let subtitleTypes = ["srt", "ass", "ssa", "vtt", "sup"].compactMap { UTType(filenameExtension: $0) }

    private func gestures(size: CGSize) -> some View {
        PlayerGestureOverlay(isVR: controller.vrSettings.projection != .flat, locked: screenLocked,
                             seekStep: Double(doubleTapSeconds), volume: controller.volume,
                             doubleTapEnabled: doubleTapEnabled, actions: .init(tap: {
            keyboardControls = !voiceOver
            if screenLocked { showUnlock = true }
            else { setControls(!controls) }
        }, centerDoubleTap: {
            if controller.vrSettings.projection != .flat, doubleTapReset {
                controller.resetView()
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            } else { togglePlayback() }
        }, skip: { delta in
            skip(delta)
            let amount = Int(delta)
            jumpFeedback = (jumpFeedback ?? 0).signum() == amount.signum() ? (jumpFeedback ?? 0) + amount : amount
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        }, pan: { delta in
            VRStateController.shared.pan(horizontal: Double(delta.width), vertical: Double(delta.height),
                                         viewportHeight: Double(size.height), settings: controller.vrSettings)
        }, panEnded: { velocity in
            VRStateController.shared.beginInertia(horizontal: Double(velocity.width), vertical: Double(velocity.height),
                                                  viewportHeight: Double(size.height), settings: controller.vrSettings)
        }, stopInertia: {
            VRStateController.shared.stopInertia()
        }, pinch: { scale in
            VRStateController.shared.pinch(scale: Double(scale), settings: controller.vrSettings)
        }, temporaryRate: { speed in
            if let speed {
                if previousRate == nil { previousRate = controller.rate }
                controller.setRate(speed)
            } else if let previousRate {
                controller.setRate(previousRate)
                self.previousRate = nil
            }
            temporaryRate = speed
        }, scrub: { fraction in
            guard controller.canSeek else { return }
            let start = draggedPosition ?? controller.sliderPosition
            draggedPosition = min(controller.duration, max(0, start + fraction * min(controller.duration, 300)))
            if !controls { setControls(true) }
        }, scrubCommit: { committed in
            if committed, let draggedPosition { seek(to: draggedPosition) }
            draggedPosition = nil
            setControls(true)
        }, adjustment: { change in
            if case .volume(let volume) = change { controller.volume = volume }
            adjustment = change
            adjustmentRevision += 1
        }))
    }

    private func adjustmentOverlay(_ adjustment: PlayerGestureAdjustment) -> some View {
        let value: Float
        let symbol: String
        let side: Alignment
        switch adjustment {
        case .brightness(let brightness): (value, symbol, side) = (brightness, "sun.max.fill", .leading)
        case .volume(let volume): (value, symbol, side) = (volume, "speaker.wave.2.fill", .trailing)
        }
        return VStack(spacing: 7) {
            GeometryReader { proxy in
                Capsule().fill(.white.opacity(0.22)).overlay(alignment: .bottom) {
                    Capsule().fill(.white).frame(height: proxy.size.height * CGFloat(value))
                }
            }.frame(width: 4, height: 78)
            Image(systemName: symbol).font(.caption)
        }
        .frame(width: 36, height: 144).background(.regularMaterial, in: Capsule())
        .padding(.horizontal, 20).frame(maxWidth: .infinity, alignment: side).allowsHitTesting(false)
    }

    private enum QueueAction {
        case item(PlaybackQueueItem, automatic: Bool)
        case replay(Double)
        case version(String)
    }

    private func openQueueItem(_ entry: PlaybackQueueItem, automatic: Bool = false) {
        requestTransition(.item(entry, automatic: automatic))
    }

    private func switchVersion(_ sourceID: String) {
        guard sourceID != presentation.input.route.source.id else { return }
        requestTransition(.version(sourceID))
    }

    private func requestTransition(_ action: QueueAction) {
        Task {
            if case let .item(entry, automatic) = action {
                await queue?.activate(entry) { await transition(to: .item($0, automatic: automatic)) }
            } else {
                _ = await transition(to: action)
            }
        }
    }

    private func scheduleAutoAdvance() {
        guard controller.status == .ended, autoAdvance, !autoAdvanceCancelled, !switchingPresentation, scenePhase != .background,
              let queue, queue.secondsRemaining == nil, !queue.isSwitching else { return }
        queue.scheduleAutoAdvance(partDelay: partDelay) { await transition(to: .item($0, automatic: true)) }
    }

    private func upgradeQueue(with entries: [PlaybackQueueItem]) {
        guard entries.contains(where: { $0.id == presentation.item.id }) else { return }
        if let current = queue {
            if let context = presentation.partContext,
               let matching = entries.first(where: { $0.id == presentation.item.id }),
               !matching.isSameMultipartTitle(as: context) { return }
            current.replaceItems(entries, keepingCurrentItemID: presentation.item.id)
        } else {
            queue = PlaybackQueue(items: entries, startingAt: presentation.item.id)
        }
        configureRemoteControls()
        scheduleAutoAdvance()
    }

    private func transition(to action: QueueAction) async -> Bool {
        guard !switchingPresentation, model.isCurrent(account) else { return false }
        switchingPresentation = true
        let operation = Task { await prepareTransition(to: action) }
        transitionTask = operation
        defer { transitionTask = nil; switchingPresentation = false }
        return await withTaskCancellationHandler {
            await operation.value
        } onCancel: {
            operation.cancel()
        }
    }

    private func prepareTransition(to action: QueueAction) async -> Bool {
        let old = presentation
        let item: MediaItem
        let attempt: PlaybackAttempt
        let context: PlaybackQueueItem.PartContext?
        let title: String
        let inheritSettings: Bool
        let sources: [MediaSourceInfo]
        switch action {
        case let .item(entry, automatic):
            guard !automatic || scenePhase != .background else { return false }
            item = entry.item
            let ticks = model.userData.positionTicks(for: item, account: account) ?? item.positionTicks ?? 0
            let seconds = automatic ? 0 : Double(max(0, ticks)) / 10_000_000
            attempt = PlaybackAttempt(sourceID: entry.sourceID, audioIndex: nil, subtitleIndex: nil, position: seconds, mode: nil)
            context = entry.partContext
            title = entry.title
            inheritSettings = entry.isSameMultipartTitle(as: old.partContext)
            sources = []
        case let .replay(seconds):
            item = old.item
            attempt = old.attempt.retry(mode: old.input.route.mode, position: seconds, tracks: controller.currentTrackSelection())
            context = old.partContext
            title = old.title
            inheritSettings = true
            sources = old.mediaSources
        case let .version(sourceID):
            item = old.item
            attempt = PlaybackAttempt(sourceID: sourceID, audioIndex: nil, subtitleIndex: nil, position: controller.position, mode: nil)
            context = old.partContext
            title = old.title
            inheritSettings = false
            sources = old.mediaSources
        }
        do {
            let next = try await PlaybackLaunchCoordinator(model: model, account: account).prepare(
                item, attempt: attempt, inheritedSettings: inheritSettings ? controller.vrSettings : nil,
                inheritedTracks: (old.input.route.source, controller.currentTrackSelection()), displayTitle: title,
                queueItems: queue?.items ?? old.queueItems, partContext: context, knownSources: sources
            )
            guard !Task.isCancelled, model.isCurrent(account), presentation.id == old.id else { return false }
            VRPreferences.save(controller.vrSettings, for: old.mediaKey)
            preserveViewport = inheritSettings
            currentPresentation = next
            queue?.cancelAutoAdvance()
            if next.queueItems.contains(where: { $0.id == next.item.id }) {
                if let queue { queue.replaceItems(next.queueItems, keepingCurrentItemID: next.item.id) }
                else { queue = PlaybackQueue(items: next.queueItems, startingAt: next.item.id) }
            } else { queue = nil }
            showPanoramaSuggestion = false
            draggedPosition = nil
            preview = nil
            previewTile = nil
            previewTileIndex = nil
            skippedSegments = []
            dismissQueueIssue()
            closeDrawer()
            return true
        } catch is CancellationError { return false }
        catch {
            model.handle(error, account: account)
            queueIssue = arcMessage(error)
            queueRetry = action
            autoAdvanceCancelled = true
            return false
        }
    }

    private func queueIssueOverlay(_ issue: String) -> some View {
        VStack {
            Spacer()
            HStack(spacing: 8) {
                Label(issue, systemImage: "exclamationmark.circle").font(.footnote).foregroundStyle(ArcTheme.warning)
                if let queueRetry {
                    Button("重试") {
                        dismissQueueIssue()
                        requestTransition(queueRetry)
                    }.frame(minHeight: 44)
                }
                ArcGlassCircleButton(title: "关闭提示", symbol: "xmark", size: 32, action: dismissQueueIssue)
            }.padding(.leading, 12).background(.regularMaterial, in: Capsule())
        }.padding(.bottom, 116)
    }

    private func hideQueueIssue() async {
        guard queueIssue != nil else { return }
        do { try await Task.sleep(for: .seconds(8)) } catch { return }
        dismissQueueIssue()
    }

    private func dismissQueueIssue() {
        queueIssue = nil
        queueRetry = nil
    }

    private func configureRemoteControls() {
        remoteBridge.activate(.init(setPlaying: { target in
            if target != controller.isPlaying { togglePlayback() }
        }, toggle: togglePlayback, seek: seek, skip: skip,
        previous: queue?.items.isEmpty == false ? { if let previous = queue?.previous { openQueueItem(previous) } } : nil,
        next: queue?.items.isEmpty == false ? { if let next = queue?.next { openQueueItem(next) } } : nil))
        publishNowPlaying()
    }

    private func publishNowPlaying() {
        remoteBridge.publish(title: presentation.title, subtitle: queue?.current?.subtitle,
                             duration: controller.duration, position: controller.position, rate: controller.isPlaying ? controller.rate : 0)
    }

    private var activeSegment: MediaSegment? {
        segments.first { segment in
            guard !skippedSegments.contains(segment.id), ["intro", "outro"].contains(segment.kind.lowercased()) else { return false }
            let ticks = PlaybackAttempt.ticks(controller.position)
            return segment.startTicks <= ticks && ticks < segment.endTicks
        }
    }

    private func loadSegments() async {
        let itemID = presentation.item.id
        segments = []
        do {
            let available = try await model.client.mediaSegments(for: account, itemID: itemID)
            if !Task.isCancelled, presentation.item.id == itemID { segments = available }
        } catch { model.handle(error, account: account) }
    }

    private func skipSegment(_ segment: MediaSegment) {
        guard controller.canSeek else { return }
        skippedSegments.insert(segment.id)
        seek(to: Double(segment.endTicks) / 1e7)
    }

    private struct PreviewRequest: Hashable {
        let item: String
        let source: String
        let info: TrickplayInfo
        let tile: Int
        let cell: Int
    }

    private var previewRequest: PreviewRequest? {
        let source = presentation.input.route.source.id
        guard let position = draggedPosition, position.isFinite,
              let info = presentation.item.trickplay[source]?.values.filter({ (1...1920).contains($0.width) })
                .min(by: { abs($0.width - 320) < abs($1.width - 320) }), (1...1080).contains(info.height),
              (1...48).contains(info.tileWidth), (1...48).contains(info.tileHeight), info.interval > 0, info.thumbnailCount > 0 else { return nil }
        let sample = Int(min(Double(info.thumbnailCount - 1), max(0, position * 1000 / Double(info.interval))))
        let perTile = info.tileWidth * info.tileHeight
        return PreviewRequest(item: presentation.item.id, source: source, info: info, tile: sample / perTile, cell: sample % perTile)
    }

    private func loadPreview(_ request: PreviewRequest?) async {
        guard !Task.isCancelled, request == previewRequest else { return }
        guard let request else { preview = nil; return }
        do {
            if previewTileIndex != request.tile || previewTile == nil {
                preview = nil
                try await Task.sleep(for: .milliseconds(90))
                let data = try await model.client.trickplayTile(for: account, itemID: request.item, width: request.info.width,
                                                               index: request.tile, mediaSourceID: request.source)
                guard !Task.isCancelled, previewRequest == request else { return }
                previewTile = UIImage(data: data)
                previewTileIndex = request.tile
            }
            guard let sheet = previewTile?.cgImage else { preview = nil; return }
            let row = request.cell / request.info.tileWidth
            let column = request.cell % request.info.tileWidth
            let rect = CGRect(x: CGFloat(column * request.info.width), y: CGFloat(row * request.info.height),
                              width: CGFloat(request.info.width), height: CGFloat(request.info.height))
            preview = sheet.cropping(to: rect).map { UIImage(cgImage: $0) }
        } catch is CancellationError { return }
        catch {
            if !Task.isCancelled, previewRequest == request { preview = nil }
        }
    }

    private func handleShortcut(_ key: KeyEquivalent) -> KeyPress.Result {
        guard !screenLocked, !options, !voiceOver else { return .ignored }
        switch key {
        case "j": skip(-10)
        case "l": skip(10)
        case "r": controller.resetView()
        case "c": openDrawer(.tracks)
        case "[": controller.setRate(max(0.5, controller.rate - 0.25))
        case "]": controller.setRate(min(3, controller.rate + 0.25))
        case "m":
            if controller.volume > 0 { unmutedVolume = controller.volume; controller.volume = 0 }
            else { controller.volume = unmutedVolume }
        default: return .ignored
        }
        setControls(true)
        return .handled
    }

    private func handleArrow(_ key: KeyEquivalent, fast: Bool) -> KeyPress.Result {
        guard !options, !voiceOver, !screenLocked, draggedPosition == nil else { return .ignored }
        if controller.vrSettings.projection == .flat {
            if key == .leftArrow { skip(fast ? -30 : -10) }
            else if key == .rightArrow { skip(fast ? 30 : 10) }
            else { return .ignored }
        } else {
            let step = Double.pi / (fast ? 15 : 45)
            let yaw = key == .leftArrow ? -step : key == .rightArrow ? step : 0
            let pitch = key == .downArrow ? -step : key == .upArrow ? step : 0
            VRStateController.shared.rotate(yaw: yaw, pitch: pitch)
        }
        setControls(true)
        return .handled
    }

    private func setControls(_ visible: Bool) {
        withAnimation(ArcTheme.hudAnimation) { controls = visible }
        controlsRevision += 1
    }

    private func hideControlsIfPlaying() async {
        guard controls, !voiceOver, !screenLocked, controller.isPlaying, !options, draggedPosition == nil else { return }
        do { try await Task.sleep(for: .seconds(4)) } catch { return }
        guard controller.isPlaying, !options, draggedPosition == nil else { return }
        setControls(false)
    }

    private struct ControlsTimer: Equatable {
        let revision: Int
        let playing: Bool
    }
}
