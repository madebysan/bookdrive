import CoreData
import Foundation

/// Remembers the listening history of books that a sync removed, so it can be put back
/// when the file returns to Drive or is replaced by a new copy of the same recording.
///
/// A small JSON file on this device. It is not part of the Core Data store and does not sync.
struct RemovedBookArchive {

    static let shared = RemovedBookArchive(
        url: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("RemovedBooks.json")
    )

    let url: URL
    /// The oldest entries are dropped beyond this many bytes; room for thousands of books
    var sizeLimit = 2_000_000
    /// How long after a removal a new file with the same name still counts as its replacement
    private static let replacementPeriod: TimeInterval = 7 * 24 * 60 * 60
    /// Seconds that the length of a recording may change when it is encoded again
    fileprivate static let lengthTolerance = 2.0

    struct Contents: Codable, Equatable {
        var entries: [Entry] = []
        /// Where each file was at the last sync, by library folder and Drive ID. A book only
        /// stores its first file name and its nearest folder, and many books have a "CD1".
        var places: [String: [String: Place]] = [:]
    }

    struct Place: Codable, Hashable {
        /// Current name in Drive
        let fileName: String
        /// Folder names from the library's folder down. Nil if another folder has the same path.
        var folderPath: [String]?
        /// Drive ID of the folder, stored only when the path does not tell folders apart
        var parentId: String?
    }

    struct Entry: Codable, Equatable {
        /// Drive folder of the library the book was in
        let folderId: String
        let driveFileId: String
        /// Nil if not known, or if another folder has got the same path since
        var place: Place?
        let playbackPosition: Double
        let isCompleted: Bool
        let lastPlayedDate: Date?
        var bookmarks: [ProgressExporter.BookmarkData]
        var removedDate: Date
        /// Drive ID of the replacement file that was given this history
        var movedTo: String?
        /// `Book.id` of the removed book, unless the history of several books was combined
        var bookId: UUID?
        /// What is known about the recording; nil in entries from earlier versions
        var fileSize: Int64?
        var duration: Double?
    }

    /// A book that is in the current Drive listing, with its name and folder there
    struct ListedBook {
        let book: Book
        let driveFileId: String
        let fileName: String
        let folderPath: [String]?
        /// Drive ID of the folder
        let parentId: String?
    }

    // MARK: - Sync

    /// Stores the history of `removed` and puts stored history back on listed books that
    /// have none of their own. Throws, having changed nothing, if the file cannot be read
    /// or written; the caller must then keep the books that have history.
    ///
    /// Entries stay in the file until `forgetRestored`, so nothing is lost if the app quits
    /// before the sync is saved.
    func update(removed: [Book], listed: [ListedBook], folderId: String) throws {
        let stored = try load()
        var contents = stored

        // If the book itself is still here, the sync that removed it was never saved. The user
        // may have changed the book since, so its old entry no longer counts.
        let present = Set((removed + listed.map(\.book)).compactMap(\.id))
        contents.entries.removeAll { $0.bookId.map(present.contains) ?? false }

        // Falls back to the place noted by an earlier removal that was never saved
        let earlierPlaces = Dictionary(stored.entries.filter { $0.folderId == folderId }.compactMap { entry in
            entry.place.map { (entry.driveFileId, $0) }
        }) { first, _ in first }
        let lastPlaces = (stored.places[folderId] ?? [:]).merging(earlierPlaces) { listed, _ in listed }
        for entry in newEntries(for: removed, folderId: folderId, places: lastPlaces) {
            // Two libraries can have the same folder; the place that was played last counts
            let known = contents.entries.filter { $0.folderId == folderId && $0.driveFileId == entry.driveFileId }
            contents.entries.removeAll { $0.folderId == folderId && $0.driveFileId == entry.driveFileId }
            var latest = Self.latest(of: [entry] + known) ?? entry
            if !known.isEmpty { latest.bookId = nil }
            contents.entries.append(latest)
        }

        // Drive allows two folders with the same name. Those are told apart by their Drive ID,
        // also after one of the folders is gone.
        let sharedPaths = Set(Dictionary(grouping: listed, by: \.folderPath)
            .filter { Set($0.value.map(\.parentId)).count > 1 }.keys.compactMap { $0 })
        for index in contents.entries.indices where contents.entries[index].folderId == folderId {
            if let path = contents.entries[index].place?.folderPath, sharedPaths.contains(path) {
                contents.entries[index].place = nil
            }
        }
        let places = Dictionary(listed.compactMap { item -> (String, Place)? in
            guard let folderPath = item.folderPath else { return nil }
            guard sharedPaths.contains(folderPath) else {
                return (item.driveFileId, Place(fileName: item.fileName, folderPath: folderPath))
            }
            return item.parentId.map { (item.driveFileId, Place(fileName: item.fileName, parentId: $0)) }
        }) { first, _ in first }
        contents.places[folderId] = places.isEmpty ? nil : places

        let restorations = matchEntries(&contents.entries, to: listed, places: places, folderId: folderId)
        if contents != stored { try save(contents, folderId: folderId) }
        for (book, entry) in restorations { entry.restore(to: book) }
    }

