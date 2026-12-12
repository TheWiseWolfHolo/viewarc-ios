import Foundation
import Observation
import ViewArcCore

/// 播放线程只提交已确认的位置。网络慢时，下一次打开仍能读到刚刚退出的位置。
@MainActor @Observable
final class ViewingHistory {
    struct Entry: Codable {
        let revision: UUID
        let parentID: String?
        let saved: Date
        let report: PlaybackReport
        let summary: Data?
        let completed: Bool
    }

    private(set) var unfinished: [MediaItem] = []
    private var ended: Set<String> = []

    func completed(_ item: MediaItem) -> Bool { ended.contains(item.id) }

    private func show(_ entry: Entry) {
        let id = entry.report.itemId
        unfinished.removeAll { $0.id == id }
        if entry.completed { ended.insert(id); return }
        ended.remove(id)
        guard entry.report.positionTicks > 0, let data = entry.summary,
              let item = try? JSONDecoder().decode(MediaItem.self, from: data), item.id == id else { return }
        unfinished.insert(item, at: 0)
    }

    private(set) var issue: String?
    private(set) var lane = PlaybackReportLane()
    private var records: [String: Entry] = [:]
    private var failures: Set<String> = []
    private var retrying: Set<UUID> = []
    private var storageKey: String?
    var hasPending: Bool { !failures.isEmpty }

    private func key(_ profile: AccountProfile) -> String {
        "viewarc.watch.pending.v1." + AppModel.preferenceID(profile.id)
    }

    func restore(_ account: JellyfinAccount, userData: UserDataStore) {
        deactivate()
        storageKey = key(account.profile)
        guard let storageKey, let data = UserDefaults.standard.data(forKey: storageKey) else { return }
        do {
            records = try JSONDecoder().decode([String: Entry].self, from: data)
            for entry in records.values.sorted(by: { $0.saved < $1.saved }) {
                show(entry)
                userData.recordPlaybackPosition(entry.report.positionTicks, itemID: entry.report.itemId, account: account)
            }
            failures = Set(records.keys)
            updateIssue()
        } catch {
            self.storageKey = nil
            issue = "无法读取上次的观看记录，已保留原数据。"
        }
    }

    func deactivate() {
        lane = PlaybackReportLane()
        storageKey = nil
        records.removeAll()
        ended.removeAll()
        unfinished.removeAll()
        failures.removeAll()
        retrying.removeAll()
        issue = nil
    }

    func forget(_ profile: AccountProfile) {
        UserDefaults.standard.removeObject(forKey: key(profile))
        if storageKey == key(profile) { deactivate() }
    }

    func discard(_ item: String) {
        unfinished.removeAll { $0.id == item }
        ended.remove(item)
        if failures.remove(item) != nil { updateIssue() }
        if records.removeValue(forKey: item) != nil { save() }
    }

    func capture(_ entry: Entry, stopping: Bool) {
        if stopping { show(entry) }
        let item = entry.report.itemId
        if failures.remove(item) != nil { updateIssue() }
        records[item] = entry
        save()
    }

    func finish(_ entry: Entry, account: JellyfinAccount, model: AppModel, error: Error?) {
        let item = entry.report.itemId
        guard model.isCurrent(account), records[item]?.revision == entry.revision else { return }
        if let error {
            failures.insert(item)
            updateIssue()
            model.handle(error, account: account)
        } else {
            discard(item)
            model.confirmPlaybackReport(account: account, itemID: item, parentID: entry.parentID)
        }
    }

    func retry(for account: JellyfinAccount, model: AppModel) async {
        let pending = failures.compactMap { records[$0] }.sorted { $0.saved < $1.saved }
        for entry in pending {
            let item = entry.report.itemId
            guard model.isCurrent(account), records[item]?.revision == entry.revision,
                  retrying.insert(entry.revision).inserted else { continue }
            defer { retrying.remove(entry.revision) }
            // 先核对另一台设备是否已经更新过本片，不在网络队列里阻塞新的播放。
            do {
                let remote = try await model.client.item(for: account, id: item)
                guard remote.id == item, model.isCurrent(account), records[item]?.revision == entry.revision else { continue }
                if let value = remote.userData?.lastPlayedDate,
                   let date = (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(value))
                    ?? (try? Date.ISO8601FormatStyle().parse(value)), date > entry.saved {
                    finish(entry, account: account, model: model, error: nil)
                    model.userData.reconcile(remote, account: account, since: model.userData.revision)
                    model.catalogCache.storeItem(remote, for: account.profile)
                    continue
                }
            } catch {
                finish(entry, account: account, model: model, error: error)
                continue
            }
            await lane.enqueue(stopping: true) { [self] in
                guard model.isCurrent(account), records[item]?.revision == entry.revision else { return }
                do {
                    try await model.client.reportPlayback(for: account, event: .stop, report: entry.report)
                    finish(entry, account: account, model: model, error: nil)
                } catch {
                    finish(entry, account: account, model: model, error: error)
                }
            }.value
        }
    }

