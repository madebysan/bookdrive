import CoreData

/// Reconciles a Drive listing with the books stored for one library.
///
/// Pure data work: no network, no UI state, no saving of the context.
/// `LibraryViewModel.performSync` lists Drive, calls `reconcile`, saves, and then starts enrichment. Keeping the diff
/// here means it can be exercised in tests with fixture `DriveItem`s.
enum LibrarySync {

    /// Drive's name for the top level, which is a different folder for every account
    static let rootFolderId = "root"

    /// Whether a listing of the top level comes from another account's Drive: the library has
    /// books, and none of them is there. Reconciling with it would remove them all. Any other
    /// folder has an ID of its own, so an emptied folder there is a real change.
    static func isFromAnotherDrive(
        _ driveResults: [(file: DriveItem, subfolder: String?)], library: Library, context: NSManagedObjectContext
    ) -> Bool {
        guard library.folderPath == rootFolderId else { return false }
        let request: NSFetchRequest<Book> = Book.fetchRequest()
        request.predicate = NSPredicate(format: "library == %@", library)
        let known = Set(((try? context.fetch(request)) ?? []).compactMap(\.driveFileId))
        return !known.isEmpty && known.isDisjoint(with: driveResults.map(\.file.id))
    }

    struct Outcome: Equatable {
        /// Entries in the Drive listing, including duplicates
        let listed: Int
        let added: Int
        let removed: Int
    }

    /// Creates a `Book` for each new Drive file, updates size and subfolder for files
    /// already known, deletes books whose file is no longer listed, and fills in a
    /// parsed title and author for books that predate filename parsing.
    ///
    /// The listening history of a deleted book is written to `archive` first, and put back
    /// when its file is listed again. If it cannot be written, the book stays for now.
    /// Call `archive.forgetRestored` once `context` is saved.
    ///
    /// Scoped to `library`: books of other libraries are never touched. Downloaded
    /// files on disk are not removed here. Does not save `context`.
    @discardableResult
    static func reconcile(
        driveResults: [(file: DriveItem, subfolder: String?)],
        library: Library,
        context: NSManagedObjectContext,
        archive: RemovedBookArchive = .shared
    ) -> Outcome {
        // Fetch existing books scoped to THIS library only
        let request: NSFetchRequest<Book> = Book.fetchRequest()
        request.predicate = NSPredicate(format: "library == %@", library)
        let existingBooks = (try? context.fetch(request)) ?? []
        var booksByDriveId: [String: Book] = [:]
        for book in existingBooks {
            if let driveId = book.driveFileId {
                booksByDriveId[driveId] = book
            }
        }

        // Add new files, update existing
        var seenIds = Set<String>()
        var listedBooks: [RemovedBookArchive.ListedBook] = []
        var newBooks = 0
        for (file, subfolder) in driveResults {
            // Drive can list the same file twice when it has several parents
            guard !seenIds.contains(file.id) else { continue }
            seenIds.insert(file.id)

            let listedBook: Book
            if let existing = booksByDriveId[file.id] {
                listedBook = existing
                // Update file size if it changed
                if let size = file.size, existing.fileSize != size {
                    existing.fileSize = size
                }
                // Update subfolder name (may change if file was moved)
                if existing.subfolderName != subfolder {
                    existing.subfolderName = subfolder
                }
            } else {
                // New book — create Core Data entity
                let book = Book(context: context)
                book.id = UUID()
                book.driveFileId = file.id
                book.filePath = file.name       // relative filename
                book.fileSize = file.size ?? 0
                book.fileModDate = file.modifiedTime
                book.isDownloaded = false
                book.addedDate = Date()
                book.subfolderName = subfolder
                book.library = library

                // Parse the filename right away so every book has a title and author
                // before any network work happens.
                let parsed = MetadataExtractor.parseFilename(file.name)
                book.title = parsed.title
                book.author = parsed.author
                book.metadataLoaded = true
                newBooks += 1
                listedBook = book
            }
            listedBooks.append(.init(book: listedBook, driveFileId: file.id, fileName: file.name, folderPath: file.folderPath, parentId: file.parentId))
        }

        // Remove books that no longer exist in Drive (but keep downloaded files)
        var missingBooks = existingBooks.filter { book in
            book.driveFileId.map { !seenIds.contains($0) } ?? false
        }
        do {
            try archive.update(removed: missingBooks, listed: listedBooks, folderId: library.folderPath ?? "")
        } catch {
            print("[Shelf] Could not store the history of removed books: \(error.localizedDescription)")
            missingBooks.removeAll { $0.hasListeningHistory }
        }
        for book in missingBooks { context.delete(book) }

        // Older books that never went through filename parsing
        for book in existingBooks where !book.metadataLoaded {
            if let name = book.filePath {
                let parsed = MetadataExtractor.parseFilename(name)
                if book.title == nil { book.title = parsed.title }
                if book.author == nil { book.author = parsed.author }
            }
            book.metadataLoaded = true
        }

        return Outcome(listed: driveResults.count, added: newBooks, removed: missingBooks.count)
    }
}
