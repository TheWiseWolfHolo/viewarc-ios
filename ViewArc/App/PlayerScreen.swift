import SwiftUI
import ViewArcCore

@MainActor
struct PlayerScreen: View {
    let model: AppModel
    let presentation: PlayerPresentation
    let onCompatibility: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @State private var controller = PlaybackController()
    @State private var controls = true
    @State private var controlsRevision = 0
    @State private var options = false
    @State private var draggedPosition: Double?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            PlaybackSurface(controller: controller)
                .ignoresSafeArea()
                .onTapGesture { setControls(!controls) }
                .accessibilityHidden(true)

            if controller.status == .loading || controller.status == .buffering {
                ProgressView().tint(.white).accessibilityLabel("正在缓冲")
            }
            if let error = controller.renderingError, controller.status != .failed {
                VStack(spacing: 10) {
                    Label(error, systemImage: "exclamationmark.circle")
                    Button("切回普通播放") { controller.vrSettings.projection = .flat; controller.vrSettings.stereo = .mono }
                }
                .padding(16).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
            }

            if controls || controller.status == .failed || voiceOver {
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
        }
        .statusBarHidden(!controls && !voiceOver)
        .preferredColorScheme(.dark)
        .persistentSystemOverlays(controls ? .automatic : .hidden)
        .task { await controller.open(presentation.input) }
        .task(id: controlsRevision) { await hideControlsIfPlaying() }
        .onChange(of: controller.isPlaying) { _, _ in setControls(true) }
        .task(id: controller.vrSettings) {
            let settings = controller.vrSettings
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            if controller.status != .idle { VRPreferences.save(settings, for: presentation.mediaKey) }
        }
        .onDisappear {
            if controller.status != .idle { VRPreferences.save(controller.vrSettings, for: presentation.mediaKey) }
            model.latestPlaybackDiagnostic = diagnosticText
            controller.close()
        }
        .sheet(isPresented: $options, onDismiss: { setControls(true) }) {
            NavigationStack { settings }
                .presentationDetents([.medium, .large])
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Button("关闭播放", systemImage: "xmark") { dismiss() }.labelStyle(.iconOnly)
            VStack(alignment: .leading, spacing: 3) {
                Text(presentation.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                Text(presentation.input.route.mode.displayName)
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 6)
            Menu {
                ForEach(VRProjection.allCases) { projection in
                    Button {
                        controller.vrSettings.projection = projection
                        controller.resetView()
                    } label: {
                        if controller.vrSettings.projection == projection {
                            Label(projection.title, systemImage: "checkmark")
                        } else {
                            Text(projection.title)
                        }
                    }
                }
            } label: {
                Label("切换投影", systemImage: "viewfinder").labelStyle(.iconOnly)
            }
            Button("播放选项", systemImage: "ellipsis") { options = true }.labelStyle(.iconOnly)
        }
        .padding(12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
        .foregroundStyle(.white)
        .buttonStyle(.plain)
        .controlSize(.large)
    }

    private var transport: some View {
        VStack(spacing: 1) {
            if controller.duration > 0 {
                Slider(value: $draggedPosition.orValue(controller.position), in: 0...controller.duration) { editing in
                    if editing {
                        draggedPosition = controller.position
                    } else if let position = draggedPosition {
                        controller.seek(to: position)
                        draggedPosition = nil
                        setControls(true)
                    }
                }.accessibilityLabel("播放进度")
                HStack {
                    Text(formatTime(draggedPosition ?? controller.position))
                    Spacer()
                    Text(formatTime(controller.duration))
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            }
            HStack(spacing: 38) {
                Button("后退 10 秒", systemImage: "gobackward.10") { controller.skip(-10); setControls(true) }
                Button(controller.isPlaying ? "暂停" : "播放", systemImage: controller.isPlaying ? "pause.fill" : "play.fill") {
                    controller.togglePlayback()
                    setControls(true)
                }.font(.title2)
                Button("前进 10 秒", systemImage: "goforward.10") { controller.skip(10); setControls(true) }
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
            Button("重试此片源") { Task { await controller.retry() } }.buttonStyle(.borderedProminent)
            if presentation.input.route.mode != .transcode {
                Button("返回查看兼容选项") { onCompatibility(); dismiss() }
            }
        }
        .padding(22)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    private var settings: some View {
        @Bindable var controller = controller
        return Form {
            Section("画面") {
                Picker("投影", selection: $controller.vrSettings.projection) {
                    ForEach(VRProjection.allCases) { Text($0.title).tag($0) }
                }
                Picker("立体布局", selection: $controller.vrSettings.stereo) {
                    ForEach(VRStereoLayout.allCases) { Text($0.title).tag($0) }
                }
                if controller.vrSettings.stereo != .mono {
                    Picker("编码布局", selection: $controller.vrSettings.packing) {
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
                        Text("关闭").tag(nil as String?)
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
