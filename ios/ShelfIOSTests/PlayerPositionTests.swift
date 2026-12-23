import XCTest
import AVFoundation
import CoreData
@testable import ShelfIOS

/// Whose place gets saved, and when, while books are opened, switched, sampled, and fail
/// to load. Runs a real AVPlayer on short silent files.
@MainActor
final class PlayerPositionTests: XCTestCase {

    private var context: NSManagedObjectContext!
    private var audio: AudioPlayerService!
    private var library: LibraryViewModel!
    private var player: PlayerViewModel!
    private var createdFiles: [URL] = []

    override func setUp() async throws {
        context = TestStore.makeContext()
        let drive = GoogleDriveService(auth: GoogleAuthService(client: FakeGoogle()))
        audio = AudioPlayerService()
        audio.setSpeed(1.0)
        library = LibraryViewModel(driveService: drive, downloadManager: DownloadManager(driveService: drive))
        player = PlayerViewModel(audioService: audio, driveService: drive)
        player.libraryVM = library
    }

    override func tearDown() async throws {
        audio.stop()
        for url in createdFiles { try? FileManager.default.removeItem(at: url) }
    }

    /// A downloaded book with five minutes of silence on disk
    private func localBook(_ name: String, position: Double) throws -> Book {
        let book = TestStore.makeBook(in: context, driveFileId: "drive-\(name)", fileName: "\(name).wav", title: name, playbackPosition: position, isDownloaded: true)
        let url = try XCTUnwrap(book.localFileURL)
        try TestAudio.silence(seconds: 300).write(to: url)
        createdFiles.append(url)
        return book
    }

    /// A book that must stream; nobody is signed in, so it cannot load
    private func unloadableBook(_ name: String, position: Double) -> Book {
        TestStore.makeBook(in: context, driveFileId: "drive-\(name)", fileName: "\(name).wav", title: name, playbackPosition: position)
    }

    private func waitUntilPlaying(_ book: Book, near seconds: Double, file: StaticString = #filePath, line: UInt = #line) async {
        await waitUntil("\(book.displayTitle) plays near \(seconds)", file: file, line: line) {
            self.audio.isPlaying && !self.audio.isLoading && self.loadedFile == book.localFileURL?.lastPathComponent
                && abs(self.audio.currentTime - seconds) < 5
        }
    }

    private var loadedFile: String? {
        (audio.avPlayer?.currentItem?.asset as? AVURLAsset)?.url.lastPathComponent
    }

    // MARK: Loads that fail

    func testBookThatCannotLoadKeepsItsPlaceWhenAnotherIsOpened() async throws {
        let stuck = unloadableBook("Stuck", position: 200)
        let next = try localBook("Next", position: 50)

        player.openBook(stuck)
        await waitUntil("load fails") { self.audio.playbackError != nil }
        player.openBook(next)
        await waitUntilPlaying(next, near: 50)

        XCTAssertEqual(stuck.playbackPosition, 200)
    }

    func testABrokenDownloadIsRemovedFromThisDeviceOnly() async throws {
        let broken = try localBook("Broken", position: 200)
        try Data(repeating: 7, count: 4_096).write(to: try XCTUnwrap(broken.localFileURL))
        LocalBookFile.filesChanged()
        XCTAssertTrue(broken.isOnDevice)

        player.openBook(broken)
        await waitUntil("load fails") { self.audio.playbackError != nil }

        XCTAssertFalse(broken.isOnDevice)
        XCTAssertTrue(broken.isDownloaded, "another device may have a file that works")
    }

    func testPlayAndPauseAfterAFailedLoadKeepsThePlace() async throws {
        let broken = try localBook("Broken", position: 200)
        try Data(repeating: 7, count: 4_096).write(to: try XCTUnwrap(broken.localFileURL))

        player.openBook(broken)
        await waitUntil("load fails") { self.audio.playbackError != nil }
        audio.playbackError = nil
        audio.togglePlayPause()
        audio.togglePlayPause()

        XCTAssertEqual(broken.playbackPosition, 200)
    }

