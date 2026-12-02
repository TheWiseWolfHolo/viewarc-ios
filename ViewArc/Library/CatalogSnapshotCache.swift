import Foundation
import ViewArcCore

struct CatalogSnapshot<Value> {
    let value: Value
    let isFresh: Bool
}

@MainActor
final class CatalogSnapshotCache {
    enum Shelf: Hashable { case libraries, resume, recent }

    struct Directory {
        let items: [MediaItem]
        let offset: Int?
        let invalidItemCount: Int
    }

    private enum Scope: Hashable {
        case shelf(Shelf)
        case directory(parent: String?, query: String, sort: MediaSort)
        case item(String)
    }

    private struct Key: Hashable {
        let account: String
        let scope: Scope
    }

    private struct Entry {
        let value: Any
        let saved: ContinuousClock.Instant
        var invalidated = false
    }

    private let clock = ContinuousClock()
    private var entries: [Key: Entry] = [:]

    func shelf(_ shelf: Shelf, for account: AccountProfile) -> CatalogSnapshot<[MediaItem]>? {
        read(.shelf(shelf), for: account)
    }

    func storeShelf(_ items: [MediaItem], _ shelf: Shelf, for account: AccountProfile) {
        if items.count <= 600 { write(items, scope: .shelf(shelf), for: account) }
    }

    func directory(for account: AccountProfile, parentID: String?, query: String, sort: MediaSort)
        -> CatalogSnapshot<Directory>? {
        read(directoryScope(parentID: parentID, query: query, sort: sort), for: account)
    }

    func storeDirectory(_ directory: Directory, for account: AccountProfile, parentID: String?, query: String, sort: MediaSort) {
        // A capped snapshot must retain the matching offset, so keep the last complete one.
        if directory.items.count <= 600 {
            write(directory, scope: directoryScope(parentID: parentID, query: query, sort: sort), for: account)
        }
    }

    func item(for account: AccountProfile, id: String) -> CatalogSnapshot<MediaItem>? {
        read(.item(AppModel.preferenceID(id)), for: account)
    }

    func storeItem(_ item: MediaItem, for account: AccountProfile) {
        write(item, scope: .item(AppModel.preferenceID(item.id)), for: account)
    }

    func invalidatePlayback(for account: AccountProfile, itemID: String) {
        let id = AppModel.preferenceID(account.id)
        entries[Key(account: id, scope: .shelf(.resume))]?.invalidated = true
        entries[Key(account: id, scope: .item(AppModel.preferenceID(itemID)))]?.invalidated = true
    }

    func remove(for account: AccountProfile) {
        let id = AppModel.preferenceID(account.id)
        entries = entries.filter { $0.key.account != id }
    }

    private func directoryScope(parentID: String?, query: String, sort: MediaSort) -> Scope {
        .directory(parent: parentID.map(AppModel.preferenceID), query: AppModel.preferenceID(query), sort: sort)
    }

    private func read<Value>(_ scope: Scope, for account: AccountProfile) -> CatalogSnapshot<Value>? {
        let key = Key(account: AppModel.preferenceID(account.id), scope: scope)
        guard let entry = entries[key], let value = entry.value as? Value else { return nil }
        return CatalogSnapshot(value: value, isFresh: !entry.invalidated && entry.saved.duration(to: clock.now) < .seconds(120))
    }

    private func write<Value>(_ value: Value, scope: Scope, for account: AccountProfile) {
        let id = AppModel.preferenceID(account.id)
        entries[Key(account: id, scope: scope)] = Entry(value: value, saved: clock.now)
        let scoped = entries.filter { $0.key.account == id }
        if scoped.count > 16, let oldest = scoped.min(by: { $0.value.saved < $1.value.saved }) {
            entries.removeValue(forKey: oldest.key)
        }
        if entries.count > 48, let oldest = entries.min(by: { $0.value.saved < $1.value.saved }) {
            entries.removeValue(forKey: oldest.key)
        }
    }
}
