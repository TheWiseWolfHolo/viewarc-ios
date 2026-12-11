import SwiftUI
import UniformTypeIdentifiers

struct LocalPlayRequest: Identifiable {
    let id = UUID()
    let video: LocalVideo
    /// nil 表示接着上次看的位置。
    var position: Double?
}

@MainActor
struct LocalLibraryView: View {
    let model: AppModel

    @State private var importing: Import?
    @State private var playing: LocalPlayRequest?
    @State private var removing: LocalVideo?
    @State private var removingFolder: LocalLibrary.Source?
    @State private var progressRevision = 0

    private enum Import { case files, folder }

    private static let videoTypes: [UTType] = [.movie, .video]
        + ["mkv", "webm", "avi", "ts", "m2ts", "flv", "wmv"].compactMap { UTType(filenameExtension: $0) }

    private var library: LocalLibrary { model.local }

    var body: some View {
        List {
            if library.loaded, library.isEmpty { emptyState }
            ForEach(library.sources.filter { !$0.videos.isEmpty || $0.isFolder }) { source in
                Section {
                    ForEach(source.videos) { row($0) }
                    if source.videos.isEmpty {
                        Text("这个文件夹里没有视频").foregroundStyle(ArcTheme.textSecondary)
                            .listRowBackground(ArcTheme.surfaceCard)
                    }
                } header: {
                    header(source)
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden).background(ArcPalette.background)
        .overlay { if !library.loaded { ProgressView() } }
        .navigationTitle("本机视频")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button("添加视频", systemImage: "film") { importing = .files }
                    Button("添加文件夹", systemImage: "folder") { importing = .folder }
                } label: {
                    Label("添加", systemImage: "plus")
                }
            }
        }
        .fileImporter(isPresented: Binding(get: { importing != nil }, set: { if !$0 { importing = nil } }),
                      allowedContentTypes: importing == .folder ? [.folder] : Self.videoTypes,
                      allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result else { return }
            Task { await library.add(urls) }
        }
        .task { await library.reload() }
        .refreshable { await library.reload() }
        .localPlayer($playing, model: model) {
            Task {
                // 停止事件异步落盘，稍等再读续播位置。
                try? await Task.sleep(for: .milliseconds(400))
                progressRevision += 1
            }
        }
        .confirmationDialog(removing?.id.hasPrefix("file/") == true ? "删除这个文件？" : "从列表移除？",
                            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            titleVisibility: .visible, presenting: removing) { video in
            Button(video.id.hasPrefix("file/") ? "删除文件" : "移除", role: .destructive) {
                Task { await library.remove(video) }
            }
        } message: { video in
            Text(video.id.hasPrefix("file/") ? "「\(video.name)」会从这台设备上删除。" : "原文件不会被删除。")
        }
        .confirmationDialog("移除这个文件夹？", isPresented: Binding(get: { removingFolder != nil },
                                                          set: { if !$0 { removingFolder = nil } }),
                            titleVisibility: .visible, presenting: removingFolder) { source in
            Button("移除", role: .destructive) { Task { await library.removeFolder(source.id) } }
        } message: { source in
            Text("只从 ViewArc 里移除「\(source.title)」，文件夹和视频都保留。")
        }
        .alert("本机视频", isPresented: Binding(get: { library.issue != nil }, set: { if !$0 { library.issue = nil } })) {
            Button("好", role: .cancel) {}
        } message: {
            Text(library.issue ?? "")
        }
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label("还没有本机视频", systemImage: "film.stack")
        } description: {
            Text("从「文件」添加视频或文件夹，也可以把片子拷进「我的 iPhone」或「我的 iPad」下的 ViewArc 文件夹。外挂字幕和视频放在一起、文件名相同即可。")
        } actions: {
            Button("添加视频") { importing = .files }.buttonStyle(ArcPrimaryButtonStyle(width: 160, height: 44))
            Button("添加文件夹") { importing = .folder }
        }
        .listRowBackground(Color.clear)
    }

    private func header(_ source: LocalLibrary.Source) -> some View {
        HStack {
            Text(source.title)
            Spacer()
            if source.isFolder {
                Button("移除") { removingFolder = source }.font(.footnote)
            }
        }
    }

    private func row(_ video: LocalVideo) -> some View {
        let resume = progressRevision >= 0 ? LocalPlaybackLoader.resumeSeconds(for: video.id) : nil
        let detected = VRSettings.detected(name: video.name, sourceName: video.url.lastPathComponent).settings
        return Button {
            playing = LocalPlayRequest(video: video)
        } label: {
            HStack(spacing: 12) {
                LocalThumbnail(library: library, video: video)
                VStack(alignment: .leading, spacing: 5) {
                    Text(video.name).font(.subheadline.weight(.semibold))
                        .foregroundStyle(ArcTheme.textPrimary).lineLimit(2)
                    HStack(spacing: 6) {
                        Text(detail(video, resume: resume))
                            .font(.caption.monospacedDigit()).foregroundStyle(ArcTheme.textSecondary)
                        if detected.usesMetal {
                            ArcBadge(title: detected.projection == .flat ? "3D" : detected.projection.title,
                                     isVR: true, style: .inline)
                        }
                    }
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowBackground(ArcTheme.surfaceCard)
        .swipeActions {
            if library.canRemove(video) {
                Button(video.id.hasPrefix("file/") ? "删除" : "移除", systemImage: "trash", role: .destructive) {
                    removing = video
                }
            }
        }
        .contextMenu {
            Button("播放", systemImage: "play") { playing = LocalPlayRequest(video: video) }
            if resume != nil {
                Button("从头播放", systemImage: "arrow.counterclockwise") {
                    playing = LocalPlayRequest(video: video, position: 0)
                }
            }
            if library.canRemove(video) {
                Button(video.id.hasPrefix("file/") ? "删除文件" : "从列表移除", systemImage: "trash", role: .destructive) {
                    removing = video
                }
            }
        }
    }

    private func detail(_ video: LocalVideo, resume: Double?) -> String {
        let size = ByteCountFormatter.string(fromByteCount: video.bytes, countStyle: .file)
        guard let resume else { return size }
        return "\(size) · 看到 \(arcTime(resume))"
    }
}

private struct LocalThumbnail: View {
    let library: LocalLibrary
    let video: LocalVideo
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            ArcTheme.canvasElevated
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Image(systemName: "film").foregroundStyle(ArcTheme.textTertiary)
            }
        }
        .frame(width: 96, height: 54)
        .clipShape(RoundedRectangle(cornerRadius: ArcRadius.sm, style: .continuous))
        .accessibilityHidden(true)
        .task(id: video.id) { image = await library.thumbnail(for: video) }
    }
}