    func testPreviousBooksTimeIsNotWrittenIntoABookThatFailsToLoad() async throws {
        let first = try localBook("First", position: 100)
        let stuck = unloadableBook("Stuck", position: 200)

        player.openBook(first)
        await waitUntilPlaying(first, near: 100)
        player.openBook(stuck)
        await waitUntil("load fails") { self.audio.playbackError != nil }
        audio.pause()

        XCTAssertEqual(stuck.playbackPosition, 200)
        XCTAssertEqual(first.playbackPosition, 100, accuracy: 5)
    }

    func testPreviousBooksTimeDoesNotFinishABookThatFailsToLoad() async throws {
        let nearlyDone = try localBook("Nearly", position: 290)
        let stuck = unloadableBook("Stuck", position: 20)

        player.openBook(nearlyDone)
        await waitUntilPlaying(nearlyDone, near: 290)
        await waitUntil("finished") { nearlyDone.isCompleted }
        player.openBook(stuck)
        await waitUntil("load fails") { self.audio.playbackError != nil }
        try await Task.sleep(for: .seconds(1.5))

        XCTAssertFalse(stuck.isCompleted)
    }

    // MARK: Discover

    func testLeavingDiscoverKeepsTheRealPlace() async throws {
        let book = try localBook("Sampled", position: 280)
        library.books = [book]

        player.discoverRandomBook()
        await waitUntil("sample plays") { self.audio.isPlaying && !self.audio.isLoading && self.audio.currentTime > 0 }
        audio.seek(to: 70)
        await waitUntil("seek lands") { abs(self.audio.currentTime - 70) < 3 }
        player.exitDiscoverMode()

        XCTAssertEqual(book.playbackPosition, 280)
        XCTAssertFalse(audio.isPlaying)
    }

    func testOpeningAnotherBookFromDiscoverKeepsTheSampledBooksPlace() async throws {
        let sampled = try localBook("Sampled", position: 280)
        let next = try localBook("Next", position: 50)
        library.books = [sampled]

        player.discoverRandomBook()
        await waitUntil("sample plays") { self.audio.isPlaying && !self.audio.isLoading && self.audio.currentTime > 0 }
        audio.seek(to: 70)
        await waitUntil("seek lands") { abs(self.audio.currentTime - 70) < 3 }
        player.openBook(next)
        await waitUntilPlaying(next, near: 50)
        audio.pause()

        XCTAssertEqual(sampled.playbackPosition, 280)
        XCTAssertEqual(next.playbackPosition, 50, accuracy: 5, "normal playback saves again after Discover")
    }

    func testDiscoverStartsInsideTheSampleRangeWhenABookWasAlreadyLoaded() async throws {
        let first = try localBook("First", position: 1)
        let sampled = try localBook("Sampled", position: 0)
        player.openBook(first)
        await waitUntilPlaying(first, near: 1)
        library.books = [sampled]

        player.discoverRandomBook()
        await waitUntil("sample plays") {
            self.audio.isPlaying && !self.audio.isLoading && self.loadedFile == sampled.localFileURL?.lastPathComponent
        }
        try await Task.sleep(for: .seconds(1))

        XCTAssertGreaterThan(audio.currentTime, 29)
        XCTAssertLessThan(audio.currentTime, 245)
        XCTAssertEqual(sampled.playbackPosition, 0)
    }

    // MARK: Fast switching

    func testNewerTapWinsAndNeitherPlaceIsMixedUp() async throws {
        // Reading chapters makes the first book the slower one to open
        let mistake = try localBook("Mistake", position: 200)
        mistake.hasChapters = true
        let wanted = try localBook("Wanted", position: 50)

        player.openBook(mistake)
        player.openBook(wanted)
        await waitUntilPlaying(wanted, near: 50)
        try await Task.sleep(for: .seconds(2))
        audio.pause()

        XCTAssertEqual(loadedFile, wanted.localFileURL?.lastPathComponent)
        XCTAssertEqual(wanted.playbackPosition, 50, accuracy: 8)
        XCTAssertEqual(mistake.playbackPosition, 200)
    }

