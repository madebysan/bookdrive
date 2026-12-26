import Foundation

/// Remembers which Google accounts each library was opened with, so that signing in with
/// another account does not show someone else's books.
///
/// Kept on this device and in the user's iCloud key-value store, by library ID. A library
/// with no account comes from a version that did not record one; it stays visible until it
/// has been synced, or until the account that was using it signs out.
struct LibraryAccounts {

    static let shared = LibraryAccounts(defaults: .standard, cloud: .default)

    let defaults: UserDefaults
    let cloud: NSUbiquitousKeyValueStore?
    private let key = "libraryAccounts"

    init(defaults: UserDefaults, cloud: NSUbiquitousKeyValueStore? = nil) {
        self.defaults = defaults
        self.cloud = cloud
    }

    func accounts(for libraryID: UUID?) -> Set<String> {
        guard let id = libraryID?.uuidString else { return [] }
        return Set(stored(in: defaults.dictionary(forKey: key), id: id))
            .union(stored(in: cloud?.dictionary(forKey: key), id: id))
    }

    /// Whether `account` may see and sync the library
    func mayOpen(_ libraryID: UUID?, account: String?) -> Bool {
        let owners = accounts(for: libraryID)
        return owners.isEmpty || account.map(owners.contains) ?? false
    }

    /// Records that `account` uses the library
    func add(_ account: String, to libraryID: UUID?) {
        guard let id = libraryID?.uuidString else { return }
        let owners = accounts(for: libraryID)
        guard !owners.contains(account) else { return }
        set(owners.union([account]).sorted(), id: id)
    }

    /// Drops the record of a library that was removed
    func forget(_ libraryID: UUID?) {
        guard let id = libraryID?.uuidString else { return }
        set(nil, id: id)
    }

    private func stored(in dictionary: [String: Any]?, id: String) -> [String] {
        dictionary?[id] as? [String] ?? []
    }

    private func set(_ owners: [String]?, id: String) {
        var local = defaults.dictionary(forKey: key) ?? [:]
        local[id] = owners
        defaults.set(local, forKey: key)
        if let cloud {
            var shared = cloud.dictionary(forKey: key) ?? [:]
            shared[id] = owners
            cloud.set(shared, forKey: key)
        }
    }
}
