import Foundation
import Observation
import ViewArcCore

struct PlaybackQueueItem: Identifiable, Hashable, Sendable {
    enum Kind: Hashable, Sendable {
        case part(index: Int, total: Int, movieTitle: String, sourceID: String?)
        case episode
    }
    let item: MediaItem
    let kind: Kind
    var id: String { item.id }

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

    static func parts(main: MediaItem, sourceID: String?, additional: [MediaItem]) -> [Self] {
        var identifiers = Set<String>()
        let items = ([main] + additional).filter { identifiers.insert($0.id).inserted }
        return items.enumerated().map { offset, item in
            Self(item: item, kind: .part(index: offset + 1, total: items.count, movieTitle: main.name,
                                         sourceID: offset == 0 ? sourceID : nil))
        }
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
    let items: [PlaybackQueueItem]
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

    private func adjacent(by offset: Int) -> PlaybackQueueItem? {
        guard let currentIndex, items.indices.contains(currentIndex + offset) else { return nil }
        return items[currentIndex + offset]
    }

    func activate(_ item: PlaybackQueueItem, open: @MainActor (PlaybackQueueItem) async -> Bool) async {
        cancelAutoAdvance()
        await transition(to: item, open: open)
    }

    private func transition(to item: PlaybackQueueItem, open: @MainActor (PlaybackQueueItem) async -> Bool) async {
        guard !isSwitching, !Task.isCancelled, let destination = items.firstIndex(where: { $0.id == item.id }),
              destination != currentIndex else { return }
        isSwitching = true
        defer { isSwitching = false }
        if await open(item), !Task.isCancelled { currentIndex = destination }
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
            await self.transition(to: next, open: open)
            self.countdown = nil
        }
    }

    func cancelAutoAdvance() {
        countdown?.cancel()
        countdown = nil
        secondsRemaining = nil
    }
}
