import XCTest
import CoreData
@testable import ShelfIOS

/// People keep progress files as backups, so files from older versions must stay readable.
/// These tests pin the shape of the JSON as much as its behavior.
final class ProgressExporterTests: XCTestCase {

    private var context: NSManagedObjectContext!

    override func setUp() {
        super.setUp()
        context = TestStore.makeContext()
    }

    private func exportFixture() -> Data {
        let played = TestStore.makeBook(in: context, driveFileId: "dune", fileName: "Dune.m4b", playbackPosition: 1234.5, lastPlayedDate: Date(timeIntervalSince1970: 1_700_000_000))
        let bookmark = Bookmark(context: context)
        bookmark.id = UUID()
        bookmark.timestamp = 600
        bookmark.name = "Chapter 2"
        bookmark.note = "Great scene"
        bookmark.createdDate = Date(timeIntervalSince1970: 1_700_000_100)
        bookmark.book = played

        let finished = TestStore.makeBook(in: context, fileName: "Hobbit.mp3", playbackPosition: 99, isCompleted: true, lastPlayedDate: Date(timeIntervalSince1970: 1_690_000_000))

        return ProgressExporter.exportProgress(books: [played, finished])!
    }

    // MARK: Format contract

    func testExportedJSONHasTheCrossPlatformShape() throws {
        let data = exportFixture()
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])

        XCTAssertEqual(Set(root.keys), ["books", "exportDate", "version"])
        XCTAssertEqual(root["version"] as? String, "1.0")
        XCTAssertNotNil(root["exportDate"] as? String, "dates are ISO 8601 strings")

        let books = try XCTUnwrap(root["books"] as? [[String: Any]])
        XCTAssertEqual(books.count, 2)
        let dune = try XCTUnwrap(books.first { $0["filePath"] as? String == "Dune.m4b" })
        XCTAssertEqual(Set(dune.keys), ["bookmarks", "driveFileId", "filePath", "isCompleted", "lastPlayedDate", "playbackPosition"])
        XCTAssertEqual(dune["driveFileId"] as? String, "dune")
        let hobbit = try XCTUnwrap(books.first { $0["filePath"] as? String == "Hobbit.mp3" })
        XCTAssertNil(hobbit["driveFileId"], "left out when there is none")
        XCTAssertEqual(dune["playbackPosition"] as? Double, 1234.5)
        XCTAssertEqual(dune["isCompleted"] as? Bool, false)
        XCTAssertEqual(dune["lastPlayedDate"] as? String, "2023-11-14T22:13:20Z")

        let bookmarks = try XCTUnwrap(dune["bookmarks"] as? [[String: Any]])
        XCTAssertEqual(bookmarks.count, 1)
        XCTAssertEqual(Set(bookmarks[0].keys), ["createdDate", "name", "note", "timestamp"])
        XCTAssertEqual(bookmarks[0]["timestamp"] as? Double, 600)
        XCTAssertEqual(bookmarks[0]["name"] as? String, "Chapter 2")
    }

    // MARK: Round trip

    func testImportRestoresProgressAndBookmarksByFilePath() throws {
        let data = exportFixture()

        let target = TestStore.makeContext()
        let dune = TestStore.makeBook(in: target, fileName: "Dune.m4b")
        let hobbit = TestStore.makeBook(in: target, fileName: "Hobbit.mp3")
        TestStore.makeBook(in: target, fileName: "Unrelated.m4b")

        let result = try XCTUnwrap(ProgressExporter.importProgress(from: data, context: target))
        XCTAssertEqual(result.booksUpdated, 2)
        XCTAssertEqual(result.bookmarksCreated, 1)
        XCTAssertEqual(result.booksNotFound, 0)

        XCTAssertEqual(dune.playbackPosition, 1234.5)
        XCTAssertEqual(dune.lastPlayedDate, Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertFalse(dune.isCompleted)
        XCTAssertTrue(hobbit.isCompleted)
        XCTAssertEqual(hobbit.playbackPosition, 99)

        let bookmarks = try XCTUnwrap(dune.bookmarks as? Set<Bookmark>)
        XCTAssertEqual(bookmarks.count, 1)
        XCTAssertEqual(bookmarks.first?.name, "Chapter 2")
        XCTAssertEqual(bookmarks.first?.note, "Great scene")
        XCTAssertFalse(target.hasChanges, "import saves the context")
    }

    func testImportingTwiceDoesNotDuplicateBookmarks() throws {
        let data = exportFixture()
        let target = TestStore.makeContext()
        TestStore.makeBook(in: target, fileName: "Dune.m4b")

        _ = ProgressExporter.importProgress(from: data, context: target)
        let second = try XCTUnwrap(ProgressExporter.importProgress(from: data, context: target))
        XCTAssertEqual(second.bookmarksCreated, 0)
        XCTAssertEqual(second.booksUpdated, 1)
        XCTAssertEqual(second.booksNotFound, 1)
    }

    func testBooksWithTheSameFileNameGetTheirOwnProgress() throws {
        let dune = TestStore.makeBook(in: context, driveFileId: "dune", fileName: "Part 01.mp3", playbackPosition: 100)
        let hobbit = TestStore.makeBook(in: context, driveFileId: "hobbit", fileName: "Part 01.mp3", playbackPosition: 200)
        let data = try XCTUnwrap(ProgressExporter.exportProgress(books: [dune, hobbit]))

        let target = TestStore.makeContext()
        let newHobbit = TestStore.makeBook(in: target, driveFileId: "hobbit", fileName: "Part 01.mp3")
        let newDune = TestStore.makeBook(in: target, driveFileId: "dune", fileName: "Part 01.mp3")
        let result = try XCTUnwrap(ProgressExporter.importProgress(from: data, context: target))

        XCTAssertEqual(result.booksUpdated, 2)
        XCTAssertEqual(newDune.playbackPosition, 100)
        XCTAssertEqual(newHobbit.playbackPosition, 200)
    }

    func testANameIsOnlyUsedWhenNoOtherBookEverHadIt() throws {
        let dune = TestStore.makeBook(in: context, driveFileId: "dune", fileName: "Part 01.mp3", playbackPosition: 100)
        let hobbit = TestStore.makeBook(in: context, driveFileId: "hobbit", fileName: "Part 01.mp3", playbackPosition: 200)
        let emma = TestStore.makeBook(in: context, driveFileId: "emma", fileName: "Emma.m4b", playbackPosition: 500)
        let data = try XCTUnwrap(ProgressExporter.exportProgress(books: [dune, hobbit, emma]))

        // The Hobbit made way for another book, and Emma for a better copy
        let target = TestStore.makeContext()
        let sameDune = TestStore.makeBook(in: target, driveFileId: "dune", fileName: "Part 01.mp3")
        let other = TestStore.makeBook(in: target, driveFileId: "other", fileName: "Part 01.mp3", playbackPosition: 7_000)
        let newEmma = TestStore.makeBook(in: target, driveFileId: "new-emma", fileName: "Emma.m4b")
        let result = try XCTUnwrap(ProgressExporter.importProgress(from: data, context: target))

        XCTAssertEqual(result.booksNotFound, 1)
        XCTAssertEqual(sameDune.playbackPosition, 100)
        XCTAssertEqual(other.playbackPosition, 7_000)
        XCTAssertEqual(newEmma.playbackPosition, 500)
    }

    func testANameSharedInTheLibraryIsNotUsed() throws {
        let data = Data("""
        {"version":"1.0","exportDate":"2026-01-01T00:00:00Z","books":[
          {"driveFileId":"dune","filePath":"Dune.mp3","playbackPosition":100,"isCompleted":false,"bookmarks":[]},
          {"driveFileId":"hobbit","filePath":"Part 01.mp3","playbackPosition":200,"isCompleted":false,"bookmarks":[]}]}
        """.utf8)
        // Dune was renamed and added again under a name that another book has too
        let dune = TestStore.makeBook(in: context, driveFileId: "dune", fileName: "Part 01.mp3")
        let emma = TestStore.makeBook(in: context, driveFileId: "emma", fileName: "Part 01.mp3", playbackPosition: 7_000)

        _ = try XCTUnwrap(ProgressExporter.importProgress(from: data, context: context))

        XCTAssertEqual(dune.playbackPosition, 100)
        XCTAssertEqual(emma.playbackPosition, 7_000)
    }

    func testFileWithoutDriveIdsIsNotAppliedToASharedName() throws {
        let data = Data("""
        {"version":"1.0","exportDate":"2026-01-01T00:00:00Z","books":[
          {"filePath":"Part 01.mp3","playbackPosition":100,"isCompleted":false,"bookmarks":[]},
          {"filePath":"Dune.m4b","playbackPosition":300,"isCompleted":false,"bookmarks":[]}]}
        """.utf8)
        let one = TestStore.makeBook(in: context, driveFileId: "one", fileName: "Part 01.mp3", playbackPosition: 7)
        let two = TestStore.makeBook(in: context, driveFileId: "two", fileName: "Part 01.mp3", playbackPosition: 8)
        let dune = TestStore.makeBook(in: context, driveFileId: "three", fileName: "Dune.m4b")

        let result = try XCTUnwrap(ProgressExporter.importProgress(from: data, context: context))

        XCTAssertEqual(result.booksNotFound, 1)
        XCTAssertEqual(one.playbackPosition, 7)
        XCTAssertEqual(two.playbackPosition, 8)
        XCTAssertEqual(dune.playbackPosition, 300)
    }

    func testMalformedDataIsRejected() {
        XCTAssertNil(ProgressExporter.importProgress(from: Data("not json".utf8), context: context))
        XCTAssertNil(ProgressExporter.importProgress(from: Data("{\"version\":\"1.0\"}".utf8), context: context))
    }
}