    /// Looks again for replaced files, once the length of new files has been read. Uses the
    /// places noted at the last sync. Save and call `forgetRestored` afterwards, as for a sync.
    func restoreReplacements(in library: Library, context: NSManagedObjectContext) throws {
        let folderId = library.folderPath ?? ""
        let stored = try load()
        guard let places = stored.places[folderId], stored.entries.contains(where: { $0.folderId == folderId }) else { return }

        let request: NSFetchRequest<Book> = Book.fetchRequest()
        request.predicate = NSPredicate(format: "library == %@", library)
        let listed = try context.fetch(request).compactMap { book -> ListedBook? in
            guard let driveFileId = book.driveFileId, let place = places[driveFileId] else { return nil }
            return ListedBook(book: book, driveFileId: driveFileId, fileName: place.fileName, folderPath: place.folderPath, parentId: place.parentId)
        }
        var contents = stored
        let restorations = matchEntries(&contents.entries, to: listed, places: places, folderId: folderId)
        if contents != stored { try save(contents, folderId: folderId) }
        for (book, entry) in restorations { entry.restore(to: book) }
    }

    /// Drops the entries whose history is now safely stored in a book of `library`. Call this
    /// right after saving a sync. A book's history is then put back only once, so it cannot
    /// undo what the user changes later.
    func forgetRestored(in library: Library, context: NSManagedObjectContext) throws {
        var contents = try load()
        let folderId = library.folderPath ?? ""
        let driveIds = contents.entries.filter { $0.folderId == folderId }.map(\.currentDriveId)
        guard !driveIds.isEmpty else { return }

        let request: NSFetchRequest<Book> = Book.fetchRequest()
        request.predicate = NSPredicate(format: "library == %@ AND driveFileId IN %@", library, driveIds)
        let savedIds = Set(try context.fetch(request).filter {
            !$0.objectID.isTemporaryID && !$0.hasChanges && $0.hasListeningHistory
        }.compactMap(\.driveFileId))
        guard !savedIds.isEmpty else { return }

        contents.entries.removeAll { $0.folderId == folderId && savedIds.contains($0.currentDriveId) }
        try save(contents, folderId: folderId)
    }

    /// One entry per Drive file; if duplicates of a book exist, the last played one counts
    private func newEntries(for removed: [Book], folderId: String, places: [String: Place]) -> [Entry] {
        let now = Date()
        var entries: [String: Entry] = [:]
        for book in removed where book.hasListeningHistory {
            guard let driveFileId = book.driveFileId else { continue }
            let entry = Entry(book: book, driveFileId: driveFileId, folderId: folderId, place: places[driveFileId], removedDate: now)
            if let other = entries[driveFileId], !entry.isNewer(than: other) { continue }
            entries[driveFileId] = entry
        }
        return Array(entries.values)
    }

