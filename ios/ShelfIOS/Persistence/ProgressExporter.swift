import Foundation
import CoreData

/// Handles exporting and importing audiobook progress data as JSON
struct ProgressExporter {

    // MARK: - Codable Models

    struct ExportData: Codable {
        let exportDate: Date
        let version: String
        let books: [BookProgress]
    }

    struct BookProgress: Codable {
        /// Left out of the file when the book has none; files made before it existed don't have it
        var driveFileId: String?
        let filePath: String
        let playbackPosition: Double
        let lastPlayedDate: Date?
        let isCompleted: Bool
        let bookmarks: [BookmarkData]
    }

    struct BookmarkData: Codable, Equatable {
        let timestamp: Double
        let name: String
        let note: String?
        let createdDate: Date
    }

    struct ImportResult {
        let booksUpdated: Int
        let bookmarksCreated: Int
        let booksNotFound: Int
    }

    // MARK: - Export

    /// Exports all book progress and bookmarks to JSON data
    static func exportProgress(books: [Book]) -> Data? {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]

        let bookEntries: [BookProgress] = books.map { book in
            BookProgress(
                driveFileId: book.driveFileId,
                filePath: book.filePath ?? "",
                playbackPosition: book.playbackPosition,
                lastPlayedDate: book.lastPlayedDate,
                isCompleted: book.isCompleted,
                bookmarks: bookmarkData(for: book)
            )
        }

        let exportData = ExportData(
            exportDate: Date(),
            version: "1.0",
            books: bookEntries
        )

        return try? encoder.encode(exportData)
    }

    /// A book's bookmarks in playback order
    static func bookmarkData(for book: Book) -> [BookmarkData] {
        let bookmarkSet = book.bookmarks as? Set<Bookmark> ?? []
        return bookmarkSet
            .sorted { $0.timestamp < $1.timestamp }
            .map { bm in
                BookmarkData(
                    timestamp: bm.timestamp,
                    name: bm.name ?? "Bookmark",
                    note: bm.note,
                    createdDate: bm.createdDate ?? Date()
                )
            }
    }

    // MARK: - Import

    /// Imports progress data from JSON. Books are matched by Drive file ID, then by filePath
    /// when that name belongs to exactly one entry in the file and one Drive file in the store.
    static func importProgress(from data: Data, context: NSManagedObjectContext) -> ImportResult? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        guard let importData = try? decoder.decode(ExportData.self, from: data) else {
            return nil
        }

        let request: NSFetchRequest<Book> = Book.fetchRequest()
        guard let existingBooks = try? context.fetch(request) else { return nil }

        let matches = matchBooks(existingBooks, to: importData.books)

        var booksUpdated = 0
        var bookmarksCreated = 0
        var booksNotFound = 0

        for (entry, book) in zip(importData.books, matches) {
            guard let book else {
                booksNotFound += 1
                continue
            }

            book.playbackPosition = entry.playbackPosition
            book.lastPlayedDate = entry.lastPlayedDate
            book.isCompleted = entry.isCompleted
            booksUpdated += 1

            let existingBookmarks = (book.bookmarks as? Set<Bookmark>) ?? []
            let existingTimestamps = Set(existingBookmarks.map { $0.timestamp })

            for bmEntry in entry.bookmarks {
                if !existingTimestamps.contains(bmEntry.timestamp) {
                    insertBookmark(bmEntry, for: book, in: context)
                    bookmarksCreated += 1
                }
            }
        }

        if context.hasChanges {
            try? context.save()
        }

        return ImportResult(
            booksUpdated: booksUpdated,
            bookmarksCreated: bookmarksCreated,
            booksNotFound: booksNotFound
        )
    }

    static func insertBookmark(_ data: BookmarkData, for book: Book, in context: NSManagedObjectContext) {
        let bookmark = Bookmark(context: context)
        bookmark.id = UUID()
        bookmark.timestamp = data.timestamp
        bookmark.name = data.name
        bookmark.note = data.note
        bookmark.createdDate = data.createdDate
        bookmark.book = book
    }

    /// The book each entry belongs to, in entry order; nil when there is none or it is unclear
    private static func matchBooks(_ books: [Book], to entries: [BookProgress]) -> [Book?] {
        var booksByDriveId: [String: Book] = [:]
        for book in books {
            if let driveId = book.driveFileId { booksByDriveId[driveId] = book }
        }
        var matches = entries.map { entry in entry.driveFileId.flatMap { booksByDriveId[$0] } }

        let matchedDriveIds = Set(matches.compactMap { $0?.driveFileId })
        let booksByPath = Dictionary(grouping: books) { $0.filePath ?? "" }
        let entriesByPath = Dictionary(grouping: entries.indices) { entries[$0].filePath }

        for (path, indices) in entriesByPath where indices.count == 1 && matches[indices[0]] == nil {
            let candidates = booksByPath[path] ?? []
            // The same Drive file can be in two libraries; that is still one book
            let driveFiles = Set(candidates.map { $0.driveFileId ?? $0.objectID.uriRepresentation().absoluteString })
            if driveFiles.count == 1, driveFiles.isDisjoint(with: matchedDriveIds) { matches[indices[0]] = candidates.last }
        }
        return matches
    }
}