    func dismissIssue() { issue = nil }

    private func updateIssue() {
        issue = failures.isEmpty ? nil : "有 \(failures.count) 条观看记录尚未同步。"
    }

    private func save() {
        guard let storageKey else { return }
        if records.isEmpty { UserDefaults.standard.removeObject(forKey: storageKey); return }
        do { UserDefaults.standard.set(try JSONEncoder().encode(records), forKey: storageKey) }
        catch { issue = "无法保存本机观看记录。" }
    }
}

@MainActor
final class ViewingSession {
    private let model: AppModel
    private let account: JellyfinAccount
    private let itemID: String
    private let summary: Data?
    private let mediaKey: String
    private let parentID: String?
    private let route: PlaybackRoute
    private let lane: PlaybackReportLane
    private var lastStop: ViewingHistory.Entry?
    private var canSeek = false

    init(model: AppModel, account: JellyfinAccount, item: MediaItem, parentID: String?, route: PlaybackRoute) {
        self.model = model
        self.account = account
        self.itemID = item.id
        self.summary = CatalogSnapshotCache.playbackSummary(item)
        self.mediaKey = AppModel.preferenceID(account.profile.id + "/" + item.id)
        self.parentID = parentID
        self.route = route
        self.lane = model.history.lane
    }

    private var valid: Bool { model.isCurrent(account) && model.history.lane === lane }

    func capture(_ event: PlaybackEvent, seekable: Bool) {
        guard valid else { return }
        canSeek = seekable
        if case .started = event {
            lastStop = nil
            ViewingChoices.rememberVersion(route.source, media: mediaKey)
        }
        let stopping: Bool
        let completed: Bool
        if case let .stopped(_, _, _, finished) = event { stopping = true; completed = finished }
        else { stopping = false; completed = false }
        let record = ViewingHistory.Entry(revision: UUID(), parentID: parentID, saved: Date(),
                                          report: payload(event, paused: true), summary: summary, completed: completed)
        model.history.capture(record, stopping: stopping)
        if stopping {
            lastStop = record
            model.refreshAfterPlayback(account: account, itemID: itemID, parentID: parentID,
                                       positionTicks: record.report.positionTicks)
        }
    }

    private func payload(_ event: PlaybackEvent, paused: Bool) -> PlaybackReport {
        let time: Double
        let selection: PlaybackTrackSelection
        switch event {
        case let .started(seconds, _, tracks), let .progress(seconds, _, tracks, _),
             let .stopped(seconds, tracks, _, _):
            time = seconds
            selection = tracks
        }
        return PlaybackReport(itemId: itemID, route: route, positionTicks: PlaybackAttempt.ticks(time),
                              isPaused: paused, actualTracks: selection, failed: false, canSeek: canSeek)
    }

    func send(_ event: PlaybackEvent) async {
        guard valid else { return }
        let kind: ViewArcCore.PlaybackEvent
        let paused: Bool
        switch event {
        case .started(_, let value, _): kind = .start; paused = value
        case .progress(_, let value, _, _):
            guard lastStop == nil else { return }
            kind = .progress
            paused = value
        case .stopped: kind = .stop; paused = true
        }
        do {
            try await model.client.reportPlayback(for: account, event: kind, report: payload(event, paused: paused))
            if valid, kind == .stop, let lastStop {
                model.history.finish(lastStop, account: account, model: model, error: nil)
            }
        } catch {
            guard valid else { return }
            if kind == .stop, let lastStop {
                model.history.finish(lastStop, account: account, model: model, error: error)
            } else {
                model.handle(error, account: account)
            }
        }
    }
}
