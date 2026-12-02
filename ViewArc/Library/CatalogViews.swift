import SwiftUI
import ViewArcCore

struct HomeView: View {
    let model: AppModel
    let account: JellyfinAccount
    @State private var home = HomeContent()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 30) {
                Text(account.profile.serverName)
                    .font(.system(.largeTitle, design: .serif, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                    .padding(.horizontal, 20)

                shelf("继续观看", content: home.resume, ratio: 16 / 9, showProgress: true)
                shelf("媒体库", content: home.libraries, ratio: 1.55)
                shelf("最近添加", content: home.recent, ratio: 2 / 3)
            }
            .padding(.vertical, 16)
            .frame(maxWidth: 1060, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .navigationTitle("首页").navigationBarTitleDisplayMode(.inline)
        .background(ArcPalette.background)
        .task(id: model.libraryRevision) { await reload() }
        .refreshable { await reload() }
    }

    @ViewBuilder
    private func shelf(_ title: String, content: Shelf, ratio: CGFloat, showProgress: Bool = false) -> some View {
        if case .loaded(let entries) = content, entries.isEmpty, title != "媒体库" {
            EmptyView()
        } else {
            VStack(alignment: .leading, spacing: 13) {
                Text(title).font(.title3.weight(.semibold))
                    .accessibilityAddTraits(.isHeader).padding(.horizontal, 20)
                switch content {
                case .loading:
                    ProgressView().accessibilityLabel("正在载入").padding(.horizontal, 20)
                case .failed(let message):
                    VStack(alignment: .leading, spacing: 7) {
                        Text(message).font(.subheadline).foregroundStyle(.secondary)
                        Button("重试") { Task { await reload() } }
                    }.padding(.horizontal, 20)
                case .loaded(let entries):
                    if entries.isEmpty {
                        Text("此账号暂无可访问的媒体库").font(.subheadline)
                            .foregroundStyle(.secondary).padding(.horizontal, 20)
                    } else {
                        ScrollView(.horizontal) {
                            LazyHStack(alignment: .top, spacing: 13) {
                                ForEach(entries, id: \.id) { item in
                                    CatalogLink(model: model, account: account, item: item) {
                                        MediaCard(model: model, account: account, item: item, ratio: ratio, showProgress: showProgress)
                                            .frame(width: ratio < 1 ? 128 : 220)
                                    }
                                }
                            }.padding(.horizontal, 20)
                        }.scrollIndicators(.hidden)
                    }
                }
            }
        }
    }

    private func reload() async {
        async let libraries = fetch { try await model.client.libraries(for: account) }
        async let resume = fetch { try await model.client.resume(for: account) }
        async let recent = fetch { try await model.client.recent(for: account) }
        let fresh = await HomeContent(libraries: libraries, resume: resume, recent: recent)
        if !Task.isCancelled { home = fresh }
    }

    private func fetch(_ load: () async throws -> [MediaItem]) async -> Shelf {
        do {
            return .loaded(try await load())
        } catch {
            model.handle(error, account: account)
            return .failed(arcMessage(error))
        }
    }

    private enum Shelf { case loading, loaded([MediaItem]), failed(String) }
    private struct HomeContent {
        var libraries = Shelf.loading
        var resume = Shelf.loading
        var recent = Shelf.loading
    }
}

struct LibrariesView: View {
    let model: AppModel
    let account: JellyfinAccount
    @State private var libraries: [MediaItem]?
    @State private var issue: String?

    var body: some View {
        Group {
            if let issue {
                LoadProblem(message: issue) { Task { await load() } }
            } else if let libraries {
                List {
                    Section {
                        ForEach(libraries, id: \.id) { item in
                            NavigationLink {
                                DirectoryView(model: model, account: account, folder: item)
                            } label: {
                                MediaRow(model: model, account: account, item: item)
                            }
                        }
                        NavigationLink {
                            DirectoryView(model: model, account: account, folder: nil)
                        } label: {
                            Label("搜索所有媒体", systemImage: "magnifyingglass")
                        }
                    }
                    if libraries.isEmpty {
                        Text("此账号暂无可访问的媒体库").foregroundStyle(.secondary)
                    }
                }.refreshable { await load() }
            } else {
                ProgressView("正在载入媒体库")
            }
        }
        .navigationTitle("媒体库")
        .task { await load() }
    }

    private func load() async {
        issue = nil
        do {
            let entries = try await model.client.libraries(for: account)
            try Task.checkCancellation()
            libraries = entries
        } catch where !Task.isCancelled {
            model.handle(error, account: account)
            issue = arcMessage(error)
        } catch {}
    }
}

struct CatalogLink<LabelContent: View>: View {
    let model: AppModel
    let account: JellyfinAccount
    let item: MediaItem
    @ViewBuilder let label: () -> LabelContent

    var body: some View {
        NavigationLink {
            if item.isFolder {
                DirectoryView(model: model, account: account, folder: item)
            } else {
                MediaDetailsView(model: model, account: account, initial: item)
            }
        } label: {
            label()
        }.buttonStyle(.plain)
    }
}

struct MediaCard: View {
    let model: AppModel
    let account: JellyfinAccount
    let item: MediaItem
    let ratio: CGFloat
    var showProgress = false

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            MediaArtwork(model: model, account: account, item: item, ratio: ratio)
                .overlay(alignment: .bottom) {
                    if showProgress, let position = item.positionTicks, let total = item.runtimeTicks, total > 0 {
                        ProgressView(value: min(1, max(0, Double(position) / Double(total))))
                            .padding(.horizontal, 10).padding(.bottom, 6)
                            .accessibilityLabel("观看进度")
                    }
                }
            Text(item.name).font(.subheadline.weight(.medium)).lineLimit(2)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct MediaRow: View {
    let model: AppModel
    let account: JellyfinAccount
    let item: MediaItem

    var body: some View {
        HStack(spacing: 12) {
            MediaArtwork(model: model, account: account, item: item, width: 160).frame(width: 64)
            VStack(alignment: .leading, spacing: 4) {
                Text(item.name).font(.body).lineLimit(2)
                if let subtitle = item.subtitle { Text(subtitle).font(.footnote).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 0)
            if item.isFolder {
                Image(systemName: "chevron.forward").font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary).accessibilityHidden(true)
            }
        }.contentShape(Rectangle())
    }
}
