import XCTest
import CoreData
@testable import ShelfIOS

/// Where downloads live on disk, and which book a file belongs to.
@MainActor
final class LocalBookFileTests: XCTestCase {

    private var context: NSManagedObjectContext!
    private var downloads: DownloadManager!
    private var library: LibraryViewModel!
    private let realStorage = DownloadManager.storageDirectory

    override func setUp() async throws {
        DownloadManager.storageDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        context = TestStore.makeContext()
        let drive = GoogleDriveService(auth: GoogleAuthService(client: FakeGoogle()))
        downloads = DownloadManager(driveService: drive)
        library = LibraryViewModel(driveService: drive, downloadManager: downloads)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: DownloadManager.storageDirectory)
        DownloadManager.storageDirectory = realStorage
    }

    /// Delivers a finished download through the real URLSession delegate method
    private func finishDownload(of book: Book, content: UInt8) throws {
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data(repeating: content, count: 2_048).write(to: temporary)
        let task = FinishedDownloadTask(description: "\(book.driveFileId!):::\(book.filePath!)")
        downloads.urlSession(.shared, downloadTask: task, didFinishDownloadingTo: temporary)
        book.isDownloaded = true
    }

    private func content(of book: Book) -> UInt8? {
        book.localFileURL.flatMap { try? Data(contentsOf: $0) }?.first
    }

    // MARK: Same file name, different books

    func testBooksWithTheSameFileNameKeepTheirOwnDownloads() throws {
        let dune = TestStore.makeBook(in: context, driveFileId: "dune-id", fileName: "Part 01.mp3")
        let hobbit = TestStore.makeBook(in: context, driveFileId: "hobbit-id", fileName: "Part 01.mp3")

        try finishDownload(of: dune, content: 1)
        try finishDownload(of: hobbit, content: 2)
        XCTAssertEqual(content(of: dune), 1)
        XCTAssertEqual(content(of: hobbit), 2)

        library.deleteDownload(for: hobbit)
        XCTAssertNil(content(of: hobbit))
        XCTAssertEqual(content(of: dune), 1)
        XCTAssertFalse(dune.willStream)
    }

    func testFileNamesCannotLeaveTheDownloadsFolder() throws {
        let escaped = DownloadManager.audiobooksDirectory.deletingLastPathComponent().appendingPathComponent("escape.mp3")
        let book = TestStore.makeBook(in: context, driveFileId: "escape-id", fileName: "../escape.mp3")

        try finishDownload(of: book, content: 3)

        XCTAssertFalse(FileManager.default.fileExists(atPath: escaped.path))
        XCTAssertEqual(content(of: book), 3)
        XCTAssertEqual(book.localFileURL?.pathExtension, "mp3")
    }

    func testNamesAreOneSafeComponentWithAPlainExtension() {
        XCTAssertEqual(LocalBookFile.name(driveFileId: "1a-B_2", fileName: "Dune.M4B"), "1a-B_2.m4b")
        XCTAssertEqual(LocalBookFile.name(driveFileId: "id", fileName: "Chapter 1. The Start"), "id")
        XCTAssertEqual(LocalBookFile.name(driveFileId: "id", fileName: "x.mp3/../../y"), "id")
        XCTAssertEqual(LocalBookFile.name(driveFileId: "id", fileName: "Recording"), "id")
        XCTAssertFalse(LocalBookFile.name(driveFileId: "../id", fileName: "a.mp3").contains("/"))
    }

    func testDownloadStaysWhileTheSameDriveFileIsUsedByAnotherLibrary() throws {
        let one = TestStore.makeBook(in: context, driveFileId: "same-id", fileName: "Dune.mp3")
        let two = TestStore.makeBook(in: context, driveFileId: "same-id", fileName: "Dune.mp3")
        try finishDownload(of: one, content: 1)
        two.isDownloaded = true

        library.deleteDownload(for: one)
        XCTAssertFalse(two.willStream)
        library.deleteDownload(for: two)
        XCTAssertNil(content(of: two))
    }

    // MARK: Clear All Downloads

    func testClearingRemovesTheCopyOfAReplacedDriveFile() throws {
        let old = TestStore.makeBook(in: context, driveFileId: "old-id", fileName: "Dune.m4b")
        let elsewhere = TestStore.makeBook(in: context, driveFileId: "other-id", fileName: "Emma.m4b")
        try finishDownload(of: old, content: 1)
        try finishDownload(of: elsewhere, content: 2)
        // Drive now has a new file under the same name, and a sync replaced the book
        context.delete(old)
        let new = TestStore.makeBook(in: context, driveFileId: "new-id", fileName: "Dune.m4b")
        try finishDownload(of: new, content: 3)

        LocalBookFile.delete(for: new)
        LocalBookFile.deleteUnusedFiles(clearing: [new], in: context)

        let left = try FileManager.default.contentsOfDirectory(atPath: DownloadManager.audiobooksDirectory.path)
        XCTAssertEqual(left, ["other-id.m4b"])
        XCTAssertEqual(content(of: elsewhere), 2)
    }

    // MARK: Downloads made before files were named by ID

    @discardableResult
    private func writeOldFile(_ name: String, content: UInt8, size: Int = 2_048) throws -> URL {
        let url = DownloadManager.audiobooksDirectory.appendingPathComponent(name)
        try Data(repeating: content, count: size).write(to: url)
        return url
    }

    func testOldDownloadWithAUniqueNameKeepsWorking() throws {
        let old = try writeOldFile("Caf\u{E9}.mp3", content: 5)
        let book = TestStore.makeBook(in: context, driveFileId: "cafe-id", fileName: "Caf\u{E9}.mp3", fileSize: 999, isDownloaded: true)
        try context.save()

        LocalBookFile.adoptLegacyFiles(in: context)

        XCTAssertEqual(content(of: book), 5)
        XCTAssertTrue(book.isDownloaded)
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        XCTAssertFalse(context.hasChanges)
    }

    func testOldFileOfARemovedBookWithTheSameNameIsNotPlayed() throws {
        let old = DownloadManager.audiobooksDirectory.appendingPathComponent("Part 01.wav")
        try TestAudio.silence(seconds: 60).write(to: old)
        let hobbit = TestStore.makeBook(in: context, driveFileId: "hobbit-id", fileName: "Part 01.wav", duration: 90, fileSize: 2_000, isDownloaded: true)

        LocalBookFile.adoptLegacyFiles(in: context)

        XCTAssertFalse(hobbit.isDownloaded)
        XCTAssertNil(content(of: hobbit))
        XCTAssertTrue(FileManager.default.fileExists(atPath: old.path))
    }

    func testOldDownloadKeepsWorkingWhenItsDriveFileWasRetagged() throws {
        try TestAudio.silence(seconds: 60).write(to: DownloadManager.audiobooksDirectory.appendingPathComponent("Dune.wav"))
        let dune = TestStore.makeBook(in: context, driveFileId: "dune-id", fileName: "Dune.wav", duration: 60.4, fileSize: 2_000, isDownloaded: true)

        LocalBookFile.adoptLegacyFiles(in: context)

        XCTAssertFalse(dune.willStream)
    }

    func testSharedOldFileGoesToTheBookWithItsSize() throws {
        try writeOldFile("Part 01.mp3", content: 5, size: 3_000)
        let dune = TestStore.makeBook(in: context, driveFileId: "dune-id", fileName: "Part 01.mp3", fileSize: 2_000, isDownloaded: true)
        let hobbit = TestStore.makeBook(in: context, driveFileId: "hobbit-id", fileName: "Part 01.mp3", fileSize: 3_000, isDownloaded: true)

        LocalBookFile.adoptLegacyFiles(in: context)

        XCTAssertEqual(content(of: hobbit), 5)
        XCTAssertTrue(hobbit.isDownloaded)
        XCTAssertNil(content(of: dune))
        XCTAssertFalse(dune.isDownloaded)
    }

    func testTwoDevicesEachKeepTheirOwnSharedOldFile() throws {
        // One store stands in for the marks that iCloud keeps the same on both devices
        let dune = TestStore.makeBook(in: context, driveFileId: "dune-id", fileName: "Part 01.mp3", fileSize: 2_000, isDownloaded: true)
        let hobbit = TestStore.makeBook(in: context, driveFileId: "hobbit-id", fileName: "Part 01.mp3", fileSize: 3_000, isDownloaded: true)
        let first = DownloadManager.storageDirectory
        let second = first.appendingPathComponent("second device")
        try writeOldFile("Part 01.mp3", content: 1, size: 2_000)
        DownloadManager.storageDirectory = second
        try writeOldFile("Part 01.mp3", content: 2, size: 3_000)

        for device in [first, second, first, second] {
            DownloadManager.storageDirectory = device
            LocalBookFile.adoptLegacyFiles(in: context)
        }

        XCTAssertEqual(content(of: hobbit), 2)
        XCTAssertFalse(hobbit.willStream)
        XCTAssertTrue(dune.willStream)
        DownloadManager.storageDirectory = first
        XCTAssertEqual(content(of: dune), 1)
        XCTAssertFalse(dune.willStream)
        XCTAssertTrue(hobbit.willStream)
    }

    func testOldFileWhoseDownloadWasRemovedElsewhereIsNotBroughtBack() throws {
        let old = try writeOldFile("Part 01.mp3", content: 5, size: 3_000)
        TestStore.makeBook(in: context, driveFileId: "dune-id", fileName: "Part 01.mp3", fileSize: 2_000)
        let hobbit = TestStore.makeBook(in: context, driveFileId: "hobbit-id", fileName: "Part 01.mp3", fileSize: 3_000)

        LocalBookFile.adoptLegacyFiles(in: context)

        XCTAssertFalse(hobbit.isDownloaded)
        XCTAssertTrue(FileManager.default.fileExists(atPath: old.path))
    }

    func testSharedOldFileOfUnknownOwnerIsPlayedByNobodyAndKept() throws {
        let old = try writeOldFile("Part 01.mp3", content: 5, size: 3_000)
        let dune = TestStore.makeBook(in: context, driveFileId: "dune-id", fileName: "Part 01.mp3", fileSize: 3_000, isDownloaded: true)
        let hobbit = TestStore.makeBook(in: context, driveFileId: "hobbit-id", fileName: "Part 01.mp3", fileSize: 3_000, isDownloaded: true)

        LocalBookFile.adoptLegacyFiles(in: context)
        XCTAssertFalse(dune.isDownloaded)
        XCTAssertFalse(hobbit.isDownloaded)
        XCTAssertTrue(FileManager.default.fileExists(atPath: old.path))

        // Clearing one library must not take a file that another library's book may own
        LocalBookFile.deleteUnusedFiles(clearing: [dune], in: context)
        XCTAssertTrue(FileManager.default.fileExists(atPath: old.path))
        LocalBookFile.deleteUnusedFiles(clearing: [dune, hobbit], in: context)
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
    }

    func testOldFileNeverReplacesANewDownloadAndRepeatedRunsChangeNothing() throws {
        let book = TestStore.makeBook(in: context, driveFileId: "dune-id", fileName: "Dune.mp3")
        try finishDownload(of: book, content: 9)
        let old = try writeOldFile("Dune.mp3", content: 5)

        LocalBookFile.adoptLegacyFiles(in: context)
        LocalBookFile.adoptLegacyFiles(in: context)

        XCTAssertEqual(content(of: book), 9)
        XCTAssertTrue(book.isDownloaded)
        XCTAssertTrue(FileManager.default.fileExists(atPath: old.path))
    }
}

/// A completed download as URLSession would hand it to the delegate
private final class FinishedDownloadTask: URLSessionDownloadTask, @unchecked Sendable {
    private var storedDescription: String?

    init(description: String) {
        storedDescription = description
    }

    override var taskDescription: String? {
        get { storedDescription }
        set { storedDescription = newValue }
    }
    override var taskIdentifier: Int { 1 }
    override var response: URLResponse? { nil }
}