    /// Pairs listed books that have no history with the entry that belongs to them:
    /// the same Drive file, or else a new copy of the same recording. That is a file with the
    /// same name in the same folder, when only one recently removed book and only one listed
    /// file qualify, that also has the same length or size (see `isSameRecording`). Without
    /// that proof it may be another book, and nothing is handed on. A finished book is not
    /// handed on by name, because the new file is more likely the next book.
    private func matchEntries(_ entries: inout [Entry], to listed: [ListedBook], places: [String: Place], folderId: String) -> [(Book, Entry)] {
        let now = Date()
        let listedIds = Set(listed.map(\.driveFileId)).union(places.keys)
        let listedPerPlace = Dictionary(grouping: places.values) { $0 }
        let entriesById = Dictionary(grouping: entries, by: \.driveFileId)
        let indicesByPlace = Dictionary(grouping: entries.indices.filter { entries[$0].folderId == folderId }) { entries[$0].place }
        let newBooks = listed.filter { $0.book.objectID.isTemporaryID && entriesById[$0.driveFileId] != nil }
        let elsewhere = historyInOtherLibraries(of: newBooks, folderId: folderId)

        var result: [(Book, Entry)] = []
        for item in listed {
            let sameFile = entriesById[item.driveFileId] ?? []
            // A book that is new here may be known from another library
            if !sameFile.isEmpty, item.book.objectID.isTemporaryID || sameFile.contains(where: { $0.folderId == folderId }) {
                if !item.book.hasListeningHistory, let entry = Self.latest(of: sameFile + (elsewhere[item.driveFileId] ?? [])) {
                    result.append((item.book, entry))
                }
                continue
            }

            guard let place = places[item.driveFileId], listedPerPlace[place]?.count == 1 else { continue }
            // The entry may be from when another folder had the same path
            let sameFolder = item.parentId.map { Place(fileName: item.fileName, parentId: $0) }
            let candidates = Set([place, sameFolder ?? place]).flatMap { indicesByPlace[$0] ?? [] }.filter { index in
                let entry = entries[index]
                return !listedIds.contains(entry.driveFileId)
                    && now.timeIntervalSince(entry.removedDate) <= Self.replacementPeriod
                    && (entry.movedTo == nil || entry.movedTo == item.driveFileId)
            }
            guard candidates.count == 1, !entries[candidates[0]].isCompleted, !item.book.hasListeningHistory,
                  entries[candidates[0]].isSameRecording(as: item.book) else { continue }
            entries[candidates[0]].movedTo = item.driveFileId
            result.append((item.book, entries[candidates[0]]))
        }
        return result
    }

    /// What other libraries still hold for the same Drive files. A file that moved between
    /// libraries stays in the old one until that one syncs, and may have been played there since.
    private func historyInOtherLibraries(of listed: [ListedBook], folderId: String) -> [String: [Entry]] {
        guard let context = listed.first?.book.managedObjectContext else { return [:] }
        let request: NSFetchRequest<Book> = Book.fetchRequest()
        request.predicate = NSPredicate(format: "driveFileId IN %@", listed.map(\.driveFileId))
        let now = Date()
        let entries = ((try? context.fetch(request)) ?? []).compactMap { book -> Entry? in
            guard book.hasListeningHistory, let driveFileId = book.driveFileId,
                  let library = book.library?.folderPath, library != folderId else { return nil }
            return Entry(book: book, driveFileId: driveFileId, folderId: library, place: nil, removedDate: now)
        }
        return Dictionary(grouping: entries, by: \.driveFileId)
    }

    /// The last played entry, with the bookmarks that only the others have
    private static func latest(of entries: [Entry]) -> Entry? {
        let sorted = entries.sorted { $0.isNewer(than: $1) }
        guard var latest = sorted.first else { return nil }
        for bookmark in sorted.dropFirst().flatMap(\.bookmarks)
        where !latest.bookmarks.contains(where: { $0.timestamp == bookmark.timestamp }) {
            latest.bookmarks.append(bookmark)
        }
        return latest
    }

