import SwiftUI
import ViewArcCore

@MainActor
struct DialogueSearchView: View {
    let model: AppModel
    let account: JellyfinAccount?
    @State private var query = ""
    @State private var result = DialogueLibrary.Results()
    @State private var loading = true
    @State private var problem: String?
    @State private var opening: DialogueLibrary.Hit?
    @State private var deleting: DialogueLibrary.Hit?
    @State private var playing: LocalPlayRequest?
    @State private var destination: (MediaItem, PlaybackAttempt)?

    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var scope: String? { account.map { AppModel.preferenceID($0.profile.id) } }

    var body: some View {
        List {
            if result.unreadable { Text("部分对白暂时无法读取，原记录已保留。").foregroundStyle(.secondary) }
            if result.limited { Text("已显示 100 条结果，请缩小搜索范围。").foregroundStyle(.secondary) }
            if !loading && result.hits.isEmpty {
                if term.isEmpty {
                    ContentUnavailableView("还没有保存对白", systemImage: "text.quote",
                        description: Text("播放时打开「对白」，从更多选项保存文字字幕或译文。"))
                } else { ContentUnavailableView.search(text: term) }
            }
            Section {
                ForEach(result.hits) { hit in
                    Button { opening = hit } label: {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(hit.title).font(.headline)
                            if !term.isEmpty {
                                Text(arcTime(max(0, hit.line.time))).font(ArcTheme.timecode).foregroundStyle(.secondary)
                                Text(hit.line.text).font(.body).multilineTextAlignment(.leading)
                            }
                        }.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .swipeActions(allowsFullSwipe: false) {
                        Button("移除本片对白", role: .destructive) { deleting = hit }
                    }
                }
            } footer: {
                Text(account == nil ? "仅搜索本机视频保存的对白。" : "仅搜索这个账号保存在本机的对白。点选影片时才连接服务器。")
            }
        }
        .navigationTitle("本机对白库")
        .searchable(text: $query, prompt: "输入原文或译文")
        .overlay {
            if loading { ProgressView() }
            if opening != nil {
                Button("取消打开") { opening = nil }.padding().background(.regularMaterial, in: Capsule())
            }
        }
        .task(id: term) { await find(term) }
        .task(id: opening?.id) {
            guard let hit = opening else { return }
            await open(hit)
        }
        .navigationDestination(isPresented: Binding(get: { destination != nil }, set: { if !$0 { destination = nil } })) {
            if let account, let destination {
                MediaDetailsView(model: model, account: account, initial: destination.0, autoplay: true,
                                 dialogueAttempt: destination.1)
            }
        }
        .localPlayer($playing, model: model)
        .confirmationDialog("移除这个版本的全部已存对白？", isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }
        ), titleVisibility: .visible, presenting: deleting) { hit in
            Button("从对白库移除", role: .destructive) {
                Task {
                    do {
                        try await DialogueLibrary.shared.remove(hit.key, account: scope)
                        result.hits.removeAll { $0.key == hit.key }
                    } catch { problem = "无法移除对白。" }
                }
            }
        } message: { _ in Text("保留原字幕、翻译缓存和视频。") }
        .alert("对白库", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("好", role: .cancel) {}
        } message: { Text(problem ?? "") }
    }

    private func find(_ text: String) async {
        loading = true
        result = .init()
        opening = nil
        defer { if !Task.isCancelled { loading = false } }
        do {
            if !text.isEmpty { try await Task.sleep(for: .milliseconds(200)) }
            let matches = try await DialogueLibrary.shared.search(text, account: scope)
            guard !Task.isCancelled, text == term else { return }
            result = matches
        } catch is CancellationError { return }
        catch { problem = "无法读取本机对白库。" }
    }

    private func open(_ hit: DialogueLibrary.Hit) async {
        defer { if opening?.id == hit.id { opening = nil } }
        let time = max(0, hit.line.time - 0.15)
        if let account, let id = hit.itemID {
            do {
                let item = try await model.client.item(for: account, id: id)
                guard !Task.isCancelled, opening?.id == hit.id, model.isCurrent(account) else { return }
                let mediaKey = AppModel.preferenceID(account.profile.id + "/" + item.id)
                guard item.id == id else { problem = "服务器返回了不同的影片。"; return }
                var sources = item.mediaSources ?? []
                if sources.isEmpty {
                    let info = try await model.client.playbackInfo(for: account, itemID: id)
                    guard !Task.isCancelled, opening?.id == hit.id, model.isCurrent(account) else { return }
                    sources = info.mediaSources
                }
                guard let source = sources.first(where: {
                    AppModel.preferenceID(mediaKey + "/" + $0.id) == hit.key
                }) else { problem = "找不到保存对白时的影片版本。"; return }
                model.catalogCache.storeItem(item, for: account.profile)
                destination = (item, PlaybackAttempt(sourceID: source.id, audioIndex: nil, subtitleIndex: nil, position: time, mode: nil, preciseStart: true))
            } catch where !Task.isCancelled {
                model.handle(error, account: account)
                problem = arcMessage(error)
            } catch {}
        } else if account == nil && hit.itemID == nil {
            if !model.local.loaded { await model.local.reload() }
            guard !Task.isCancelled, opening?.id == hit.id else { return }
            guard let video = model.local.sources.lazy.flatMap(\.videos).first(where: {
                LocalPlaybackLoader.mediaKey(for: $0) == hit.key
            }) else { problem = "找不到对应的本机文件，请检查存储设备和文件授权。"; return }
            playing = LocalPlayRequest(video: video, position: time, preciseStart: true)
        }
    }
}
