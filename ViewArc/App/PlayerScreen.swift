import SwiftUI
import ViewArcCore

@MainActor
struct PlayerScreen: View {
    let model: AppModel
    let presentation: PlayerPresentation
    let onRetry: (Double, PlaybackTrackSelection) -> Void
    let onCompatibility: (Double, PlaybackTrackSelection) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.scenePhase) private var scenePhase
    @State private var controller = PlaybackController()
    @State private var controls = true
    @State private var controlsRevision = 0
    @State private var options = false
    @State private var draggedPosition: Double?
    @FocusState private var keyboardControls: Bool

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            PlaybackSurface(controller: controller)
                .ignoresSafeArea()
                .onTapGesture {
                    keyboardControls = !voiceOver
                    setControls(!controls)
                }
                .accessibilityHidden(true)

            if controller.isSeekingMPV {
                ProgressView().tint(.white).accessibilityLabel("正在跳转")
            } else if controller.status == .loading || controller.status == .buffering {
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
                .padding(16).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
            }

            if controls || controller.status == .failed || voiceOver {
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
        }
        .focusable(!voiceOver)
        .focused($keyboardControls)
        .focusEffectDisabled()
        .onKeyPress(.space, phases: .down) { _ in
            guard !options, !voiceOver else { return .ignored }
            togglePlayback()
            return .handled
        }
        .onKeyPress(.escape, phases: .down) { _ in
            guard !options else { return .ignored }
            dismiss()
            return .handled
        }
        .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow], phases: [.down, .repeat]) { press in
            handleArrow(press.key)
        }
        .statusBarHidden(!controls && !voiceOver)
        .preferredColorScheme(.dark)
        .persistentSystemOverlays(controls ? .automatic : .hidden)
        .task {
            keyboardControls = !voiceOver
            await controller.open(presentation.input)
        }
        .onChange(of: scenePhase, initial: true) { _, phase in controller.setScenePhase(phase) }
        .onChange(of: voiceOver) { _, enabled in keyboardControls = !enabled }
        .task(id: controlsRevision) { await hideControlsIfPlaying() }
        .onChange(of: controller.isPlaying) { _, _ in setControls(true) }
        .onChange(of: controller.trackSelectionNotice) { _, notice in
            if notice != nil { setControls(true) }
        }
        .onChange(of: controller.manualVRFormat) { _, format in
            VRVideoFormatPreferences.save(format, for: presentation.formatKey)
        }
        .task(id: controller.vrSettings) {
            let settings = controller.vrSettings
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            if controller.status != .idle { VRPreferences.save(settings, for: presentation.mediaKey) }
        }
        .onDisappear {
            if controller.status != .idle {
                VRPreferences.save(controller.vrSettings, for: presentation.mediaKey)
                VRVideoFormatPreferences.save(controller.manualVRFormat, for: presentation.formatKey)
            }
            model.latestPlaybackDiagnostic = diagnosticText
            controller.close()
        }
        .sheet(isPresented: $options, onDismiss: {
            keyboardControls = !voiceOver
            setControls(true)
        }) {
            NavigationStack { settings }
                .presentationDetents([.medium, .large])
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            control("关闭播放", symbol: "xmark") { dismiss() }
            VStack(alignment: .leading, spacing: 3) {
                Text(presentation.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                Text("\(presentation.input.route.mode.displayName) · \(controller.videoFormatLabel)")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 6)
            Menu {
                Button { controller.useAutomaticVRFormat() } label: {
                    if controller.manualVRFormat == nil { Label("自动识别", systemImage: "checkmark") }
                    else { Text("自动识别") }
                }
                Divider()
                ForEach(VRProjection.allCases) { projection in
                    Button {
                        controller.selectProjection(projection)
                    } label: {
                        if controller.manualVRFormat != nil, controller.vrSettings.projection == projection {
                            Label(projection.title, systemImage: "checkmark")
                        } else {
                            Text(projection.title)
                        }
                    }
                }
                if controller.vrSettings.projection != .flat {
                    Button("重置视角", systemImage: "scope") { controller.resetView() }
                }
            } label: {
                Label("切换投影", systemImage: "viewfinder").labelStyle(.iconOnly)
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            control("播放选项", symbol: "ellipsis") { options = true }
        }
        .padding(.horizontal, 6).padding(.vertical, 3)
        .frame(maxWidth: 760)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
        .foregroundStyle(.white)
        .buttonStyle(.plain)
        .controlSize(.large)
    }

    private var transport: some View {
        VStack(spacing: 1) {
            if let issue = controller.seekIssue, controller.status != .failed {
                Text(issue).font(.footnote).foregroundStyle(.secondary)
            }
            if controller.duration > 0 {
                Slider(value: $draggedPosition.orValue(controller.sliderPosition), in: 0...controller.duration) { editing in
                    if editing {
                        draggedPosition = draggedPosition ?? controller.sliderPosition
                    } else if let position = draggedPosition {
                        seek(to: position)
                        draggedPosition = nil
                        setControls(true)
                    }
                }
                .disabled(!controller.canSeek)
                .accessibilityLabel("播放进度")
                .accessibilityValue(formatTime(draggedPosition ?? controller.sliderPosition))
                .accessibilityAdjustableAction { direction in
                    switch direction {
                    case .increment: skip(10)
                    case .decrement: skip(-10)
                    @unknown default: break
                    }
                }
                HStack {
                    Text(formatTime(draggedPosition ?? controller.sliderPosition))
                    Spacer()
                    Text(formatTime(controller.duration))
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            }
            HStack(spacing: 26) {
                control("后退 10 秒", symbol: "gobackward.10") { skip(-10); setControls(true) }
                control(controller.isPlaying ? "暂停" : "播放", symbol: controller.isPlaying ? "pause.fill" : "play.fill") {
                    togglePlayback()
                }.font(.title2)
                control("前进 10 秒", symbol: "goforward.10") { skip(10); setControls(true) }
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.plain)
            .font(.title3.weight(.semibold))
            .frame(minHeight: 44)
            .disabled(controller.status == .idle || controller.status == .loading || controller.status == .failed)
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .frame(maxWidth: 650)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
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
                    onCompatibility(controller.position, controller.currentTrackSelection())
                    dismiss()
                }
            }
        }
        .padding(22)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    private var settings: some View {
        @Bindable var controller = controller
        return Form {
            Section("画面") {
                Picker("投影", selection: Binding(
                    get: { controller.manualVRFormat?.projection },
                    set: { value in
                        if let value { controller.selectProjection(value) }
                        else { controller.useAutomaticVRFormat() }
                    }
                )) {
                    Text("自动识别").tag(nil as VRProjection?)
                    ForEach(VRProjection.allCases) { Text($0.title).tag(Optional($0)) }
                }
                Picker("立体布局", selection: Binding(get: { controller.vrSettings.stereo }, set: controller.selectStereo)) {
                    ForEach(VRStereoLayout.allCases) { Text($0.title).tag($0) }
                }
                if controller.vrSettings.stereo != .mono {
                    Picker("编码布局", selection: Binding(get: { controller.vrSettings.packing }, set: controller.selectPacking)) {
                        Text("自动").tag(StereoPacking.automatic)
                        Text("全分辨率").tag(StereoPacking.full)
                        Text("半分辨率").tag(StereoPacking.half)
                    }
                    Picker("眼位", selection: $controller.vrSettings.eye) {
                        ForEach(VREye.allCases) { Text($0.title).tag($0) }
                    }
                }
                if controller.vrSettings.projection != .flat {
                    Toggle("陀螺仪", isOn: $controller.vrSettings.motionEnabled)
                    VStack(alignment: .leading) {
                        Text("视野 \(Int(controller.vrSettings.fieldOfView))°")
                        Slider(value: $controller.vrSettings.fieldOfView, in: 35...115, step: 1)
                            .accessibilityLabel("视野角度")
                    }
                    VStack(alignment: .leading) {
                        Text("拖动灵敏度")
                        Slider(value: $controller.vrSettings.sensitivity, in: 0.25...3)
                            .accessibilityLabel("拖动灵敏度")
                    }
                    Button("重置视角", systemImage: "scope") { controller.resetView() }
                }
            }
            Section("播放") {
                if let notice = controller.trackSelectionNotice {
                    Text(notice).font(.footnote).foregroundStyle(.secondary)
                }
                Picker("速度", selection: Binding(get: { controller.rate }, set: { controller.setRate($0) })) {
                    ForEach([Float(0.5), 0.75, 1, 1.25, 1.5, 2], id: \.self) { rate in
                        Text("\(rate.formatted())×").tag(rate)
                    }
                }
                if !controller.audioOptions.isEmpty {
                    Picker("切换音轨", selection: Binding(
                        get: { controller.selectedAudioID },
                        set: { if let id = $0 { controller.selectAudio(id) } }
                    )) {
                        if controller.selectedAudioID == nil { Text("当前音轨").tag(nil as String?) }
                        ForEach(controller.audioOptions) { Text($0.title).tag(Optional($0.id)) }
                    }
                }
                if !controller.subtitleOptions.isEmpty {
                    Picker("切换字幕", selection: Binding(
                        get: { controller.selectedSubtitleID }, set: { controller.selectSubtitle($0) }
                    )) {
                        if controller.canDisableSubtitle || controller.selectedSubtitleID == nil {
                            Text(controller.canDisableSubtitle ? "关闭" : "当前未显示字幕").tag(nil as String?)
                        }
                        ForEach(controller.subtitleOptions) { Text($0.title).tag(Optional($0.id)) }
                    }
                }
            }
            Section("诊断") {
                if let issue = model.playbackReportIssue { Text(issue).foregroundStyle(.secondary) }
                Text(diagnosticText).font(.footnote.monospaced()).textSelection(.enabled)
                ShareLink(item: diagnosticText) { Label("分享诊断", systemImage: "square.and.arrow.up") }
            }
        }
        .navigationTitle("播放选项").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) { Button("完成") { options = false } }
        }
    }

    private var diagnosticText: String { controller.diagnostics }

    private func control(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol).labelStyle(.iconOnly)
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }
    }

    private func togglePlayback() {
        if controller.status == .ended {
            retry(from: 0)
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
            retry(from: position)
        } else {
            controller.seek(to: position)
        }
    }

    private func retry(from position: Double) {
        onRetry(position, controller.currentTrackSelection())
        dismiss()
    }

    private func handleArrow(_ key: KeyEquivalent) -> KeyPress.Result {
        guard !options, !voiceOver, draggedPosition == nil else { return .ignored }
        if controller.vrSettings.projection == .flat {
            if key == .leftArrow { skip(-10) }
            else if key == .rightArrow { skip(10) }
            else { return .ignored }
        } else {
            let step = Double.pi / 45
            if key == .leftArrow { controller.vrSettings.yaw -= step }
            if key == .rightArrow { controller.vrSettings.yaw += step }
            if key == .upArrow { controller.vrSettings.pitch = min(.pi / 2, controller.vrSettings.pitch + step) }
            if key == .downArrow { controller.vrSettings.pitch = max(-.pi / 2, controller.vrSettings.pitch - step) }
        }
        setControls(true)
        return .handled
    }

    private func setControls(_ visible: Bool) {
        withAnimation(.easeInOut(duration: 0.18)) { controls = visible }
        controlsRevision += 1
    }

    private func hideControlsIfPlaying() async {
        guard controls, !voiceOver, controller.isPlaying, !options, draggedPosition == nil else { return }
        do { try await Task.sleep(for: .seconds(4)) } catch { return }
        guard controller.isPlaying, !options, draggedPosition == nil else { return }
        setControls(false)
    }

    private func formatTime(_ seconds: Double) -> String {
        let time = Int(min(359_999, max(0, seconds.isFinite ? seconds : 0)))
        if time >= 3600 { return String(format: "%d:%02d:%02d", time / 3600, time / 60 % 60, time % 60) }
        return String(format: "%d:%02d", time / 60, time % 60)
    }
}

private extension Binding where Value == Double? {
    func orValue(_ value: Double) -> Binding<Double> {
        Binding<Double>(get: { wrappedValue ?? value }, set: { wrappedValue = $0 })
    }
}

private extension PlaybackMode {
    var displayName: String {
        switch self { case .directPlay: "直接播放"; case .remux: "转封装"; case .transcode: "服务器转码" }
    }
}
