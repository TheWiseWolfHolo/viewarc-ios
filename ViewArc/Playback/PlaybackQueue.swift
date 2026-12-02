import Foundation
import Observation
import ViewArcCore

struct PlaybackQueueItem: Identifiable, Hashable, Sendable {
    struct PartContext: Hashable, Sendable {
        let parent: MediaItem
        let partsItemID: String

        func tags(for item: MediaItem) -> [String] {
            var seen = Set<String>()
            return ((item.tags ?? []) + (parent.tags ?? [])).filter { seen.insert($0).inserted }
        }

        func contextNames(for item: MediaItem, displayTitle: String) -> [String] {
            var seen = Set<String>()
            return ([parent.name, displayTitle] + [item.subtitle].compactMap { $0 } + item.genres + parent.genres)
                .filter { seen.insert($0).inserted }
        }
    }

    enum Kind: Hashable, Sendable {
        case part(index: Int, total: Int, movieTitle: String, sourceID: String?)
        case episode
    }
    let item: MediaItem
    let kind: Kind
    var partContext: PartContext? = nil
    var id: String { item.id }
    var resumeSeconds: Double { Double(max(0, item.positionTicks ?? 0)) / 10_000_000 }

    func isSameMultipartTitle(as other: PartContext?) -> Bool {
        guard let partContext, let other else { return false }
        return partContext.parent.id == other.parent.id && partContext.partsItemID == other.partsItemID
    }

    var title: String {
        if case let .part(_, _, title, _) = kind { return title }
        return item.name
    }

    var sourceID: String? {
        if case let .part(_, _, _, sourceID) = kind { return sourceID }
        return nil
    }

    var subtitle: String? {
        switch kind {
        case let .part(index, total, _, _): "第 \(index) 段 / 共 \(total) 段"
        case .episode:
            if let season = item.parentIndexNumber, let episode = item.indexNumber {
                String(format: "S%02dE%02d", season, episode)
            } else if let episode = item.indexNumber { "第 \(episode) 集" }
            else { nil }
        }
    }

    static func parts(main: MediaItem, sourceID: String?, partsItemID: String? = nil, additional: [MediaItem]) -> [Self] {
        var identifiers = Set<String>()
        let items = ([main] + additional).filter { identifiers.insert($0.id).inserted }
        let context = PartContext(parent: main, partsItemID: partsItemID ?? main.id)
        return items.enumerated().map { offset, item in
            Self(item: item, kind: .part(index: offset + 1, total: items.count, movieTitle: main.name,
                                         sourceID: offset == 0 ? sourceID : nil), partContext: context)
        }
    }

    static func partsOwnerID(for item: MediaItem, sourceID: String?) -> String? {
        if let sourceID, let version = serverItemKey(sourceID), version != serverItemKey(item.id) { return sourceID }
        return (item.partCount ?? 1) > 1 ? item.id : nil
    }

    private static func serverItemKey(_ id: String) -> String? {
        guard id.utf8.count == 32 || UUID(uuidString: id) != nil else { return nil }
        let key = id.replacingOccurrences(of: "-", with: "").lowercased()
        guard key.utf8.count == 32, key.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        return key
    }

    static func replacingParts(in queue: [Self], for item: MediaItem, with parts: [Self]) -> [Self] {
        let groupIndex = queue.firstIndex { $0.id == item.id || $0.partContext?.parent.id == item.id }
        guard let groupIndex else { return parts.isEmpty ? queue : parts + queue }
        let end = queue[groupIndex...].firstIndex { $0.id != item.id && $0.partContext?.parent.id != item.id } ?? queue.endIndex
        let group = parts.isEmpty && item.kind == "Episode" ? [Self(item: item, kind: .episode)] : parts
        return Array(queue[..<groupIndex]) + group + Array(queue[end...])
    }

    static func episodes(_ episodes: [MediaItem]) -> [Self] {
        var identifiers = Set<String>()
        return episodes.filter { identifiers.insert($0.id).inserted }.sorted { lhs, rhs in
            let lhsSeason = lhs.parentIndexNumber ?? .max
            let rhsSeason = rhs.parentIndexNumber ?? .max
            if lhsSeason != rhsSeason { return lhsSeason < rhsSeason }
            let lhsIndex = lhs.indexNumber ?? .max
            let rhsIndex = rhs.indexNumber ?? .max
            if lhsIndex != rhsIndex { return lhsIndex < rhsIndex }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }.map { Self(item: $0, kind: .episode) }
    }
}

@MainActor
@Observable
final class PlaybackQueue {
    private(set) var items: [PlaybackQueueItem]
    private(set) var currentIndex: Int?
    private(set) var secondsRemaining: Int?
    private(set) var isSwitching = false
    @ObservationIgnored private var countdown: Task<Void, Never>?

    init(items: [PlaybackQueueItem], startingAt: String? = nil) {
        self.items = items
        currentIndex = items.firstIndex(where: { $0.id == startingAt }) ?? items.indices.first
    }

    var current: PlaybackQueueItem? { currentIndex.map { items[$0] } }
    var previous: PlaybackQueueItem? { adjacent(by: -1) }
    var next: PlaybackQueueItem? { adjacent(by: 1) }

    func replaceItems(_ items: [PlaybackQueueItem], keepingCurrentItemID: String) {
        let nextID = next?.id
        guard let index = items.firstIndex(where: { $0.id == keepingCurrentItemID }) else { return }
        self.items = items
        currentIndex = index
        if nextID != next?.id { cancelAutoAdvance() }
    }

    private func adjacent(by offset: Int) -> PlaybackQueueItem? {
        guard let currentIndex, items.indices.contains(currentIndex + offset) else { return nil }
        return items[currentIndex + offset]
    }

    func activate(_ item: PlaybackQueueItem, open: @MainActor (PlaybackQueueItem) async -> Bool) async {
        cancelAutoAdvance()
        await transition(to: item, open: open)
    }

    private func transition(to item: PlaybackQueueItem, open: @MainActor (PlaybackQueueItem) async -> Bool) async {
        guard !isSwitching, !Task.isCancelled, let destination = items.first(where: { $0.id == item.id }),
              destination.id != current?.id else { return }
        isSwitching = true
        defer { isSwitching = false }
        if await open(destination), !Task.isCancelled,
           let index = items.firstIndex(where: { $0.id == destination.id }) { currentIndex = index }
    }

    func scheduleAutoAdvance(partDelay: Int = 1, episodeDelay: Int = 5,
                             open: @escaping @MainActor (PlaybackQueueItem) async -> Bool) {
        cancelAutoAdvance()
        guard !isSwitching, let next else { return }
        let seconds: Int
        switch next.kind {
        case .part: seconds = min(max(partDelay, 0), 30)
        case .episode: seconds = min(max(episodeDelay, 0), 30)
        }
        secondsRemaining = seconds
        countdown = Task { [weak self] in
            if seconds > 0 {
                for remaining in stride(from: seconds - 1, through: 0, by: -1) {
                    do { try await Task.sleep(for: .seconds(1)) }
                    catch { return }
                    guard let self, !Task.isCancelled else { return }
                    self.secondsRemaining = remaining
                }
            }
            guard let self, !Task.isCancelled else { return }
            self.secondsRemaining = nil
            self.countdown = nil
            await self.transition(to: next, open: open)
        }
    }

    func cancelAutoAdvance() {
        countdown?.cancel()
        countdown = nil
        secondsRemaining = nil
    }
}
