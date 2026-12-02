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
    }

    struct Mutation {
        fileprivate let account: String
        fileprivate let item: String
        fileprivate let field: Field
        fileprivate let revision: UUID
        fileprivate let previous: Bool?
    }

    private var entries: [Key: Entry] = [:]

    func value(_ field: Field, item: MediaItem, account: JellyfinAccount) -> Bool {
        entries[Key(account: account.profile.id, item: item.id, field: field)]?.value
            ?? (field == .favorite ? item.isFavorite : item.isPlayed)
    }

    func begin(_ field: Field, value: Bool, item: String, account: String) -> Mutation? {
        let key = Key(account: account, item: item, field: field)
        guard entries[key]?.pending != true else { return nil }
        let mutation = Mutation(account: account, item: item, field: field, revision: UUID(), previous: entries[key]?.value)
        entries[key] = Entry(value: value, revision: mutation.revision, pending: true)
        return mutation
    }

    func finish(_ mutation: Mutation, value: Bool?) {
        let key = Key(account: mutation.account, item: mutation.item, field: mutation.field)
        guard let entry = entries[key], entry.pending, entry.revision == mutation.revision else { return }
        entries[key] = (value ?? mutation.previous).map { Entry(value: $0, revision: mutation.revision, pending: false) }
    }

    func invalidateWatched(item: String, account: String) {
        let key = Key(account: account, item: item, field: .watched)
        if entries[key]?.pending != true { entries.removeValue(forKey: key) }
    }

    func remove(account: String) { entries = entries.filter { $0.key.account != account } }
}
