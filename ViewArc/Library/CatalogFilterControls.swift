import SwiftUI
import ViewArcCore

struct CatalogVideoFilterPills: View {
    @Binding var filters: CatalogVideoFilter
    var showsFavorite = false

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 6) {
                ArcFilterPill(title: "全部", selected: filters == CatalogVideoFilter()) {
                    filters = CatalogVideoFilter()
                }
                ArcFilterPill(title: "VR", selected: filters.vr) { filters.vr.toggle() }
                ArcFilterPill(title: "4K · 8K", selected: filters.highResolution) { filters.highResolution.toggle() }
                ArcFilterPill(title: "有字幕", selected: filters.subtitles) { filters.subtitles.toggle() }
                ArcFilterPill(title: "未观看", selected: filters.unwatched) { filters.unwatched.toggle() }
                if showsFavorite {
                    ArcFilterPill(title: "已收藏", selected: filters.favorite) { filters.favorite.toggle() }
                }
            }.scrollTargetLayout()
        }
        .scrollTargetBehavior(.viewAligned(limitBehavior: .never))
        .scrollIndicators(.hidden)
    }
}

struct CatalogSortMenu: View {
    @Binding var sort: MediaSort
    var allowsRelevance = false
    var iconOnly = false

    var body: some View {
        Menu {
            Picker("排序", selection: $sort) {
                if allowsRelevance { Text("相关度").tag(MediaSort.serverDefault) }
                ForEach(MediaSort.catalogChoices, id: \.self) { option in
                    Text(option.searchTitle).tag(option)
                }
            }
        } label: {
            if iconOnly {
                Label("排序", systemImage: "arrow.up.arrow.down").labelStyle(.iconOnly)
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            } else {
                Label("排序", systemImage: "arrow.up.arrow.down")
            }
        }
    }
}