extension View {
    /// 全屏播放本机视频；播放页要求重试时原地重开。
    func localPlayer(_ request: Binding<LocalPlayRequest?>, model: AppModel,
                     onClose: @escaping () -> Void = {}) -> some View {
        modifier(LocalPlayerCover(model: model, request: request, onClose: onClose))
    }
}

private struct LocalPlayerCover: ViewModifier {
    let model: AppModel
    @Binding var request: LocalPlayRequest?
    let onClose: () -> Void
    @State private var replay: LocalPlayRequest?

    func body(content: Content) -> some View {
        content.fullScreenCover(item: $request, onDismiss: {
            if let next = replay {
                replay = nil
                request = next
            } else {
                onClose()
            }
        }) { current in
            LocalPlayerHost(model: model, request: current) { position in
                replay = LocalPlayRequest(video: current.video, position: position)
            }
        }
    }
}

private struct LocalPlayerHost: View {
    let model: AppModel
    let request: LocalPlayRequest
    let replay: (Double) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var presentation: PlayerPresentation?
    @State private var failure: String?
    @State private var release: (() -> Void)?

    var body: some View {
        Group {
            if let presentation {
                PlayerScreen(model: model, account: nil, initialPresentation: presentation, queueItems: [],
                             onRetry: { _, position, _ in replay(position) }, onCompatibility: { _, _, _ in })
            } else {
                loading
            }
        }
        .task { await load() }
        .onDisappear {
            release?()
            release = nil
        }
    }

    private var loading: some View {
        VStack(spacing: 16) {
            if let failure {
                Image(systemName: "exclamationmark.circle").font(.title)
                Text(failure).multilineTextAlignment(.center)
                Button("关闭") { dismiss() }.buttonStyle(ArcPrimaryButtonStyle(width: 160, height: 44, onDarkMedia: true))
            } else {
                ProgressView("正在读取文件")
                Button("取消") { dismiss() }.frame(minHeight: 44)
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.ignoresSafeArea())
        .environment(\.colorScheme, .dark)
    }

    private func load() async {
        guard presentation == nil, failure == nil else { return }
        let access = model.local.access(request.video)
        release = access.release
        let video = LocalVideo(id: request.video.id, url: access.url, name: request.video.name,
                               bytes: request.video.bytes, modifiedAt: request.video.modifiedAt)
        do {
            let playback = try await LocalPlaybackLoader.load(video)
            try Task.checkCancellation()
            var input = playback.input
            if let position = request.position { input.resumeSeconds = position }
            presentation = PlayerPresentation(
                title: video.name, mediaKey: video.id, formatKey: playback.formatKey, input: input,
                attempt: PlaybackAttempt(sourceID: playback.source.id, audioIndex: nil, subtitleIndex: nil,
                                         position: input.resumeSeconds, mode: .directPlay),
                item: playback.item, queueItems: [], partContext: nil, mediaSources: [playback.source]
            )
        } catch is CancellationError {
            return
        } catch {
            failure = (error as? LocalPlaybackError)?.errorDescription ?? "无法打开这个视频。"
        }
    }
}
