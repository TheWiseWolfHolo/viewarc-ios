import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import UIKit
import ViewArcCore
import ViewArcPlaybackCore

@MainActor
struct PlayerScreen: View {
    let model: AppModel
    /// 本机文件没有服务器账号：不拉章节分段与缩略预览，也没有连播和兼容转码。
    let account: JellyfinAccount?
    let initialPresentation: PlayerPresentation
    let queueItems: [PlaybackQueueItem]
    var detail: MediaItem? = nil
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
    @State private var detectedProjectionTitle: String?
    @State private var translationConfiguration: PlayerTranslationConfiguration?
    @State private var showingDiagnostics = false
    @State private var reading = false
    @State private var showingStats = false
    @State private var screenLocked = false
    @State private var showUnlock = false
    @State private var remainingTime = false
    @State private var showBuffering = false
    @State private var draggedPosition: Double?
    @State private var fineScrubbing = false
    @State private var currentPresentation: PlayerPresentation?
    @State private var queue: PlaybackQueue?
    @State private var queueIssue: String?
    @State private var queueRetry: QueueAction?
    @State private var switchingPresentation = false
    @State private var transitionTask: Task<Bool, Never>?
    @State private var autoAdvanceCancelled = false
    @State private var preserveViewport = false
    @State private var holdingView = false
    @State private var preservePlayIntent = false
    @State private var preparingAutomatic = false
    @State private var pendingSkip: (id: UUID, segment: MediaSegment)?
    @State private var attemptedSkip: String?
    @State private var undoSeek: ReturnPoint?
    @State private var pendingReturn: (id: UUID, origin: Double)?
    @State private var pendingMark: ViewingMark?
    @State private var ownsIdleTimer = false
    @State private var originalBrightness: CGFloat?
    @State private var adjustedBrightness: CGFloat?
    @State private var versionChoice: MediaSourceInfo?

    private struct ReturnPoint: Identifiable {
        let id = UUID()
        let position: Double
    }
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
    @AppStorage("playback.doubleTapSeconds") private var seekStep = 10
    @AppStorage("playback.backgroundAudio") private var backgroundAudio = false
    @FocusState private var keyboardControls: Bool

    private var presentation: PlayerPresentation {
        var active = currentPresentation ?? initialPresentation
        if let detail, detail.id == active.item.id { active.item = detail }
        return active
    }
    private var isVR: Bool { controller.vrSettings.projection != .flat }
    private var automaticProjectionTitle: String? {
        guard controller.manualVRFormat == nil, controller.status != .idle else { return nil }
        return VRVideoFormat(settings: controller.vrSettings).title
    }
    private var projectionOptions: PlayerProjectionOptions {
        let title = automaticProjectionTitle ?? detectedProjectionTitle ?? VRVideoFormat(settings: presentation.input.settings).title
        return PlayerProjectionOptions(controller: controller, detectedTitle: title)
    }
    private var flatNative: Bool {
        !controller.isExternalPlayback && !controller.hasDirectMetalPlayback && !controller.vrSettings.requiresProjection
    }
    private var showsControls: Bool { !reading && !options && !screenLocked && (controls || controller.status == .failed || voiceOver) }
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
            PlayerPicture(controller: controller, pictureInPicture: pictureInPicture, flatNative: flatNative,
                          showsControls: showsControls, transportHeight: transportHeight)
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
                if [.ready, .buffering, .ended].contains(controller.status) {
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
            if let adjustment, !screenLocked, !options { adjustmentOverlay(adjustment) }
            if let jumpFeedback, !screenLocked, !options {
                HStack {
                    if jumpFeedback > 0 { Spacer() }
                    Label("\(jumpFeedback > 0 ? "+" : "")\(jumpFeedback)s", systemImage: jumpFeedback > 0 ? "forward.fill" : "backward.fill")
                        .font(.headline.monospacedDigit()).contentTransition(.numericText(value: Double(jumpFeedback)))
                        .padding(.horizontal, 20).padding(.vertical, 12)
                        .arcGlass(in: Capsule())
                        .animation(ArcTheme.hudAnimation, value: jumpFeedback)
                    if jumpFeedback < 0 { Spacer() }
                }.padding(44).allowsHitTesting(false)
            }
            if !options, !reading, draggedPosition == nil { cornerActions }
            liveDrawer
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
        .modifier(PlayerKeyboard(focus: $keyboardControls, enabled: !voiceOver, handle: handleKey))
    }

    private func handleKey(_ press: KeyPress) -> KeyPress.Result {
        switch press.key {
        case .space:
            guard !options, !reading, !voiceOver, !screenLocked else { return .ignored }
            togglePlayback()
            return .handled
        case .escape:
            guard !screenLocked else { return .ignored }
            if reading { reading = false; return .handled }
            if options { closeDrawer(); return .handled }
            dismiss()
            return .handled
        case .leftArrow, .rightArrow, .upArrow, .downArrow:
            return handleArrow(press.key, fast: press.modifiers.contains(.shift), rotate: press.modifiers.contains(.option))
        default:
            return handleShortcut(press.key)
        }
    }

