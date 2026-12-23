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
        UserDefaults.standard.removeObject(forKey: "unclaimedOldDownloads")
    }

    /// Delivers a finished download through the real URLSession delegate method
    private func finishDownload(of book: Book, content: UInt8) throws {
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data(repeating: content, count: 2_048).write(to: temporary)
        let task = FinishedDownloadTask(description: "\(book.driveFileId!):::\(book.filePath!)")
        downloads.urlSession(.shared, downloadTask: task, didFinishDownloadingTo: temporary)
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

    func testRemovingADownloadDeletesTheFileThatTwoLibrariesShare() throws {
        let here = TestStore.makeLibrary(in: context), elsewhere = TestStore.makeLibrary(in: context, folderId: "folder-2")
        let one = TestStore.makeBook(in: context, library: here, driveFileId: "same-id", fileName: "Dune.mp3")
        let two = TestStore.makeBook(in: context, library: elsewhere, driveFileId: "same-id", fileName: "Dune.mp3")
        try finishDownload(of: one, content: 1)
        XCTAssertTrue(two.isOnDevice)

        library.deleteDownload(for: one)
        XCTAssertNil(content(of: one))
        XCTAssertFalse(one.isOnDevice)
        XCTAssertFalse(two.isOnDevice)
        XCTAssertTrue(two.willStream)

        try finishDownload(of: two, content: 2)
        XCTAssertTrue(one.isOnDevice)
        library.books = [one]
        library.deleteAllDownloads()
        XCTAssertNil(content(of: two))
        XCTAssertFalse(two.isOnDevice)
    }

    func testRemovingADownloadWhoseFileIsGoneClearsItsTick() throws {
        let book = TestStore.makeBook(in: context, driveFileId: "dune-id", fileName: "Dune.mp3")
        try finishDownload(of: book, content: 1)
        XCTAssertTrue(book.isOnDevice)
        try FileManager.default.removeItem(at: XCTUnwrap(book.localFileURL))

        library.deleteDownload(for: book)
        XCTAssertFalse(book.isOnDevice)
    }

    // MARK: The state comes from the file on this device

    func testAMarkFromAnotherDeviceDoesNotCountAsADownload() {
        let book = TestStore.makeBook(in: context, driveFileId: "dune-id", fileName: "Dune.mp3", isDownloaded: true)
        XCTAssertFalse(book.isOnDevice)
        XCTAssertTrue(book.willStream)
        XCTAssertEqual(LibraryViewModel.filterAndSort([book], filter: .downloaded, genre: nil, searchText: "", sortOrder: .title), [])

        library.books = [book]
        XCTAssertFalse(library.visibleFilters.contains(.downloaded))
        XCTAssertEqual(library.nonDownloadedCount, 1)
    }

    func testADownloadStaysWhenAnotherDeviceClearsTheMark() throws {
        let book = TestStore.makeBook(in: context, driveFileId: "dune-id", fileName: "Dune.mp3")
        try finishDownload(of: book, content: 1)
        book.isDownloaded = false

        XCTAssertTrue(book.isOnDevice)
        XCTAssertFalse(book.willStream)
        library.books = [book]
        XCTAssertTrue(library.visibleFilters.contains(.downloaded))
        XCTAssertEqual(library.nonDownloadedCount, 0)
    }

    func testDownloadingAndRemovingLeaveTheMarkForOtherDevicesAlone() async throws {
        let removed = TestStore.makeBook(in: context, driveFileId: "dune-id", fileName: "Dune.mp3", isDownloaded: true)
        let added = TestStore.makeBook(in: context, driveFileId: "emma-id", fileName: "Emma.mp3")
        library.books = [removed, added]
        library.filter = .downloaded
        try finishDownload(of: removed, content: 1)
        try finishDownload(of: added, content: 2)
        await waitUntil("both are listed") { self.library.displayBooks.count == 2 }

        // Longer than the view model's own first updates take
        try await Task.sleep(for: .milliseconds(300))
        library.deleteDownload(for: removed)
        await waitUntil("one is listed") { self.library.displayBooks == [added] }
        XCTAssertFalse(removed.isOnDevice)
        XCTAssertTrue(removed.isDownloaded, "another device may have its own file")
        XCTAssertFalse(added.isDownloaded, "another device has no file")
    }

    func testALargeLibraryIsCheckedWithoutTheDisk() throws {
        let books = (0..<5_000).map { TestStore.makeBook(in: context, driveFileId: "1AbCdEfGhIjKlMnOpQrStUvWxYz-\($0)", fileName: "Book \($0).m4b") }
        for book in books.prefix(2_000) { try Data().write(to: XCTUnwrap(book.localFileURL)) }
        LocalBookFile.filesChanged()

        XCTAssertTrue(books[0].isOnDevice)
        let time = ContinuousClock().measure { XCTAssertEqual(books.filter(\.isOnDevice).count, 2_000) }
        XCTAssertLessThan(time, .milliseconds(200))

        // Nothing is read again until a file is added or removed
        try FileManager.default.removeItem(at: DownloadManager.audiobooksDirectory)
        XCTAssertEqual(books.filter(\.isOnDevice).count, 2_000)
        LocalBookFile.filesChanged()
        XCTAssertEqual(books.filter(\.isOnDevice).count, 0)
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
        XCTAssertTrue(book.isOnDevice)
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        XCTAssertFalse(context.hasChanges)
    }

    func testOldFileOfARemovedBookWithTheSameNameIsNotPlayed() throws {
        let old = DownloadManager.audiobooksDirectory.appendingPathComponent("Part 01.wav")
        try TestAudio.silence(seconds: 60).write(to: old)
        let hobbit = TestStore.makeBook(in: context, driveFileId: "hobbit-id", fileName: "Part 01.wav", duration: 90, fileSize: 2_000, isDownloaded: true)

        LocalBookFile.adoptLegacyFiles(in: context)

        XCTAssertFalse(hobbit.isOnDevice)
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
        XCTAssertTrue(hobbit.isOnDevice)
        XCTAssertNil(content(of: dune))
        XCTAssertFalse(dune.isOnDevice)
    }

    func testTwoDevicesThatUpdateBeforeICloudSyncsBothKeepTheirDownload() throws {
        // Each device has its own copy of the marks; iCloud merges the changed ones afterwards
        let devices = (0..<2).map { DownloadManager.storageDirectory.appendingPathComponent("device \($0)") }
        let stores = devices.map { _ in TestStore.makeContext() }
        var books: [[Book]] = []
        for (index, store) in stores.enumerated() {
            DownloadManager.storageDirectory = devices[index]
            books.append([
                TestStore.makeBook(in: store, driveFileId: "dune-id", fileName: "Part 01.mp3", fileSize: 2_000, isDownloaded: true),
                TestStore.makeBook(in: store, driveFileId: "hobbit-id", fileName: "Part 01.mp3", fileSize: 3_000, isDownloaded: true),
            ])
            try store.save()
            try writeOldFile("Part 01.mp3", content: UInt8(index), size: index == 0 ? 2_000 : 3_000)
            LocalBookFile.adoptLegacyFiles(in: store)
        }
        for title in 0..<2 {
            let mark = books[0][title].isDownloaded && books[1][title].isDownloaded
            for device in 0..<2 { books[device][title].isDownloaded = mark }
        }

        for device in 0..<2 {
            DownloadManager.storageDirectory = devices[device]
            LocalBookFile.adoptLegacyFiles(in: stores[device])
            XCTAssertEqual(books[device].map(\.isOnDevice), [device == 0, device == 1])
            XCTAssertEqual(books[device].map(\.willStream), [device == 1, device == 0])
        }
    }

    func testOldFileOfUnknownOwnerIsNotGivenToTheBookThatIsLeft() throws {
        try writeOldFile("Part 01.mp3", content: 5, size: 3_000)
        let dune = TestStore.makeBook(in: context, driveFileId: "dune-id", fileName: "Part 01.mp3", fileSize: 2_000, isDownloaded: true)
        let hobbit = TestStore.makeBook(in: context, driveFileId: "hobbit-id", fileName: "Part 01.mp3", fileSize: 2_500, isDownloaded: true)
        LocalBookFile.adoptLegacyFiles(in: context)
        context.delete(hobbit)

        LocalBookFile.adoptLegacyFiles(in: context)
        XCTAssertFalse(dune.isOnDevice)
        XCTAssertNil(content(of: dune))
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
        XCTAssertFalse(dune.isOnDevice)
        XCTAssertFalse(hobbit.isOnDevice)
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
        XCTAssertTrue(book.isOnDevice)
        XCTAssertTrue(FileManager.default.fileExists(atPath: old.path))

        // Nor does it bring back a download that was removed, although the mark stays
        book.isDownloaded = true
        LocalBookFile.adoptLegacyFiles(in: context)
        library.deleteDownload(for: book)
        LocalBookFile.adoptLegacyFiles(in: context)
        XCTAssertFalse(book.isOnDevice)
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
