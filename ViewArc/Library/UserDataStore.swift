import Foundation
import Observation
import ViewArcCore

@MainActor @Observable
final class UserDataStore {
    enum Field: Hashable { case favorite, watched }

    private struct Key: Hashable {
        let account: String
        let item: String
        let field: Field
    }

    private struct Entry {
        let value: Bool
        let revision: UUID
        let pending: Bool
        let updatedAt: Int
    }

    struct Mutation {
        fileprivate let account: String
        fileprivate let item: String
        fileprivate let field: Field
        fileprivate let revision: UUID
        fileprivate let previous: Bool?
    }

    private struct Position {
        let ticks: Int64
        var confirmedAt: Int?
    }

    private var entries: [Key: Entry] = [:]
    private var positions: [String: [String: Position]] = [:]
    private(set) var revision = 0

    func value(_ field: Field, item: MediaItem, account: JellyfinAccount) -> Bool {
        entries[Key(account: account.profile.id, item: item.id, field: field)]?.value
            ?? (field == .favorite ? item.isFavorite : item.isPlayed)
    }

    func isPending(_ field: Field, item: MediaItem, account: JellyfinAccount) -> Bool {
        entries[Key(account: account.profile.id, item: item.id, field: field)]?.pending == true
    }

    func positionTicks(for item: MediaItem, account: JellyfinAccount) -> Int64? {
        positions[account.profile.id]?[item.id]?.ticks ?? item.positionTicks
    }

    func recordPlaybackPosition(_ ticks: Int64, itemID: String, account: JellyfinAccount) {
        positions[account.profile.id, default: [:]][itemID] = Position(ticks: max(0, ticks), confirmedAt: nil)
    }

    func confirmPlaybackPosition(itemID: String, account: JellyfinAccount) {
        revision += 1
        positions[account.profile.id]?[itemID]?.confirmedAt = revision
    }

    func reconcile(_ item: MediaItem, account: JellyfinAccount, since fetchRevision: Int) {
        for field in [Field.favorite, .watched] {
            let key = Key(account: account.profile.id, item: item.id, field: field)
            guard let entry = entries[key], !entry.pending, entry.updatedAt <= fetchRevision else { continue }
            let fresh = field == .favorite ? item.userData?.isFavorite : item.userData?.played
            if let fresh, fresh != entry.value {
                entries[key] = Entry(value: fresh, revision: entry.revision, pending: false, updatedAt: fetchRevision)
            }
        }
        if let position = positions[account.profile.id]?[item.id],
           let confirmedAt = position.confirmedAt, confirmedAt <= fetchRevision, item.userData != nil {
            positions[account.profile.id]?.removeValue(forKey: item.id)
        }
    }

    func reconcile(_ items: [MediaItem], account: JellyfinAccount, since revision: Int) {
        for item in items { reconcile(item, account: account, since: revision) }
    }

    func begin(_ field: Field, value: Bool, item: String, account: String) -> Mutation? {
        let key = Key(account: account, item: item, field: field)
        guard entries[key]?.pending != true else { return nil }
        let mutation = Mutation(account: account, item: item, field: field, revision: UUID(), previous: entries[key]?.value)
        revision += 1
        entries[key] = Entry(value: value, revision: mutation.revision, pending: true, updatedAt: revision)
        return mutation
    }

    func finish(_ mutation: Mutation, value: Bool?) {
        let key = Key(account: mutation.account, item: mutation.item, field: mutation.field)
        guard let entry = entries[key], entry.pending, entry.revision == mutation.revision else { return }
        revision += 1
        entries[key] = (value ?? mutation.previous).map { Entry(value: $0, revision: mutation.revision, pending: false, updatedAt: revision) }
        if mutation.field == .watched, value == true {
            positions[mutation.account]?.removeValue(forKey: mutation.item)
        }
    }

    func invalidateWatched(item: String, account: String) {
        let key = Key(account: account, item: item, field: .watched)
        if entries[key]?.pending != true { entries.removeValue(forKey: key) }
    }

    func remove(account: String) {
        entries = entries.filter { $0.key.account != account }
        positions.removeValue(forKey: account)
    }
}
