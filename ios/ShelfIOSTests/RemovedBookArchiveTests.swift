import XCTest
import CoreData
@testable import ShelfIOS

/// A book that leaves the Drive listing and comes back keeps its place and bookmarks.
final class RemovedBookArchiveTests: XCTestCase {

    private var context: NSManagedObjectContext!
    private var library: Library!
    private var archive: RemovedBookArchive!

    override func setUp() {
        super.setUp()
        context = TestStore.makeContext()
        library = TestStore.makeLibrary(in: context)
        archive = RemovedBookArchive(url: FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString)/removed.json"))
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: archive.url.deletingLastPathComponent())
        super.tearDown()
    }

    /// Syncs a listing the way `LibraryViewModel` does. `folder` is a path such as "Dune/CD1";
    /// `parents` gives the Drive ID of a file's folder where that matters.
    private func sync(_ files: [(id: String, name: String, folder: String?)], parents: [String: String] = [:], in other: Library? = nil, save: Bool = true) throws {
        let library = other ?? library!
        LibrarySync.reconcile(
            driveResults: files.map {
                let path = $0.folder?.components(separatedBy: "/") ?? []
                let file = DriveItem(id: $0.id, name: $0.name, mimeType: "audio/mp4", size: 1_000, modifiedTime: nil, folderPath: path, parentId: parents[$0.id])
                return (file: file, subfolder: path.last)
            },
            library: library,
            context: context,
            archive: archive
        )
        guard save else { return }
        try context.save()
        try archive.forgetRestored(in: library, context: context)
    }

    private func book(_ driveId: String, in other: Library? = nil) -> Book? {
        let library = other ?? library!
        let request: NSFetchRequest<Book> = Book.fetchRequest()
        request.predicate = NSPredicate(format: "library == %@ AND driveFileId == %@", library, driveId)
        return try? context.fetch(request).first
    }

    /// Adds listening history to a stored book
    private func listen(to driveId: String, in other: Library? = nil, position: Double, played: Date = Date(timeIntervalSince1970: 1_700_000_000), completed: Bool = false, bookmark: String? = nil) throws {
        let book = try XCTUnwrap(book(driveId, in: other))
        book.playbackPosition = position
        book.lastPlayedDate = played
        book.isCompleted = completed
        if let bookmark {
            let stored = Bookmark(context: context)
            stored.id = UUID()
            stored.name = bookmark
            stored.note = "note"
            stored.timestamp = 600
            stored.createdDate = Date(timeIntervalSince1970: 1_690_000_000)
            stored.book = book
        }
        try context.save()
    }

    /// Makes the stored history look as if it was removed `days` earlier
    private func ageHistory(days: Double) throws {
        var contents = try archive.load()
        for index in contents.entries.indices {
            contents.entries[index].removedDate.addTimeInterval(-days * 24 * 60 * 60)
        }
        try JSONEncoder().encode(contents).write(to: archive.url)
    }

    func testBookMissingForOneSyncKeepsEverything() throws {
        try sync([("dune", "Dune.m4b", nil), ("other", "Other.m4b", nil)])
        try listen(to: "dune", position: 5_000, completed: true, bookmark: "Worms")

        try sync([("other", "Other.m4b", nil)])
        XCTAssertNil(book("dune"))
        try sync([("dune", "Dune.m4b", nil), ("other", "Other.m4b", nil)])

        let dune = try XCTUnwrap(book("dune"))
        XCTAssertEqual(dune.playbackPosition, 5_000)
        XCTAssertTrue(dune.isCompleted)
        XCTAssertEqual(dune.lastPlayedDate, Date(timeIntervalSince1970: 1_700_000_000))
        let bookmarks = try XCTUnwrap(dune.bookmarks as? Set<Bookmark>)
        XCTAssertEqual(bookmarks.map(\.name), ["Worms"])
        XCTAssertEqual(bookmarks.first?.timestamp, 600)
        XCTAssertEqual(bookmarks.first?.note, "note")
        XCTAssertEqual(book("other")?.playbackPosition, 0)
    }

    func testReplacedFileWithTheSameNameKeepsThePlace() throws {
        try sync([("old", "Dune.m4b", "Herbert")])
        try listen(to: "old", position: 5_000)

        try sync([("new", "Dune.m4b", "Herbert")])

        XCTAssertNil(book("old"))
        XCTAssertEqual(book("new")?.playbackPosition, 5_000)
    }

    func testReplacementUploadedBeforeTheOldFileIsDeletedKeepsThePlace() throws {
        try sync([("old", "Dune.m4b", nil)])
        try listen(to: "old", position: 5_000)
        try sync([("old", "Dune.m4b", nil), ("new", "Dune.m4b", nil)])
        XCTAssertEqual(book("new")?.playbackPosition, 0)

        try sync([("new", "Dune.m4b", nil)])
        XCTAssertEqual(book("new")?.playbackPosition, 5_000)
    }

    func testSharedNamesAreNotMatched() throws {
        // Two removed books with one name
        try sync([("a", "Part 01.mp3", "Disc"), ("b", "Part 01.mp3", "Disc")])
        try listen(to: "a", position: 100)
        try listen(to: "b", position: 200)
        try sync([])
        try sync([("c", "Part 01.mp3", "Disc")])
        XCTAssertEqual(book("c")?.playbackPosition, 0)

        // The same files coming back are still recognised
        try sync([("a", "Part 01.mp3", "Disc"), ("b", "Part 01.mp3", "Disc")])
        XCTAssertEqual(book("a")?.playbackPosition, 100)
        XCTAssertEqual(book("b")?.playbackPosition, 200)
    }

    func testOneRemovedBookIsNotGivenToOneOfTwoNewFilesOrToAnotherFolder() throws {
        try sync([("a", "Part 01.mp3", "Dune")])
        try listen(to: "a", position: 100)
        try sync([("x", "Part 01.mp3", "Dune"), ("y", "Part 01.mp3", "Dune"), ("z", "Part 01.mp3", "Hobbit")])
        for id in ["x", "y", "z"] { XCTAssertEqual(book(id)?.playbackPosition, 0, id) }
    }

    func testOlderHistoryNeverReplacesNewerListening() throws {
        try sync([("dune", "Dune.m4b", nil)])
        try listen(to: "dune", position: 5_000)
        try sync([])
        try sync([("dune", "Dune.m4b", nil)])

        // Listened further, then started over
        try listen(to: "dune", position: 9_000, played: Date(timeIntervalSince1970: 1_700_009_000))
        try sync([("dune", "Dune.m4b", nil)])
        XCTAssertEqual(book("dune")?.playbackPosition, 9_000)
        XCTAssertEqual(try archive.load().entries, [])

        try listen(to: "dune", position: 0, played: Date(timeIntervalSince1970: 1_700_010_000))
        try sync([])
        try sync([("dune", "Dune.m4b", nil)])
        XCTAssertEqual(book("dune")?.playbackPosition, 0)
        XCTAssertEqual(book("dune")?.lastPlayedDate, Date(timeIntervalSince1970: 1_700_010_000))
    }

    func testBooksWithTheSameDiscFoldersAreNotConfused() throws {
        try sync([("dune", "01.mp3", "Dune/CD1")])
        try listen(to: "dune", position: 5_000)
        try sync([("hobbit", "01.mp3", "Hobbit/CD1")])
        XCTAssertEqual(book("hobbit")?.playbackPosition, 0)

        try sync([("dune-again", "01.mp3", "Dune/CD1")])
        XCTAssertEqual(book("dune-again")?.playbackPosition, 5_000)
    }

    func testFinishedHistoryIsNotGivenToANewFileWithTheSameName() throws {
        let dune = [(id: "dune-1", name: "Part 01.mp3", folder: String?.none), (id: "dune-2", name: "Part 02.mp3", folder: nil)]
        try sync(dune)
        for file in dune { try listen(to: file.id, position: 3_590, completed: true) }
        try sync([])

        try sync([("emma-1", "Part 01.mp3", nil), ("emma-2", "Part 02.mp3", nil)])
        for id in ["emma-1", "emma-2"] {
            XCTAssertEqual(book(id)?.playbackPosition, 0, id)
            XCTAssertEqual(book(id)?.isCompleted, false, id)
        }

        try ageHistory(days: 100)
        try sync(dune)
        for file in dune {
            XCTAssertEqual(book(file.id)?.playbackPosition, 3_590, file.id)
            XCTAssertEqual(book(file.id)?.isCompleted, true, file.id)
        }
    }

    func testANewFileWithTheSameNameIsOnlyAReplacementForAWeek() throws {
        try sync([("old", "Part 01.mp3", nil)])
        try listen(to: "old", position: 5_000)
        try sync([])
        try ageHistory(days: 8)
        try sync([("later", "Part 01.mp3", nil)])
        XCTAssertEqual(book("later")?.playbackPosition, 0)

        // The same file has no time limit
        try sync([("old", "Part 01.mp3", nil)])
        XCTAssertEqual(book("old")?.playbackPosition, 5_000)

        try sync([])
        try ageHistory(days: 6)
        try sync([("new", "Part 01.mp3", nil)])
        XCTAssertEqual(book("new")?.playbackPosition, 5_000)
    }

    func testTwoFoldersWithTheSameNameAreNotConfused() throws {
        let y = (id: "y", name: "01.mp3", folder: String?.some("CD1"))
        try sync([("x", "01.mp3", "CD1"), y], parents: ["x": "folder-x", "y": "folder-y"])
        try listen(to: "x", position: 3_000)
        for _ in 1...2 {
            try sync([y], parents: ["y": "folder-y"])
            XCTAssertEqual(book("y")?.playbackPosition, 0)
        }

        try sync([("x", "01.mp3", "CD1"), y], parents: ["x": "folder-x", "y": "folder-y"])
        XCTAssertEqual(book("x")?.playbackPosition, 3_000)
    }

    func testASecondFolderWithTheSameNameStaysApartWhenTheFirstOneGoes() throws {
        try sync([("x", "01.mp3", "CD1"), ("x2", "02.mp3", "CD1")], parents: ["x": "folder-x", "x2": "folder-x"])
        try listen(to: "x", position: 3_000)

        try sync([("x2", "02.mp3", "CD1"), ("y", "01.mp3", "CD1")], parents: ["x2": "folder-x", "y": "folder-y"])
        XCTAssertEqual(book("y")?.playbackPosition, 0)
        try sync([("y", "01.mp3", "CD1")], parents: ["y": "folder-y"])
        XCTAssertEqual(book("y")?.playbackPosition, 0)
    }

    func testAFolderReplacedAsAWholeKeepsThePlace() throws {
        try sync([("old", "01.mp3", "Dune")], parents: ["old": "folder-old"])
        try listen(to: "old", position: 5_000)
        try sync([("new", "01.mp3", "Dune")], parents: ["new": "folder-new"])
        XCTAssertEqual(book("new")?.playbackPosition, 5_000)
    }

    func testARenamedFileIsKnownByItsNewName() throws {
        try sync([("dune", "audiobook.mp3", nil)])
        try sync([("dune", "Dune.mp3", nil), ("hobbit", "audiobook.mp3", nil)])
        try listen(to: "dune", position: 36_000)

        try sync([("hobbit", "audiobook.mp3", nil)])
        XCTAssertEqual(book("hobbit")?.playbackPosition, 0)
        try sync([("hobbit", "audiobook.mp3", nil), ("better", "Dune.mp3", nil)])
        XCTAssertEqual(book("hobbit")?.playbackPosition, 0)
        XCTAssertEqual(book("better")?.playbackPosition, 36_000)
    }

    func testWithoutAKnownFolderOnlyTheSameFileIsRecognised() throws {
        try sync([("a", "01.mp3", "CD1")])
        try listen(to: "a", position: 5_000)
        // A book that was last synced by a version that did not store folders
        try FileManager.default.removeItem(at: archive.url)

        try sync([("b", "01.mp3", "CD1")])
        XCTAssertEqual(book("b")?.playbackPosition, 0)
        try sync([("a", "01.mp3", "CD1")])
        XCTAssertEqual(book("a")?.playbackPosition, 5_000)
    }

    // MARK: Moves between libraries

    func testMovingToAnotherLibraryAndBackKeepsTheLatestPlace() throws {
        let other = TestStore.makeLibrary(in: context, name: "Other", folderId: "folder-2")
        let dune = [(id: "dune", name: "Dune.m4b", folder: String?.none)]
        try sync(dune)
        try listen(to: "dune", position: 5_000)
        try sync([])
        try sync(dune, in: other)
        XCTAssertEqual(book("dune", in: other)?.playbackPosition, 5_000)
        try listen(to: "dune", in: other, position: 9_000, played: Date(timeIntervalSince1970: 1_700_009_000))
        try sync([], in: other)

        try sync(dune)
        XCTAssertEqual(book("dune")?.playbackPosition, 9_000)
    }

    func testMovingBackKeepsTheLatestPlaceBeforeTheOtherLibrarySyncs() throws {
        let other = TestStore.makeLibrary(in: context, name: "Other", folderId: "folder-2")
        let dune = [(id: "dune", name: "Dune.m4b", folder: String?.none)]
        try sync(dune)
        try listen(to: "dune", position: 5_000, bookmark: "Worms")
        try sync(dune, in: other)
        try listen(to: "dune", in: other, position: 9_000, played: Date(timeIntervalSince1970: 1_700_009_000))
        try sync([])

        try sync(dune)
        XCTAssertEqual(book("dune")?.playbackPosition, 9_000)
        XCTAssertEqual((book("dune")?.bookmarks as? Set<Bookmark>)?.map(\.name), ["Worms"], "bookmarks are not lost")
    }

    func testTwoLibrariesForOneFolderKeepTheLatestPlace() throws {
        let other = TestStore.makeLibrary(in: context, name: "Copy")
        let dune = [(id: "dune", name: "Dune.m4b", folder: String?.none)]
        try sync(dune)
        try sync(dune, in: other)
        try listen(to: "dune", position: 36_000, played: Date(timeIntervalSince1970: 1_700_009_000))
        try listen(to: "dune", in: other, position: 5, bookmark: "Worms")
        try sync([])
        try sync([], in: other)

        try sync(dune)
        XCTAssertEqual(book("dune")?.playbackPosition, 36_000)
        XCTAssertEqual((book("dune")?.bookmarks as? Set<Bookmark>)?.map(\.name), ["Worms"], "bookmarks are not lost")
    }

    // MARK: After the history is back

    func testRestoredHistoryDoesNotUndoALaterChange() throws {
        try sync([("dune", "Dune.m4b", nil)])
        try XCTUnwrap(book("dune")).isCompleted = true
        try context.save()
        try sync([])
        try sync([("dune", "Dune.m4b", nil)])
        XCTAssertEqual(book("dune")?.isCompleted, true)

        try XCTUnwrap(book("dune")).isCompleted = false
        try context.save()
        try sync([("dune", "Dune.m4b", nil)])
        XCTAssertEqual(book("dune")?.isCompleted, false)
    }

    func testHistorySurvivesQuittingBeforeTheRestoreIsSaved() throws {
        try sync([("old", "Dune.m4b", nil)])
        try listen(to: "old", position: 5_000)

        try sync([("new", "Dune.m4b", nil)], save: false)
        XCTAssertEqual(book("new")?.playbackPosition, 5_000)
        context.rollback()
        try sync([])
        try sync([("new", "Dune.m4b", nil)])

        XCTAssertEqual(book("new")?.playbackPosition, 5_000)
    }

    func testBookStaysWhenItsHistoryCannotBeStored() throws {
        try sync([("dune", "Dune.m4b", nil), ("unplayed", "Unplayed.m4b", nil)])
        try listen(to: "dune", position: 5_000)
        // A file where the folder should be makes writing impossible
        try FileManager.default.removeItem(at: archive.url.deletingLastPathComponent())
        try Data().write(to: archive.url.deletingLastPathComponent())

        try sync([])

        XCTAssertEqual(book("dune")?.playbackPosition, 5_000)
        XCTAssertNil(book("unplayed"))
    }

    func testFileStaysWithinItsLimitAndADamagedFileIsHarmless() throws {
        archive.sizeLimit = 2_000
        let ids = (0..<30).map { "book-\($0)" }
        try sync(ids.map { ($0, "\($0).m4b", nil) })
        for (index, id) in ids.enumerated() {
            try listen(to: id, position: 100, played: Date(timeIntervalSince1970: Double(index)))
        }
        try sync([])
        let size = try Data(contentsOf: archive.url).count
        XCTAssertLessThanOrEqual(size, 2_000)
        XCTAssertTrue(try archive.load().entries.contains { $0.driveFileId == "book-29" }, "the latest books are kept")

        // A listing too long for the file must not push the history out
        try sync((0..<100).map { ("new-\($0)", "new-\($0).m4b", "Folder \($0)") })
        XCTAssertLessThanOrEqual(try Data(contentsOf: archive.url).count, 2_000)
        XCTAssertTrue(try archive.load().entries.contains { $0.driveFileId == "book-29" })

        try Data("not json".utf8).write(to: archive.url)
        try sync([("book-29", "book-29.m4b", nil)])
        XCTAssertEqual(book("book-29")?.playbackPosition, 0)
    }
}