    // 首次全屏布局时，不能把所有事件都逐层挂在画面上。并列的观察视图各自构建，
    // 切换横竖屏、显示对白或隐藏控件时，播放任务仍属于同一个会话。
    private var sessionEvents: some View {
        PlayerWindowReader { scene in if let scene { windowScene = scene } }
            .task(id: presentation.id) { await openCurrentPresentation() }
            .onChange(of: scenePhase, initial: true) { _, phase in
                controller.setScenePhase(phase)
                if phase != .active {
                    holdingView = false
                    clearScrubbing()
                    cancelAutomaticTransition()
                    restoreBrightness()
                } else { scheduleAutoAdvance() }
            }
            .onChange(of: flatNative, initial: true) { _, flat in
                controller.player.allowsExternalPlayback = flat && account != nil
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
            .onChange(of: controller.isPlaying && scenePhase == .active && !controller.isPictureInPictureActive, initial: true) {
                _, playing in keepScreenAwake(playing)
            }
    }

    private var timelineEvents: some View {
        PlayerPositionObserver(controller: controller, update: refreshActiveSegment(at:))
            .onChange(of: controller.advancingRate) { _, rate in
                publishNowPlaying()
                if rate > 0 { refreshActiveSegment(at: controller.position) }
            }
            .onChange(of: controller.seekIssue) { _, error in
                if error != nil { pendingSkip = nil; pendingReturn = nil }
            }
            .onChange(of: controller.completedSeek) { _, id in
                guard let id else { return }
                if let skip = pendingSkip, skip.id == id {
                    if PlaybackAttempt.ticks(controller.position) >= skip.segment.endTicks {
                        skippedSegments.insert(skip.segment.id)
                        activeSegment = nil
                    }
                    pendingSkip = nil
                }
                if let back = pendingReturn, back.id == id {
                    if abs(controller.position - back.origin) > 1 { undoSeek = ReturnPoint(position: back.origin) }
                    pendingReturn = nil
                }
                publishNowPlaying()
            }
            .onChange(of: controller.duration) { _, _ in publishNowPlaying() }
            .onChange(of: controller.canSeek) { _, canSeek in
                configureRemoteControls()
                if canSeek { refreshActiveSegment(at: controller.position) }
                else { clearScrubbing() }
            }
            .onChange(of: canRestoreMark) { _, ready in if ready { finishRecall() } }
    }

    private var queueEvents: some View {
        Color.clear
            .onChange(of: queueItems) { _, items in upgradeQueue(with: items) }
            .onChange(of: seekStep) { _, _ in configureRemoteControls() }
            .onChange(of: options) { _, open in
                if open { holdingView = false; cancelAutomaticTransition() }
                else { scheduleAutoAdvance() }
            }
            .onChange(of: controller.status) { _, value in
                if value == .failed { reading = false; pendingMark = nil }
                if value != .ended { queue?.cancelAutoAdvance() }
                scheduleAutoAdvance()
            }
            .task(id: presentation.id) { await loadSegments() }
            .task(id: previewRequest?.key) { await loadPreviewSheet(previewRequest?.key) }
            .task(id: previewRequest) { await cropPreview(previewRequest) }
    }

    private var subtitleEvents: some View {
        DialogueObserver(controller: controller)
            .onChange(of: controller.subtitles.preferences) { _, _ in controller.refreshSubtitleAppearance() }
            .onChange(of: subtitleLayout, initial: true) { _, layout in
                controller.setSubtitleLayout(height: Double(layout.height), bottomInset: Double(layout.obstruction))
            }
            .task(id: controller.subtitles.preferences.encoding) { await controller.reloadSubtitleEncoding() }
    }

    private var controlEvents: some View {
        Color.clear
            .onChange(of: reading) { _, value in
                keyboardControls = !value && !voiceOver
                if value { holdingView = false; cancelAutomaticTransition(); clearScrubbing() }
                else { setControls(true); scheduleAutoAdvance() }
            }
            .onChange(of: holdingView) { _, value in
                VRStateController.shared.holdView(value)
                controlsRevision += 1
            }
            .onChange(of: voiceOver) { _, enabled in keyboardControls = !enabled && !reading }
            .task(id: ControlsTimer(revision: controlsRevision, playing: controller.isPlaying)) { await hideControlsIfPlaying() }
            .task(id: showUnlock) { await hideUnlock() }
    }

    private var noticeTimers: some View {
        Color.clear
            .task(id: adjustmentRevision) { await hideAdjustment() }
            .task(id: jumpFeedback) { await hideJumpFeedback() }
            .task(id: undoSeek?.id) {
                guard let point = undoSeek, !voiceOver else { return }
                do { try await Task.sleep(for: .seconds(7)) } catch { return }
                if undoSeek?.id == point.id { undoSeek = nil }
            }
            .task(id: controller.status == .ready ? presentation.id : nil) { await suggestPanorama() }
            .task(id: controller.status) { await updateBufferingOverlay() }
            .task(id: queueIssue) { await hideQueueIssue() }
    }

    private var projectionEvents: some View {
        Color.clear
            .task { if account != nil { translationConfiguration = await PlayerTranslationConfiguration.load() } }
            .onChange(of: automaticProjectionTitle, initial: true) { _, title in
                if let title { detectedProjectionTitle = title }
            }
            .onChange(of: controller.manualVRFormat) { _, format in
                VRVideoFormatPreferences.save(format, for: presentation.formatKey)
                controlsRevision += 1
            }
            .task(id: controller.vrSettings) { await saveViewSettings() }
    }

    private var canRestoreMark: Bool {
        controller.status != .ended && controller.canSeek && !controller.isAwaitingSeek
    }

    private func recall(_ mark: ViewingMark) {
        pendingMark = mark
        if controller.status == .ended {
            autoAdvanceCancelled = true
            replay(from: mark.seconds)
        } else { finishRecall() }
    }

    private func finishRecall() {
        guard canRestoreMark, let mark = pendingMark else { return }
        controller.restoreView(mark)
        guard canRestoreMark else { return }
        pendingMark = nil
        if abs(controller.position - mark.seconds) > 0.05 { seek(to: mark.seconds, precise: true) }
    }

    private var readingPanel: some View {
        DialoguePanel(controller: controller, presentation: presentation,
                      seek: { seek(to: $0, precise: true) },
                      recall: recall, toggle: togglePlayback, close: { reading = false })
            .id(presentation.id)
    }

    private var playerAndDialogue: some View {
        GeometryReader { size in
            let beside = size.size.width >= 820 || (size.size.width > size.size.height && size.size.width >= 600)
            let layout = beside ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
            layout {
                stage.frame(maxWidth: .infinity, maxHeight: .infinity)
                if reading {
                    readingPanel
                        .frame(width: beside ? min(440, max(300, size.size.width * 0.4)) : nil,
                               height: beside ? nil : min(520, size.size.height * 0.60))
                }
            }
        }
    }

    var body: some View {
        playerAndDialogue
            .statusBarHidden((!controls || screenLocked) && !voiceOver)
            .preferredColorScheme(.dark)
            .persistentSystemOverlays(showsControls || options ? .automatic : .hidden)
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
            .confirmationDialog("这个版本的时长不同或未知", isPresented: Binding(
                get: { versionChoice != nil }, set: { if !$0 { versionChoice = nil } }
            ), titleVisibility: .visible, presenting: versionChoice) { source in
                Button("从当前时间继续") { requestTransition(.version(source.id, fromStart: false)) }
                Button("从头播放") { requestTransition(.version(source.id, fromStart: true)) }
                Button("保留原版本", role: .cancel) {}
            } message: { _ in Text("不同剪辑的同一时间可能是不同场景。") }
            .alert("当前窗口无法旋转", isPresented: $showOrientationIssue) {
                Button("好", role: .cancel) {}
            }
            .background {
                ZStack {
                    sessionEvents
                    timelineEvents
                    queueEvents
                    subtitleEvents
                    controlEvents
                    noticeTimers
                    projectionEvents
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
    }

    private func openCurrentPresentation() async {
        keyboardControls = !voiceOver && !reading
        if queue == nil { upgradeQueue(with: presentation.queueItems.isEmpty ? queueItems : presentation.queueItems) }
        autoAdvanceCancelled = false
        controller.backgroundAudioEnabled = backgroundAudio
        pictureInPicture.onActiveChanged = { [weak controller] in controller?.isPictureInPictureActive = $0 }
        let issue = $queueIssue
        let retry = $queueRetry
        pictureInPicture.onFailure = {
            retry.wrappedValue = nil
            issue.wrappedValue = "系统未能启动画中画，影片仍在当前窗口播放。"
        }
        let possible = $pictureInPicturePossible
        pictureInPicture.onPossibleChanged = { possible.wrappedValue = $0 }
        pictureInPicturePossible = pictureInPicture.isPossible
        configureRemoteControls()
        undoSeek = nil
        pendingReturn = nil
        pendingSkip = nil
        attemptedSkip = nil
        await controller.open(presentation.input, preserveViewport: preserveViewport, preservingIntent: preservePlayIntent)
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

    private func restoreBrightness() {
        defer { originalBrightness = nil; adjustedBrightness = nil }
        if let screen = windowScene?.screen, let originalBrightness, let adjustedBrightness,
           abs(screen.brightness - adjustedBrightness) < 0.005 { screen.brightness = originalBrightness }
    }

    private func keepScreenAwake(_ active: Bool) {
        if active && !UIApplication.shared.isIdleTimerDisabled {
            UIApplication.shared.isIdleTimerDisabled = true
            ownsIdleTimer = true
        } else if !active && ownsIdleTimer {
            UIApplication.shared.isIdleTimerDisabled = false
            ownsIdleTimer = false
        }
    }

    private func closePlayback() {
        keepScreenAwake(false)
        restoreBrightness()
        VRStateController.shared.holdView(false)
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
                    .arcGlass(in: Capsule())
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
                            .frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.trailing, 4)
                    .accessibilityLabel("关闭投影建议")
                }
                .arcGlass(in: Capsule(), interactive: true)
            } else if controller.suggestsFisheyeCalibration, showsControls {
                Button { openDrawer(.picture) } label: {
                    Label("疑似鱼眼片源 · 选择镜头预设", systemImage: "viewfinder")
                        .font(.caption.weight(.semibold)).foregroundStyle(.white)
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .arcGlass(in: Capsule(), interactive: true)
                }
                .buttonStyle(.plain)
            } else if let notice = controller.trackSelectionNotice, controller.status != .failed, showsControls {
                Text(notice).font(.footnote).foregroundStyle(.white)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .arcGlass(in: Capsule())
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
            ArcGlassGroup(spacing: 0) {
                HStack(spacing: 0) {
                    if flatNative && (pictureInPicturePossible || controller.isPictureInPictureActive) {
                        let active = controller.isPictureInPictureActive
                        Button {
                            pictureInPicture.toggle()
                        } label: {
                            headerIcon(active ? "退出画中画" : "画中画", symbol: active ? "pip.exit" : "pip.enter")
                        }
                        .buttonStyle(ArcSpringPressStyle())
                    }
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
                        Button("对白与书签", systemImage: "text.quote") { reading = true }
                        Button(showingStats ? "隐藏实时统计" : "显示实时统计", systemImage: "waveform.path.ecg") { showingStats.toggle() }
                        Button("播放诊断", systemImage: "doc.text.magnifyingglass") { showingDiagnostics = true }
                        if account != nil, presentation.input.route.mode != .transcode {
                            Button("兼容播放选项", systemImage: "slider.horizontal.3") {
                                onCompatibility(presentation, controller.position, controller.currentTrackSelection())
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
            Picker("屏幕方向", selection: Binding(get: { screenOrientation }, set: { selectScreenOrientation($0) })) {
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
            PlayerProgressControls(
                controller: controller, chapters: presentation.item.chapters, seekStep: seekStep, remainingTime: $remainingTime,
                draggedPosition: draggedPosition, fingerFraction: previewFraction, preview: preview, fineScrubbing: fineScrubbing,
                onChange: { position, finger in
                    draggedPosition = position
                    previewFraction = finger
                }, onCommit: { target, precise in
                    seek(to: target, precise: precise)
                    clearScrubbing()
                    setControls(true)
                }, onCancel: {
                    clearScrubbing()
                    controlsRevision += 1
                }, onAdjust: { delta in
                    skip(delta)
                    controlsRevision += 1
                }, onFineChange: { fineScrubbing = $0 }, onToggleTime: {
                    controlsRevision += 1
                }
            )
            ViewThatFits(in: .horizontal) {
                transportActions(compact: false)
                transportActions(compact: true)
            }
        }
        .frame(maxWidth: 1_080)
        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { transportHeight = $0 }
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
                    if account != nil { translationQuickControl }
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

    private var centerControls: some View {
        let queued = (queue?.items.count ?? 0) > 1
        return ViewThatFits(in: .horizontal) {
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
            setControls(true)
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
            setControls(true)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        } label: {
            Label(title, systemImage: symbol).labelStyle(.iconOnly)
                .font(.system(size: 19, weight: .semibold))
                .frame(width: 48, height: 48).contentShape(Rectangle())
        }.buttonStyle(PlayerJumpPressStyle())
        .disabled(!controller.canSeek)
        .opacity(controller.canSeek ? 1 : 0.4)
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
            .disabled(!enabled && (account == nil || translationConfiguration?.canEnable != true))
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

    private func setTranslationEnabled(_ enabled: Bool) {
        guard !enabled || (account != nil && translationConfiguration?.canEnable == true) else { return }
        controller.setAITranslationEnabled(enabled)
        controlsRevision += 1
    }

    private var cornerActions: some View {
        VStack(alignment: .trailing, spacing: 8) {
            if let point = undoSeek, !screenLocked, !options, !reading, controller.canSeek, queue?.secondsRemaining == nil {
                Button {
                    undoSeek = nil
                    seek(to: point.position, precise: true, allowReturn: false)
                } label: {
                    Label("回到 \(arcTime(point.position))", systemImage: "arrow.uturn.backward")
                        .font(.subheadline.weight(.semibold)).padding(.horizontal, 14).frame(minHeight: 44)
                        .arcGlass(in: Capsule(), interactive: true)
                }.buttonStyle(.plain)
            }
            if let segment = activeSegment, !screenLocked, controller.canSeek, !controller.isAwaitingSeek,
               !autoSkipSegments || attemptedSkip == segment.id {
                Button(segment.kind.lowercased() == "intro" ? "跳过片头" : "跳过片尾") {
                    skipSegment(segment)
                }
                .buttonStyle(ArcPrimaryButtonStyle(width: 104, height: 44, onDarkMedia: true))
            }
            if let seconds = queue?.secondsRemaining, let next = queue?.next {
                nextUpCard(next, seconds: seconds)
            }
        }
        .padding(.trailing, 18)
        .padding(.bottom, showsControls ? max(24, transportHeight + 18) : 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
    }

    private func nextUpCard(_ next: PlaybackQueueItem, seconds: Int) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                if let account {
                    MediaArtwork(model: model, account: account, item: next.item, width: 240, ratio: 16 / 9,
                                 preferred: [.thumb, .backdrop, .primary])
                        .frame(width: 72)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text("即将播放 · \(seconds) 秒")
                        .font(.caption.monospacedDigit()).foregroundStyle(.white.opacity(0.8))
                        .contentTransition(.numericText())
                    Text(next.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                    if let subtitle = next.subtitle {
                        Text(subtitle).font(.caption2).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
            HStack(spacing: 10) {
                Spacer(minLength: 0)
                Button {
                    autoAdvanceCancelled = true
                    queue?.cancelAutoAdvance()
                } label: {
                    Text("取消").frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Button("立即播放") { openQueueItem(next) }
                    .buttonStyle(ArcPrimaryButtonStyle(width: 92, height: 44, onDarkMedia: true))
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .frame(maxWidth: 252)
        .foregroundStyle(.white)
        .arcGlass(in: RoundedRectangle(cornerRadius: ArcRadius.lg), interactive: true)
    }

    private var playerError: some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.circle").font(.title)
            Text("播放失败").font(.headline)
            if let error = controller.errorMessage {
                Text(error).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            Button("重试此片源") { retry(from: controller.position) }.buttonStyle(ArcPrimaryButtonStyle(width: 160, height: 44, onDarkMedia: true))
            ShareLink(item: diagnosticText) { Label("分享诊断", systemImage: "square.and.arrow.up") }
            if account != nil, presentation.input.route.mode != .transcode {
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
            let alignment: Alignment = sidePanel ? .trailing : .bottom
            ZStack(alignment: alignment) {
                if options, !screenLocked {
                    Rectangle()
                        .fill(sidePanel ? Color.clear : Color.black.opacity(0.12))
                        .ignoresSafeArea().contentShape(Rectangle())
                        .onTapGesture(perform: closeDrawer)
                        .accessibilityHidden(true)
                        .transition(.opacity)
                    PlayerLiveDrawer(selection: $drawerTab, horizontal: sidePanel, bottomInset: proxy.safeAreaInsets.bottom,
                                     onClose: closeDrawer) {
                        if panelHeight > 240 {
                            SubtitleOptionsView(preferences: .constant(controller.subtitles.preferences),
                                                compactDrawer: true, sample: controller.displayedSubtitleText)
                                .preview.frame(height: 64).accessibilityHidden(true)
                        }
                    } picture: {
                        PlayerPictureOptions(projection: projectionOptions)
                    } subtitles: {
                        PlayerSubtitleOptions(controller: controller, importSubtitle: { showingSubtitlePicker = true })
                    } translation: {
                        Button("打开对白与书签", systemImage: "text.quote") {
                            reading = true
                            closeDrawer()
                        }.frame(minHeight: 44)
                        if account == nil {
                            Text("本机影片可翻译文字外挂字幕，暂不支持音频同传。").font(.footnote)
                        } else {
                            AITranslationOptionsView(playback: controller.aiTranslation, configuration: translationConfiguration,
                                                     setEnabled: setTranslationEnabled)
                                .padding(.vertical, 4)
                        }
                    } playback: {
                        PlayerPlaybackOptions(
                            controller: controller, presentation: presentation, model: model, account: account,
                            queue: queue, switchingPresentation: switchingPresentation, allowsAirPlay: flatNative && account != nil,
                            showingStats: $showingStats, switchVersion: switchVersion,
                            openQueueItem: { openQueueItem($0) }, seek: { seek(to: $0, precise: true) },
                            showDiagnostics: { showingDiagnostics = true }
                        )
                    }
                    .frame(width: sidePanel ? panelWidth : proxy.size.width, height: panelHeight)
                    .padding(sidePanel ? 12 : 0)
                    .transition(reduceMotion ? .opacity : .move(edge: sidePanel ? .trailing : .bottom).combined(with: .opacity))
                    .zIndex(1)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment)
        }
        .allowsHitTesting(options && !screenLocked)
    }

    private func openDrawer(_ tab: PlayerDrawerTab) {
        drawerTab = tab
        clearScrubbing()
        withAnimation(ArcTheme.drawerAnimation) { options = true }
    }

    private func closeDrawer() {
        withAnimation(ArcTheme.drawerAnimation) { options = false }
        keyboardControls = !voiceOver && !reading
        setControls(true)
    }

    private var diagnosticText: String {
        let diagnostic = controller.diagnostics
        guard let entry = queue?.current, entry.id == presentation.item.id,
              case .part = entry.kind, let part = entry.subtitle else { return diagnostic }
        return diagnostic + "\n分段 · " + part
    }

    private func replay(from position: Double) {
        if account == nil {
            controller.replay(from: position)
            publishNowPlaying()
            setControls(true)
        } else {
            requestTransition(.replay(position))
        }
    }

    private func togglePlayback() {
        if controller.status == .ended {
            replay(from: 0)
        } else {
            controller.togglePlayback()
            setControls(true)
        }
    }

    private func skip(_ delta: Double) {
        seek(to: max(0, controller.sliderPosition + delta))
    }

    @discardableResult
    private func seek(to position: Double, precise: Bool = false, allowReturn: Bool = true) -> UUID? {
        guard position.isFinite, controller.canSeek else { return nil }
        if controller.status == .ended {
            if controller.duration <= 0 || position < controller.duration { replay(from: position) }
            return nil
        }
        let origin = controller.isAwaitingSeek ? pendingReturn?.origin ?? controller.position : controller.position
        guard let id = controller.seek(to: position, precise: precise) else { return nil }
        pendingReturn = allowReturn && abs(position - origin) >= 5 ? (id, origin) : nil
        publishNowPlaying()
        return id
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
        PlayerGestureOverlay(isVR: isVR, locked: screenLocked || options,
                             seekStep: Double(seekStep), volume: controller.volume,
                             doubleTapEnabled: doubleTapEnabled, actions: .init(tap: {
            keyboardControls = !voiceOver
            if reading { reading = false }
            else if options { closeDrawer() }
            else if screenLocked { showUnlock = true }
            else { setControls(!controls) }
        }, centerDoubleTap: {
            if controller.vrSettings.projection != .flat, doubleTapReset {
                controller.resetView()
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            } else { togglePlayback() }
        }, skip: { delta in
            guard controller.canSeek else { return }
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
            if isVR {
                VRStateController.shared.pinch(scale: Double(scale), settings: controller.vrSettings)
            } else {
                controller.vrSettings.flatFill = scale > 1 ? .fill : .fit
            }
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
            clearScrubbing()
            setControls(true)
        }, adjustment: { change in
            if case .volume(let volume) = change { controller.volume = volume }
            if case let .brightness(value) = change, let screen = windowScene?.screen, scenePhase == .active {
                if originalBrightness == nil || abs(screen.brightness - (adjustedBrightness ?? screen.brightness)) > 0.005 {
                    originalBrightness = screen.brightness
                }
                screen.brightness = CGFloat(value)
                adjustedBrightness = screen.brightness
            }
            adjustment = change
            adjustmentRevision += 1
        }))
    }

    private func clearScrubbing() {
        draggedPosition = nil
        previewFraction = nil
        fineScrubbing = false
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
        .frame(width: 36, height: 144).arcGlass(in: Capsule())
        .padding(.horizontal, 20).frame(maxWidth: .infinity, alignment: side).allowsHitTesting(false)
    }

    private enum QueueAction {
        case item(PlaybackQueueItem, automatic: Bool)
        case replay(Double)
        case version(String, fromStart: Bool)
    }

    private func openQueueItem(_ entry: PlaybackQueueItem, automatic: Bool = false) {
        requestTransition(.item(entry, automatic: automatic))
    }

    private func switchVersion(_ sourceID: String) {
        guard sourceID != presentation.input.route.source.id,
              let source = presentation.mediaSources.first(where: { $0.id == sourceID }) else { return }
        if controller.position > 0, !ViewingChoices.sameCut(presentation.input.route.source, source) {
            versionChoice = source
        } else {
            requestTransition(.version(sourceID, fromStart: false))
        }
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

    private func cancelAutomaticTransition() {
        queue?.cancelAutoAdvance()
        if preparingAutomatic { transitionTask?.cancel() }
    }

    private func scheduleAutoAdvance() {
        guard controller.status == .ended, autoAdvance, !autoAdvanceCancelled, !options, !reading, !switchingPresentation, scenePhase == .active,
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
        guard !switchingPresentation, !controller.isAwaitingSeek, let account, model.isCurrent(account) else { return false }
        switchingPresentation = true
        if case let .item(_, automatic) = action { preparingAutomatic = automatic }
        let operation = Task { await prepareTransition(to: action) }
        transitionTask = operation
        defer { transitionTask = nil; switchingPresentation = false; preparingAutomatic = false }
        return await withTaskCancellationHandler {
            await operation.value
        } onCancel: {
            operation.cancel()
        }
    }

    private func prepareTransition(to action: QueueAction) async -> Bool {
        guard let account else { return false }
        let old = presentation
        let item: MediaItem
        let attempt: PlaybackAttempt
        let context: PlaybackQueueItem.PartContext?
        let title: String
        let inheritSettings: Bool
        let sources: [MediaSourceInfo]
        switch action {
        case let .item(entry, automatic):
            guard !automatic || (scenePhase == .active && !reading && !options && !autoAdvanceCancelled) else { return false }
            item = entry.item
            let ticks = model.userData.positionTicks(for: item, account: account) ?? item.positionTicks ?? 0
            let seconds = model.userData.value(.watched, item: item, account: account) ? 0 : Double(max(0, ticks)) / 10_000_000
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
        case let .version(sourceID, fromStart):
            item = old.item
            attempt = PlaybackAttempt(sourceID: sourceID, audioIndex: nil, subtitleIndex: nil, position: fromStart ? 0 : controller.position, mode: nil)
            context = old.partContext
            title = old.title
            inheritSettings = false
            sources = old.mediaSources
        }
        do {
            var next = try await PlaybackLaunchCoordinator(model: model, account: account).prepare(
                item, attempt: attempt, inheritedSettings: inheritSettings ? controller.vrSettings : nil,
                inheritedFormatKey: inheritSettings ? old.formatKey : nil,
                inheritedTracks: (old.input.route.source, controller.currentTrackSelection()), displayTitle: title,
                queueItems: queue?.items ?? old.queueItems, partContext: context, knownSources: sources
            )
            guard !Task.isCancelled, model.isCurrent(account), presentation.id == old.id else { return false }
            if case let .item(entry, automatic) = action, automatic {
                guard scenePhase == .active, !options, !reading, autoAdvance, !autoAdvanceCancelled,
                      controller.status == .ended, queue?.next?.id == entry.id else { return false }
            }
            if case .replay = action, pendingMark != nil || reading { next.input.preciseStart = true }
            if case let .version(_, fromStart) = action {
                preservePlayIntent = true
                if !fromStart, !controller.isAwaitingSeek, next.input.route.mode == .directPlay { next.input.resumeSeconds = controller.position }
            } else { preservePlayIntent = false }
            VRPreferences.save(controller.vrSettings, for: old.formatKey)
            preserveViewport = inheritSettings
            detectedProjectionTitle = nil
            if old.formatKey != next.formatKey { pendingMark = nil }
            currentPresentation = next
            queue?.cancelAutoAdvance()
            if next.queueItems.contains(where: { $0.id == next.item.id }) {
                if let queue { queue.replaceItems(next.queueItems, keepingCurrentItemID: next.item.id) }
                else { queue = PlaybackQueue(items: next.queueItems, startingAt: next.item.id) }
            } else { queue = nil }
            showPanoramaSuggestion = false
            clearScrubbing()
            preview = nil
            previewSheet = nil
            skippedSegments = []
            activeSegment = nil
            dismissQueueIssue()
            closeDrawer()
            return true
        } catch is CancellationError { return false }
        catch {
            guard !Task.isCancelled, model.isCurrent(account), presentation.id == old.id else { return false }
            model.handle(error, account: account)
            queueIssue = arcMessage(error)
            if case let .item(entry, _) = action { queueRetry = .item(entry, automatic: false) }
            else { queueRetry = action }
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
                    }.frame(minWidth: 44, minHeight: 44)
                }
                ArcGlassCircleButton(title: "关闭提示", symbol: "xmark", size: 28, action: dismissQueueIssue)
            }
            .padding(.leading, 14).padding(.trailing, 4)
            .arcGlass(in: Capsule(), interactive: true)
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
        }, toggle: togglePlayback, seek: { seek(to: $0) }, skip: skip,
           previous: queue?.previous != nil ? { if let previous = queue?.previous { openQueueItem(previous) } } : nil,
           next: queue?.next != nil ? { if let next = queue?.next { openQueueItem(next) } } : nil),
           skipInterval: Double(seekStep), canSeek: controller.canSeek)
        publishNowPlaying()
    }

    private func publishNowPlaying() {
        remoteBridge.publish(title: presentation.title, subtitle: queue?.current?.subtitle,
                             duration: controller.duration, position: controller.position, rate: controller.advancingRate)
    }

    private func refreshActiveSegment(at position: Double) {
        let ticks = PlaybackAttempt.ticks(position)
        let segment = segments.first { segment in
            guard !skippedSegments.contains(segment.id), ["intro", "outro"].contains(segment.kind.lowercased()) else { return false }
            return segment.startTicks <= ticks && ticks < segment.endTicks
        }
        if segment?.id != activeSegment?.id { activeSegment = segment }
        if autoSkipSegments, let segment, attemptedSkip != segment.id, !controller.isAwaitingSeek, controller.status == .ready,
           !reading, !options, controller.isPlaying, !switchingPresentation, scenePhase == .active { skipSegment(segment) }
    }

    private func loadSegments() async {
        let itemID = presentation.item.id
        let sessionID = presentation.id
        segments = []
        activeSegment = nil
        guard let account else { return }
        do {
            let available = try await model.client.mediaSegments(for: account, itemID: itemID)
            if !Task.isCancelled, model.isCurrent(account), presentation.id == sessionID {
                segments = available
                refreshActiveSegment(at: controller.position)
            }
        } catch { model.handle(error, account: account) }
    }

    private func skipSegment(_ segment: MediaSegment) {
        guard controller.canSeek else { return }
        attemptedSkip = segment.id
        if let id = seek(to: Double(segment.endTicks) / 1e7, precise: true) { pendingSkip = (id, segment) }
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
        guard !Task.isCancelled, let account, let key, key == previewRequest?.key, previewSheet?.key != key else { return }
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
        guard !screenLocked, !options, !reading, !voiceOver else { return .ignored }
        switch key {
        case "j": skip(-Double(seekStep))
        case "l": skip(Double(seekStep))
        case "r": controller.resetView()
        case "c": openDrawer(.subtitles)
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

    private func handleArrow(_ key: KeyEquivalent, fast: Bool, rotate: Bool) -> KeyPress.Result {
        guard !options, !reading, !voiceOver, !screenLocked, draggedPosition == nil else { return .ignored }
        let horizontal = key == .leftArrow || key == .rightArrow
        if horizontal && (!isVR || !rotate) {
            guard controller.canSeek else { return .ignored }
            let step = Double(seekStep) * (fast ? 3 : 1)
            skip(key == .leftArrow ? -step : step)
        } else if isVR {
            let step = Double.pi / (fast ? 15 : 45)
            let yaw = key == .leftArrow ? -step : key == .rightArrow ? step : 0
            let pitch = key == .downArrow ? -step : key == .upArrow ? step : 0
            VRStateController.shared.rotate(yaw: yaw, pitch: pitch)
        } else {
            return .ignored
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
        guard controller.isPlaying, !options, !holdingView, draggedPosition == nil else { return }
        setControls(false)
    }

    private struct ControlsTimer: Equatable {
        let revision: Int
        let playing: Bool
    }
}

@MainActor
private struct PlayerKeyboard: ViewModifier {
    let focus: FocusState<Bool>.Binding
    let enabled: Bool
    let handle: (KeyPress) -> KeyPress.Result

    func body(content: Content) -> some View {
        content
            .focusable(enabled)
            .focused(focus)
            .focusEffectDisabled()
            .onKeyPress(keys: [.space, .escape, "j", "l", "r", "c", "[", "]", "m"], phases: .down, action: handle)
            .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow], phases: [.down, .repeat], action: handle)
    }
}

@MainActor
private struct PlayerPicture: View {
    let controller: PlaybackController
    let pictureInPicture: PlayerPictureInPicture
    let flatNative: Bool
    let showsControls: Bool
    let transportHeight: CGFloat

    private var nativeWorldSubtitle: Bool {
        !controller.isExternalPlayback && (controller.hasDirectMetalPlayback || controller.showsPanoramaSurface)
            && controller.vrSettings.projection != .flat
            && controller.vrSettings.display != .headset && controller.subtitles.preferences.presentation == .world
    }

    var body: some View {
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
        }
    }
}

@MainActor
private struct DialogueObserver: View {
    let controller: PlaybackController

    var body: some View {
        Color.clear
            .onChange(of: controller.translatedCaption != nil) { _, _ in controller.refreshSubtitleAppearance() }
            .onChange(of: controller.aiTranslation.timeline) { _, cues in
                controller.dialogue.updateAudio(cues, key: controller.aiTranslation.timelineKey)
            }
            .task(id: controller.dialogueSource) {
                guard let source = controller.dialogueSource else { return }
                await controller.dialogue.load(source, useSavedChoice: !controller.aiTranslation.enabled)
                guard !Task.isCancelled else { return }
                controller.dialogue.updateAudio(controller.aiTranslation.timeline, key: controller.aiTranslation.timelineKey)
            }
    }
}

@MainActor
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

@MainActor
private struct PlayerProgressControls: View {
    let controller: PlaybackController
    let chapters: [MediaChapter]
    let seekStep: Int
    @Binding var remainingTime: Bool
    let draggedPosition: Double?
    let fingerFraction: CGFloat?
    let preview: UIImage?
    let fineScrubbing: Bool
    let onChange: (Double, CGFloat) -> Void
    let onCommit: (Double, Bool) -> Void
    let onCancel: () -> Void
    let onAdjust: (Double) -> Void
    let onFineChange: (Bool) -> Void
    let onToggleTime: () -> Void

    var body: some View {
        let duration = controller.duration
        let position = draggedPosition ?? controller.sliderPosition
        HStack(spacing: 10) {
            Text(arcTime(position))
                .contentTransition(.numericText())
                .frame(minWidth: 48, alignment: .leading)
            ArcScrubber(position: position, duration: duration, buffered: controller.bufferedPosition,
                        chapters: chapters.map { Double($0.startPositionTicks) / 1e7 },
                        editing: draggedPosition != nil, enabled: controller.canSeek,
                        onChange: onChange, onCommit: onCommit, onCancel: onCancel, onAdjust: onAdjust,
                        adjustStep: Double(seekStep), onFineChange: onFineChange)
                .overlay(alignment: .top) {
                    if let draggedPosition {
                        GeometryReader { proxy in
                            let elapsedFraction = duration > 0 ? CGFloat(draggedPosition / duration) : 0.5
                            let target = proxy.size.width * (fingerFraction ?? elapsedFraction)
                            let cardWidth = min(168, proxy.size.width + 96)
                            let leadingBound = cardWidth / 2 - 48
                            let trailingBound = proxy.size.width - leadingBound
                            previewCard(at: draggedPosition, width: cardWidth)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(height: 0, alignment: .bottom)
                                .position(x: max(leadingBound, min(trailingBound, target)), y: -4)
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
        VStack(spacing: 4) {
            if let preview {
                Image(uiImage: preview)
                    .resizable().scaledToFill()
                    .frame(width: width, height: 90)
                    .clipShape(.rect(cornerRadius: ArcRadius.sm))
            }
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(arcTime(time)).font(ArcTheme.timecode)
                    if fineScrubbing {
                        Text("精细定位")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(ArcTheme.accent)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(ArcTheme.surfacePillSelected, in: Capsule())
                    }
                }
                if let chapter = chapterName(at: time) {
                    Text(chapter).font(.caption2).lineLimit(1)
                        .foregroundStyle(.white.opacity(0.8))
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 5)
            .frame(maxWidth: width)
            .arcGlass(in: Capsule())
        }
        .frame(width: width)
        .shadow(color: .black.opacity(0.32), radius: 10, x: 0, y: 4)
    }

    private func chapterName(at time: Double) -> String? {
        let ticks = PlaybackAttempt.ticks(time)
        guard let index = chapters.lastIndex(where: { $0.startPositionTicks <= ticks }) else { return nil }
        return chapters[index].name ?? "第 \(index + 1) 章"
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