    func testSlowStreamCannotTakeOverFromANewerBook() async throws {
        let slowFile = FileManager.default.temporaryDirectory.appendingPathComponent("slow-\(UUID().uuidString).wav")
        try TestAudio.silence(seconds: 300).write(to: slowFile)
        createdFiles.append(slowFile)
        var isHeld = true
        var isAssetReturned = false
        var source = AudioPlayerService.StreamSource()
        source.makeAsset = { _, _ in
            while await MainActor.run(body: { isHeld }) { try? await Task.sleep(for: .milliseconds(20)) }
            await MainActor.run { isAssetReturned = true }
            return AVURLAsset(url: slowFile)
        }
        let slowBook = unloadableBook("Slow", position: 200)
        let wanted = try localBook("Wanted", position: 50)
        let service = AudioPlayerService(streamSource: source)
        service.setSpeed(1.0)
        service.credentialProvider = { _ in .bearer("t") }
        defer { service.stop() }

        service.play(book: slowBook)
        try await Task.sleep(for: .milliseconds(200))
        service.play(book: wanted)
        await waitUntil("the newer book plays") { service.isPlaying && !service.isLoading && service.currentTime > 50 }
        isHeld = false
        await waitUntil("the slow stream arrives") { isAssetReturned }
        try await Task.sleep(for: .seconds(1))
        service.pause()

        XCTAssertEqual((service.avPlayer?.currentItem?.asset as? AVURLAsset)?.url.lastPathComponent, wanted.localFileURL?.lastPathComponent)
        XCTAssertEqual(slowBook.playbackPosition, 200)
        XCTAssertEqual(wanted.playbackPosition, 50, accuracy: 8)
    }

    func testCancelledLoadLeavesTheDownloadAlone() async throws {
        let first = try localBook("First", position: 10)
        let second = try localBook("Second", position: 20)
        for _ in 0..<5 {
            audio.play(book: first)
            await Task.yield()
            audio.play(book: second)
            await Task.yield()
        }
        await waitUntilPlaying(second, near: 20)

        XCTAssertFalse(first.willStream)
        XCTAssertFalse(second.willStream)
        XCTAssertEqual(first.playbackPosition, 10)
    }

    func testLeavingDiscoverWhileItLoadsKeepsItSilent() async throws {
        let book = try localBook("Sampled", position: 0)
        library.books = [book]
        player.discoverRandomBook()
        await waitUntil("load starts") { self.audio.isLoading }
        player.exitDiscoverMode()
        try await Task.sleep(for: .seconds(1))

        XCTAssertFalse(audio.isPlaying)
        XCTAssertFalse(audio.isLoading)
        XCTAssertNotEqual(audio.avPlayer?.timeControlStatus, .playing)
    }

    func testDiscoverPickingThePlayingBookKeepsWhereItWas() async throws {
        let book = try localBook("Playing", position: 100)
        library.books = [book]
        player.openBook(book)
        await waitUntilPlaying(book, near: 100)
        audio.seek(to: 285)
        await waitUntil("seek lands") { self.audio.currentTime >= 285 }

        player.discoverRandomBook()
        await waitUntil("sample plays") { self.audio.isPlaying && !self.audio.isLoading && self.audio.currentTime < 250 }
        audio.pause()
        player.openBook(book)
        await waitUntilPlaying(book, near: 285)

        XCTAssertEqual(book.playbackPosition, 285, accuracy: 5)
    }

    func testScrubbingWhileABookLoadsStartsItThere() async throws {
        let book = try localBook("Scrubbed", position: 200)
        audio.play(book: book)
        await waitUntil("audio is loading") { self.audio.avPlayer != nil }
        audio.seek(to: 30)
        await waitUntilPlaying(book, near: 30)
        audio.pause()

        XCTAssertEqual(book.playbackPosition, 30, accuracy: 5)
    }

    // MARK: Ordinary playback

    func testPlaybackResumesSavesOnPauseAndMarksTheEndFinished() async throws {
        let book = try localBook("Plain", position: 100)
        player.openBook(book)
        await waitUntilPlaying(book, near: 100)
        XCTAssertNotNil(book.lastPlayedDate)

        audio.seek(to: 150)
        await waitUntil("seek lands") { self.audio.currentTime >= 150 }
        audio.togglePlayPause()
        XCTAssertFalse(audio.isPlaying)
        XCTAssertEqual(book.playbackPosition, 150, accuracy: 5)
        XCTAssertFalse(book.isCompleted)

        audio.setSpeed(1.5)
        audio.togglePlayPause()
        XCTAssertEqual(audio.avPlayer?.rate, 1.5)
        audio.seek(to: 290)
        await waitUntil("finished") { book.isCompleted }
    }
}
