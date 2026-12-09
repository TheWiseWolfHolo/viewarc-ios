import ImageIO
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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var controller = PlaybackController()
    @State private var controls = true
    @State private var controlsRevision = 0
    @State private var options = false
    @State private var drawerTab: PlayerDrawerTab = .picture
    @State private var drawerSection: PlayerDrawerSection?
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
    @State private var activeSegment: MediaSegment?
    @State private var skippedSegments: Set<String> = []
    @State private var showingSubtitlePicker = false
    @State private var screenOrientation: PlaybackScreenOrientation = .automatic
    @State private var showOrientationIssue = false
    @State private var temporaryRate: Float?
    @State private var previousRate: Float?
    @State private var adjustment: PlayerGestureAdjustment?
    @State private var adjustmentRevision = 0
    @State private var preview: UIImage?
    @State private var previewFraction: CGFloat?
    @State private var previewSheet: (key: PreviewTileRequest, bitmap: TrickplayBitmap)?
    @State private var trickplayDecoder = TrickplayDecoder()
    @State private var windowScene: UIWindowScene?
    @State private var unmutedVolume: Float = 1
    @State private var jumpFeedback: Int?
    @State private var showPanoramaSuggestion = false
    @State private var lastPanoramaSuggestion: UUID?
    @State private var remoteBridge = RemoteCommandBridge()
    @State private var pictureInPicture = PlayerPictureInPicture()
    @State private var pictureInPicturePossible = false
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
    private var flatNative: Bool {
        !controller.isExternalPlayback && !controller.hasDirectMetalPlayback && !controller.vrSettings.usesMetal
    }
    private var nativeWorldSubtitle: Bool {
        !controller.isExternalPlayback && (controller.hasDirectMetalPlayback || controller.showsPanoramaSurface)
            && controller.vrSettings.projection != .flat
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
                pictureInPicture.attach(flatNative ? layer : nil)
            })
                .ignoresSafeArea()
                .accessibilityHidden(true)
            if !nativeWorldSubtitle {
                PlayerSubtitleHost(controller: controller, controlsVisible: showsControls, controlsHeight: transportHeight)
            }
            GeometryReader { proxy in
                gestures(size: proxy.size)
            }
            .ignoresSafeArea().accessibilityHidden(true)

            if controller.isAwaitingSeek {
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
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: ArcRadius.lg, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: ArcRadius.lg, style: .continuous)
                        .strokeBorder(ArcTheme.strokeGlass, lineWidth: 0.5)
                        .allowsHitTesting(false)
                }
            }

            if showsControls {
                VStack {
                    ArcTheme.playerTopScrim.frame(height: 112)
                    Spacer(minLength: 0)
                    ArcTheme.playerBottomScrim.frame(height: 172)
                }
                .ignoresSafeArea().allowsHitTesting(false).accessibilityHidden(true)
                if !options && [.ready, .buffering, .ended].contains(controller.status) {
                    centerControls
                }
                VStack(spacing: 0) {
                    header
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
                    HStack { PlayerStatsHost(controller: controller); Spacer() }
                    Spacer()
                }
                .padding(.leading, 16).padding(.top, 64).allowsHitTesting(false)
            }
            if !screenLocked, !options { topStatusPill }
            if options, !screenLocked {
                Color.black.opacity(0.001).ignoresSafeArea().contentShape(Rectangle())
                    .onTapGesture(perform: closeDrawer).accessibilityHidden(true)
                liveDrawer
            }
            if let adjustment, !screenLocked { adjustmentOverlay(adjustment) }
            if let jumpFeedback, !screenLocked {
                HStack {
                    if jumpFeedback > 0 { Spacer() }
                    Label("\(jumpFeedback > 0 ? "+" : "")\(jumpFeedback)s", systemImage: jumpFeedback > 0 ? "forward.fill" : "backward.fill")
                        .font(.headline.monospacedDigit()).contentTransition(.numericText(value: Double(jumpFeedback)))
                        .padding(.horizontal, 20).padding(.vertical, 12)
                        .background(.ultraThinMaterial, in: Capsule())
                        .overlay { Capsule().strokeBorder(ArcTheme.strokeGlass, lineWidth: 0.5).allowsHitTesting(false) }
                        .animation(ArcTheme.hudAnimation, value: jumpFeedback)
                    if jumpFeedback < 0 { Spacer() }
                }.padding(44).allowsHitTesting(false)
            }
            if let segment = activeSegment, !screenLocked, !options, !autoSkipSegments {
                VStack { Spacer(); HStack { Spacer(); ArcFilterPill(title: segment.kind.lowercased() == "intro" ? "跳过片头" : "跳过片尾", compact: true) {
                    skipSegment(segment)
                } } }.padding(.trailing, 18).padding(.bottom, showsControls ? max(24, transportHeight + 18) : 24)
            }
            if let seconds = queue?.secondsRemaining, let next = queue?.next {
                VStack(spacing: 10) {
                    Text("即将播放 \(next.subtitle ?? next.title)").font(.headline)
                    Text(String(seconds)).font(.title2.monospacedDigit())
                    HStack(spacing: 10) {
                        ArcFilterPill(title: "取消", compact: true) { autoAdvanceCancelled = true; queue?.cancelAutoAdvance() }
                        ArcFilterPill(title: "现在播放", selected: true, compact: true) { openQueueItem(next, automatic: true) }
                    }
                }
                .padding(16)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: ArcRadius.lg, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: ArcRadius.lg, style: .continuous)
                        .strokeBorder(ArcTheme.strokeGlass, lineWidth: 0.5)
                        .allowsHitTesting(false)
                }
            }
            if let queueIssue { queueIssueOverlay(queueIssue) }
            if screenLocked, showUnlock || voiceOver {
                VStack {
                    Spacer()
                    ArcFilterPill(title: "屏幕已锁定 · 点按解锁", symbol: "lock.fill", compact: true) {
                        screenLocked = false
                        showUnlock = false
                        setControls(true)
                    }
                }
                .padding(.bottom, 16)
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
                if phase != .active { draggedPosition = nil; previewFraction = nil }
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
            .background {
                PlayerPositionObserver(controller: controller) { position in
                    refreshActiveSegment(at: position)
                }
            }
            .onChange(of: controller.isPlaying) { _, _ in publishNowPlaying() }
            .onChange(of: controller.rate) { _, _ in publishNowPlaying() }
            .onChange(of: controller.duration) { _, _ in publishNowPlaying() }
            .onChange(of: queueItems) { _, items in upgradeQueue(with: items) }
            .onChange(of: controller.status) { _, _ in scheduleAutoAdvance() }
            .onChange(of: controller.canSeek) { _, canSeek in
                if !canSeek { draggedPosition = nil; previewFraction = nil }
            }
            .onChange(of: controller.subtitles.preferences) { _, _ in controller.refreshSubtitleAppearance() }
            .onChange(of: controller.aiTranslation.caption != nil) { _, _ in controller.refreshSubtitleAppearance() }
            .onChange(of: subtitleLayout, initial: true) { _, layout in
                controller.setSubtitleLayout(height: Double(layout.height), bottomInset: Double(layout.obstruction))
            }
            .task(id: presentation.item.id) { await loadSegments() }
            .task(id: previewRequest?.key) { await loadPreviewSheet(previewRequest?.key) }
            .task(id: previewRequest) { await cropPreview(previewRequest) }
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
                controlsRevision += 1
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
        let possible = $pictureInPicturePossible
        pictureInPicture.onPossibleChanged = { possible.wrappedValue = $0 }
        pictureInPicturePossible = pictureInPicture.isPossible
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
        let formatKey = presentation.formatKey
        do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
        if controller.status != .idle, presentation.formatKey == formatKey { VRPreferences.save(settings, for: formatKey) }
    }

    private func closePlayback() {
        if controller.status != .idle {
            VRPreferences.save(controller.vrSettings, for: presentation.formatKey)
            VRVideoFormatPreferences.save(controller.manualVRFormat, for: presentation.formatKey)
        }
        model.latestPlaybackDiagnostic = diagnosticText
        transitionTask?.cancel()
        remoteBridge.deactivate()
        queue?.cancelAutoAdvance()
        OrientationLockController.shared.finishPlayback(in: windowScene, restorePortrait: autoLandscape || screenOrientation != .automatic)
        controller.close()
    }

    private func importSubtitle(_ result: Result<URL, any Error>) async {
        do { try await controller.attachSubtitleFile(result.get()) }
        catch is CancellationError { return }
        catch { queueIssue = arcMessage(error) }
    }

    @ViewBuilder private var topStatusPill: some View {
        let topOffset: CGFloat = showsControls ? 62 : 16
        VStack {
            if let temporaryRate {
                Label("\(temporaryRate.formatted())×", systemImage: "forward.fill")
                    .font(ArcTheme.timecode).foregroundStyle(.white)
                    .contentTransition(.numericText())
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay { Capsule().strokeBorder(ArcTheme.glassSpecularBorder, lineWidth: 0.5).allowsHitTesting(false) }
                    .allowsHitTesting(false)
            } else if showPanoramaSuggestion, controller.vrSettings.projection == .flat {
                HStack(spacing: 8) {
                    Button {
                        showPanoramaSuggestion = false
                        controller.selectVR180SideBySide()
                    } label: {
                        Label("2∶1 超高分 · 切至 VR180", systemImage: "viewfinder")
                            .font(.caption.weight(.semibold)).foregroundStyle(.white)
                            .padding(.leading, 12).padding(.vertical, 8)
                    }
                    .buttonStyle(.plain)
                    Button { showPanoramaSuggestion = false } label: {
                        Image(systemName: "xmark")
                            .font(.caption2.weight(.bold)).foregroundStyle(.white.opacity(0.8))
                            .frame(width: 28, height: 28).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.trailing, 4)
                    .accessibilityLabel("关闭投影建议")
                }
                .background(.ultraThinMaterial, in: Capsule())
                .overlay { Capsule().strokeBorder(ArcTheme.glassSpecularBorder, lineWidth: 0.5).allowsHitTesting(false) }
            } else if controller.suggestsFisheyeCalibration, showsControls {
                Button { openDrawer(.picture) } label: {
                    Label("疑似鱼眼片源 · 选择镜头预设", systemImage: "viewfinder")
                        .font(.caption.weight(.semibold)).foregroundStyle(.white)
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: Capsule())
                        .overlay { Capsule().strokeBorder(ArcTheme.glassSpecularBorder, lineWidth: 0.5).allowsHitTesting(false) }
                }
                .buttonStyle(.plain)
            } else if let notice = controller.trackSelectionNotice, controller.status != .failed, showsControls {
                Text(notice).font(.footnote).foregroundStyle(.white)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay { Capsule().strokeBorder(ArcTheme.glassSpecularBorder, lineWidth: 0.5).allowsHitTesting(false) }
                    .allowsHitTesting(false)
            }
            Spacer()
        }
        .padding(.top, topOffset)
        .environment(\.colorScheme, .dark)
    }

    private var header: some View {
        HStack(spacing: 12) {
            ArcGlassCircleButton(title: "关闭播放", symbol: "xmark", size: 40) { dismiss() }
            VStack(alignment: .leading, spacing: 2) {
                Text(presentation.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                    .shadow(color: .black.opacity(0.6), radius: 2, y: 1)
                let resolution: String? = presentation.input.route.source.videoStream?.width
                    .flatMap { $0 >= 7_680 ? "8K" : $0 >= 3_840 ? "4K" : nil }
                let badges = [queue?.current?.subtitle,
                              controller.vrSettings.projection != .flat ? controller.vrSettings.projection.title : nil,
                              resolution == "8K" || resolution == "4K" ? resolution : nil].compactMap { $0 }
                if !badges.isEmpty {
                    Text(badges.joined(separator: " · ")).font(.caption.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.76)).lineLimit(1)
                }
            }
            Spacer(minLength: 6)
            HStack(spacing: 0) {
                screenOrientationMenu
                Button {
                    closeDrawer()
                    screenLocked = true
                    showUnlock = true
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                } label: {
                    headerIcon("锁定屏幕", symbol: "lock")
                }.buttonStyle(ArcSpringPressStyle())
                Menu {
                    Button(showingStats ? "隐藏实时统计" : "显示实时统计", systemImage: "waveform.path.ecg") { showingStats.toggle() }
                    Button("播放诊断", systemImage: "doc.text.magnifyingglass") { showingDiagnostics = true }
                    if flatNative {
                        Button("画中画", systemImage: "pip.enter") { pictureInPicture.toggle() }
                            .disabled(!pictureInPicturePossible && !pictureInPicture.isActive)
                    }
                    if presentation.input.route.mode != .transcode {
                        Button("兼容播放选项", systemImage: "slider.horizontal.3") {
                            onCompatibility(presentation, controller.position, controller.currentTrackSelection())
                            dismiss()
                        }
                    }
                } label: {
                    headerIcon("更多", symbol: "ellipsis")
                }
            }
            .background {
                Capsule().fill(.ultraThinMaterial)
                    .environment(\.colorScheme, .dark)
                    .overlay { Capsule().strokeBorder(ArcTheme.glassSpecularBorder, lineWidth: 0.5) }
                    .shadow(color: .black.opacity(0.24), radius: 8, x: 0, y: 3)
                    .allowsHitTesting(false)
            }
        }
        .foregroundStyle(.white)
        .buttonStyle(.plain)
        .controlSize(.large)
    }

    private func headerIcon(_ title: String, symbol: String) -> some View {
        Label(title, systemImage: symbol).labelStyle(.iconOnly)
            .font(.system(size: 15, weight: .semibold))
            .frame(width: 40, height: 40).contentShape(Rectangle())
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
            headerIcon("屏幕方向", symbol: "rotate.right")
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
            PlayerProgressControls(controller: controller, chapters: chapters, remainingTime: $remainingTime,
                                   draggedPosition: draggedPosition, fingerFraction: previewFraction, preview: preview,
                                   onChange: { position, finger in
                draggedPosition = position
                previewFraction = finger
            }, onCommit: { target in
                seek(to: target)
                draggedPosition = nil
                previewFraction = nil
                setControls(true)
            }, onCancel: {
                draggedPosition = nil
                previewFraction = nil
                controlsRevision += 1
            }, onAdjust: { delta in
                skip(delta)
                controlsRevision += 1
            }, onToggleTime: {
                controlsRevision += 1
            })
            HStack(spacing: 2) {
                Menu {
                    projectionPresetButtons
                } label: {
                    quickIcon("投影预设", symbol: "viewfinder", active: controller.vrSettings.projection != .flat)
                }
                if controller.vrSettings.projection != .flat {
                    quickButton("回正", symbol: "scope") {
                        controller.resetView()
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    }
                    gyroscopeControl
                }
                Spacer(minLength: 4)
                translationQuickControl
                Menu {
                    ForEach([Float(0.5), 0.75, 1, 1.25, 1.5, 2, 2.5, 3], id: \.self) { speed in
                        Button {
                            controller.setRate(speed)
                            controlsRevision += 1
                        } label: {
                            if controller.rate == speed {
                                Label("\(speed.formatted())×", systemImage: "checkmark")
                            } else {
                                Text("\(speed.formatted())×")
                            }
                        }
                    }
                    Divider()
                    Button("播放与队列设置", systemImage: "slider.horizontal.3") { openDrawer(.playback) }
                } label: {
                    Text("\(controller.rate.formatted())×").font(.subheadline.weight(.semibold)).monospacedDigit()
                        .contentTransition(.numericText())
                        .minimumScaleFactor(0.75).lineLimit(1)
                        .frame(minWidth: 40, minHeight: 44).contentShape(Rectangle())
                }
                .accessibilityLabel("倍速").accessibilityValue("\(controller.rate.formatted()) 倍")
                quickButton("音轨与字幕", symbol: "captions.bubble") { openDrawer(.tracks) }
                if let next = queue?.next {
                    Menu {
                        Button(next.partContext == nil ? "下一集" : "下一段", systemImage: "forward.end.fill") { openQueueItem(next) }
                        Button("分段与章节", systemImage: "list.bullet") { openDrawer(.playback) }
                    } label: { quickIcon("分段与章节", symbol: "list.bullet") }
                } else if queue?.items.isEmpty == false || !chapters.isEmpty {
                    quickButton("分段与章节", symbol: "list.bullet") { openDrawer(.playback) }
                }
                if flatNative { PlayerAirPlayPicker().frame(width: 40, height: 44).accessibilityLabel("AirPlay") }
            }
        }
        .frame(maxWidth: 1_080)
        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { transportHeight = $0 }
    }

    private var gyroscopeControl: some View {
        let enabled = controller.vrSettings.motionEnabled
        return quickButton("陀螺仪", symbol: "gyroscope", active: enabled) {
            controller.vrSettings.motionEnabled.toggle()
        }
        .accessibilityValue(enabled ? "开启" : "关闭")
    }

    private var centerControls: some View {
        HStack(spacing: ArcLayout.isRegularWidth(horizontalSizeClass) ? 68 : 44) {
            jumpButton("后退 10 秒", symbol: "gobackward.10", delta: -10)
            ArcGlassCircleButton(title: controller.isPlaying ? "暂停" : "播放",
                                 symbol: controller.isPlaying ? "pause.fill" : "play.fill", size: 60) { togglePlayback() }
                .contentTransition(.symbolEffect(.replace))
            jumpButton("前进 10 秒", symbol: "goforward.10", delta: 10)
        }
        .foregroundStyle(.white)
    }

    private func jumpButton(_ title: String, symbol: String, delta: Double) -> some View {
        Button {
            skip(delta)
            setControls(true)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        } label: {
            Label(title, systemImage: symbol).labelStyle(.iconOnly)
                .font(.system(size: 19, weight: .semibold))
                .frame(width: 48, height: 48).contentShape(Rectangle())
        }.buttonStyle(PlayerJumpPressStyle())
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
        let enabled = controller.aiTranslation.enabled
        return Menu {
            Button(enabled ? "关闭 AI 翻译" : "开启 AI 翻译", systemImage: enabled ? "waveform.slash" : "waveform.badge.mic") {
                controller.setAITranslationEnabled(!enabled)
                controlsRevision += 1
            }
            if enabled {
                Button(controller.aiTranslation.bilingual ? "关闭双语字幕" : "开启双语字幕", systemImage: "text.bubble") {
                    controller.aiTranslation.setBilingual(!controller.aiTranslation.bilingual)
                    controlsRevision += 1
                }
            }
            Divider()
            Button("AI 翻译设置", systemImage: "slider.horizontal.3") { openDrawer(.tracks, section: .translation) }
        } label: {
            quickIcon("AI 翻译", symbol: "waveform.badge.mic", active: enabled)
                .overlay(alignment: .topTrailing) {
                    if controller.aiTranslation.status == .ready {
                        Circle().fill(ArcTheme.accent).frame(width: 5, height: 5)
                            .padding(8)
                            .accessibilityHidden(true)
                    }
                }
        }
        .accessibilityLabel("AI 翻译")
        .accessibilityValue(enabled ? controller.aiTranslation.status.title : "关闭")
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
            let regular = ArcLayout.isRegularWidth(horizontalSizeClass)
            let sidePanel = regular || verticalSizeClass == .compact || proxy.size.width > proxy.size.height
            let panelWidth: CGFloat = regular ? 360 : min(340, proxy.size.width * 0.50)
            let panelHeight: CGFloat = sidePanel ? max(0, proxy.size.height - 24) : min(480, proxy.size.height * 0.58)
            PlayerLiveDrawer(selection: $drawerTab, horizontal: sidePanel, bottomInset: proxy.safeAreaInsets.bottom, focusedSection: drawerSection,
                             onClose: closeDrawer) {
                pictureOptions
            } tracks: {
                trackOptions
            } playback: {
                timelineOptions
            }
            .frame(width: sidePanel ? panelWidth : proxy.size.width, height: panelHeight)
            .padding(sidePanel ? 12 : 0)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: sidePanel ? .trailing : .bottom)
        }
        .transition(.opacity)
    }

    @ViewBuilder private var pictureOptions: some View {
        @Bindable var controller = controller
        ArcDrawerGroup(title: "投影") {
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                ArcFilterPill(title: "自动识别", selected: controller.manualVRFormat == nil, compact: true) {
                    controller.useAutomaticVRFormat()
                }
                presetPill("VR180 SBS", projection: .vr180, action: controller.selectVR180SideBySide)
                presetPill("鱼眼 190°", projection: .fisheye190) { controller.selectFisheyeLens(.fisheye190) }
                presetPill("鱼眼 200°", projection: .fisheye200) { controller.selectFisheyeLens(.mkx200) }
                presetPill("鱼眼 220°", projection: .fisheye220) { controller.selectFisheyeLens(.fisheye220) }
                presetPill("RF52", projection: .fisheye190, distinguishProfile: true) { controller.selectFisheyeLens(.rf52) }
                presetPill("360°", projection: .vr360) { controller.selectProjection(.vr360) }
                presetPill("普通视频", projection: .flat) { controller.selectProjection(.flat) }
            }
            ArcLabeledPicker("投影与自动识别", selection: Binding(
                get: { controller.manualVRFormat?.projection },
                set: { projection in
                    if let projection { controller.selectProjection(projection) }
                    else { controller.useAutomaticVRFormat() }
                }
            )) {
                Text("自动识别").tag(nil as VRProjection?)
                ForEach(VRProjection.allCases) { Text($0.title).tag(Optional($0)) }
            }
        }
        ArcDrawerGroup(title: "观看姿态") {
            ArcLabeledPicker("立体布局", selection: Binding(get: { controller.vrSettings.stereo }, set: controller.selectStereo)) {
                ForEach(VRStereoLayout.allCases) { Text($0.title).tag($0) }
            }
            ArcLabeledPicker("显示方式", selection: $controller.vrSettings.display) {
                ForEach(VRDisplayMode.allCases) { Text($0.title).tag($0) }
            }
            if controller.vrSettings.projection != .flat {
                Toggle("陀螺仪", isOn: $controller.vrSettings.motionEnabled)
                Toggle("地平线锁定", isOn: $controller.vrSettings.horizonLock)
                ArcLabeledSlider("躺看仰角", value: $controller.vrSettings.tiltOffset, in: -45...45, step: 1) { "\(Int($0))°" }
                HStack(spacing: 6) {
                    tiltPreset("标准", offset: 0)
                    tiltPreset("半躺", offset: 20)
                    tiltPreset("仰卧", offset: 40)
                }
                Button("以当前姿势设为水平", systemImage: "level") {
                    controller.vrSettings.tiltOffset = 0
                    controller.resetView()
                }.frame(minHeight: 44)
            } else {
                ArcLabeledPicker("画面比例", selection: $controller.vrSettings.flatFill) {
                    ForEach(VRFlatFill.allCases) { Text($0.title).tag($0) }
                }
            }
        }
        if controller.vrSettings.projection.isFisheye { fisheyeOptions }
        if controller.vrSettings.projection != .flat {
            ArcDrawerGroup(title: "视野与灵敏度") {
                ArcLabeledSlider("视野", value: $controller.vrSettings.fieldOfView, in: 35...115, step: 1) { "\(Int($0))°" }
                ArcLabeledSlider("拖动灵敏度", value: $controller.vrSettings.sensitivity, in: 0.25...3)
                Button("重置视角", systemImage: "scope") { controller.resetView() }.frame(minHeight: 44)
            }
        }
        ArcDrawerGroup(title: "高级画面") {
            DisclosureGroup("翻转、布局与镜片") {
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
            }
        }
    }

    @ViewBuilder private var projectionPresetButtons: some View {
        Button("VR180 SBS", action: controller.selectVR180SideBySide)
        Button("鱼眼 190°") { controller.selectFisheyeLens(.fisheye190) }
        Button("鱼眼 200° (MKX200)") { controller.selectFisheyeLens(.mkx200) }
        Button("鱼眼 220°") { controller.selectFisheyeLens(.fisheye220) }
        Button("RF52") { controller.selectFisheyeLens(.rf52) }
        Button("360°") { controller.selectProjection(.vr360) }
        Button("普通视频") { controller.selectProjection(.flat) }
        Divider()
        Button("画面设置", systemImage: "slider.horizontal.3") { openDrawer(.picture) }
    }

    private func presetPill(_ title: String, projection: VRProjection, distinguishProfile: Bool = false,
                            action: @escaping () -> Void) -> some View {
        let rf52 = controller.vrSettings.fisheyeLens == .rf52 || controller.vrSettings.fisheyeLens == .rf52Raw
        let selected = controller.manualVRFormat != nil && controller.vrSettings.projection == projection && (projection != .fisheye190 || rf52 == distinguishProfile)
        return ArcFilterPill(title: title, selected: selected, compact: true, action: action)
    }

    private func tiltPreset(_ title: String, offset: Double) -> some View {
        Button { controller.vrSettings.tiltOffset = offset } label: {
            Text(title).font(.caption.weight(.semibold))
                .foregroundStyle(controller.vrSettings.tiltOffset == offset ? ArcTheme.accent : .white)
                .frame(maxWidth: .infinity).frame(height: 32)
                .background(controller.vrSettings.tiltOffset == offset ? ArcTheme.surfacePillSelected : ArcTheme.surfacePill,
                            in: Capsule())
                .frame(minHeight: 36).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    private var fisheyeOptions: some View {
        ArcDrawerGroup(title: "鱼眼镜头与校准") {
            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                    ForEach(VRFisheyeLensProfile.allCases) { profile in
                        ArcFilterPill(title: profile.title, selected: controller.vrSettings.fisheyeLens == profile, compact: true) {
                            controller.selectFisheyeLens(profile)
                        }
                    }
                }
            }
            .scrollIndicators(.hidden)
            ArcLabeledSlider("镜头视野", value: lensValue(\.fieldOfView), in: 140...250, step: 1) { "\(Int($0))°" }
            ArcLabeledSlider("像圆缩放", value: lensValue(\.circleScale), in: 0.5...1.5) { $0.formatted(.percent.precision(.fractionLength(0))) }
            ArcLabeledPicker("曲线模型", selection: lensValue(\.curve)) {
                ForEach(VRFisheyeCurve.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            if controller.vrSettings.fisheye.curve == .polynomial {
                ArcLabeledSlider("径向弯度", value: lensValue(\.radialWarp), in: -0.25...0.25)
            }
            DisclosureGroup("中心与双目对齐") {
                ArcLabeledSlider("中心 X", value: lensValue(\.offsetX), in: -0.25...0.25)
                ArcLabeledSlider("中心 Y", value: lensValue(\.offsetY), in: -0.25...0.25)
                ArcLabeledSlider("汇聚 ΔX", value: lensValue(\.eyeOffsetX), in: -0.15...0.15)
                ArcLabeledSlider("汇聚 ΔY", value: lensValue(\.eyeOffsetY), in: -0.15...0.15)
                ArcLabeledPicker("像圆比例", selection: lensValue(\.aspectMode)) {
                    ForEach(VRFisheyeAspectMode.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                Button("R5 原片一键校准") { controller.selectFisheyeLens(.rf52Raw) }.frame(minHeight: 44)
                Button("恢复镜头默认", action: controller.resetFisheyeCalibration).frame(minHeight: 44)
            }
        }
    }

    private func lensValue<Value>(_ keyPath: WritableKeyPath<VRFisheyeCalibration, Value>) -> Binding<Value> {
        Binding(get: { controller.vrSettings.fisheye[keyPath: keyPath] }, set: { value in
            var calibration = controller.vrSettings.fisheye
            calibration[keyPath: keyPath] = value
            controller.updateFisheyeCalibration(calibration)
        })
    }

    @ViewBuilder private var trackOptions: some View {
        @Bindable var controller = controller
        ArcDrawerGroup(title: "轨道选择") {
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
            if controller.supportsAudioAdjustments {
                Stepper("音频延迟 \(controller.audioDelay, specifier: "%.1f") 秒", value: $controller.audioDelay, in: -5...5, step: 0.1)
                    .monospacedDigit()
                Toggle("增强人声", isOn: $controller.speechEnhancement)
            }
            Button("导入本机字幕", systemImage: "doc.badge.plus") { showingSubtitlePicker = true }.frame(minHeight: 44)
        }
        ArcDrawerGroup(title: "AI 实时翻译") {
            AITranslationOptionsView(playback: controller.aiTranslation, setEnabled: controller.setAITranslationEnabled)
        }
        .id(PlayerDrawerSection.translation)
        ArcDrawerGroup(title: "字幕") {
            DisclosureGroup("字幕外观") {
                SubtitleOptionsView(preferences: Binding(get: { controller.subtitles.preferences }, set: { controller.subtitles.preferences = $0 }),
                                    headset: controller.vrSettings.display == .headset)
            }
        }
    }

    @ViewBuilder private var timelineOptions: some View {
        ArcDrawerGroup(title: "倍速") {
            HStack(spacing: 4) {
                ForEach([Float(0.5), 0.75, 1, 1.25, 1.5, 2], id: \.self) { rate in
                    Button { controller.setRate(rate) } label: {
                        Text("\(rate.formatted())×").monospacedDigit().font(.caption.weight(.semibold))
                            .minimumScaleFactor(0.75).lineLimit(1)
                            .frame(maxWidth: .infinity).frame(height: 30)
                            .background(controller.rate == rate ? ArcTheme.accent.opacity(0.22) : ArcTheme.surfacePill, in: Capsule())
                            .frame(minHeight: 44).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    .accessibilityAddTraits(controller.rate == rate ? [.isSelected] : [])
                }
            }
            Menu {
                Button("2.5×") { controller.setRate(2.5) }
                Button("3×") { controller.setRate(3) }
            } label: {
                Label(controller.rate > 2 ? "\(controller.rate.formatted())×" : "更多倍速", systemImage: "ellipsis")
                    .font(.caption).frame(minHeight: 44)
            }
        }
        if presentation.mediaSources.count > 1 {
            ArcDrawerGroup(title: "片源") {
                ArcLabeledPicker("片源版本", selection: Binding(get: { presentation.input.route.source.id }, set: switchVersion)) {
                    ForEach(presentation.mediaSources) { source in
                        Text(PlaybackLaunchCoordinator.versionTitle(source, for: presentation.item)).tag(source.id)
                    }
                }.disabled(switchingPresentation)
            }
        }
        if let queue, !queue.items.isEmpty {
            ArcDrawerGroup(title: "分段与剧集") {
                ForEach(queue.items) { entry in
                    Button { openQueueItem(entry) } label: {
                        HStack(spacing: 8) {
                            Capsule().fill(queue.current?.id == entry.id ? ArcTheme.accent : .clear)
                                .frame(width: 3, height: 36)
                                .accessibilityHidden(true)
                            MediaArtwork(model: model, account: account, item: entry.item, width: 240, ratio: 16 / 9,
                                         preferred: [.thumb, .backdrop, .primary]).frame(width: 72)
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
        }
        if !chapters.isEmpty {
            ArcDrawerGroup(title: "章节") {
                ForEach(Array(presentation.item.chapters.enumerated()), id: \.offset) { index, chapter in
                    Button { seek(to: Double(chapter.startPositionTicks) / 1e7) } label: {
                        HStack {
                            ChapterArtwork(model: model, account: account, itemID: presentation.item.id, index: index,
                                           tag: chapter.imageTag, pointWidth: 72)
                            Text(chapter.name ?? "第 \(index + 1) 章")
                            Spacer()
                            Text(arcTime(Double(chapter.startPositionTicks) / 1e7)).font(ArcTheme.timecode)
                        }.frame(minHeight: 44).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
            }
        }
    }

    private func openDrawer(_ tab: PlayerDrawerTab, section: PlayerDrawerSection? = nil) {
        drawerTab = tab
        drawerSection = section
        withAnimation(ArcTheme.drawerAnimation) { options = true }
    }

    private func closeDrawer() {
        withAnimation(ArcTheme.drawerAnimation) { options = false }
        drawerSection = nil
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
            publishNowPlaying(at: position)
        }
    }

    private func retry(from position: Double) {
        onRetry(presentation, position, controller.currentTrackSelection())
        dismiss()
    }

    private static let subtitleTypes: [UTType] = {
        var types: [UTType] = [.plainText, .text, .data]
        for ext in ["srt", "ass", "ssa", "vtt"] {
            if let textType = UTType(filenameExtension: ext, conformingTo: .plainText) { types.append(textType) }
            if let plainType = UTType(filenameExtension: ext) { types.append(plainType) }
        }
        if let supType = UTType(filenameExtension: "sup", conformingTo: .data) { types.append(supType) }
        if let supPlain = UTType(filenameExtension: "sup") { types.append(supPlain) }
        return Array(Set(types))
    }()

    private func gestures(size: CGSize) -> some View {
        PlayerGestureOverlay(isVR: controller.vrSettings.projection != .flat, locked: screenLocked || options,
                             seekStep: Double(doubleTapSeconds), volume: controller.volume,
                             doubleTapEnabled: doubleTapEnabled, actions: .init(tap: {
            keyboardControls = !voiceOver
            if options { closeDrawer() }
            else if screenLocked { showUnlock = true }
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
                let rate = max(speed, previousRate ?? speed)
                controller.setRate(rate)
                if temporaryRate != rate { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
                temporaryRate = rate
            } else if let previousRate {
                controller.setRate(previousRate)
                self.previousRate = nil
                temporaryRate = nil
            }
        }, scrub: { fraction in
            guard controller.canSeek else { return }
            let start = draggedPosition ?? controller.sliderPosition
            let duration = controller.duration
            let span = duration > 0 ? min(duration, 300) : 300
            let target = max(0, start + fraction * span)
            draggedPosition = duration > 0 ? min(duration, target) : target
            if !controls { setControls(true) }
        }, scrubCommit: { committed in
            if committed, let draggedPosition { seek(to: draggedPosition) }
            draggedPosition = nil
            previewFraction = nil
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
                inheritedFormatKey: inheritSettings ? old.formatKey : nil,
                inheritedTracks: (old.input.route.source, controller.currentTrackSelection()), displayTitle: title,
                queueItems: queue?.items ?? old.queueItems, partContext: context, knownSources: sources
            )
            guard !Task.isCancelled, model.isCurrent(account), presentation.id == old.id else { return false }
            VRPreferences.save(controller.vrSettings, for: old.formatKey)
            preserveViewport = inheritSettings
            currentPresentation = next
            queue?.cancelAutoAdvance()
            if next.queueItems.contains(where: { $0.id == next.item.id }) {
                if let queue { queue.replaceItems(next.queueItems, keepingCurrentItemID: next.item.id) }
                else { queue = PlaybackQueue(items: next.queueItems, startingAt: next.item.id) }
            } else { queue = nil }
            showPanoramaSuggestion = false
            draggedPosition = nil
            previewFraction = nil
            preview = nil
            previewSheet = nil
            skippedSegments = []
            activeSegment = nil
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
                    }.frame(minHeight: 36)
                }
                ArcGlassCircleButton(title: "关闭提示", symbol: "xmark", size: 28, hitSize: 36, action: dismissQueueIssue)
            }
            .padding(.leading, 14).padding(.trailing, 4)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay { Capsule().strokeBorder(ArcTheme.strokeGlass, lineWidth: 0.5).allowsHitTesting(false) }
        }
        .padding(.bottom, showsControls ? max(24, transportHeight + 18) : 24)
        .environment(\.colorScheme, .dark)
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

    private func publishNowPlaying(at position: Double? = nil) {
        remoteBridge.publish(title: presentation.title, subtitle: queue?.current?.subtitle,
                             duration: controller.duration, position: position ?? controller.position, rate: controller.isPlaying ? controller.rate : 0)
    }

    private func refreshActiveSegment(at position: Double) {
        let ticks = PlaybackAttempt.ticks(position)
        let segment = segments.first { segment in
            guard !skippedSegments.contains(segment.id), ["intro", "outro"].contains(segment.kind.lowercased()) else { return false }
            return segment.startTicks <= ticks && ticks < segment.endTicks
        }
        if segment?.id != activeSegment?.id { activeSegment = segment }
        if autoSkipSegments, let segment { skipSegment(segment) }
    }

    private func loadSegments() async {
        let itemID = presentation.item.id
        segments = []
        activeSegment = nil
        do {
            let available = try await model.client.mediaSegments(for: account, itemID: itemID)
            if !Task.isCancelled, presentation.item.id == itemID {
                segments = available
                refreshActiveSegment(at: controller.position)
            }
        } catch { model.handle(error, account: account) }
    }

    private func skipSegment(_ segment: MediaSegment) {
        guard controller.canSeek else { return }
        skippedSegments.insert(segment.id)
        activeSegment = nil
        seek(to: Double(segment.endTicks) / 1e7)
    }

    private struct PreviewRequest: Hashable {
        let key: PreviewTileRequest
        let info: TrickplayInfo
        let cell: Int
    }

    private struct PreviewTileRequest: Hashable {
        let item: String
        let source: String
        let width: Int
        let index: Int
    }

    private var previewRequest: PreviewRequest? {
        let source = presentation.input.route.source.id
        guard let position = draggedPosition, position.isFinite,
              let info = presentation.item.trickplay[source]?.values.filter({ (1...1920).contains($0.width) })
                .min(by: { abs($0.width - 320) < abs($1.width - 320) }), (1...1080).contains(info.height),
              (1...48).contains(info.tileWidth), (1...48).contains(info.tileHeight), info.interval > 0, info.thumbnailCount > 0 else { return nil }
        let sample = Int(min(Double(info.thumbnailCount - 1), max(0, position * 1000 / Double(info.interval))))
        let perTile = info.tileWidth * info.tileHeight
        let key = PreviewTileRequest(item: presentation.item.id, source: source, width: info.width, index: sample / perTile)
        return PreviewRequest(key: key, info: info, cell: sample % perTile)
    }

    private func loadPreviewSheet(_ key: PreviewTileRequest?) async {
        guard !Task.isCancelled, let key, key == previewRequest?.key, previewSheet?.key != key else { return }
        do {
            let data = try await model.client.trickplayTile(for: account, itemID: key.item, width: key.width,
                                                           index: key.index, mediaSourceID: key.source)
            guard !Task.isCancelled, let bitmap = await trickplayDecoder.decode(data),
                  !Task.isCancelled, previewRequest?.key == key else { return }
            previewSheet = (key, bitmap)
            await cropPreview(previewRequest)
        } catch is CancellationError { return }
        catch {
            if !Task.isCancelled, previewRequest?.key == key { preview = nil }
        }
    }

    private func cropPreview(_ request: PreviewRequest?) async {
        guard !Task.isCancelled, request == previewRequest else { return }
        guard let request, let sheet = previewSheet, sheet.key == request.key else { preview = nil; return }
        let row = request.cell / request.info.tileWidth
        let column = request.cell % request.info.tileWidth
        let rect = CGRect(x: CGFloat(column * request.info.width), y: CGFloat(row * request.info.height),
                          width: CGFloat(request.info.width), height: CGFloat(request.info.height))
        let cropped = await trickplayDecoder.crop(sheet.bitmap, to: rect)
        guard !Task.isCancelled, request == previewRequest else { return }
        preview = cropped.map { UIImage(cgImage: $0.image) }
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

private struct PlayerStatsHost: View {
    let controller: PlaybackController

    var body: some View {
        PlayerStatsOverlay(lines: controller.playbackStats)
    }
}

private struct PlayerSubtitleHost: View {
    let controller: PlaybackController
    let controlsVisible: Bool
    let controlsHeight: CGFloat

    var body: some View {
        VRSubtitleOverlay(
            text: controller.displayedSubtitleText,
            preferences: controller.subtitles.preferences,
            settings: controller.vrSettings,
            controlsVisible: controlsVisible,
            controlsHeight: controlsHeight,
            italic: controller.displayedSubtitleIsItalic
        )
        .allowsHitTesting(false)
    }
}

private struct PlayerPositionObserver: View {
    let controller: PlaybackController
    let update: (Double) -> Void

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onChange(of: PlaybackAttempt.ticks(controller.position) / 10_000_000) { _, _ in
                update(controller.position)
            }
            .allowsHitTesting(false).accessibilityHidden(true)
    }
}

private struct PlayerProgressControls: View {
    let controller: PlaybackController
    let chapters: [Double]
    @Binding var remainingTime: Bool
    let draggedPosition: Double?
    let fingerFraction: CGFloat?
    let preview: UIImage?
    let onChange: (Double, CGFloat) -> Void
    let onCommit: (Double) -> Void
    let onCancel: () -> Void
    let onAdjust: (Double) -> Void
    let onToggleTime: () -> Void

    var body: some View {
        let duration = controller.duration
        let position = draggedPosition ?? controller.sliderPosition
        HStack(spacing: 10) {
            Text(arcTime(position))
                .contentTransition(.numericText())
                .frame(minWidth: 48, alignment: .leading)
            ArcScrubber(position: position, duration: duration, buffered: controller.bufferedPosition,
                        chapters: chapters, editing: draggedPosition != nil, enabled: controller.canSeek,
                        onChange: onChange, onCommit: onCommit, onCancel: onCancel, onAdjust: onAdjust)
                .overlay(alignment: .top) {
                    if let draggedPosition {
                        GeometryReader { proxy in
                            let elapsedFraction = duration > 0 ? CGFloat(draggedPosition / duration) : 0.5
                            let target = proxy.size.width * (fingerFraction ?? elapsedFraction)
                            let cardWidth: CGFloat = preview == nil ? 74 : 160
                            let leadingBound = cardWidth / 2 - 48
                            let trailingBound = proxy.size.width - leadingBound
                            previewCard(at: draggedPosition, width: cardWidth)
                                .position(x: max(leadingBound, min(trailingBound, target)),
                                          y: preview == nil ? -18 : -49)
                        }.allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
            if duration > 0 {
                let durationText = remainingTime ? "−" + arcTime(duration - position) : arcTime(duration)
                Button {
                    remainingTime.toggle()
                    onToggleTime()
                } label: {
                    Text(durationText)
                        .contentTransition(.numericText())
                        .frame(minWidth: 48, minHeight: 44, alignment: .trailing)
                }.buttonStyle(.plain)
                    .accessibilityLabel(remainingTime ? "剩余时间" : "总时长")
                    .accessibilityValue(durationText)
            } else {
                Text("--:--").frame(minWidth: 48, minHeight: 44, alignment: .trailing)
                    .accessibilityLabel("总时长未知")
            }
        }
        .font(ArcTheme.timecode).monospacedDigit().foregroundStyle(.white)
    }

    private func previewCard(at time: Double, width: CGFloat) -> some View {
        ZStack(alignment: preview == nil ? .center : .bottomTrailing) {
            if let preview {
                Image(uiImage: preview).resizable().scaledToFill().frame(width: width, height: 90)
            }
            Text(arcTime(time)).font(ArcTheme.timecode)
                .padding(.horizontal, 5).padding(.vertical, 3)
                .background(.black.opacity(0.66), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                .padding(preview == nil ? 0 : 5)
        }
        .frame(width: width, height: preview == nil ? 28 : 90)
        .background(.regularMaterial)
        .clipShape(.rect(cornerRadius: ArcRadius.sm))
        .overlay { RoundedRectangle(cornerRadius: ArcRadius.sm, style: .continuous).strokeBorder(ArcTheme.glassSpecularBorder, lineWidth: 0.5) }
        .shadow(color: .black.opacity(0.32), radius: 10, x: 0, y: 4)
    }
}

private struct PlayerJumpPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.background(.white.opacity(configuration.isPressed ? 0.16 : 0), in: Circle())
    }
}

private struct TrickplayBitmap: @unchecked Sendable {
    let image: CGImage
}

private actor TrickplayDecoder {
    func decode(_ data: Data) -> TrickplayBitmap? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) else {
            return nil
        }
        return TrickplayBitmap(image: image)
    }

    func crop(_ bitmap: TrickplayBitmap, to rect: CGRect) -> TrickplayBitmap? {
        bitmap.image.cropping(to: rect).map(TrickplayBitmap.init)
    }
}