    // MARK: - File

    /// Drops everything about a library that the user removed
    func forgetLibrary(folderId: String) throws {
        let stored = try load()
        var contents = stored
        contents.entries.removeAll { $0.folderId == folderId }
        contents.places[folderId] = nil
        if contents != stored { try save(contents, folderId: folderId) }
    }

    /// Throws if the file exists but cannot be read right now. A damaged file counts as empty.
    func load() throws -> Contents {
        guard FileManager.default.fileExists(atPath: url.path) else { return Contents() }
        let data = try Data(contentsOf: url)
        return (try? JSONDecoder().decode(Contents.self, from: data)) ?? Contents()
    }

    /// `folderId` is the library being synced
    private func save(_ contents: Contents, folderId: String) throws {
        var kept = contents
        kept.entries.sort { $0.removedDate != $1.removedDate ? $0.removedDate > $1.removedDate : $0.isNewer(than: $1) }
        var data = try JSONEncoder().encode(kept)
        // History matters more than places, and this library's places more than those of others:
        // they are noted again when those sync. Without places, books are still recognised by Drive ID.
        var libraries = kept.places.keys.sorted { (kept.places[$0]?.count ?? 0, $0) < (kept.places[$1]?.count ?? 0, $1) }
        libraries.removeAll { $0 == folderId }
        libraries.insert(folderId, at: 0)
        while data.count > sizeLimit, let largest = libraries.popLast() {
            kept.places[largest] = nil
            data = try JSONEncoder().encode(kept)
        }
        while data.count > sizeLimit, !kept.entries.isEmpty {
            kept.entries.removeLast(max(1, kept.entries.count / 10))
            data = try JSONEncoder().encode(kept)
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Readable while the phone is locked, because a sync can finish in the background
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}

// MARK: - Books and entries

extension RemovedBookArchive.Entry {

    init(book: Book, driveFileId: String, folderId: String, place: RemovedBookArchive.Place?, removedDate: Date) {
        self.init(
            folderId: folderId,
            driveFileId: driveFileId,
            place: place,
            playbackPosition: book.playbackPosition,
            isCompleted: book.isCompleted,
            lastPlayedDate: book.lastPlayedDate,
            bookmarks: ProgressExporter.bookmarkData(for: book),
            removedDate: removedDate,
            bookId: book.id,
            fileSize: book.fileSize,
            duration: book.duration
        )
    }

    /// Whether the file of `book`, which has the same name, holds the same recording. Its length
    /// decides: encoding or tagging a file again keeps it, and two books rarely share it.
    /// Until both lengths have been read, only a file of exactly the same size is the same.
    func isSameRecording(as book: Book) -> Bool {
        if let duration, duration > 0, book.duration > 0 {
            return abs(duration - book.duration) <= RemovedBookArchive.lengthTolerance
        }
        guard let fileSize, fileSize > 0 else { return false }
        return fileSize == book.fileSize
    }

    /// The Drive file that holds this history now
    var currentDriveId: String { movedTo ?? driveFileId }

    /// Played later or, when that is equal, removed later
    func isNewer(than other: Self) -> Bool {
        let played = lastPlayedDate ?? .distantPast, otherPlayed = other.lastPlayedDate ?? .distantPast
        return played != otherPlayed ? played > otherPlayed : removedDate > other.removedDate
    }

    func restore(to book: Book) {
        guard let context = book.managedObjectContext else { return }
        book.playbackPosition = playbackPosition
        book.isCompleted = isCompleted
        book.lastPlayedDate = lastPlayedDate
        for data in bookmarks {
            ProgressExporter.insertBookmark(data, for: book, in: context)
        }
    }
}

extension Book {
    /// Whether the user has played, finished, or bookmarked this book
    var hasListeningHistory: Bool {
        playbackPosition > 0 || isCompleted || lastPlayedDate != nil || (bookmarks?.count ?? 0) > 0
    }
}
